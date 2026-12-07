package submodules

import (
	"cmp"
	"context"
	"errors"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/config"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/testutil"
)

// h is an object name of the entries below (any 40 hex digits), z the name
// of a side that has no object.
var (
	h = strings.Repeat("a", 40)
	z = strings.Repeat("0", 40)
)

// statusCases is the table of the entries of git status --porcelain=v2 -z
// that the check reads: one item for each field between two NUL bytes (an
// entry, or the old path after a rename). The bats test of
// submodules::parse_status holds the same table.
var statusCases = []struct {
	name   string
	fields []string
	want   Status
}{
	{"empty output gives nothing", nil, Status{}},
	{"a changed file of the repository is a change",
		[]string{"1 .M N... 100644 100644 100644 " + h + " " + h + " kustomization.yaml"}, Status{Modified: true}},
	{"a staged file of the repository is a change",
		[]string{"1 A. N... 000000 100644 100644 " + z + " " + h + " staged.yaml"}, Status{Modified: true}},
	{"the field after a rename is its old path, not an entry",
		[]string{"2 R. N... 100644 100644 100644 " + h + " " + h + " R100 new.yaml", "1 .M SC.. 160000 160000 160000 " + h + " " + h + " old"},
		Status{Modified: true}},
	{"an untracked entry does not count (the untracked files come from ls-files)", []string{"? new.yaml"}, Status{}},
	{"an ignored entry and a header do not count", []string{"! .cache/", "# branch.oid " + h}, Status{}},
	{"a new commit in a submodule moves it",
		[]string{"1 .M SC.. 160000 160000 160000 " + h + " " + h + " lib"}, Status{Moved: []string{"lib"}}},
	{"a dirty flag alone does not move a submodule",
		[]string{"1 .M S.MU 160000 160000 160000 " + h + " " + h + " lib"}, Status{}},
	{"a staged gitlink moves a submodule",
		[]string{"1 M. S... 160000 160000 160000 " + h + " " + h + " lib"}, Status{Moved: []string{"lib"}}},
	{"a submodule that the project does not pin yet is moved",
		[]string{"1 A. S... 000000 160000 160000 " + z + " " + h + " lib"}, Status{Moved: []string{"lib"}}},
	{"a staged removal of a submodule is moved",
		[]string{"1 D. S... 160000 000000 000000 " + h + " " + z + " lib"}, Status{Moved: []string{"lib"}}},
	{"a removed submodule directory with no change flag does not count",
		[]string{"1 .D S... 160000 160000 000000 " + h + " " + h + " lib"}, Status{}},
	{"a renamed submodule gives the new path",
		[]string{"2 R. S... 160000 160000 160000 " + h + " " + h + " R100 apps/lib", "lib"}, Status{Moved: []string{"apps/lib"}}},
	{"a merge conflict of a gitlink moves the submodule",
		[]string{"u UU S... 160000 160000 160000 160000 " + h + " " + h + " " + h + " lib"}, Status{Moved: []string{"lib"}}},
	{"a path with spaces is kept whole",
		[]string{"1 .M SC.. 160000 160000 160000 " + h + " " + h + " my lib"}, Status{Moved: []string{"my lib"}}},
	{"a path with a line feed and a tab is kept whole",
		[]string{"1 .M SC.. 160000 160000 160000 " + h + " " + h + " a\nb\tc"}, Status{Moved: []string{"a\nb\tc"}}},
	{"an entry with too few fields does not count", []string{"1 .M SC.. 160000 160000"}, Status{}},
	{"an entry with an empty path does not count",
		[]string{"1 .M SC.. 160000 160000 160000 " + h + " " + h + " "}, Status{}},
	{"a sub field of another length does not count",
		[]string{"1 .M SC... 160000 160000 160000 " + h + " " + h + " lib"}, Status{}},
	{"an XY field of another length does not count",
		[]string{"1 .MM SC.. 160000 160000 160000 " + h + " " + h + " lib"}, Status{}},
	{"each moved submodule counts in the order of the output", []string{
		"1 .M N... 100644 100644 100644 " + h + " " + h + " a.txt",
		"1 .M SC.. 160000 160000 160000 " + h + " " + h + " b",
		"? x",
		"1 M. S... 160000 160000 160000 " + h + " " + h + " a",
	}, Status{Moved: []string{"b", "a"}, Modified: true}},
}

// nul is the output of a -z call that prints fields.
func nul(fields ...string) string {
	var b strings.Builder
	for _, f := range fields {
		b.WriteString(f + "\x00")
	}
	return b.String()
}

func TestParseStatusReadsTheEntriesOfOneRepository(t *testing.T) {
	for _, tc := range statusCases {
		t.Run(tc.name, func(t *testing.T) {
			out := nul(tc.fields...)
			if got := ParseStatus(out); !reflect.DeepEqual(got, tc.want) {
				t.Errorf("ParseStatus(%q) = %+v, want %+v", out, got, tc.want)
			}
		})
	}
}

func TestParseStatusReadsALastEntryWithNoNulByte(t *testing.T) {
	got := ParseStatus("1 .M SC.. 160000 160000 160000 " + h + " " + h + " lib")
	if want := (Status{Moved: []string{"lib"}}); !reflect.DeepEqual(got, want) {
		t.Errorf("ParseStatus = %+v, want %+v", got, want)
	}
}

// pinned is a gitlink at path that the index pins to h.
func pinned(path string) Link { return Link{Path: path, Pin: h} }

// indexCases is the table of the records of git ls-files --stage -v -z. The
// bats test of submodules::parse_index holds the same table.
var indexCases = []struct {
	name    string
	records []string
	want    Index
}{
	{"empty output gives nothing", nil, Index{}},
	{"a file is not a gitlink", []string{"H 100644 " + h + " 0\tkustomization.yaml"}, Index{}},
	{"a gitlink gives its path and its pin", []string{"H 100644 " + h + " 0\ta.yaml", "H 160000 " + z + " 0\tlib"},
		Index{Links: []Link{{Path: "lib", Pin: z}}}},
	{"a record without the tag is read too", []string{"160000 " + h + " 0\tlib"}, Index{Links: []Link{pinned("lib")}}},
	{"a merge conflict gives the path once, with no pin",
		[]string{"M 160000 " + h + " 1\tlib", "M 160000 " + h + " 2\tlib", "M 160000 " + h + " 3\tlib"}, Index{Links: []Link{{Path: "lib"}}}},
	{"a path with a tab or a line feed is kept whole",
		[]string{"H 160000 " + h + " 0\ta\tb", "H 160000 " + h + " 0\tc\nd"}, Index{Links: []Link{pinned("a\tb"), pinned("c\nd")}}},
	{"a record with no tab or no path does not count", []string{"H 160000 " + h + " 0 lib", "H 160000 " + h + " 0\t"}, Index{}},
	{"a record with another number of fields does not count",
		[]string{"H  160000 " + h + " 0\tlib", "H 160000 " + h + " 0 x\tlib2", "160000 " + h + "\tlib3"}, Index{}},
	{"the order of the output is kept", []string{"H 160000 " + h + " 0\tz", "H 160000 " + h + " 0\tapps/lib"},
		Index{Links: []Link{pinned("z"), pinned("apps/lib")}}},
	{"a lowercase tag is an assume-unchanged file",
		[]string{"h 100644 " + h + " 0\ta.yaml", "s 100644 " + h + " 0\tb.yaml"}, Index{Assumed: []string{"a.yaml", "b.yaml"}}},
	{"the tag S is a skip-worktree file", []string{"S 100644 " + h + " 0\tc.yaml"}, Index{Skipped: []string{"c.yaml"}}},
	{"a symbolic link is in Symlinks, once for a merge conflict",
		[]string{"H 120000 " + h + " 0\ta", "h 120000 " + h + " 0\tb", "M 120000 " + h + " 1\tc", "M 120000 " + h + " 2\tc"},
		Index{Assumed: []string{"b"}, Symlinks: []string{"a", "b", "c"}}},
	{"the other tags do not count",
		[]string{"H 100644 " + h + " 0\ta", "M 100644 " + h + " 1\tb", "R 100644 " + h + " 0\tc", "C 100644 " + h + " 0\td", "K 100644 " + h + " 0\te", "? 100644 " + h + " 0\tf", "hh 100644 " + h + " 0\tg"},
		Index{}},
	{"the tag of a gitlink is kept on the gitlink",
		[]string{"h 160000 " + h + " 0\tlib", "S 160000 " + h + " 0\tlib2", "s 160000 " + h + " 0\tlib3", "H 160000 " + h + " 0\tlib4"},
		Index{Links: []Link{
			{Path: "lib", Pin: h, Assumed: true}, {Path: "lib2", Pin: h, Skipped: true},
			{Path: "lib3", Pin: h, Assumed: true}, pinned("lib4"),
		}}},
}

func TestParseIndexReadsTheGitlinksAndTheTagsOfOneRepository(t *testing.T) {
	for _, tc := range indexCases {
		t.Run(tc.name, func(t *testing.T) {
			out := nul(tc.records...)
			if got := ParseIndex(out); !reflect.DeepEqual(got, tc.want) {
				t.Errorf("ParseIndex(%q) = %+v, want %+v", out, got, tc.want)
			}
		})
	}
}

func TestStatesAndSummaryNameEachStateInAFixedOrder(t *testing.T) {
	all := Off{Path: "a", Moved: true, Tagged: true, Modified: true, Untracked: true, Hidden: true, NotCheckedOut: true}
	if got, want := all.States(), "not at the pinned commit, a gitlink that git status skips (assume-unchanged or skip-worktree), uncommitted changes, untracked files, files that git status skips (assume-unchanged or skip-worktree), not checked out, but not empty"; got != want {
		t.Errorf("States = %q, want %q", got, want)
	}
	offs := []Off{
		{Path: "a", Moved: true, Modified: true, Untracked: true},
		{Path: "b\nc", Untracked: true},
		{Path: "d", NotCheckedOut: true},
	}
	want := "a (not at the pinned commit, uncommitted changes, untracked files); b?c (untracked files); d (not checked out, but not empty)"
	if got := Summary(offs); got != want {
		t.Errorf("Summary = %q, want %q", got, want)
	}
	if got := Summary(nil); got != "" {
		t.Errorf("Summary(nil) = %q, want empty", got)
	}
}

// textCases is the table of Printable and FirstLine. The bats test of
// submodules::printable and submodules::first_line holds the same table.
var textCases = []struct{ in, printable, first string }{
	{"lib", "lib", "lib"},
	{"", "", ""},
	{"a\nb", "a?b", "a"},
	{"\nsecond", "?second", ""},
	{"\x1b[31mred\x1b[0m\tx\r", "?[31mred?[0m?x?", "[31mred[0mx"},
	{"del\x7f", "del?", "del"},
	{"ünï", "ünï", "ünï"},
}

func TestPrintableAndFirstLineTakeOutControlCharacters(t *testing.T) {
	for _, tc := range textCases {
		if got := Printable(tc.in); got != tc.printable {
			t.Errorf("Printable(%q) = %q, want %q", tc.in, got, tc.printable)
		}
		if got := FirstLine(tc.in); got != tc.first {
			t.Errorf("FirstLine(%q) = %q, want %q", tc.in, got, tc.first)
		}
	}
}

func TestResultEqualComparesEachField(t *testing.T) {
	tops := []string{"/p"}
	base := Result{Checked: true, Dir: "/p", Off: []Off{{Path: "lib", Moved: true}}, Tops: tops}
	if !base.Equal(Result{Checked: true, Dir: "/p", Off: []Off{{Path: "lib", Moved: true}}, Tops: []string{"/p"}}) {
		t.Errorf("two equal results are not Equal")
	}
	for name, other := range map[string]Result{
		"Checked":  {Dir: "/p", Off: base.Off, Tops: tops},
		"Dir":      {Checked: true, Dir: "/q", Off: base.Off, Tops: tops},
		"GitRC":    {Checked: true, Dir: "/p", GitRC: 128, Off: base.Off, Tops: tops},
		"GitErr":   {Checked: true, Dir: "/p", GitErr: "x", Off: base.Off, Tops: tops},
		"GitDir":   {Checked: true, Dir: "/p", GitDir: "/p", Off: base.Off, Tops: tops},
		"a state":  {Checked: true, Dir: "/p", Off: []Off{{Path: "lib", Moved: true, Untracked: true}}, Tops: tops},
		"a path":   {Checked: true, Dir: "/p", Off: []Off{{Path: "lib2", Moved: true}}, Tops: tops},
		"Off":      {Checked: true, Dir: "/p", Tops: tops},
		"a top":    {Checked: true, Dir: "/p", Off: base.Off, Tops: []string{"/q"}},
		"one more": {Checked: true, Dir: "/p", Off: base.Off, Tops: []string{"/p", "/q"}},
		"Tops":     {Checked: true, Dir: "/p", Off: base.Off},
	} {
		if base.Equal(other) || other.Equal(base) {
			t.Errorf("a result with another %s is Equal", name)
		}
	}
}

