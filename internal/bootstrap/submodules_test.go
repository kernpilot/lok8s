package bootstrap

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/driver"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/submodules"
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

// stubRepo is the output of the two git calls in one repository: the
// fields of the status call and of the ls-files call.
type stubRepo struct{ status, ls []string }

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
	fields := repo.status
	if c.Args[6] == "ls-files" {
		fields = repo.ls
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
	refusal = "[error] bootstrap: 2 submodule(s) that the render reads are not at the commit that the project pins, or have changes, so lo stops before the render. Check out the pinned commits (git submodule update --init --recursive; for a staged gitlink, git restore --staged <path> first), or pass --allow-unpinned-submodules\n"
	// readsBoth is a spec.bootstrap entry whose render reads lib and
	// apps/lib2 (a values file in each).
	readsBoth = "testcni: {valueFiles: [../../lib/values.yaml, ../../apps/lib2/values.yaml]}"
	// fullCheck is the number of git calls of a check of the fixture: two
	// in the project, two in lib, two in apps/lib2.
	fullCheck = 6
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
// each with a values.yaml, and the testcni and other addons.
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
		filepath.Join(base, "apps", "lib2"): {status: []string{"1 .M N... 100644 100644 100644 " + fakeOID + " " + fakeOID + " a.yaml", "? new.yaml"}},
	}
}

// pinnedRepos is the state of the fixture with each submodule at its pin.
func pinnedRepos(base string) map[string]stubRepo {
	return map[string]stubRepo{
		base: {status: []string{ownChange, "? clusters/"}, ls: []string{gitlink("lib"), gitlink("apps/lib2")}},
	}
}

