package submodules

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/config"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/testutil"
)

// readID reads the identity of the project directory dir with the real git
// and the root directories roots.
func readID(t *testing.T, dir string, exclude func(string) bool, roots ...string) (Identity, error) {
	t.Helper()
	r := execx.NewRunner(&config.Paths{Base: dir, Bin: filepath.Join(t.TempDir(), "bin")})
	return ReadIdentity(t.Context(), r, dir, IdentityOptions{Roots: roots, Exclude: exclude})
}

func mustID(t *testing.T, dir string, roots ...string) Identity {
	t.Helper()
	id, err := readID(t, dir, nil, roots...)
	if err != nil {
		t.Fatalf("ReadIdentity: %v", err)
	}
	return id
}

func headOf(t *testing.T, dir string) string {
	t.Helper()
	return strings.TrimSpace(git(t, dir, "rev-parse", "HEAD"))
}

func sumOf(b string) string {
	s := sha256.Sum256([]byte(b))
	return hex.EncodeToString(s[:])
}

// A project in no checkout has one source, ". none none", and runs no git.
func TestReadIdentityGivesNoneForAProjectInNoCheckout(t *testing.T) {
	dir := t.TempDir()
	skipInCheckout(t, dir)
	testutil.WriteFile(t, filepath.Join(dir, "clusters", "d.dev", "a.yaml"), "a: 1\n")
	g := &fakeGit{}
	id, err := ReadIdentity(t.Context(), g, dir, IdentityOptions{Roots: []string{filepath.Join(dir, "clusters")}})
	if err != nil {
		t.Fatal(err)
	}
	if want := (Identity{Project: "none", Sources: []Source{{Path: ".", Head: "none", Changes: "none"}}}); !reflect.DeepEqual(id, want) {
		t.Errorf("got %+v, want %+v", id, want)
	}
	if len(g.calls) != 0 {
		t.Errorf("git ran: %v", g.calls)
	}
}

// A committed checkout with one submodule: one source for each, the HEAD
// of each, and no changes.
func TestReadIdentityGivesTheHeadOfEachRepositoryOfACommittedCheckout(t *testing.T) {
	hermeticGit(t)
	f := newFixture(t)
	id := mustID(t, f.proj, filepath.Join(f.proj, "clusters"))
	want := Identity{Git: true, Project: ".", Sources: []Source{
		{Path: ".", Head: headOf(t, f.proj), Changes: "clean"},
		{Path: "lib", Head: headOf(t, filepath.Join(f.proj, "lib")), Changes: "clean"},
	}}
	if !reflect.DeepEqual(id, want) {
		t.Errorf("got %+v, want %+v", id, want)
	}
}

// The project of the identity is the path of the project directory in its
// checkout: "." at the top, the folder below it, each control character as
// "?". Two projects in one checkout have the same sources, and not the
// same project.
func TestReadIdentityGivesTheFolderOfTheProjectInItsCheckout(t *testing.T) {
	hermeticGit(t)
	f := newFixture(t)
	for _, tc := range []struct{ dir, want string }{
		{f.proj, "."},
		{filepath.Join(f.proj, "a"), "a"},
		{filepath.Join(f.proj, "b", "c"), "b/c"},
		{filepath.Join(f.proj, "d\te"), "d?e"},
	} {
		if err := os.MkdirAll(tc.dir, 0o755); err != nil {
			t.Fatal(err)
		}
		if got := mustID(t, tc.dir).Project; got != tc.want {
			t.Errorf("%s: got %q, want %q", tc.dir, got, tc.want)
		}
	}
	a, b := mustID(t, filepath.Join(f.proj, "a")), mustID(t, filepath.Join(f.proj, "b", "c"))
	if a.Sources[0].Head != b.Sources[0].Head || a.Sources[0].Changes != b.Sources[0].Changes {
		t.Errorf("the checkout of the two projects: %+v and %+v", a.Sources[0], b.Sources[0])
	}
}

