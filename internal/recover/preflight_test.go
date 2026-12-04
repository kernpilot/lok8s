package recover

// preflight_test.go: the check of the bootstrap that needs no cluster (the
// entries of spec.bootstrap and the submodules of the project) runs after
// resolve and before the doctor, the dry run, the consent and the rebuild.
// The provision phase runs the same check after the rebuild, so without
// the preflight a refusal came after the nodes were reset.

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/testutil"
	"github.com/kernpilot/lok8s/internal/ui"
)

// The recover line of a refusal of the preflight.
const preflightStop = "[error] recover: the bootstrap check failed (the entries of spec.bootstrap or the submodules of the project), so recover stops before the rebuild. Nothing was changed.\n"

// recordingPreflight records each call in the order of the phases, prints
// the [error] line of a refusal and returns err (nil: it passes).
func recordingPreflight(h *harness, err error) func(ctx context.Context, d, clusterYAML string) error {
	return func(ctx context.Context, d, clusterYAML string) error {
		h.record = append(h.record, "preflight "+d+" "+clusterYAML)
		if err != nil && errors.Is(err, ui.ErrHandled) {
			ui.ErrorTo(h.r.errOut(), "bootstrap: 1 submodule(s) of the project are not at the commit that the project pins")
		}
		return err
	}
}

// A refusal of the preflight stops recover before the doctor and the
// rebuild, in a real run (with --force, --skip-rebuild or neither) and in a
// dry run: the dry run shows the refusal, and no dry run of the rebuild.
func TestAPreflightRefusalStopsBeforeTheDoctorAndTheRebuild(t *testing.T) {
	for _, m := range []struct {
		name                       string
		force, skipRebuild, dryRun bool
	}{
		{name: "real run", force: true},
		{name: "skip-rebuild", force: true, skipRebuild: true},
		{name: "no force", force: false},
		{name: "dry-run", dryRun: true},
	} {
		t.Run(m.name, func(t *testing.T) {
			h := newHarness(t)
			h.r.Force = m.force
			h.r.In = strings.NewReader("yes\n")
			h.r.Preflight = recordingPreflight(h, ui.Handled(errors.New("off")))
			err := h.r.Run(t.Context(), "test.dom", m.skipRebuild, m.dryRun)
			if !errors.Is(err, ErrHandled) {
				t.Fatalf("Run = %v, want ErrHandled", err)
			}
			if want := "resolve\npreflight test.dom " + h.spec; h.recorded() != want {
				t.Errorf("record:\n%s\nwant:\n%s", h.recorded(), want)
			}
			errText := h.errBuf.String()
			if !strings.HasSuffix(errText, "[error] bootstrap: 1 submodule(s) of the project are not at the commit that the project pins\n"+preflightStop) {
				t.Errorf("stderr does not end with the refusal and the recover line:\n%s", errText)
			}
			for _, absent := range []string{"Proceed", "DRY RUN", "WOULD run", "⏱ doctor", "⏱ rebuild"} {
				if strings.Contains(h.all(), absent) {
					t.Errorf("output holds %q:\n%s", absent, h.all())
				}
			}
			if os.Getenv("CLOUD_DRY_RUN") != "" {
				t.Error("CLOUD_DRY_RUN is set after a refused dry run")
			}
		})
	}
}

// An error that the preflight did not print gets its own [error] line
// before the recover line.
func TestAPreflightErrorThatIsNotPrintedGetsALine(t *testing.T) {
	h := newHarness(t)
	h.r.Force = true
	h.r.Preflight = recordingPreflight(h, errors.New("open cluster.lok8s.yaml: no such file"))
	if err := h.r.Run(t.Context(), "test.dom", false, false); !errors.Is(err, ErrHandled) {
		t.Fatalf("Run = %v, want ErrHandled", err)
	}
	if !strings.HasSuffix(h.errBuf.String(), "[error] recover: open cluster.lok8s.yaml: no such file\n"+preflightStop) {
		t.Errorf("stderr:\n%s", h.errBuf.String())
	}
	if strings.Contains(h.recorded(), "rebuild") {
		t.Errorf("the rebuild ran:\n%s", h.recorded())
	}
}

// A preflight that passes comes after resolve and before the doctor, and
// gets the domain and the cluster spec that resolve found. A dry run runs
// it too, before the dry run of the rebuild.
func TestThePreflightRunsAfterResolveAndBeforeTheDoctor(t *testing.T) {
	for _, dryRun := range []bool{false, true} {
		h := newHarness(t)
		h.r.Force = true
		h.r.Preflight = recordingPreflight(h, nil)
		if err := h.r.Run(t.Context(), "test.dom", false, dryRun); err != nil {
			t.Fatalf("dry run %v: Run: %v\n%s", dryRun, err, h.all())
		}
		want := []string{"resolve", "preflight test.dom " + h.spec, "doctor", "rebuild"}
		if got := h.record; len(got) < len(want) || !slices.Equal(got[:3], want[:3]) || !strings.HasPrefix(got[3], "rebuild ") {
			t.Errorf("dry run %v: record:\n%s\nwant it to start with %q", dryRun, h.recorded(), want)
		}
	}
}

// rcError is a git that exited with a code.
type rcError int

func (e rcError) Error() string { return fmt.Sprintf("exit status %d", int(e)) }
func (e rcError) ExitCode() int { return int(e) }

// gitFailRunner fails each git call with exit code 2 and a stderr line,
// records each git call and each bash child in the order of the phases,
// and answers every other call as fakeKubectl does.
type gitFailRunner struct {
	h    *harness
	kc   *fakeKubectl
	bash [][]string
}

