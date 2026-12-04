package bootstrap

// dryrun.go — `--dry-run`, `--render-dir`, `--no-diff` and `--only` for
// `lo bootstrap` and `lo provision --bootstrap` (bash: bootstrap::_run_dry,
// bootstrap::_dry_run_one, bootstrap::_select_only).
//
// A real run re-applies every spec.bootstrap entry with `kubectl apply
// --server-side --force-conflicts`, which silently overwrites live drift in
// unrelated addons. The dry run renders every entry exactly as the real run
// would (the same value stack, envsubst, khelm, patches and ordering) and
// applies NOTHING: it writes the manifests into the render dir and asks the
// API server for a server-side diff (`kubectl diff --server-side
// --force-conflicts`, a read-only dry run on the server) per entry.
//
// The entries run SEQUENTIALLY in a deterministic topological order (the
// lowest spec index among the ready entries first), not through the
// parallel scheduler: piped output is a contract, so the report must come
// out in the same order on every run and on both implementations.

import (
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"sort"
	"strconv"
	"strings"

	"github.com/kernpilot/lok8s/internal/addons"
	"github.com/kernpilot/lok8s/internal/driver"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/fsutil"
	"github.com/kernpilot/lok8s/internal/kapply"
	"github.com/kernpilot/lok8s/internal/ui"
	"gopkg.in/yaml.v3"
)

// Options are the run modes a CLI invocation selects (the flags of
// `lo bootstrap` and `lo provision --bootstrap`). The zero value is the
// plain apply.
type Options struct {
	// DryRun renders every entry and applies nothing. The exit code is 0
	// when nothing would change, 1 when something would, 2 on an error.
	DryRun bool
	// RenderDir receives one file per entry: NN-<entry>.yaml with the
	// rendered manifests and, unless NoDiff, NN-<entry>.diff with the
	// server-side diff. Created when missing; existing files are
	// overwritten, nothing else in it is touched. Dry run only.
	RenderDir string
	// NoDiff skips the kubectl diff of a dry run: render only, no cluster
	// access at all (the hosted-cluster probe is skipped too).
	NoDiff bool
	// Only restricts the run (real or dry) to the named entries, matched
	// against the entry name (the `name:` override when set), the key as
	// written in spec.bootstrap (`./targets/flux`) or the addon directory
	// name. dependsOn is NOT expanded: a dependency that is not named is
	// not applied. An unknown name is an error that lists the valid names.
	Only []string
	// AllowGenerators runs the addon's own executable code in a dry run
	// (an exec plugin other than lok8s' two built-ins, a KRM exec or
	// container function, a remote base, a `bash:` secrets generator) as
	// trusted, with the side effects of a real run (default off: refused at
	// the render boundary, internal/addons/dryrun.go). lo's own writes stay
	// suppressed either way. No effect outside --dry-run.
	AllowGenerators bool
	// IgnoreNondeterministic diffs a dry run's entries without the objects
	// that differ between the entry's two renders (regenerated on every
	// apply, e.g. Cilium's CA and TLS Secrets): the verdict is 0 when only
	// they differ. They are still listed. No effect outside --dry-run.
	IgnoreNondeterministic bool
	// WithRestore includes restore.d in an --only run (default off:
	// --only skips restore.d and, on a real run, warns loudly when it is
	// non-empty — restoring a wildcard TLS Secret matters for more than
	// the addon named, e.g. keeping cert-manager from ACME-reissuing and
	// hitting the Let's Encrypt rate limit). No effect without --only.
	WithRestore bool
	// SkipClientSideOwned leaves each object whose fields a client-side
	// writer owns out of the apply, and a dry run out of the diff
	// (clientside.go). Default off: the apply takes such an object, and
	// lo names the fields that the apply drops.
	SkipClientSideOwned bool
	// AllowUnpinnedSubmodules renders the submodules of the project as they
	// are on disk when one is not at the commit that the project pins, or
	// has changes (submodules.go). Default off: the run stops before the
	// render, except on a kind cluster, which only warns.
	AllowUnpinnedSubmodules bool
}

// ErrDryRunDiffers is the dry run's "something would change" exit (rc 1).
// The per-entry lines already said what, so it prints nothing.
var ErrDryRunDiffers = ui.Handled(fmt.Errorf("bootstrap dry-run: entries would change"))

// dryRunStatus is one entry's verdict, the status word of its report line.
type dryRunStatus string

const (
	dryUnchanged dryRunStatus = "unchanged" // diff rc 0
	dryDiffers   dryRunStatus = "differs"   // diff rc 1, a completed diff
	// dryInconclusive: the dry run could not assess the entry. Printed
	// with its reason: "inconclusive (needs-crd)" — the race-class stderr
	// raceRe matches (applyone.go), an earlier entry's CRD/webhook has not
	// landed in THIS read-only probe yet (a sequential dry run never
	// establishes CRDs); "inconclusive (chart dependencies not vendored)" —
	// the ChartRenderer gate refused a local chart whose dependencies khelm
	// may build (internal/render/chartgate.go); "inconclusive (Helm hooks
	// not diffed)" — the real run creates Helm hooks again, and the dry run
	// does not read their live copies (helmhooks.go). It does NOT count as
	// "differs": it is its own summary field, and it forces the run's exit
	// to 2 (an assessment that could not be completed), like an error.
	dryInconclusive dryRunStatus = "inconclusive"
	dryRendered     dryRunStatus = "rendered" // --no-diff: rendered, not diffed
	drySkipped      dryRunStatus = "skipped"  // the real run would skip it too
	dryError        dryRunStatus = "error"    // render or diff failed
)

// dryResult is one entry's dry-run outcome.
type dryResult struct {
	status dryRunStatus
	// changed and added are the objects the diff reports as modified and
	// as new; counted is false when the diff text carried no file headers
	// (an external diff tool), so the counts are not printed.
	changed, added int
	counted        bool
	// nonRepeatable marks an entry whose render generated secret material
	// in memory (the secrets plugin's report: a value the store lacks, a CA
	// CAROOT lacks): the next REAL run generates different bytes, so this
	// entry's rendered manifest — and whatever its diff reported —
	// describes a result the real run will not reproduce verbatim.
	nonRepeatable bool
	// reason is the inconclusive status's reason (needs-crd, chart
	// dependencies not vendored).
	reason string
	// nondeterministic lists the objects whose content differed between the
	// entry's two renders (a chart that mints a CA or TLS material on every
	// render): every apply regenerates them.
	nondeterministic []string
	// partial is the KRM hint: a KRM function the entry declares (kustomize
	// skips an exec function in a dry run without an error), or a reference
	// outside the project or a remote one that the hint did not read.
	partial addons.KRMHint
	// clientSide counts the live objects whose fields a client-side writer
	// owns (clientside.go); leftOut: --skip-client-side-owned left them
	// out of the diff.
	clientSide int
	leftOut    bool
	// hooksRecreated and hooksLeftOut count the Helm hooks that the real
	// run creates again and leaves out (helmhooks.go): the dry run diffs
	// the render without them.
	hooksRecreated, hooksLeftOut int
}

