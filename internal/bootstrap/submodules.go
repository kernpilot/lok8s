package bootstrap

// submodules.go: the check of the submodules of the project before the
// render (bash: bootstrap::_check_submodules).

import (
	"context"
	"io"

	"github.com/kernpilot/lok8s/internal/submodules"
	"github.com/kernpilot/lok8s/internal/ui"
)

// kindClusterDriver is the driver kind of a local kind cluster (a spec of
// kind Lo). Its dev loop renders the submodules as they are on disk on
// purpose, so the check only warns there.
const kindClusterDriver = "lo"

// checkSubmodules runs the check of internal/submodules once per run, after
// the plan is valid and before anything renders or writes. A submodule that
// is not at the commit that the project pins, or that has changes, gets one
// line. On a cluster that is not a kind cluster the lines are [error] lines
// and the run stops before the render (an error: rc 1, and rc 2 in a dry
// run, never the "differs" rc 1 of a dry run), unless
// --allow-unpinned-submodules is given: then, and on a kind cluster, they
// are [warn] lines and the run goes on. A git that fails or is not found
// stops the run in the same way. A project that is not in a git checkout,
// or has no .gitmodules, gets no check and no line.
func (e *Engine) checkSubmodules(ctx context.Context, stderr io.Writer, kind string) error {
	res := submodules.Check(ctx, e.Runner, e.Paths.Base)
	if err := ctx.Err(); err != nil {
		return err
	}
	if !res.Checked {
		return nil
	}
	stop := kind != kindClusterDriver && !e.Options.AllowUnpinnedSubmodules
	if res.GitRC != 0 {
		if stop {
			return e.errorf("bootstrap: lo cannot check the submodules (git exited %d), so it stops before the render. To render them as they are on disk, pass --allow-unpinned-submodules", res.GitRC)
		}
		ui.WarnTo(stderr, "bootstrap: lo cannot check the submodules (git exited %d)", res.GitRC)
		return nil
	}
	if len(res.Off) == 0 {
		return nil
	}
	for _, o := range res.Off {
		if stop {
			ui.ErrorTo(stderr, "bootstrap: submodule %s: %s", o.Path, o.States())
		} else {
			ui.WarnTo(stderr, "bootstrap: submodule %s: %s", o.Path, o.States())
		}
	}
	if stop {
		return e.errorf("bootstrap: %d submodule(s) not at the commit that the project pins, or with changes, so lo stops before the render. Check out the pinned commits (git submodule update), or pass --allow-unpinned-submodules", len(res.Off))
	}
	why := "--allow-unpinned-submodules"
	if kind == kindClusterDriver {
		why = "a kind cluster"
	}
	ui.WarnTo(stderr, "bootstrap: lo renders these submodules as they are on disk (%s)", why)
	return nil
}
