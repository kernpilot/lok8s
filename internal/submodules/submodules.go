// Package submodules checks that the git submodules of a project are at the
// commits that the project pins (bash: utils/submodules.sh).
//
// A render reads the working tree of a submodule, not the commit that the
// project records for it (its gitlink). When a submodule is at another
// commit, or has changes, a render of the project gives other manifests
// than the pinned ones, and nothing in the render shows it. `lo bootstrap`
// stops before the render when a submodule that the render reads is off (a
// kind cluster only warns), and `lo build` warns.
//
// Check finds the git checkout of the project without git: the first
// directory up from the project directory that has a .git entry (a
// directory, or the file of a linked worktree or of a submodule). Without
// a .git entry there is nothing to check and git does not run. Else Check
// reads each repository from the project directory down, with two calls
// each:
//
//	git -c core.fsmonitor=false -C <dir> --git-dir=<top>/.git --work-tree=<top> \
//	    status --porcelain=v2 -z --ignore-submodules=dirty --untracked-files=normal -- .
//	git -c core.fsmonitor=false -C <dir> --git-dir=<top>/.git --work-tree=<top> \
//	    ls-files --stage -v -z -- .
//
// <top> is the top of the work tree of the repository: the directory with
// the .git entry. --git-dir and --work-tree bind each call to that
// repository and that directory, so that a core.worktree setting cannot
// point git at another tree than the one that the render reads.
//
// The status call gives the submodules whose commit is not the pinned one
// (--ignore-submodules=dirty overrides each ignore setting of the git
// configuration and of .gitmodules, and leaves the changes inside a
// submodule to the call in that submodule), and the changed and untracked
// files of the repository itself. The ls-files call gives the gitlinks: the
// index tells whether there is a submodule, not .gitmodules, so a gitlink
// with no .gitmodules entry is checked by its path. With -v it also gives
// the tag of each file. git status does not compare a file that is marked
// assume-unchanged (a lowercase tag) or skip-worktree (S), so such a file
// counts as a change of its repository: an assume-unchanged file always,
// a skip-worktree file when it is on disk (a sparse checkout leaves it
// out). Check then reads each initialised submodule in the same way, with
// its own calls, so that an ignore setting inside a submodule cannot hide
// a nested submodule. --untracked-files=normal overrides
// status.showUntrackedFiles, and core.fsmonitor=false keeps git from
// starting a file system monitor hook of the repository. The calls run
// without the variables that point git at another repository or add git
// configuration (GIT_DIR and the others in gitEnvUnset, and each
// GIT_CONFIG_KEY_<n> and GIT_CONFIG_VALUE_<n>), and with
// GIT_OPTIONAL_LOCKS=0, so that git does not write the index.
//
// A checkout with no .gitmodules file on a host without git gets no check:
// a git that is not found there means that there is nothing that lo can
// check, not a failed check. With a .gitmodules file, a git that is not
// found is a failed check.
//
// git status -z prints each path relative to the top of the work tree, and
// git ls-files prints it relative to the directory that it runs in. For a
// project in a subdirectory of its checkout, Check removes the path of the
// project in the checkout from the status paths of the first repository.
//
// The changes of the project itself never count. A submodule that is not
// initialised (no .git entry in its directory) has nothing of its own to
// render when its directory is gone or empty, and it does not count. When
// its path holds files, the render reads them, and it counts.
package submodules

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"strings"

	"github.com/kernpilot/lok8s/internal/execx"
)

// gitEnvUnset are the variables that make git read another repository, an
// index or object store other than the checkout's own (a git hook exports
// some of them), or that add git configuration (GIT_CONFIG_COUNT with its
// GIT_CONFIG_KEY_<n> and GIT_CONFIG_VALUE_<n>, which unsetEnv adds, and
// GIT_CONFIG_PARAMETERS, the -c settings of a calling git).
var gitEnvUnset = []string{
	"GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR",
	"GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_NAMESPACE",
	"GIT_CONFIG_COUNT", "GIT_CONFIG_PARAMETERS",
}

// unsetEnv is gitEnvUnset and the name of each GIT_CONFIG_KEY_<n> and
// GIT_CONFIG_VALUE_<n> of the environment.
func unsetEnv() []string {
	names := append([]string{}, gitEnvUnset...)
	for _, kv := range os.Environ() {
		name, _, _ := strings.Cut(kv, "=")
		if strings.HasPrefix(name, "GIT_CONFIG_KEY_") || strings.HasPrefix(name, "GIT_CONFIG_VALUE_") {
			names = append(names, name)
		}
	}
	return names
}

