package bootstrap

// submodules.go: the check of the submodules of the project (bash:
// bootstrap::_check_submodules).

import (
	"context"
	"fmt"
	"io"
	"os"
	"slices"

	"github.com/kernpilot/lok8s/internal/submodules"
	"github.com/kernpilot/lok8s/internal/ui"
)

// kindClusterDriver is the driver kind of a local kind cluster (a spec of
// kind Lo). Its dev loop renders the submodules as they are on disk on
// purpose, so the check only warns there.
const kindClusterDriver = "lo"

// Preflight checks the submodules of the project before the driver step:
// `lo provision` and `lo up` call it before the gate and the driver
// (provision.Hooks.Preflight), and `lo bootstrap` calls it before the
// export of the driver. It plans the entries as apply does, without a
// line. A planning error (a form of the spec file that lo does not stack,
// also a file that lo cannot read (SpecFormError), the entry list, an
// entry that does not parse or whose
// directory is not there, an --only value that names no entry) stops the
// run here, before the driver step: Preflight plans again with the
// lines, so the run prints the error as the apply prints it (rc 1, and rc 2
// in a dry run), and --allow-unpinned-submodules does not change that. The
// checks of the graph (names, dependsOn, cycles) stay with the apply: the
// plan does not load the graph. With no entry, nothing renders, and there
// is no check. The apply of the same Engine checks the submodules again
// right before the first write, and prints no line again for the state
// that the Preflight found. The plan uses e.Kind when the caller read the
// kind, else the kind of the spec file (kindOf).
func (e *Engine) Preflight(ctx context.Context, domain, clusterYAML string) error {
	return e.remapDryRunExit(e.preflight(ctx, domain, clusterYAML))
}

func (e *Engine) preflight(ctx context.Context, domain, clusterYAML string) error {
	kind, err := e.kindOf(clusterYAML)
	if err != nil {
		return err
	}
	nodes, err := e.plan(io.Discard, domain, kind, clusterYAML)
	if err != nil {
		if _, again := e.plan(e.stderr(), domain, kind, clusterYAML); again != nil {
			return again
		}
		// The second plan passed, and the first printed nothing.
		return e.errorf("bootstrap: the plan of the entries failed, so lo stops before the driver step")
	}
	if len(nodes) == 0 {
		return nil
	}
	seen, err := e.checkSubmodules(ctx, e.stderr(), kind, domain, nodes, nil)
	if err != nil {
		return err
	}
	e.submodulesSeen = seen
	return nil
}

// plan checks the forms of spec.bootstrap, parses the entries and applies
// --only, as apply does, with its lines to w and no write: a framework
// addon is read where the project holds it, or in the temporary copy of
// the binary, and is not ejected. An entry whose directory is not there is
// an error, as in apply.
func (e *Engine) plan(w io.Writer, domain, kind, clusterYAML string) ([]*node, error) {
	// The entries give the inline values of the render: a form of the spec
	// file that lo does not stack, also a file that lo cannot read, stops
	// the plan before the resolve, as it stops the apply (SpecFormError).
	if err := SpecFormError(w, clusterYAML); err != nil {
		return nil, err
	}
	entries, err := ResolveEntries(clusterYAML, kind)
	if err != nil {
		return nil, err
	}
	var nodes []*node
	for _, entry := range entries {
		if entry == "" {
			continue
		}
		parsed, err := ParseEntry(e.Paths, w, domain, entry)
		if err != nil {
			return nil, err
		}
		if info, err := os.Stat(parsed.Dir); err != nil || !info.IsDir() {
			ui.ErrorTo(w, "bootstrap: addon not found: %s (resolved to %s)", entry, parsed.Dir)
			return nil, ui.Handled(fmt.Errorf("bootstrap: addon not found: %s (resolved to %s)", entry, parsed.Dir))
		}
		nodes = append(nodes, &node{entry: parsed, deps: map[int]bool{}})
	}
	if len(e.Options.Only) > 0 && len(nodes) > 0 {
		if nodes, err = selectOnly(w, nodes, e.Options.Only); err != nil {
			return nil, err
		}
	}
	return nodes, nil
}

