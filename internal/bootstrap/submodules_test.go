package bootstrap

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/assets"
	"github.com/kernpilot/lok8s/internal/config"
	"github.com/kernpilot/lok8s/internal/driver"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/testutil"
	"github.com/kernpilot/lok8s/internal/ui"
)

// gitStub answers the git calls of the check of the submodules from repos
// (the key is the directory after -C), or fails each one with err and
// stderr, and passes every other call to the fake runner. The log of the
// fake runner holds each call, the git calls too.
type gitStub struct {
	*fakeRunner
	repos  map[string]stubRepo
	err    error
	stderr string
}

// stubRepo is the output of the git calls in one repository: the fields of
// the status call, of the ls-files --stage call and of the two ls-files
// --others calls (the same fields for both), the HEAD that rev-parse prints
// ("" gives fakeOID, the pin of gitlink), and the checkout that holds the
// repository as a submodule (rev-parse --show-superproject-working-tree;
// "" when none holds it).
type stubRepo struct {
	status, ls, others []string
	head, super        string
}

func (g *gitStub) Run(ctx context.Context, c execx.Cmd) error {
	err := g.fakeRunner.Run(ctx, c)
	if c.Name != "git" {
		return err
	}
	if g.err != nil {
		if c.Stderr != nil {
			fmt.Fprint(c.Stderr, g.stderr)
		}
		return g.err
	}
	// -c core.fsmonitor=false -C <dir> --git-dir=<x> --work-tree=<y> <command>
	if len(c.Args) < 7 || c.Stdout == nil {
		return nil
	}
	repo := g.repos[c.Args[3]]
	var fields []string
	switch {
	case c.Args[6] == "rev-parse" && len(c.Args) > 7 && c.Args[7] == "--show-superproject-working-tree":
		if repo.super != "" {
			fmt.Fprintln(c.Stdout, repo.super)
		}
		return nil
	case c.Args[6] == "rev-parse":
		head := repo.head
		if head == "" {
			head = fakeOID
		}
		fmt.Fprintln(c.Stdout, head)
		return nil
	case c.Args[6] == "ls-files" && len(c.Args) > 7 && c.Args[7] == "--others":
		fields = repo.others
	case c.Args[6] == "ls-files":
		fields = repo.ls
	default:
		fields = repo.status
	}
	for _, f := range fields {
		fmt.Fprint(c.Stdout, f+"\x00")
	}
	return nil
}

var (
	fakeOID = strings.Repeat("a", 40)
	// ownChange is a changed file of the project (it does not count).
	ownChange = "1 .M N... 100644 100644 100644 " + fakeOID + " " + fakeOID + " kustomization.yaml"
	offLines  = "bootstrap: submodule lib: not at the pinned commit\n" +
		"bootstrap: submodule apps/lib2: uncommitted changes, untracked files\n"
	// fullCheck is the number of git calls of a check of the fixture: two
	// in the project, five in lib, five in apps/lib2.
	fullCheck = 12
	// noPins is the line of a project with no .git entry.
	noPins = "[warn] bootstrap: the project is not in a git checkout, so lo has no submodule pins to check\n"
)

func gitlink(path string) string { return "H 160000 " + fakeOID + " 0\t" + path }

// refusal is the end of the stderr of a refusal for n submodules that are
// off in the checkouts at tops: one command for each top, the two lines
// about what the command does not do, and the summary line.
func refusal(n int, tops ...string) string {
	var b strings.Builder
	for _, top := range tops {
		b.WriteString("[error] bootstrap: to check out the pinned commits, run: git -C '" + top + "' submodule update --init --recursive\n")
	}
	b.WriteString("[error] bootstrap: this command also resets each submodule that you moved on purpose. To keep such a move, run lo from a new worktree of the project instead: git worktree add <dir>, then git -C <dir> submodule update --init --recursive\n")
	b.WriteString("[error] bootstrap: for a staged gitlink, first run git restore --staged <path> in the repository that holds the gitlink\n")
	fmt.Fprintf(&b, "[error] bootstrap: %d submodule(s) of the project are not at the commit that the project pins, or have changes, so lo stops before the render. To render them as they are on disk, pass --allow-unpinned-submodules\n", n)
	return b.String()
}

// tagLines puts tag before each line of lines.
func tagLines(tag, lines string) string {
	var b strings.Builder
	for l := range strings.Lines(lines) {
		b.WriteString(tag + " " + l)
	}
	return b.String()
}

// submoduleFixture is a project in a git checkout (a .git directory and a
// .gitmodules file) with two initialised submodules, lib and apps/lib2,
// and the testcni and other addons.
type submoduleFixture struct {
	e    *Engine
	g    *gitStub
	spec string
	kc   string
	base string // the physical path of the project
}

// offRepos is the state of the submodules of the fixture: lib is not at the
// pinned commit, apps/lib2 has a changed and an untracked file.
func offRepos(base string) map[string]stubRepo {
	return map[string]stubRepo{
		base:                                {status: []string{ownChange, "1 .M SC.. 160000 160000 160000 " + fakeOID + " " + fakeOID + " lib"}, ls: []string{gitlink("lib"), gitlink("apps/lib2")}},
		filepath.Join(base, "lib"):          {},
		filepath.Join(base, "apps", "lib2"): {status: []string{"1 .M N... 100644 100644 100644 " + fakeOID + " " + fakeOID + " a.yaml"}, others: []string{"new.yaml"}},
	}
}

// pinnedRepos is the state of the fixture with each submodule at its pin.
func pinnedRepos(base string) map[string]stubRepo {
	return map[string]stubRepo{
		base: {status: []string{ownChange}, ls: []string{gitlink("lib"), gitlink("apps/lib2")}, others: []string{"clusters/new.yaml"}},
	}
}

// submoduleEngine is testEngine in the fixture, on a cluster of the driver
// kind kind, with the spec.bootstrap entries (testcni when none).
func submoduleEngine(t *testing.T, kind string, entries ...string) submoduleFixture {
	t.Helper()
	t.Setenv("LOK8S_BOOTSTRAP_ONLY", "1")
	e, f, _, _, p := testEngine(t)
	base, err := filepath.EvalSymlinks(p.Base)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(base, ".git"), 0o755); err != nil {
		t.Fatal(err)
	}
	testutil.WriteFile(t, filepath.Join(base, ".gitmodules"), "[submodule \"lib\"]\n\tpath = lib\n\turl = ../lib\n")
	for _, sub := range []string{"lib", "apps/lib2"} {
		testutil.WriteFile(t, filepath.Join(base, sub, ".git"), "gitdir: x\n")
	}
	writeStackAddon(t, p)
	mkChartAddon(t, p, "other")
	if len(entries) == 0 {
		entries = []string{"testcni"}
	}
	var b strings.Builder
	b.WriteString("apiVersion: cluster.lok8s.dev/v1beta1\nkind: " + kind + "\nmetadata:\n  name: e2e-test\nspec:\n  provider:\n    name: hetzner\n  bootstrap:\n")
	for _, entry := range entries {
		b.WriteString("    - " + entry + "\n")
	}
	spec := filepath.Join(p.Clusters, "test.lok8s.dev", "cluster.lok8s.yaml")
	testutil.WriteFile(t, spec, b.String())
	g := &gitStub{fakeRunner: f, repos: offRepos(base)}
	e.Runner = g
	return submoduleFixture{e: e, g: g, spec: spec, kc: writeKubeconfig(t, p), base: base}
}

