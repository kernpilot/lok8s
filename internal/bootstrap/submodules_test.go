package bootstrap

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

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
// --others calls (the same fields for both), and the HEAD that rev-parse
// prints ("" gives fakeOID, the pin of gitlink).
type stubRepo struct {
	status, ls, others []string
	head               string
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
	refusal = "[error] bootstrap: 2 submodule(s) of the project are not at the commit that the project pins, or have changes, so lo stops before the render. Check out the pinned commits (git submodule update --init --recursive; for a staged gitlink, git restore --staged <path> first), or pass --allow-unpinned-submodules\n"
	// fullCheck is the number of git calls of a check of the fixture: two
	// in the project, five in lib, five in apps/lib2.
	fullCheck = 12
	// noPins is the line of a project with no .git entry.
	noPins = "[warn] bootstrap: the project is not in a git checkout, so lo has no submodule pins to check\n"
)

func gitlink(path string) string { return "H 160000 " + fakeOID + " 0\t" + path }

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
	if want := tagLines("[error]", offLines) + refusal; !strings.HasSuffix(stderrOf(fx.e), want) {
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
			if want := tagLines("[error]", offLines) + refusal; !strings.HasSuffix(stderrOf(fx.e), want) {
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
// submodules are at their pins. The line names the first line of the
// stderr of git.
func TestAFailedGitStopsTheRunUnlessItMayRenderAsOnDisk(t *testing.T) {
	gitErr := "fatal: bad config line 1 in file .git/config\nmore\n"
	stopText := "[error] bootstrap: lo cannot check the submodules (git exited 128: fatal: bad config line 1 in file .git/config), so it stops before the render. To render them as they are on disk, pass --allow-unpinned-submodules\n"
	warnText := "[warn] bootstrap: lo cannot check the submodules (git exited 128: fatal: bad config line 1 in file .git/config)\n"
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
	want := "[error] bootstrap: lo cannot check the submodules (git exited 127), so it stops before the render. To render them as they are on disk, pass --allow-unpinned-submodules\n"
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
	if want := tagLines("[error]", offLines) + refusal; !strings.HasSuffix(stderrOf(fx.e), want) {
		t.Errorf("stderr:\n%s\nwant it to end with:\n%s", stderrOf(fx.e), want)
	}
	assertNothingRendered(t, fx.g, fullCheck)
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
	if _, err := fx.e.checkSubmodules(ctx, &stderr, "kubeone", nil); !errors.Is(err, context.Canceled) {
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
	for _, tc := range []struct {
		name   string
		only   []string
		pinned bool
		calls  int
		stderr string
	}{
		{"one entry, submodules off", []string{"other"}, false, fullCheck, tagLines("[error]", offLines) + refusal},
		{"both entries, submodules off", []string{"other", "testcni"}, false, fullCheck, tagLines("[error]", offLines) + refusal},
		{"one entry, submodules at their pins", []string{"other"}, true, fullCheck, ""},
		{"a name of no entry", []string{"nosuch"}, false, 0, "[error] bootstrap: --only: unknown entry 'nosuch' (valid: testcni, other)\n"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			fx := submoduleEngine(t, "KubeOne", "testcni", "other")
			if tc.pinned {
				fx.g.repos = pinnedRepos(fx.base)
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
// apply prints it (rc 1, and rc 2 in a dry run).
func TestAPlanningErrorStopsThePreflightBeforeTheDriver(t *testing.T) {
	for _, tc := range []struct {
		name, entry, line string
	}{
		{"a wait that is not a boolean", "other: {wait: maybe}", "[error] bootstrap: 'other' has a non-boolean wait: 'maybe' (use true or false)\n"},
		{"an addon that is not there", "nosuchaddon", "[error] bootstrap: addon not found: \"nosuchaddon\" (resolved to "},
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

// The hook of `lo provision` and `lo up` stops on a planning error too.
func TestAPlanningErrorStopsTheProvisionPreflight(t *testing.T) {
	fx := submoduleEngine(t, "KubeOne", "testcni", "other: {wait: maybe}")
	var errBuf bytes.Buffer
	preflight, _ := ProvisionHooks(fx.e.Paths, fx.g, &bytes.Buffer{}, &errBuf, Options{AllowUnpinnedSubmodules: true})
	if err := preflight(t.Context(), "test.lok8s.dev", fx.spec); err == nil || driver.ExitCode(err) != 1 {
		t.Fatalf("preflight = %v, want the planning error (rc 1)", err)
	}
	if want := "[error] bootstrap: 'other' has a non-boolean wait: 'maybe' (use true or false)\n"; errBuf.String() != want {
		t.Errorf("stderr = %q, want %q", errBuf.String(), want)
	}
	if gitCalls(fx.g) != 0 {
		t.Errorf("git ran: %s", fx.g.log())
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
	if want := tagLines("[error]", offLines) + refusal; !strings.HasSuffix(stderrOf(fx.e), want) {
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
		if err := preflight(t.Context(), "test.lok8s.dev", fx.spec); err == nil || driver.ExitCode(err) != 1 {
			t.Fatalf("preflight = %v, want the refusal (rc 1)", err)
		}
		if !strings.HasSuffix(errBuf.String(), tagLines("[error]", offLines)+refusal) {
			t.Errorf("stderr:\n%s", errBuf.String())
		}
		assertNothingRendered(t, fx.g, fullCheck)
	})
	t.Run("with the flag", func(t *testing.T) {
		fx := submoduleEngine(t, "KubeOne")
		var errBuf bytes.Buffer
		preflight, apply := ProvisionHooks(fx.e.Paths, fx.g, &bytes.Buffer{}, &errBuf, Options{AllowUnpinnedSubmodules: true})
		if err := preflight(t.Context(), "test.lok8s.dev", fx.spec); err != nil {
			t.Fatalf("preflight: %v", err)
		}
		if err := apply(t.Context(), "test.lok8s.dev", fx.spec, fx.kc); err != nil {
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
