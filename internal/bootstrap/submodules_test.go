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

// gitStub answers the git status of the check of the submodules with out
// and err, and passes every other call to the fake runner. The log of the
// fake runner holds each call, the git call too.
type gitStub struct {
	*fakeRunner
	out string
	err error
}

func (g *gitStub) Run(ctx context.Context, c execx.Cmd) error {
	err := g.fakeRunner.Run(ctx, c)
	if c.Name != "git" {
		return err
	}
	if c.Stdout != nil {
		fmt.Fprint(c.Stdout, g.out)
	}
	return g.err
}

var (
	fakeOID = strings.Repeat("a", 40)
	// twoOff is the status of two submodules that are off, and of a
	// changed file of the project (which does not count).
	twoOff = "1 .M N... 100644 100644 100644 " + fakeOID + " " + fakeOID + " kustomization.yaml\n" +
		"1 .M SC.. 160000 160000 160000 " + fakeOID + " " + fakeOID + " lib\n" +
		"1 .M S.MU 160000 160000 160000 " + fakeOID + " " + fakeOID + " apps/lib2\n"
	offLines = "bootstrap: submodule lib: not at the pinned commit\n" +
		"bootstrap: submodule apps/lib2: uncommitted changes, untracked files\n"
	refusal = "[error] bootstrap: 2 submodule(s) not at the commit that the project pins, or with changes, so lo stops before the render. Check out the pinned commits (git submodule update), or pass --allow-unpinned-submodules\n"
)

// tagLines puts tag before each line of lines.
func tagLines(tag, lines string) string {
	var b strings.Builder
	for l := range strings.Lines(lines) {
		b.WriteString(tag + " " + l)
	}
	return b.String()
}

// submoduleEngine is testEngine in a git checkout with a .gitmodules file:
// one spec.bootstrap entry (testcni) on a cluster of the driver kind kind,
// and a git that answers gitOut and gitErr.
func submoduleEngine(t *testing.T, kind, gitOut string, gitErr error) (*Engine, *gitStub, string, string) {
	t.Helper()
	t.Setenv("LOK8S_BOOTSTRAP_ONLY", "1")
	e, f, _, _, p := testEngine(t)
	if err := os.Mkdir(filepath.Join(p.Base, ".git"), 0o755); err != nil {
		t.Fatal(err)
	}
	testutil.WriteFile(t, filepath.Join(p.Base, ".gitmodules"), "[submodule \"lib\"]\n\tpath = lib\n\turl = ../lib\n")
	writeStackAddon(t, p)
	spec := filepath.Join(p.Clusters, "test.lok8s.dev", "cluster.lok8s.yaml")
	testutil.WriteFile(t, spec, "apiVersion: cluster.lok8s.dev/v1beta1\nkind: "+kind+"\nmetadata:\n  name: e2e-test\nspec:\n  provider:\n    name: hetzner\n  bootstrap:\n    - testcni\n")
	g := &gitStub{fakeRunner: f, out: gitOut, err: gitErr}
	e.Runner = g
	return e, g, spec, writeKubeconfig(t, p)
}

// assertNothingRendered checks that the run made the git call of the check
// and no other call: no render, no read of the cluster, no write.
func assertNothingRendered(t *testing.T, g *gitStub) {
	t.Helper()
	log := g.log()
	if len(g.buildDirs) != 0 || strings.Count(log, "\n") != 0 || !strings.HasPrefix(log, "git -C ") {
		t.Errorf("want the git call of the check only, got:\n%s", log)
	}
}

// A refusal of a real run is an error (rc 1), never a "differs" of a
// dry run, and nothing renders.
func TestSubmodulesOffStopARealRunBeforeTheRender(t *testing.T) {
	e, g, spec, kc := submoduleEngine(t, "KubeOne", twoOff, nil)
	err := e.Apply(t.Context(), "test.lok8s.dev", spec, kc)
	if err == nil || !errors.Is(err, ui.ErrHandled) || errors.Is(err, ErrDryRunDiffers) || driver.ExitCode(err) != 1 {
		t.Fatalf("err = %v (rc %d), want a handled error with rc 1", err, driver.ExitCode(err))
	}
	if _, ok := errors.AsType[*driver.ExitError](err); ok {
		t.Errorf("a real run's refusal carries an exit code: %v", err)
	}
	if want := tagLines("[error]", offLines) + refusal; !strings.HasSuffix(stderrOf(e), want) {
		t.Errorf("stderr:\n%s\nwant it to end with:\n%s", stderrOf(e), want)
	}
	if out := stdoutOf(e); out != "" {
		t.Errorf("stdout = %q, want empty", out)
	}
	assertNothingRendered(t, g)
}

// A refusal of a dry run is the dry run's error code 2: never 0
// ("unchanged") and never the 1 of "differs".
func TestSubmodulesOffStopADryRunWithItsErrorCode(t *testing.T) {
	for _, noDiff := range []bool{false, true} {
		t.Run(fmt.Sprintf("no-diff=%v", noDiff), func(t *testing.T) {
			e, g, spec, kc := submoduleEngine(t, "KubeOne", twoOff, nil)
			e.Options.DryRun, e.Options.NoDiff = true, noDiff
			err := e.Apply(t.Context(), "test.lok8s.dev", spec, kc)
			xe, ok := errors.AsType[*driver.ExitError](err)
			if !ok || xe.Code != 2 || errors.Is(err, ErrDryRunDiffers) || driver.ExitCode(err) != 2 {
				t.Fatalf("err = %v (rc %d), want the dry run's error rc 2", err, driver.ExitCode(err))
			}
			if want := tagLines("[error]", offLines) + refusal; !strings.HasSuffix(stderrOf(e), want) {
				t.Errorf("stderr:\n%s\nwant it to end with:\n%s", stderrOf(e), want)
			}
			if out := stdoutOf(e); strings.Contains(out, "bootstrap dry-run:") {
				t.Errorf("a refused dry run reported entries:\n%s", out)
			}
			assertNothingRendered(t, g)
		})
	}
}