// gitCalls is the number of git calls in the log of g.
func gitCalls(g *gitStub) int {
	n := 0
	for l := range strings.Lines(g.log()) {
		if strings.HasPrefix(l, "git ") {
			n++
		}
	}
	return n
}

// assertNothingRendered checks that the run made want git calls of the
// check and no other call: no render, no read of the cluster, no write.
func assertNothingRendered(t *testing.T, g *gitStub, want int) {
	t.Helper()
	log := g.log()
	calls := 0
	if log != "" {
		calls = strings.Count(log, "\n") + 1
	}
	if len(g.buildDirs) != 0 || gitCalls(g) != want || calls != want {
		t.Errorf("want the %d git calls of the check only, got:\n%s", want, log)
	}
}

// A refusal of a real run is an error (rc 1), never a "differs" of a
// dry run, and nothing renders.
func TestSubmodulesOffStopARealRunBeforeTheRender(t *testing.T) {
	fx := submoduleEngine(t, "KubeOne")
	err := fx.e.Apply(t.Context(), "test.lok8s.dev", fx.spec, fx.kc)
	if err == nil || !errors.Is(err, ui.ErrHandled) || errors.Is(err, ErrDryRunDiffers) || driver.ExitCode(err) != 1 {
		t.Fatalf("err = %v (rc %d), want a handled error with rc 1", err, driver.ExitCode(err))
	}
	if _, ok := errors.AsType[*driver.ExitError](err); ok {
		t.Errorf("a real run's refusal carries an exit code: %v", err)
	}
	if want := tagLines("[error]", offLines) + refusal(2, fx.base); !strings.HasSuffix(stderrOf(fx.e), want) {
		t.Errorf("stderr:\n%s\nwant it to end with:\n%s", stderrOf(fx.e), want)
	}
	if out := stdoutOf(fx.e); out != "" {
		t.Errorf("stdout = %q, want empty", out)
	}
	assertNothingRendered(t, fx.g, fullCheck)
}

// A refusal of a dry run is the dry run's error code 2: never 0
// ("unchanged") and never the 1 of "differs".
func TestSubmodulesOffStopADryRunWithItsErrorCode(t *testing.T) {
	for _, noDiff := range []bool{false, true} {
		t.Run(fmt.Sprintf("no-diff=%v", noDiff), func(t *testing.T) {
			fx := submoduleEngine(t, "KubeOne")
			fx.e.Options.DryRun, fx.e.Options.NoDiff = true, noDiff
			err := fx.e.Apply(t.Context(), "test.lok8s.dev", fx.spec, fx.kc)
			xe, ok := errors.AsType[*driver.ExitError](err)
			if !ok || xe.Code != 2 || errors.Is(err, ErrDryRunDiffers) || driver.ExitCode(err) != 2 {
				t.Fatalf("err = %v (rc %d), want the dry run's error rc 2", err, driver.ExitCode(err))
			}
			if want := tagLines("[error]", offLines) + refusal(2, fx.base); !strings.HasSuffix(stderrOf(fx.e), want) {
				t.Errorf("stderr:\n%s\nwant it to end with:\n%s", stderrOf(fx.e), want)
			}
			if out := stdoutOf(fx.e); strings.Contains(out, "bootstrap dry-run:") {
				t.Errorf("a refused dry run reported entries:\n%s", out)
			}
			assertNothingRendered(t, fx.g, fullCheck)
		})
	}
}

// A git that fails stops the run in the same way: it cannot show that the
// submodules are at their pins. The line names the checkout where git
// failed and the first line of the stderr of git.
func TestAFailedGitStopsTheRunUnlessItMayRenderAsOnDisk(t *testing.T) {
	gitErr := "fatal: bad config line 1 in file .git/config\nmore\n"
	why := func(base string) string {
		return "git exited 128 in '" + base + "': fatal: bad config line 1 in file .git/config"
	}
	for _, tc := range []struct {
		name   string
		dryRun bool
		rc     int
	}{{"a real run", false, 1}, {"a dry run", true, 2}} {
		t.Run(tc.name, func(t *testing.T) {
			fx := submoduleEngine(t, "KubeOne")
			fx.g.err, fx.g.stderr = &rcError{128}, gitErr
			fx.e.Options.DryRun = tc.dryRun
			err := fx.e.Apply(t.Context(), "test.lok8s.dev", fx.spec, fx.kc)
			if err == nil || errors.Is(err, ErrDryRunDiffers) || driver.ExitCode(err) != tc.rc {
				t.Fatalf("err = %v (rc %d), want rc %d", err, driver.ExitCode(err), tc.rc)
			}
			stopText := "[error] bootstrap: lo cannot check the submodules (" + why(fx.base) + "), so it stops before the render. To render them as they are on disk, pass --allow-unpinned-submodules\n"
			if !strings.HasSuffix(stderrOf(fx.e), stopText) || strings.Contains(stderrOf(fx.e), "submodule lib") {
				t.Errorf("stderr:\n%s\nwant it to end with:\n%s(and no line from the output of a failed git)", stderrOf(fx.e), stopText)
			}
			assertNothingRendered(t, fx.g, 1)
		})
	}
	for _, tc := range []struct {
		name, kind string
		allow      bool
	}{
		{"a kind cluster warns and renders", "Lo", false},
		{"the flag on a cluster that is not a kind cluster warns and renders", "KubeOne", true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			fx := submoduleEngine(t, tc.kind)
			fx.g.err, fx.g.stderr = &rcError{128}, gitErr
			fx.e.Options.AllowUnpinnedSubmodules = tc.allow
			if err := fx.e.Apply(t.Context(), "test.lok8s.dev", fx.spec, fx.kc); err != nil {
				t.Fatalf("Apply: %v", err)
			}
			warnText := "[warn] bootstrap: lo cannot check the submodules (" + why(fx.base) + ")\n"
			if !strings.Contains(stderrOf(fx.e), warnText) || strings.Contains(stderrOf(fx.e), "[error]") {
				t.Errorf("stderr:\n%s\nwant the line %q and no [error]", stderrOf(fx.e), warnText)
			}
			if len(fx.g.buildDirs) != 1 {
				t.Errorf("render dirs = %v, want one", fx.g.buildDirs)
			}
		})
	}
}

// A checkout whose git is not found stops the run, also with no
// .gitmodules file: the index, not .gitmodules, lists the gitlinks.
func TestAGitThatIsNotFoundStopsTheRunAlsoWithNoGitmodulesFile(t *testing.T) {
	fx := submoduleEngine(t, "KubeOne")
	if err := os.Remove(filepath.Join(fx.base, ".gitmodules")); err != nil {
		t.Fatal(err)
	}
	fx.g.err = &rcError{127}
	err := fx.e.Apply(t.Context(), "test.lok8s.dev", fx.spec, fx.kc)
	if err == nil || driver.ExitCode(err) != 1 {
		t.Fatalf("err = %v (rc %d), want rc 1", err, driver.ExitCode(err))
	}
	want := "[error] bootstrap: lo cannot check the submodules (git exited 127 in '" + fx.base + "'), so it stops before the render. To render them as they are on disk, pass --allow-unpinned-submodules\n"
	if !strings.HasSuffix(stderrOf(fx.e), want) {
		t.Errorf("stderr:\n%s\nwant it to end with:\n%s", stderrOf(fx.e), want)
	}
	assertNothingRendered(t, fx.g, 1)
}