// Inconclusive reasons.
const (
	reasonNeedsCRD        = "needs-crd"
	reasonChartDepsVendor = "chart dependencies not vendored"
	// reasonHooksNotDiffed: the real run creates Helm hooks again, and the
	// dry run does not read their live copies (helmhooks.go). A live
	// object without the annotation helm.sh/hook gets the apply in place,
	// and the diff does not show it.
	reasonHooksNotDiffed = "Helm hooks not diffed"
)

// selectOnly keeps the entries named in only (bash: bootstrap::_select_only).
// A name matches the entry identity (the `name:` override when set, else
// the basename / map key), the key as written in spec.bootstrap
// (`./targets/flux`) or the addon directory's name, so a renamed framework
// addon answers to each. The key also tells apart a target and an addon
// with the same basename. The sub-DAG keeps only the edges among the kept
// entries: dependsOn is not expanded.
func selectOnly(stderr io.Writer, nodes []*node, only []string) ([]*node, error) {
	keep := make([]bool, len(nodes))
	for _, want := range only {
		found := false
		for i, nd := range nodes {
			if nd.entry.Name == want || nd.entry.Key == want || filepath.Base(nd.entry.Dir) == want {
				keep[i] = true
				found = true
			}
		}
		if !found {
			return nil, planError(stderr, "bootstrap: --only: unknown entry '%s' (valid: %s)", want, strings.Join(entryNames(nodes), ", "))
		}
	}
	warnOmittedPrereqs(stderr, nodes, keep)
	return subset(nodes, keep), nil
}

// warnOmittedPrereqs names, before anything applies, every prerequisite a
// --only selection left out: dependsOn is deliberately NOT expanded (the
// selected entry runs without waiting for it), but applying it blind — with
// no word that its dependency never ran — hides exactly the ordering bug
// --only exists to let an operator rule out by hand.
func warnOmittedPrereqs(stderr io.Writer, nodes []*node, keep []bool) {
	for i, nd := range nodes {
		if !keep[i] {
			continue
		}
		for _, dep := range nd.entry.Deps {
			if dep == "" {
				continue
			}
			for j, other := range nodes {
				if other.entry.Name == dep && !keep[j] {
					ui.WarnTo(stderr, "bootstrap: --only: %s depends on %s, which is not selected — dependsOn is not expanded, applying only the named entries", nd.entry.Name, dep)
				}
			}
		}
	}
}

// entryNames lists the entry identities in spec order, each once.
func entryNames(nodes []*node) []string {
	var names []string
	seen := map[string]bool{}
	for _, nd := range nodes {
		if !seen[nd.entry.Name] {
			seen[nd.entry.Name] = true
			names = append(names, nd.entry.Name)
		}
	}
	return names
}

// subset builds fresh scheduler nodes for the kept entries, with the
// effective edges restricted to the kept set, and re-derives the per-entry
// scheduler fields. A subset of a DAG is a DAG, so no cycle check.
func subset(nodes []*node, keep []bool) []*node {
	remap := map[int]int{}
	var out []*node
	for i, nd := range nodes {
		if keep[i] {
			remap[i] = len(out)
			out = append(out, &node{entry: nd.entry, deps: map[int]bool{}})
		}
	}
	for i, nd := range nodes {
		if !keep[i] {
			continue
		}
		for pi := range nd.deps {
			if j, ok := remap[pi]; ok {
				out[remap[i]].deps[j] = true
			}
		}
	}
	deriveEdges(out)
	return out
}

// topoOrder is the sequential dry-run order: the lowest spec index among
// the entries whose effective deps are done, repeated (the order the
// scheduler's launch loop takes with one slot and no failures).
func topoOrder(nodes []*node) []int {
	done := make([]bool, len(nodes))
	order := make([]int, 0, len(nodes))
	for len(order) < len(nodes) {
		picked := -1
		for i, nd := range nodes {
			if done[i] {
				continue
			}
			ready := true
			for _, d := range nd.edeps {
				if !done[d] {
					ready = false
					break
				}
			}
			if ready {
				picked = i
				break
			}
		}
		if picked < 0 {
			break // unreachable after planDAG's cycle check
		}
		done[picked] = true
		order = append(order, picked)
	}
	return order
}

// runDryRun renders (and diffs) every entry in topological order and
// prints one report line per entry plus a summary (bash:
// bootstrap::_run_dry). A report line names the entry by its entry name,
// which --only accepts (#281); when two entries of the run share the name
// (a tolerated basename collision), the line adds the key as written,
// `rook-ceph (./targets/rook-ceph)`, which selects that one entry. Only the
// render-dir files carry the NN- order prefix. Off a terminal the lines are
// the plain contract;
// on a terminal the status word is painted. restoreD is the already-computed
// restore.d pseudo-entry (nil when there was nothing to restore, or --only
// narrowed the run — restore.d is out of scope either way; see Apply).
func (e *Engine) runDryRun(ctx context.Context, nodes []*node, base Job, restoreD *dryResult) error {
	// --render-dir is prepared earlier now (applyIsolated, BEFORE the
	// restore.d preview — item G): restore.d's own diffManifest call
	// needs a writable, already-owned directory too, and used to run
	// before this ever created one.
	stdout, stderr := e.stdout(), e.stderr()
	order := topoOrder(nodes)
	width := max(len(strconv.Itoa(len(order))), 2)
	counts := map[dryRunStatus]int{}
	total, nondeterministic := 0, 0
	sameName := map[string]int{}
	for _, nd := range nodes {
		sameName[nd.entry.Name]++
	}
	if restoreD != nil {
		total++
		counts[restoreD.status]++
		fmt.Fprintf(stdout, "bootstrap dry-run: restore.d: %s\n", restoreD.render(ui.For(stdout)))
	}
	for pos, i := range order {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		nd := nodes[i]
		job := base
		job.Name, job.Dir, job.Inline, job.EnvLines = nd.entry.Name, nd.entry.Dir, nd.entry.Inline, nd.entry.EnvLines
		// Never a wait, never a heal: a dry run reads, so Force is dropped
		// on purpose even when the caller passed --force.
		job.Wait, job.Force, job.NonInteractive = false, false, true
		stem := fmt.Sprintf("%0*d-%s", width, pos+1, nd.entry.Name)
		label := nd.entry.Name
		if sameName[label] > 1 {
			label += " (" + nd.entry.Key + ")"
		}
		res := e.dryRunOne(ctx, job, stem)
		total++
		counts[res.status]++
		nondeterministic += len(res.nondeterministic)
		fmt.Fprintf(stdout, "bootstrap dry-run: %s: %s\n", label, res.render(ui.For(stdout)))
		for _, obj := range res.nondeterministic {
			fmt.Fprintf(stdout, "bootstrap dry-run: %s: non-deterministic (regenerated on every apply): %s\n", label, obj)
		}
	}
	// Review round 2, item F: inconclusive (needs-crd) is counted
	// SEPARATELY from differs now — it proves nothing either way, so
	// folding it into "differs" would overstate what the run actually
	// found. Both it and errors move the exit to 2 (below).
	fmt.Fprintf(stdout, "bootstrap dry-run: entries=%d unchanged=%d differs=%d rendered=%d skipped=%d inconclusive=%d errors=%d nondeterministic=%d\n",
		total, counts[dryUnchanged], counts[dryDiffers], counts[dryRendered], counts[drySkipped], counts[dryInconclusive], counts[dryError], nondeterministic)
	if e.Options.RenderDir != "" {
		fmt.Fprintf(stderr, "bootstrap dry-run: files under %s\n", e.Options.RenderDir)
	}
	switch {
	case counts[dryError] > 0 || counts[dryInconclusive] > 0:
		return &driver.ExitError{Code: 2, Err: ui.Handled(fmt.Errorf("bootstrap dry-run: %d entries failed or inconclusive", counts[dryError]+counts[dryInconclusive]))}
	case counts[dryDiffers] > 0:
		return ErrDryRunDiffers
	}
	return nil
}

