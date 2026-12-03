// Package submodules checks that the git submodules of a project are at the
// commits that the project pins (bash: utils/submodules.sh).
//
// A render reads the working tree of a submodule, not the commit that the
// project records for it (its gitlink). When a submodule is at another
// commit, or has changes, a render of the project gives other manifests
// than the pinned ones, and nothing in the render shows it. `lo bootstrap`
// stops before the render when any submodule of the project is off (a kind
// cluster only warns), and `lo build` warns. The check does not ask which
// submodules a render reads: the render can read any file of the checkout,
// and lo does not model kustomize.
//
// Check finds the git checkout of the project without git: the first
// directory up from the project directory that has a .git entry (a
// directory, or the file of a linked worktree or of a submodule). Without
// a .git entry the project has no pins, and git does not run. Else Check
// reads the repository of the project with two calls:
//
//	git -c core.fsmonitor=false -C <dir> --git-dir=<top>/.git --work-tree=<top> \
//	    status --porcelain=v2 -z --ignore-submodules=dirty --untracked-files=no -- .
//	git -c core.fsmonitor=false -C <dir> --git-dir=<top>/.git --work-tree=<top> \
//	    ls-files --stage -v -z -- .
//
// and each initialised submodule in it, nested ones included, with four:
//
//	git ... -C <sub> --git-dir=<sub>/.git --work-tree=<sub> rev-parse HEAD
//	git ... status (as above), git ... ls-files --stage -v -z -- .
//	git ... ls-files --others --exclude-per-directory=.gitignore -z -- .
//
// <top> is the top of the work tree of the repository: the directory with
// the .git entry. --git-dir and --work-tree bind each call to that
// repository and that directory, so that a core.worktree setting cannot
// point git at another tree than the one that the render reads.
//
// The ls-files --stage call gives the gitlinks (mode 160000) and the commit
// that the index pins for each one: the index tells whether there is a
// submodule, not .gitmodules, so a gitlink with no .gitmodules entry is
// checked by its path. A submodule is not at the pinned commit when the
// HEAD of its checkout (the rev-parse call) is not the commit of the index,
// or when the status call of its parent names it: a staged change of the
// gitlink, a merge conflict, or a staged removal. --ignore-submodules=dirty
// overrides each ignore setting of the git configuration and of
// .gitmodules, and leaves the changes inside a submodule to the calls in
// that submodule. With -v the ls-files call also gives the tag of each
// record. git status does not compare a record that is marked
// assume-unchanged (a lowercase tag) or skip-worktree (S): such a file
// counts as a change of its repository, and such a gitlink is off. An
// assume-unchanged record counts always, a skip-worktree record when its
// path is on disk (a sparse checkout leaves it out).
//
// The untracked files of a submodule come from the ls-files --others call:
// it reads the .gitignore files of the work tree only, not core.excludesFile
// and not info/exclude, so a configuration of the host or of the repository
// cannot hide an untracked file. core.fsmonitor=false keeps git from
// starting a file system monitor hook of the repository. The calls run
// without the variables that point git at another repository or add git
// configuration (GIT_DIR and the others in gitEnvUnset, and each
// GIT_CONFIG_KEY_<n> and GIT_CONFIG_VALUE_<n>), with GIT_OPTIONAL_LOCKS=0,
// so that git does not write the index, and with GIT_NO_REPLACE_OBJECTS=1,
// so that a replace ref cannot hide a change.
//
// A git that fails, or that is not found, is a failed check, also when the
// checkout has no .gitmodules file: the index, not .gitmodules, lists the
// gitlinks.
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
	"slices"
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

// gitEnv is the environment that each git call gets in addition: git does
// not write the index, and does not read replace refs.
var gitEnv = []string{"GIT_OPTIONAL_LOCKS=0", "GIT_NO_REPLACE_OBJECTS=1"}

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
	// Moved: the HEAD of the submodule is not the commit that the index of
	// its parent pins, or the parent has a staged change of the gitlink, a
	// merge conflict of it, or a staged removal of it.
	Moved bool
	// Tagged: the index of the parent marks the gitlink assume-unchanged, or
	// skip-worktree while its path is on disk, so git status skips it.
	Tagged bool
	// Modified: the submodule has changes to tracked files, staged or not.
	Modified bool
	// Untracked: the submodule has untracked files (files that a .gitignore
	// file of the submodule leaves out do not count).
	Untracked bool
	// Hidden: the submodule has files that git status does not compare: a
	// file marked assume-unchanged, or a file marked skip-worktree that is
	// on disk.
	Hidden bool
	// NotCheckedOut: the submodule is not initialised (its path has no .git
	// entry), but its path is not empty: the render reads what is there.
	NotCheckedOut bool
}

func (o Off) off() bool {
	return o.Moved || o.Tagged || o.Modified || o.Untracked || o.Hidden || o.NotCheckedOut
}