// --allow-unpinned-submodules and a kind cluster turn each line into a
// [warn] line, and the run goes on.
func TestSubmodulesOffOnlyWarnWithTheFlagOrOnAKindCluster(t *testing.T) {
	for _, tc := range []struct {
		name, kind string
		allow      bool
		why        string
	}{
		{"the flag", "KubeOne", true, "--allow-unpinned-submodules"},
		{"a kind cluster", "Lo", false, "a kind cluster"},
		{"a kind cluster with the flag", "Lo", true, "a kind cluster"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			fx := submoduleEngine(t, tc.kind)
			fx.e.Options.AllowUnpinnedSubmodules = tc.allow
			if err := fx.e.Apply(t.Context(), "test.lok8s.dev", fx.spec, fx.kc); err != nil {
				t.Fatalf("Apply: %v", err)
			}
			want := tagLines("[warn]", offLines) + "[warn] bootstrap: lo renders these submodules as they are on disk (" + tc.why + ")\n"
			if !strings.Contains(stderrOf(fx.e), want) || strings.Contains(stderrOf(fx.e), "[error]") {
				t.Errorf("stderr:\n%s\nwant:\n%s(and no [error])", stderrOf(fx.e), want)
			}
			if len(fx.g.buildDirs) != 1 || gitCalls(fx.g) != fullCheck {
				t.Errorf("want one render and one check, got:\n%s", fx.g.log())
			}
		})
	}
	t.Run("a dry run with the flag", func(t *testing.T) {
		fx := submoduleEngine(t, "KubeOne")
		fx.e.Options.DryRun, fx.e.Options.AllowUnpinnedSubmodules = true, true
		diffAnswers(t, fx.g.fakeRunner, 0)
		if err := fx.e.Apply(t.Context(), "test.lok8s.dev", fx.spec, fx.kc); err != nil {
			t.Fatalf("Apply: %v", err)
		}
		if out := stdoutOf(fx.e); !strings.Contains(out, "bootstrap dry-run: testcni: unchanged\n") {
			t.Errorf("stdout:\n%s\nwant the entry diffed", out)
		}
		if !strings.Contains(stderrOf(fx.e), "[warn] bootstrap: lo renders these submodules as they are on disk (--allow-unpinned-submodules)\n") {
			t.Errorf("stderr:\n%s", stderrOf(fx.e))
		}
	})
}

func TestSubmodulesAtTheirPinsGiveNoLine(t *testing.T) {
	fx := submoduleEngine(t, "KubeOne")
	fx.g.repos = pinnedRepos(fx.base)
	if err := fx.e.Apply(t.Context(), "test.lok8s.dev", fx.spec, fx.kc); err != nil {
		t.Fatalf("Apply: %v", err)
	}
	if strings.Contains(stderrOf(fx.e), "submodule") {
		t.Errorf("stderr names the submodules:\n%s", stderrOf(fx.e))
	}
	if !strings.HasPrefix(fx.g.log(), "git ") || gitCalls(fx.g) != fullCheck || len(fx.g.buildDirs) != 1 {
		t.Errorf("want the check first, then one render:\n%s", fx.g.log())
	}
}

// The check does not ask which submodules the entries read: a render can
// read any file of the checkout. An off submodule stops the run also when
// no entry names a path in it.
func TestEverySubmoduleCountsAlsoOneThatNoEntryNames(t *testing.T) {
	fx := submoduleEngine(t, "KubeOne", "other")
	err := fx.e.Apply(t.Context(), "test.lok8s.dev", fx.spec, fx.kc)
	if err == nil || driver.ExitCode(err) != 1 {
		t.Fatalf("err = %v (rc %d), want rc 1", err, driver.ExitCode(err))
	}
	if want := tagLines("[error]", offLines) + refusal(2, fx.base); !strings.HasSuffix(stderrOf(fx.e), want) {
		t.Errorf("stderr:\n%s\nwant it to end with:\n%s", stderrOf(fx.e), want)
	}
	assertNothingRendered(t, fx.g, fullCheck)
}

// The folder of the domain can be in another checkout: PATH_CLUSTERS points
// there, for example in a run from a worktree of the project. The render
// reads that folder, so the check reads that checkout too. Its submodule
// that is off stops the run, also when the checkout of the project is at
// its pins: the line gives the path from the project directory, and the
// command gives the top of that checkout.
func TestTheCheckReadsTheCheckoutOfTheFolderOfTheDomain(t *testing.T) {
	for _, step := range []string{"Preflight", "Apply"} {
		t.Run(step, func(t *testing.T) {
			fx := submoduleEngine(t, "KubeOne")
			fx.g.repos = pinnedRepos(fx.base)
			other, err := filepath.EvalSymlinks(t.TempDir())
			if err != nil {
				t.Fatal(err)
			}
			if err := os.Mkdir(filepath.Join(other, ".git"), 0o755); err != nil {
				t.Fatal(err)
			}
			lib := filepath.Join(other, "vendor", "lib")
			testutil.WriteFile(t, filepath.Join(lib, ".git"), "gitdir: x\n")
			fx.g.repos[other] = stubRepo{ls: []string{gitlink("vendor/lib")}}
			fx.g.repos[lib] = stubRepo{head: strings.Repeat("b", 40)}
			raw, err := os.ReadFile(fx.spec)
			if err != nil {
				t.Fatal(err)
			}
			fx.e.Paths.Clusters = filepath.Join(other, "clusters")
			spec := filepath.Join(fx.e.Paths.Clusters, "test.lok8s.dev", "cluster.lok8s.yaml")
			testutil.WriteFile(t, spec, string(raw))
			if step == "Preflight" {
				err = fx.e.Preflight(t.Context(), "test.lok8s.dev", spec)
			} else {
				err = fx.e.Apply(t.Context(), "test.lok8s.dev", spec, fx.kc)
			}
			if err == nil || driver.ExitCode(err) != 1 {
				t.Fatalf("%s = %v (rc %d), want the refusal (rc 1)", step, err, driver.ExitCode(err))
			}
			rel, err := filepath.Rel(fx.base, lib)
			if err != nil {
				t.Fatal(err)
			}
			if want := "[error] bootstrap: submodule " + rel + ": not at the pinned commit\n" + refusal(1, other); !strings.HasSuffix(stderrOf(fx.e), want) {
				t.Errorf("stderr:\n%s\nwant it to end with:\n%s", stderrOf(fx.e), want)
			}
			// The check of the project, then one call that asks for the
			// checkout that holds the other checkout, two calls in the other
			// checkout and five in vendor/lib.
			assertNothingRendered(t, fx.g, fullCheck+1+2+5)
		})
	}
}