// render is the report's status field: the word (an inconclusive one with
// its reason), then `changed=N new=M` for a diff that was counted, then the
// marks: `(non-deterministic: N)` (objects regenerated on every apply,
// listed on their own lines), `(client-side owned: N)` or `(client-side
// owned, left out: N)` (live objects whose fields a client-side writer
// owns, named on [warn] lines), `(Helm hooks: N re-created, M left out)`
// (the hooks that the diff leaves out, helmhooks.go; not on "rendered"),
// `(non-repeatable)`
// (the render generated
// secret material), `(partial: KRM function skipped)` or `(partial: a
// reference outside the project was not inspected)`.
func (r dryResult) render(s ui.Style) string {
	word := string(r.status)
	if r.status == dryInconclusive {
		reason := r.reason
		if reason == "" {
			reason = reasonNeedsCRD
		}
		word = "inconclusive (" + reason + ")"
	}
	switch r.status {
	case dryUnchanged:
		word = s.Dim(word)
	case dryDiffers, dryInconclusive:
		word = s.Warn(word)
	case dryError:
		word = s.Bold(word)
	}
	if r.status == dryDiffers && r.counted {
		word = fmt.Sprintf("%s changed=%d new=%d", word, r.changed, r.added)
	}
	if n := len(r.nondeterministic); n > 0 {
		word += fmt.Sprintf(" (non-deterministic: %d)", n)
	}
	switch {
	case r.clientSide > 0 && r.leftOut:
		word += fmt.Sprintf(" (client-side owned, left out: %d)", r.clientSide)
	case r.clientSide > 0:
		word += fmt.Sprintf(" (client-side owned: %d)", r.clientSide)
	}
	// No mark on "rendered" (--no-diff): a gate that renders each entry
	// reads that word alone.
	if r.hooksRecreated+r.hooksLeftOut > 0 && r.status != dryRendered {
		word += fmt.Sprintf(" (Helm hooks: %d re-created, %d left out)", r.hooksRecreated, r.hooksLeftOut)
	}
	if r.nonRepeatable {
		word += " (non-repeatable)"
	}
	switch r.partial {
	case addons.KRMFunction:
		word += " (partial: KRM function skipped)"
	case addons.KRMUnread:
		word += " (partial: a reference outside the project was not inspected)"
	}
	return word
}

// dryRunOne renders ONE entry and diffs it against the cluster (bash:
// bootstrap::_dry_run_one). The skips are the real run's (the hosted
// platform-owned addons, the KubeOne cilium/ccm defer), so the report names
// what the real run would not touch either; then the entry's env is
// checked: it may not set lo's own variables (addons.IsProtectedEnv).
//
// The entry renders TWICE: an object whose content differs between the two
// renders is regenerated on every apply (a chart that mints a CA or TLS
// material per render, Cilium's for example), so the report lists it as
// non-deterministic. The diff is honest by default (those objects differ on
// the cluster, every apply rotates them); --ignore-nondeterministic diffs
// without them. The secrets plugin keeps what it generated in the run store,
// so its values are the same in both renders.
//
// Before the diff, the check of the field managers (clientside.go) names
// each live object whose fields a client-side writer owns: kubectl diff
// does not show what the apply drops of these fields, so the entry counts
// as "differs" when the diff finds no change. --skip-client-side-owned
// diffs without these objects, as the real run applies without them.
//
// The diff leaves out the Helm hooks that the real run creates again or
// leaves out (helmhooks.go), and the line of the entry counts them. The
// dry run does not read the live copies of the hooks that the real run
// creates again, so it cannot see a live object without the annotation
// helm.sh/hook, which the real run applies in place: an entry with such
// hooks is "inconclusive (Helm hooks not diffed)" when the diff finds no
// other change.
func (e *Engine) dryRunOne(ctx context.Context, job Job, stem string) dryResult {
	stderr := e.stderr()
	if reason, skip := e.skipReason(job); skip {
		fmt.Fprintln(stderr, reason)
		return dryResult{status: drySkipped}
	}
	env := jobEnv(job)
	if v := addons.ProtectedEnvOverride(env); v != "" {
		ui.ErrorTo(stderr, "bootstrap: %s: env: may not set %s (reserved for lo)", job.Name, v)
		return dryResult{status: dryError}
	}
	ui.DebugTo(stderr, "bootstrap: rendering %s", job.Name)
	// The secrets plugin reports what it generated or updated in the run
	// store, and the chart gate the charts it refused, to the boundary's
	// report file.
	if err := e.boundary.ResetReport(); err != nil {
		ui.ErrorTo(stderr, "bootstrap: dry-run report: %v", err)
		return dryResult{status: dryError}
	}
	partial := addons.KRMNone
	if !e.Options.AllowGenerators {
		partial = addons.KRMFunctionHint(job.Dir, e.Paths.Base, e.Paths.Lok8s)
	}
	renderOnce := func() (string, error) {
		return addons.RenderDryRun(ctx, e.Paths, e.Runner, stderr, job.Dir, job.Kind, job.Provider, job.Inline, env, e.boundary, e.Options.AllowGenerators)
	}
	rendered, err := renderOnce()
	var second string
	if err == nil {
		second, err = renderOnce()
	}
	report := e.boundary.ReadReport()
	for _, m := range report.Generated {
		ui.DebugTo(stderr, "bootstrap: %s: generated in the dry run: %s", job.Name, m)
	}
	nonRepeatable := len(report.Generated) > 0
	if len(report.UnvendoredCharts) > 0 {
		return dryResult{status: dryInconclusive, reason: reasonChartDepsVendor, nonRepeatable: nonRepeatable, partial: partial}
	}
	if err != nil {
		// The render (or kustomize, or a plugin) already said WHY on stderr;
		// the cause stays on a debug line (bash prints the same lines).
		ui.DebugTo(stderr, "bootstrap: %s: %v", job.Name, err)
		ui.ErrorTo(stderr, "bootstrap: render failed for %s", job.Name)
		return dryResult{status: dryError, nonRepeatable: nonRepeatable, partial: partial}
	}
	nondeterministic, err := nondeterministicObjects(rendered, second)
	if err != nil {
		ui.ErrorTo(stderr, "bootstrap: %s: cannot compare the two renders: %v", job.Name, err)
		return dryResult{status: dryError, nonRepeatable: nonRepeatable, partial: partial}
	}
	// The diff input holds the exact bytes of the render, as the apply
	// sends them (applyOne): a last value in a block with the indicator |+
	// keeps its final line breaks also at the end of the render. The file
	// of --render-dir gets the render with one trailing newline, like the
	// bash `printf '%s\n' "${rendered}"` of a command substitution: the
	// files must match byte for byte.
	diffInput := rendered
	rendered = strings.TrimRight(rendered, "\n") + "\n"
	var without []string
	if e.Options.IgnoreNondeterministic && len(nondeterministic) > 0 {
		if diffInput, err = withoutObjects(diffInput, nondeterministic); err != nil {
			ui.ErrorTo(stderr, "bootstrap: %s: %v", job.Name, err)
			return dryResult{status: dryError, nonRepeatable: nonRepeatable, partial: partial}
		}
		without = append(without, "its non-deterministic objects")
	}
	// The Helm hooks (helmhooks.go): the real run creates some of them
	// again and leaves the others out, so the diff leaves both out. The dry
	// run reads and deletes nothing for the hooks.
	plan, ok := planHooks(stderr, job.Name, rendered)
	if !ok {
		return dryResult{status: dryError, nonRepeatable: nonRepeatable, partial: partial}
	}
	if drop := append(slices.Clone(plan.recreate), plan.leftOut...); len(drop) > 0 {
		if diffInput, err = withoutObjects(diffInput, drop); err != nil {
			// The error of the YAML decoder can quote a value: fixed text.
			ui.ErrorTo(stderr, "bootstrap: %s: cannot take the Helm hooks out of the diff input", job.Name)
			return dryResult{status: dryError, nonRepeatable: nonRepeatable, partial: partial}
		}
		without = append(without, "its Helm hooks")
	}
	// The check of the field managers reads the cluster: not with
	// --no-diff, and not for an input with no object.
	var csa csaCheck
	if !e.Options.NoDiff && strings.TrimSpace(diffInput) != "" {
		var ok bool
		if csa, ok = e.clientSideBefore(ctx, stderr, job.Name, job.Kubeconfig, diffInput); !ok {
			return dryResult{status: dryError, nonRepeatable: nonRepeatable, partial: partial}
		}
		if csa.leftOut > 0 {
			diffInput = csa.manifest
			without = append(without, "the objects of a client-side writer")
		}
	}
	res := e.diffManifest(ctx, job.Kubeconfig, rendered, diffInput, stem, job.Name, strings.Join(without, " and "))
	// A read that failed is news only when the diff worked: a diff that
	// failed reports the cluster error itself.
	if csa.readFailed != 0 && (res.status == dryUnchanged || res.status == dryDiffers) {
		ui.WarnTo(stderr, "%s", csaReadFailedText(job.Name, csa.readFailed))
	}
	if len(csa.objects) > 0 && res.status == dryUnchanged {
		res.status = dryDiffers
	}
	if len(plan.recreate) > 0 && res.status == dryUnchanged {
		res.status, res.reason = dryInconclusive, reasonHooksNotDiffed
	}
	res.clientSide, res.leftOut = len(csa.objects)+csa.leftOut, csa.leftOut > 0
	res.hooksRecreated, res.hooksLeftOut = len(plan.recreate), len(plan.leftOut)
	res.nonRepeatable, res.partial, res.nondeterministic = nonRepeatable, partial, nondeterministic
	return res
}