// gitConfig comes before each git command. git passes a -c setting on to
// the git processes that it starts.
var gitConfig = []string{"-c", "core.fsmonitor=false"}

// Off is a submodule that is not at the commit that the project pins, or
// that has changes.
type Off struct {
	// Path is the path of the submodule relative to the project directory,
	// as it is on disk (Printable gives the text for a line).
	Path string
	// Moved: the HEAD of the submodule is not the commit that the HEAD of
	// the project pins (a commit in the submodule, another checkout, a
	// staged change of the gitlink, or a merge conflict).
	Moved bool
	// Modified: the submodule has changes to tracked files, staged or not.
	Modified bool
	// Untracked: the submodule has untracked files (files that its
	// .gitignore leaves out do not count).
	Untracked bool
	// Hidden: the submodule has files that git status does not compare: a
	// file marked assume-unchanged, or a file marked skip-worktree that is
	// on disk.
	Hidden bool
	// NotCheckedOut: the submodule is not initialised (its path has no .git
	// entry), but its path is not empty: the render reads what is there.
	NotCheckedOut bool
}

func (o Off) off() bool { return o.Moved || o.Modified || o.Untracked || o.Hidden || o.NotCheckedOut }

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
	if o.Hidden {
		s = append(s, "files that git status skips (assume-unchanged or skip-worktree)")
	}
	if o.NotCheckedOut {
		s = append(s, "not checked out, but not empty")
	}
	return strings.Join(s, ", ")
}

// Result is what Check found.
type Result struct {
	// Checked: the project is in a git checkout, so git ran. False when
	// there is nothing to check: no .git entry, or no .gitmodules file and
	// no git.
	Checked bool
	// Dir is the physical path of the project directory: the base of each
	// Off.Path. Set when Checked.
	Dir string
	// GitRC is the exit code of the first git call that failed (127: git
	// is not found, or does not start; an exit code of 126 is 127 too). 0
	// when each call exited 0.
	GitRC int
	// GitErr is the first line of the stderr of the git call that failed,
	// without control characters ("" when it printed nothing, and for
	// GitRC 127).
	GitErr string
	// Off are the submodules that are not at their pinned commit or have
	// changes, nested ones included: each one after the submodule that
	// holds it, in the order of the paths of each repository.
	Off []Off
}

// Check reads the state of the submodules inside the project directory
// dir. A cancel of ctx gives a Result with a GitRC: the caller checks
// ctx.Err() first.
func Check(ctx context.Context, r execx.Runner, dir string) Result {
	project, top := findTop(dir)
	if top == "" {
		return Result{}
	}
	res := Result{Checked: true, Dir: project}
	c := checker{ctx: ctx, r: r, unset: unsetEnv()}
	strip := ""
	if rel, err := filepath.Rel(top, project); err == nil && rel != "." {
		strip = filepath.ToSlash(rel) + "/"
	}
	_, offs, err := c.walk(project, top, "", strip)
	if err != nil {
		// No .gitmodules and no git: nothing that lo can check.
		if err.rc == 127 && !isFile(filepath.Join(top, ".gitmodules")) {
			return Result{}
		}
		res.GitRC, res.GitErr = err.rc, err.line
		return res
	}
	res.Off = offs
	return res
}

// gitError is a git call that failed.
type gitError struct {
	rc   int
	line string
}

type checker struct {
	ctx   context.Context
	r     execx.Runner
	unset []string
}

// git runs one git call in dir, bound to the repository whose work tree is
// top, and returns its stdout.
func (c checker) git(dir, top string, args ...string) (string, *gitError) {
	var out, errOut bytes.Buffer
	argv := append([]string{}, gitConfig...)
	argv = append(argv, "-C", dir, "--git-dir="+filepath.Join(top, ".git"), "--work-tree="+top)
	argv = append(argv, args...)
	err := c.r.Run(c.ctx, execx.Cmd{
		Name:   "git",
		Args:   argv,
		Unset:  c.unset,
		Env:    []string{"GIT_OPTIONAL_LOCKS=0"},
		Stdout: &out,
		Stderr: &errOut,
	})
	if err == nil {
		return out.String(), nil
	}
	ge := &gitError{line: FirstLine(errOut.String())}
	switch {
	case execx.LaunchFailed(err):
		ge.rc = 127
	default:
		ge.rc = execx.ExitCode(err)
		if ge.rc == 0 {
			// An error with no exit code (the output could not be read):
			// a failed check all the same.
			ge.rc = 1
		}
	}
	// 126 and 127 are a git that is not found or does not start (the exit
	// codes of a shell for it): 127, with no stderr line, as in bash.
	if ge.rc == 126 || ge.rc == 127 {
		ge.rc, ge.line = 127, ""
	}
	return "", ge
}

