// Package deploy is the Go port of the domain artifact deployment
// (.lok8s/libs/deploy: deploy::apply / deploy::apply_filtered /
// deploy::_apply / deploy::wait_crds — bash wins on any divergence; the
// `lo destroy` half of that file stays with the provision port).
//
// Applies the single clusters/<domain>/artifacts.yaml produced by `lo
// build`: CRDs first (server-side apply + wait Established), then the rest
// (server-side apply + scoped wait-ready). ApplyFiltered deploys only the
// subset carrying one label. Workload-plane ordering is intentionally not a
// framework primitive: kubectl handles in-manifest order, Tilt handles
// runtime deps at the resource level, cluster-infra ordering lives in
// cluster.spec.bootstrap.
//
// Every kubectl runs through the kapply.Applier (the ported kapply::apply /
// kapply::wait_ready) against the AMBIENT KUBECONFIG — the caller resolves
// it (build.ResolveKubeconfigForDomain: a deploy domain follows its
// clusterRef); no --kubeconfig flag is threaded, exactly like the bash.
package deploy

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strings"

	"gopkg.in/yaml.v3"

	"github.com/kernpilot/lok8s/internal/build"
	"github.com/kernpilot/lok8s/internal/config"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/fsutil"
	"github.com/kernpilot/lok8s/internal/kapply"
	"github.com/kernpilot/lok8s/internal/ui"
	"github.com/kernpilot/lok8s/internal/yqsem"
)

// ErrHandled marks a failure whose [error] line was already printed.
var ErrHandled = ui.ErrHandled // one sentinel for every package; see internal/ui

// ExitError carries a kubectl apply's exit status out of the unfiltered
// apply — bash's `set -e` exited the whole `lo` with that status.
type ExitError struct{ Code int }

func (e *ExitError) Error() string {
	return fmt.Sprintf("deploy: kubectl apply exit status %d", e.Code)
}

// ExitCode is the process exit status the error maps to.
func (e *ExitError) ExitCode() int { return e.Code }

var (
	labelKeyRe   = regexp.MustCompile(`^[a-zA-Z0-9._/-]+$`)
	labelValueRe = regexp.MustCompile(`^[a-zA-Z0-9._-]+$`)
	// hasObjectsRe: any line with a `kind:` declaration is taken as evidence
	// of an object (bash: deploy::_has_objects). Robust enough for
	// kustomize output, which always emits a `kind:` field per doc.
	hasObjectsRe = regexp.MustCompile(`(?m)^kind:[ \t\v\f\r]+[A-Za-z]`)
	// docSepRe splits a kustomize stream on its `---` document separators,
	// with a LF or a CRLF line end.
	docSepRe = regexp.MustCompile(`(?m)^---[ \t]*\r?$`)
)

// Deployer runs the apply phases. Applier carries the runner + writers.
type Deployer struct {
	Paths   *config.Paths
	Applier *kapply.Applier
	// Stderr receives the [error]/[warn]/[debug] lines (default os.Stderr).
	Stderr io.Writer
	// RequireStamp makes Apply and ApplyFiltered check the build stamp of
	// the artifact (build.CheckStamp) before they apply it. lo deploy sets
	// it. The CAPI status hook of the operator does not: it runs in the
	// operator image, which has no checkout to compare.
	RequireStamp bool
	// Runner runs the git calls of the stamp check. nil =
	// execx.NewRunner(Paths).
	Runner execx.Runner
	// LoVersion is the version of the lo that runs (assets.Version()), for
	// the stamp check. lo deploy sets it with RequireStamp.
	LoVersion string
}

// checkStamp is the check of the build stamp when RequireStamp is set
// (bash: the stamp switch of main::deploy). It checks the copy raw that
// passed the keys-only check, the copy that the apply gets.
func (d *Deployer) checkStamp(ctx context.Context, domain, artifact string, raw []byte) error {
	if !d.RequireStamp {
		return nil
	}
	return build.CheckStamp(ctx, build.StampCheck{
		Paths: d.Paths, Runner: d.Runner, Domain: domain,
		Artifact: artifact, Content: raw, LoVersion: d.LoVersion, Stderr: d.stderr(),
	})
}

func (d *Deployer) stderr() io.Writer {
	if d.Stderr != nil {
		return d.Stderr
	}
	return os.Stderr
}

// HasObjects reports whether a YAML stream contains at least one kubernetes
// object (bash: deploy::_has_objects). Empty streams (zero docs, comments
// only, whitespace, or only `---` separators) report false — used to skip
// `kubectl apply` gracefully, which fails with "error: no objects passed to
// apply" on an empty stream (a label-filtered subset that excludes
// everything is a legitimate workflow).
func HasObjects(stream string) bool {
	return hasObjectsRe.MatchString(stream)
}