// objectLabel names a rendered object: `<apiVersion> <kind> <namespace>/<name>`,
// or `<apiVersion> <kind> <name>` for a cluster-scoped one (bash:
// bootstrap::_nd_objects prints the same).
// The metadata is read with mapField: a key that is not a string (1: x)
// does not hide the name, as for scanHooks and the bash twin.
func objectLabel(doc map[string]any) string {
	meta, _ := mapField(doc, "metadata")
	name, ns := stringField(meta, "name"), stringField(meta, "namespace")
	if ns != "" {
		name = ns + "/" + name
	}
	return stringField(doc, "apiVersion") + " " + stringField(doc, "kind") + " " + name
}

// splitObjects decodes a rendered YAML stream into its objects, in order,
// each with its label and its canonical (re-encoded) content
// (decodeObject: a key twice in a map keeps its last value). docs keeps
// each document as the render wrote it.
func splitObjects(stream string) (labels []string, content map[string]string, docs map[string]*yaml.Node, err error) {
	content, docs = map[string]string{}, map[string]*yaml.Node{}
	dec := yaml.NewDecoder(strings.NewReader(stream))
	for {
		var node yaml.Node
		if err := dec.Decode(&node); err != nil {
			if errors.Is(err, io.EOF) {
				return labels, content, docs, nil
			}
			return nil, nil, nil, err
		}
		m, isObject, err := decodeObject(&node)
		if err != nil {
			return nil, nil, nil, err
		}
		if !isObject {
			continue
		}
		raw, err := yaml.Marshal(m)
		if err != nil {
			return nil, nil, nil, err
		}
		label := objectLabel(m)
		if _, seen := content[label]; !seen {
			labels = append(labels, label)
		}
		content[label] = string(raw)
		n := node
		docs[label] = &n
	}
}

// errUnreadableObject is the error of a document that is a map that lo
// cannot decode, also with the last value of each key (a key that is a
// list, for example). kubectl cannot read it either. Fixed text: the error
// of the YAML decoder can quote a value.
var errUnreadableObject = errors.New("a document of the manifest is a map that lo cannot read")

// decodeObject decodes one document of a rendered stream. isObject is
// false for a document that is not a map with the plain map tag (an empty
// document, a list, a scalar, a map with a tag of its own), as the bash
// twin selects with yq (tag == "!!map"). A key that a map holds more than
// once keeps its last value: kubectl reads a manifest so
// (sigs.k8s.io/yaml), and the bash twin too (yq, then jq). yaml.v3 refuses
// such a map when it decodes it.
func decodeObject(doc *yaml.Node) (m map[string]any, isObject bool, err error) {
	root := doc
	if root.Kind == yaml.DocumentNode && len(root.Content) == 1 {
		root = root.Content[0]
	}
	if root.Kind != yaml.MappingNode || root.ShortTag() != "!!map" {
		return nil, false, nil
	}
	if err := lastKeyWins(root).Decode(&m); err != nil {
		return nil, false, errUnreadableObject
	}
	return m, true, nil
}

// ownTagMap reports whether doc is a map with a tag of its own
// (`--- !tag`). Bash twin: the kind and tag test of bootstrap::_csa_docs.
func ownTagMap(doc *yaml.Node) bool {
	root := doc
	if root.Kind == yaml.DocumentNode && len(root.Content) == 1 {
		root = root.Content[0]
	}
	return root.Kind == yaml.MappingNode && root.ShortTag() != "!!map"
}

// lastKeyWins is a copy of n in which each map keeps only the last pair of
// a key that it holds more than once. Two keys are the same when they
// have the same kind and text: the rule by which yaml.v3 refuses a key.
func lastKeyWins(n *yaml.Node) *yaml.Node {
	type key struct {
		kind  yaml.Kind
		value string
	}
	last := map[key]int{}
	if n.Kind == yaml.MappingNode {
		for i := 0; i+1 < len(n.Content); i += 2 {
			last[key{n.Content[i].Kind, n.Content[i].Value}] = i
		}
	}
	c := *n
	c.Content = make([]*yaml.Node, 0, len(n.Content))
	for i, child := range n.Content {
		if n.Kind == yaml.MappingNode {
			k := n.Content[i-i%2]
			if last[key{k.Kind, k.Value}] != i-i%2 {
				continue
			}
		}
		c.Content = append(c.Content, lastKeyWins(child))
	}
	return &c
}