// checkState is a check of the submodules and everything that its decision
// depends on (bash: _BS_SUBMODULES_STATE): the folder of the domain, the
// physical path of each path that the run reads ("" when it does not
// resolve; the folder of a framework addon that this apply ejected is left
// out, see readPaths), whether the cluster is a kind cluster, --allow-
// unpinned-submodules, and the result of internal/submodules, or why lo
// cannot list the paths that the run reads (unread; then no check ran).
type checkState struct {
	domain string
	inputs []string
	kind   bool
	allow  bool
	res    submodules.Result
	unread string
}

func (s checkState) equal(o checkState) bool {
	return s.domain == o.domain && slices.Equal(s.inputs, o.inputs) && s.kind == o.kind && s.allow == o.allow &&
		s.unread == o.unread && s.res.Equal(o.res)
}

// checkSubmodules runs the check of internal/submodules for every
// submodule of the checkout of the project, and of the checkout of each
// other path that the run reads (readPaths), before anything renders or
// writes, and returns the state that it found. It does not ask which
// submodules the entries read: a render can read any file of a checkout.
// seen is the state that a Preflight found (nil when none ran). The
// decision (stop or go on) always runs. Only when the state is the same
// (the same domain, inputs, kind of cluster, flag and result) are the
// [warn] lines left out: the Preflight printed them and did not stop.
func (e *Engine) checkSubmodules(ctx context.Context, stderr io.Writer, kind, domain string, nodes []*node, seen *checkState) (*checkState, error) {
	st := checkState{
		domain: e.Paths.Clusters + "/" + domain,
		kind:   kind == kindClusterDriver,
		allow:  e.Options.AllowUnpinnedSubmodules,
	}
	if paths, compared, err := e.readPaths(domain, nodes); err != nil {
		st.unread = err.Error()
	} else {
		for _, p := range compared {
			phys, _ := physical(p)
			st.inputs = append(st.inputs, phys)
		}
		st.res = submodules.Check(ctx, e.Runner, e.Paths.Base, paths...)
		if err := ctx.Err(); err != nil {
			return nil, err
		}
	}
	quiet := seen != nil && st.equal(*seen)
	return &st, e.reportSubmodules(stderr, kind, st, quiet)
}

// readPaths are the paths that a run of nodes reads besides the project
// directory (bash: the paths that bootstrap::_check_submodules collects):
// the folder of the domain, where a ./ or ../ entry resolves (it is in
// another checkout when PATH_CLUSTERS points there), cleaned first and as
// the system opens it, with the paths that the walk of that folder finds
// (domainInputs; inputs.go: lo joins the folder and an entry as text, and
// opens the cluster spec in it), then the inputs of each entry
// (entryInputs). An error is a file of an entry that the walk cannot
// parse, or a folder that it cannot list.
//
// compared are the same paths, but for a framework addon that this apply
// ejected (Entry.Ejected) only its valueFiles (entryValueFiles), as for
// the temporary copy (Embedded) that a Preflight of the same run read: the
// files are the same files of the binary, in another folder. The state of
// the check holds compared, so the apply prints no line again for the
// state that the Preflight found (the bash twin reads the addon in the
// tree of the project in both steps). The check itself reads paths: when
// the ejected folder is in another checkout than the project, the result
// can differ, and then the lines come again.
func (e *Engine) readPaths(domain string, nodes []*node) (paths, compared []string, err error) {
	paths, err = domainInputs(e.Paths.Clusters + "/" + domain)
	if err != nil {
		return nil, nil, err
	}
	compared = append(compared, paths...)
	for _, n := range nodes {
		in, err := entryInputs(n.entry)
		if err != nil {
			return nil, nil, err
		}
		paths = append(paths, in...)
		if n.entry.Ejected {
			compared = append(compared, entryValueFiles(n.entry)...)
		} else {
			compared = append(compared, in...)
		}
	}
	return paths, compared, nil
}

