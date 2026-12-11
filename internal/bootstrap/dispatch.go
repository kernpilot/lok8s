package bootstrap

import (
	"context"
	"io"
	"os"
	"path/filepath"

	"github.com/kernpilot/lok8s/internal/config"
	"github.com/kernpilot/lok8s/internal/domain"
	"github.com/kernpilot/lok8s/internal/driver"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/fsutil"
	"github.com/kernpilot/lok8s/internal/yqsem"
	"gopkg.in/yaml.v3"
)

// Dispatcher drives the standalone `lo bootstrap` core (bash:
// bootstrap::dispatch — factored out of main::bootstrap so it is testable
// without the argsh :args builtin, mirroring provision::dispatch).
type Dispatcher struct {
	Engine *Engine

	// Drivers overrides the driver lookup (nil → the package registry,
	// driver.Get) — same seam as provision.Dispatcher.
	Drivers func(name string) (driver.Factory, bool)

	// InventoryPublish is inventory::publish, refreshed after a standalone
	// `lo bootstrap` too (same tail as provision::dispatch — fail-soft,
	// probed: bash only calls it when the inventory lib is loaded, so a
	// nil hook is SKIPPED).
	InventoryPublish func(ctx context.Context, domain, clusterYAML, kubeconfig string)
}

// Dispatch runs the standalone `lo bootstrap <domain>` flow.
//
// CRITICAL ordering (bash comment preserved): the domain's driver export
// runs BEFORE Apply — it populates the spec-derived env (LOK8S_SPEC_*) that
// spec.bootstrap addons reference via envsubst; without it they render
// those values empty. Same order provision::dispatch uses.
func (d *Dispatcher) Dispatch(ctx context.Context, domainName string) error {
	e := d.Engine
	stderr := e.stderr()

	// Reject a path-traversal / injected domain before it builds any
	// filesystem path (same guard as provision::resolve_spec).
	if !domain.NameRe.MatchString(domainName) {
		return e.errorf("invalid domain name: %s", domainName)
	}

	clusterYAML := filepath.Join(e.Paths.Clusters, domainName, "cluster.lok8s.yaml")
	if !fsutil.FileExists(clusterYAML) {
		return e.errorf("cluster spec not found: %s", clusterYAML)
	}
	// One YAML document (domain.CheckSpecLayout): another layout reads as
	// two different specs in the two implementations.
	if err := domain.CheckSpecLayout(clusterYAML, stderr); err != nil {
		return err
	}

	// The name gives the kubeconfig of the run. A spec that does not parse
	// stops the run with the line of the bash read that fails. No name, an
	// empty name and the name null stop the run too: the kubeconfig would be
	// .kubeconfig/.yaml or .kubeconfig/null.yaml, one file for all specs
	// with no name.
	doc, err := domain.ParseSpec(clusterYAML)
	if err != nil {
		return e.errorf("bootstrap: failed to read %s", clusterYAML)
	}
	clusterName := specMetadataName(doc)
	if clusterName == "" || clusterName == "null" {
		// A merge key or an alias key on the path of the name gives no name
		// too: the line names that key, because the spec can hold a name. So
		// does an alias on that path in a spec with a key name twice
		// (nameAliasHidden). Its line comes before the line of a merge key
		// in metadata, which the bash twin finds through the alias.
		// nameAliasHidden needs a top mapping with no merge key, so the line
		// of the top mapping comes first.
		if nameAliasHidden(doc) {
			return e.errorf("bootstrap: cluster spec has an alias on the path to metadata.name in a file that has a key twice in one mapping, so lo does not read metadata.name (%s). Write metadata.name without an alias, or write each key once.", clusterYAML)
		}
		if at := nameMergeKey(doc); at != "" {
			return e.errorf("bootstrap: cluster spec has a merge key (<<) or an alias key %s, so lo does not read metadata.name (%s). Remove the merge key or the alias key.", at, clusterYAML)
		}
		return e.errorf("bootstrap: cluster spec has no metadata.name (%s)", clusterYAML)
	}
	kubeconfig := filepath.Join(e.Paths.Base, ".kubeconfig", clusterName+".yaml")

	// Resolve the driver (same resolution as provision::dispatch).
	// domain.SpecDriver constrains the value to a bare driver name — it is
	// untrusted YAML about to select executable driver code.
	kind, err := domain.SpecDriver(clusterYAML, "")
	if err != nil {
		return e.errorf("invalid cluster kind in %s", clusterYAML)
	}
	factory, ok := d.driverFactory(kind)
	if !ok {
		return e.errorf("Unknown cluster kind: %s (missing %s)", kind,
			filepath.Join(e.Paths.Lok8s, "drivers", kind, "main"))
	}

	// Preflight and Apply get the kind of this read (Engine.Kind) and do not
	// read it again, so the whole run uses the kind that selected the
	// driver, also when the export of the driver changes the spec file.
	e.Kind = kind

	// The submodules of the project (Engine.Preflight): before the export
	// of the driver, which can write project state of its own.
	if err := e.Preflight(ctx, domainName, clusterYAML); err != nil {
		return err
	}

	drv, err := factory(&driver.Deps{Paths: e.Paths, Runner: e.Runner, Stderr: stderr})
	if err != nil {
		return err
	}

	// The dry-run sentinel must be live BEFORE driver::export runs
	// — Export can write project state of its own (the Lo driver's
	// .registries.json, gated on this exact variable), and that write
	// happens here, OUTSIDE Engine.Apply, well before Apply gets a chance
	// to set it. Restored on return either way.
	defer SetDryRunEnv(e.Options.DryRun, e.Options.AllowGenerators)()

	// driver::export: idempotent spec-derived env (LOK8S_SPEC_*, …) —
	// optional per the driver contract, so probe before calling.
	if ex, ok := drv.(driver.Exporter); ok {
		if err := ex.Export(ctx, domainName); err != nil {
			return err
		}
	}

	// A standalone `lo bootstrap` NEVER provisions — the KubeOne driver did
	// not run `kubeone apply` this invocation, so bootstrap is the sole
	// applier and MUST reconcile cilium/ccm from spec.bootstrap (identical
	// intent to `lo provision --bootstrap`). Set the gate to reconcile-only
	// so the KubeOne cilium/ccm skip in applyOne does NOT fire.
	os.Setenv("LOK8S_BOOTSTRAP_ONLY", "1")

	if err := e.Apply(ctx, domainName, clusterYAML, kubeconfig); err != nil {
		return err
	}

	// Refresh the in-cluster ClusterInventory after a standalone
	// `lo bootstrap` too (fail-soft; nil hook = the lib isn't loaded). A
	// dry run writes nothing to the cluster, the inventory included.
	if d.InventoryPublish != nil && !e.Options.DryRun {
		d.InventoryPublish(ctx, domainName, clusterYAML, kubeconfig)
	}
	return nil
}