func TestGitFailureNamesTheExitCodeTheDirectoryAndTheLineThatAreSet(t *testing.T) {
	for _, tc := range []struct {
		res  Result
		want string
	}{
		{Result{GitRC: 127}, "git exited 127"},
		{Result{GitRC: 128, GitErr: "fatal: x"}, "git exited 128: fatal: x"},
		{Result{GitRC: 127, GitDir: "/q/lib"}, "git exited 127 in '/q/lib'"},
		{Result{GitRC: 128, GitErr: "fatal: x", GitDir: "/q/lib"}, "git exited 128 in '/q/lib': fatal: x"},
		{Result{GitRC: 1, GitDir: "/q/it's\nhere"}, `git exited 1 in '/q/it'\''s?here'`},
	} {
		if got := tc.res.GitFailure(); got != tc.want {
			t.Errorf("GitFailure(%+v) = %q, want %q", tc.res, got, tc.want)
		}
	}
}

// exitErr is a failed child with an exit code.
type exitErr int

func (e exitErr) Error() string { return "exit status" }
func (e exitErr) ExitCode() int { return int(e) }

// fakeRepo is what fakeGit answers for one repository.
type fakeRepo struct {
	status, ls, others, gitignores []string // the fields of each call
	head                           string   // the HEAD that rev-parse prints ("" gives h, the pin of link)
	super                          string   // the checkout that holds the repository ("" when none holds it)
	fail                           string   // "status", "ls-files", "others", "gitignores", "rev-parse" or "superproject": that call fails
	err                            error    // the error of the failed call
	stderr                         string   // the stderr of the failed call
}

// fakeGit answers the git calls of each repository from repos (the key is
// the directory after -C) and records each call. An ls-files --others call
// is "others", or "gitignores" with the pathspec of the .gitignore files. A
// rev-parse --show-superproject-working-tree call is "superproject". With
// missing set, each call fails as a git that is not found.
type fakeGit struct {
	repos   map[string]fakeRepo
	calls   []execx.Cmd
	missing bool
}

func (g *fakeGit) Run(_ context.Context, c execx.Cmd) error {
	g.calls = append(g.calls, c)
	if g.missing {
		return exitErr(127)
	}
	if len(c.Args) < 7 || c.Args[2] != "-C" {
		return errors.New("unexpected git call")
	}
	repo, sub := g.repos[c.Args[3]], c.Args[6]
	if sub == "ls-files" && len(c.Args) > 7 && c.Args[7] == "--others" {
		sub = "others"
		if c.Args[len(c.Args)-1] == gitignoreSpec {
			sub = "gitignores"
		}
	}
	if sub == "rev-parse" && len(c.Args) > 7 && c.Args[7] == "--show-superproject-working-tree" {
		sub = "superproject"
	}
	if repo.fail == sub {
		if c.Stderr != nil {
			_, _ = io.WriteString(c.Stderr, repo.stderr)
		}
		return repo.err
	}
	var out string
	switch sub {
	case "status":
		out = nul(repo.status...)
	case "ls-files":
		out = nul(repo.ls...)
	case "others":
		out = nul(repo.others...)
	case "gitignores":
		out = nul(repo.gitignores...)
	case "rev-parse":
		out = cmp.Or(repo.head, h) + "\n"
	case "superproject":
		if repo.super != "" {
			out = repo.super + "\n"
		}
	default:
		return errors.New("unexpected git call")
	}
	if c.Stdout != nil {
		_, _ = io.WriteString(c.Stdout, out)
	}
	return nil
}

// gitignoreSpec is the pathspec of the call that lists the untracked
// .gitignore files.
const gitignoreSpec = ":(glob)**/.gitignore"

// link is a gitlink record of ls-files, moved a status entry of a submodule
// with a new commit.
func link(path string) string  { return "H 160000 " + h + " 0\t" + path }
func moved(path string) string { return "1 .M SC.. 160000 160000 160000 " + h + " " + h + " " + path }

// bound is the start of the argv of a git call in dir, bound to the
// repository whose work tree is top.
func bound(dir, top string) []string {
	return []string{"-c", "core.fsmonitor=false", "-C", dir, "--git-dir=" + filepath.Join(top, ".git"), "--work-tree=" + top}
}

// skipInCheckout skips a test that needs a directory with no .git entry at
// or above it (a TMPDIR inside a git checkout has one). In CI (CI is set)
// the test fails instead: there a skip would hide that it did not run.
func skipInCheckout(t *testing.T, dir string) {
	t.Helper()
	for d := dir; ; d = filepath.Dir(d) {
		if _, err := os.Lstat(filepath.Join(d, ".git")); err == nil {
			if os.Getenv("CI") != "" {
				t.Fatalf("the temp directory is inside a git checkout (%s), and CI must run this test", d)
			}
			t.Skipf("the temp directory is inside a git checkout (%s)", d)
		}
		if filepath.Dir(d) == d {
			return
		}
	}
}

// checkout makes a directory with a .git directory and a .gitmodules file,
// and returns its physical path.
func checkout(t *testing.T) string {
	t.Helper()
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(dir, ".git"), 0o755); err != nil {
		t.Fatal(err)
	}
	testutil.WriteFile(t, filepath.Join(dir, ".gitmodules"), "[submodule \"lib\"]\n\tpath = lib\n\turl = ../lib\n")
	return dir
}

// found is the Result of a check of the project directory dir that found
// offs, all in the checkout whose top is top.
func found(dir, top string, offs ...Off) Result {
	r := Result{Checked: true, Dir: dir, Off: offs}
	if len(offs) > 0 {
		r.Tops = []string{top}
	}
	return r
}

// initialised gives the path rel in dir the .git file of a submodule.
func initialised(t *testing.T, dir, rel string) {
	t.Helper()
	testutil.WriteFile(t, filepath.Join(dir, rel, ".git"), "gitdir: ../.git/modules/"+rel+"\n")
}

func TestCheckRunsNoGitWithoutACheckout(t *testing.T) {
	plain := t.TempDir()
	skipInCheckout(t, plain)
	for name, dir := range map[string]string{
		"no .git entry":            plain,
		"a directory that is gone": filepath.Join(plain, "gone"),
	} {
		t.Run(name, func(t *testing.T) {
			g := &fakeGit{}
			if got := Check(t.Context(), g, dir); !reflect.DeepEqual(got, Result{}) || len(g.calls) != 0 {
				t.Errorf("Check = %+v with %d git calls, want no check and no call", got, len(g.calls))
			}
		})
	}
}

// A .git entry counts, not its target: at a symbolic link whose target is
// gone, the walk up stops and git runs there (and fails), so the check does
// not read the project as one outside a git checkout.
func TestCheckRunsGitAtADotGitLinkWhoseTargetIsGone(t *testing.T) {
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(dir, "gone"), filepath.Join(dir, ".git")); err != nil {
		t.Fatal(err)
	}
	g := &fakeGit{repos: map[string]fakeRepo{dir: {fail: "status", err: exitErr(128), stderr: "fatal: not a git repository\n"}}}
	if got, want := Check(t.Context(), g, dir), (Result{Checked: true, Dir: dir, GitRC: 128, GitErr: "fatal: not a git repository", GitDir: dir}); !reflect.DeepEqual(got, want) {
		t.Errorf("Check = %+v, want %+v", got, want)
	}
	if len(g.calls) != 1 || !slices.Equal(g.calls[0].Args[:6], bound(dir, dir)) {
		t.Errorf("calls = %+v, want one status bound to %s", g.calls, dir)
	}
}