// A ../ entry can name a folder in another checkout. The render reads that
// folder, so the check reads that checkout too.
func TestTheCheckReadsTheCheckoutOfTheFolderOfAnEntry(t *testing.T) {
	for _, step := range []string{"Preflight", "Apply"} {
		t.Run(step, func(t *testing.T) {
			other, err := filepath.EvalSymlinks(t.TempDir())
			if err != nil {
				t.Fatal(err)
			}
			if err := os.Mkdir(filepath.Join(other, ".git"), 0o755); err != nil {
				t.Fatal(err)
			}
			lib := filepath.Join(other, "vendor", "lib")
			testutil.WriteFile(t, filepath.Join(lib, ".git"), "gitdir: x\n")
			testutil.WriteFile(t, filepath.Join(other, "app", "kustomization.yaml"), "resources: []\n")
			fx := submoduleEngine(t, "KubeOne")
			entry, err := filepath.Rel(filepath.Join(fx.e.Paths.Clusters, "test.lok8s.dev"), filepath.Join(other, "app"))
			if err != nil || !strings.HasPrefix(entry, "../") {
				t.Fatalf("the entry %q (%v) is not a ../ path", entry, err)
			}
			raw, err := os.ReadFile(fx.spec)
			if err != nil {
				t.Fatal(err)
			}
			spec := strings.Replace(string(raw), "    - testcni\n", "    - "+entry+"\n", 1)
			if spec == string(raw) {
				t.Fatalf("the spec has no testcni entry:\n%s", raw)
			}
			testutil.WriteFile(t, fx.spec, spec)
			fx.g.repos = pinnedRepos(fx.base)
			fx.g.repos[other] = stubRepo{ls: []string{gitlink("vendor/lib")}}
			fx.g.repos[lib] = stubRepo{head: strings.Repeat("b", 40)}
			if step == "Preflight" {
				err = fx.e.Preflight(t.Context(), "test.lok8s.dev", fx.spec)
			} else {
				err = fx.e.Apply(t.Context(), "test.lok8s.dev", fx.spec, fx.kc)
			}
			if err == nil || driver.ExitCode(err) != 1 {
				t.Fatalf("%s = %v (rc %d), want the refusal (rc 1)", step, err, driver.ExitCode(err))
			}
			rel, err := filepath.Rel(fx.base, lib)
			if err != nil {
				t.Fatal(err)
			}
			if want := "[error] bootstrap: submodule " + rel + ": not at the pinned commit\n" + refusal(1, other); !strings.HasSuffix(stderrOf(fx.e), want) {
				t.Errorf("stderr:\n%s\nwant it to end with:\n%s", stderrOf(fx.e), want)
			}
			assertNothingRendered(t, fx.g, fullCheck+1+2+5)
		})
	}
}

// otherCheckout makes a checkout outside the project with an initialised
// submodule, vendor/lib, that is not at its pinned commit, and gives g the
// state of both. It returns the physical path of the checkout.
func otherCheckout(t *testing.T, g *gitStub) string {
	t.Helper()
	other, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(other, ".git"), 0o755); err != nil {
		t.Fatal(err)
	}
	lib := filepath.Join(other, "vendor", "lib")
	testutil.WriteFile(t, filepath.Join(lib, ".git"), "gitdir: x\n")
	g.repos[other] = stubRepo{ls: []string{gitlink("vendor/lib")}}
	g.repos[lib] = stubRepo{head: strings.Repeat("b", 40), super: other}
	return other
}

// libOff is the end of the stderr of a refusal for the submodule vendor/lib
// of the checkout other (otherCheckout), for the project base.
func libOff(t *testing.T, base, other string) string {
	t.Helper()
	rel, err := filepath.Rel(base, filepath.Join(other, "vendor", "lib"))
	if err != nil {
		t.Fatal(err)
	}
	return "[error] bootstrap: submodule " + rel + ": not at the pinned commit\n" + refusal(1, other)
}