// nondeterministicObjects lists the objects whose content differs between
// two renders of one entry, over the union of the objects of both renders:
// in the first render's order, then the objects only the second render has
// (in its order). An object only one render has is listed too.
func nondeterministicObjects(first, second string) ([]string, error) {
	labelsA, a, _, err := splitObjects(first)
	if err != nil {
		return nil, err
	}
	labelsB, b, _, err := splitObjects(second)
	if err != nil {
		return nil, err
	}
	var out []string
	for _, l := range labelsA {
		if other, ok := b[l]; !ok || other != a[l] {
			out = append(out, l)
		}
	}
	for _, l := range labelsB {
		if _, ok := a[l]; !ok {
			out = append(out, l)
		}
	}
	return out, nil
}

// withoutObjects is the rendered stream without the named objects (what
// --ignore-nondeterministic diffs). Empty when nothing is left.
func withoutObjects(stream string, drop []string) (string, error) {
	return filterObjects(stream, drop, false)
}

// onlyObjects is the rendered stream with the named objects only (the
// Helm hooks that lo reads; bash: bootstrap::_only_labels). Empty when
// none is there.
func onlyObjects(stream string, keep []string) (string, error) {
	return filterObjects(stream, keep, true)
}

// filterObjects keeps the objects of the stream whose label is in labels
// (keep), or the other objects (!keep), in the order of the stream. Each
// object keeps the final line breaks of its YAML: a last value in a block
// with the indicator |+ keeps its value (bash: the yq output, with the
// sentinel of the caller).
func filterObjects(stream string, labels []string, keep bool) (string, error) {
	named := map[string]bool{}
	for _, l := range labels {
		named[l] = true
	}
	order, _, docs, err := splitObjects(stream)
	if err != nil {
		return "", err
	}
	var parts []string
	for _, l := range order {
		if named[l] != keep {
			continue
		}
		raw, err := marshalYAML(docs[l])
		if err != nil {
			return "", err
		}
		if !strings.HasSuffix(raw, "\n") {
			raw += "\n"
		}
		parts = append(parts, raw)
	}
	return strings.Join(parts, "---\n"), nil
}

func marshalYAML(n *yaml.Node) (string, error) {
	var b strings.Builder
	enc := yaml.NewEncoder(&b)
	enc.SetIndent(2)
	if err := enc.Encode(n); err != nil {
		return "", err
	}
	if err := enc.Close(); err != nil {
		return "", err
	}
	return b.String(), nil
}

// diffManifest writes one rendered manifest's dry-run outcome: <stem>.yaml
// to --render-dir (unless already written for a NoDiff caller — see below),
// then (unless --no-diff) a server-side `kubectl diff` against the live
// cluster, classified into the report's status vocabulary. Shared by
// dryRunOne (an addon) and dryRunRestoreD (the restore.d pseudo-entry) so
// both go through the exact same write-then-diff mechanics.
// label is the plain addon name (no "NN-" render-dir prefix) used in the
// error message, so it reads the same as the bash twin's — stem stays the
// render-dir file stem (the --render-dir path and nothing else). without
// names what the diff input is without (diffFailedText), "" for the full
// render.
func (e *Engine) diffManifest(ctx context.Context, kubeconfig, rendered, diffInput, stem, label, without string) dryResult {
	stderr := e.stderr()
	if e.Options.RenderDir != "" {
		if err := writeGuarded(filepath.Join(e.Options.RenderDir, stem+".yaml"), []byte(rendered), 0o600); err != nil {
			ui.ErrorTo(stderr, "bootstrap: --render-dir: %v", err)
			return dryResult{status: dryError}
		}
	}
	if e.Options.NoDiff {
		return dryResult{status: dryRendered}
	}
	// --ignore-nondeterministic or --skip-client-side-owned left nothing
	// to diff.
	if strings.TrimSpace(diffInput) == "" {
		if e.Options.RenderDir != "" {
			if err := writeGuarded(filepath.Join(e.Options.RenderDir, stem+".diff"), nil, 0o600); err != nil {
				ui.ErrorTo(stderr, "bootstrap: --render-dir: %v", err)
				return dryResult{status: dryError}
			}
		}
		return dryResult{status: dryUnchanged}
	}

	// The diff's stdout is the diff text. Its stderr goes to a buffer that
	// only the classification below reads: lo never prints it, at any exit
	// code and at any log level, because it can quote a value of the
	// manifest (see diffFailedText). The user defaults of kubectl are off
	// (execx.KubeRCOff): a kuberc cannot turn on --show-secrets for it.
	var out, errOut strings.Builder
	err := e.Runner.Run(ctx, execx.Cmd{
		Name:   "kubectl",
		Args:   []string{"--kubeconfig", kubeconfig, "diff", "--server-side", "--force-conflicts", "-f", "-"},
		Env:    []string{execx.KubeRCOff},
		Stdin:  strings.NewReader(diffInput),
		Stdout: &out, Stderr: &errOut,
	})
	rc := execx.ExitCode(err)
	errMsg := strings.TrimRight(errOut.String(), "\n")
	diff := out.String()
	if e.Options.RenderDir != "" {
		text := ""
		if strings.TrimRight(diff, "\n") != "" {
			text = strings.TrimRight(diff, "\n") + "\n"
		}
		if err := writeGuarded(filepath.Join(e.Options.RenderDir, stem+".diff"), []byte(text), 0o600); err != nil {
			ui.ErrorTo(stderr, "bootstrap: --render-dir: %v", err)
			return dryResult{status: dryError}
		}
	}
	// Review round 2, item F: classify the PROCESS RESULT directly, no
	// stdout-shape heuristic — the old "`--- ` header or it's an error"
	// rule broke KUBECTL_EXTERNAL_DIFF (a `diff -q` exits 1 on a real
	// difference with NO header at all, and was misclassified as error).
	//   • a launch failure (the binary was never found, the context ended
	//     before it started — execx.LaunchFailed) → error, always: there is
	//     no exit code to read a verdict from.
	//   • the race-class pattern on stderr (raceRe, applyone.go) → an
	//     earlier entry's CRD/webhook has not landed in this read-only
	//     probe, at ANY exit code — not a real diff, not a real error
	//     either: inconclusive.
	//   • rc 0 → unchanged; rc 1 → differs (whatever the diff tool printed,
	//     or didn't); rc 130 or 143 (128 + SIGINT or SIGTERM) → an
	//     interrupt; anything else → a genuine kubectl/diff error.
	// No branch prints the kubectl stderr: each prints fixed text.
	switch {
	case execx.LaunchFailed(err):
		ui.ErrorTo(stderr, "bootstrap: kubectl diff failed to start for %s: %v", label, err)
		return dryResult{status: dryError}
	case raceRe.MatchString(errMsg):
		return dryResult{status: dryInconclusive, reason: reasonNeedsCRD}
	case rc == 0:
		return dryResult{status: dryUnchanged}
	case rc == 1:
		if os.Getenv("DEBUG") != "" {
			e.debugDiff(stderr, label, stem, diff, diffInput)
		}
		res := dryResult{status: dryDiffers}
		res.changed, res.added, res.counted = summarizeDiff(diff)
		return res
	}
	// An interrupt or a SIGTERM ended kubectl: the hint to diff by hand
	// does not apply.
	if rc == 130 || rc == 143 {
		ui.ErrorTo(stderr, "bootstrap: kubectl diff was interrupted for %s (rc=%d)", label, rc)
		return dryResult{status: dryError}
	}
	// rc > 1, no race pattern: kubectl/diff genuinely failed. The hint
	// names the kubectl that the runner ran (the project's .bin first).
	kubectl := "kubectl"
	if path, ok := execx.Look(e.Paths, "kubectl"); ok {
		kubectl = path
	}
	ui.ErrorTo(stderr, "%s", diffFailedText(label, rc, kubectl, kubeconfig, e.Options.RenderDir, stem, without))
	return dryResult{status: dryError}
}

