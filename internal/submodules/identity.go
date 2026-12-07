package submodules

// The source identity (bash: stamp::identity in utils/stamp.sh). `lo build`
// reads it before and after the render and writes it into the build stamp
// (internal/build/stamp.go). `lo deploy` reads it again and refuses an
// artifact when the two differ: the checkout is not the one that built the
// artifact.
//
// The identity has the folder of the project in its checkout (Project), and
// one Source for each repository that a render can read:
//
//   - the checkout of the project;
//   - each initialised submodule of a repository that the identity reads,
//     nested ones included;
//   - the checkout of each root directory (IdentityOptions.Roots:
//     PATH_CLUSTERS, PATH_LOK8S and each service directory) that is not in
//     a repository that the identity reads already.
//
// Each repository is read once, and as a whole. For each one the identity
// runs, with the binding, the environment and the time limit of
// checker.git:
//
//	git ... rev-parse --verify -q HEAD
//	git ... status --porcelain=v2 -z --ignore-submodules=all --untracked-files=no --no-renames
//	git ... ls-files --stage -v -z
//	git ... ls-files --others -z --exclude-standard
//	git ... ls-files --others -z -- :(glob)**/.gitignore
//
// The changes of a repository are the change records of these paths:
//
//   - each tracked path that git status names (a change, staged or not, a
//     deletion; a submodule entry does not count, as each submodule has its
//     own Source);
//   - each file marked assume-unchanged, and each file marked skip-worktree
//     that is on disk (git status does not compare them);
//   - each untracked file that git does not exclude, and each untracked
//     .gitignore file. These are the untracked files that git status shows:
//     git excludes a file with .gitignore, .git/info/exclude and
//     core.excludesFile. A file that a person hides with one of these is
//     not in the identity. lo trusts them as it trusts .gitignore: the
//     identity finds a stale artifact, it does not stop a hostile person;
//   - for each symbolic link of the repository, tracked or counted above,
//     that leads to a regular file outside each checkout that the identity
//     reads: the bytes of that file (linkRecord). A file in one of these
//     checkouts counts there, as each other file of the checkout. A link
//     that leads to a directory outside these checkouts is an error: lo
//     cannot fingerprint that directory.
//
// A path for which IdentityOptions.Exclude is true does not count: the
// outputs of lo build and the secret stores (the stamp has its own digest
// of the store). A change record is "<path>\t<mode>\t<id>\x00" (Record), the
// record of the target of a link "<path>\ttarget\t<id>\x00". The records are
// sorted by their bytes, and the changes are "sha256:" and the hex SHA-256
// of all records, or "clean" when there is no record. lo reads the bytes of
// each file itself: it does not run git hash-object, so no filter of
// .gitattributes runs.
//
// A gitlink that is not initialised gives a Source with the commit that
// its parent pins: "uninitialized" when its path is gone or empty, else the
// digest of the files at its path (TreeRecords), as a render reads them.
//
// Not in the identity (the docs name them): files that git excludes, a
// repository that is not a submodule and not the checkout of a root
// directory, the environment, and remote inputs.

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"github.com/kernpilot/lok8s/internal/execx"
)

// Source is one repository of the source identity: the line "source <path>
// <head> <changes>" of the build stamp.
type Source struct {
	// Path is the top of the repository relative to the project directory
	// (a ../ for each folder up), as Printable gives it: "." for a project
	// at the top of its checkout.
	Path string
	// Head is the commit of HEAD. "none": the repository has no commit, or
	// the project is in no checkout. For a gitlink that is not initialised:
	// the commit that its parent pins ("none" for a merge conflict).
	Head string
	// Changes is "clean", "sha256:<64 hex>", "uninitialized" (a gitlink
	// that is not initialised, at a path that is gone or empty), or "none"
	// (the project is in no checkout).
	Changes string
}

// Identity is the source identity of a project.
type Identity struct {
	// Git: the project directory is in a git checkout.
	Git bool
	// Project is the path of the project directory relative to the top of
	// its checkout, as Printable gives it (git rev-parse --show-prefix
	// without the last "/"): "." at the top, "none" in no checkout. Two
	// projects in one checkout have the same Sources, but not the same
	// Project.
	Project string
	// Sources: the checkout of the project first ("." none none when the
	// project is in no checkout), then each other repository in the byte
	// order of its Path.
	Sources []Source
}

