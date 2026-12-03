// Package submodules checks that the git submodules of a project are at the
// commits that the project pins (bash: utils/submodules.sh).
//
// A render reads the working tree of a submodule, not the commit that the
// project records for it (its gitlink). When a submodule is at another
// commit, or has changes, a render of the project gives other manifests
// than the pinned ones, and nothing in the render shows it. `lo bootstrap`
// stops before the render on such a project (a kind cluster only warns),
// and `lo build` warns.
//
// Check finds the git checkout of the project without git: the first
// directory up from the project directory that has a .git entry (a
// directory, or the file of a linked worktree or of a submodule). Without
// a .git entry, or without a .gitmodules file beside it, there is nothing
// to check and git does not run. Else one call reads the state of the
// submodules inside the project directory:
//
//	git -C <project> status --porcelain=v2 --ignore-submodules=none -- .
//
// --ignore-submodules=none overrides each ignore setting of the user's git
// configuration and of .gitmodules. The call runs without the variables
// that point git at another repository (GIT_DIR and the others in
// gitEnvUnset), and with GIT_OPTIONAL_LOCKS=0, so that it does not write
// the index. Only the lines of submodules count, never a file of the
// project itself. A submodule that is not initialised (no checkout) has
// nothing to render: git gives it no line, or a line with no change flag
// (a removed directory), and it does not count.
package submodules

import (
	"context"
	"io"
	"os"
	"path/filepath"
	"strings"

	"github.com/kernpilot/lok8s/internal/execx"
)

// gitEnvUnset are the variables that make git read another repository, an
// index or object store other than the checkout's own (a git hook exports
// some of them).
var gitEnvUnset = []string{
	"GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR",
	"GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_NAMESPACE",
}

// Off is a submodule that is not at the commit that the project pins, or
// that has changes.
type Off struct {
	// Path is the path of the submodule as git prints it: relative to the
	// project directory, C-quoted by git when it holds unusual characters.
	Path string
	// Moved: the HEAD of the submodule is not the commit that the HEAD of
	// the project pins (a commit in the submodule, another checkout, a
	// staged change of the gitlink, or a merge conflict).
	Moved bool
	// Modified: the submodule has changes to tracked files.
	Modified bool
	// Untracked: the submodule has untracked files (files that its
	// .gitignore leaves out do not count).
	Untracked bool
}

// States is the text of the states of o, in a fixed order.
func (o Off) States() string {
	var s []string
	if o.Moved {
		s = append(s, "not at the pinned commit")
	}
	if o.Modified {
		s = append(s, "uncommitted changes")
	}
	if o.Untracked {
		s = append(s, "untracked files")
	}
	return strings.Join(s, ", ")
}

// Result is what Check found.
type Result struct {
	// Checked: the project is in a git checkout with a .gitmodules file,
	// so git ran. False when there is nothing to check.
	Checked bool
	// GitRC is the exit code of git when it failed (127: git is not found,
	// or does not start). 0 when git ran and exited 0.
	GitRC int
	// Off are the submodules that are not at their pinned commit or have
	// changes, in the order of git's output.
	Off []Off
}

// Check reads the state of the submodules inside the project directory
// dir. A cancel of ctx gives a Result with a GitRC: the caller checks
// ctx.Err() first.
func Check(ctx context.Context, r execx.Runner, dir string) Result {
	project, top := findTop(dir)
	if top == "" || !isFile(filepath.Join(top, ".gitmodules")) {
		return Result{}
	}
	var out strings.Builder
	err := r.Run(ctx, execx.Cmd{
		Name:   "git",
		Args:   []string{"-C", project, "status", "--porcelain=v2", "--ignore-submodules=none", "--", "."},
		Unset:  gitEnvUnset,
		Env:    []string{"GIT_OPTIONAL_LOCKS=0"},
		Stdout: &out,
		Stderr: io.Discard,
	})
	res := Result{Checked: true}
	switch {
	case err == nil:
		res.Off = Parse(out.String())
	case execx.LaunchFailed(err):
		res.GitRC = 127
	default:
		res.GitRC = execx.ExitCode(err)
		if res.GitRC == 0 {
			// An error with no exit code (the output could not be
			// read): a failed check all the same.
			res.GitRC = 1
		}
	}
	return res
}

// findTop returns the physical path of dir and the first directory at or
// above it that has a .git entry ("" when none has one). A dir that does
// not resolve has no checkout.
func findTop(dir string) (project, top string) {
	abs, err := filepath.Abs(dir)
	if err != nil {
		return "", ""
	}
	if project, err = filepath.EvalSymlinks(abs); err != nil {
		return "", ""
	}
	for d := project; ; {
		if _, err := os.Stat(filepath.Join(d, ".git")); err == nil {
			return project, d
		}
		parent := filepath.Dir(d)
		if parent == d {
			return project, ""
		}
		d = parent
	}
}

func isFile(path string) bool {
	info, err := os.Stat(path)
	return err == nil && !info.IsDir()
}

// Parse reads the output of git status --porcelain=v2 and returns each
// submodule that is not at its pinned commit or has changes. A line of a
// file or a directory (sub field "N..."), an untracked or ignored entry
// ("?", "!") and a line of another shape do not count, and neither does a
// submodule line with no change flag (a submodule that is not initialised
// and whose directory is gone).
func Parse(out string) []Off {
	var offs []Off
	for line := range strings.SplitSeq(out, "\n") {
		typ, rest, ok := strings.Cut(line, " ")
		if !ok {
			continue
		}
		// The number of fields between the type and the path.
		var n int
		switch typ {
		case "1": // XY sub mH mI mW hH hI path
			n = 7
		case "2": // XY sub mH mI mW hH hI Xscore path<TAB>origPath
			n = 8
		case "u": // XY sub m1 m2 m3 mW h1 h2 h3 path
			n = 9
		default:
			continue
		}
		f := strings.SplitN(rest, " ", n+1)
		if len(f) != n+1 {
			continue
		}
		xy, sub, path := f[0], f[1], f[n]
		if len(xy) != 2 || len(sub) != 4 || sub[0] != 'S' || path == "" {
			continue
		}
		if typ == "2" {
			path, _, _ = strings.Cut(path, "\t")
		}
		o := Off{
			Path:      path,
			Moved:     typ == "u" || xy[0] != '.' || sub[1] == 'C',
			Modified:  sub[2] == 'M',
			Untracked: sub[3] == 'U',
		}
		if o.Moved || o.Modified || o.Untracked {
			offs = append(offs, o)
		}
	}
	return offs
}

// Summary is the submodules of offs in one text: "<path> (<states>)",
// separated by "; " (the one [warn] line of `lo build`).
func Summary(offs []Off) string {
	parts := make([]string, 0, len(offs))
	for _, o := range offs {
		parts = append(parts, o.Path+" ("+o.States()+")")
	}
	return strings.Join(parts, "; ")
}
