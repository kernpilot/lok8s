// Package env is the Go port of .lok8s/libs/env — environment and service
// configuration. Merges services.yaml + services.<config>.yaml and generates
// the Tilt overlay kustomization (clusters/<domain>/artifacts/
// kustomization.yaml). Driven by the Tilt extension via the hidden `lo env`
// command.
//
// The deep-merge itself still shells out to yq (`yq eval-all '. as $item
// ireduce ({}; . * $item )'`) through the Runner seam — `lo env services`
// output is a user-visible stream the Tiltfile consumes, and only the same
// binary guarantees byte parity. Field EXTRACTION from the merged YAML is
// native (ordered yaml.Node walk with yq's `//`-swallows-false semantics).
package env

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"strings"

	"gopkg.in/yaml.v3"

	"github.com/kernpilot/lok8s/internal/build"
	"github.com/kernpilot/lok8s/internal/config"
	lodriver "github.com/kernpilot/lok8s/internal/driver/lo"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/fsutil"
	"github.com/kernpilot/lok8s/internal/ui"
	"github.com/kernpilot/lok8s/internal/yqsem"
)

// ErrHandled marks a failure whose message was already printed in the bash
// format; callers exit non-zero without printing anything further.
var ErrHandled = ui.ErrHandled // one sentinel for every package; see internal/ui

// Context carries one env-command invocation.
type Context struct {
	Paths  *config.Paths
	Runner execx.Runner
	Out    io.Writer
	ErrOut io.Writer
	// Domain is the resolved active domain (bash: the dynamically scoped
	// `${domain:-${DOMAIN_NAME:-lok8s.dev}}`).
	Domain string

	// LoVersion is the version of the lo that runs (assets.Version()), for
	// the build stamp of buildArtifacts. The CLI layer sets it.
	LoVersion string

	// BuildArtifacts is the build::artifacts seam (nil → build.Artifacts
	// with the spec-driven split, exactly like `lo build`'s core).
	BuildArtifacts func() error
	// Pull drains the cache queue (bash: image::cache --all) — wired by the
	// CLI layer to the image package, keeping env free of an import cycle.
	Pull func() error
}

// Services prints the merged service configuration (bash: env::services).
// Merges services.yaml (committed) + services.<config>.yaml (override).
// Returns empty YAML ({}) when no services.yaml exists (projects that manage
// k8s manifests directly without the services abstraction).
func (c *Context) Services(ctx context.Context, onlyServices, onlyRegistry bool) error {
	out, err := c.servicesYAML(ctx, onlyServices, onlyRegistry, c.ErrOut)
	if err != nil {
		return err
	}
	_, err = c.Out.Write(out)
	return err
}