// ParseLabel splits the -l/--label value into key and value (bash:
// main::deploy's ${label%%=*} / ${label#*=} guard). Prints the [error] line
// and returns ErrHandled on a missing '=', an empty key or an empty value.
func ParseLabel(stderr io.Writer, label string) (key, value string, err error) {
	key, value, found := strings.Cut(label, "=")
	if !found || key == "" || value == "" {
		ui.ErrorTo(stderr, "invalid --label '%s' — expected key=value (e.g. lok8s.dev/name=zitadel)", label)
		return "", "", ErrHandled
	}
	return key, value, nil
}

// Apply applies the domain's single artifact (bash: deploy::apply). Bash's
// errexit is ACTIVE on this path: the first failing kubectl apply exits the
// whole `lo` with kubectl's status — returned here as *ExitError.
//
// It reads the artifact once and checks that copy for the keys-only marker
// (build.ReadCheckedArtifact): an artifact with the marker, or one that
// cannot be read or does not parse, is refused before kubectl runs. Both
// phases apply the copy that passed the check, not the file, which can
// change after the check. With RequireStamp, it then compares the build
// stamp with that copy and the checkout (build.CheckStamp), and refuses
// the artifact on the first difference, also before kubectl runs.
func (d *Deployer) Apply(ctx context.Context, domain string) error {
	if domain == "" {
		domain = os.Getenv("DOMAIN_NAME")
		if domain == "" {
			domain = "lok8s.dev"
		}
	}
	artifact := filepath.Join(d.Paths.Clusters, domain, "artifacts.yaml")
	if !fsutil.FileExists(artifact) {
		ui.ErrorTo(d.stderr(), "no artifact for %s: %s — run 'lo build' first", domain, artifact)
		return ErrHandled
	}
	raw, err := build.ReadCheckedArtifact(d.stderr(), domain, artifact)
	if err != nil {
		return err
	}
	if err := d.checkStamp(ctx, domain, artifact, raw); err != nil {
		return err
	}
	ui.DebugTo(d.stderr(), "Deploying %s from %s", domain, artifact)
	return d.applyManifest(ctx, domain, string(raw), true)
}

// ApplyFiltered applies only the resources in the domain artifact carrying
// <labelKey>=<labelValue> (bash: deploy::apply_filtered). The key is used
// verbatim: a bare key (app) or a namespaced one (lok8s.dev/name).
// Selective deploy is user opt-in — it requires kustomize `labels:` (or
// metadata.labels) on the targets to address. The artifact is read once and
// checked as Apply checks it, the build stamp too (RequireStamp); the
// subset comes from the copy that passed the check.
//
// Bash runs the subset apply as `deploy::_apply … || rc=$?`, which SUSPENDS
// errexit inside it: a failing kubectl apply there is logged and the phase
// sequence continues, and the function's status is the scoped wait's
// (always 0). Reproduced as-is — bash wins — see the package README note
// in the port report.
func (d *Deployer) ApplyFiltered(ctx context.Context, domain, labelKey, labelValue string) error {
	// Validate key/value (the bash interpolated them into a yq expression).
	if !labelKeyRe.MatchString(labelKey) || !labelValueRe.MatchString(labelValue) {
		ui.ErrorTo(d.stderr(), "Invalid label selector: key and value must be alphanumeric with . _ - (key may also contain /)")
		return ErrHandled
	}
	artifact := filepath.Join(d.Paths.Clusters, domain, "artifacts.yaml")
	if !fsutil.FileExists(artifact) {
		ui.ErrorTo(d.stderr(), "no artifact for %s: %s — run 'lo build' first", domain, artifact)
		return ErrHandled
	}
	raw, err := build.ReadCheckedArtifact(d.stderr(), domain, artifact)
	if err != nil {
		return err
	}
	if err := d.checkStamp(ctx, domain, artifact, raw); err != nil {
		return err
	}

	// Filter the checked copy by the (full) label key = value.
	subset, err := selectDocs(string(raw), func(doc *yaml.Node) bool {
		lbl := yqsem.MapGet(yqsem.MapGet(yqsem.MapGet(doc, "metadata"), "labels"), labelKey)
		// yq `==` compares a scalar's TEXT: an unquoted `true` or `1` label
		// matches "true"/"1" (verified against the pinned yq of .bin/b.yaml).
		return lbl != nil && lbl.Kind == yaml.ScalarNode && lbl.Tag != "!!null" && lbl.Value == labelValue
	})
	if err != nil {
		ui.ErrorTo(d.stderr(), "cannot select the objects of %s: %v", artifact, err)
		return ErrHandled
	}
	if !HasObjects(subset) {
		ui.WarnTo(d.stderr(), "no objects match %s=%s in %s", labelKey, labelValue, artifact)
		return nil
	}
	ui.DebugTo(d.stderr(), "Deploying %s subset (%s=%s)", domain, labelKey, labelValue)
	return d.applyManifest(ctx, fmt.Sprintf("%s (%s=%s)", domain, labelKey, labelValue), subset, false)
}