// A git that fails stops the run in the same way: it cannot show that the
// submodules are at their pins.
func TestAFailedGitStopsTheRunUnlessItMayRenderAsOnDisk(t *testing.T) {
	stopText := "[error] bootstrap: lo cannot check the submodules (git exited 128), so it stops before the render. To render them as they are on disk, pass --allow-unpinned-submodules\n"
	for _, tc := range []struct {
		name   string
		dryRun bool
		rc     int
	}{{"a real run", false, 1}, {"a dry run", true, 2}} {
		t.Run(tc.name, func(t *testing.T) {
			e, g, spec, kc := submoduleEngine(t, "KubeOne", twoOff, &rcError{128})
			e.Options.DryRun = tc.dryRun
			err := e.Apply(t.Context(), "test.lok8s.dev", spec, kc)
			if err == nil || errors.Is(err, ErrDryRunDiffers) || driver.ExitCode(err) != tc.rc {
				t.Fatalf("err = %v (rc %d), want rc %d", err, driver.ExitCode(err), tc.rc)
			}
			if !strings.HasSuffix(stderrOf(e), stopText) || strings.Contains(stderrOf(e), "submodule lib") {
				t.Errorf("stderr:\n%s\nwant it to end with:\n%s(and no line from the output of a failed git)", stderrOf(e), stopText)
			}
			assertNothingRendered(t, g)
		})
	}
	t.Run("a kind cluster warns and renders", func(t *testing.T) {
		e, g, spec, kc := submoduleEngine(t, "Lo", "", &rcError{128})
		if err := e.Apply(t.Context(), "test.lok8s.dev", spec, kc); err != nil {
			t.Fatalf("Apply: %v", err)
		}
		if want := "[warn] bootstrap: lo cannot check the submodules (git exited 128)\n"; !strings.Contains(stderrOf(e), want) || strings.Contains(stderrOf(e), "[error]") {
			t.Errorf("stderr:\n%s\nwant the line %q and no [error]", stderrOf(e), want)
		}
		if len(g.buildDirs) != 1 {
			t.Errorf("render dirs = %v, want one", g.buildDirs)
		}
	})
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
			e, g, spec, kc := submoduleEngine(t, tc.kind, twoOff, nil)
			e.Options.AllowUnpinnedSubmodules = tc.allow
			if err := e.Apply(t.Context(), "test.lok8s.dev", spec, kc); err != nil {
				t.Fatalf("Apply: %v", err)
			}
			want := tagLines("[warn]", offLines) + "[warn] bootstrap: lo renders these submodules as they are on disk (" + tc.why + ")\n"
			if !strings.Contains(stderrOf(e), want) || strings.Contains(stderrOf(e), "[error]") {
				t.Errorf("stderr:\n%s\nwant:\n%s(and no [error])", stderrOf(e), want)
			}
			if len(g.buildDirs) != 1 || strings.Count(g.log(), "git -C ") != 1 {
				t.Errorf("want one render and one check, got:\n%s", g.log())
			}
		})
	}
	t.Run("a dry run with the flag", func(t *testing.T) {
		e, g, spec, kc := submoduleEngine(t, "KubeOne", twoOff, nil)
		e.Options.DryRun, e.Options.AllowUnpinnedSubmodules = true, true
		diffAnswers(t, g.fakeRunner, 0)
		if err := e.Apply(t.Context(), "test.lok8s.dev", spec, kc); err != nil {
			t.Fatalf("Apply: %v", err)
		}
		if out := stdoutOf(e); !strings.Contains(out, "bootstrap dry-run: testcni: unchanged\n") {
			t.Errorf("stdout:\n%s\nwant the entry diffed", out)
		}
		if !strings.Contains(stderrOf(e), "[warn] bootstrap: lo renders these submodules as they are on disk (--allow-unpinned-submodules)\n") {
			t.Errorf("stderr:\n%s", stderrOf(e))
		}
	})
}

func TestSubmodulesAtTheirPinsGiveNoLine(t *testing.T) {
	e, g, spec, kc := submoduleEngine(t, "KubeOne", "1 .M N... 100644 100644 100644 "+fakeOID+" "+fakeOID+" kustomization.yaml\n? clusters/\n", nil)
	if err := e.Apply(t.Context(), "test.lok8s.dev", spec, kc); err != nil {
		t.Fatalf("Apply: %v", err)
	}
	if strings.Contains(stderrOf(e), "submodule") {
		t.Errorf("stderr names the submodules:\n%s", stderrOf(e))
	}
	if !strings.HasPrefix(g.log(), "git -C ") || len(g.buildDirs) != 1 {
		t.Errorf("want the check first, then one render:\n%s", g.log())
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
	e, _, _, _ := submoduleEngine(t, "KubeOne", twoOff, nil)
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	var stderr bytes.Buffer
	if err := e.checkSubmodules(ctx, &stderr, "kubeone"); !errors.Is(err, context.Canceled) {
		t.Errorf("err = %v, want context.Canceled", err)
	}
	if stderr.Len() != 0 || stderrOf(e) != "" {
		t.Errorf("a cancelled check printed lines: %q %q", stderr.String(), stderrOf(e))
	}
}