// A framework addon is in no checkout only when lo serves it from its
// temporary copy of the files of the binary: lo asks where it found the
// addon, not where the folder is. A copy of the project is checked, also
// when PATH_LOK8S is the project directory and the copy is a link into
// another checkout. The temporary copy is not checked, also when TMPDIR is
// in another checkout.
func TestTheCheckSkipsOnlyTheTemporaryCopyOfAFrameworkAddon(t *testing.T) {
	t.Run("a copy of the project that links into another checkout", func(t *testing.T) {
		fx := submoduleEngine(t, "KubeOne", "cilium")
		fx.g.repos = pinnedRepos(fx.base)
		other := otherCheckout(t, fx.g)
		testutil.WriteFile(t, filepath.Join(other, "addons", "cilium", "kustomization.yaml"), "resources: []\n")
		fx.e.Paths.Lok8s = fx.base
		if err := os.MkdirAll(filepath.Join(fx.base, "addons"), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(filepath.Join(other, "addons", "cilium"), filepath.Join(fx.base, "addons", "cilium")); err != nil {
			t.Fatal(err)
		}
		err := fx.e.Preflight(t.Context(), "test.lok8s.dev", fx.spec)
		if err == nil || driver.ExitCode(err) != 1 {
			t.Fatalf("Preflight = %v (rc %d), want the refusal (rc 1)", err, driver.ExitCode(err))
		}
		if want := libOff(t, fx.base, other); !strings.HasSuffix(stderrOf(fx.e), want) {
			t.Errorf("stderr:\n%s\nwant it to end with:\n%s", stderrOf(fx.e), want)
		}
		assertNothingRendered(t, fx.g, fullCheck+1+2+5)
	})
	t.Run("the temporary copy of the binary", func(t *testing.T) {
		fx := submoduleEngine(t, "KubeOne", "cilium")
		fx.g.repos = pinnedRepos(fx.base)
		other := otherCheckout(t, fx.g)
		fx.e.Paths.Lok8s = filepath.Join(other, "lok8s")
		tmp := filepath.Join(other, "tmp")
		if err := os.MkdirAll(tmp, 0o755); err != nil {
			t.Fatal(err)
		}
		t.Setenv("TMPDIR", tmp)
		assets.Cleanup()
		t.Cleanup(assets.Cleanup)
		if err := fx.e.Preflight(t.Context(), "test.lok8s.dev", fx.spec); err != nil {
			t.Fatalf("Preflight: %v\n%s", err, stderrOf(fx.e))
		}
		if strings.Contains(stderrOf(fx.e), "submodule") {
			t.Errorf("stderr names a submodule:\n%s", stderrOf(fx.e))
		}
		assertNothingRendered(t, fx.g, fullCheck)
		dir, origin, err := assets.Peek(fx.e.Paths, "addons/cilium")
		if err != nil || origin != assets.OriginEmbedded || !strings.HasPrefix(dir, tmp+"/") {
			t.Errorf("the addon is at %s (%s, %v), want the temporary copy in %s", dir, origin, err, tmp)
		}
	})
}

// With LoadRestrictionsRootOnly a kustomization loads its files from inside
// its own root, but a folder that it names in resources is a root of its
// own, anywhere. The check walks the kustomizations of each entry and reads
// the checkout of each folder that they reach, and of each value file of
// the entry: here a submodule of another checkout that is not at its pinned
// commit. The same references inside the checkout of the project pass.
func TestTheCheckReadsTheCheckoutOfEachPathThatAnEntryReads(t *testing.T) {
	// target writes the entry ./targets/app with a kustomization that names
	// the folder dir in resources.
	target := func(t *testing.T, fx submoduleFixture, dir string) string {
		t.Helper()
		app := filepath.Join(fx.base, "clusters", "test.lok8s.dev", "targets", "app")
		rel, err := filepath.Rel(app, dir)
		if err != nil {
			t.Fatal(err)
		}
		testutil.WriteFile(t, filepath.Join(app, "kustomization.yaml"), "resources:\n  - "+rel+"\n")
		return "./targets/app"
	}
	valueFiles := func(file string) string { return `testcni: {valueFiles: ["` + file + `"]}` }
	t.Run("a folder in resources", func(t *testing.T) {
		fx := submoduleEngine(t, "KubeOne")
		fx.g.repos = pinnedRepos(fx.base)
		other := otherCheckout(t, fx.g)
		testutil.WriteFile(t, fx.spec, strings.Replace(mustRead(t, fx.spec), "    - testcni\n", "    - "+target(t, fx, filepath.Join(other, "vendor", "lib"))+"\n", 1))
		err := fx.e.Preflight(t.Context(), "test.lok8s.dev", fx.spec)
		if err == nil || driver.ExitCode(err) != 1 {
			t.Fatalf("Preflight = %v (rc %d), want the refusal (rc 1)", err, driver.ExitCode(err))
		}
		if want := libOff(t, fx.base, other); !strings.HasSuffix(stderrOf(fx.e), want) {
			t.Errorf("stderr:\n%s\nwant it to end with:\n%s", stderrOf(fx.e), want)
		}
		// Two calls on the way up from vendor/lib, two in the other
		// checkout and five in vendor/lib.
		assertNothingRendered(t, fx.g, fullCheck+2+2+5)
	})
	t.Run("an absolute value file", func(t *testing.T) {
		fx := submoduleEngine(t, "KubeOne")
		fx.g.repos = pinnedRepos(fx.base)
		other := otherCheckout(t, fx.g)
		file := filepath.Join(other, "vendor", "lib", "values.yaml")
		testutil.WriteFile(t, file, "a: 1\n")
		testutil.WriteFile(t, fx.spec, strings.Replace(mustRead(t, fx.spec), "    - testcni\n", "    - "+valueFiles(file)+"\n", 1))
		err := fx.e.Preflight(t.Context(), "test.lok8s.dev", fx.spec)
		if err == nil || driver.ExitCode(err) != 1 {
			t.Fatalf("Preflight = %v (rc %d), want the refusal (rc 1)\n%s", err, driver.ExitCode(err), stderrOf(fx.e))
		}
		if want := libOff(t, fx.base, other); !strings.HasSuffix(stderrOf(fx.e), want) {
			t.Errorf("stderr:\n%s\nwant it to end with:\n%s", stderrOf(fx.e), want)
		}
		assertNothingRendered(t, fx.g, fullCheck+2+2+5)
	})
	t.Run("the same references in the checkout of the project", func(t *testing.T) {
		fx := submoduleEngine(t, "KubeOne")
		fx.g.repos = pinnedRepos(fx.base)
		lib := filepath.Join(fx.base, "vendor", "lib")
		testutil.WriteFile(t, filepath.Join(lib, ".git"), "gitdir: x\n")
		file := filepath.Join(lib, "values.yaml")
		testutil.WriteFile(t, file, "a: 1\n")
		r := fx.g.repos[fx.base]
		r.ls = append(r.ls, gitlink("vendor/lib"))
		fx.g.repos[fx.base] = r
		fx.g.repos[lib] = stubRepo{super: fx.base}
		testutil.WriteFile(t, fx.spec, strings.Replace(mustRead(t, fx.spec), "    - testcni\n", "    - "+target(t, fx, lib)+"\n    - "+valueFiles(file)+"\n", 1))
		if err := fx.e.Preflight(t.Context(), "test.lok8s.dev", fx.spec); err != nil {
			t.Fatalf("Preflight: %v\n%s", err, stderrOf(fx.e))
		}
		if stderrOf(fx.e) != "" {
			t.Errorf("stderr:\n%s\nwant no line", stderrOf(fx.e))
		}
		// One call on the way up from vendor/lib, which stops at the
		// project, then the project with three submodules.
		assertNothingRendered(t, fx.g, 1+fullCheck+5)
	})
	t.Run("a kustomization that the walk cannot parse", func(t *testing.T) {
		for _, tc := range []struct {
			name  string
			allow bool
		}{{"stops the run", false}, {"warns with the flag", true}} {
			t.Run(tc.name, func(t *testing.T) {
				fx := submoduleEngine(t, "KubeOne")
				fx.g.repos = pinnedRepos(fx.base)
				fx.e.Options.AllowUnpinnedSubmodules = tc.allow
				file := filepath.Join(fx.base, "clusters", "test.lok8s.dev", "targets", "app", "kustomization.yaml")
				testutil.WriteFile(t, file, "resources:\n  a: b\n")
				testutil.WriteFile(t, fx.spec, strings.Replace(mustRead(t, fx.spec), "    - testcni\n", "    - ./targets/app\n", 1))
				err := fx.e.Preflight(t.Context(), "test.lok8s.dev", fx.spec)
				why := "the entry './targets/app' reads '" + file + "', and lo cannot parse its field resources"
				want := "[error] bootstrap: lo cannot check the submodules (" + why + "), so it stops before the render. To render them as they are on disk, pass --allow-unpinned-submodules\n"
				if tc.allow {
					want = "[warn] bootstrap: lo cannot check the submodules (" + why + ")\n"
					if err != nil {
						t.Fatalf("Preflight: %v", err)
					}
				} else if err == nil || driver.ExitCode(err) != 1 {
					t.Fatalf("Preflight = %v (rc %d), want the refusal (rc 1)", err, driver.ExitCode(err))
				}
				if stderrOf(fx.e) != want {
					t.Errorf("stderr:\n%s\nwant:\n%s", stderrOf(fx.e), want)
				}
				assertNothingRendered(t, fx.g, 0)
			})
		}
	})
}

// A ../ entry has two readers. kustomize cleans the path lexically first,
// then resolves its links: with the folder of the domain a link into
// another directory, the entry ../app is the app folder next to the link.
// The bash render opens the folder as the system does: the app folder next
// to the target of the link (here in q). The check takes both. The app
// checkout next to the link has a submodule that is off, so the check
// stops; q, the checkout of the target, is read too.
func TestAnEntryUpFromALinkedDomainFolderIsTheFolderNextToTheLink(t *testing.T) {
	fx := submoduleEngine(t, "KubeOne")
	fx.g.repos = pinnedRepos(fx.base)
	q, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(q, ".git"), 0o755); err != nil {
		t.Fatal(err)
	}
	fx.g.repos[q] = stubRepo{}
	testutil.WriteFile(t, filepath.Join(q, "domains", "app", "kustomization.yaml"), "resources: []\n")
	spec := strings.Replace(mustRead(t, fx.spec), "    - testcni\n", "    - ../app\n", 1)
	testutil.WriteFile(t, filepath.Join(q, "domains", "test.lok8s.dev", "cluster.lok8s.yaml"), spec)
	domain := filepath.Join(fx.e.Paths.Clusters, "test.lok8s.dev")
	if err := os.RemoveAll(domain); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(q, "domains", "test.lok8s.dev"), domain); err != nil {
		t.Fatal(err)
	}
	appTop := filepath.Join(fx.base, "clusters", "app")
	if err := os.MkdirAll(filepath.Join(appTop, ".git"), 0o755); err != nil {
		t.Fatal(err)
	}
	testutil.WriteFile(t, filepath.Join(appTop, "kustomization.yaml"), "resources: []\n")
	testutil.WriteFile(t, filepath.Join(appTop, "vendor", "lib", ".git"), "gitdir: x\n")
	fx.g.repos[appTop] = stubRepo{ls: []string{gitlink("vendor/lib")}}
	fx.g.repos[filepath.Join(appTop, "vendor", "lib")] = stubRepo{head: strings.Repeat("b", 40), super: appTop}
	err = fx.e.Preflight(t.Context(), "test.lok8s.dev", fx.spec)
	if err == nil || driver.ExitCode(err) != 1 {
		t.Fatalf("Preflight = %v (rc %d), want the refusal (rc 1)\n%s", err, driver.ExitCode(err), stderrOf(fx.e))
	}
	if want := "[error] bootstrap: submodule clusters/app/vendor/lib: not at the pinned commit\n" + refusal(1, appTop); !strings.HasSuffix(stderrOf(fx.e), want) {
		t.Errorf("stderr:\n%s\nwant it to end with:\n%s", stderrOf(fx.e), want)
	}
	// The project; one call on the way up from q, one from the app
	// checkout and two from its submodule vendor/lib (the walk of the entry
	// folder finds it); two calls in q; two in the app checkout and five in
	// its submodule.
	assertNothingRendered(t, fx.g, fullCheck+1+1+2+2+2+5)
}