// applyManifest applies a manifest in two phases (bash: deploy::_apply).
// The caller gives the copy of the artifact that passed the keys-only
// check (or the subset of that copy); no phase reads the file. Empty
// streams are a graceful no-op.
//
//	Phase 1: extract + apply CustomResourceDefinitions, then wait for them
//	         to become Established. Server-side apply — large CRDs (CNPG,
//	         CAPI) exceed the client-side last-applied annotation limit.
//	Phase 2: apply the whole stream (re-applying the CRDs server-side is a
//	         no-op), then wait for the stream's own Deployments/DaemonSets/
//	         StatefulSets to become ready (scoped to the manifest). Best-
//	         effort — a readiness timeout is a ⚠, never fatal.
//
// abortOnError is the errexit state of the calling bash path: active on
// deploy::apply (a failing apply exits with kubectl's status), suspended on
// deploy::apply_filtered (failures are logged, the sequence continues).
func (d *Deployer) applyManifest(ctx context.Context, label, manifest string, abortOnError bool) error {
	if !HasObjects(manifest) {
		ui.DebugTo(d.stderr(), "No objects for %s, skipping apply", label)
		return nil
	}

	// Phase 1: CRDs first (subset small enough to stay a string).
	crds, err := selectDocs(manifest, func(doc *yaml.Node) bool {
		return yqsem.OrNull(yqsem.MapGet(doc, "kind"), "") == "CustomResourceDefinition"
	})
	if err != nil {
		ui.ErrorTo(d.stderr(), "cannot select the CRDs of %s: %v", label, err)
		return ErrHandled
	}
	if HasObjects(crds) {
		ui.DebugTo(d.stderr(), "Applying CRDs for %s", label)
		if _, rc := d.Applier.Apply(ctx, label+" crds", crds); rc != 0 && abortOnError {
			return &ExitError{Code: rc}
		}
		d.waitCRDs(ctx, crds)
	}

	// Phase 2: apply the rest + scoped wait-ready — both from the manifest.
	ui.DebugTo(d.stderr(), "Applying resources for %s", label)
	if _, rc := d.Applier.Apply(ctx, label, manifest); rc != 0 && abortOnError {
		return &ExitError{Code: rc}
	}
	_ = d.Applier.WaitReady(ctx, label, 120, manifest)
	return nil
}

// waitCRDs waits for each CRD in the stream to become Established (bash:
// deploy::wait_crds): `kubectl wait --for=condition=Established
// crd/<name> --timeout=60s` per name, stderr discarded, a failure is a
// warning. kubectl's stdout ("… condition met") passes through.
func (d *Deployer) waitCRDs(ctx context.Context, crds string) {
	for _, doc := range splitDocs(crds) {
		var n yaml.Node
		if yaml.Unmarshal([]byte(doc), &n) != nil {
			continue
		}
		name := yqsem.OrNull(yqsem.Lookup(&n, "metadata", "name"), "")
		if name == "" {
			continue
		}
		ui.DebugTo(d.stderr(), "Waiting for CRD: %s", name)
		err := d.Applier.Runner.Run(ctx, execx.Cmd{
			Name:   "kubectl",
			Args:   []string{"wait", "--for=condition=Established", "crd/" + name, "--timeout=60s"},
			Stdout: d.Applier.Stdout,
			Stderr: io.Discard,
		})
		if err != nil {
			ui.WarnTo(d.stderr(), "CRD %s not established within timeout", name)
		}
	}
}

// splitDocs splits a YAML stream on its document separators, dropping
// docs with no content (bash: yq's document iteration).
func splitDocs(stream string) []string {
	var docs []string
	for _, doc := range docSepRe.Split(stream, -1) {
		if strings.TrimSpace(doc) == "" {
			continue
		}
		docs = append(docs, doc)
	}
	return docs
}

// selectDocs is `yq 'select(<pred>)'` over the stream: the RAW text of every
// document whose parsed root satisfies pred, joined by `---` lines. Raw
// text (not a re-marshal) so the applied bytes are the artifact's own: each
// document keeps its bytes up to the next separator, and lo adds only the
// separator lines. A document that is followed by a separator ends in a
// newline; the last one of the stream keeps its end as it is (with no
// final newline, a last `|+` block scalar has no final newline either).
//
// A part between two separators that holds more than one YAML document (a
// `---` line with more text on it, such as `--- # note`) is an error: its
// raw text would carry the documents after the first one, which pred did
// not see.
func selectDocs(stream string, pred func(doc *yaml.Node) bool) (string, error) {
	var kept []string
	for i, doc := range splitDocs(stream) {
		dec := yaml.NewDecoder(strings.NewReader(doc))
		var n yaml.Node
		if dec.Decode(&n) != nil {
			continue
		}
		var more yaml.Node
		if err := dec.Decode(&more); !errors.Is(err, io.EOF) {
			return "", fmt.Errorf("part %d of the stream holds more than one YAML document (a \"---\" line with more text on it): lo splits a stream only at the lines that are \"---\"", i+1)
		}
		root := yqsem.Deref(&n)
		if root == nil || !pred(root) {
			continue
		}
		kept = append(kept, strings.TrimPrefix(doc, "\n"))
	}
	return strings.Join(kept, "---\n"), nil
}