// The index tells whether there is a submodule, not .gitmodules: without a
// .gitmodules file git runs, and a gitlink is checked by its path. A git
// that is not found in a checkout is a failed check, whatever .gitmodules
// says.
func TestCheckRunsGitWithoutAGitmodulesFile(t *testing.T) {
	noModules, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(noModules, ".git"), 0o755); err != nil {
		t.Fatal(err)
	}
	g := &fakeGit{repos: map[string]fakeRepo{noModules: {status: []string{moved("lib")}, ls: []string{link("lib")}}}}
	if got, want := Check(t.Context(), g, noModules), found(noModules, noModules, Off{Path: "lib", Moved: true}); !reflect.DeepEqual(got, want) {
		t.Errorf("Check = %+v, want %+v", got, want)
	}
	modulesDir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	for _, d := range []string{".git", ".gitmodules"} {
		if err := os.Mkdir(filepath.Join(modulesDir, d), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	for name, dir := range map[string]string{
		"no .gitmodules file":     noModules,
		"a .gitmodules directory": modulesDir,
		"a .gitmodules file":      checkout(t),
	} {
		t.Run(name+" and no git give a failed check", func(t *testing.T) {
			g := &fakeGit{missing: true}
			if got, want := Check(t.Context(), g, dir), (Result{Checked: true, Dir: dir, GitRC: 127, GitDir: dir}); !reflect.DeepEqual(got, want) || len(g.calls) != 1 {
				t.Errorf("Check = %+v with %d git calls, want %+v after one call", got, len(g.calls), want)
			}
		})
	}
}

func TestCheckRunsTwoGitCallsInTheCheckoutAndFiveInEachSubmoduleWithoutTheRepositoryVariables(t *testing.T) {
	dir := checkout(t)
	initialised(t, dir, "lib")
	symlink := filepath.Join(t.TempDir(), "link")
	if err := os.Symlink(dir, symlink); err != nil {
		t.Fatal(err)
	}
	t.Setenv("GIT_CONFIG_KEY_0", "core.excludesFile")
	t.Setenv("GIT_CONFIG_VALUE_0", "/dev/null")
	t.Setenv("GIT_CONFIG_KEY_7", "x.y")
	lib := filepath.Join(dir, "lib")
	g := &fakeGit{repos: map[string]fakeRepo{
		dir: {status: []string{moved("lib")}, ls: []string{link("lib")}},
		lib: {},
	}}
	got := Check(t.Context(), g, symlink)
	if want := found(dir, dir, Off{Path: "lib", Moved: true}); !reflect.DeepEqual(got, want) {
		t.Errorf("Check = %+v, want %+v", got, want)
	}
	status := []string{"status", "--porcelain=v2", "-z", "--ignore-submodules=dirty", "--untracked-files=no"}
	ls := []string{"ls-files", "--stage", "-v", "-z"}
	others := []string{"ls-files", "--others", "--directory", "--no-empty-directory", "--exclude-per-directory=.gitignore", "-z"}
	gitignores := []string{"ls-files", "--others", "-z", "--", gitignoreSpec}
	want := [][]string{
		append(bound(dir, dir), status...),
		append(bound(dir, dir), ls...),
		append(bound(lib, lib), "rev-parse", "HEAD"),
		append(bound(lib, lib), status...),
		append(bound(lib, lib), ls...),
		append(bound(lib, lib), others...),
		append(bound(lib, lib), gitignores...),
	}
	if len(g.calls) != len(want) {
		t.Fatalf("got %d git calls, want %d: %+v", len(g.calls), len(want), g.calls)
	}
	for i, c := range g.calls {
		if c.Name != "git" || !slices.Equal(c.Args, want[i]) {
			t.Errorf("call %d = %s %q, want git %q", i, c.Name, c.Args, want[i])
		}
		for _, v := range []string{"GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY",
			"GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_NAMESPACE", "GIT_CONFIG_COUNT", "GIT_CONFIG_PARAMETERS",
			"GIT_LITERAL_PATHSPECS", "GIT_GLOB_PATHSPECS", "GIT_NOGLOB_PATHSPECS", "GIT_ICASE_PATHSPECS",
			"GIT_CONFIG_KEY_0", "GIT_CONFIG_VALUE_0", "GIT_CONFIG_KEY_7"} {
			if !slices.Contains(c.Unset, v) {
				t.Errorf("call %d: Unset %q does not hold %s", i, c.Unset, v)
			}
		}
		if !slices.Equal(c.Env, []string{"GIT_OPTIONAL_LOCKS=0", "GIT_NO_REPLACE_OBJECTS=1"}) {
			t.Errorf("call %d: Env = %q, want GIT_OPTIONAL_LOCKS=0 and GIT_NO_REPLACE_OBJECTS=1 only", i, c.Env)
		}
		if c.Stdout == nil || c.Stderr == nil || c.Stderr == io.Discard {
			t.Errorf("call %d: the stdout and the stderr of git are not read: %v %v", i, c.Stdout, c.Stderr)
		}
	}
}

func TestCheckFindsTheCheckoutAboveASubdirectoryOfTheProject(t *testing.T) {
	dir := checkout(t)
	sub := filepath.Join(dir, "clusters", "a")
	if err := os.MkdirAll(sub, 0o755); err != nil {
		t.Fatal(err)
	}
	g := &fakeGit{}
	if got, want := Check(t.Context(), g, sub), (Result{Checked: true, Dir: sub}); !reflect.DeepEqual(got, want) {
		t.Errorf("Check = %+v, want %+v", got, want)
	}
	if len(g.calls) != 2 || !slices.Equal(g.calls[0].Args[:6], bound(dir, dir)) || !slices.Equal(g.calls[1].Args[:6], bound(dir, dir)) {
		t.Errorf("calls = %+v, want a status and an ls-files at the top of the checkout, %s", g.calls, dir)
	}
}

// The check reads every gitlink of the checkout, also the ones outside the
// project directory, and gives each path relative to the project directory:
// a ../ for each folder up. git prints the paths of the first repository
// relative to the top of the checkout, and those of a nested repository
// relative to its own top.
func TestCheckGivesEachPathRelativeToAProjectInASubdirectory(t *testing.T) {
	dir := checkout(t)
	sub := filepath.Join(dir, "clusters", "a")
	for _, rel := range []string{"clusters/a/lib", "clusters/b/lib", "vendor/lib"} {
		initialised(t, dir, rel)
	}
	g := &fakeGit{repos: map[string]fakeRepo{
		dir: {
			status: []string{moved("clusters/a/lib"), moved("clusters/a/gone")},
			ls:     []string{link("clusters/a/lib"), link("clusters/b/lib"), link("vendor/lib")},
		},
		filepath.Join(dir, "clusters", "a", "lib"): {status: []string{moved("nested")}, ls: []string{link("nested")}},
		filepath.Join(dir, "clusters", "b", "lib"): {head: strings.Repeat("b", 40)},
		filepath.Join(dir, "vendor", "lib"):        {others: []string{"new.yaml"}},
	}}
	want := Result{Checked: true, Dir: sub, Off: []Off{
		{Path: "lib", Moved: true},
		{Path: "lib/nested", Moved: true},
		{Path: "../b/lib", Moved: true},
		{Path: "../../vendor/lib", Untracked: true},
		{Path: "gone", Moved: true},
	}, Tops: []string{dir}}
	if got := Check(t.Context(), g, sub); !reflect.DeepEqual(got, want) {
		t.Errorf("Check = %+v, want %+v", got, want)
	}
}

// A run can read directories outside the checkout of the project (the
// folder of the domain, the folder of an entry). The check reads the
// checkout of each such directory once, after the checkout of the project,
// with each path relative to the project directory. A directory in a
// checkout that the check read already, a directory that is gone, and a
// directory in no checkout add no read.
func TestCheckReadsTheCheckoutOfEachOtherDirectoryOnce(t *testing.T) {
	proj := checkout(t)
	initialised(t, proj, "lib")
	other := checkout(t)
	initialised(t, other, "vendor/lib")
	plain, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	skipInCheckout(t, plain)
	for _, d := range []string{filepath.Join(proj, "clusters", "a"), filepath.Join(other, "clusters", "a")} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	g := &fakeGit{repos: map[string]fakeRepo{
		proj:                                  {status: []string{moved("lib")}, ls: []string{link("lib")}},
		other:                                 {ls: []string{link("vendor/lib")}},
		filepath.Join(other, "vendor", "lib"): {others: []string{"new.yaml"}},
	}}
	rel, err := filepath.Rel(proj, filepath.Join(other, "vendor", "lib"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(rel, "../") {
		t.Fatalf("the two checkouts are not side by side: %s", rel)
	}
	got := Check(t.Context(), g, proj,
		filepath.Join(other, "clusters", "a"), filepath.Join(proj, "clusters", "a"),
		filepath.Join(plain, "gone"), plain, other)
	want := Result{Checked: true, Dir: proj, Off: []Off{{Path: "lib", Moved: true}, {Path: rel, Untracked: true}}, Tops: []string{proj, other}}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("Check = %+v, want %+v", got, want)
	}
	if len(g.calls) != 2+5+1+2+5 {
		t.Errorf("got %d git calls, want 15 (each checkout and each submodule once, and one call for the checkout that holds the other one): %+v", len(g.calls), g.calls)
	}
	t.Run("a project in no checkout", func(t *testing.T) {
		g := &fakeGit{repos: g.repos}
		rel, err := filepath.Rel(plain, filepath.Join(other, "vendor", "lib"))
		if err != nil {
			t.Fatal(err)
		}
		want := Result{Checked: true, Dir: plain, Off: []Off{{Path: rel, Untracked: true}}, Tops: []string{other}}
		if got := Check(t.Context(), g, plain, filepath.Join(other, "clusters", "a")); !reflect.DeepEqual(got, want) {
			t.Errorf("Check = %+v, want %+v", got, want)
		}
	})
	t.Run("a failed git in the second checkout gives no submodule", func(t *testing.T) {
		repos := map[string]fakeRepo{proj: g.repos[proj], other: {fail: "status", err: exitErr(128), stderr: "fatal: x\n"}}
		want := Result{Checked: true, Dir: proj, GitRC: 128, GitErr: "fatal: x", GitDir: other}
		if got := Check(t.Context(), &fakeGit{repos: repos}, proj, other); !reflect.DeepEqual(got, want) {
			t.Errorf("Check = %+v, want %+v", got, want)
		}
	})
}

// A checkout can hold the checkout of another directory: the folder of the
// domain is in a submodule of the checkout of the project, or the project
// is in a submodule of the checkout of the domain. Each submodule gets one
// line, and the state of a submodule as a submodule of its parent counts
// (its own untracked files): the read of the parent gives it. The one
// exception is the gitlink of the project itself: the checkout of the
// project is the source of the run, so the read of the parent skips it.
func TestCheckListsASubmoduleOfTwoCheckoutsOnce(t *testing.T) {
	proj := checkout(t)
	initialised(t, proj, "lib")
	initialised(t, proj, "lib/nested")
	lib := filepath.Join(proj, "lib")
	g := &fakeGit{repos: map[string]fakeRepo{
		proj:                         {ls: []string{link("lib")}},
		lib:                          {super: proj, status: []string{moved("nested")}, ls: []string{link("nested")}, others: []string{"new.yaml"}},
		filepath.Join(lib, "nested"): {super: lib},
	}}
	t.Run("the folder of the domain in a submodule", func(t *testing.T) {
		want := Result{Checked: true, Dir: proj, Off: []Off{{Path: "lib", Untracked: true}, {Path: "lib/nested", Moved: true}}, Tops: []string{proj}}
		if got := Check(t.Context(), g, proj, lib); !reflect.DeepEqual(got, want) {
			t.Errorf("Check = %+v, want %+v", got, want)
		}
	})
	t.Run("the project in a submodule", func(t *testing.T) {
		want := Result{Checked: true, Dir: lib, Off: []Off{{Path: "nested", Moved: true}}, Tops: []string{lib}}
		if got := Check(t.Context(), g, lib, proj); !reflect.DeepEqual(got, want) {
			t.Errorf("Check = %+v, want %+v", got, want)
		}
	})
	// When git names no checkout above lib, the way up stops there: the
	// check reads lib as a checkout of its own, and also in the checkout of
	// the project. nested still gets one line.
	t.Run("git names no checkout above the submodule", func(t *testing.T) {
		g := &fakeGit{repos: map[string]fakeRepo{
			proj:                         {ls: []string{link("lib")}},
			lib:                          {status: []string{moved("nested")}, ls: []string{link("nested")}},
			filepath.Join(lib, "nested"): {},
		}}
		want := Result{Checked: true, Dir: proj, Off: []Off{{Path: "lib/nested", Moved: true}}, Tops: []string{proj}}
		if got := Check(t.Context(), g, proj, lib); !reflect.DeepEqual(got, want) {
			t.Errorf("Check = %+v, want %+v", got, want)
		}
		if len(g.calls) != 2+5+5+1+2+5 {
			t.Errorf("got %d git calls, want 20 (the project, lib and nested, the way up from lib, then lib and nested again): %+v", len(g.calls), g.calls)
		}
	})
}

// A path in a submodule of another checkout gets the pin of the submodule
// from the checkout that holds it: the check asks git for the checkout that
// holds the submodule, once for each level, and reads the outermost one. The
// way up stops at the checkout of the project, and at an answer that is not
// a folder above the checkout.
func TestCheckGoesUpToTheOutermostCheckoutThatHoldsAPath(t *testing.T) {
	proj := checkout(t)
	outer := checkout(t)
	initialised(t, outer, "vendor/lib")
	initialised(t, outer, "vendor/lib/nested")
	lib := filepath.Join(outer, "vendor", "lib")
	nested := filepath.Join(lib, "nested")
	app := filepath.Join(nested, "app")
	if err := os.MkdirAll(app, 0o755); err != nil {
		t.Fatal(err)
	}
	repos := func(change func(map[string]fakeRepo)) map[string]fakeRepo {
		r := map[string]fakeRepo{
			outer:  {ls: []string{link("vendor/lib")}},
			lib:    {super: outer, ls: []string{link("nested")}},
			nested: {super: lib, head: strings.Repeat("b", 40)},
		}
		if change != nil {
			change(r)
		}
		return r
	}
	rel, err := filepath.Rel(proj, nested)
	if err != nil {
		t.Fatal(err)
	}
	up := func(dir string) []string {
		return append(bound(dir, dir), "rev-parse", "--show-superproject-working-tree")
	}
	t.Run("the outermost checkout", func(t *testing.T) {
		g := &fakeGit{repos: repos(nil)}
		want := Result{Checked: true, Dir: proj, Off: []Off{{Path: rel, Moved: true}}, Tops: []string{outer}}
		if got := Check(t.Context(), g, proj, app); !reflect.DeepEqual(got, want) {
			t.Errorf("Check = %+v, want %+v", got, want)
		}
		if len(g.calls) != 3+2+2+5+5 {
			t.Fatalf("got %d git calls, want 17: %+v", len(g.calls), g.calls)
		}
		for i, dir := range []string{nested, lib, outer} {
			if !slices.Equal(g.calls[i].Args, up(dir)) {
				t.Errorf("call %d = %q, want %q", i, g.calls[i].Args, up(dir))
			}
		}
	})
	t.Run("the way up stops at the checkout of the project", func(t *testing.T) {
		g := &fakeGit{repos: repos(func(r map[string]fakeRepo) {
			r[outer] = fakeRepo{super: filepath.Dir(outer), ls: []string{link("vendor/lib")}}
		})}
		want := Result{Checked: true, Dir: outer, Off: []Off{{Path: "vendor/lib/nested", Moved: true}}, Tops: []string{outer}}
		if got := Check(t.Context(), g, outer, app); !reflect.DeepEqual(got, want) {
			t.Errorf("Check = %+v, want %+v", got, want)
		}
		for _, c := range g.calls {
			if slices.Equal(c.Args, up(outer)) {
				t.Errorf("the check asked for the checkout that holds the project: %q", c.Args)
			}
		}
	})
	t.Run("an answer that is not a folder above stops the way up", func(t *testing.T) {
		g := &fakeGit{repos: repos(func(r map[string]fakeRepo) {
			r[lib] = fakeRepo{super: proj, ls: []string{link("nested")}}
		})}
		want := Result{Checked: true, Dir: proj, Off: []Off{{Path: rel, Moved: true}}, Tops: []string{lib}}
		if got := Check(t.Context(), g, proj, app); !reflect.DeepEqual(got, want) {
			t.Errorf("Check = %+v, want %+v", got, want)
		}
	})
	t.Run("a failed call on the way up is a failed check", func(t *testing.T) {
		g := &fakeGit{repos: repos(func(r map[string]fakeRepo) {
			r[lib] = fakeRepo{fail: "superproject", err: exitErr(128), stderr: "fatal: x\n"}
		})}
		want := Result{Checked: true, Dir: proj, GitRC: 128, GitErr: "fatal: x", GitDir: lib}
		if got := Check(t.Context(), g, proj, app); !reflect.DeepEqual(got, want) {
			t.Errorf("Check = %+v, want %+v", got, want)
		}
	})
}

func TestFromProjectGivesThePathRelativeToTheProjectDirectory(t *testing.T) {
	for _, tc := range []struct{ in, p, want string }{
		{"", "lib", "lib"},
		{"", "a/lib", "a/lib"},
		{"clusters/a", "clusters/a/lib", "lib"},
		{"clusters/a", "clusters/a/lib/nested", "lib/nested"},
		{"clusters/a", "clusters/b/lib", "../b/lib"},
		{"clusters/a", "clusters/ab", "../ab"},
		{"clusters/a", "vendor/lib", "../../vendor/lib"},
		{"clusters/a", "clusters", ".."},
		{"clusters/a", "clusters/a", "."},
	} {
		if got := fromProject(tc.in, tc.p); got != tc.want {
			t.Errorf("fromProject(%q, %q) = %q, want %q", tc.in, tc.p, got, tc.want)
		}
	}
}

// Each submodule follows the submodule that holds it, and its state comes
// from its own calls.
func TestCheckReadsNestedSubmodulesAndTheChangesOfEachOne(t *testing.T) {
	dir := checkout(t)
	initialised(t, dir, "lib")
	initialised(t, dir, "lib/nested")
	initialised(t, dir, "other")
	g := &fakeGit{repos: map[string]fakeRepo{
		dir: {status: []string{moved("other")}, ls: []string{link("lib"), link("other")}},
		filepath.Join(dir, "lib"): {
			status: []string{"1 .M N... 100644 100644 100644 " + h + " " + h + " lib.yaml", moved("nested")},
			ls:     []string{link("nested")},
		},
		filepath.Join(dir, "lib", "nested"): {status: []string{"? old.yaml"}, others: []string{"new.yaml"}},
		filepath.Join(dir, "other"):         {},
	}}
	want := Result{Checked: true, Dir: dir, Off: []Off{
		{Path: "lib", Modified: true},
		{Path: "lib/nested", Moved: true, Untracked: true},
		{Path: "other", Moved: true},
	}, Tops: []string{dir}}
	if got := Check(t.Context(), g, dir); !reflect.DeepEqual(got, want) {
		t.Errorf("Check = %+v, want %+v", got, want)
	}
}

func TestCheckCountsAGitlinkPathThatIsNotCheckedOutButNotEmpty(t *testing.T) {
	dir := checkout(t)
	for _, d := range []string{"empty", "filled", "target"} {
		if err := os.Mkdir(filepath.Join(dir, d), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	testutil.WriteFile(t, filepath.Join(dir, "filled", "a.yaml"), "a: 1\n")
	testutil.WriteFile(t, filepath.Join(dir, "file"), "a: 1\n")
	if err := os.Symlink(filepath.Join(dir, "target"), filepath.Join(dir, "symlink")); err != nil {
		t.Fatal(err)
	}
	g := &fakeGit{repos: map[string]fakeRepo{
		dir: {ls: []string{link("gone"), link("empty"), link("filled"), link("file"), link("symlink")}},
	}}
	want := Result{Checked: true, Dir: dir, Off: []Off{
		{Path: "filled", NotCheckedOut: true},
		{Path: "file", NotCheckedOut: true},
		{Path: "symlink", NotCheckedOut: true},
	}, Tops: []string{dir}}
	if got := Check(t.Context(), g, dir); !reflect.DeepEqual(got, want) {
		t.Errorf("Check = %+v, want %+v", got, want)
	}
	if len(g.calls) != 2 {
		t.Errorf("got %d git calls, want 2 (no walk into a path that is not checked out)", len(g.calls))
	}
}

func TestCheckCountsAStagedRemovalOfASubmodule(t *testing.T) {
	dir := checkout(t)
	g := &fakeGit{repos: map[string]fakeRepo{
		dir: {status: []string{"1 D. S... 160000 000000 000000 " + h + " " + z + " lib"}},
	}}
	if got, want := Check(t.Context(), g, dir), found(dir, dir, Off{Path: "lib", Moved: true}); !reflect.DeepEqual(got, want) {
		t.Errorf("Check = %+v, want %+v", got, want)
	}
}

// git status does not compare a file marked assume-unchanged or
// skip-worktree. Such a file of a submodule counts: an assume-unchanged file
// always, a skip-worktree file when it is on disk. The files of the project
// itself never count.
func TestCheckCountsTheFilesThatGitStatusSkips(t *testing.T) {
	for _, tc := range []struct {
		name string
		ls   []string
		want []Off
	}{
		{"an assume-unchanged file counts", []string{"h 100644 " + h + " 0\tlib.yaml"}, []Off{{Path: "lib", Hidden: true}}},
		{"a skip-worktree file on disk counts", []string{"S 100644 " + h + " 0\tlib.yaml"}, []Off{{Path: "lib", Hidden: true}}},
		{"a skip-worktree file that is not on disk does not count", []string{"S 100644 " + h + " 0\tgone.yaml"}, nil},
		{"a file with the tag H does not count", []string{"H 100644 " + h + " 0\tlib.yaml"}, nil},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := checkout(t)
			initialised(t, dir, "lib")
			testutil.WriteFile(t, filepath.Join(dir, "lib", "lib.yaml"), "a: 1\n")
			testutil.WriteFile(t, filepath.Join(dir, "own.yaml"), "a: 1\n")
			g := &fakeGit{repos: map[string]fakeRepo{
				dir:                       {ls: []string{link("lib"), "h 100644 " + h + " 0\town.yaml"}},
				filepath.Join(dir, "lib"): {ls: tc.ls},
			}}
			if got, want := Check(t.Context(), g, dir), found(dir, dir, tc.want...); !reflect.DeepEqual(got, want) {
				t.Errorf("Check = %+v, want %+v", got, want)
			}
		})
	}
}

func TestCheckGivesTheExitCodeAndTheFirstStderrLineOfAFailedGit(t *testing.T) {
	dir := checkout(t)
	for _, tc := range []struct {
		name    string
		err     error
		stderr  string
		rc      int
		errLine string
	}{
		{"an exit code and the first stderr line are kept", exitErr(128), "fatal: not a git repository\x1b]0;x\x07\nhint: more\n", 128, "fatal: not a git repository]0;x"},
		{"a git with no stderr gives no line", exitErr(1), "", 1, ""},
		{"a git that does not start is 127 with no line", errors.New("git: executable not found"), "x\n", 127, ""},
		{"exit code 126 is 127 with no line", exitErr(126), "env: 'git': Permission denied\n", 127, ""},
		{"exit code 127 has no line", exitErr(127), "env: 'git': No such file or directory\n", 127, ""},
		{"an error with exit code 0 is still a failure", exitErr(0), "fatal: x\n", 1, "fatal: x"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			g := &fakeGit{repos: map[string]fakeRepo{
				dir: {status: []string{moved("lib")}, fail: "status", err: tc.err, stderr: tc.stderr},
			}}
			want := Result{Checked: true, Dir: dir, GitRC: tc.rc, GitErr: tc.errLine, GitDir: dir}
			if got := Check(t.Context(), g, dir); !reflect.DeepEqual(got, want) {
				t.Errorf("Check = %+v, want %+v (no submodule read from a failed git)", got, want)
			}
		})
	}
}

func TestCheckGivesNoSubmoduleWhenAGitCallInASubmoduleFails(t *testing.T) {
	dir := checkout(t)
	initialised(t, dir, "lib")
	initialised(t, dir, "other")
	g := &fakeGit{repos: map[string]fakeRepo{
		dir:                       {status: []string{moved("lib")}, ls: []string{link("lib"), link("other")}},
		filepath.Join(dir, "lib"): {fail: "ls-files", err: exitErr(128), stderr: "fatal: bad index\n"},
	}}
	want := Result{Checked: true, Dir: dir, GitRC: 128, GitErr: "fatal: bad index", GitDir: filepath.Join(dir, "lib")}
	if got := Check(t.Context(), g, dir); !reflect.DeepEqual(got, want) {
		t.Errorf("Check = %+v, want %+v", got, want)
	}
	if len(g.calls) != 5 {
		t.Errorf("got %d git calls, want 5 (the walk stops at the failed call)", len(g.calls))
	}
}

// The rev-parse call compares the HEAD of each checkout with the pin of the
// index: a submodule at another commit is moved also when the status of its
// parent prints no line of it. A gitlink with no record of stage 0 (a merge
// conflict) has no pin: it is moved, also when the status prints no line of
// it. A tag of the gitlink is a state of its own.
func TestCheckComparesTheHeadOfEachSubmoduleWithThePinOfTheIndex(t *testing.T) {
	other := strings.Repeat("b", 40)
	for _, tc := range []struct {
		name string
		rec  string // the ls-files record of lib
		head string // the HEAD of lib
		gone bool   // lib is not on disk
		want []Off
	}{
		{"a HEAD at the pin gives no line", link("lib"), h, false, nil},
		{"a HEAD at another commit is moved", link("lib"), other, false, []Off{{Path: "lib", Moved: true}}},
		{"a merge conflict of the gitlink is moved with no status line", "M 160000 " + h + " 2\tlib", h, false, []Off{{Path: "lib", Moved: true}}},
		{"a merge conflict of a gitlink that is not on disk is moved", "M 160000 " + h + " 1\tlib", h, true, []Off{{Path: "lib", Moved: true}}},
		{"an assume-unchanged gitlink at the pin is off", "h 160000 " + h + " 0\tlib", h, false, []Off{{Path: "lib", Tagged: true}}},
		{"an assume-unchanged gitlink at another commit is off", "h 160000 " + h + " 0\tlib", other, false, []Off{{Path: "lib", Moved: true, Tagged: true}}},
		{"a skip-worktree gitlink on disk is off", "S 160000 " + h + " 0\tlib", other, false, []Off{{Path: "lib", Moved: true, Tagged: true}}},
		{"a skip-worktree gitlink that is not on disk gives no line", "S 160000 " + h + " 0\tlib", h, true, nil},
		{"an assume-unchanged gitlink that is not on disk is off", "h 160000 " + h + " 0\tlib", h, true, []Off{{Path: "lib", Tagged: true}}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := checkout(t)
			if !tc.gone {
				initialised(t, dir, "lib")
			}
			g := &fakeGit{repos: map[string]fakeRepo{
				dir:                       {ls: []string{tc.rec}},
				filepath.Join(dir, "lib"): {head: tc.head},
			}}
			if got, want := Check(t.Context(), g, dir), found(dir, dir, tc.want...); !reflect.DeepEqual(got, want) {
				t.Errorf("Check = %+v, want %+v", got, want)
			}
		})
	}
	t.Run("a failed rev-parse is a failed check", func(t *testing.T) {
		dir := checkout(t)
		initialised(t, dir, "lib")
		g := &fakeGit{repos: map[string]fakeRepo{
			dir:                       {ls: []string{link("lib")}},
			filepath.Join(dir, "lib"): {fail: "rev-parse", err: exitErr(128), stderr: "fatal: ambiguous argument 'HEAD'\n"},
		}}
		if got, want := Check(t.Context(), g, dir), (Result{Checked: true, Dir: dir, GitRC: 128, GitErr: "fatal: ambiguous argument 'HEAD'", GitDir: filepath.Join(dir, "lib")}); !reflect.DeepEqual(got, want) {
			t.Errorf("Check = %+v, want %+v", got, want)
		}
	})
}