// mustRead returns the text of file.
func mustRead(t *testing.T, file string) string {
	t.Helper()
	raw, err := os.ReadFile(file)
	if err != nil {
		t.Fatal(err)
	}
	return string(raw)
}

// realGitEnv makes the real git of a test independent of the host: an
// empty global configuration, no system configuration, a fixed author, and
// none of the variables that point git at another repository or add git
// configuration. Without git the test is skipped, but not in CI (CI is
// set): there a skip would hide that the test did not run.
func realGitEnv(t *testing.T) {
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
	for _, k := range []string{"GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY",
		"GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_NAMESPACE", "GIT_CONFIG_COUNT", "GIT_CONFIG_PARAMETERS", "GIT_CEILING_DIRECTORIES"} {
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
}

// runGit runs the real git in dir.
func runGit(t *testing.T, dir string, args ...string) {
	t.Helper()
	cmd := exec.Command("git", args...)
	cmd.Dir = dir
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("git %s: %v\n%s", strings.Join(args, " "), err, out)
	}
}

// gitRepo makes a git repository at dir with one commit of files (a path
// and its text each).
func gitRepo(t *testing.T, dir string, files map[string]string) {
	t.Helper()
	for name, text := range files {
		testutil.WriteFile(t, filepath.Join(dir, name), text)
	}
	runGit(t, dir, "init", "-q", "-b", "main")
	runGit(t, dir, "add", ".")
	runGit(t, dir, "commit", "-q", "-m", "init")
}

// A path that the run reads can be in an initialised submodule of another
// checkout: the folder of an entry, an addon under PATH_LOK8S, or the folder
// of the domain through a link. The pin of that submodule is in the
// checkout that holds it, so a submodule that is not at its pinned commit
// stops the run. The test runs the real git.
func TestThePreflightReadsTheCheckoutThatHoldsASubmoduleWithTheRealGit(t *testing.T) {
	const spec = "apiVersion: cluster.lok8s.dev/v1beta1\nkind: KubeOne\nmetadata:\n  name: e2e-test\nspec:\n  provider:\n    name: hetzner\n  bootstrap:\n    - %s\n"
	for _, tc := range []struct {
		name  string
		setup func(t *testing.T, p *config.Paths, lib string)
	}{
		{"the folder of an entry", func(t *testing.T, p *config.Paths, lib string) {
			domain := filepath.Join(p.Clusters, "test.lok8s.dev")
			entry, err := filepath.Rel(domain, filepath.Join(lib, "app"))
			if err != nil {
				t.Fatal(err)
			}
			testutil.WriteFile(t, filepath.Join(domain, "cluster.lok8s.yaml"), fmt.Sprintf(spec, entry))
		}},
		{"an addon under PATH_LOK8S", func(t *testing.T, p *config.Paths, lib string) {
			p.Lok8s = filepath.Join(lib, "lok8s")
			testutil.WriteFile(t, filepath.Join(p.Clusters, "test.lok8s.dev", "cluster.lok8s.yaml"), fmt.Sprintf(spec, "myaddon"))
		}},
		{"the folder of the domain", func(t *testing.T, p *config.Paths, lib string) {
			testutil.WriteFile(t, filepath.Join(p.Lok8s, "addons", "myaddon", "kustomization.yaml"), "resources: []\n")
			domain := filepath.Join(p.Clusters, "test.lok8s.dev")
			if err := os.RemoveAll(domain); err != nil {
				t.Fatal(err)
			}
			if err := os.Symlink(filepath.Join(lib, "domains", "test.lok8s.dev"), domain); err != nil {
				t.Fatal(err)
			}
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			realGitEnv(t)
			e, _, _, _, p := testEngine(t)
			base, err := filepath.EvalSymlinks(p.Base)
			if err != nil {
				t.Fatal(err)
			}
			gitRepo(t, base, map[string]string{"README.md": "project\n"})
			root, err := filepath.EvalSymlinks(t.TempDir())
			if err != nil {
				t.Fatal(err)
			}
			src := filepath.Join(root, "src")
			gitRepo(t, src, map[string]string{
				"app/kustomization.yaml":                    "resources: []\n",
				"lok8s/addons/myaddon/kustomization.yaml":   "resources: []\n",
				"domains/test.lok8s.dev/cluster.lok8s.yaml": fmt.Sprintf(spec, "myaddon"),
			})
			other := filepath.Join(root, "other")
			gitRepo(t, other, map[string]string{"README.md": "other\n"})
			runGit(t, other, "-c", "protocol.file.allow=always", "submodule", "add", "-q", src, "lib")
			runGit(t, other, "commit", "-q", "-m", "lib")
			lib := filepath.Join(other, "lib")
			tc.setup(t, p, lib)
			testutil.WriteFile(t, filepath.Join(lib, "next.yaml"), "next\n")
			runGit(t, lib, "add", "next.yaml")
			runGit(t, lib, "commit", "-q", "-m", "next")
			e.Runner = execx.NewRunner(&config.Paths{Base: base, Bin: filepath.Join(t.TempDir(), "bin")})
			err = e.Preflight(t.Context(), "test.lok8s.dev", filepath.Join(p.Clusters, "test.lok8s.dev", "cluster.lok8s.yaml"))
			if err == nil || driver.ExitCode(err) != 1 {
				t.Fatalf("Preflight = %v (rc %d), want the refusal (rc 1)\n%s", err, driver.ExitCode(err), stderrOf(e))
			}
			rel, err := filepath.Rel(base, lib)
			if err != nil {
				t.Fatal(err)
			}
			if want := "[error] bootstrap: submodule " + rel + ": not at the pinned commit\n" + refusal(1, other); !strings.HasSuffix(stderrOf(e), want) {
				t.Errorf("stderr:\n%s\nwant it to end with:\n%s", stderrOf(e), want)
			}
		})
	}
}

// A project with no .git entry has no pins: git does not run, and a
// cluster that is not a kind cluster gets one [warn] line, also after a
// Preflight. A kind cluster gets no line. The test needs a temp directory
// outside a git checkout. In CI (CI is set) a temp directory inside one
// fails the test: there a skip would hide that it did not run.
func TestAProjectOutsideAGitCheckoutRunsNoGitAndWarnsOnce(t *testing.T) {
	for _, tc := range []struct {
		kind, want string
	}{{"KubeOne", noPins}, {"Lo", ""}} {
		t.Run(tc.kind, func(t *testing.T) {
			e, f, _, _, p := testEngine(t)
			for d := p.Base; ; d = filepath.Dir(d) {
				if _, err := os.Lstat(filepath.Join(d, ".git")); err == nil {
					if os.Getenv("CI") != "" {
						t.Fatalf("the temp directory is inside a git checkout (%s), and CI must run this test", d)
					}
					t.Skipf("the temp directory is inside a git checkout (%s)", d)
				}
				if filepath.Dir(d) == d {
					break
				}
			}
			t.Setenv("LOK8S_BOOTSTRAP_ONLY", "1")
			writeStackAddon(t, p)
			spec := filepath.Join(p.Clusters, "test.lok8s.dev", "cluster.lok8s.yaml")
			testutil.WriteFile(t, spec, "apiVersion: cluster.lok8s.dev/v1beta1\nkind: "+tc.kind+"\nmetadata:\n  name: e2e-test\nspec:\n  provider:\n    name: hetzner\n  bootstrap:\n    - testcni\n")
			if err := e.Preflight(t.Context(), "test.lok8s.dev", spec); err != nil {
				t.Fatalf("Preflight: %v", err)
			}
			if err := e.Apply(t.Context(), "test.lok8s.dev", spec, writeKubeconfig(t, p)); err != nil {
				t.Fatalf("Apply: %v", err)
			}
			if strings.Contains(f.log(), "git ") {
				t.Errorf("a project outside a checkout ran git:\n%s", f.log())
			}
			got := stderrOf(e)
			if strings.Count(got, "submodule") != strings.Count(tc.want, "submodule") || (tc.want != "" && strings.Count(got, tc.want) != 1) {
				t.Errorf("stderr:\n%s\nwant the line %q once", got, tc.want)
			}
		})
	}
}