// IdentityOptions are the root directories and the exclusions of
// ReadIdentity.
type IdentityOptions struct {
	// Roots are the input directories of a render. The identity also reads
	// the checkout of each one that is not in the checkout of the project.
	// A directory that does not resolve adds nothing.
	Roots []string
	// Exclude reports a physical path that does not count. nil: each path
	// counts.
	Exclude func(path string) bool
}

// IdentityError is a git call of ReadIdentity that failed (its text is the
// text of Result.GitFailure), or a link that lo cannot fingerprint (Text).
type IdentityError struct {
	RC   int
	Line string
	Dir  string
	// Text is the text of an error that is not a git call.
	Text string
}

func (e *IdentityError) Error() string {
	if e.Text != "" {
		return e.Text
	}
	return Result{GitRC: e.RC, GitErr: e.Line, GitDir: e.Dir}.GitFailure()
}

// ReadIdentity reads the source identity of the project directory dir. The
// error is an *IdentityError. A cancel of ctx gives an error: the caller
// checks ctx.Err() first.
func ReadIdentity(ctx context.Context, r execx.Runner, dir string, opt IdentityOptions) (Identity, error) {
	project, top := findTop(dir)
	if project == "" {
		return Identity{Project: "none", Sources: []Source{noSource()}}, nil
	}
	ir := &identityReader{
		c:       checker{ctx: ctx, r: r, unset: unsetEnv()},
		in:      fromRoot(project),
		exclude: opt.Exclude,
		read:    map[string]bool{},
	}
	var extra []string
	for _, s := range opt.Roots {
		_, t := findTop(s)
		if t != "" && t != top && !slices.Contains(extra, t) {
			extra = append(extra, t)
		}
	}
	if top != "" {
		ir.tops = append(ir.tops, top)
	}
	ir.tops = append(ir.tops, extra...)
	first := noSource()
	var rest []Source
	if top != "" {
		srcs, err := ir.repo(top)
		if err != nil {
			return Identity{}, err
		}
		first, rest = srcs[0], srcs[1:]
	}
	for _, t := range extra {
		if ir.read[t] {
			continue
		}
		srcs, err := ir.repo(t)
		if err != nil {
			return Identity{}, err
		}
		rest = append(rest, srcs...)
	}
	slices.SortStableFunc(rest, func(a, b Source) int { return strings.Compare(a.Path, b.Path) })
	return Identity{Git: top != "", Project: projectIn(project, top), Sources: append([]Source{first}, rest...)}, nil
}

// projectIn is the Project of the physical project directory project in
// the checkout whose top is top ("" for no checkout).
func projectIn(project, top string) string {
	switch {
	case top == "":
		return "none"
	case project == top:
		return "."
	}
	return Printable(strings.TrimPrefix(strings.TrimPrefix(project, top), "/"))
}

// noSource is the Source of a project in no checkout.
func noSource() Source { return Source{Path: ".", Head: "none", Changes: "none"} }

type identityReader struct {
	c checker
	// in is the project directory, relative to the root directory.
	in string
	// tops are the tops of the checkout of the project and of each other
	// checkout that the identity reads (not the submodules: they are in
	// one of these).
	tops    []string
	exclude func(string) bool
	// read are the tops of the repositories and the gitlink paths that the
	// identity has read.
	read map[string]bool
}

// path is the Path of a Source at the physical path p.
func (ir *identityReader) path(p string) string {
	return Printable(fromProject(ir.in, fromRoot(p)))
}