// diffFailedText is the line of a failed `kubectl diff` (rc > 1, no race
// pattern): fixed text that names the entry and the exit code, also at
// debug, and never the kubectl message. A server-side diff of a bad
// manifest quotes the bad value, also of a Secret: a field error prints
// "Invalid value: <value>", a typed-patch error prints
// "valueUnstructured{Value:<value>}". The line tells the operator how to
// see the message: run the diff by hand on the rendered file under
// --render-dir. Without --render-dir, do the dry run again with it: <dir>
// is a placeholder. A without that is not empty (what the dry run took out
// of the diff input: its non-deterministic objects for
// --ignore-nondeterministic, the objects of a client-side writer for
// --skip-client-side-owned) adds that the diff by hand can show more,
// because the file holds the full render. Each argument that lo puts into the
// command is quoted for a POSIX shell (shQuote), so a path with a space,
// a quote or `$(...)` pastes as one word and runs nothing. The bash twin
// (bootstrap::_diff_failed_text) prints the same bytes.
func diffFailedText(label string, rc int, kubectl, kubeconfig, renderDir, stem, without string) string {
	dir, again, more := renderDir, "", ""
	if dir == "" {
		dir, again = "<dir>", "do the dry run again with --render-dir <dir> (<dir> is a directory that you choose), then "
	}
	if without != "" {
		more = " (this diff can show more: the dry run diffed the render without " + without + ")"
	}
	return fmt.Sprintf("bootstrap: kubectl diff failed for %s (rc=%d). lo does not show the kubectl message: it can quote a value of the manifest. To see it, %srun%s: %s --kubeconfig %s diff --server-side --force-conflicts -f %s",
		label, rc, again, more, shQuote(kubectl), shQuote(kubeconfig), shQuote(dir+"/"+stem+".yaml"))
}

// shQuote quotes s for a POSIX shell: in single quotes, and each single
// quote in s ends the quoted part, is written as \' and opens a new quoted
// part (the bash twin: bootstrap::_sh_quote).
func shQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}

// renderDirMarker names the file a dry run writes into a fresh/emptied
// --render-dir, so a LATER prepareRenderDir call (this same run's
// restore.d step, or a future run reusing the directory) can tell "a dry
// run's own output" apart from "whatever else lives here" (review round 2,
// item G).
const renderDirMarker = ".lo-dry-run"

// prepareRenderDir prepares dir for a dry run's writes (bash:
// bootstrap::_prepare_render_dir). The path may not contain a symlink (a
// rendered Secret must land where the operator pointed, never somewhere a
// link leads). A missing dir is created 0700 with the marker; an existing
// one that group or others may read is tightened to 0700 (and stderr says
// so); an EXISTING,
// non-empty dir must carry renderDirMarker as a regular file — a prior dry
// run's own — or the call is refused, so a dry run never scribbles into a
// directory an operator keeps something else in. A dir that does carry the
// marker is cleared of only the files it owns (NN-<entry>.{yaml,diff},
// restore.d.{yaml,diff}): a stale entry from an earlier,
// differently-numbered or differently-selected run never survives alongside
// the new set.
func prepareRenderDir(dir string, stderr io.Writer) error {
	if err := refuseSymlinkedPath(dir); err != nil {
		return err
	}
	entries, err := os.ReadDir(dir)
	switch {
	case os.IsNotExist(err):
		if err := os.MkdirAll(dir, 0o700); err != nil {
			return err
		}
		return writeGuarded(filepath.Join(dir, renderDirMarker), []byte(renderDirMarkerText), 0o600)
	case err != nil:
		return err
	}
	if len(entries) > 0 {
		if fi, err := os.Lstat(filepath.Join(dir, renderDirMarker)); err != nil || !fi.Mode().IsRegular() {
			return fmt.Errorf("%s is not empty and does not carry %s as a regular file (not a dry run's own output directory) — point --render-dir at an empty or lok8s-owned directory", dir, renderDirMarker)
		}
	}
	// An existing directory holds rendered Secrets in plaintext too: one
	// that group or others may read is tightened to 0700 (an empty one, or
	// a dry run's own).
	if fi, err := os.Stat(dir); err == nil && fi.Mode().Perm()&0o077 != 0 {
		if err := os.Chmod(dir, 0o700); err != nil { // #nosec G302 -- a directory: 0700 is owner-only
			return err
		}
		fmt.Fprintf(stderr, "bootstrap dry-run: %s was %04o: tightened to 0700\n", dir, fi.Mode().Perm())
	}
	if len(entries) == 0 {
		return writeGuarded(filepath.Join(dir, renderDirMarker), []byte(renderDirMarkerText), 0o600)
	}
	for _, en := range entries {
		if en.IsDir() || !renderOwnedRe.MatchString(en.Name()) {
			continue
		}
		if err := os.Remove(filepath.Join(dir, en.Name())); err != nil {
			return err
		}
	}
	return nil
}

const renderDirMarkerText = "lok8s dry-run output directory — safe to delete\n"

// refuseSymlinkedPath walks dir's components from the root and refuses the
// first one that is a symlink (the lexical path and the resolved path must
// be the same). Components that do not exist yet are created by the caller.
func refuseSymlinkedPath(dir string) error {
	abs, err := filepath.Abs(dir)
	if err != nil {
		return err
	}
	cur := filepath.VolumeName(abs) + string(filepath.Separator)
	for part := range strings.SplitSeq(strings.TrimPrefix(abs, cur), string(filepath.Separator)) {
		if part == "" {
			continue
		}
		cur = filepath.Join(cur, part)
		fi, err := os.Lstat(cur)
		if errors.Is(err, fs.ErrNotExist) {
			return nil
		}
		if err != nil {
			return err
		}
		if fi.Mode()&os.ModeSymlink != 0 {
			return fmt.Errorf("%s is a symlink — point --render-dir at a path without symlinks", cur)
		}
		if !fi.IsDir() {
			return fmt.Errorf("%s is not a directory", cur)
		}
	}
	return nil
}