func TestACancelledCheckReturnsTheCancelAndNoLine(t *testing.T) {
	fx := submoduleEngine(t, "KubeOne")
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	var stderr bytes.Buffer
	if _, err := fx.e.checkSubmodules(ctx, &stderr, "kubeone", "test.lok8s.dev", nil, nil); !errors.Is(err, context.Canceled) {
		t.Errorf("err = %v, want context.Canceled", err)
	}
	if stderr.Len() != 0 || stderrOf(fx.e) != "" {
		t.Errorf("a cancelled check printed lines: %q %q", stderr.String(), stderrOf(fx.e))
	}
}

// --only narrows the entries, not the check: every submodule counts. A
// --only value that names no entry is a planning error: the Preflight stops
// with the error of the apply, and runs no git.
func TestPreflightChecksEverySubmoduleWhateverOnlySelects(t *testing.T) {
	// off is the stderr of a refusal for the two submodules of the fixture.
	const off = "off"
	for _, tc := range []struct {
		name   string
		only   []string
		pinned bool
		calls  int
		stderr string
	}{
		{"one entry, submodules off", []string{"other"}, false, fullCheck, off},
		{"both entries, submodules off", []string{"other", "testcni"}, false, fullCheck, off},
		{"one entry, submodules at their pins", []string{"other"}, true, fullCheck, ""},
		{"a name of no entry", []string{"nosuch"}, false, 0, "[error] bootstrap: --only: unknown entry 'nosuch' (valid: testcni, other)\n"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			fx := submoduleEngine(t, "KubeOne", "testcni", "other")
			if tc.pinned {
				fx.g.repos = pinnedRepos(fx.base)
			}
			if tc.stderr == off {
				tc.stderr = tagLines("[error]", offLines) + refusal(2, fx.base)
			}
			fx.e.Options.Only = tc.only
			err := fx.e.Preflight(t.Context(), "test.lok8s.dev", fx.spec)
			if refuses := tc.stderr != ""; refuses != (err != nil) {
				t.Fatalf("Preflight = %v, want a refusal: %v", err, refuses)
			}
			if err != nil && driver.ExitCode(err) != 1 {
				t.Errorf("rc = %d, want 1", driver.ExitCode(err))
			}
			if !strings.HasSuffix(stderrOf(fx.e), tc.stderr) || (tc.stderr == "") != (stderrOf(fx.e) == "") {
				t.Errorf("stderr:\n%s\nwant it to end with:\n%s", stderrOf(fx.e), tc.stderr)
			}
			if (fx.e.submodulesSeen != nil) != (err == nil) {
				t.Errorf("submodulesSeen = %v after Preflight = %v", fx.e.submodulesSeen, err)
			}
			if gitCalls(fx.g) != tc.calls || len(fx.g.buildDirs) != 0 {
				t.Errorf("want %d git calls and no render, got:\n%s", tc.calls, fx.g.log())
			}
		})
	}
}

// A planning error stops the Preflight before the driver step, also with
// --allow-unpinned-submodules: the submodules are not checked, nothing
// renders, and the driver is not made. The error is printed once, as the
// apply prints it (rc 1, and rc 2 in a dry run). A legacy map on an addon
// that is not there gives the line of a missing addon, and one on the
// folder of a submodule with no chart.yaml (lib) is refused by the parse.
// A form in spec.bootstrap
// that lo does not stack (SpecFormError) is such an error: the entry with
// the anchor parses, so only the check of the forms stops the plan.
func TestAPlanningErrorStopsThePreflightBeforeTheDriver(t *testing.T) {
	for _, tc := range []struct {
		name, entry, line string
	}{
		{"a wait that is not a boolean", "other: {wait: maybe}", "[error] bootstrap: 'other' has a non-boolean wait: 'maybe' (use true or false)\n"},
		{"an addon that is not there", "nosuchaddon", "[error] bootstrap: addon not found: \"nosuchaddon\" (resolved to "},
		{"a legacy map on an addon that is not there", "nosuchaddon: {x: 1}", "[error] bootstrap: addon not found: {\"nosuchaddon\":{\"x\":1}} (resolved to "},
		{"a legacy map on a folder without chart.yaml", "/lib: {x: 1}", "[error] bootstrap: '/lib' sets chart values (the map of the entry) but is not a chart addon (no chart.yaml under "},
		{"a form in spec.bootstrap that lo does not stack", "testcni: {values: &v {a: 1}}", "/cluster.lok8s.yaml holds a YAML anchor or alias, which lo does not stack\n"},
	} {
		for _, mode := range []struct {
			name          string
			dryRun, allow bool
			rc            int
		}{{"a real run", false, false, 1}, {"a dry run", true, false, 2}, {"with the flag", false, true, 1}} {
			t.Run(tc.name+", "+mode.name, func(t *testing.T) {
				t.Setenv("LOK8S_SPEC_CLUSTER_DOMAIN", "")
				fx := submoduleEngine(t, "KubeOne", "testcni", tc.entry)
				fx.e.Options.DryRun, fx.e.Options.AllowUnpinnedSubmodules = mode.dryRun, mode.allow
				made := false
				d := &Dispatcher{Engine: fx.e, Drivers: func(name string) (driver.Factory, bool) {
					return func(*driver.Deps) (driver.Driver, error) {
						made = true
						return &fakeExportingDriver{}, nil
					}, true
				}}
				err := d.Dispatch(t.Context(), "test.lok8s.dev")
				if err == nil || driver.ExitCode(err) != mode.rc {
					t.Fatalf("Dispatch = %v (rc %d), want the planning error (rc %d)", err, driver.ExitCode(err), mode.rc)
				}
				if made || fx.e.submodulesSeen != nil {
					t.Errorf("the driver was made (%v), or the check counts as done (%v)", made, fx.e.submodulesSeen)
				}
				if got := stderrOf(fx.e); strings.Count(got, tc.line) != 1 || strings.Contains(got, "submodule") {
					t.Errorf("stderr:\n%s\nwant the line %q once, and no line of a submodule", got, tc.line)
				}
				assertNothingRendered(t, fx.g, 0)
			})
		}
	}
}

// The hook of `lo provision` and `lo up` stops on a planning error too,
// also on a form in spec.bootstrap that lo does not stack.
func TestAPlanningErrorStopsTheProvisionPreflight(t *testing.T) {
	for _, tc := range []struct {
		name, entry string
		want        func(spec string) string
	}{
		{"a wait that is not a boolean", "other: {wait: maybe}", func(string) string {
			return "[error] bootstrap: 'other' has a non-boolean wait: 'maybe' (use true or false)\n"
		}},
		{"a form in spec.bootstrap that lo does not stack", "testcni: {values: &v {a: 1}}", func(spec string) string {
			return "[error] bootstrap: " + spec + " holds a YAML anchor or alias, which lo does not stack\n"
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			fx := submoduleEngine(t, "KubeOne", "testcni", tc.entry)
			var errBuf bytes.Buffer
			preflight, _ := ProvisionHooks(fx.e.Paths, fx.g, &bytes.Buffer{}, &errBuf, Options{AllowUnpinnedSubmodules: true})
			if err := preflight(t.Context(), "test.lok8s.dev", fx.spec, "kubeone"); err == nil || driver.ExitCode(err) != 1 {
				t.Fatalf("preflight = %v, want the planning error (rc 1)", err)
			}
			if want := tc.want(fx.spec); errBuf.String() != want {
				t.Errorf("stderr = %q, want %q", errBuf.String(), want)
			}
			if gitCalls(fx.g) != 0 {
				t.Errorf("git ran: %s", fx.g.log())
			}
		})
	}
}