// walk reads the repository at dir, whose work tree is top: its own
// changed, untracked and hidden files (own), and the submodules in it that
// are off, each path with prefix in front. strip is the path of dir in its
// work tree with a "/" at the end ("" when dir is the top): walk removes it
// from each status path.
func (c checker) walk(dir, top, prefix, strip string) (own Off, offs []Off, gerr *gitError) {
	out, gerr := c.git(dir, top, "status", "--porcelain=v2", "-z", "--ignore-submodules=dirty", "--untracked-files=normal", "--", ".")
	if gerr != nil {
		return Off{}, nil, gerr
	}
	st := ParseStatus(out)
	for i, p := range st.Moved {
		st.Moved[i] = strings.TrimPrefix(p, strip)
	}
	ls, gerr := c.git(dir, top, "ls-files", "--stage", "-v", "-z", "--", ".")
	if gerr != nil {
		return Off{}, nil, gerr
	}
	idx := ParseIndex(ls)
	hidden := len(idx.Assumed) > 0
	for _, p := range idx.Skipped {
		if _, err := os.Lstat(filepath.Join(dir, p)); err == nil {
			hidden = true
		}
	}
	moved := map[string]bool{}
	for _, p := range st.Moved {
		moved[p] = true
	}
	for _, p := range idx.Links {
		o := Off{Path: prefix + p, Moved: moved[p]}
		delete(moved, p)
		var nested []Off
		switch path := filepath.Join(dir, p); gitlinkState(path) {
		case linkCheckout:
			sub, n, gerr := c.walk(path, path, prefix+p+"/", "")
			if gerr != nil {
				return Off{}, nil, gerr
			}
			o.Modified, o.Untracked, o.Hidden, nested = sub.Modified, sub.Untracked, sub.Hidden, n
		case linkFilled:
			o.NotCheckedOut = true
		}
		if o.off() {
			offs = append(offs, o)
		}
		offs = append(offs, nested...)
	}
	// A submodule line of the status with no gitlink in the index (a staged
	// removal of the submodule).
	for _, p := range st.Moved {
		if moved[p] {
			offs = append(offs, Off{Path: prefix + p, Moved: true})
		}
	}
	return Off{Modified: st.Modified, Untracked: st.Untracked, Hidden: hidden}, offs, nil
}

const (
	linkEmpty    = iota // the path is gone, or an empty directory
	linkCheckout        // a directory with a .git entry
	linkFilled          // another entry: a directory with files, a file or a link
)