// ServicesYAML11 reads the merged services config once and parses it, for
// reads through its merge keys (<<) in the order of yaml.v2, as Tilt reads
// services.yaml (yqsem.LookupYAML11). Kustomization and the image cache
// (image.Context.Cache) read it here, so that both read a service entry
// alike (bash: `env::services 2>/dev/null`, then env::merge_read). It drops
// the debug lines and the yq stderr of the merge, as the bash does. For a
// text that does not parse, for merge keys that yqsem.CheckYAML11Merges
// refuses, and for a services block that is a list with entries, a null or
// a single value, it prints the [error] line to c.ErrOut and returns
// ErrHandled.
func (c *Context) ServicesYAML11(ctx context.Context) (*yaml.Node, error) {
	merged, err := c.servicesYAML(ctx, false, false, io.Discard)
	if err != nil {
		return nil, err
	}
	// The bash reads each value of the merged text with yq. The binary
	// parses the text once with yaml.v3. The text can fail to parse after
	// envsubst: `tag: $X` with X='a: b' gives `tag: a: b`, which yaml.v3
	// refuses, and so does yaml.v2, the decoder of Tilt. Stop then, as Tilt
	// stops: an empty document would drop every image swap and patch
	// without a word (a Go-only row of the deviations catalogue in
	// docs/reference/go-migration.md).
	var doc yaml.Node
	if err := yaml.Unmarshal(merged, &doc); err != nil {
		ui.ErrorTo(c.ErrOut, "cannot read the merged services config (%v). Run 'lo env services' to see the merged text.", err)
		return nil, ErrHandled
	}
	// Tilt reads a scalar with the non-specific tag ! as text (yaml.v2), so
	// `build: ! true` is no boolean and `enabled: ! 0` is the text 0. yq
	// keeps the tag in the merged text, and yaml.v3 hides it, so set it
	// from that text, as the bash reads it from yq.
	yqsem.MarkNonSpecificTags(merged, &doc)

	// The merge keys (<<), as Tilt reads them with yaml.v2. Before any
	// read, stop on a file that yaml.v2 refuses (a merge cycle, a merge
	// value that is not a map, an alias of a map or a list of maps), whose
	// merge keys cost the bash twin more than lodriver.MaxMergeReads map
	// reads, or in which a merge list defines an anchor
	// (yqsem.CheckYAML11Merges; bash: spec::merge_guard and
	// spec::merge_anchor). The callers read through the merge keys in the
	// order of yaml.v2 (yqsem.LookupYAML11; bash: spec::merge_order).
	if err := yqsem.CheckYAML11Merges(&doc, lodriver.MaxMergeReads); err != nil {
		ui.ErrorTo(c.ErrOut, "%s", mergeProblem(err))
		return nil, ErrHandled
	}

	// Tilt reads the services block as a map: it stops on a list with
	// entries, and reads an empty list as no services. Stop on such a list
	// too, also through an alias or a merge key, before any read (bash:
	// env::merge_read). Before, lo env read no service from it, and the
	// cache pulled a ref of the global registry for the service that it
	// was given.
	if s := yqsem.LookupYAML11(&doc, "services"); s != nil && s.Kind == yaml.SequenceNode && len(s.Content) > 0 {
		ui.ErrorTo(c.ErrOut, "%s", servicesListProblem)
		return nil, ErrHandled
	}
	// Tilt also stops on a services block that is a null or a single value
	// (a text, a number, a boolean): it iterates the block. lint refuses
	// both. Stop on such a block too, also through an alias or a merge key
	// (bash: env::merge_read). Before, lo env read no service from it, and
	// the cache pulled the queue (--all) or a ref of the global registry. A
	// file without the key services holds no service, as in Tilt.
	if s := yqsem.Deref(yqsem.LookupYAML11(&doc, "services")); s != nil && s.Kind == yaml.ScalarNode {
		ui.ErrorTo(c.ErrOut, "%s", servicesScalarProblem)
		return nil, ErrHandled
	}
	return &doc, nil
}

// servicesListProblem is the [error] text of a services block that is a
// list with entries (ServicesYAML11; bash: env::merge_read).
const servicesListProblem = "cannot read the merged services config: the services block is a list, and Tilt reads it as a map. Write each service as a key of the services map."

// servicesScalarProblem is the [error] text of a services block that is a
// null or a single value (ServicesYAML11; bash: env::merge_read).
const servicesScalarProblem = "cannot read the merged services config: the services block is null or a single value, and Tilt reads it as a map. Write each service as a key of the services map."