// States is the text of the states of o, in a fixed order.
func (o Off) States() string {
	var s []string
	if o.Moved {
		s = append(s, "not at the pinned commit")
	}
	if o.Tagged {
		s = append(s, "a gitlink that git status skips (assume-unchanged or skip-worktree)")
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
	// Checked: the project is in a git checkout (a .git entry at or above
	// the project directory), so git ran. False when there is no .git
	// entry: the project has no pins.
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

// Equal reports whether r and o found the same state.
func (r Result) Equal(o Result) bool {
	return r.Checked == o.Checked && r.Dir == o.Dir && r.GitRC == o.GitRC && r.GitErr == o.GitErr && slices.Equal(r.Off, o.Off)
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
	_, offs, err := c.walk(project, top, "", strip, false)
	if err != nil {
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
		Env:    append([]string{}, gitEnv...),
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
// changed, untracked and hidden files (own; the untracked files only when
// sub is set, as the project's own never count), and the submodules in it
// that are off, each path with prefix in front. strip is the path of dir
// in its work tree with a "/" at the end ("" when dir is the top): walk
// removes it from each status path.
func (c checker) walk(dir, top, prefix, strip string, sub bool) (own Off, offs []Off, gerr *gitError) {
	out, gerr := c.git(dir, top, "status", "--porcelain=v2", "-z", "--ignore-submodules=dirty", "--untracked-files=no", "--", ".")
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
	untracked := false
	if sub {
		others, gerr := c.git(dir, top, "ls-files", "--others", "--exclude-per-directory=.gitignore", "-z", "--", ".")
		if gerr != nil {
			return Off{}, nil, gerr
		}
		untracked = others != ""
	}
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
	for _, l := range idx.Links {
		o := Off{Path: prefix + l.Path, Moved: moved[l.Path]}
		delete(moved, l.Path)
		path := filepath.Join(dir, l.Path)
		state := gitlinkState(path)
		o.Tagged = l.Assumed || (l.Skipped && state != linkEmpty)
		var nested []Off
		switch state {
		case linkCheckout:
			head, gerr := c.git(path, path, "rev-parse", "HEAD")
			if gerr != nil {
				return Off{}, nil, gerr
			}
			if l.Pin != "" && strings.TrimSpace(head) != l.Pin {
				o.Moved = true
			}
			subOwn, n, gerr := c.walk(path, path, prefix+l.Path+"/", "", true)
			if gerr != nil {
				return Off{}, nil, gerr
			}
			o.Modified, o.Untracked, o.Hidden, nested = subOwn.Modified, subOwn.Untracked, subOwn.Hidden, n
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
	return Off{Modified: st.Modified, Untracked: untracked, Hidden: hidden}, offs, nil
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

// Status is what ParseStatus reads from one repository.
type Status struct {
	// Moved are the submodules whose commit is not the pinned one, in the
	// order of git's output.
	Moved []string
	// Modified: a tracked file of the repository has a change, staged or
	// not.
	Modified bool
}

// ParseStatus reads the output of git status --porcelain=v2 -z. A submodule
// entry (sub field "S...") is moved when its commit changed (C), when the
// gitlink is staged (X is not "."), or when it has a merge conflict; the
// other submodule entries do not count (a removed directory has no change
// flag). The entry of a file (sub field "N...") is a change of the
// repository. An untracked entry ("?"; the untracked files come from
// ls-files), an ignored entry ("!") and an entry of another shape do not
// count.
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

// Link is a gitlink of the index.
type Link struct {
	Path string
	// Pin is the object of the record of stage 0: the commit that the index
	// pins. "" for a merge conflict, which has records of stages 1 to 3
	// only (git status names it).
	Pin string
	// Assumed: the record is marked assume-unchanged (a lowercase tag).
	// Skipped: it is marked skip-worktree only (the tag S).
	Assumed, Skipped bool
}

// Index is what ParseIndex reads from one repository.
type Index struct {
	// Links are the gitlinks (mode 160000), each path once, in the order of
	// the output.
	Links []Link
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
		assumed := len(tag) == 1 && tag[0] >= 'a' && tag[0] <= 'z'
		skipped := tag == "S"
		if f[0] == "160000" {
			// A merge conflict gives one record for each stage.
			n := len(idx.Links)
			if n == 0 || idx.Links[n-1].Path != path {
				idx.Links = append(idx.Links, Link{Path: path})
				n++
			}
			l := &idx.Links[n-1]
			if f[2] == "0" {
				l.Pin = f[1]
			}
			l.Assumed = l.Assumed || assumed
			l.Skipped = l.Skipped || skipped
			continue
		}
		switch {
		case assumed:
			idx.Assumed = append(idx.Assumed, path)
		case skipped:
			idx.Skipped = append(idx.Skipped, path)
		}
	}
	return idx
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