// The untracked files of a submodule come from the two ls-files --others
// calls, not from the status call: an untracked file that the .gitignore
// files leave in, and an untracked .gitignore file. The project's own
// untracked files are not read.
func TestCheckReadsTheUntrackedFilesOfASubmoduleFromLsFiles(t *testing.T) {
	for _, tc := range []struct {
		name string
		lib  fakeRepo
	}{
		{"an untracked file", fakeRepo{others: []string{"new.yaml"}}},
		{"an untracked .gitignore file", fakeRepo{gitignores: []string{"sub/.gitignore"}}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := checkout(t)
			initialised(t, dir, "lib")
			g := &fakeGit{repos: map[string]fakeRepo{
				dir:                       {ls: []string{link("lib")}, others: []string{"own.yaml"}, gitignores: []string{".gitignore"}},
				filepath.Join(dir, "lib"): tc.lib,
			}}
			if got, want := Check(t.Context(), g, dir), found(dir, dir, Off{Path: "lib", Untracked: true}); !reflect.DeepEqual(got, want) {
				t.Errorf("Check = %+v, want %+v", got, want)
			}
			for _, c := range g.calls {
				if c.Args[3] == dir && slices.Contains(c.Args, "--others") {
					t.Errorf("the check read the untracked files of the project: %q", c.Args)
				}
			}
		})
	}
	for _, call := range []string{"others", "gitignores"} {
		t.Run("a failed "+call+" call is a failed check", func(t *testing.T) {
			dir := checkout(t)
			initialised(t, dir, "lib")
			g := &fakeGit{repos: map[string]fakeRepo{
				dir:                       {ls: []string{link("lib")}},
				filepath.Join(dir, "lib"): {fail: call, err: exitErr(128), stderr: "fatal: x\n"},
			}}
			if got, want := Check(t.Context(), g, dir), (Result{Checked: true, Dir: dir, GitRC: 128, GitErr: "fatal: x", GitDir: filepath.Join(dir, "lib")}); !reflect.DeepEqual(got, want) {
				t.Errorf("Check = %+v, want %+v", got, want)
			}
		})
	}
}