// servicesYAML is the capture form of Services. errOut receives yq's stderr
// and the debug lines (env::kustomization calls it as `env::services
// 2>/dev/null`, i.e. with a discard writer).
func (c *Context) servicesYAML(ctx context.Context, onlyServices, onlyRegistry bool, errOut io.Writer) ([]byte, error) {
	ui.DebugTo(errOut, "Print services")

	baseFile := c.Paths.Base + "/services.yaml"
	if !fsutil.FileExists(baseFile) {
		// Fall back to legacy filenames.
		baseFile = c.Paths.Base + "/services.base.yaml"
		if !fsutil.FileExists(baseFile) {
			// No services config at all — return empty YAML.
			ui.DebugTo(errOut, "No services.yaml found; returning empty config")
			return []byte("{}\n"), nil
		}
	}

	var input strings.Builder
	base, err := os.ReadFile(baseFile)
	if err != nil {
		return nil, err
	}
	input.Write(base)
	// Merge config-specific override if LOK8S_SERVICE_CONFIG is set.
	if cfg := os.Getenv("LOK8S_SERVICE_CONFIG"); cfg != "" {
		override := c.Paths.Base + "/services." + cfg + ".yaml"
		if raw, err := os.ReadFile(override); err == nil {
			input.WriteString("\n---\n\n")
			input.Write(raw)
		}
	}
	// Legacy: also merge services.default.yaml if it exists.
	if raw, err := os.ReadFile(c.Paths.Base + "/services.default.yaml"); err == nil {
		input.WriteString("\n---\n\n")
		input.Write(raw)
	}

	merged, err := c.yq(ctx, input.String(), errOut, "eval-all", ". as $item ireduce ({}; . * $item )")
	if err != nil {
		return nil, err
	}
	if onlyServices {
		merged, err = c.yq(ctx, merged, errOut, ".services")
	} else if onlyRegistry {
		merged, err = c.yq(ctx, merged, errOut, ".registry")
	}
	if err != nil {
		return nil, err
	}
	return BareEnvsubst([]byte(merged)), nil
}

// yq runs one yq invocation with stdin/stdout piped (the merge stage of the
// bash pipeline). stderr goes to errOut, mirroring where the shell left it.
func (c *Context) yq(ctx context.Context, stdin string, errOut io.Writer, args ...string) (string, error) {
	var out strings.Builder
	err := c.Runner.Run(ctx, execx.Cmd{
		Name: "yq", Args: args,
		Stdin: strings.NewReader(stdin), Stdout: &out, Stderr: errOut,
	})
	return out.String(), err
}