// The changes of a tracked file are the digest of its record: the same
// bytes give the same digest, other bytes another one, and a deletion its
// own record. The HEAD does not change.
func TestReadIdentityDigestsTheTrackedChangesOfTheCheckout(t *testing.T) {
	hermeticGit(t)
	f := newFixture(t)
	path := filepath.Join(f.proj, "kustomization.yaml")
	head := headOf(t, f.proj)
	testutil.WriteFile(t, path, "resources: [a]\n")
	one := mustID(t, f.proj).Sources[0]
	want := "sha256:" + Digest([]string{"kustomization.yaml\t100644\t" + sumOf("resources: [a]\n") + "\x00"})
	if one.Head != head || one.Changes != want {
		t.Errorf("a change: got %+v, want head %s and changes %s", one, head, want)
	}
	testutil.WriteFile(t, path, "resources: [b]\n")
	if two := mustID(t, f.proj).Sources[0]; two.Changes == one.Changes || !strings.HasPrefix(two.Changes, "sha256:") {
		t.Errorf("another change gave %q, the first one %q", two.Changes, one.Changes)
	}
	testutil.WriteFile(t, path, "resources: [a]\n")
	if again := mustID(t, f.proj).Sources[0]; again != one {
		t.Errorf("the same bytes again: got %+v, want %+v", again, one)
	}
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	gone := "sha256:" + Digest([]string{"kustomization.yaml\t-\tdeleted\x00"})
	if got := mustID(t, f.proj).Sources[0].Changes; got != gone {
		t.Errorf("a deletion: got %q, want %q", got, gone)
	}
}

// Each untracked file of the checkout counts, at the top too, unless git
// excludes it: a file that a committed .gitignore, .git/info/exclude or
// core.excludesFile leaves out does not change the identity. An untracked
// .gitignore file that leaves out itself counts.
func TestReadIdentityCountsEachUntrackedFileThatGitDoesNotExclude(t *testing.T) {
	hermeticGit(t)
	f := newFixture(t)
	clusters := filepath.Join(f.proj, "clusters")
	testutil.WriteFile(t, filepath.Join(clusters, ".gitignore"), "*.log\n")
	git(t, f.proj, "add", ".")
	git(t, f.proj, "commit", "-q", "-m", "clusters")
	testutil.WriteFile(t, filepath.Join(f.proj, ".git", "info", "exclude"), ".work/\n")
	global := filepath.Join(t.TempDir(), "excludes")
	testutil.WriteFile(t, global, "*.swp\n")
	git(t, f.proj, "config", "core.excludesFile", global)
	base := mustID(t, f.proj, clusters)
	if base.Sources[0].Changes != "clean" {
		t.Fatalf("base: %+v", base)
	}
	testutil.WriteFile(t, filepath.Join(f.proj, ".work", "wt", "secret.yaml"), "x\n")
	testutil.WriteFile(t, filepath.Join(clusters, "d.dev", "build.log"), "x\n")
	testutil.WriteFile(t, filepath.Join(clusters, "d.dev", ".kustomization.yaml.swp"), "x\n")
	if got := mustID(t, f.proj, clusters); !reflect.DeepEqual(got, base) {
		t.Errorf("a file that git excludes changed the identity: got %+v, want %+v", got, base)
	}
	testutil.WriteFile(t, filepath.Join(f.proj, "stray.txt"), "x\n")
	testutil.WriteFile(t, filepath.Join(clusters, "d.dev", "new.yaml"), "n: 1\n")
	want := "sha256:" + Digest([]string{
		"clusters/d.dev/new.yaml\t100644\t" + sumOf("n: 1\n") + "\x00",
		"stray.txt\t100644\t" + sumOf("x\n") + "\x00",
	})
	if got := mustID(t, f.proj, clusters).Sources[0].Changes; got != want {
		t.Errorf("an untracked file at the top and one in clusters: got %q, want %q", got, want)
	}
	testutil.WriteFile(t, filepath.Join(clusters, "e.dev", ".gitignore"), "*\n")
	got := mustID(t, f.proj, clusters).Sources[0].Changes
	want = "sha256:" + Digest([]string{
		"clusters/d.dev/new.yaml\t100644\t" + sumOf("n: 1\n") + "\x00",
		"clusters/e.dev/.gitignore\t100644\t" + sumOf("*\n") + "\x00",
		"stray.txt\t100644\t" + sumOf("x\n") + "\x00",
	})
	if got != want {
		t.Errorf("an untracked .gitignore that leaves out itself: got %q, want %q", got, want)
	}
}