// The apply after a Preflight checks the submodules again (the driver step
// between the two can take long), and prints no line again for the state
// that the Preflight found. The state covers the next Apply only.
func TestTheApplyAfterAPreflightChecksAgainAndPrintsNoLineTwice(t *testing.T) {
	fx := submoduleEngine(t, "KubeOne")
	fx.e.Options.AllowUnpinnedSubmodules = true
	if err := fx.e.Preflight(t.Context(), "test.lok8s.dev", fx.spec); err != nil {
		t.Fatalf("Preflight: %v", err)
	}
	if err := fx.e.Apply(t.Context(), "test.lok8s.dev", fx.spec, fx.kc); err != nil {
		t.Fatalf("Apply: %v", err)
	}
	if gitCalls(fx.g) != 2*fullCheck || len(fx.g.buildDirs) != 1 {
		t.Errorf("want two checks and one render, got:\n%s", fx.g.log())
	}
	if n := strings.Count(stderrOf(fx.e), "bootstrap: submodule lib:"); n != 1 {
		t.Errorf("the line of lib is there %d times, want once:\n%s", n, stderrOf(fx.e))
	}
	if err := fx.e.Apply(t.Context(), "test.lok8s.dev", fx.spec, fx.kc); err != nil {
		t.Fatalf("second Apply: %v", err)
	}
	if gitCalls(fx.g) != 3*fullCheck {
		t.Errorf("the second Apply did not check: %d git calls, want %d", gitCalls(fx.g), 3*fullCheck)
	}
	if n := strings.Count(stderrOf(fx.e), "bootstrap: submodule lib:"); n != 2 {
		t.Errorf("the second Apply did not print its line: %d lines of lib, want 2:\n%s", n, stderrOf(fx.e))
	}
}

// A submodule that moves after the Preflight (during the driver step)
// stops the apply before anything renders or writes.
func TestTheApplyStopsWhenASubmoduleMovedAfterThePreflight(t *testing.T) {
	fx := submoduleEngine(t, "KubeOne")
	fx.g.repos = pinnedRepos(fx.base)
	if err := fx.e.Preflight(t.Context(), "test.lok8s.dev", fx.spec); err != nil {
		t.Fatalf("Preflight: %v", err)
	}
	if stderrOf(fx.e) != "" {
		t.Fatalf("the Preflight at the pins printed:\n%s", stderrOf(fx.e))
	}
	fx.g.repos = offRepos(fx.base)
	err := fx.e.Apply(t.Context(), "test.lok8s.dev", fx.spec, fx.kc)
	if err == nil || driver.ExitCode(err) != 1 {
		t.Fatalf("Apply = %v (rc %d), want the refusal (rc 1)", err, driver.ExitCode(err))
	}
	if want := tagLines("[error]", offLines) + refusal(2, fx.base); !strings.HasSuffix(stderrOf(fx.e), want) {
		t.Errorf("stderr:\n%s\nwant it to end with:\n%s", stderrOf(fx.e), want)
	}
	assertNothingRendered(t, fx.g, 2*fullCheck)
}

// The hooks of `lo provision` and `lo up`: the Preflight stops before the
// driver step, and the apply checks again without a second line.
func TestProvisionHooksCheckBeforeTheDriverStepAndAgainBeforeTheApply(t *testing.T) {
	t.Run("a refusal", func(t *testing.T) {
		fx := submoduleEngine(t, "KubeOne")
		var errBuf bytes.Buffer
		preflight, _ := ProvisionHooks(fx.e.Paths, fx.g, &bytes.Buffer{}, &errBuf, Options{})
		if err := preflight(t.Context(), "test.lok8s.dev", fx.spec, "kubeone"); err == nil || driver.ExitCode(err) != 1 {
			t.Fatalf("preflight = %v, want the refusal (rc 1)", err)
		}
		if !strings.HasSuffix(errBuf.String(), tagLines("[error]", offLines)+refusal(2, fx.base)) {
			t.Errorf("stderr:\n%s", errBuf.String())
		}
		assertNothingRendered(t, fx.g, fullCheck)
	})
	t.Run("with the flag", func(t *testing.T) {
		fx := submoduleEngine(t, "KubeOne")
		var errBuf bytes.Buffer
		preflight, apply := ProvisionHooks(fx.e.Paths, fx.g, &bytes.Buffer{}, &errBuf, Options{AllowUnpinnedSubmodules: true})
		if err := preflight(t.Context(), "test.lok8s.dev", fx.spec, "kubeone"); err != nil {
			t.Fatalf("preflight: %v", err)
		}
		if err := apply(t.Context(), "test.lok8s.dev", fx.spec, fx.kc, "kubeone"); err != nil {
			t.Fatalf("apply: %v\n%s", err, errBuf.String())
		}
		if gitCalls(fx.g) != 2*fullCheck || len(fx.g.buildDirs) != 1 {
			t.Errorf("want two checks and one render, got:\n%s", fx.g.log())
		}
		if n := strings.Count(errBuf.String(), "bootstrap: submodule lib:"); n != 1 {
			t.Errorf("the line of lib is there %d times, want once:\n%s", n, errBuf.String())
		}
	})
}

// `lo bootstrap`: the check runs before the export of the driver.
func TestDispatchChecksTheSubmodulesBeforeTheDriverExport(t *testing.T) {
	for _, tc := range []struct {
		name  string
		allow bool
	}{{"a refusal", false}, {"with the flag", true}} {
		t.Run(tc.name, func(t *testing.T) {
			t.Setenv("LOK8S_SPEC_CLUSTER_DOMAIN", "")
			fx := submoduleEngine(t, "KubeOne")
			fx.e.Options.AllowUnpinnedSubmodules = tc.allow
			made := false
			d := &Dispatcher{Engine: fx.e, Drivers: func(name string) (driver.Factory, bool) {
				if name != "kubeone" {
					return nil, false
				}
				return func(*driver.Deps) (driver.Driver, error) {
					made = true
					return &fakeExportingDriver{}, nil
				}, true
			}}
			err := d.Dispatch(t.Context(), "test.lok8s.dev")
			if tc.allow {
				if err != nil {
					t.Fatalf("Dispatch: %v\n%s", err, stderrOf(fx.e))
				}
				if !made || gitCalls(fx.g) != 2*fullCheck || len(fx.g.buildDirs) != 1 {
					t.Errorf("want the driver, two checks and one render, got:\n%s", fx.g.log())
				}
				return
			}
			if err == nil || driver.ExitCode(err) != 1 {
				t.Fatalf("Dispatch = %v, want the refusal (rc 1)", err)
			}
			if made || os.Getenv("LOK8S_SPEC_CLUSTER_DOMAIN") != "" {
				t.Errorf("the driver was made (%v) or its export ran", made)
			}
			assertNothingRendered(t, fx.g, fullCheck)
		})
	}
}