// reportSubmodules prints the lines of st. A submodule that is not at the
// commit that the project pins, or that has changes, gets one line. On a
// cluster that is not a kind cluster the lines are [error] lines and the
// run stops before the render (an error: rc 1, and rc 2 in a dry run, never
// the "differs" rc 1 of a dry run), unless --allow-unpinned-submodules is
// given: then, and on a kind cluster, they are [warn] lines and the run
// goes on. A file of an entry that the walk of its inputs cannot parse, a
// folder that the walk cannot list, and a git that fails or is not found,
// stop the run in the same way, whatever .gitmodules says. A project with
// no .git entry has no pins: on a cluster that is not a kind cluster, one
// [warn] line says so, and the run goes on.
// quiet leaves out the [warn] lines, never an [error] line or the decision.
func (e *Engine) reportSubmodules(stderr io.Writer, kind string, st checkState, quiet bool) error {
	stop := kind != kindClusterDriver && !e.Options.AllowUnpinnedSubmodules
	warn := func(format string, a ...any) {
		if !quiet {
			ui.WarnTo(stderr, format, a...)
		}
	}
	if st.unread != "" {
		if stop {
			return e.errorf("bootstrap: lo cannot check the submodules (%s), so it stops before the render. To render them as they are on disk, pass --allow-unpinned-submodules", st.unread)
		}
		warn("bootstrap: lo cannot check the submodules (%s)", st.unread)
		return nil
	}
	res := st.res
	if !res.Checked {
		if kind != kindClusterDriver {
			warn("bootstrap: the project is not in a git checkout, so lo has no submodule pins to check")
		}
		return nil
	}
	if res.GitRC != 0 {
		why := res.GitFailure()
		if stop {
			return e.errorf("bootstrap: lo cannot check the submodules (%s), so it stops before the render. To render them as they are on disk, pass --allow-unpinned-submodules", why)
		}
		warn("bootstrap: lo cannot check the submodules (%s)", why)
		return nil
	}
	if len(res.Off) == 0 {
		return nil
	}
	for _, o := range res.Off {
		if stop {
			ui.ErrorTo(stderr, "bootstrap: submodule %s: %s", submodules.Printable(o.Path), o.States())
		} else {
			warn("bootstrap: submodule %s: %s", submodules.Printable(o.Path), o.States())
		}
	}
	if stop {
		for _, l := range recoveryLines(res.Tops) {
			ui.ErrorTo(stderr, "%s", l)
		}
		return e.errorf("bootstrap: %d submodule(s) of the project are not at the commit that the project pins, or have changes, so lo stops before the render. To render them as they are on disk, pass --allow-unpinned-submodules", len(res.Off))
	}
	why := "--allow-unpinned-submodules"
	if kind == kindClusterDriver {
		why = "a kind cluster"
	}
	warn("bootstrap: lo renders these submodules as they are on disk (%s)", why)
	return nil
}

// recoveryLines are the lines of a refusal that tell how to check out the
// pinned commits (bash: in bootstrap::_check_submodules): one command for
// the top of each checkout that holds a submodule that is off (the project
// and a directory that the run reads can be in different checkouts, and an
// update in one checkout does not reach the submodules of another), what
// that command resets with the route that keeps such a change, and the
// step for a staged gitlink.
func recoveryLines(tops []string) []string {
	lines := make([]string, 0, len(tops)+2)
	for _, top := range tops {
		lines = append(lines, "bootstrap: to check out the pinned commits, run: git -C "+shQuote(submodules.Printable(top))+" submodule update --init --recursive")
	}
	return append(lines,
		"bootstrap: this command also resets each submodule that you moved on purpose. To keep such a move, run lo from a new worktree of the project instead: git worktree add <dir>, then git -C <dir> submodule update --init --recursive",
		"bootstrap: for a staged gitlink, first run git restore --staged <path> in the repository that holds the gitlink",
	)
}