// Kustomization generates clusters/<domain>/artifacts/kustomization.yaml
// (bash: env::kustomization) — the Tilt overlay that wraps the SINGLE domain
// artifact (clusters/<domain>/artifacts.yaml, built by build.Artifacts) and
// layers the services.yaml image swaps and the services.<name>.patches on
// top. Tilt builds this dir into one pool it partitions via filter_yaml()
// (see .lok8s/tilt/Tiltfile). NOTE it
// deliberately writes INTO the artifacts/ directory the split emit
// preserves (env's overlay kustomization.yaml, capi.yaml and .cache-queue
// live as files directly under artifacts/ — see build.Artifacts'
// pruneStaleArtifactDirs).
func (c *Context) Kustomization(ctx context.Context, noBuild, pull bool) error {
	ui.DebugTo(c.ErrOut, "Generate kustomization.yaml")

	if !noBuild {
		if err := c.buildArtifacts(ctx); err != nil {
			return err
		}
	}

	// Read the merged services config once, through its merge keys as
	// Tilt reads them (ServicesYAML11).
	doc, err := c.ServicesYAML11(ctx)
	if err != nil {
		return err
	}

	// Global registry config. Three distinct concepts:
	//   prefix   = canonical local image name (lok8s.local — what manifests
	//              reference, what docker_build produces). Never remote.
	//   cache    = on-cluster cache hostname (lok8s.cache — what build:false
	//              services get swapped to so kind pulls without upstream creds).
	//   endpoint = remote registry target (ghcr.io/org, etc.) — only used
	//              when pre-pulling a non-built service into the cache.
	// branch/tag are the path components of both the remote and the cache ref.
	reg := imageRegistry{
		prefix:   ReadText(yqsem.LookupYAML11(doc, "registry", "prefix"), "lok8s.local", nil),
		cache:    "lok8s.cache",
		endpoint: ReadText(yqsem.LookupYAML11(doc, "registry", "endpoint"), "${DOCKER_REGISTRY}", subst),
		branch:   ReadText(yqsem.LookupYAML11(doc, "registry", "branch"), "${DOCKER_PROJECT}", subst),
		tag:      ReadText(yqsem.LookupYAML11(doc, "registry", "tag"), "${DOCKER_TAG}", subst),
	}

	// Default for the per-service `build:` field, as the Tiltfile reads it:
	// per-service > defaults.build > true. Tilt reads each value as a
	// boolean of YAML 1.1 (yqsem.YAML11BoolValue), so `build: yes` builds.
	// Tilt stops on a value that is not such a boolean (lo lint names it),
	// so here that value counts as missing.
	reg.defaultBuild = true
	if v, ok := yqsem.YAML11BoolValue(yqsem.LookupYAML11(doc, "defaults", "build")); ok {
		reg.defaultBuild = v
	}

	// Cache pre-pull queue: services that need a remote image fetched and
	// pushed into the cache registry before kind tries to pull them.
	// (TSV: svc \t remote \t branch \t tag).
	artifactsDir := c.Paths.Clusters + "/" + c.Domain + "/artifacts"
	if err := os.MkdirAll(artifactsDir, 0o755); err != nil {
		return err
	}
	domainArtifact := c.Paths.Clusters + "/" + c.Domain + "/artifacts.yaml"

	// services.<name>.patches, checked against the domain artifact before the
	// cache queue and the overlay are written: a patch that matches none of
	// its service's objects fails the run and leaves both as they were.
	patches, err := c.generatePatches(doc, domainArtifact)
	if err != nil {
		return err
	}

	cacheQueue := artifactsDir + "/.cache-queue"
	if err := os.WriteFile(cacheQueue, nil, 0o644); err != nil {
		return err
	}
	reg.cacheQueue = cacheQueue

	images, err := c.generateImages(doc, reg)
	if err != nil {
		return err
	}

	outFile := artifactsDir + "/kustomization.yaml"

	var buf strings.Builder
	buf.WriteString("# Auto-generated by lok8s — do not edit. Source: lo env kustomization.\n")
	buf.WriteString("apiVersion: kustomize.config.k8s.io/v1beta1\n")
	buf.WriteString("kind: Kustomization\n")
	buf.WriteString("\n")
	if fsutil.FileExists(domainArtifact) {
		// ../artifacts.yaml is a raw file above the overlay root — Tilt
		// builds this dir with --load-restrictor=LoadRestrictionsNone so the
		// reference resolves.
		buf.WriteString("resources:\n")
		buf.WriteString("  - ../artifacts.yaml\n")
	} else {
		buf.WriteString("resources: []\n")
	}
	if images != "" {
		buf.WriteString("\n")
		buf.WriteString("images:\n")
		buf.WriteString(images + "\n")
	}
	if patches != "" {
		buf.WriteString("\n")
		buf.WriteString("patches:\n")
		buf.WriteString(patches + "\n")
	}
	if err := os.WriteFile(outFile, []byte(buf.String()), 0o644); err != nil {
		return err
	}

	// Cache pre-pull is opt-in via --pull. Tilt and lo build orchestrate the
	// cache step separately so failures surface in the right layer and users
	// can run kustomization generation without forcing a network round trip.
	// The queue file is always written; consumers drain it when ready.
	if pull {
		if c.Pull == nil {
			// Unreachable through the CLI (which always wires Pull); kept for
			// the bash contract's sake.
			ui.ErrorTo(c.ErrOut, "--pull requires the image lib (run via 'lo env kustomization --pull', not by sourcing env standalone)")
			return ErrHandled
		}
		if info, err := os.Stat(cacheQueue); err == nil && info.Size() > 0 {
			raw, _ := os.ReadFile(cacheQueue)
			ui.DebugTo(c.ErrOut, "draining %d cache queue entries", strings.Count(string(raw), "\n"))
			if err := c.Pull(); err != nil {
				ui.ErrorTo(c.ErrOut, "image::cache --all failed; check upstream credentials and network")
				return ErrHandled
			}
		}
	}
	return nil
}

func (c *Context) buildArtifacts(ctx context.Context) error {
	if c.BuildArtifacts != nil {
		return c.BuildArtifacts()
	}
	return build.Artifacts(ctx, c.buildOptions())
}

