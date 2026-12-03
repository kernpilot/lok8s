package bootstrap

// submodules.go: the check of the submodules of the project (bash:
// bootstrap::_check_submodules).

import (
	"context"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"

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
// line. A planning error (the entry list, an entry that does not parse or
// whose directory is not there, an --only value that names no entry) stops
// the run here, before the driver step: Preflight plans again with the
// lines, so the run prints the error as the apply prints it (rc 1, and rc 2
// in a dry run), and --allow-unpinned-submodules does not change that. The
// checks of the graph (names, dependsOn, cycles) stay with the apply: the
// plan does not load the graph. With no entry, nothing renders, and there
// is no check. The apply of the same Engine checks the submodules again
// right before the first write, and prints no line again for the state
// that the Preflight found.
func (e *Engine) Preflight(ctx context.Context, domain, clusterYAML string) error {
	return e.remapDryRunExit(e.preflight(ctx, domain, clusterYAML))
}

func (e *Engine) preflight(ctx context.Context, domain, clusterYAML string) error {
	kind := specDriverOrEmpty(clusterYAML)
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

// plan parses the entries and applies --only, as apply does, with its
// lines to w and no write: a framework addon is read where the project
// holds it, or in the temporary copy of the binary, and is not ejected. An
// entry whose directory is not there is an error, as in apply.
func (e *Engine) plan(w io.Writer, domain, kind, clusterYAML string) ([]*node, error) {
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

// checkSubmodules runs the check of internal/submodules for every
// submodule of the checkout of the project, and of the checkout of each
// other directory that the run reads (readDirs), before anything renders
// or writes, and returns the state that it found. It does not ask which
// submodules the entries read: a render can read any file of a checkout.
// seen is the state that a Preflight found (nil when none ran): when the
// state is the same, the Preflight printed its lines and did not stop, so
// there is no line again.
func (e *Engine) checkSubmodules(ctx context.Context, stderr io.Writer, kind, domain string, nodes []*node, seen *submodules.Result) (*submodules.Result, error) {
	res := submodules.Check(ctx, e.Runner, e.Paths.Base, e.readDirs(domain, nodes)...)
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if seen != nil && res.Equal(*seen) {
		return &res, nil
	}
	return &res, e.reportSubmodules(stderr, kind, res)
}

// readDirs are the directories that a run of nodes reads besides the
// project directory (bash: the arguments of bootstrap::_check_submodules
// after <seen>): the folder of the domain, where a ./ or ../ entry
// resolves, then the folder of each entry. The folder of the domain is in
// another checkout when PATH_CLUSTERS points there. A framework addon that
// lo serves from its own temporary copy of the files of the binary is in no
// checkout, and is left out.
func (e *Engine) readDirs(domain string, nodes []*node) []string {
	dirs := []string{e.Paths.Clusters + "/" + domain}
	lok8s := filepath.Clean(e.Paths.Lok8s) + string(filepath.Separator)
	for _, n := range nodes {
		if n.entry.Builtin && !strings.HasPrefix(n.entry.Dir, lok8s) {
			continue
		}
		dirs = append(dirs, n.entry.Dir)
	}
	return dirs
}

// reportSubmodules prints the lines of res. A submodule that is not at the
// commit that the project pins, or that has changes, gets one line. On a
// cluster that is not a kind cluster the lines are [error] lines and the
// run stops before the render (an error: rc 1, and rc 2 in a dry run, never
// the "differs" rc 1 of a dry run), unless --allow-unpinned-submodules is
// given: then, and on a kind cluster, they are [warn] lines and the run
// goes on. A git that fails or is not found stops the run in the same way,
// whatever .gitmodules says. A project with no .git entry has no pins: on a
// cluster that is not a kind cluster, one [warn] line says so, and the run
// goes on.
func (e *Engine) reportSubmodules(stderr io.Writer, kind string, res submodules.Result) error {
	if !res.Checked {
		if kind != kindClusterDriver {
			ui.WarnTo(stderr, "bootstrap: the project is not in a git checkout, so lo has no submodule pins to check")
		}
		return nil
	}
	stop := kind != kindClusterDriver && !e.Options.AllowUnpinnedSubmodules
	if res.GitRC != 0 {
		why := gitFailure(res)
		if stop {
			return e.errorf("bootstrap: lo cannot check the submodules (%s), so it stops before the render. To render them as they are on disk, pass --allow-unpinned-submodules", why)
		}
		ui.WarnTo(stderr, "bootstrap: lo cannot check the submodules (%s)", why)
		return nil
	}
	if len(res.Off) == 0 {
		return nil
	}
	for _, o := range res.Off {
		if stop {
			ui.ErrorTo(stderr, "bootstrap: submodule %s: %s", submodules.Printable(o.Path), o.States())
		} else {
			ui.WarnTo(stderr, "bootstrap: submodule %s: %s", submodules.Printable(o.Path), o.States())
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
	ui.WarnTo(stderr, "bootstrap: lo renders these submodules as they are on disk (%s)", why)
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

// gitFailure is the text of a failed git call: "git exited <rc>", and the
// first line of its stderr when it printed one.
func gitFailure(res submodules.Result) string {
	if res.GitErr == "" {
		return "git exited " + strconv.Itoa(res.GitRC)
	}
	return "git exited " + strconv.Itoa(res.GitRC) + ": " + res.GitErr
}
