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
// directory, the file of a linked worktree or of a submodule, or a symbolic
// link, also one whose target is gone). Without a .git entry the project
// has no pins, and git does not run. A .git entry that git cannot use (a
// symbolic link to nothing) makes git fail, so the check fails. A lookup of
// .git that fails for another reason than a missing entry counts as an
// entry too. Else Check reads the repository of the checkout at the top of
// its work tree, with no pathspec, with two calls:
//
//	git -c core.fsmonitor=false -C <top> --git-dir=<top>/.git --work-tree=<top> \
//	    status --porcelain=v2 -z --ignore-submodules=dirty --untracked-files=no
//	git -c core.fsmonitor=false -C <top> --git-dir=<top>/.git --work-tree=<top> \
//	    ls-files --stage -v -z
//
// and each initialised submodule in it, nested ones included, with five:
//
//	git ... -C <sub> --git-dir=<sub>/.git --work-tree=<sub> rev-parse HEAD
//	git ... status (as above), git ... ls-files --stage -v -z
//	git ... ls-files --others --directory --no-empty-directory --exclude-per-directory=.gitignore -z
//	git ... ls-files --others -z -- ':(glob)**/.gitignore'
//
// <top> is the top of the work tree of the repository: the directory with
// the .git entry. --git-dir and --work-tree bind each call to that
// repository and that directory, so that a core.worktree setting cannot
// point git at another tree than the one that the render reads.
//
// The check reads every gitlink of the checkout, also one outside the
// project directory: a kustomization can read a folder next to the project
// (../../vendor/lib). Each path of a Result is relative to the project
// directory, with a ../ for each folder up.
//
// A run can also read directories and files outside the checkout of the
// project: the folder of the domain (PATH_CLUSTERS can point at another
// checkout), the folder of an entry, a folder that a kustomization of an
// entry reads, a values file. Check finds the checkout of each such path
// (the also arguments) in the same way (for a file, from the folder of the
// file that its links lead to). A checkout that is itself a submodule of
// another checkout gets its pin from that other checkout: Check goes up
// from it to the outermost checkout that holds it (git rev-parse
// --show-superproject-working-tree, once for each level) and reads that
// one, which reads the submodule with its pin. The way up stops at the
// checkout of the project, so a path in a submodule of the project does not
// make Check read a checkout that holds the project. When a checkout that
// Check reads holds the project all the same (the project is a submodule
// of it, at any depth), Check skips the gitlink of the project and the
// state of each gitlink between that checkout and the project: lo does not
// check the pin of the project (see checker.walk). Check reads each
// checkout once. The paths of another checkout are
// relative to the project directory too (../main/vendor/lib). When git
// names no checkout above a submodule, the way up stops there, and Check
// reads the submodule as a checkout of its own and also in the checkout
// that holds it: a submodule that an earlier checkout listed is not listed
// again.
//
// The ls-files --stage call gives the gitlinks (mode 160000) and the commit
// that the index pins for each one: the index tells whether there is a
// submodule, not .gitmodules, so a gitlink with no .gitmodules entry is
// checked by its path. A submodule is not at the pinned commit when the
// HEAD of its checkout (the rev-parse call) is not the commit of the index,
// when the index has no record of stage 0 for the gitlink (a merge
// conflict, also one against a file: records of stages 1 to 3 only), or
// when the status call of its parent names it: a staged change of the
// gitlink, a merge conflict, or a staged removal. --ignore-submodules=dirty
// overrides each ignore setting of the git configuration and of
// .gitmodules, and leaves the changes inside a submodule to the calls in
// that submodule. With -v the ls-files call also gives the tag of each
// record. git status does not compare a record that is marked
// assume-unchanged (a lowercase tag) or skip-worktree (S): such a file
// counts as a change of its repository, and such a gitlink is off. An
// assume-unchanged record counts always. A skip-worktree file counts when
// it is on disk (a sparse checkout leaves it out), and a skip-worktree
// gitlink when its path holds something: as for a submodule that is not
// initialised, a path that is gone or an empty directory renders nothing.
//
// The untracked files of a submodule come from the two ls-files --others
// calls. The first one reads the .gitignore files of the work tree only,
// not core.excludesFile and not info/exclude, so a configuration of the
// host or of the repository cannot hide an untracked file. With --directory
// it prints a folder that git does not track as one record, not each file
// in it, so a large untracked folder (a build output, a cache) does not
// make a long list; --no-empty-directory leaves out a folder that holds no
// file that counts (an empty one, or one with ignored files only), as the
// call without --directory does. The check only asks whether the call
// prints a record. The second one
// lists each untracked .gitignore file with no exclude rule: an untracked
// .gitignore file with the line * hides itself and each untracked file of
// its folder from the first call, so it counts. core.fsmonitor=false keeps git from
// starting a file system monitor hook of the repository. The calls run
// without the variables that point git at another repository, add git
// configuration or change how git reads a pathspec (GIT_DIR, the others in
// gitEnvUnset such as GIT_LITERAL_PATHSPECS, and each GIT_CONFIG_KEY_<n> and
// GIT_CONFIG_VALUE_<n>), with GIT_OPTIONAL_LOCKS=0, so that git does not
// write the index, and with GIT_NO_REPLACE_OBJECTS=1, so that a replace ref
// cannot hide a change.
//
// A git that fails, or that is not found, is a failed check, also when the
// checkout has no .gitmodules file: the index, not .gitmodules, lists the
// gitlinks. Each git call has a time limit (gitTimeout, 60 s). A call that
// has not ended then is stopped (its process group: SIGTERM, then SIGKILL
// after 5 s), and the check fails with exit code 124 (the code of
// timeout(1)) and the text "lo stopped git after 60 s".
//
// The changed and untracked files of the checkout itself never count, in
// the project directory or outside it: only its submodules count. A
// submodule that is not initialised (no .git entry in its directory) has
// nothing of its own to render when its directory is gone or empty, and it
// does not count. When its path holds files, the render reads them, and it
// counts.
package submodules