func (g *gitFailRunner) Run(ctx context.Context, c execx.Cmd) error {
	switch c.Name {
	case "git":
		g.h.record = append(g.h.record, "git")
		if c.Stderr != nil {
			fmt.Fprintln(c.Stderr, "fatal: boom")
		}
		return rcError(2)
	case "bash":
		g.h.record = append(g.h.record, "bash "+c.Args[2])
		g.bash = append(g.bash, c.Args)
		return nil
	}
	return g.kc.Run(ctx, c)
}

// gitProject makes the project of h a git checkout (a .git directory) and
// writes the cluster spec of test.dom with the driver kind kind and the
// entry ./targets/app. It returns the physical path of the project.
func gitProject(t *testing.T, h *harness, kind string) string {
	t.Helper()
	base, err := filepath.EvalSymlinks(h.r.Paths.Base)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(base, ".git"), 0o755); err != nil {
		t.Fatal(err)
	}
	dir := filepath.Join(h.r.Paths.Clusters, "test.dom")
	h.spec = filepath.Join(dir, "cluster.lok8s.yaml")
	testutil.WriteFile(t, h.spec, "kind: "+kind+"\nmetadata:\n  name: test\nspec:\n  provider:\n    name: mock\n  bootstrap:\n    - ./targets/app\n")
	testutil.WriteFile(t, filepath.Join(dir, "targets", "app", "kustomization.yaml"), "resources: []\n")
	return base
}

// The default preflight is the check of internal/bootstrap, with the rc
// rules of lo provision. A git that fails stops a cluster that is not a
// kind cluster before the doctor and the rebuild, also in a dry run, and
// the text names the flag.
func TestTheDefaultPreflightStopsBeforeTheRebuild(t *testing.T) {
	for _, dryRun := range []bool{false, true} {
		h := newHarness(t)
		h.r.Force = true
		h.r.Preflight = nil
		base := gitProject(t, h, "KubeOne")
		g := &gitFailRunner{h: h, kc: &fakeKubectl{}}
		h.r.Exec = g
		err := h.r.Run(t.Context(), "test.dom", false, dryRun)
		if !errors.Is(err, ErrHandled) {
			t.Fatalf("dry run %v: Run = %v, want ErrHandled", dryRun, err)
		}
		if want := "resolve\ngit"; h.recorded() != want {
			t.Errorf("dry run %v: record:\n%s\nwant:\n%s", dryRun, h.recorded(), want)
		}
		want := "[error] bootstrap: lo cannot check the submodules (git exited 2 in '" + base + "': fatal: boom), so it stops before the render. To render them as they are on disk, pass --allow-unpinned-submodules\n" + preflightStop
		if !strings.HasSuffix(h.errBuf.String(), want) {
			t.Errorf("dry run %v: stderr:\n%s\nwant it to end with:\n%s", dryRun, h.errBuf.String(), want)
		}
		if len(g.bash) != 0 {
			t.Errorf("dry run %v: a bash child ran: %q", dryRun, g.bash)
		}
	}
}

// With --allow-unpinned-submodules, and on a kind cluster, the default
// preflight only warns, and recover goes on: the doctor, the rebuild and
// the provision run after it. The flag reaches the provision child (its
// second argument), so the check after the rebuild decides in the same way.
func TestTheDefaultPreflightOnlyWarnsWithTheFlagOrOnAKindCluster(t *testing.T) {
	for _, m := range []struct {
		name, kind, arg string
		allow           bool
	}{
		{name: "the flag", kind: "KubeOne", arg: "1", allow: true},
		{name: "a kind cluster", kind: "Lo", arg: "0"},
	} {
		t.Run(m.name, func(t *testing.T) {
			h := newHarness(t)
			h.r.Force = true
			h.r.Preflight = nil
			h.r.Provision = nil // the bash bridge: its argv is the assertion
			h.r.AllowUnpinnedSubmodules = m.allow
			base := gitProject(t, h, m.kind)
			g := &gitFailRunner{h: h, kc: &fakeKubectl{nodes: "cp1  Ready  control-plane  1d  v1.31.0\n"}}
			h.r.Exec = g
			if err := h.r.Run(t.Context(), "test.dom", false, false); err != nil {
				t.Fatalf("Run: %v\n%s", err, h.all())
			}
			want := []string{"resolve", "git", "doctor", "rebuild", "bash lo-recover-provision"}
			got := h.record
			if len(got) != len(want) || !slices.Equal(got[:3], want[:3]) || !strings.HasPrefix(got[3], "rebuild ") || got[4] != want[4] {
				t.Errorf("record:\n%s\nwant the order %q", h.recorded(), want)
			}
			if line := "[warn] bootstrap: lo cannot check the submodules (git exited 2 in '" + base + "': fatal: boom)\n"; !strings.Contains(h.errBuf.String(), line) {
				t.Errorf("stderr:\n%s\nwant the line %q", h.errBuf.String(), line)
			}
			if strings.Contains(h.errBuf.String(), "[error]") {
				t.Errorf("stderr holds an [error] line:\n%s", h.errBuf.String())
			}
			if len(g.bash) != 1 || g.bash[0][len(g.bash[0])-1] != m.arg || g.bash[0][len(g.bash[0])-2] != "test.dom" {
				t.Errorf("provision child argv = %q, want test.dom %s at the end", g.bash, m.arg)
			}
		})
	}
}