// The target of a symbolic link counts. A link to a file or a directory in
// the checkout adds no record: the target counts in the checkout, so the
// checkout stays clean. A link to a regular file outside the checkout has
// the record of its target, tracked or not, so an edit of the target
// changes the identity. A link to a directory outside the checkout is an
// error that names the link.
func TestReadIdentityReadsTheTargetOfEachLink(t *testing.T) {
	hermeticGit(t)
	f := newFixture(t)
	outside, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("kustomization.yaml", filepath.Join(f.proj, "base.yaml")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("lib", filepath.Join(f.proj, "lib-link")); err != nil {
		t.Fatal(err)
	}
	git(t, f.proj, "add", "base.yaml", "lib-link")
	git(t, f.proj, "commit", "-q", "-m", "links in the checkout")
	if got := mustID(t, f.proj).Sources[0].Changes; got != "clean" {
		t.Errorf("tracked links to a file and a directory of the checkout: got %q, want clean", got)
	}
	target := filepath.Join(outside, "values.yaml")
	testutil.WriteFile(t, target, "v: 1\n")
	if err := os.Symlink(target, filepath.Join(f.proj, "tracked.yaml")); err != nil {
		t.Fatal(err)
	}
	git(t, f.proj, "add", "tracked.yaml")
	git(t, f.proj, "commit", "-q", "-m", "a link out of the checkout")
	one := mustID(t, f.proj).Sources[0]
	if want := "sha256:" + Digest([]string{"tracked.yaml\ttarget\t" + sumOf("v: 1\n") + "\x00"}); one.Changes != want {
		t.Errorf("a tracked link to a file: got %q, want %q", one.Changes, want)
	}
	testutil.WriteFile(t, target, "v: 2\n")
	if two := mustID(t, f.proj).Sources[0]; two.Changes == one.Changes || two.Head != one.Head {
		t.Errorf("an edit of the target of a tracked link: got %+v, then %+v", one, two)
	}
	if err := os.Symlink(target, filepath.Join(f.proj, "untracked.yaml")); err != nil {
		t.Fatal(err)
	}
	link := mustID(t, f.proj).Sources[0].Changes
	want := "sha256:" + Digest([]string{
		"tracked.yaml\ttarget\t" + sumOf("v: 2\n") + "\x00",
		Record("untracked.yaml", filepath.Join(f.proj, "untracked.yaml")),
		"untracked.yaml\ttarget\t" + sumOf("v: 2\n") + "\x00",
	})
	if link != want {
		t.Errorf("an untracked link to a file: got %q, want %q", link, want)
	}
	if err := os.Symlink(outside, filepath.Join(f.proj, "out")); err != nil {
		t.Fatal(err)
	}
	_, err = readID(t, f.proj, nil)
	if want := "the link out leads to the directory " + outside + " outside the checkout"; err == nil || err.Error() != want {
		t.Errorf("a link to a directory outside the checkout: got %v, want %q", err, want)
	}
	if _, err := readID(t, f.proj, func(p string) bool { return p == filepath.Join(f.proj, "out") }); err != nil {
		t.Errorf("an excluded link to a directory outside the checkout: %v", err)
	}
}

// A path for which Exclude is true does not count, tracked or not.
func TestReadIdentityLeavesOutTheExcludedPaths(t *testing.T) {
	hermeticGit(t)
	f := newFixture(t)
	clusters := filepath.Join(f.proj, "clusters")
	artifact := filepath.Join(clusters, "d.dev", "artifacts.yaml")
	exclude := func(p string) bool { return p == artifact || p == filepath.Join(f.proj, "kustomization.yaml") }
	testutil.WriteFile(t, artifact, "kind: A\n")
	testutil.WriteFile(t, filepath.Join(f.proj, "kustomization.yaml"), "resources: [x]\n")
	id, err := readID(t, f.proj, exclude, clusters)
	if err != nil {
		t.Fatal(err)
	}
	if id.Sources[0].Changes != "clean" {
		t.Errorf("an excluded path counted: %+v", id.Sources[0])
	}
}

// Each untracked file of a submodule counts (the scope of a submodule is
// all of it), and a new commit of a submodule changes its head only: the
// gitlink change of the parent does not count in the parent.
func TestReadIdentityReadsEachSubmoduleAsAWhole(t *testing.T) {
	hermeticGit(t)
	f := newFixture(t)
	lib := filepath.Join(f.proj, "lib")
	testutil.WriteFile(t, filepath.Join(lib, "stray.txt"), "s\n")
	id := mustID(t, f.proj)
	want := "sha256:" + Digest([]string{"stray.txt\t100644\t" + sumOf("s\n") + "\x00"})
	if id.Sources[0].Changes != "clean" || id.Sources[1].Changes != want {
		t.Errorf("an untracked file of the submodule: got %+v, want the project clean and lib %s", id.Sources, want)
	}
	if err := os.Remove(filepath.Join(lib, "stray.txt")); err != nil {
		t.Fatal(err)
	}
	commitIn(t, lib, "more.yaml")
	id = mustID(t, f.proj)
	if id.Sources[0].Changes != "clean" || id.Sources[1].Head != headOf(t, lib) || id.Sources[1].Changes != "clean" {
		t.Errorf("a new commit of the submodule: got %+v", id.Sources)
	}
}

// A gitlink that is not initialised gives the pinned commit, and
// "uninitialized" when its path is empty, else the digest of its files.
func TestReadIdentityGivesThePinOfASubmoduleThatIsNotInitialised(t *testing.T) {
	hermeticGit(t)
	f := newFixture(t)
	pin := headOf(t, filepath.Join(f.proj, "lib"))
	git(t, f.proj, "submodule", "deinit", "-q", "-f", "lib")
	id := mustID(t, f.proj)
	if want := (Source{Path: "lib", Head: pin, Changes: "uninitialized"}); len(id.Sources) != 2 || id.Sources[1] != want {
		t.Errorf("an empty path: got %+v, want %+v", id.Sources, want)
	}
	testutil.WriteFile(t, filepath.Join(f.proj, "lib", "lib.yaml"), "b: 2\n")
	want := Source{Path: "lib", Head: pin, Changes: "sha256:" + Digest([]string{"lib.yaml\t100644\t" + sumOf("b: 2\n") + "\x00"})}
	if id := mustID(t, f.proj); len(id.Sources) != 2 || id.Sources[1] != want {
		t.Errorf("a path with files: got %+v, want %+v", id.Sources, want)
	}
}

// A repository with no commit has the head "none".
func TestReadIdentityGivesNoneForARepositoryWithNoCommit(t *testing.T) {
	hermeticGit(t)
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	git(t, dir, "init", "-q", "-b", "main")
	testutil.WriteFile(t, filepath.Join(dir, "clusters", "a.yaml"), "a\n")
	id := mustID(t, dir, filepath.Join(dir, "clusters"))
	want := Source{Path: ".", Head: "none", Changes: "sha256:" + Digest([]string{"clusters/a.yaml\t100644\t" + sumOf("a\n") + "\x00"})}
	if !id.Git || len(id.Sources) != 1 || id.Sources[0] != want {
		t.Errorf("got %+v, want %+v", id, want)
	}
}

// A root directory in another checkout adds the source of that checkout,
// by its path relative to the project, read as a whole. The checkout of
// the project is first, the others follow in the byte order of their
// paths.
func TestReadIdentityReadsTheCheckoutOfARootDirectoryInAnotherCheckout(t *testing.T) {
	hermeticGit(t)
	f := newNestedFixture(t)
	other := filepath.Join(f.root, "other")
	repo(t, other, "o.yaml")
	clusters := filepath.Join(other, "clusters")
	// The root directory must exist: a root directory that does not
	// resolve adds nothing (IdentityOptions.Roots).
	if err := os.MkdirAll(clusters, 0o755); err != nil {
		t.Fatal(err)
	}
	id := mustID(t, f.proj, clusters)
	var paths []string
	for _, s := range id.Sources {
		paths = append(paths, s.Path)
	}
	if want := []string{".", "../other", "lib", "lib/nested"}; !slices.Equal(paths, want) {
		t.Fatalf("paths: got %v, want %v", paths, want)
	}
	if s := id.Sources[1]; s.Head != headOf(t, other) || s.Changes != "clean" {
		t.Errorf("the other checkout: %+v", s)
	}
	testutil.WriteFile(t, filepath.Join(other, "stray.txt"), "x\n")
	if s := mustID(t, f.proj, clusters).Sources[1]; s.Changes != "sha256:"+Digest([]string{"stray.txt\t100644\t" + sumOf("x\n") + "\x00"}) {
		t.Errorf("an untracked file at the top of the other checkout did not count: %+v", s)
	}
}

// A git that fails gives an IdentityError with the text of GitFailure.
func TestReadIdentityGivesTheTextOfAGitThatFails(t *testing.T) {
	hermeticGit(t)
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	testutil.WriteFile(t, filepath.Join(dir, ".git"), "gitdir: "+filepath.Join(dir, "no-such-dir")+"\n")
	_, err = readID(t, dir, nil)
	var ie *IdentityError
	if !errors.As(err, &ie) {
		t.Fatalf("got %v, want an *IdentityError", err)
	}
	if prefix := "git exited 128 in '" + dir + "': fatal: "; ie.RC != 128 || !strings.HasPrefix(err.Error(), prefix) {
		t.Errorf("got %q (rc %d), want the prefix %q", err.Error(), ie.RC, prefix)
	}
}

// The record of each entry type.
func TestRecordGivesTheModeAndTheIDOfEachEntryType(t *testing.T) {
	dir := t.TempDir()
	testutil.WriteFile(t, filepath.Join(dir, "plain"), "p\n")
	testutil.WriteFile(t, filepath.Join(dir, "tool"), "t\n")
	if err := os.Chmod(filepath.Join(dir, "tool"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("../target\n", filepath.Join(dir, "link")); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(dir, "sub"), 0o755); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct{ name, want string }{
		{"plain", "plain\t100644\t" + sumOf("p\n") + "\x00"},
		{"tool", "tool\t100755\t" + sumOf("t\n") + "\x00"},
		{"link", "link\t120000\t" + sumOf("../target\n") + "\x00"},
		{"sub", "sub\t040000\tdirectory\x00"},
		{"gone", "gone\t-\tdeleted\x00"},
	} {
		if got := Record(tc.name, filepath.Join(dir, tc.name)); got != tc.want {
			t.Errorf("%s: got %q, want %q", tc.name, got, tc.want)
		}
	}
}

// TreeRecords: each entry that is not a directory, by its path relative to
// the root; a root that is a file gives ".", a root that is gone nothing.
func TestTreeRecordsGivesEachFileUnderTheRoot(t *testing.T) {
	dir := t.TempDir()
	testutil.WriteFile(t, filepath.Join(dir, "a"), "a\n")
	testutil.WriteFile(t, filepath.Join(dir, "d", "b"), "b\n")
	if err := os.Symlink("d", filepath.Join(dir, "l")); err != nil {
		t.Fatal(err)
	}
	got := TreeRecords(dir)
	slices.Sort(got)
	want := []string{"a\t100644\t" + sumOf("a\n") + "\x00", "d/b\t100644\t" + sumOf("b\n") + "\x00", "l\t120000\t" + sumOf("d") + "\x00"}
	if !slices.Equal(got, want) {
		t.Errorf("a directory: got %q, want %q", got, want)
	}
	if got := TreeRecords(filepath.Join(dir, "a")); !slices.Equal(got, []string{".\t100644\t" + sumOf("a\n") + "\x00"}) {
		t.Errorf("a file: got %q", got)
	}
	if got := TreeRecords(filepath.Join(dir, "gone")); got != nil {
		t.Errorf("a root that is gone: got %q", got)
	}
}

// Ignored: a file that a .gitignore leaves out is ignored, a tracked file
// and another file are not, and a file in no checkout is.
func TestIgnoredAsksGitCheckIgnore(t *testing.T) {
	hermeticGit(t)
	f := newFixture(t)
	r := execx.NewRunner(&config.Paths{Base: f.proj, Bin: filepath.Join(t.TempDir(), "bin")})
	testutil.WriteFile(t, filepath.Join(f.proj, ".gitignore"), "**/clusters/*/artifacts.yaml.stamp\n")
	stamp := filepath.Join(f.proj, "clusters", "d.dev", "artifacts.yaml.stamp")
	other := filepath.Join(f.proj, "clusters", "d.dev", "other")
	testutil.WriteFile(t, stamp, "s\n")
	testutil.WriteFile(t, other, "o\n")
	for _, tc := range []struct {
		path string
		want bool
	}{{stamp, true}, {other, false}, {filepath.Join(f.proj, "kustomization.yaml"), false}} {
		if got, err := Ignored(t.Context(), r, tc.path); err != nil || got != tc.want {
			t.Errorf("%s: got %v, %v, want %v", tc.path, got, err, tc.want)
		}
	}
	outside := filepath.Join(t.TempDir(), "x")
	skipInCheckout(t, filepath.Dir(outside))
	testutil.WriteFile(t, outside, "x\n")
	if got, err := Ignored(t.Context(), r, outside); err != nil || !got {
		t.Errorf("a file in no checkout: got %v, %v, want true", got, err)
	}
}