// --- the real git ----------------------------------------------------------

// hermeticGit makes the real git of a test independent of the host: an empty
// global configuration that the test can write to, no system
// configuration, a fixed author, and none of the variables that point git
// at another repository or add git configuration. It returns the path of
// the global configuration. Without git the test is skipped, but not in CI
// (CI is set): there a skip would hide that the real-git tests did not run.
func hermeticGit(t *testing.T) string {
	t.Helper()
	if _, err := exec.LookPath("git"); err != nil {
		if os.Getenv("CI") != "" {
			t.Fatal("git is not installed, and CI must run the tests with the real git")
		}
		t.Skip("git is not installed")
	}
	home := t.TempDir()
	global := filepath.Join(home, "gitconfig")
	testutil.WriteFile(t, global, "")
	for _, k := range append(unsetEnv(), "GIT_CEILING_DIRECTORIES") {
		t.Setenv(k, "")
		os.Unsetenv(k)
	}
	for k, v := range map[string]string{
		"HOME": home, "XDG_CONFIG_HOME": home, "GIT_CONFIG_GLOBAL": global, "GIT_CONFIG_NOSYSTEM": "1",
		"GIT_AUTHOR_NAME": "lo test", "GIT_AUTHOR_EMAIL": "test@example.com",
		"GIT_COMMITTER_NAME": "lo test", "GIT_COMMITTER_EMAIL": "test@example.com",
	} {
		t.Setenv(k, v)
	}
	return global
}

// git runs the real git in dir and returns its stdout. The stderr of
// git is left out of the result (a host tool can print a harmless line
// there).
func git(t *testing.T, dir string, args ...string) string {
	t.Helper()
	cmd := exec.Command("git", args...)
	cmd.Dir = dir
	var stderr strings.Builder
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		t.Fatalf("git %s: %v\n%s", strings.Join(args, " "), err, stderr.String())
	}
	return string(out)
}

// fixture is a project in a git checkout with one submodule, lib, at the
// commit that the project pins.
type fixture struct{ root, src, proj string }

// repo makes a git repository at dir with one commit of file.
func repo(t *testing.T, dir, file string) {
	t.Helper()
	testutil.WriteFile(t, filepath.Join(dir, file), "a: 1\n")
	git(t, dir, "init", "-q", "-b", "main")
	git(t, dir, "add", ".")
	git(t, dir, "commit", "-q", "-m", file)
}

func newFixture(t *testing.T) fixture {
	t.Helper()
	root, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	f := fixture{root: root, src: filepath.Join(root, "src"), proj: filepath.Join(root, "proj")}
	repo(t, f.src, "lib.yaml")
	testutil.WriteFile(t, filepath.Join(f.proj, "kustomization.yaml"), "resources: []\n")
	git(t, f.proj, "init", "-q", "-b", "main")
	git(t, f.proj, "-c", "protocol.file.allow=always", "submodule", "add", "-q", f.src, "lib")
	git(t, f.proj, "add", ".")
	git(t, f.proj, "commit", "-q", "-m", "project")
	return f
}

// newNestedFixture is newFixture with a submodule nested in lib, lib/nested,
// that the .gitmodules of lib ignores (ignore = all). Both are initialised
// and at their pinned commits.
func newNestedFixture(t *testing.T) fixture {
	t.Helper()
	root, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	f := fixture{root: root, src: filepath.Join(root, "src"), proj: filepath.Join(root, "proj")}
	nested := filepath.Join(root, "nested")
	repo(t, nested, "nested.yaml")
	testutil.WriteFile(t, filepath.Join(f.src, "lib.yaml"), "a: 1\n")
	git(t, f.src, "init", "-q", "-b", "main")
	git(t, f.src, "-c", "protocol.file.allow=always", "submodule", "add", "-q", nested, "nested")
	git(t, f.src, "config", "-f", ".gitmodules", "submodule.nested.ignore", "all")
	git(t, f.src, "add", ".")
	git(t, f.src, "commit", "-q", "-m", "lib")
	testutil.WriteFile(t, filepath.Join(f.proj, "kustomization.yaml"), "resources: []\n")
	git(t, f.proj, "init", "-q", "-b", "main")
	git(t, f.proj, "-c", "protocol.file.allow=always", "submodule", "add", "-q", f.src, "lib")
	git(t, f.proj, "add", ".")
	git(t, f.proj, "commit", "-q", "-m", "project")
	git(t, f.proj, "-c", "protocol.file.allow=always", "submodule", "update", "--init", "--recursive", "-q")
	return f
}

// commitIn makes a new commit in the checkout dir.
func commitIn(t *testing.T, dir, file string) {
	t.Helper()
	testutil.WriteFile(t, filepath.Join(dir, file), "new\n")
	git(t, dir, "add", file)
	git(t, dir, "commit", "-q", "-m", file)
}

func realCheck(t *testing.T, dir string) Result {
	t.Helper()
	return Check(t.Context(), execx.NewRunner(&config.Paths{Base: dir, Bin: filepath.Join(t.TempDir(), "bin")}), dir)
}

// checked is the Result of a check of dir, the top of its checkout, that
// found offs.
func checked(t *testing.T, dir string, offs ...Off) Result {
	t.Helper()
	return checkedIn(t, dir, dir, offs...)
}

// checkedIn is the Result of a check of dir that found offs, all in the
// checkout whose top is top.
func checkedIn(t *testing.T, dir, top string, offs ...Off) Result {
	t.Helper()
	physical, err := filepath.EvalSymlinks(dir)
	if err != nil {
		t.Fatal(err)
	}
	physicalTop, err := filepath.EvalSymlinks(top)
	if err != nil {
		t.Fatal(err)
	}
	return found(physical, physicalTop, offs...)
}

func TestCheckWithTheRealGit(t *testing.T) {
	libMoved := []Off{{Path: "lib", Moved: true}}
	for _, tc := range []struct {
		name  string
		setup func(t *testing.T, f fixture)
		want  []Off
	}{
		{"a submodule at the pinned commit gives no line", func(*testing.T, fixture) {}, nil},
		{"changed, staged and untracked files of the project give no line", func(t *testing.T, f fixture) {
			testutil.WriteFile(t, filepath.Join(f.proj, "kustomization.yaml"), "resources: [a.yaml]\n")
			testutil.WriteFile(t, filepath.Join(f.proj, "clusters", "a", "secrets", ".gitignore"), "*\n")
			testutil.WriteFile(t, filepath.Join(f.proj, "staged.yaml"), "b: 2\n")
			git(t, f.proj, "add", "staged.yaml")
		}, nil},
		{"a commit in the submodule is not at the pinned commit", func(t *testing.T, f fixture) {
			commitIn(t, filepath.Join(f.proj, "lib"), "next.yaml")
		}, libMoved},
		{"a changed tracked file is an uncommitted change", func(t *testing.T, f fixture) {
			testutil.WriteFile(t, filepath.Join(f.proj, "lib", "lib.yaml"), "a: 2\n")
		}, []Off{{Path: "lib", Modified: true}}},
		{"a staged file is an uncommitted change", func(t *testing.T, f fixture) {
			testutil.WriteFile(t, filepath.Join(f.proj, "lib", "lib.yaml"), "a: 2\n")
			git(t, filepath.Join(f.proj, "lib"), "add", "lib.yaml")
		}, []Off{{Path: "lib", Modified: true}}},
		{"a new file is an untracked file", func(t *testing.T, f fixture) {
			testutil.WriteFile(t, filepath.Join(f.proj, "lib", "new.yaml"), "c: 3\n")
		}, []Off{{Path: "lib", Untracked: true}}},
		// git lists an untracked folder as one record (--directory); a file
		// two folders down still counts.
		{"a new file in a new folder is an untracked file", func(t *testing.T, f fixture) {
			testutil.WriteFile(t, filepath.Join(f.proj, "lib", "new", "inner", "c.yaml"), "c: 3\n")
		}, []Off{{Path: "lib", Untracked: true}}},
		// --no-empty-directory: a folder with no file, or with ignored files
		// only, is not listed. lib tracks the .gitignore that ignores *.log,
		// and the project pins that commit.
		{"an empty folder and a folder of ignored files give no line", func(t *testing.T, f fixture) {
			lib := filepath.Join(f.proj, "lib")
			testutil.WriteFile(t, filepath.Join(lib, ".gitignore"), "*.log\n")
			git(t, lib, "add", ".gitignore")
			git(t, lib, "commit", "-q", "-m", "ignore")
			git(t, f.proj, "add", "lib")
			git(t, f.proj, "commit", "-q", "-m", "pin")
			if err := os.MkdirAll(filepath.Join(lib, "empty", "deeper"), 0o755); err != nil {
				t.Fatal(err)
			}
			testutil.WriteFile(t, filepath.Join(lib, "cache", "a.log"), "x\n")
		}, nil},
		{"a staged change of the gitlink is not at the pinned commit", func(t *testing.T, f fixture) {
			commitIn(t, filepath.Join(f.proj, "lib"), "next.yaml")
			git(t, f.proj, "add", "lib")
		}, libMoved},
		{"a submodule directory that is gone gives no line", func(t *testing.T, f fixture) {
			if err := os.RemoveAll(filepath.Join(f.proj, "lib")); err != nil {
				t.Fatal(err)
			}
		}, nil},
	} {
		t.Run(tc.name, func(t *testing.T) {
			hermeticGit(t)
			f := newFixture(t)
			tc.setup(t, f)
			if got, want := realCheck(t, f.proj), checked(t, f.proj, tc.want...); !reflect.DeepEqual(got, want) {
				t.Errorf("Check = %+v, want %+v\ngit status:\n%s", got, want, git(t, f.proj, "status", "--porcelain=v2", "--ignore-submodules=none"))
			}
		})
	}
}

// The ignore settings of git would hide the submodule from a plain
// git status; the check reads it all the same. Each case first shows that
// the setting is in force (a plain status prints no line of lib).
func TestCheckOverridesEachIgnoreSettingOfGit(t *testing.T) {
	for _, tc := range []struct {
		name string
		set  func(t *testing.T, f fixture, global string)
	}{
		{"diff.ignoreSubmodules in the global configuration", func(t *testing.T, _ fixture, global string) {
			testutil.WriteFile(t, global, "[diff]\n\tignoreSubmodules = all\n")
		}},
		{"submodule.<name>.ignore in .gitmodules", func(t *testing.T, f fixture, _ string) {
			git(t, f.proj, "config", "-f", ".gitmodules", "submodule.lib.ignore", "all")
			git(t, f.proj, "add", ".gitmodules")
			git(t, f.proj, "commit", "-q", "-m", "ignore")
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			global := hermeticGit(t)
			f := newFixture(t)
			tc.set(t, f, global)
			commitIn(t, filepath.Join(f.proj, "lib"), "next.yaml")
			if out := git(t, f.proj, "status", "--porcelain=v2"); strings.Contains(out, " lib\n") {
				t.Fatalf("the ignore setting is not in force, a plain status prints lib:\n%s", out)
			}
			if got, want := realCheck(t, f.proj), checked(t, f.proj, Off{Path: "lib", Moved: true}); !reflect.DeepEqual(got, want) {
				t.Errorf("Check = %+v, want %+v", got, want)
			}
		})
	}
}

// An ignore setting in the .gitmodules of a submodule hides its nested
// submodule from the status of the project, also with
// --ignore-submodules=none: git starts the status of the submodule without
// that option. The check reads each submodule with its own calls.
func TestCheckReadsANestedSubmoduleThatItsParentIgnores(t *testing.T) {
	hermeticGit(t)
	f := newNestedFixture(t)
	if got, want := realCheck(t, f.proj), checked(t, f.proj); !reflect.DeepEqual(got, want) {
		t.Fatalf("at the pins: Check = %+v, want %+v", got, want)
	}
	commitIn(t, filepath.Join(f.proj, "lib", "nested"), "next.yaml")
	if out := git(t, f.proj, "status", "--porcelain=v2", "--ignore-submodules=none"); strings.Contains(out, " lib\n") {
		t.Fatalf("the ignore setting of lib is not in force, the status of the project prints lib:\n%s", out)
	}
	if got, want := realCheck(t, f.proj), checked(t, f.proj, Off{Path: "lib/nested", Moved: true}); !reflect.DeepEqual(got, want) {
		t.Errorf("Check = %+v, want %+v", got, want)
	}
}