var renderOwnedRe = regexp.MustCompile(`^(restore\.d|[0-9]+-.+)\.(yaml|diff)$`)

// writeGuarded writes data to path UNLESS path already exists as a
// symlink: a --render-dir is lok8s' own, never meant to hold anything but
// its own output files, so a symlink there is either stale or hostile —
// refuse rather than write through it (item G: "never follow symlinks
// inside it"). This is a check-then-write, not O_NOFOLLOW; good enough for
// a directory nothing else is expected to be racing against.
func writeGuarded(path string, data []byte, perm os.FileMode) error {
	if fi, err := os.Lstat(path); err == nil && fi.Mode()&os.ModeSymlink != 0 {
		return fmt.Errorf("refusing to write through a symlink: %s", path)
	}
	return os.WriteFile(path, data, perm)
}

// debugDiff prints at debug what a diff with differences (rc 1) found,
// without the diff text: one line for each object of diffInput (the
// manifest that kubectl diff got) that differs (diffObjects), then where
// the text is. The diff text can quote a value of the manifest: kubectl
// masks only the data of a core v1 Secret. It prints only under
// LO_SHOW_SENSITIVE_OUTPUT=1, after a [warn] line. The bash twin is the rc
// 1 branch of bootstrap::_diff_manifest (the same bytes).
func (e *Engine) debugDiff(stderr io.Writer, label, stem, diff, diffInput string) {
	for _, obj := range diffObjects(diff, diffInput) {
		ui.DebugTo(stderr, "bootstrap dry-run: %s: differs: %s", label, obj)
	}
	switch {
	case kapply.ShowSensitive():
		if text := strings.TrimRight(diff, "\n"); text != "" {
			ui.WarnTo(stderr, "bootstrap dry-run: %s: %s", label, kapply.ShowSensitiveText("the diff text"))
			_, _ = io.WriteString(stderr, text+"\n")
		}
	case e.Options.RenderDir != "":
		ui.DebugTo(stderr, "bootstrap dry-run: %s: the diff text is in %s. lo does not print it: it can quote a value of the manifest (%s=1 prints it)",
			label, e.Options.RenderDir+"/"+stem+".diff", kapply.ShowSensitiveEnv)
	default:
		ui.DebugTo(stderr, "bootstrap dry-run: %s: lo does not print the diff text: it can quote a value of the manifest. To keep it in a file, do the dry run again with --render-dir <dir> (%s=1 prints it)",
			label, kapply.ShowSensitiveEnv)
	}
}

// diffObjectRe is the name that kubectl diff gives the file of an object in
// its LIVE and MERGED trees: [<group>.]<version>.<Kind>.<namespace>.<name>
// (k8s.io/kubectl/pkg/cmd/diff, InfoObject.Name). A cluster-scoped object
// has an empty namespace. The Kind is the first part that starts with an
// upper-case letter, so the name parses one way only.
var diffObjectRe = regexp.MustCompile(`^(?:([a-z0-9][a-z0-9.-]*)\.)?(v[0-9]+[a-z0-9]*)\.([A-Z][A-Za-z0-9]*)\.([a-z0-9-]*)\.([^\s/]+)$`)

// diffObjects names the objects of a `kubectl diff` from the `--- ` file
// headers of its unified-diff framing (diffParser), in the objectLabel
// shape: `<apiVersion> <kind> <namespace>/<name>`, or `<apiVersion> <kind>
// <name>` for a cluster-scoped object, escaped (kapply.EscapeText). A
// header names an object only when:
//   - the framing puts it where a file header can start, and a `+++ ` line
//     follows it: a `--- ` line inside a hunk is a removed line, and a line
//     that breaks the framing stops the parse for the rest of the diff;
//   - its path is a file of the LIVE tree of kubectl (a directory whose
//     name starts with LIVE-, os.MkdirTemp("", "LIVE-")) with the kubectl
//     file name (diffObjectRe);
//   - its group, version, kind, namespace and name match an object of
//     manifest, the diff input. A manifest object with no namespace
//     matches its group, version, kind and name in any namespace.
//
// The name is the key of the manifest object (diffKeys.match), not the key
// of the header: an object with no namespace in the manifest prints with
// no namespace, because the namespace of the header comes from the diff
// text. Any other header (an external diff tool, a line of the diff text)
// names nothing: lo prints a name of the manifest only, never a part of
// the diff text. The bash twin is bootstrap::_diff_objects.
func diffObjects(diff, manifest string) []string {
	keys := manifestDiffKeys(manifest)
	var objs []string
	var p diffParser
	for line := range strings.SplitSeq(diff, "\n") {
		header, ok := p.step(line)
		if !ok {
			break
		}
		k, live := liveDiffKey(header)
		if !live {
			continue
		}
		if m, ok := keys.match(k); ok {
			objs = append(objs, kapply.EscapeText(m.label()))
		}
	}
	return objs
}

// diffKey is the group, version, kind, namespace and name of an object.
type diffKey struct{ group, version, kind, namespace, name string }

// label is the objectLabel shape of k.
func (k diffKey) label() string {
	apiVersion, name := k.version, k.name
	if k.group != "" {
		apiVersion = k.group + "/" + k.version
	}
	if k.namespace != "" {
		name = k.namespace + "/" + name
	}
	return apiVersion + " " + k.kind + " " + name
}

// liveDiffKey reads the key of an object from a `--- ` header line of
// kubectl diff: a file of its LIVE tree with the kubectl file name.
func liveDiffKey(header string) (diffKey, bool) {
	rest, ok := strings.CutPrefix(header, "--- ")
	if !ok {
		return diffKey{}, false
	}
	path, _, _ := strings.Cut(rest, "\t")
	i := strings.LastIndex(path, "/")
	if i < 0 || !strings.HasPrefix(path[strings.LastIndex(path[:i], "/")+1:i], "LIVE-") {
		return diffKey{}, false
	}
	m := diffObjectRe.FindStringSubmatch(path[i+1:])
	if m == nil {
		return diffKey{}, false
	}
	return diffKey{group: m[1], version: m[2], kind: m[3], namespace: m[4], name: m[5]}, true
}

// diffKeys holds the keys of the objects of a manifest: exact for an
// object with a namespace, anyNamespace (with no namespace) for one
// without.
type diffKeys struct{ exact, anyNamespace map[diffKey]bool }

// manifestDiffKeys reads the keys of the objects of a manifest stream. A
// document that does not parse ends the read.
func manifestDiffKeys(manifest string) diffKeys {
	keys := diffKeys{exact: map[diffKey]bool{}, anyNamespace: map[diffKey]bool{}}
	str := func(v any) string {
		s, _ := v.(string)
		return s
	}
	dec := yaml.NewDecoder(strings.NewReader(manifest))
	for {
		var node yaml.Node
		if dec.Decode(&node) != nil {
			return keys
		}
		var m map[string]any
		if node.Decode(&m) != nil || m == nil {
			continue
		}
		meta, _ := m["metadata"].(map[string]any)
		k := diffKey{kind: str(m["kind"]), namespace: str(meta["namespace"]), name: str(meta["name"])}
		if group, version, ok := strings.Cut(str(m["apiVersion"]), "/"); ok {
			k.group, k.version = group, version
		} else {
			k.version = group
		}
		if k.namespace == "" {
			keys.anyNamespace[k] = true
		} else {
			keys.exact[k] = true
		}
	}
}