// submoduleEngine is testEngine in the fixture, on a cluster of the driver
// kind kind, with the spec.bootstrap entries (readsBoth when none).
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
		testutil.WriteFile(t, filepath.Join(base, sub, "values.yaml"), "from_"+filepath.Base(sub)+": true\n")
	}
	writeStackAddon(t, p)
	mkChartAddon(t, p, "other")
	if len(entries) == 0 {
		entries = []string{readsBoth}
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

// The scope: a submodule that the render of the entries does not read
// does not stop the run, also when it is off.
func TestASubmoduleThatTheRenderDoesNotReadGivesNoLine(t *testing.T) {
	fx := submoduleEngine(t, "KubeOne", "testcni")
	if err := fx.e.Apply(t.Context(), "test.lok8s.dev", fx.spec, fx.kc); err != nil {
		t.Fatalf("Apply: %v", err)
	}
	if strings.Contains(stderrOf(fx.e), "submodule") {
		t.Errorf("stderr names the submodules:\n%s", stderrOf(fx.e))
	}
	if gitCalls(fx.g) != fullCheck || len(fx.g.buildDirs) != 1 {
		t.Errorf("want one check and one render:\n%s", fx.g.log())
	}
}

func TestAProjectOutsideAGitCheckoutGetsNoCheck(t *testing.T) {
	e, f, _, _, p := testEngine(t)
	for d := p.Base; ; d = filepath.Dir(d) {
		if _, err := os.Lstat(filepath.Join(d, ".git")); err == nil {
			t.Skipf("the temp directory is inside a git checkout (%s)", d)
		}
		if filepath.Dir(d) == d {
			break
		}
	}
	t.Setenv("LOK8S_BOOTSTRAP_ONLY", "1")
	writeStackAddon(t, p)
	spec := filepath.Join(p.Clusters, "test.lok8s.dev", "cluster.lok8s.yaml")
	testutil.WriteFile(t, spec, "apiVersion: cluster.lok8s.dev/v1beta1\nkind: KubeOne\nmetadata:\n  name: e2e-test\nspec:\n  provider:\n    name: hetzner\n  bootstrap:\n    - testcni\n")
	if err := e.Apply(t.Context(), "test.lok8s.dev", spec, writeKubeconfig(t, p)); err != nil {
		t.Fatalf("Apply: %v", err)
	}
	if strings.Contains(f.log(), "git ") || strings.Contains(stderrOf(e), "submodule") {
		t.Errorf("a project outside a checkout got a check:\n%s\n%s", f.log(), stderrOf(e))
	}
}

func TestACancelledCheckReturnsTheCancelAndNoLine(t *testing.T) {
	fx := submoduleEngine(t, "KubeOne")
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	var stderr bytes.Buffer
	if err := fx.e.checkSubmodules(ctx, &stderr, "kubeone", nil); !errors.Is(err, context.Canceled) {
		t.Errorf("err = %v, want context.Canceled", err)
	}
	if stderr.Len() != 0 || stderrOf(fx.e) != "" {
		t.Errorf("a cancelled check printed lines: %q %q", stderr.String(), stderrOf(fx.e))
	}
}

// --only narrows the scope to the selected entries, in the Preflight as in
// the apply. A --only value that names no entry is a planning error: the
// Preflight stops with the error of the apply, and runs no git.
func TestPreflightChecksOnlyTheEntriesThatOnlySelects(t *testing.T) {
	for _, tc := range []struct {
		name    string
		only    []string
		refuses bool
		checked bool
		stderr  string
	}{
		{"an entry that reads no submodule", []string{"other"}, false, true, ""},
		{"an entry that reads an off submodule", []string{"testcni"}, true, true, tagLines("[error]", offLines) + refusal},
		{"both entries", []string{"other", "testcni"}, true, true, tagLines("[error]", offLines) + refusal},
		{"a name of no entry", []string{"nosuch"}, true, false, "[error] bootstrap: --only: unknown entry 'nosuch' (valid: testcni, other)\n"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			fx := submoduleEngine(t, "KubeOne", readsBoth, "other")
			fx.e.Options.Only = tc.only
			err := fx.e.Preflight(t.Context(), "test.lok8s.dev", fx.spec)
			if tc.refuses != (err != nil) {
				t.Fatalf("Preflight = %v, want a refusal: %v", err, tc.refuses)
			}
			if tc.refuses && driver.ExitCode(err) != 1 {
				t.Errorf("rc = %d, want 1", driver.ExitCode(err))
			}
			if !strings.HasSuffix(stderrOf(fx.e), tc.stderr) || (tc.stderr == "") != (stderrOf(fx.e) == "") {
				t.Errorf("stderr:\n%s\nwant it to end with:\n%s", stderrOf(fx.e), tc.stderr)
			}
			if fx.e.submodulesChecked != tc.checked {
				t.Errorf("submodulesChecked = %v, want %v", fx.e.submodulesChecked, tc.checked)
			}
			if want := map[bool]int{true: fullCheck, false: 0}[tc.checked]; gitCalls(fx.g) != want || len(fx.g.buildDirs) != 0 {
				t.Errorf("want %d git calls and no render, got:\n%s", want, fx.g.log())
			}
		})
	}
}