// status.showUntrackedFiles=no hides an untracked file from a plain status.
// Each case first shows that the setting is in force.
func TestCheckOverridesShowUntrackedFiles(t *testing.T) {
	for _, tc := range []struct {
		name string
		set  func(t *testing.T, f fixture, global string)
	}{
		{"in the global configuration", func(t *testing.T, _ fixture, global string) {
			testutil.WriteFile(t, global, "[status]\n\tshowUntrackedFiles = no\n")
		}},
		{"in the configuration of the submodule", func(t *testing.T, f fixture, _ string) {
			git(t, filepath.Join(f.proj, "lib"), "config", "status.showUntrackedFiles", "no")
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			global := hermeticGit(t)
			f := newFixture(t)
			tc.set(t, f, global)
			testutil.WriteFile(t, filepath.Join(f.proj, "lib", "new.yaml"), "c: 3\n")
			if out := git(t, filepath.Join(f.proj, "lib"), "status", "--porcelain=v2"); strings.Contains(out, "? ") {
				t.Fatalf("the setting is not in force, a plain status of lib prints the file:\n%s", out)
			}
			if got, want := realCheck(t, f.proj), checked(t, f.proj, Off{Path: "lib", Untracked: true}); !reflect.DeepEqual(got, want) {
				t.Errorf("Check = %+v, want %+v", got, want)
			}
		})
	}
}

// A core.fsmonitor hook is a program of the repository's configuration. The
// check must not start it, in the project and in a submodule.
func TestCheckStartsNoFileSystemMonitorHook(t *testing.T) {
	global := hermeticGit(t)
	f := newFixture(t)
	marker := filepath.Join(f.root, "hook-ran")
	hook := filepath.Join(f.root, "fsmonitor-hook")
	if err := os.WriteFile(hook, []byte("#!/bin/sh\n: > '"+marker+"'\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	testutil.WriteFile(t, global, "[core]\n\tfsmonitor = \""+hook+"\"\n")
	testutil.WriteFile(t, filepath.Join(f.proj, "lib", "lib.yaml"), "a: 2\n")
	// Two plain statuses in each repository show that git starts the hook
	// in this setup.
	for _, d := range []string{f.proj, filepath.Join(f.proj, "lib")} {
		git(t, d, "status", "--porcelain=v2")
		git(t, d, "status", "--porcelain=v2")
	}
	if _, err := os.Stat(marker); err != nil {
		t.Fatalf("the hook is not in force, a plain status does not start it: %v", err)
	}
	if err := os.Remove(marker); err != nil {
		t.Fatal(err)
	}
	if got, want := realCheck(t, f.proj), checked(t, f.proj, Off{Path: "lib", Modified: true}); !reflect.DeepEqual(got, want) {
		t.Errorf("Check = %+v, want %+v", got, want)
	}
	if _, err := os.Stat(marker); err == nil {
		t.Errorf("the check started the core.fsmonitor hook")
	}
}

func TestCheckCountsNoSubmoduleThatIsNotInitialised(t *testing.T) {
	hermeticGit(t)
	f := newFixture(t)
	clone := filepath.Join(f.root, "clone")
	git(t, f.root, "-c", "protocol.file.allow=always", "clone", "-q", f.proj, clone)
	if entries, err := os.ReadDir(filepath.Join(clone, "lib")); err != nil || len(entries) != 0 {
		t.Fatalf("lib of the clone is not an empty directory: %v %v", entries, err)
	}
	if got, want := realCheck(t, clone), checked(t, clone); !reflect.DeepEqual(got, want) {
		t.Errorf("Check = %+v, want %+v", got, want)
	}
	testutil.WriteFile(t, filepath.Join(clone, "lib", "a.yaml"), "a: 9\n")
	if got, want := realCheck(t, clone), checked(t, clone, Off{Path: "lib", NotCheckedOut: true}); !reflect.DeepEqual(got, want) {
		t.Errorf("with a file in lib: Check = %+v, want %+v", got, want)
	}
}

// A linked worktree has a .git file. The walk up stops there, and git
// reads the submodules of that worktree, not those of the main checkout.
func TestCheckReadsTheSubmodulesOfALinkedWorktree(t *testing.T) {
	hermeticGit(t)
	f := newFixture(t)
	commitIn(t, filepath.Join(f.proj, "lib"), "main-only.yaml")
	wt := filepath.Join(f.root, "wt")
	git(t, f.proj, "worktree", "add", "-q", "-b", "wt", wt)
	if info, err := os.Lstat(filepath.Join(wt, ".git")); err != nil || info.IsDir() {
		t.Fatalf("the worktree has no .git file: %v", err)
	}
	if got, want := realCheck(t, f.proj), checked(t, f.proj, Off{Path: "lib", Moved: true}); !reflect.DeepEqual(got, want) {
		t.Fatalf("main checkout: Check = %+v, want %+v", got, want)
	}
	if got, want := realCheck(t, wt), checked(t, wt); !reflect.DeepEqual(got, want) {
		t.Errorf("worktree with lib not initialised: Check = %+v, want %+v", got, want)
	}
	git(t, wt, "-c", "protocol.file.allow=always", "submodule", "update", "--init", "-q")
	if got, want := realCheck(t, wt), checked(t, wt); !reflect.DeepEqual(got, want) {
		t.Errorf("worktree with lib at the pin: Check = %+v, want %+v", got, want)
	}
	commitIn(t, filepath.Join(wt, "lib"), "wt-only.yaml")
	if got, want := realCheck(t, wt), checked(t, wt, Off{Path: "lib", Moved: true}); !reflect.DeepEqual(got, want) {
		t.Errorf("worktree with lib moved: Check = %+v, want %+v", got, want)
	}
}

// A kustomization of a project in a subdirectory of its checkout can read a
// folder next to it (../lib). The check reads every submodule of the
// checkout, with paths relative to the project directory.
func TestCheckReadsEverySubmoduleOfTheCheckoutWithPathsRelativeToTheProjectDirectory(t *testing.T) {
	hermeticGit(t)
	f := newFixture(t)
	git(t, f.proj, "-c", "protocol.file.allow=always", "submodule", "add", "-q", f.src, "apps/lib2")
	git(t, f.proj, "commit", "-q", "-m", "lib2")
	commitIn(t, filepath.Join(f.proj, "lib"), "next.yaml")
	commitIn(t, filepath.Join(f.proj, "apps", "lib2"), "next2.yaml")
	testutil.WriteFile(t, filepath.Join(f.proj, "apps", "lib2", "new.yaml"), "d: 4\n")
	apps := filepath.Join(f.proj, "apps")
	if got, want := realCheck(t, apps), checkedIn(t, apps, f.proj, Off{Path: "lib2", Moved: true, Untracked: true}, Off{Path: "../lib", Moved: true}); !reflect.DeepEqual(got, want) {
		t.Errorf("Check(apps) = %+v, want %+v", got, want)
	}
	want := checked(t, f.proj, Off{Path: "apps/lib2", Moved: true, Untracked: true}, Off{Path: "lib", Moved: true})
	if got := realCheck(t, f.proj); !reflect.DeepEqual(got, want) {
		t.Errorf("Check(project) = %+v, want %+v", got, want)
	}
}

func TestCheckFollowsASymlinkToTheProject(t *testing.T) {
	hermeticGit(t)
	f := newFixture(t)
	commitIn(t, filepath.Join(f.proj, "lib"), "next.yaml")
	symlink := filepath.Join(t.TempDir(), "link")
	if err := os.Symlink(f.proj, symlink); err != nil {
		t.Fatal(err)
	}
	if got, want := realCheck(t, symlink), checked(t, f.proj, Off{Path: "lib", Moved: true}); !reflect.DeepEqual(got, want) {
		t.Errorf("Check = %+v, want %+v", got, want)
	}
}

// The variables of the caller (a git hook exports GIT_DIR, GIT_WORK_TREE
// and GIT_INDEX_FILE) must not point the check at another repository or
// another index.
func TestCheckIgnoresTheGitVariablesOfTheCaller(t *testing.T) {
	hermeticGit(t)
	f := newFixture(t)
	other := newFixture(t)
	commitIn(t, filepath.Join(f.proj, "lib"), "next.yaml")
	t.Setenv("GIT_DIR", filepath.Join(other.proj, ".git"))
	t.Setenv("GIT_WORK_TREE", other.proj)
	t.Setenv("GIT_INDEX_FILE", filepath.Join(other.proj, ".git", "index"))
	if got, want := realCheck(t, f.proj), checked(t, f.proj, Off{Path: "lib", Moved: true}); !reflect.DeepEqual(got, want) {
		t.Errorf("Check = %+v, want %+v", got, want)
	}
}

// git configuration from the environment of the caller (GIT_CONFIG_COUNT
// with GIT_CONFIG_KEY_<n> and GIT_CONFIG_VALUE_<n>, and
// GIT_CONFIG_PARAMETERS, the -c settings of a calling git) must not hide a
// change. Here it sets core.fileMode=false, so that git status does not see
// a new mode of a file. Each case first shows that the setting is in force.
func TestCheckIgnoresTheGitConfigurationOfTheEnvironment(t *testing.T) {
	for _, tc := range []struct {
		name string
		set  func(t *testing.T)
	}{
		{"GIT_CONFIG_COUNT", func(t *testing.T) {
			t.Setenv("GIT_CONFIG_COUNT", "1")
			t.Setenv("GIT_CONFIG_KEY_0", "core.fileMode")
			t.Setenv("GIT_CONFIG_VALUE_0", "false")
		}},
		{"GIT_CONFIG_PARAMETERS", func(t *testing.T) {
			t.Setenv("GIT_CONFIG_PARAMETERS", "'core.fileMode=false'")
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			hermeticGit(t)
			f := newFixture(t)
			lib := filepath.Join(f.proj, "lib")
			if err := os.Chmod(filepath.Join(lib, "lib.yaml"), 0o755); err != nil {
				t.Fatal(err)
			}
			if out := git(t, lib, "status", "--porcelain=v2"); !strings.Contains(out, " lib.yaml") {
				t.Fatalf("a plain status of lib does not print the new mode of lib.yaml:\n%s", out)
			}
			tc.set(t)
			if out := git(t, lib, "status", "--porcelain=v2"); out != "" {
				t.Fatalf("the setting is not in force, a plain status of lib prints:\n%s", out)
			}
			if got, want := realCheck(t, f.proj), checked(t, f.proj, Off{Path: "lib", Modified: true}); !reflect.DeepEqual(got, want) {
				t.Errorf("Check = %+v, want %+v", got, want)
			}
		})
	}
}

// A core.worktree setting of a submodule points git at another tree. The
// check binds each call to the tree that the render reads.
func TestCheckReadsTheTreeOfTheSubmoduleNotItsCoreWorktree(t *testing.T) {
	hermeticGit(t)
	f := newFixture(t)
	copyDir := filepath.Join(f.root, "copy")
	git(t, f.root, "clone", "-q", f.src, copyDir)
	lib := filepath.Join(f.proj, "lib")
	git(t, lib, "config", "core.worktree", copyDir)
	testutil.WriteFile(t, filepath.Join(lib, "lib.yaml"), "a: 2\n")
	if out := git(t, lib, "status", "--porcelain=v2"); out != "" {
		t.Fatalf("the setting is not in force, a plain status of lib prints:\n%s", out)
	}
	if got, want := realCheck(t, f.proj), checked(t, f.proj, Off{Path: "lib", Modified: true}); !reflect.DeepEqual(got, want) {
		t.Errorf("Check = %+v, want %+v", got, want)
	}
}

// git status does not compare a file marked assume-unchanged or
// skip-worktree. Each case first shows that a plain status of lib prints no
// line for the changed file.
func TestCheckCountsTheFilesThatGitStatusSkipsWithTheRealGit(t *testing.T) {
	for _, tc := range []struct {
		name   string
		flag   string
		remove bool
		want   []Off
	}{
		{"an assume-unchanged file counts", "--assume-unchanged", false, []Off{{Path: "lib", Hidden: true}}},
		{"a skip-worktree file on disk counts", "--skip-worktree", false, []Off{{Path: "lib", Hidden: true}}},
		{"a skip-worktree file that is not on disk does not count", "--skip-worktree", true, nil},
	} {
		t.Run(tc.name, func(t *testing.T) {
			hermeticGit(t)
			f := newFixture(t)
			lib := filepath.Join(f.proj, "lib")
			git(t, lib, "update-index", tc.flag, "lib.yaml")
			if tc.remove {
				if err := os.Remove(filepath.Join(lib, "lib.yaml")); err != nil {
					t.Fatal(err)
				}
			} else {
				testutil.WriteFile(t, filepath.Join(lib, "lib.yaml"), "a: 2\n")
			}
			if out := git(t, lib, "status", "--porcelain=v2"); out != "" {
				t.Fatalf("the flag is not in force, a plain status of lib prints:\n%s", out)
			}
			if got, want := realCheck(t, f.proj), checked(t, f.proj, tc.want...); !reflect.DeepEqual(got, want) {
				t.Errorf("Check = %+v, want %+v", got, want)
			}
		})
	}
}

// A gitlink with no .gitmodules entry is checked by its path: the index
// tells whether there is a submodule.
func TestCheckReadsAGitlinkWithNoGitmodulesFile(t *testing.T) {
	hermeticGit(t)
	f := newFixture(t)
	git(t, f.proj, "rm", "-q", ".gitmodules")
	git(t, f.proj, "commit", "-q", "-m", "no gitmodules")
	if got, want := realCheck(t, f.proj), checked(t, f.proj); !reflect.DeepEqual(got, want) {
		t.Fatalf("at the pin: Check = %+v, want %+v", got, want)
	}
	commitIn(t, filepath.Join(f.proj, "lib"), "next.yaml")
	if got, want := realCheck(t, f.proj), checked(t, f.proj, Off{Path: "lib", Moved: true}); !reflect.DeepEqual(got, want) {
		t.Errorf("Check = %+v, want %+v", got, want)
	}
}

// A staged removal of a submodule leaves no gitlink in the index: the
// status line alone names it.
func TestCheckCountsAStagedRemovalOfASubmoduleWithTheRealGit(t *testing.T) {
	hermeticGit(t)
	f := newFixture(t)
	git(t, f.proj, "rm", "-q", "--cached", "lib")
	if out := git(t, f.proj, "ls-files", "--stage", "--", "lib"); out != "" {
		t.Fatalf("the index still holds lib:\n%s", out)
	}
	if got, want := realCheck(t, f.proj), checked(t, f.proj, Off{Path: "lib", Moved: true}); !reflect.DeepEqual(got, want) {
		t.Errorf("Check = %+v, want %+v", got, want)
	}
}

// A tag of a gitlink makes git status skip the submodule: a clean submodule
// at another commit gives no line of a plain status of its parent. The
// check compares the HEAD of each submodule with the pin of the index, and
// the tag is a state of its own. Each case first shows that a plain status
// of the parent prints no line of the submodule.
func TestCheckCountsATaggedGitlinkWithTheRealGit(t *testing.T) {
	for _, flag := range []string{"--assume-unchanged", "--skip-worktree"} {
		t.Run(flag, func(t *testing.T) {
			hermeticGit(t)
			f := newFixture(t)
			git(t, f.proj, "update-index", flag, "lib")
			if got, want := realCheck(t, f.proj), checked(t, f.proj, Off{Path: "lib", Tagged: true}); !reflect.DeepEqual(got, want) {
				t.Fatalf("at the pin: Check = %+v, want %+v", got, want)
			}
			commitIn(t, filepath.Join(f.proj, "lib"), "next.yaml")
			if out := git(t, f.proj, "status", "--porcelain=v2", "--ignore-submodules=none"); out != "" {
				t.Fatalf("the tag is not in force, a plain status prints:\n%s", out)
			}
			if got, want := realCheck(t, f.proj), checked(t, f.proj, Off{Path: "lib", Moved: true, Tagged: true}); !reflect.DeepEqual(got, want) {
				t.Errorf("Check = %+v, want %+v", got, want)
			}
		})
		t.Run(flag+" on a nested gitlink", func(t *testing.T) {
			hermeticGit(t)
			f := newNestedFixture(t)
			lib := filepath.Join(f.proj, "lib")
			git(t, lib, "update-index", flag, "nested")
			commitIn(t, filepath.Join(lib, "nested"), "next.yaml")
			if out := git(t, lib, "status", "--porcelain=v2", "--ignore-submodules=none"); out != "" {
				t.Fatalf("the tag is not in force, a plain status of lib prints:\n%s", out)
			}
			if got, want := realCheck(t, f.proj), checked(t, f.proj, Off{Path: "lib/nested", Moved: true, Tagged: true}); !reflect.DeepEqual(got, want) {
				t.Errorf("Check = %+v, want %+v", got, want)
			}
		})
	}
}

func TestCheckFailsAtADotGitLinkWhoseTargetIsGoneWithTheRealGit(t *testing.T) {
	hermeticGit(t)
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(dir, "gone"), filepath.Join(dir, ".git")); err != nil {
		t.Fatal(err)
	}
	got := realCheck(t, dir)
	if !got.Checked || got.Dir != dir || got.GitRC != 128 || !strings.HasPrefix(got.GitErr, "fatal: not a git repository") || got.Off != nil {
		t.Errorf("Check = %+v, want a failed check (rc 128, fatal: not a git repository)", got)
	}
}