// match returns the key of the manifest object that the key of a diff
// file name names, and whether there is one: f for an object with a
// namespace, f with no namespace for an object without one.
func (k diffKeys) match(f diffKey) (diffKey, bool) {
	if k.exact[f] {
		return f, true
	}
	f.namespace = ""
	return f, k.anyNamespace[f]
}

// diffParser reads the framing of a unified diff (GNU diff -u -N, as
// kubectl diff runs it over its LIVE and MERGED trees). A `--- ` file
// header can start only at the start, after a `diff ` line, or after the
// last line of the hunks of the file before, which it counts from each
// `@@ -a,b +c,d @@` line (a missing count is 1; a `\ No newline at end of
// file` line counts for neither). A `+++ ` line must follow each header.
// The bash twin is the framing loop of bootstrap::_diff_objects.
type diffParser struct {
	state    int
	pending  string
	old, new int
}

const (
	dpStart = iota // the start: a `diff ` line or a header
	dpDiff         // after a `diff ` line: a header
	dpPlus         // after a header: its `+++ ` line
	dpHunk         // after the `+++ ` line: a hunk line
	dpBody         // in a hunk, until its old and new lines are counted
	dpNext         // after the last line of a hunk: a `diff ` line, a header, a hunk line or a `\` line
)

// hunkRe is the hunk line of a unified diff: @@ -a[,b] +c[,d] @@.
var hunkRe = regexp.MustCompile(`^@@ -([0-9]{1,9})(,([0-9]{1,9}))? \+([0-9]{1,9})(,([0-9]{1,9}))? @@`)

// step reads one line of the diff. It returns the `--- ` header line that
// this line (its `+++ ` line) completes, and false when the line breaks
// the framing.
func (p *diffParser) step(line string) (string, bool) {
	switch p.state {
	case dpDiff:
		return "", p.header(line)
	case dpPlus:
		if !strings.HasPrefix(line, "+++ ") {
			return "", false
		}
		p.state = dpHunk
		return p.pending, true
	case dpHunk:
		return "", p.hunk(line)
	case dpBody:
		return "", p.body(line)
	}
	switch {
	case strings.HasPrefix(line, "diff "):
		p.state = dpDiff
		return "", true
	case strings.HasPrefix(line, "--- "):
		return "", p.header(line)
	case p.state == dpNext && strings.HasPrefix(line, "@@ "):
		return "", p.hunk(line)
	case p.state == dpNext && strings.HasPrefix(line, `\`):
		return "", true
	}
	return "", false
}

func (p *diffParser) header(line string) bool {
	if !strings.HasPrefix(line, "--- ") {
		return false
	}
	p.pending, p.state = line, dpPlus
	return true
}

func (p *diffParser) hunk(line string) bool {
	m := hunkRe.FindStringSubmatch(line)
	if m == nil {
		return false
	}
	p.old, p.new = hunkCount(m[2], m[3]), hunkCount(m[5], m[6])
	p.state = dpBody
	p.endHunk()
	return true
}

// hunkCount is the count of a hunk line: 1 when the line gives none.
func hunkCount(comma, n string) int {
	if comma == "" {
		return 1
	}
	v, _ := strconv.Atoi(n)
	return v
}

func (p *diffParser) body(line string) bool {
	switch {
	case strings.HasPrefix(line, " "):
		p.old--
		p.new--
	case strings.HasPrefix(line, "-"):
		p.old--
	case strings.HasPrefix(line, "+"):
		p.new--
	case strings.HasPrefix(line, `\`):
	default:
		return false
	}
	if p.old < 0 || p.new < 0 {
		return false
	}
	p.endHunk()
	return true
}

func (p *diffParser) endHunk() {
	if p.old == 0 && p.new == 0 {
		p.state = dpNext
	}
}

// summarizeDiff counts the objects of a `kubectl diff` (GNU `diff -u -N`
// over the LIVE and MERGED trees): one `--- ` header per object that
// differs; an object the live side lacks shows an empty old side, the
// hunk `@@ -0,0 `. counted is false when no header was found (an
// external diff tool with another format).
func summarizeDiff(diff string) (changed, added int, counted bool) {
	headers := 0
	for line := range strings.SplitSeq(diff, "\n") {
		switch {
		case strings.HasPrefix(line, "--- "):
			headers++
		case strings.HasPrefix(line, "@@ -0,0 "):
			added++
		}
	}
	if headers == 0 {
		return 0, 0, false
	}
	return max(headers-added, 0), added, true
}

// dryRunRestoreD computes restore.d's own dry-run report line (bash:
// bootstrap::_dry_run_restore_d). A real run applies restore.d BEFORE any
// addon, so a dry run must say what THAT would do too — "restore.d not
// applied" alone hides a Secret a typo'd --only, or an out-of-date backup,
// would silently overwrite on the next real run. Reads every
// restore.d/*.sops.yaml exactly like restoreD (plaintext working copy
// first, else a sops decrypt in memory with the normal key discovery —
// never writes, never applies), concatenates them into ONE manifest, and
// diffs it like any other entry. A file that does not decrypt is an error
// (exit 2): the preview of restore.d is incomplete, so the run cannot say
// "nothing would change". Returns nil when there is nothing under restore.d
// to report (no directory, no file) — the caller prints no line for it then,
// same as a real run skipping an empty restore.d.
func (e *Engine) dryRunRestoreD(ctx context.Context, domain, kubeconfig string) *dryResult {
	stderr := e.stderr()
	rdir := e.Paths.Clusters + "/" + domain + "/restore.d"
	if !fsutil.DirExists(rdir) {
		return nil
	}
	files, _ := filepath.Glob(rdir + "/*.sops.yaml")
	sort.Strings(files)
	var docs []string
	failed := false
	for _, f := range files {
		if !fsutil.FileExists(f) {
			continue
		}
		base := strings.TrimSuffix(filepath.Base(f), ".sops.yaml")
		plain := e.Paths.Clusters + "/" + domain + "/secrets/restore.d/" + base + ".yaml"
		if fsutil.FileExists(plain) {
			if raw, err := os.ReadFile(plain); err == nil {
				docs = append(docs, strings.TrimRight(string(raw), "\n"))
				continue
			}
		}
		dec, err := e.sopsDecrypt(f)
		if err != nil {
			// The line names the file only, also at debug: on a MAC
			// mismatch the sops message holds two unkeyed SHA-512 digests
			// of the plaintext.
			ui.ErrorTo(stderr, "bootstrap: dry-run: restore.d: cannot decrypt %s", filepath.Base(f))
			failed = true
			continue
		}
		docs = append(docs, strings.TrimRight(string(dec), "\n"))
	}
	if failed {
		return &dryResult{status: dryError}
	}
	if len(docs) == 0 {
		return nil
	}
	rendered := strings.Join(docs, "\n---\n") + "\n"
	res := e.diffManifest(ctx, kubeconfig, rendered, rendered, "restore.d", "restore.d", "")
	return &res
}