// A planning error stops the Preflight before the driver step, also with
// --allow-unpinned-submodules: an entry before it that reads an off
// submodule is not checked, nothing renders, and the driver is not made.
// The error is printed once, as the apply prints it (rc 1, and rc 2 in a
// dry run).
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
				fx := submoduleEngine(t, "KubeOne", readsBoth, tc.entry)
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
				if made || fx.e.submodulesChecked {
					t.Errorf("the driver was made (%v), or the check counts as done (%v)", made, fx.e.submodulesChecked)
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
	fx := submoduleEngine(t, "KubeOne", readsBoth, "other: {wait: maybe}")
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

// A Preflight covers the next Apply of the same Engine, and that Apply
// only.
func TestAPreflightCoversOneApply(t *testing.T) {
	fx := submoduleEngine(t, "KubeOne")
	fx.e.Options.AllowUnpinnedSubmodules = true
	if err := fx.e.Preflight(t.Context(), "test.lok8s.dev", fx.spec); err != nil {
		t.Fatalf("Preflight: %v", err)
	}
	if err := fx.e.Apply(t.Context(), "test.lok8s.dev", fx.spec, fx.kc); err != nil {
		t.Fatalf("Apply: %v", err)
	}
	if gitCalls(fx.g) != fullCheck || len(fx.g.buildDirs) != 1 {
		t.Errorf("want one check and one render, got:\n%s", fx.g.log())
	}
	if err := fx.e.Apply(t.Context(), "test.lok8s.dev", fx.spec, fx.kc); err != nil {
		t.Fatalf("second Apply: %v", err)
	}
	if gitCalls(fx.g) != 2*fullCheck {
		t.Errorf("the second Apply did not check: %d git calls, want %d", gitCalls(fx.g), 2*fullCheck)
	}
}

// The hooks of `lo provision` and `lo up`: the Preflight stops before the
// driver step, and the apply after a Preflight does not check again.
func TestProvisionHooksCheckOnceBeforeTheDriverStep(t *testing.T) {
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
		if gitCalls(fx.g) != fullCheck || len(fx.g.buildDirs) != 1 {
			t.Errorf("want one check and one render, got:\n%s", fx.g.log())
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
				if !made || gitCalls(fx.g) != fullCheck || len(fx.g.buildDirs) != 1 {
					t.Errorf("want the driver, one check and one render, got:\n%s", fx.g.log())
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

// renderTree lays down a project whose entry targets/app reads parts of
// vendor/ in each plain form that renderReads reads fully. The bats test of
// bootstrap::_render_reads lays down the same tree. It is a test of the
// model: kustomize does not render it as a whole (it holds remote
// references, a khelm generator and a path outside the project). The tests
// with the real kustomize below render their own trees.
func renderTree(t *testing.T) (project string) {
	t.Helper()
	root, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	project = filepath.Join(root, "proj")
	for rel, content := range map[string]string{
		"targets/app/kustomization.yaml": "resources:\n" +
			"  - ../../vendor/lib/base\n" +
			"  - ./local.yaml\n" +
			"  - ../../vendor/plain\n" +
			"  - https://github.com/example/repo//deploy?ref=v1\n" +
			"  - git@github.com:example/repo.git\n" +
			"  - github.com/example/repo/deploy\n" +
			"  - ../../../outside\n" +
			"  - ../../vendor/files\n" +
			"components:\n  - ../../vendor/comp\n" +
			"generators:\n  - gen.yaml\n  - \"\"\n  - ~\n",
		"targets/app/local.yaml":             "a: 1\n",
		"targets/app/gen.yaml":               "apiVersion: example.com/v1\nkind: ChartRenderer\nmetadata:\n  name: gen\nvalueFiles:\n  - ../../vendor/chart/values.yaml\n",
		"targets/app/charts/Chart.yaml":      "name: c\n",
		"vendor/lib/base/kustomization.yaml": "resources:\n  - deploy.yaml\n",
		"vendor/lib/base/deploy.yaml":        "kind: ConfigMap\n",
		"vendor/plain/sub/x.yaml":            "a: 1\n",
		"vendor/comp/Kustomization":          "kind: Component\n",
		"vendor/comp/inner/x.yaml":           "a: 1\n",
		"vendor/files/kustomization.yaml":    "configMapGenerator:\n  - name: cfg\n    files:\n      - app.conf\n",
		"vendor/files/app.conf":              "a=1\n",
		"vendor/chart/values.yaml":           "a: 1\n",
		"vendor/vals/values.yaml":            "a: 1\n",
		"vendor/unread/x.yaml":               "a: 1\n",
	} {
		testutil.WriteFile(t, filepath.Join(project, rel), content)
	}
	testutil.WriteFile(t, filepath.Join(root, "outside", "x.yaml"), "a: 1\n")
	return project
}

// renderTreeOffs are the submodules of renderTree; each one but
// vendor/comp/inner and vendor/unread is in the scope.
var renderTreeOffs = []string{
	"targets/app/charts", "vendor/lib", "vendor/plain/sub", "vendor/comp", "vendor/comp/inner",
	"vendor/files", "vendor/chart", "vendor/vals", "vendor/unread",
}

func TestRenderReadsFollowsWhatTheRenderReads(t *testing.T) {
	project := renderTree(t)
	nodes := []*node{{entry: &Entry{
		Dir:        filepath.Join(project, "targets", "app"),
		ValueFiles: []string{filepath.Join(project, "vendor", "vals", "values.yaml")},
	}}}
	var offs []submodules.Off
	for _, p := range renderTreeOffs {
		offs = append(offs, submodules.Off{Path: p, Moved: true})
	}
	reads, why := renderReads(project, project, nodes)
	if why != "" {
		t.Fatalf("renderReads widens (%s), want the narrow scope of the plain forms", why)
	}
	var got []string
	for _, o := range submodules.InScope(offs, project, reads) {
		got = append(got, o.Path)
	}
	want := []string{
		"targets/app/charts", "vendor/lib", "vendor/plain/sub", "vendor/comp",
		"vendor/files", "vendor/chart", "vendor/vals",
	}
	if !slices.Equal(got, want) {
		t.Errorf("in scope = %q\nwant       %q", got, want)
	}
}

func TestRenderReadsLeavesOutAnEntryOutsideTheProject(t *testing.T) {
	project := renderTree(t)
	outside := filepath.Join(filepath.Dir(project), "outside")
	r, why := renderReads(project, project, []*node{{entry: &Entry{Dir: outside, ValueFiles: []string{filepath.Join(outside, "x.yaml")}}}})
	if len(r.Paths) != 0 || len(r.Dirs) != 0 || why != "" {
		t.Errorf("reads = %+v (%q), want none", r, why)
	}
}

// The paths of the entries are paths under the project directory as lo got
// it (base), and base can be a symbolic link to the project: that link is
// not a reason.
func TestRenderReadsMapsTheBaseOfTheEntriesToTheProject(t *testing.T) {
	project := renderTree(t)
	base := filepath.Join(t.TempDir(), "base")
	if err := os.Symlink(project, base); err != nil {
		t.Fatal(err)
	}
	r, why := renderReads(project, base, []*node{{entry: &Entry{
		Dir:        filepath.Join(base, "targets", "app"),
		ValueFiles: []string{filepath.Join(base, "vendor", "vals", "values.yaml")},
	}}})
	if why != "" || !slices.Contains(r.Dirs, filepath.Join(project, "targets", "app")) ||
		!slices.Contains(r.Paths, filepath.Join(project, "vendor", "vals", "values.yaml")) {
		t.Errorf("reads = %+v (%q), want the entry and its valueFiles, and no reason", r, why)
	}
}

// widenCases is the table of the forms that renderReads does not read
// fully: each one gives the reason why (renderReads widens the scope to
// every submodule). A case lays down files and links (relative to the
// project; a link holds its target) and reads the entry targets/app, with
// the valueFiles vfs. The bats test of bootstrap::_render_reads holds the
// same table.
var widenCases = []struct {
	name  string
	files map[string]string
	links map[string]string
	entry string
	vfs   []string
	why   string
}{
	{"a resource through a symbolic link",
		map[string]string{"targets/app/kustomization.yaml": "resources:\n  - ./linked\n", "vendor/lib/x.yaml": "a: 1\n"},
		map[string]string{"targets/app/linked": "../../vendor/lib"}, "targets/app", nil,
		"a symbolic link in targets/app/linked"},
	{"a kustomization file that is a symbolic link",
		map[string]string{"vendor/lib/kustomization.yaml": "resources: []\n"},
		map[string]string{"targets/app/kustomization.yaml": "../../vendor/lib/kustomization.yaml"}, "targets/app", nil,
		"a symbolic link in targets/app/kustomization.yaml"},
	{"an entry directory through a symbolic link",
		map[string]string{"vendor/lib/kustomization.yaml": "resources: []\n"},
		map[string]string{"targets/link": "../vendor/lib"}, "targets/link", nil,
		"a symbolic link in targets/link"},
	{"a valueFiles file through a symbolic link",
		map[string]string{"targets/app/kustomization.yaml": "resources: []\n", "vendor/lib/values.yaml": "a: 1\n"},
		map[string]string{"targets/app/values.yaml": "../../vendor/lib/values.yaml"}, "targets/app", []string{"targets/app/values.yaml"},
		"a symbolic link in targets/app/values.yaml"},
	{"a YAML anchor in a kustomization",
		map[string]string{"targets/app/kustomization.yaml": "resources: &r\n  - ../../vendor/lib\n"}, nil, "targets/app", nil,
		"a YAML anchor, alias or custom tag in targets/app/kustomization.yaml"},
	{"an anchor on a key of a kustomization",
		map[string]string{"targets/app/kustomization.yaml": "&k resources:\n  - ../../vendor/lib\n"}, nil, "targets/app", nil,
		"a YAML anchor, alias or custom tag in targets/app/kustomization.yaml"},
	{"a custom tag in a kustomization",
		map[string]string{"targets/app/kustomization.yaml": "resources:\n  - !path ../../vendor/lib\n"}, nil, "targets/app", nil,
		"a YAML anchor, alias or custom tag in targets/app/kustomization.yaml"},
	{"an alias in a generator configuration",
		map[string]string{"targets/app/kustomization.yaml": "generators:\n  - gen.yaml\n", "targets/app/gen.yaml": "kind: X\na: &v ../../vendor/lib\nb: *v\n"}, nil, "targets/app", nil,
		"a YAML anchor, alias or custom tag in targets/app/gen.yaml"},
	{"a file:// reference in a kustomization",
		map[string]string{"targets/app/kustomization.yaml": "resources:\n  - file:///srv/x\n"}, nil, "targets/app", nil,
		"a file:// reference in targets/app/kustomization.yaml"},
	{"a local chart dependency of a chart that the render reads whole",
		map[string]string{
			"targets/app/kustomization.yaml": "generators:\n  - chart.yaml\n",
			"targets/app/chart.yaml":         "apiVersion: khelm.mgoltzsche.github.com/v2\nkind: ChartRenderer\nmetadata:\n  name: c\nchart: ../../vendor/chart\n",
			"vendor/chart/Chart.yaml":        "apiVersion: v2\nname: c\nversion: 0.1.0\ndependencies:\n  - name: dep\n    version: 0.1.0\n    repository: file://../dep\n",
		}, nil, "targets/app", nil,
		"a file:// reference in vendor/chart/Chart.yaml"},
	{"an inline generator",
		map[string]string{"targets/app/kustomization.yaml": "generators:\n  - |-\n    apiVersion: builtin\n    kind: ConfigMapGenerator\n    metadata:\n      name: x\n"}, nil, "targets/app", nil,
		"an inline generator, transformer or validator in targets/app/kustomization.yaml"},
	{"a transformer given as a map",
		map[string]string{"targets/app/kustomization.yaml": "transformers:\n  - apiVersion: builtin\n    kind: LabelTransformer\n"}, nil, "targets/app", nil,
		"an inline generator, transformer or validator in targets/app/kustomization.yaml"},
	{"a generators folder",
		map[string]string{"targets/app/kustomization.yaml": "generators:\n  - ../../vendor/gens\n", "vendor/gens/kustomization.yaml": "resources:\n  - cfg.yaml\n"}, nil, "targets/app", nil,
		"a generator, transformer or validator folder in vendor/gens"},
	{"helmCharts with no chartHome",
		map[string]string{"targets/app/kustomization.yaml": "helmCharts:\n  - name: c\n    releaseName: c\n"}, nil, "targets/app", nil,
		"a Helm chart in the default charts folder in targets/app/kustomization.yaml"},
	{"a HelmChartInflationGenerator with no chartHome",
		map[string]string{"targets/app/kustomization.yaml": "generators:\n  - helm.yaml\n", "targets/app/helm.yaml": "apiVersion: builtin\nkind: HelmChartInflationGenerator\nmetadata:\n  name: c\nname: c\n"}, nil, "targets/app", nil,
		"a Helm chart in the default charts folder in targets/app/helm.yaml"},
	{"a kustomization that does not parse",
		map[string]string{"targets/app/kustomization.yaml": "resources: [\n"}, nil, "targets/app", nil,
		"a YAML file that lo cannot parse in targets/app/kustomization.yaml"},
	{"the first reason in byte order of the file",
		map[string]string{"targets/app/kustomization.yaml": "resources: &r\n  - ./a-link\n", "vendor/lib/x.yaml": "a: 1\n"},
		map[string]string{"targets/app/a-link": "../../vendor/lib"}, "targets/app", nil,
		"a symbolic link in targets/app/a-link"},
	{"helmCharts with a chartHome keep the narrow scope",
		map[string]string{"targets/app/kustomization.yaml": "helmGlobals:\n  chartHome: ../../vendor/charts\nhelmCharts:\n  - name: c\n", "vendor/charts/c/Chart.yaml": "name: c\n"}, nil, "targets/app", nil,
		""},
	{"empty and null generator items keep the narrow scope",
		map[string]string{"targets/app/kustomization.yaml": "generators:\n  - \"\"\n  - ~\n  - gen.yaml\n", "targets/app/gen.yaml": "kind: X\n"}, nil, "targets/app", nil,
		""},
}

// widenTree lays down the files and links of a widenCases case, and returns
// the project and the nodes of its entry.
func widenTree(t *testing.T, files, links map[string]string, entry string, vfs []string) (string, []*node) {
	t.Helper()
	project, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	for rel, content := range files {
		testutil.WriteFile(t, filepath.Join(project, rel), content)
	}
	for rel, target := range links {
		if err := os.MkdirAll(filepath.Dir(filepath.Join(project, rel)), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(target, filepath.Join(project, rel)); err != nil {
			t.Fatal(err)
		}
	}
	e := &Entry{Dir: filepath.Join(project, entry)}
	for _, v := range vfs {
		e.ValueFiles = append(e.ValueFiles, filepath.Join(project, v))
	}
	return project, []*node{{entry: e}}
}

func TestRenderReadsWidensOnEachFormThatItDoesNotReadFully(t *testing.T) {
	for _, tc := range widenCases {
		t.Run(tc.name, func(t *testing.T) {
			project, nodes := widenTree(t, tc.files, tc.links, tc.entry, tc.vfs)
			if _, why := renderReads(project, project, nodes); why != tc.why {
				t.Errorf("why = %q, want %q", why, tc.why)
			}
		})
	}
}

// A form that the walk does not read fully makes every submodule count: the
// [warn] line names the form and the file, and the submodules that the
// narrow scope leaves out stop the run.
func TestAFormThatTheWalkDoesNotReadChecksEverySubmodule(t *testing.T) {
	fx := submoduleEngine(t, "KubeOne", "testcni")
	testutil.WriteFile(t, filepath.Join(fx.e.Paths.Lok8s, "addons", "testcni", "charts", "dep", "Chart.yaml"),
		"apiVersion: v2\nname: dep\nversion: 0.1.0\ndependencies:\n  - name: x\n    version: 0.1.0\n    repository: file://../x\n")
	err := fx.e.Apply(t.Context(), "test.lok8s.dev", fx.spec, fx.kc)
	if err == nil || driver.ExitCode(err) != 1 {
		t.Fatalf("err = %v (rc %d), want the refusal", err, driver.ExitCode(err))
	}
	want := "[warn] bootstrap: lo cannot tell which submodules the render reads (a file:// reference in .lok8s/addons/testcni/charts/dep/Chart.yaml), so it checks every submodule\n" +
		tagLines("[error]", offLines) + refusal
	if !strings.HasSuffix(stderrOf(fx.e), want) {
		t.Errorf("stderr:\n%s\nwant it to end with:\n%s", stderrOf(fx.e), want)
	}
	assertNothingRendered(t, fx.g, fullCheck)
}

// --- the real kustomize -------------------------------------------------------

// pinnedKustomizeBin returns the kustomize of the repository (b install).
// Without it the test is skipped, but not in CI (CI is set): CI installs
// the toolchain before the Go tests, and a skip would hide that the render
// was not compared.
func pinnedKustomizeBin(t *testing.T) string {
	t.Helper()
	bin := filepath.Join(testutil.RepoRoot(t), ".bin", "kustomize")
	if info, err := os.Stat(bin); err != nil || info.Mode()&0o111 == 0 {
		if os.Getenv("CI") != "" {
			t.Fatal("the pinned kustomize is not installed under .bin (b install), and CI must compare the render")
		}
		t.Skip("the pinned kustomize is not installed under .bin (b install)")
	}
	return bin
}

// kustomizeRun runs kustomize build with args (the default load restrictor
// when args do not set one, no plugin) and returns the render, the stderr
// and the error.
func kustomizeRun(bin string, args ...string) (out, stderr string, err error) {
	cmd := exec.Command(bin, append([]string{"build"}, args...)...)
	var errOut strings.Builder
	cmd.Stderr = &errOut
	b, err := cmd.Output()
	return string(b), errOut.String(), err
}

// kustomizeBuild renders dir as the render of lo does: the default load
// restrictor, no plugin.
func kustomizeBuild(t *testing.T, bin, dir string) string {
	t.Helper()
	out, stderr, err := kustomizeRun(bin, dir)
	if err != nil {
		t.Fatalf("kustomize build %s: %v\n%s", dir, err, stderr)
	}
	return out
}

// The model against the render. In each case the real kustomize renders
// the entry targets/app, and a change of one byte in the submodule
// vendor/lib changes that render: the render reads the submodule. Then the
// check must count vendor/lib: in the narrow scope of a plain form (and
// not vendor/other, which the render does not read), or with every
// submodule when the walk widens (why).
func TestRenderReadsCountsWhatTheRealKustomizeReads(t *testing.T) {
	bin := pinnedKustomizeBin(t)
	cm := func(v string) string {
		return "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: a\ndata:\n  k: " + v + "\n"
	}
	base := map[string]string{
		"vendor/lib/base/kustomization.yaml": "resources:\n  - cm.yaml\n",
		"vendor/lib/base/cm.yaml":            cm("v1"),
		"vendor/other/x.yaml":                cm("other"),
	}
	for _, tc := range []struct {
		name   string
		files  map[string]string
		links  map[string]string
		change string // a file of vendor/lib, and its new text
		text   string
		why    string
	}{
		{"a resource folder of the submodule",
			map[string]string{"targets/app/kustomization.yaml": "resources:\n  - ../../vendor/lib/base\n"}, nil,
			"vendor/lib/base/cm.yaml", cm("v2"), ""},
		{"a component of the submodule",
			map[string]string{
				"targets/app/kustomization.yaml":     "resources:\n  - cm.yaml\ncomponents:\n  - ../../vendor/lib/comp\n",
				"targets/app/cm.yaml":                cm("app"),
				"vendor/lib/comp/kustomization.yaml": "apiVersion: kustomize.config.k8s.io/v1alpha1\nkind: Component\nresources:\n  - extra.yaml\n",
				"vendor/lib/comp/extra.yaml":         strings.Replace(cm("v1"), "name: a", "name: b", 1),
			}, nil,
			"vendor/lib/comp/extra.yaml", strings.Replace(cm("v2"), "name: a", "name: b", 1), ""},
		{"a generator file inside the submodule",
			map[string]string{
				"targets/app/kustomization.yaml":    "resources:\n  - ../../vendor/lib/gen\n",
				"vendor/lib/gen/kustomization.yaml": "configMapGenerator:\n  - name: cfg\n    files:\n      - app.conf\n",
				"vendor/lib/gen/app.conf":           "a=1\n",
			}, nil,
			"vendor/lib/gen/app.conf", "a=2\n", ""},
		{"a resource through a symbolic link",
			map[string]string{"targets/app/kustomization.yaml": "resources:\n  - ./linked\n"},
			map[string]string{"targets/app/linked": "../../vendor/lib/base"},
			"vendor/lib/base/cm.yaml", cm("v2"), "a symbolic link in targets/app/linked"},
		{"a YAML anchor",
			map[string]string{"targets/app/kustomization.yaml": "resources: &r\n  - ../../vendor/lib/base\n"}, nil,
			"vendor/lib/base/cm.yaml", cm("v2"), "a YAML anchor, alias or custom tag in targets/app/kustomization.yaml"},
		{"an inline generator in the submodule",
			map[string]string{
				"targets/app/kustomization.yaml":       "resources:\n  - ../../vendor/lib/inline\n",
				"vendor/lib/inline/kustomization.yaml": "generators:\n  - |-\n    apiVersion: builtin\n    kind: ConfigMapGenerator\n    metadata:\n      name: inl\n    literals:\n      - k=v1\n",
			}, nil,
			"vendor/lib/inline/kustomization.yaml", "generators:\n  - |-\n    apiVersion: builtin\n    kind: ConfigMapGenerator\n    metadata:\n      name: inl\n    literals:\n      - k=v2\n",
			"an inline generator, transformer or validator in vendor/lib/inline/kustomization.yaml"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			files := maps.Clone(base)
			maps.Copy(files, tc.files)
			project, nodes := widenTree(t, files, tc.links, "targets/app", nil)
			entry := filepath.Join(project, "targets", "app")
			before := kustomizeBuild(t, bin, entry)
			testutil.WriteFile(t, filepath.Join(project, tc.change), tc.text)
			if after := kustomizeBuild(t, bin, entry); after == before {
				t.Fatalf("a change of %s does not change the render: the case does not read the submodule\n%s", tc.change, after)
			}
			reads, why := renderReads(project, project, nodes)
			if why != tc.why {
				t.Fatalf("why = %q, want %q", why, tc.why)
			}
			if why != "" {
				return
			}
			offs := []submodules.Off{{Path: "vendor/lib", Moved: true}, {Path: "vendor/other", Moved: true}}
			var got []string
			for _, o := range submodules.InScope(offs, project, reads) {
				got = append(got, o.Path)
			}
			if !slices.Equal(got, []string{"vendor/lib"}) {
				t.Errorf("in scope = %q, want vendor/lib only", got)
			}
		})
	}
}

// kustomize reads a kustomization file through the load restrictor of its
// folder, and the restrictor resolves symbolic links. Thus with the default
// restrictor, which the render of lo uses, a kustomization file that is a
// link to a file out of its folder is not read, and the render fails. The
// same tree renders without the restrictor, so the fixture is sound. The
// walk does not model the refusal: it widens on the link, and every
// submodule counts.
func TestTheRealKustomizeRefusesAKustomizationFileThatLinksOutOfItsFolder(t *testing.T) {
	bin := pinnedKustomizeBin(t)
	project, nodes := widenTree(t, map[string]string{
		"targets/app/cm.yaml":             "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: a\ndata:\n  k: app\n",
		"vendor/lib/k/kustomization.yaml": "namePrefix: linked-\nresources:\n  - cm.yaml\n",
	}, map[string]string{"targets/app/kustomization.yaml": "../../vendor/lib/k/kustomization.yaml"}, "targets/app", nil)
	entry := filepath.Join(project, "targets", "app")
	out, stderr, err := kustomizeRun(bin, entry)
	if err == nil || !strings.Contains(stderr, "unable to find one of 'kustomization.yaml'") {
		t.Fatalf("kustomize build: err=%v, want the refusal of the linked file\nstdout:\n%s\nstderr:\n%s", err, out, stderr)
	}
	out, stderr, err = kustomizeRun(bin, "--load-restrictor=LoadRestrictionsNone", entry)
	if err != nil || !strings.Contains(out, "name: linked-a\n") {
		t.Fatalf("kustomize build without the restrictor: err=%v, want the render of the linked file\nstdout:\n%s\nstderr:\n%s", err, out, stderr)
	}
	if _, why := renderReads(project, project, nodes); why != "a symbolic link in targets/app/kustomization.yaml" {
		t.Errorf("why = %q, want the widening on the link", why)
	}
}