import (
	"bytes"
	"context"
	"errors"
	"io/fs"
	"iter"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/kernpilot/lok8s/internal/execx"
)

// gitEnvUnset are the variables that make git read another repository, an
// index or object store other than the checkout's own (a git hook exports
// some of them), that add git configuration (GIT_CONFIG_COUNT with its
// GIT_CONFIG_KEY_<n> and GIT_CONFIG_VALUE_<n>, which unsetEnv adds, and
// GIT_CONFIG_PARAMETERS, the -c settings of a calling git), or that change
// how git reads a pathspec.
var gitEnvUnset = []string{
	"GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR",
	"GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_NAMESPACE",
	"GIT_CONFIG_COUNT", "GIT_CONFIG_PARAMETERS",
	// The variables that change how git reads a pathspec:
	// GIT_LITERAL_PATHSPECS=1 makes ':(glob)**/.gitignore' a literal path,
	// so the call that lists the untracked .gitignore files finds none.
	"GIT_LITERAL_PATHSPECS", "GIT_GLOB_PATHSPECS", "GIT_NOGLOB_PATHSPECS", "GIT_ICASE_PATHSPECS",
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

// gitTimeout is the time limit of one git call (bash:
// submodules::_git_bound). A call reads one repository of the local disk
// and ends in less than a second in the normal case, also in a large
// checkout (the untracked files come as folders, with --directory). The
// limit is for a git that does not end: a file system that does not
// answer, a lock that a hung process holds. lo build and lo bootstrap wait
// for each call, so without a limit they would wait for ever. 60 s leaves
// room for a cold disk cache. A test sets a shorter limit.
var gitTimeout = 60 * time.Second

// gitGrace is the time from the stop of a git call (SIGTERM to its process
// group) to the SIGKILL, for a git that does not end on SIGTERM (bash:
// submodules::_git_grace, the -k of timeout(1)). A test sets a shorter
// grace.
var gitGrace = 5 * time.Second

// gitTimeoutRC is the exit code of a git call that lo stopped at
// gitTimeout: the code of timeout(1), which the bash twin runs.
const gitTimeoutRC = 124

// Off is a submodule that is not at the commit that the project pins, or
// that has changes.
type Off struct {
	// Path is the path of the submodule relative to the project directory,
	// as it is on disk (Printable gives the text for a line). A submodule
	// outside the project directory has a ../ for each folder up.
	Path string
	// Moved: the HEAD of the submodule is not the commit that the index of
	// its parent pins, the index has no record of stage 0 for the gitlink
	// (a merge conflict), or the parent has a staged change of the gitlink,
	// a merge conflict of it, or a staged removal of it.
	Moved bool
	// Tagged: the index of the parent marks the gitlink assume-unchanged, or
	// skip-worktree while its path is not gone or empty, so git status skips
	// it.
	Tagged bool
	// Modified: the submodule has changes to tracked files, staged or not.
	Modified bool
	// Untracked: the submodule has untracked files (files that a .gitignore
	// file of the submodule leaves out do not count), or an untracked
	// .gitignore file.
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
	// GitDir is the physical path of the directory where the git call that
	// failed ran: the top of a checkout or of a submodule ("" when GitRC is
	// 0).
	GitDir string
	// Off are the submodules of the checkouts that are not at their pinned
	// commit or have changes, nested ones included: each one after the
	// submodule that holds it, in the order of the paths of each
	// repository, the checkout of the project first.
	Off []Off
	// Tops are the physical paths of the top of each checkout whose read
	// found an Off of the list, each once, in the order of the reads. When
	// no Off is found, Tops is empty.
	Tops []string
}

// Equal reports whether r and o found the same state.
func (r Result) Equal(o Result) bool {
	return r.Checked == o.Checked && r.Dir == o.Dir && r.GitRC == o.GitRC && r.GitErr == o.GitErr &&
		r.GitDir == o.GitDir && slices.Equal(r.Off, o.Off) && slices.Equal(r.Tops, o.Tops)
}

// GitFailure is the text of the git call that failed (bash:
// submodules::git_failure): "git exited <rc>", then " in '<dir>'" with the
// directory where the call ran (GitDir, its control characters replaced by
// "?"), then ": <line>" with the first line of its stderr (GitErr), each
// part only when it is set.
func (r Result) GitFailure() string {
	s := "git exited " + strconv.Itoa(r.GitRC)
	if r.GitDir != "" {
		s += " in '" + strings.ReplaceAll(Printable(r.GitDir), "'", `'\''`) + "'"
	}
	if r.GitErr != "" {
		s += ": " + r.GitErr
	}
	return s
}

// Check reads the state of the submodules of the git checkout of the
// project directory dir, and of the checkout of each path of also (a
// directory or a file that the run reads besides the project), each
// checkout once: the checkout of the project first, then in the order of
// also. The checkout of a path of also is the outermost checkout that holds
// the checkout of the path as a submodule (up to the checkout of the
// project). A path that does not resolve, or that is in no checkout, adds
// nothing. A cancel of ctx gives a Result with a GitRC: the caller checks
// ctx.Err() first.
func Check(ctx context.Context, r execx.Runner, dir string, also ...string) Result {
	project, top := findTop(dir)
	if project == "" {
		return Result{}
	}
	var found []string
	for _, d := range also {
		if _, t := findTop(d); t != "" && !slices.Contains(found, t) {
			found = append(found, t)
		}
	}
	if top == "" && len(found) == 0 {
		return Result{}
	}
	res := Result{Checked: true, Dir: project}
	c := checker{ctx: ctx, r: r, unset: unsetEnv(), project: top}
	fail := func(err *gitError) Result {
		res.GitRC, res.GitErr, res.GitDir = err.rc, err.line, err.dir
		res.Off, res.Tops = nil, nil
		return res
	}
	var tops []string
	if top != "" {
		tops = append(tops, top)
	}
	for _, t := range found {
		outer, err := c.outermost(t, top)
		if err != nil {
			return fail(err)
		}
		if !slices.Contains(tops, outer) {
			tops = append(tops, outer)
		}
	}
	in := fromRoot(project)
	listed := map[string]bool{}
	for _, t := range tops {
		// Each path of the walk is relative to the root directory, so that
		// the paths of each checkout compare.
		prefix := fromRoot(t)
		if prefix != "" {
			prefix += "/"
		}
		_, offs, err := c.walk(t, prefix, false)
		if err != nil {
			return fail(err)
		}
		found := false
		for _, o := range offs {
			if listed[o.Path] {
				continue
			}
			listed[o.Path] = true
			o.Path = fromProject(in, o.Path)
			res.Off = append(res.Off, o)
			found = true
		}
		if found {
			res.Tops = append(res.Tops, t)
		}
	}
	return res
}

// fromRoot is the physical path p relative to the root directory: p
// without the first slash ("" for the root directory).
func fromRoot(p string) string {
	return strings.TrimPrefix(filepath.ToSlash(p), "/")
}

// fromProject is the path p relative to the project directory, whose path
// is in. Both are relative to the root directory (fromRoot). The result is
// p without in when p is inside the project directory, else a ../ for each
// folder up to the first folder of in that holds p.
func fromProject(in, p string) string {
	levels := 0
	for in != "" && p != in && !strings.HasPrefix(p, in+"/") {
		if i := strings.LastIndexByte(in, '/'); i >= 0 {
			in = in[:i]
		} else {
			in = ""
		}
		levels++
	}
	up := strings.Repeat("../", levels)
	switch {
	case in == "":
		return up + p
	case p == in:
		// The project directory is the path of the gitlink.
		if up == "" {
			return "."
		}
		return strings.TrimSuffix(up, "/")
	default:
		return up + p[len(in)+1:]
	}
}

// gitError is a git call that failed, in the directory dir.
type gitError struct {
	rc   int
	line string
	dir  string
}

type checker struct {
	ctx   context.Context
	r     execx.Runner
	unset []string
	// project is the top of the checkout of the project ("" when it is in
	// no checkout). walk skips the gitlink at that path (see walk).
	project string
}

// git runs one git call at top, bound to the repository whose work tree is
// top, and returns its stdout. The call gets gitTimeout: a call that has
// not ended then is stopped, and fails with gitTimeoutRC. The stop reaches
// the process group of the call (a git starts other processes: a filter, a
// git of a submodule), SIGTERM first, SIGKILL after gitGrace, as timeout(1)
// does in bash. The call reads an empty stdin: it is not in the foreground
// process group of the terminal, and git does not read stdin for these
// calls.
func (c checker) git(top string, args ...string) (string, *gitError) {
	var out, errOut bytes.Buffer
	argv := append([]string{}, gitConfig...)
	argv = append(argv, "-C", top, "--git-dir="+filepath.Join(top, ".git"), "--work-tree="+top)
	argv = append(argv, args...)
	ctx, cancel := context.WithTimeout(c.ctx, gitTimeout)
	defer cancel()
	err := c.r.Run(ctx, execx.Cmd{
		Name:         "git",
		Args:         argv,
		Unset:        c.unset,
		Env:          append([]string{}, gitEnv...),
		Stdin:        strings.NewReader(""),
		Stdout:       &out,
		Stderr:       &errOut,
		WaitDelay:    gitGrace,
		ProcessGroup: true,
	})
	if err == nil {
		return out.String(), nil
	}
	ge := &gitError{line: FirstLine(errOut.String()), dir: top}
	switch {
	case c.ctx.Err() == nil && errors.Is(ctx.Err(), context.DeadlineExceeded):
		ge.rc, ge.line = gitTimeoutRC, "lo stopped git after "+strconv.FormatFloat(gitTimeout.Seconds(), 'f', -1, 64)+" s"
		return "", ge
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

// outermost returns the top of the outermost checkout that holds the
// checkout at top as a submodule, nested or not (top when none holds it).
// It asks git for the checkout that holds top (git rev-parse
// --show-superproject-working-tree, which prints nothing when no checkout
// pins top), then for the one that holds that one, and so on. It stops at
// the checkout of the project (project), and at an answer that is not a
// folder above the last top.
func (c checker) outermost(top, project string) (string, *gitError) {
	for top != project {
		out, gerr := c.git(top, "rev-parse", "--show-superproject-working-tree")
		if gerr != nil {
			return "", gerr
		}
		super := strings.TrimSuffix(out, "\n")
		if super == "" || !strings.HasPrefix(top, strings.TrimSuffix(super, "/")+"/") {
			return top, nil
		}
		top = super
	}
	return top, nil
}

// walk reads the repository whose work tree is top: its own changed,
// untracked and hidden files (own; the untracked files only when sub is
// set, as the checkout's own never count), and the submodules in it that
// are off, each path with prefix in front. git prints each path relative
// to top, as each call runs there with no pathspec.
//
// The checkout of the project is the source of the run, as its HEAD is: lo
// does not check its pin. A commit in a project that is a submodule of a
// parent repository comes before the parent records it, and that is the
// normal flow. So when a checkout that walk reads holds the project (a
// checkout that the run reads, or the outermost one above it), walk skips
// the gitlink of the project, and the state of each gitlink between that
// checkout and the project (a submodule that holds the project). It still
// walks into such a submodule, for its other submodules. The submodules of
// the project are read from the top of the project.
func (c checker) walk(top, prefix string, sub bool) (own Off, offs []Off, gerr *gitError) {
	out, gerr := c.git(top, "status", "--porcelain=v2", "-z", "--ignore-submodules=dirty", "--untracked-files=no")
	if gerr != nil {
		return Off{}, nil, gerr
	}
	st := ParseStatus(out)
	ls, gerr := c.git(top, "ls-files", "--stage", "-v", "-z")
	if gerr != nil {
		return Off{}, nil, gerr
	}
	idx := ParseIndex(ls)
	untracked := false
	if sub {
		others, gerr := c.git(top, "ls-files", "--others", "--directory", "--no-empty-directory", "--exclude-per-directory=.gitignore", "-z")
		if gerr != nil {
			return Off{}, nil, gerr
		}
		// An untracked .gitignore file can leave out itself and the
		// untracked files of its folder from the call above: each one
		// counts, with no exclude rule.
		ignores, gerr := c.git(top, "ls-files", "--others", "-z", "--", ":(glob)**/.gitignore")
		if gerr != nil {
			return Off{}, nil, gerr
		}
		untracked = others != "" || ignores != ""
	}
	hidden := len(idx.Assumed) > 0
	for _, p := range idx.Skipped {
		if _, err := os.Lstat(filepath.Join(top, p)); err == nil {
			hidden = true
		}
	}
	moved := map[string]bool{}
	for _, p := range st.Moved {
		moved[p] = true
	}
	for _, l := range idx.Links {
		// A gitlink with no record of stage 0 (a merge conflict) has no
		// pinned commit: it is moved, whatever the status prints.
		o := Off{Path: prefix + l.Path, Moved: moved[l.Path] || l.Pin == ""}
		delete(moved, l.Path)
		path := filepath.Join(top, l.Path)
		if c.project != "" && path == c.project {
			continue
		}
		holds := c.project != "" && strings.HasPrefix(c.project, path+"/")
		state := gitlinkState(path)
		o.Tagged = l.Assumed || (l.Skipped && state != linkEmpty)
		var nested []Off
		switch state {
		case linkCheckout:
			head, gerr := c.git(path, "rev-parse", "HEAD")
			if gerr != nil {
				return Off{}, nil, gerr
			}
			if l.Pin != "" && strings.TrimSpace(head) != l.Pin {
				o.Moved = true
			}
			subOwn, n, gerr := c.walk(path, prefix+l.Path+"/", true)
			if gerr != nil {
				return Off{}, nil, gerr
			}
			o.Modified, o.Untracked, o.Hidden, nested = subOwn.Modified, subOwn.Untracked, subOwn.Hidden, n
		case linkFilled:
			o.NotCheckedOut = true
		}
		if o.off() && !holds {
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
// above it that has a .git entry ("" when none has one). The path is made
// absolute and cleaned lexically first, as kustomize reads it (a/link/..
// is a), then its links are resolved. dir can be a file: the search starts
// at the folder of the file that its links lead to. A dir that does not
// resolve has no checkout. The entry itself counts, not its target: a
// symbolic link whose target is gone is an entry, and git fails on it. A
// lookup that fails for another reason than a missing entry counts as an
// entry too, so that git runs there and fails.
func findTop(dir string) (project, top string) {
	abs, err := filepath.Abs(dir)
	if err != nil {
		return "", ""
	}
	if project, err = filepath.EvalSymlinks(abs); err != nil {
		return "", ""
	}
	start := project
	if info, err := os.Stat(project); err == nil && !info.IsDir() {
		start = filepath.Dir(project)
	}
	for d := start; ; {
		if _, err := os.Lstat(filepath.Join(d, ".git")); !errors.Is(err, fs.ErrNotExist) {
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
	for e := range statusEntries(out) {
		switch e.sub[0] {
		case 'N':
			st.Modified = true
		case 'S':
			if e.typ == "u" || e.xy[0] != '.' || e.sub[1] == 'C' {
				st.Moved = append(st.Moved, e.path)
			}
		}
	}
	return st
}

// statusEntry is one changed entry of git status --porcelain=v2 -z.
type statusEntry struct {
	// typ is "1" (a change), "2" (a rename or a copy) or "u" (a merge
	// conflict). xy has two characters, sub four.
	typ, xy, sub string
	// path is the path of the entry. orig is the origPath of a "2" entry
	// ("" for the other types).
	path, orig string
}

// statusEntries gives each changed entry of the output of git status
// --porcelain=v2 -z, in the order of the output. An untracked entry ("?"),
// an ignored entry ("!") and an entry of another shape are not given.
func statusEntries(out string) iter.Seq[statusEntry] {
	return func(yield func(statusEntry) bool) {
		fields := strings.Split(out, "\x00")
		for i := 0; i < len(fields); i++ {
			typ, rest, ok := strings.Cut(fields[i], " ")
			if !ok {
				continue
			}
			// The number of fields between the type and the path.
			var n int
			orig := ""
			switch typ {
			case "1": // XY sub mH mI mW hH hI path
				n = 7
			case "2": // XY sub mH mI mW hH hI Xscore path, then origPath
				n = 8
				i++ // origPath is the next field
				if i < len(fields) {
					orig = fields[i]
				}
			case "u": // XY sub m1 m2 m3 mW h1 h2 h3 path
				n = 9
			default:
				continue
			}
			f := strings.SplitN(rest, " ", n+1)
			if len(f) != n+1 {
				continue
			}
			e := statusEntry{typ: typ, xy: f[0], sub: f[1], path: f[n], orig: orig}
			if len(e.xy) != 2 || len(e.sub) != 4 || e.path == "" {
				continue
			}
			if !yield(e) {
				return
			}
		}
	}
}

// Link is a gitlink of the index.
type Link struct {
	Path string
	// Pin is the object of the record of stage 0: the commit that the index
	// pins. "" for a merge conflict, which has records of stages 1 to 3
	// only: the check counts such a gitlink as moved.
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
	// Symlinks are the symbolic links (mode 120000), each path once, in
	// the order of the output.
	Symlinks []string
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
		if f[0] == "120000" {
			// A merge conflict gives one record for each stage.
			if n := len(idx.Symlinks); n == 0 || idx.Symlinks[n-1] != path {
				idx.Symlinks = append(idx.Symlinks, path)
			}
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