// repo reads the repository whose work tree is top, and its submodules:
// the Source of top first, then the Source of each submodule in the order
// of the index, each nested one after the submodule that holds it.
func (ir *identityReader) repo(top string) ([]Source, *IdentityError) {
	ir.read[top] = true
	head, gerr := ir.c.git(top, "rev-parse", "--verify", "-q", "HEAD")
	switch {
	case gerr == nil:
		head = strings.TrimSpace(head)
	case gerr.rc == 1 && gerr.line == "":
		// No commit: rev-parse -q exits 1 and prints nothing.
		head = "none"
	default:
		return nil, identityError(gerr)
	}
	out, gerr := ir.c.git(top, "status", "--porcelain=v2", "-z", "--ignore-submodules=all", "--untracked-files=no", "--no-renames")
	if gerr != nil {
		return nil, identityError(gerr)
	}
	var paths []string
	for e := range statusEntries(out) {
		if e.sub[0] != 'N' {
			continue
		}
		paths = append(paths, e.path)
		if e.orig != "" {
			paths = append(paths, e.orig)
		}
	}
	ls, gerr := ir.c.git(top, "ls-files", "--stage", "-v", "-z")
	if gerr != nil {
		return nil, identityError(gerr)
	}
	idx := ParseIndex(ls)
	paths = append(paths, idx.Assumed...)
	for _, p := range idx.Skipped {
		if _, err := os.Lstat(filepath.Join(top, p)); err == nil {
			paths = append(paths, p)
		}
	}
	others, gerr := ir.c.git(top, "ls-files", "--others", "-z", "--exclude-standard")
	if gerr != nil {
		return nil, identityError(gerr)
	}
	own, gerr := ir.c.git(top, "ls-files", "--others", "-z", "--", ":(glob)**/.gitignore")
	if gerr != nil {
		return nil, identityError(gerr)
	}
	for _, out := range []string{others, own} {
		for p := range strings.SplitSeq(out, "\x00") {
			if p != "" {
				paths = append(paths, p)
			}
		}
	}
	var recs []string
	seen := map[string]bool{}
	for _, p := range paths {
		if seen[p] || ir.excluded(filepath.Join(top, p)) {
			continue
		}
		seen[p] = true
		recs = append(recs, Record(p, top+"/"+p))
	}
	// The target of each link: each tracked link, and each path above
	// that is a link.
	links := map[string]bool{}
	for _, p := range slices.Concat(idx.Symlinks, paths) {
		abs := filepath.Join(top, p)
		if links[p] || ir.excluded(abs) {
			continue
		}
		links[p] = true
		rec, err := ir.linkRecord(p, abs)
		if err != nil {
			return nil, err
		}
		if rec != "" {
			recs = append(recs, rec)
		}
	}
	srcs := []Source{{Path: ir.path(top), Head: head, Changes: changesOf(recs)}}
	for _, l := range idx.Links {
		p := filepath.Join(top, l.Path)
		if ir.read[p] {
			continue
		}
		pin := l.Pin
		if pin == "" {
			pin = "none"
		}
		switch gitlinkState(p) {
		case linkCheckout:
			sub, err := ir.repo(p)
			if err != nil {
				return nil, err
			}
			srcs = append(srcs, sub...)
		case linkEmpty:
			ir.read[p] = true
			srcs = append(srcs, Source{Path: ir.path(p), Head: pin, Changes: "uninitialized"})
		default:
			ir.read[p] = true
			srcs = append(srcs, Source{Path: ir.path(p), Head: pin, Changes: changesOf(TreeRecords(p))})
		}
	}
	return srcs, nil
}

// excluded reports whether the physical path abs does not count
// (IdentityOptions.Exclude).
func (ir *identityReader) excluded(abs string) bool {
	return ir.exclude != nil && ir.exclude(abs)
}

// linkRecord is the record of the target of the entry at abs, by the name
// rel, when it is a symbolic link to a regular file outside each checkout
// that the identity reads: "<rel>\ttarget\t<id>\x00", with the id of that
// file (fileID). It is "" for an entry that is not a link, and for a link
// that leads to nothing, to a file or a directory in a checkout that the
// identity reads (it counts there), or to an entry of another type. A link
// that leads to a directory outside these checkouts is an error: lo cannot
// fingerprint that directory.
func (ir *identityReader) linkRecord(rel, abs string) (string, *IdentityError) {
	if info, err := os.Lstat(abs); err != nil || info.Mode()&fs.ModeSymlink == 0 {
		return "", nil
	}
	target, err := filepath.EvalSymlinks(abs)
	if err != nil {
		return "", nil
	}
	info, err := os.Stat(target)
	switch {
	case err != nil:
		return "", nil
	case info.Mode().IsRegular() && !ir.inCheckout(target):
		return rel + "\ttarget\t" + fileID(target) + "\x00", nil
	case info.IsDir() && !ir.inCheckout(target):
		return "", &IdentityError{Text: "the link " + ir.path(abs) + " leads to the directory " + Printable(target) + " outside the checkout"}
	}
	return "", nil
}

