package submodules

import (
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

// h is an object name of the porcelain lines below (any 40 hex digits).
var h = strings.Repeat("a", 40)

// parseCases is the table of the porcelain v2 lines that the check reads.
// The bats test of submodules::parse holds the same table, so the two
// implementations read each line in the same way.
var parseCases = []struct {
	name string
	out  string
	want []Off
}{
	{"empty output gives no submodule", "", nil},
	{"a changed file of the project does not count", "1 .M N... 100644 100644 100644 " + h + " " + h + " kustomization.yaml\n", nil},
	{"a staged file of the project does not count", "1 M. N... 100644 100644 100644 " + h + " " + h + " clusters/a/secrets/.gitignore\n", nil},
	{"an untracked or ignored entry does not count", "? clusters/\n! .cache/\n", nil},
	{"a header line does not count", "# branch.oid " + h + "\n", nil},
	{"a new commit in the submodule is not at the pinned commit", "1 .M SC.. 160000 160000 160000 " + h + " " + h + " lib\n",
		[]Off{{Path: "lib", Moved: true}}},
	{"a change to a tracked file is an uncommitted change", "1 .M S.M. 160000 160000 160000 " + h + " " + h + " lib\n",
		[]Off{{Path: "lib", Modified: true}}},
	{"a new file in the submodule is an untracked file", "1 .M S..U 160000 160000 160000 " + h + " " + h + " lib\n",
		[]Off{{Path: "lib", Untracked: true}}},
	{"all three states are read from one line", "1 .M SCMU 160000 160000 160000 " + h + " " + h + " lib\n",
		[]Off{{Path: "lib", Moved: true, Modified: true, Untracked: true}}},
	{"a staged change of the gitlink is not at the pinned commit", "1 M. S... 160000 160000 160000 " + h + " " + h + " lib\n",
		[]Off{{Path: "lib", Moved: true}}},
	{"a submodule that the project does not pin yet is not at the pinned commit", "1 A. S... 000000 160000 160000 " + strings.Repeat("0", 40) + " " + h + " lib\n",
		[]Off{{Path: "lib", Moved: true}}},
	{"a removed submodule directory with no change flag does not count", "1 .D S... 160000 160000 000000 " + h + " " + h + " lib\n", nil},
	{"a renamed submodule gives the new path", "2 R. S... 160000 160000 160000 " + h + " " + h + " R100 apps/lib\tlib\n",
		[]Off{{Path: "apps/lib", Moved: true}}},
	{"a merge conflict of the gitlink is not at the pinned commit", "u UU S... 160000 160000 160000 160000 " + h + " " + h + " " + h + " lib\n",
		[]Off{{Path: "lib", Moved: true}}},
	{"a path with spaces is kept whole", "1 .M SC.. 160000 160000 160000 " + h + " " + h + " my lib\n",
		[]Off{{Path: "my lib", Moved: true}}},
	{"a line with too few fields does not count", "1 .M SC.. 160000 160000\n", nil},
	{"a line with an empty path does not count", "1 .M SC.. 160000 160000 160000 " + h + " " + h + " \n", nil},
	{"a sub field of another length does not count", "1 .M SC... 160000 160000 160000 " + h + " " + h + " lib\n", nil},
	{"an XY field of another length does not count", "1 .MM SC.. 160000 160000 160000 " + h + " " + h + " lib\n", nil},
	{"each submodule line counts in the order of the output",
		"1 .M N... 100644 100644 100644 " + h + " " + h + " a.txt\n" +
			"1 .M S..U 160000 160000 160000 " + h + " " + h + " b\n" +
			"? x\n" +
			"1 .M SC.. 160000 160000 160000 " + h + " " + h + " a\n",
		[]Off{{Path: "b", Untracked: true}, {Path: "a", Moved: true}}},
	{"the last line needs no newline", "1 .M SC.. 160000 160000 160000 " + h + " " + h + " lib",
		[]Off{{Path: "lib", Moved: true}}},
}

func TestParseReadsOnlyTheLinesOfSubmodules(t *testing.T) {
	for _, tc := range parseCases {
		t.Run(tc.name, func(t *testing.T) {
			if got := Parse(tc.out); !reflect.DeepEqual(got, tc.want) {
				t.Errorf("Parse(%q) = %+v, want %+v", tc.out, got, tc.want)
			}
		})
	}
}

func TestStatesAndSummaryNameEachStateInAFixedOrder(t *testing.T) {
	offs := []Off{
		{Path: "a", Moved: true, Modified: true, Untracked: true},
		{Path: "b", Untracked: true},
		{Path: "c", Modified: true},
	}
	if got, want := offs[0].States(), "not at the pinned commit, uncommitted changes, untracked files"; got != want {
		t.Errorf("States = %q, want %q", got, want)
	}
	want := "a (not at the pinned commit, uncommitted changes, untracked files); b (untracked files); c (uncommitted changes)"
	if got := Summary(offs); got != want {
		t.Errorf("Summary = %q, want %q", got, want)
	}
	if got := Summary(nil); got != "" {
		t.Errorf("Summary(nil) = %q, want empty", got)
	}
}

// exitErr is a failed child with an exit code.
type exitErr int

func (e exitErr) Error() string { return "exit status" }
func (e exitErr) ExitCode() int { return int(e) }

// recorder records each Cmd, writes out to its stdout and returns err.
type recorder struct {
	calls []execx.Cmd
	out   string
	err   error
}

func (r *recorder) Run(_ context.Context, c execx.Cmd) error {
	r.calls = append(r.calls, c)
	if c.Stdout != nil {
		_, _ = io.WriteString(c.Stdout, r.out)
	}
	return r.err
}

// skipInCheckout skips a test that needs a directory with no .git entry at
// or above it (a TMPDIR inside a git checkout has one).
func skipInCheckout(t *testing.T, dir string) {
	t.Helper()
	for d := dir; ; d = filepath.Dir(d) {
		if _, err := os.Lstat(filepath.Join(d, ".git")); err == nil {
			t.Skipf("the temp directory is inside a git checkout (%s)", d)
		}
		if filepath.Dir(d) == d {
			return
		}
	}
}

// checkout makes a directory with a .git directory and a .gitmodules file.
func checkout(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	if err := os.Mkdir(filepath.Join(dir, ".git"), 0o755); err != nil {
		t.Fatal(err)
	}
	testutil.WriteFile(t, filepath.Join(dir, ".gitmodules"), "[submodule \"lib\"]\n\tpath = lib\n\turl = ../lib\n")
	return dir
}

func TestCheckRunsNoGitWithoutACheckoutOrAGitmodulesFile(t *testing.T) {
	plain := t.TempDir()
	skipInCheckout(t, plain)
	noModules := t.TempDir()
	if err := os.Mkdir(filepath.Join(noModules, ".git"), 0o755); err != nil {
		t.Fatal(err)
	}
	modulesDir := t.TempDir()
	for _, d := range []string{".git", ".gitmodules"} {
		if err := os.Mkdir(filepath.Join(modulesDir, d), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	for name, dir := range map[string]string{
		"no .git entry":            plain,
		"no .gitmodules file":      noModules,
		"a .gitmodules directory":  modulesDir,
		"a directory that is gone": filepath.Join(plain, "gone"),
	} {
		t.Run(name, func(t *testing.T) {
			r := &recorder{}
			if got := Check(t.Context(), r, dir); !reflect.DeepEqual(got, Result{}) || len(r.calls) != 0 {
				t.Errorf("Check = %+v with %d git calls, want no check and no call", got, len(r.calls))
			}
		})
	}
}

func TestCheckRunsOneGitStatusOfTheProjectWithoutRepositoryVariables(t *testing.T) {
	dir := checkout(t)
	link := filepath.Join(t.TempDir(), "link")
	if err := os.Symlink(dir, link); err != nil {
		t.Fatal(err)
	}
	physical, err := filepath.EvalSymlinks(dir)
	if err != nil {
		t.Fatal(err)
	}
	r := &recorder{out: "1 .M SC.. 160000 160000 160000 " + h + " " + h + " lib\n"}
	got := Check(t.Context(), r, link)
	want := Result{Checked: true, Off: []Off{{Path: "lib", Moved: true}}}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("Check = %+v, want %+v", got, want)
	}
	if len(r.calls) != 1 {
		t.Fatalf("got %d git calls, want 1", len(r.calls))
	}
	c := r.calls[0]
	wantArgs := []string{"-C", physical, "status", "--porcelain=v2", "--ignore-submodules=none", "--", "."}
	if c.Name != "git" || !slices.Equal(c.Args, wantArgs) {
		t.Errorf("call = %s %q, want git %q", c.Name, c.Args, wantArgs)
	}
	for _, v := range []string{"GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_NAMESPACE"} {
		if !slices.Contains(c.Unset, v) {
			t.Errorf("Unset %q does not hold %s", c.Unset, v)
		}
	}
	if !slices.Equal(c.Env, []string{"GIT_OPTIONAL_LOCKS=0"}) {
		t.Errorf("Env = %q, want GIT_OPTIONAL_LOCKS=0 only", c.Env)
	}
	if c.Stderr != io.Discard {
		t.Errorf("the stderr of git is not discarded: %v", c.Stderr)
	}
}

func TestCheckFindsTheCheckoutAboveASubdirectoryOfTheProject(t *testing.T) {
	dir := checkout(t)
	sub := filepath.Join(dir, "clusters", "a")
	if err := os.MkdirAll(sub, 0o755); err != nil {
		t.Fatal(err)
	}
	physical, err := filepath.EvalSymlinks(sub)
	if err != nil {
		t.Fatal(err)
	}
	r := &recorder{}
	if got := Check(t.Context(), r, sub); !got.Checked || got.GitRC != 0 || got.Off != nil {
		t.Errorf("Check = %+v, want a check with nothing off", got)
	}
	if len(r.calls) != 1 || r.calls[0].Args[1] != physical {
		t.Errorf("calls = %+v, want one git -C %s", r.calls, physical)
	}
}

func TestCheckGivesTheExitCodeOfAFailedGit(t *testing.T) {
	dir := checkout(t)
	for _, tc := range []struct {
		name string
		err  error
		want int
	}{
		{"an exit code is kept", exitErr(128), 128},
		{"a git that does not start is 127", errors.New("git: executable not found"), 127},
		{"an error with exit code 0 is still a failure", exitErr(0), 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			r := &recorder{out: "1 .M SC.. 160000 160000 160000 " + h + " " + h + " lib\n", err: tc.err}
			want := Result{Checked: true, GitRC: tc.want}
			if got := Check(t.Context(), r, dir); !reflect.DeepEqual(got, want) {
				t.Errorf("Check = %+v, want %+v (no submodule read from a failed git)", got, want)
			}
		})
	}
}

// --- the real git ----------------------------------------------------------

// hermeticGit makes the real git of a test independent of the host: an empty
// global configuration that the test can write to, no system
// configuration, a fixed author, and none of the variables that point git
// at another repository. It returns the path of the global configuration.
func hermeticGit(t *testing.T) string {
	t.Helper()
	if _, err := exec.LookPath("git"); err != nil {
		t.Skip("git is not installed")
	}
	home := t.TempDir()
	global := filepath.Join(home, "gitconfig")
	testutil.WriteFile(t, global, "")
	for _, k := range append(slices.Clone(gitEnvUnset), "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT", "GIT_CEILING_DIRECTORIES") {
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

func newFixture(t *testing.T) fixture {
	t.Helper()
	root := t.TempDir()
	f := fixture{root: root, src: filepath.Join(root, "src"), proj: filepath.Join(root, "proj")}
	testutil.WriteFile(t, filepath.Join(f.src, "lib.yaml"), "a: 1\n")
	git(t, f.src, "init", "-q", "-b", "main")
	git(t, f.src, "add", ".")
	git(t, f.src, "commit", "-q", "-m", "lib")
	testutil.WriteFile(t, filepath.Join(f.proj, "kustomization.yaml"), "resources: []\n")
	git(t, f.proj, "init", "-q", "-b", "main")
	git(t, f.proj, "-c", "protocol.file.allow=always", "submodule", "add", "-q", f.src, "lib")
	git(t, f.proj, "add", ".")
	git(t, f.proj, "commit", "-q", "-m", "project")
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

func TestCheckWithTheRealGit(t *testing.T) {
	moved := []Off{{Path: "lib", Moved: true}}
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
		}, moved},
		{"a changed tracked file is an uncommitted change", func(t *testing.T, f fixture) {
			testutil.WriteFile(t, filepath.Join(f.proj, "lib", "lib.yaml"), "a: 2\n")
		}, []Off{{Path: "lib", Modified: true}}},
		{"a new file is an untracked file", func(t *testing.T, f fixture) {
			testutil.WriteFile(t, filepath.Join(f.proj, "lib", "new.yaml"), "c: 3\n")
		}, []Off{{Path: "lib", Untracked: true}}},
		{"a staged change of the gitlink is not at the pinned commit", func(t *testing.T, f fixture) {
			commitIn(t, filepath.Join(f.proj, "lib"), "next.yaml")
			git(t, f.proj, "add", "lib")
		}, moved},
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
			got := realCheck(t, f.proj)
			if want := (Result{Checked: true, Off: tc.want}); !reflect.DeepEqual(got, want) {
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
			want := Result{Checked: true, Off: []Off{{Path: "lib", Moved: true}}}
			if got := realCheck(t, f.proj); !reflect.DeepEqual(got, want) {
				t.Errorf("Check = %+v, want %+v", got, want)
			}
		})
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
	if got, want := realCheck(t, clone), (Result{Checked: true}); !reflect.DeepEqual(got, want) {
		t.Errorf("Check = %+v, want %+v", got, want)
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
	if got, want := realCheck(t, f.proj), (Result{Checked: true, Off: []Off{{Path: "lib", Moved: true}}}); !reflect.DeepEqual(got, want) {
		t.Fatalf("main checkout: Check = %+v, want %+v", got, want)
	}
	if got, want := realCheck(t, wt), (Result{Checked: true}); !reflect.DeepEqual(got, want) {
		t.Errorf("worktree with lib not initialised: Check = %+v, want %+v", got, want)
	}
	git(t, wt, "-c", "protocol.file.allow=always", "submodule", "update", "--init", "-q")
	if got, want := realCheck(t, wt), (Result{Checked: true}); !reflect.DeepEqual(got, want) {
		t.Errorf("worktree with lib at the pin: Check = %+v, want %+v", got, want)
	}
	commitIn(t, filepath.Join(wt, "lib"), "wt-only.yaml")
	if got, want := realCheck(t, wt), (Result{Checked: true, Off: []Off{{Path: "lib", Moved: true}}}); !reflect.DeepEqual(got, want) {
		t.Errorf("worktree with lib moved: Check = %+v, want %+v", got, want)
	}
}

// The check reads the submodules inside the project directory only, with
// paths relative to it.
func TestCheckReadsOnlyTheSubmodulesInsideTheProjectDirectory(t *testing.T) {
	hermeticGit(t)
	f := newFixture(t)
	git(t, f.proj, "-c", "protocol.file.allow=always", "submodule", "add", "-q", f.src, "apps/lib2")
	git(t, f.proj, "commit", "-q", "-m", "lib2")
	commitIn(t, filepath.Join(f.proj, "lib"), "next.yaml")
	testutil.WriteFile(t, filepath.Join(f.proj, "apps", "lib2", "new.yaml"), "d: 4\n")
	want := Result{Checked: true, Off: []Off{{Path: "lib2", Untracked: true}}}
	if got := realCheck(t, filepath.Join(f.proj, "apps")); !reflect.DeepEqual(got, want) {
		t.Errorf("Check(apps) = %+v, want %+v", got, want)
	}
	want = Result{Checked: true, Off: []Off{{Path: "apps/lib2", Untracked: true}, {Path: "lib", Moved: true}}}
	if got := realCheck(t, f.proj); !reflect.DeepEqual(got, want) {
		t.Errorf("Check(project) = %+v, want %+v", got, want)
	}
}

func TestCheckFollowsASymlinkToTheProject(t *testing.T) {
	hermeticGit(t)
	f := newFixture(t)
	commitIn(t, filepath.Join(f.proj, "lib"), "next.yaml")
	link := filepath.Join(t.TempDir(), "link")
	if err := os.Symlink(f.proj, link); err != nil {
		t.Fatal(err)
	}
	want := Result{Checked: true, Off: []Off{{Path: "lib", Moved: true}}}
	if got := realCheck(t, link); !reflect.DeepEqual(got, want) {
		t.Errorf("Check = %+v, want %+v", got, want)
	}
}

// A GIT_DIR of the caller (a git hook exports it) must not point the check
// at another repository.
func TestCheckIgnoresTheGitDirOfTheCaller(t *testing.T) {
	hermeticGit(t)
	f := newFixture(t)
	other := newFixture(t)
	commitIn(t, filepath.Join(f.proj, "lib"), "next.yaml")
	t.Setenv("GIT_DIR", filepath.Join(other.proj, ".git"))
	t.Setenv("GIT_WORK_TREE", other.proj)
	want := Result{Checked: true, Off: []Off{{Path: "lib", Moved: true}}}
	if got := realCheck(t, f.proj); !reflect.DeepEqual(got, want) {
		t.Errorf("Check = %+v, want %+v", got, want)
	}
}