func (d *Dispatcher) driverFactory(kind string) (driver.Factory, bool) {
	if d.Drivers != nil {
		return d.Drivers(kind)
	}
	return driver.Get(kind)
}

// specMetadataName reads metadata.name of the spec document doc (bash: the
// name read of bootstrap::dispatch). It gives the text of a scalar name that
// is not a null, under a mapping metadata in the top mapping, when neither
// mapping has a merge key or an alias key (domain.IsMergeKey: yq follows a
// merge key, yaml.v3 does not, and yq matches an alias key by its own name,
// yaml.v3 by the text that it names). It gives "" in all other cases, and
// Dispatch refuses "" and the name null. An alias as metadata or as the
// name counts with the node that it names, except in a spec with a key name
// twice in one mapping (nameAliasHidden): then it gives "".
func specMetadataName(doc *yaml.Node) string {
	if nameAliasHidden(doc) {
		return ""
	}
	meta := yqsem.Deref(pathValue(mapWithoutMerge(yqsem.Deref(doc)), "metadata"))
	n := yqsem.Deref(pathValue(mapWithoutMerge(meta), "name"))
	if n == nil || n.Kind != yaml.ScalarNode || n.ShortTag() == "!!null" {
		return ""
	}
	return n.Value
}

// nameMergeKey gives the place of a merge key or an alias key
// (domain.IsMergeKey) that stops the read of the name of the spec document
// doc (specMetadataName): "at the top of the file" for the top mapping, else
// "in metadata" for a mapping metadata, else "". bash: the read of
// bootstrap::dispatch after a read that gave no name. An alias as metadata
// counts with the node that it names.
func nameMergeKey(doc *yaml.Node) string {
	top := yqsem.Deref(doc)
	if top == nil || top.Kind != yaml.MappingNode {
		return ""
	}
	if mapWithoutMerge(top) == nil {
		return "at the top of the file"
	}
	if meta := yqsem.Deref(pathValue(top, "metadata")); meta != nil && meta.Kind == yaml.MappingNode && mapWithoutMerge(meta) == nil {
		return "in metadata"
	}
	return ""
}