// inCheckout reports whether the physical path p is in a checkout that the
// identity reads (tops).
func (ir *identityReader) inCheckout(p string) bool {
	for _, t := range ir.tops {
		if t == "/" || p == t || strings.HasPrefix(p, t+"/") {
			return true
		}
	}
	return false
}

// Ignored reports whether git ignores the file at path (git check-ignore
// -q, at the top of the checkout that holds the file): a tracked file is
// not ignored. A file in no checkout is ignored: no commit can hold it.
func Ignored(ctx context.Context, r execx.Runner, path string) (bool, error) {
	phys, top := findTop(path)
	if top == "" || phys == top {
		return true, nil
	}
	c := checker{ctx: ctx, r: r, unset: unsetEnv()}
	_, gerr := c.git(top, "check-ignore", "-q", "--", strings.TrimPrefix(phys[len(top):], "/"))
	switch {
	case gerr == nil:
		return true, nil
	case gerr.rc == 1 && gerr.line == "":
		return false, nil
	default:
		return false, identityError(gerr)
	}
}

func identityError(g *gitError) *IdentityError {
	return &IdentityError{RC: g.rc, Line: g.line, Dir: g.dir}
}

// changesOf is the changes of the records recs: "clean" when there is no
// record, else "sha256:" and the digest of the sorted records.
func changesOf(recs []string) string {
	if len(recs) == 0 {
		return "clean"
	}
	return "sha256:" + Digest(recs)
}

// Digest is the hex SHA-256 of the records recs, sorted by their bytes.
// recs itself is not changed.
func Digest(recs []string) string {
	sorted := slices.Clone(recs)
	slices.Sort(sorted)
	h := sha256.New()
	for _, r := range sorted {
		_, _ = io.WriteString(h, r)
	}
	return hex.EncodeToString(h.Sum(nil))
}

// Record is the change record of the entry at the physical path abs, by
// the name rel: "<rel>\t<mode>\t<id>\x00". The mode and the id:
//
//   - a symbolic link: 120000 and the hex SHA-256 of its target text;
//   - a regular file: 100755 when its owner has the execute bit, else
//     100644, and the hex SHA-256 of its bytes;
//   - a directory: 040000 and "directory";
//   - an entry of another type: "-" and "other";
//   - no entry: "-" and "deleted".
//
// A link or a file that lo cannot read has the id "unreadable".
func Record(rel, abs string) string {
	mode, id := entry(abs)
	return rel + "\t" + mode + "\t" + id + "\x00"
}

func entry(abs string) (mode, id string) {
	info, err := os.Lstat(abs)
	if err != nil {
		return "-", "deleted"
	}
	m := info.Mode()
	switch {
	case m&fs.ModeSymlink != 0:
		target, err := os.Readlink(abs)
		if err != nil {
			return "120000", "unreadable"
		}
		sum := sha256.Sum256([]byte(target))
		return "120000", hex.EncodeToString(sum[:])
	case m.IsRegular():
		mode = "100644"
		if m.Perm()&0o100 != 0 {
			mode = "100755"
		}
		return mode, fileID(abs)
	case m.IsDir():
		return "040000", "directory"
	default:
		return "-", "other"
	}
}

// fileID is the hex SHA-256 of the bytes of the file at path, or
// "unreadable" when lo cannot read it.
func fileID(path string) string {
	f, err := os.Open(path)
	if err != nil {
		return "unreadable"
	}
	defer func() { _ = f.Close() }()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return "unreadable"
	}
	return hex.EncodeToString(h.Sum(nil))
}

// TreeRecords are the change records of each entry under root that is not
// a directory, by its path relative to root, in no fixed order. A symbolic
// link is not followed. A root that is not a directory gives one record,
// by the name "."; a root that is not there gives none. A directory that
// lo cannot read adds no record.
func TreeRecords(root string) []string {
	info, err := os.Lstat(root)
	if err != nil {
		return nil
	}
	if !info.IsDir() {
		return []string{Record(".", root)}
	}
	var recs []string
	_ = filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return nil
		}
		recs = append(recs, Record(p[len(root)+1:], p))
		return nil
	})
	return recs
}