// buildOptions are the options of the build of lo env kustomization. The
// build stamp records LoVersion: without it the stamp records "lo dev", and
// lo deploy refuses the artifact.
func (c *Context) buildOptions() build.Options {
	return build.Options{
		Paths:         c.Paths,
		Domain:        c.Domain,
		SplitOverride: os.Getenv("LOK8S_BUILD_SPLIT"),
		NoSecrets:     build.NoSecretsEffective(false),
		Stderr:        c.ErrOut,
		LoVersion:     c.LoVersion,
	}
}

// imageRegistry is the global registry config the image override lines
// derive from (the `registry:` block of the merged services env plus the
// build default).
type imageRegistry struct {
	// prefix is the canonical local image name (lok8s.local). Never remote.
	prefix string
	// cache is the on-cluster cache hostname (lok8s.cache).
	cache string
	// endpoint, branch, tag are the remote registry target and the path
	// components of both the remote and the cache ref.
	endpoint, branch, tag string
	// defaultBuild is the per-service `build:` default.
	defaultBuild bool
	// cacheQueue is the TSV file the pre-pull entries are appended to.
	cacheQueue string
}

// serviceDisabled reports a service that the Tiltfile skips (bash:
// env::_disabled). The Tiltfile skips a service when its entry has the key
// enabled and the value is false in Starlark (`not service['enabled']`),
// after the decode of YAML 1.1 (yqsem.YAML11Falsy): false, no, off, a null,
// 0, 0.0, the empty text, and an empty map or list. The quoted "false" is
// text, and the service runs, as in Tilt. A missing key enables the
// service. svcNode is the entry with its alias followed; its merge keys
// count in the order of yaml.v2 (yqsem.LookupYAML11).
func serviceDisabled(svcNode *yaml.Node) bool {
	return yqsem.YAML11Falsy(yqsem.LookupYAML11(svcNode, "enabled"))
}

// mergeProblem is the [error] text of a merged services config that
// yqsem.CheckYAML11Merges refuses. Bash twin: the texts that
// env::merge_read passes to spec::merge_guard and spec::merge_anchor.
func mergeProblem(err error) string {
	const what = "cannot read the merged services config: "
	if anchor, ok := errors.AsType[*yqsem.MergeAnchorError](err); ok {
		return fmt.Sprintf("%sa merge list (<<: [...]) defines the anchor &%s, and lo does not read an anchor in a merge list. Define the anchor outside the merge list.", what, anchor.Anchor)
	}
	switch {
	case errors.Is(err, yqsem.ErrMergeValue):
		return what + "a merge key (<<) has a value that is not a map, an alias of a map or a list of maps. Correct the merge key."
	case errors.Is(err, yqsem.ErrMergeCycle):
		return what + "the merge keys (<<) form a cycle. Remove the cycle."
	default:
		return fmt.Sprintf("%sthe merge keys (<<) of a map need more than %d map reads. Merge fewer maps.", what, lodriver.MaxMergeReads)
	}
}