// gitlinkState tells what is at the path of a gitlink. A symbolic link at
// the path is never followed.
func gitlinkState(path string) int {
	info, err := os.Lstat(path)
	if err != nil {
		return linkEmpty
	}
	if !info.IsDir() {
		return linkFilled
	}
	if _, err := os.Lstat(filepath.Join(path, ".git")); err == nil {
		return linkCheckout
	}
	if entries, err := os.ReadDir(path); err != nil || len(entries) > 0 {
		return linkFilled
	}
	return linkEmpty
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

// Status is what ParseStatus reads from one repository.
type Status struct {
	// Moved are the submodules whose commit is not the pinned one, in the
	// order of git's output.
	Moved []string
	// Modified: a tracked file of the repository has a change, staged or
	// not. Untracked: the repository has an untracked file.
	Modified, Untracked bool
}

// ParseStatus reads the output of git status --porcelain=v2 -z. A submodule
// entry (sub field "S...") is moved when its commit changed (C), when the
// gitlink is staged (X is not "."), or when it has a merge conflict; the
// other submodule entries do not count (a removed directory has no change
// flag). The entry of a file (sub field "N...") is a change of the
// repository, and so is an untracked entry ("?"). An ignored entry ("!") and
// an entry of another shape do not count.
func ParseStatus(out string) Status {
	var st Status
	fields := strings.Split(out, "\x00")
	for i := 0; i < len(fields); i++ {
		typ, rest, ok := strings.Cut(fields[i], " ")
		if !ok {
			continue
		}
		// The number of fields between the type and the path.
		var n int
		switch typ {
		case "1": // XY sub mH mI mW hH hI path
			n = 7
		case "2": // XY sub mH mI mW hH hI Xscore path, then origPath
			n = 8
			i++ // origPath is the next field
		case "u": // XY sub m1 m2 m3 mW h1 h2 h3 path
			n = 9
		case "?":
			if rest != "" {
				st.Untracked = true
			}
			continue
		default:
			continue
		}
		f := strings.SplitN(rest, " ", n+1)
		if len(f) != n+1 {
			continue
		}
		xy, sub, path := f[0], f[1], f[n]
		if len(xy) != 2 || len(sub) != 4 || path == "" {
			continue
		}
		switch sub[0] {
		case 'N':
			st.Modified = true
		case 'S':
			if typ == "u" || xy[0] != '.' || sub[1] == 'C' {
				st.Moved = append(st.Moved, path)
			}
		}
	}
	return st
}

// Index is what ParseIndex reads from one repository.
type Index struct {
	// Links are the paths of the gitlinks (mode 160000), each once, in the
	// order of the output.
	Links []string
	// Assumed are the files marked assume-unchanged (a lowercase tag), and
	// Skipped the files marked skip-worktree only (the tag S), in the order
	// of the output. A gitlink is in neither list.
	Assumed, Skipped []string
}

// ParseIndex reads the output of git ls-files --stage -v -z: records of the
// form "<tag> <mode> <object> <stage>\t<path>" (a record without the tag
// is read too, with no tag).
func ParseIndex(out string) Index {
	var idx Index
	for rec := range strings.SplitSeq(out, "\x00") {
		meta, path, ok := strings.Cut(rec, "\t")
		if !ok || path == "" {
			continue
		}
		f := strings.Split(meta, " ")
		tag := ""
		if len(f) == 4 {
			tag, f = f[0], f[1:]
		}
		if len(f) != 3 {
			continue
		}
		if f[0] == "160000" {
			// A merge conflict gives one entry for each stage.
			if n := len(idx.Links); n == 0 || idx.Links[n-1] != path {
				idx.Links = append(idx.Links, path)
			}
			continue
		}
		switch {
		case len(tag) == 1 && tag[0] >= 'a' && tag[0] <= 'z':
			idx.Assumed = append(idx.Assumed, path)
		case tag == "S":
			idx.Skipped = append(idx.Skipped, path)
		}
	}
	return idx
}

// Reads is what a render reads: Paths are files and directories that it
// reads, Dirs are directories that it reads whole. Each path is absolute
// and physical (symbolic links resolved).
type Reads struct {
	Paths []string
	Dirs  []string
}

// InScope returns the offs whose submodule a render reads (r): a read path
// is the directory of the submodule or is inside it, or the submodule is
// inside a directory that the render reads whole. dir is the base of each
// Off.Path (Result.Dir).
func InScope(offs []Off, dir string, r Reads) []Off {
	var in []Off
	for _, o := range offs {
		if r.reads(filepath.Join(dir, o.Path)) {
			in = append(in, o)
		}
	}
	return in
}

// reads reports whether the render reads something of the submodule at
// the path sub.
func (r Reads) reads(sub string) bool {
	for _, p := range r.Paths {
		if within(p, sub) {
			return true
		}
	}
	for _, d := range r.Dirs {
		if within(sub, d) || within(d, sub) {
			return true
		}
	}
	return false
}

// within reports whether path is dir or inside it.
func within(path, dir string) bool {
	return path == dir || strings.HasPrefix(path, strings.TrimSuffix(dir, "/")+"/")
}

// Printable is s with each control character (a byte below 0x20, and 0x7f)
// replaced by "?": the text of a path in a line of lo.
func Printable(s string) string {
	b := []byte(s)
	for i, c := range b {
		if c < 0x20 || c == 0x7f {
			b[i] = '?'
		}
	}
	return string(b)
}

// FirstLine is the first line of s, without its control characters (a byte
// below 0x20, and 0x7f).
func FirstLine(s string) string {
	line, _, _ := strings.Cut(s, "\n")
	b := make([]byte, 0, len(line))
	for i := 0; i < len(line); i++ {
		if c := line[i]; c >= 0x20 && c != 0x7f {
			b = append(b, c)
		}
	}
	return string(b)
}

// Summary is the submodules of offs in one text: "<path> (<states>)",
// separated by "; " (the one [warn] line of `lo build`).
func Summary(offs []Off) string {
	parts := make([]string, 0, len(offs))
	for _, o := range offs {
		parts = append(parts, Printable(o.Path)+" ("+o.States()+")")
	}
	return strings.Join(parts, "; ")
}