// newConflictFixture is newFixture, then a merge of the branch other into
// main that stops with a conflict on lib. main moves lib to a new commit.
// other moves lib to another new commit (file false), or puts a file at
// lib (file true). The index then has no record of stage 0 for lib.
func newConflictFixture(t *testing.T, file bool) fixture {
	t.Helper()
	f := newFixture(t)
	lib := filepath.Join(f.proj, "lib")
	git(t, f.proj, "branch", "other")
	side := strings.TrimSpace(git(t, lib, "commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "side"))
	commitIn(t, lib, "next.yaml")
	git(t, f.proj, "add", "lib")
	git(t, f.proj, "commit", "-q", "-m", "lib moves")
	wt := filepath.Join(f.root, "other")
	git(t, f.proj, "worktree", "add", "-q", wt, "other")
	if file {
		blob := strings.TrimSpace(git(t, wt, "hash-object", "-w", "kustomization.yaml"))
		git(t, wt, "update-index", "--cacheinfo", "100644,"+blob+",lib")
	} else {
		git(t, wt, "update-index", "--cacheinfo", "160000,"+side+",lib")
	}
	git(t, wt, "commit", "-q", "-m", "other side")
	merge := exec.Command("git", "merge", "-q", "--no-edit", "other")
	merge.Dir = f.proj
	var ee *exec.ExitError
	if out, err := merge.CombinedOutput(); !errors.As(err, &ee) || ee.ExitCode() != 1 {
		t.Fatalf("the merge does not stop with a conflict: %v\n%s", err, out)
	}
	if out := git(t, f.proj, "ls-files", "--stage", "--", "lib"); !strings.Contains(out, "160000 ") || strings.Contains(out, " 0\tlib") {
		t.Fatalf("the index has no conflict of the gitlink lib:\n%s", out)
	}
	return f
}

// A merge conflict of a gitlink leaves records of stages 1 to 3 only in the
// index, also against a file: there is no pinned commit.
func TestCheckCountsAConflictedGitlinkWithTheRealGit(t *testing.T) {
	for name, file := range map[string]bool{"against a gitlink": false, "against a file": true} {
		t.Run(name, func(t *testing.T) {
			hermeticGit(t)
			f := newConflictFixture(t, file)
			if got, want := realCheck(t, f.proj), checked(t, f.proj, Off{Path: "lib", Moved: true}); !reflect.DeepEqual(got, want) {
				t.Errorf("Check = %+v, want %+v", got, want)
			}
		})
	}
}

// An untracked .gitignore file with the line * leaves out itself and each
// untracked file of its folder from ls-files --others: at the top of the
// submodule and in a folder. Each case first shows that the file hides
// itself from that call.
func TestCheckCountsAnUntrackedGitignoreFileThatLeavesOutItselfWithTheRealGit(t *testing.T) {
	for _, dir := range []string{"", "sub"} {
		t.Run("in the folder "+cmp.Or(dir, "."), func(t *testing.T) {
			hermeticGit(t)
			f := newFixture(t)
			lib := filepath.Join(f.proj, "lib")
			testutil.WriteFile(t, filepath.Join(lib, dir, ".gitignore"), "*\n")
			testutil.WriteFile(t, filepath.Join(lib, dir, "new.yaml"), "c: 3\n")
			if out := git(t, lib, "ls-files", "--others", "--exclude-per-directory=.gitignore"); out != "" {
				t.Fatalf("the .gitignore file does not leave out itself, ls-files --others prints:\n%s", out)
			}
			if got, want := realCheck(t, f.proj), checked(t, f.proj, Off{Path: "lib", Untracked: true}); !reflect.DeepEqual(got, want) {
				t.Errorf("Check = %+v, want %+v", got, want)
			}
		})
	}
}

// GIT_LITERAL_PATHSPECS=1 of the caller makes ':(glob)**/.gitignore' a
// literal path: the call that lists the untracked .gitignore files finds
// none, and a .gitignore file that leaves out itself and a manifest would
// hide both. The check runs git without it. Each case first shows that the
// variable is in force: both ls-files --others calls print nothing.
func TestCheckCountsAnUntrackedGitignoreFileWithThePathspecVariablesOfTheCaller(t *testing.T) {
	for _, dir := range []string{"", "sub"} {
		t.Run("in the folder "+cmp.Or(dir, "."), func(t *testing.T) {
			hermeticGit(t)
			f := newFixture(t)
			lib := filepath.Join(f.proj, "lib")
			testutil.WriteFile(t, filepath.Join(lib, dir, ".gitignore"), "*\n")
			testutil.WriteFile(t, filepath.Join(lib, dir, "new.yaml"), "c: 3\n")
			if out := git(t, lib, "ls-files", "--others", "-z", "--", gitignoreSpec); out == "" {
				t.Fatalf("without the variable, the call lists no .gitignore file")
			}
			t.Setenv("GIT_LITERAL_PATHSPECS", "1")
			for _, args := range [][]string{
				{"ls-files", "--others", "--exclude-per-directory=.gitignore"},
				{"ls-files", "--others", "-z", "--", gitignoreSpec},
			} {
				if out := git(t, lib, args...); out != "" {
					t.Fatalf("the variable is not in force, git %s prints:\n%s", strings.Join(args, " "), out)
				}
			}
			if got, want := realCheck(t, f.proj), checked(t, f.proj, Off{Path: "lib", Untracked: true}); !reflect.DeepEqual(got, want) {
				t.Errorf("Check = %+v, want %+v", got, want)
			}
		})
	}
}

// The folder of the domain can be in another checkout (PATH_CLUSTERS points
// there, for example in a run from a clean worktree). The check reads that
// checkout too, with paths relative to the project directory.
func TestCheckReadsTheCheckoutOfAnotherDirectoryWithTheRealGit(t *testing.T) {
	hermeticGit(t)
	f := newFixture(t)
	other := newFixture(t)
	commitIn(t, filepath.Join(other.proj, "lib"), "next.yaml")
	domain := filepath.Join(other.proj, "clusters", "a")
	if err := os.MkdirAll(domain, 0o755); err != nil {
		t.Fatal(err)
	}
	if got, want := realCheck(t, f.proj), checked(t, f.proj); !reflect.DeepEqual(got, want) {
		t.Fatalf("the project alone: Check = %+v, want %+v", got, want)
	}
	rel, err := filepath.Rel(f.proj, filepath.Join(other.proj, "lib"))
	if err != nil {
		t.Fatal(err)
	}
	got := Check(t.Context(), execx.NewRunner(&config.Paths{Base: f.proj, Bin: filepath.Join(t.TempDir(), "bin")}), f.proj, domain)
	if want := checkedIn(t, f.proj, other.proj, Off{Path: rel, Moved: true}); !reflect.DeepEqual(got, want) {
		t.Errorf("Check = %+v, want %+v", got, want)
	}
}

// A project in an initialised submodule: the first .git entry up from the
// project is the one of that submodule. The check reads the submodules of
// the project from there (here a nested submodule that moved), but not the
// pin of the project, nor its own untracked file: the checkout of the
// project is the source of the run, as its HEAD is, and a commit in the
// project comes before its parent records it. When the run also reads the
// checkout that holds the project (the folder of the domain is there), the
// check reads that checkout too, and skips the gitlink of the project in
// it, so the result is the same.
func TestCheckReadsTheParentCheckoutOfAProjectInASubmoduleWithTheRealGit(t *testing.T) {
	hermeticGit(t)
	f := newNestedFixture(t)
	lib := filepath.Join(f.proj, "lib")
	commitIn(t, filepath.Join(lib, "nested"), "next.yaml")
	testutil.WriteFile(t, filepath.Join(lib, "new.yaml"), "c: 3\n")
	if got, want := realCheck(t, lib), checked(t, lib, Off{Path: "nested", Moved: true}); !reflect.DeepEqual(got, want) {
		t.Fatalf("the project alone: Check = %+v, want %+v", got, want)
	}
	got := Check(t.Context(), execx.NewRunner(&config.Paths{Base: lib, Bin: filepath.Join(t.TempDir(), "bin")}), lib, f.proj)
	if want := checked(t, lib, Off{Path: "nested", Moved: true}); !reflect.DeepEqual(got, want) {
		t.Errorf("Check = %+v, want %+v", got, want)
	}
}

// outerFixture makes the checkout outer with two initialised submodules at
// their pins: sibling, and the project. depth 1 puts the project at
// outer/proj; depth 2 puts it at outer/mid/proj, a submodule of the
// submodule mid. It returns outer and the project directory.
func outerFixture(t *testing.T, depth int) (outer, proj string) {
	t.Helper()
	root, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	repo(t, filepath.Join(root, "proj-src"), "kustomization.yaml")
	repo(t, filepath.Join(root, "sibling-src"), "sibling.yaml")
	add := func(dir, src, path string) {
		git(t, dir, "-c", "protocol.file.allow=always", "submodule", "add", "-q", filepath.Join(root, src), path)
	}
	outer = filepath.Join(root, "outer")
	repo(t, outer, "README.md")
	top := "proj"
	if depth == 2 {
		repo(t, filepath.Join(root, "mid-src"), "mid.yaml")
		add(filepath.Join(root, "mid-src"), "proj-src", "proj")
		git(t, filepath.Join(root, "mid-src"), "commit", "-q", "-m", "proj")
		top = "mid"
		add(outer, "mid-src", top)
	} else {
		add(outer, "proj-src", top)
	}
	add(outer, "sibling-src", "sibling")
	git(t, outer, "commit", "-q", "-m", "submodules")
	git(t, outer, "-c", "protocol.file.allow=always", "submodule", "update", "--init", "--recursive", "-q")
	if depth == 2 {
		return outer, filepath.Join(outer, "mid", "proj")
	}
	return outer, filepath.Join(outer, "proj")
}

// The project is a submodule of outer, at a commit that outer does not pin
// (at depth 2 the submodule mid that holds it is moved too), and the run
// reads ../sibling, another submodule of outer. The way up from sibling
// reads outer, which holds the project: the check skips the gitlink of the
// project and of mid there, as it does when the run reads the project
// alone, so the run passes. When sibling moves, the check names it.
func TestCheckSkipsThePinOfTheProjectInAnOuterCheckoutWithTheRealGit(t *testing.T) {
	for _, tc := range []struct {
		name  string
		depth int
	}{{"the project a submodule of outer", 1}, {"the project a submodule of a submodule of outer", 2}} {
		t.Run(tc.name, func(t *testing.T) {
			hermeticGit(t)
			outer, proj := outerFixture(t, tc.depth)
			commitIn(t, proj, "next.yaml")
			if tc.depth == 2 {
				commitIn(t, filepath.Join(outer, "mid"), "next.yaml")
			}
			sibling := filepath.Join(outer, "sibling")
			check := func() Result {
				return Check(t.Context(), execx.NewRunner(&config.Paths{Base: proj, Bin: filepath.Join(t.TempDir(), "bin")}), proj, sibling)
			}
			if got, want := check(), checked(t, proj); !reflect.DeepEqual(got, want) {
				t.Fatalf("sibling at its pin: Check = %+v, want %+v", got, want)
			}
			commitIn(t, sibling, "next.yaml")
			rel, err := filepath.Rel(proj, sibling)
			if err != nil {
				t.Fatal(err)
			}
			if got, want := check(), checkedIn(t, proj, outer, Off{Path: rel, Moved: true}); !reflect.DeepEqual(got, want) {
				t.Errorf("sibling moved: Check = %+v, want %+v", got, want)
			}
		})
	}
}

// An excludes file hides an untracked file from git status: core.excludesFile
// in the global configuration (GIT_CONFIG_GLOBAL, or the .gitconfig of HOME),
// in the system configuration (GIT_CONFIG_SYSTEM), in the configuration of
// the submodule, the default excludes file of the user, and info/exclude.
// The check reads the .gitignore files only. Each case first shows that a
// plain status of lib prints no line of the file.
func TestCheckCountsAnUntrackedFileThatAnExcludesFileHides(t *testing.T) {
	for _, tc := range []struct {
		name string
		set  func(t *testing.T, f fixture, global, excludes string)
	}{
		{"core.excludesFile in GIT_CONFIG_GLOBAL", func(t *testing.T, _ fixture, global, excludes string) {
			testutil.WriteFile(t, global, "[core]\n\texcludesFile = "+excludes+"\n")
		}},
		{"core.excludesFile in GIT_CONFIG_SYSTEM", func(t *testing.T, f fixture, _, excludes string) {
			system := filepath.Join(f.root, "gitconfig-system")
			testutil.WriteFile(t, system, "[core]\n\texcludesFile = "+excludes+"\n")
			t.Setenv("GIT_CONFIG_NOSYSTEM", "")
			os.Unsetenv("GIT_CONFIG_NOSYSTEM")
			t.Setenv("GIT_CONFIG_SYSTEM", system)
		}},
		{"core.excludesFile in the .gitconfig of HOME", func(t *testing.T, _ fixture, _, excludes string) {
			testutil.WriteFile(t, filepath.Join(os.Getenv("HOME"), ".gitconfig"), "[core]\n\texcludesFile = "+excludes+"\n")
			t.Setenv("GIT_CONFIG_GLOBAL", "")
			os.Unsetenv("GIT_CONFIG_GLOBAL")
		}},
		{"the default excludes file of the user", func(t *testing.T, _ fixture, _, _ string) {
			testutil.WriteFile(t, filepath.Join(os.Getenv("XDG_CONFIG_HOME"), "git", "ignore"), "*.yaml\n")
		}},
		{"core.excludesFile of the submodule", func(t *testing.T, f fixture, _, excludes string) {
			git(t, filepath.Join(f.proj, "lib"), "config", "core.excludesFile", excludes)
		}},
		{"info/exclude of the submodule", func(t *testing.T, f fixture, _, _ string) {
			lib := filepath.Join(f.proj, "lib")
			path := strings.TrimSpace(git(t, lib, "rev-parse", "--git-path", "info/exclude"))
			if !filepath.IsAbs(path) {
				path = filepath.Join(lib, path)
			}
			testutil.WriteFile(t, path, "*.yaml\n")
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			global := hermeticGit(t)
			f := newFixture(t)
			excludes := filepath.Join(f.root, "excludes")
			testutil.WriteFile(t, excludes, "*.yaml\n")
			testutil.WriteFile(t, filepath.Join(f.proj, "lib", "new.yaml"), "c: 3\n")
			tc.set(t, f, global, excludes)
			if out := git(t, filepath.Join(f.proj, "lib"), "status", "--porcelain=v2"); out != "" {
				t.Fatalf("the setting is not in force, a plain status of lib prints:\n%s", out)
			}
			if got, want := realCheck(t, f.proj), checked(t, f.proj, Off{Path: "lib", Untracked: true}); !reflect.DeepEqual(got, want) {
				t.Errorf("Check = %+v, want %+v", got, want)
			}
		})
	}
}

// A replace ref hides a change from git status: a replacement of the HEAD
// commit with a commit of the staged tree makes a staged change look
// committed, in a submodule and in the project (a staged gitlink). The check
// runs git with GIT_NO_REPLACE_OBJECTS=1. Each case first shows that a
// plain status prints no line.
func TestCheckCountsAChangeThatAReplaceRefHides(t *testing.T) {
	// replaceHead replaces the HEAD commit of dir with a commit of its index.
	replaceHead := func(t *testing.T, dir string) {
		t.Helper()
		tree := strings.TrimSpace(git(t, dir, "write-tree"))
		commit := strings.TrimSpace(git(t, dir, "commit-tree", tree, "-p", "HEAD", "-m", "replacement"))
		git(t, dir, "replace", strings.TrimSpace(git(t, dir, "rev-parse", "HEAD")), commit)
	}
	t.Run("a staged change in the submodule", func(t *testing.T) {
		hermeticGit(t)
		f := newFixture(t)
		lib := filepath.Join(f.proj, "lib")
		testutil.WriteFile(t, filepath.Join(lib, "lib.yaml"), "a: 2\n")
		git(t, lib, "add", "lib.yaml")
		replaceHead(t, lib)
		if out := git(t, lib, "status", "--porcelain=v2"); out != "" {
			t.Fatalf("the replace ref is not in force, a plain status of lib prints:\n%s", out)
		}
		if got, want := realCheck(t, f.proj), checked(t, f.proj, Off{Path: "lib", Modified: true}); !reflect.DeepEqual(got, want) {
			t.Errorf("Check = %+v, want %+v", got, want)
		}
	})
	t.Run("a staged gitlink in the project", func(t *testing.T) {
		hermeticGit(t)
		f := newFixture(t)
		commitIn(t, filepath.Join(f.proj, "lib"), "next.yaml")
		git(t, f.proj, "add", "lib")
		replaceHead(t, f.proj)
		if out := git(t, f.proj, "status", "--porcelain=v2", "--ignore-submodules=dirty"); out != "" {
			t.Fatalf("the replace ref is not in force, a plain status prints:\n%s", out)
		}
		if got, want := realCheck(t, f.proj), checked(t, f.proj, Off{Path: "lib", Moved: true}); !reflect.DeepEqual(got, want) {
			t.Errorf("Check = %+v, want %+v", got, want)
		}
	})
}

// A checkout whose git is not found is a failed check, also with no
// .gitmodules file: the index, not .gitmodules, lists the gitlinks.
func TestCheckFailsWhenGitIsNotFoundInACheckoutWithNoGitmodulesFile(t *testing.T) {
	hermeticGit(t)
	f := newFixture(t)
	git(t, f.proj, "rm", "-q", ".gitmodules")
	git(t, f.proj, "commit", "-q", "-m", "no gitmodules")
	empty := t.TempDir()
	t.Setenv("PATH", empty)
	got := Check(t.Context(), execx.NewRunner(&config.Paths{Base: f.proj, Bin: filepath.Join(empty, "bin")}), f.proj)
	if want := (Result{Checked: true, Dir: f.proj, GitRC: 127, GitDir: f.proj}); !reflect.DeepEqual(got, want) {
		t.Errorf("Check = %+v, want %+v", got, want)
	}
}

// A path that the run reads can be in an initialised submodule of another
// checkout. The pin of that submodule is in the checkout that holds it, so
// the check goes up to the outermost checkout and reads that one: a
// submodule that is not at its pinned commit counts, also one nested in
// another submodule. Each case first shows that the check of the checkout of
// the path alone finds nothing.
func TestCheckReadsTheOutermostCheckoutOfAPathInASubmoduleWithTheRealGit(t *testing.T) {
	for _, tc := range []struct {
		name   string
		nested bool
	}{
		{"a submodule of another checkout", false},
		{"a submodule nested in a submodule of another checkout", true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			hermeticGit(t)
			main := newFixture(t)
			var other fixture
			if tc.nested {
				other = newNestedFixture(t)
			} else {
				other = newFixture(t)
			}
			sub := filepath.Join(other.proj, "lib")
			file := filepath.Join(sub, "lib.yaml")
			if tc.nested {
				sub = filepath.Join(sub, "nested")
				file = filepath.Join(sub, "nested.yaml")
			}
			commitIn(t, sub, "next.yaml")
			r := execx.NewRunner(&config.Paths{Base: main.proj, Bin: filepath.Join(t.TempDir(), "bin")})
			if got, want := Check(t.Context(), r, sub), checked(t, sub); !reflect.DeepEqual(got, want) {
				t.Fatalf("the submodule alone: Check = %+v, want %+v", got, want)
			}
			rel, err := filepath.Rel(main.proj, sub)
			if err != nil {
				t.Fatal(err)
			}
			for _, path := range []string{sub, file} {
				got := Check(t.Context(), r, main.proj, path)
				if want := checkedIn(t, main.proj, other.proj, Off{Path: rel, Moved: true}); !reflect.DeepEqual(got, want) {
					t.Errorf("Check(%s) = %+v, want %+v", path, got, want)
				}
			}
		})
	}
}