// generateImages generates the image override lines for kustomization.yaml
// from the merged services config (bash: env::generate_images). Also writes
// the cache queue entries as a side effect.
func (c *Context) generateImages(doc *yaml.Node, g imageRegistry) (string, error) {
	services := yqsem.LookupYAML11(doc, "services")
	if services == nil || services.Kind != yaml.MappingNode {
		return "", nil
	}

	queue, err := os.OpenFile(g.cacheQueue, os.O_APPEND|os.O_WRONLY, 0o644)
	if err != nil {
		return "", err
	}

	var out strings.Builder
	// The services as Tilt reads the block: a merge key in it adds the
	// services of its maps (yqsem.MapKeysYAML11; bash: spec::merge_keys).
	// Kustomization checked the merge keys before (CheckYAML11Merges), so
	// the reads find no cycle.
	names, _, _ := yqsem.MapKeysYAML11(services)
	for _, svc := range names {
		if svc == "" {
			continue
		}
		svcNode, _, _ := yqsem.MapGetYAML11(services, svc)

		// Skip a service that the Tiltfile skips (serviceDisabled).
		if serviceDisabled(svcNode) {
			continue
		}

		// Resolve effective build (per-service > defaults > true), each
		// value a boolean of YAML 1.1 as Tilt reads it (see Kustomization).
		svcBuild := g.defaultBuild
		if v, ok := yqsem.YAML11BoolValue(yqsem.LookupYAML11(svcNode, "build")); ok {
			svcBuild = v
		}

		// Pinned image (mutually exclusive with registry per validator).
		pinned := ReadText(yqsem.LookupYAML11(svcNode, "image"), "", nil)
		if pinned != "" {
			if strings.Contains(pinned, "@sha256:") {
				// bash: ${pinned%@*} / ${pinned##*@} — split on the LAST @.
				at := strings.LastIndex(pinned, "@")
				fmt.Fprintf(&out, "  - name: %s/%s\n    newName: %s\n    digest: \"%s\"\n", g.prefix, svc, pinned[:at], pinned[at+1:])
			} else if colon := strings.LastIndex(pinned, ":"); colon >= 0 {
				fmt.Fprintf(&out, "  - name: %s/%s\n    newName: %s\n    newTag: \"%s\"\n", g.prefix, svc, pinned[:colon], pinned[colon+1:])
			} else {
				fmt.Fprintf(&out, "  - name: %s/%s\n    newName: %s\n", g.prefix, svc, pinned)
			}
			continue
		}

		// No pin: only emit a swap if we're NOT building locally.
		if svcBuild {
			continue
		}

		// build:false branch on registry-presence:
		//   per-service.registry.endpoint > global.registry.endpoint > skip+warn
		reg := yqsem.LookupYAML11(svcNode, "registry")
		sEndpoint := ReadText(yqsem.LookupYAML11(reg, "endpoint"), g.endpoint, subst)
		sBranch := ReadText(yqsem.LookupYAML11(reg, "branch"), g.branch, subst)
		sTag := ReadText(yqsem.LookupYAML11(reg, "tag"), g.tag, subst)

		if sEndpoint == "" {
			fmt.Fprintf(c.ErrOut, "warn: service '%s' has build:false but no registry.endpoint configured — skipping image swap (define registry.endpoint, set image:, or set build:true)\n", svc)
			continue
		}

		// Cache mode. Manifest swap rewrites to lok8s.cache, and we queue the
		// remote ref for `lo image cache` to pre-populate.
		remoteRef := sEndpoint + "/" + sBranch + "/" + svc + ":" + sTag
		fmt.Fprintf(queue, "%s\t%s\t%s\t%s\n", svc, remoteRef, sBranch, sTag)

		fmt.Fprintf(&out, "  - name: %s/%s\n    newName: %s/%s/%s\n    newTag: \"%s\"\n", g.prefix, svc, g.cache, sBranch, svc, sTag)
	}
	// The queue was appended to above; a close error is a lost entry.
	if err := queue.Close(); err != nil {
		return "", err
	}
	// Command substitution stripped the trailing newline in bash.
	return strings.TrimRight(out.String(), "\n"), nil
}

func subst(s string) string {
	return string(BareEnvsubst([]byte(s)))
}

// ReadText is a text of the merged services config (a prefix, an endpoint,
// a branch, a tag or the image of a service) as the bash reads it:
// $(env::read_text <merged> <path> <default> | envsubst). The value is
// yqsem.Or(n, def), the // of yq: a missing key, a null, a map or a list,
// and a boolean false in each spelling (false, False, FALSE, !!bool no)
// give def. Then subst runs on it, when subst is not nil (the envsubst of
// the bash). Last, each line break at the end goes, as $(...) removes
// them: an `endpoint: |` block ends with one, and it would split the
// queue line of the cache in two.
func ReadText(n *yaml.Node, def string, subst func(string) string) string {
	v := yqsem.Or(n, def)
	if subst != nil {
		v = subst(v)
	}
	return strings.TrimRight(v, "\n")
}