// nameAliasHidden reports an alias as metadata, or as the name in a mapping
// metadata with no merge key, under a top mapping with no merge key, in a
// spec document with a key name twice in one mapping
// (yqsem.HasRepeatedKey). The bash twin (name_hidden of
// bootstrap::dispatch) finds the node that an alias names with yq's `...`
// (DOMAIN_YQ_DEREF), which skips an earlier entry of a repeated name, so it
// can read another name than yaml.v3. Both refuse such a spec.
func nameAliasHidden(doc *yaml.Node) bool {
	meta := pathValue(mapWithoutMerge(yqsem.Deref(doc)), "metadata")
	if meta == nil {
		return false
	}
	alias := meta.Kind == yaml.AliasNode
	if name := pathValue(mapWithoutMerge(meta), "name"); name != nil && name.Kind == yaml.AliasNode {
		alias = true
	}
	return alias && yqsem.HasRepeatedKey(doc)
}

// mapWithoutMerge gives n when it is a mapping with no merge key and no
// alias key (domain.IsMergeKey), else nil.
func mapWithoutMerge(n *yaml.Node) *yaml.Node {
	if n == nil || n.Kind != yaml.MappingNode {
		return nil
	}
	for i := 0; i < len(n.Content); i += 2 {
		if domain.IsMergeKey(n.Content[i]) {
			return nil
		}
	}
	return n
}

// pathValue gives the value of the key in the mapping n as yq's path .key
// reads it: a key matches by its own text, so an alias as a key matches by
// its own name (yqsem.MapGet matches it by the key that it names), and of
// two keys with that text the last one counts. Nil for a nil n or no match.
func pathValue(n *yaml.Node, key string) *yaml.Node {
	if n == nil {
		return nil
	}
	var v *yaml.Node
	for i := 0; i+1 < len(n.Content); i += 2 {
		if n.Content[i].Value == key {
			v = n.Content[i+1]
		}
	}
	return v
}

// ApplyHook returns bootstrap::apply for a caller that did not read the
// kind (the operator: operator.Hooks.BootstrapApply); the Engine reads the
// kind of the spec file. The engine is built per call so each invocation
// reads the decision env (LOK8S_FORCE_RECREATE, LOK8S_BOOTSTRAP_ONLY,
// LOK8S_BOOTSTRAP_PARALLEL) at apply time, exactly like the sourced bash
// lib did. opts carries the run modes (--dry-run, --render-dir, --no-diff,
// --only). The provision dispatch uses ProvisionHooks.
func ApplyHook(p *config.Paths, r execx.Runner, stdout, stderr io.Writer, opts Options) func(ctx context.Context, domain, clusterYAML, kubeconfig string) error {
	return func(ctx context.Context, domainName, clusterYAML, kubeconfig string) error {
		e := &Engine{Paths: p, Runner: r, Stdout: stdout, Stderr: stderr, Options: opts}
		return e.Apply(ctx, domainName, clusterYAML, kubeconfig)
	}
}

// ProvisionHooks returns the two seams of the bootstrap in the provision
// dispatch (`lo provision` and `lo up`): Hooks.Preflight checks the
// submodules of the project before the gate and the driver step
// (Engine.Preflight), and Hooks.BootstrapApply runs Engine.Apply, which
// checks them again and prints no line again for the state that the
// Preflight of this dispatch found. Both get the kind that the dispatch
// read (Engine.Kind) and do not read it again (bash: provision::dispatch
// passes its kind to bootstrap::preflight and bootstrap::apply).
func ProvisionHooks(p *config.Paths, r execx.Runner, stdout, stderr io.Writer, opts Options) (
	preflight func(ctx context.Context, domain, clusterYAML, kind string) error,
	apply func(ctx context.Context, domain, clusterYAML, kubeconfig, kind string) error,
) {
	var seen *checkState
	preflight = func(ctx context.Context, domainName, clusterYAML, kind string) error {
		e := &Engine{Paths: p, Runner: r, Stdout: stdout, Stderr: stderr, Options: opts, Kind: kind}
		err := e.Preflight(ctx, domainName, clusterYAML)
		seen = e.submodulesSeen
		return err
	}
	apply = func(ctx context.Context, domainName, clusterYAML, kubeconfig, kind string) error {
		e := &Engine{Paths: p, Runner: r, Stdout: stdout, Stderr: stderr, Options: opts, Kind: kind, submodulesSeen: seen}
		seen = nil
		return e.Apply(ctx, domainName, clusterYAML, kubeconfig)
	}
	return preflight, apply
}
