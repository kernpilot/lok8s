package recover

// hostkeys_test.go: the check of the driver and, for a KubeOne cluster, of
// the host keys (the pins, the --trust-host-key names and the server names
// of the descriptor) runs after the bootstrap preflight and before the
// doctor, the dry run, the consent and the rebuild. The provision phase
// runs the bash dispatch, so the check runs the bash read of the driver and
// the bash host key check, and the two reads of the driver must agree.

import (
	"context"
	"errors"
	"fmt"
	"os"
	"slices"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/testutil"
	"github.com/kernpilot/lok8s/internal/ui"
)

// driverStop is the recover line of a refusal of the driver check.
const driverStop = "[error] recover: the check of the driver and of the host keys failed (the driver of the spec, the pins of host-keys.yaml, the --trust-host-key names or the server names of the descriptor), so recover stops before the rebuild. Nothing was changed.\n"

// kubeoneSpec writes the spec of the harness with the driver kind.
func kubeoneSpec(t *testing.T, h *harness, kind string) {
	t.Helper()
	testutil.WriteFile(t, h.spec, "kind: "+kind+"\nmetadata:\n  name: test\nspec:\n  provider:\n    name: mock\n")
}

// rebuilt reports whether the rebuild ran.
func (h *harness) rebuilt() bool {
	return slices.ContainsFunc(h.record, func(s string) bool { return strings.HasPrefix(s, "rebuild") })
}

// A refusal of the bash check stops recover before the doctor and the
// rebuild, in a real run (with --force, --skip-rebuild or neither) and in a
// dry run. The check gets the domain and the spec.
func TestADriverCheckRefusalStopsBeforeTheDoctorAndTheRebuild(t *testing.T) {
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
			kubeoneSpec(t, h, "KubeOne")
			h.r.Force = m.force
			h.r.In = strings.NewReader("yes\n")
			h.r.DriverPreflight = func(ctx context.Context, d, spec string) (string, error) {
				h.record = append(h.record, "driver "+d+" "+spec)
				ui.ErrorTo(h.r.errOut(), "kubeone inventory: --trust-host-key names wroker-0, which is not a host of the descriptor.")
				return "", ErrHandled
			}
			err := h.r.Run(t.Context(), "test.dom", m.skipRebuild, m.dryRun)
			if !errors.Is(err, ErrHandled) {
				t.Fatalf("Run = %v, want ErrHandled", err)
			}
			if want := "resolve\ndriver test.dom " + h.spec; h.recorded() != want {
				t.Errorf("record:\n%s\nwant:\n%s", h.recorded(), want)
			}
			if !strings.HasSuffix(h.errBuf.String(), "[error] kubeone inventory: --trust-host-key names wroker-0, which is not a host of the descriptor.\n"+driverStop) {
				t.Errorf("stderr does not end with the refusal and the recover line:\n%s", h.errBuf.String())
			}
			for _, absent := range []string{"Proceed", "DRY RUN", "WOULD run", "⏱ doctor", "⏱ rebuild"} {
				if strings.Contains(h.all(), absent) {
					t.Errorf("output holds %q:\n%s", absent, h.all())
				}
			}
		})
	}
}

// An error that the check did not print gets a recover line of its own.
func TestADriverCheckErrorThatIsNotPrintedGetsALine(t *testing.T) {
	h := newHarness(t)
	kubeoneSpec(t, h, "KubeOne")
	h.r.Force = true
	h.r.DriverPreflight = func(ctx context.Context, d, spec string) (string, error) {
		return "", errors.New("the bash tree is missing")
	}
	if err := h.r.Run(t.Context(), "test.dom", false, false); !errors.Is(err, ErrHandled) {
		t.Fatalf("Run = %v, want ErrHandled", err)
	}
	if !strings.HasSuffix(h.errBuf.String(), "[error] recover: the bash tree is missing\n"+driverStop) {
		t.Errorf("stderr:\n%s", h.errBuf.String())
	}
	if h.rebuilt() {
		t.Errorf("the rebuild ran: %q", h.record)
	}
}

// The bash check runs for every driver (the driver file is checked for
// each), and its read must give the driver of the Go read: another driver,
// or none, stops recover before the rebuild.
func TestTheBashReadMustGiveTheDriverOfTheGoRead(t *testing.T) {
	for _, tc := range []struct{ kind, goKind string }{{"KubeOne", "kubeone"}, {"kubeone", "kubeone"}, {"Lo", "lo"}, {"Capi", "capi"}} {
		h := newHarness(t)
		kubeoneSpec(t, h, tc.kind)
		h.r.Force = true
		calls := 0
		h.r.DriverPreflight = func(ctx context.Context, d, spec string) (string, error) {
			calls++
			return tc.goKind, nil
		}
		if err := h.r.Run(t.Context(), "test.dom", false, false); err != nil || calls != 1 || !h.rebuilt() {
			t.Errorf("%s: Run = %v, calls %d, rebuilt %v\n%s", tc.kind, err, calls, h.rebuilt(), h.errBuf.String())
		}
	}
	for _, tc := range []struct{ bash, shown string }{{"lo", "lo"}, {"", "no driver"}, {"kubeone\nlo", "kubeone\nlo"}} {
		for _, dryRun := range []bool{false, true} {
			h := newHarness(t)
			kubeoneSpec(t, h, "KubeOne")
			h.r.Force = true
			h.r.DriverPreflight = func(ctx context.Context, d, spec string) (string, error) { return tc.bash, nil }
			if err := h.r.Run(t.Context(), "test.dom", false, dryRun); !errors.Is(err, ErrHandled) {
				t.Fatalf("bash %q: Run = %v, want ErrHandled", tc.bash, err)
			}
			want := "[error] recover: lo reads the driver of " + h.spec + " as kubeone, and the bash read of the provision dispatch reads it as " + ui.Shown(tc.shown) + ", so recover cannot tell which driver the provision runs.\n" + driverStop
			if !strings.HasSuffix(h.errBuf.String(), want) {
				t.Errorf("bash %q: stderr:\n%s\nwant the end:\n%s", tc.bash, h.errBuf.String(), want)
			}
			if h.rebuilt() || strings.Contains(h.all(), "DRY RUN") {
				t.Errorf("bash %q: the run went on: %q", tc.bash, h.record)
			}
		}
	}
}

// The check fails closed: a spec whose driver the Go read cannot read (no
// file, no kind, a kind that is not a bare name, two documents) stops
// recover before the doctor and the rebuild, also in a dry run, and the
// bash check does not run.
func TestADriverCheckThatCannotReadTheDriverStopsBeforeTheRebuild(t *testing.T) {
	for _, tc := range []struct{ name, spec, want string }{
		{"no file", "", "has no kind that lo can read"},
		{"no kind", "metadata:\n  name: test\n", "has no kind that lo can read"},
		{"a malformed kind", "kind: [KubeOne]\n", "is not one bare driver name"},
		{"two documents", "kind: Lo\n---\nkind: KubeOne\n", "is not one bare driver name"},
	} {
		for _, dryRun := range []bool{false, true} {
			t.Run(fmt.Sprintf("%s/dry-run=%v", tc.name, dryRun), func(t *testing.T) {
				h := newHarness(t)
				h.r.Force = true
				if tc.spec == "" {
					if err := os.Remove(h.spec); err != nil {
						t.Fatal(err)
					}
				} else {
					testutil.WriteFile(t, h.spec, tc.spec)
				}
				h.r.DriverPreflight = func(ctx context.Context, d, spec string) (string, error) {
					t.Error("the bash check ran for a spec whose driver cannot be read")
					return "", nil
				}
				if err := h.r.Run(t.Context(), "test.dom", false, dryRun); !errors.Is(err, ErrHandled) {
					t.Fatalf("Run = %v, want ErrHandled", err)
				}
				errText := h.errBuf.String()
				if !strings.Contains(errText, "[error] recover: ") || !strings.Contains(errText, h.spec) || !strings.Contains(errText, tc.want) {
					t.Errorf("stderr misses %q:\n%s", tc.want, errText)
				}
				if !strings.HasSuffix(errText, driverStop) {
					t.Errorf("stderr does not end with the recover line:\n%s", errText)
				}
				if h.recorded() != "resolve" {
					t.Errorf("record:\n%s\nwant only resolve", h.recorded())
				}
			})
		}
	}
}

// driverRunner plays the bash child of the default check: it records the
// argv and the environment, then prints stdout and stderr and exits with
// rc.
type driverRunner struct {
	kc             *fakeKubectl
	bash           []execx.Cmd
	stdout, stderr string
	rc             int
}

func (r *driverRunner) Run(ctx context.Context, c execx.Cmd) error {
	if c.Name != "bash" {
		return r.kc.Run(ctx, c)
	}
	r.bash = append(r.bash, c)
	fmt.Fprint(c.Stdout, r.stdout)
	fmt.Fprint(c.Stderr, r.stderr)
	if r.rc != 0 {
		return rcError(r.rc)
	}
	return nil
}

// The default check is the bash recover::driver_preflight in a child, with
// the domain, the spec and the host key opt-outs of this run in its
// environment. Its one line of stdout is the driver of the bash read. The
// cases are the results of the bash half at this boundary: a pass, a
// reader that fails (an older yq), a driver with no driver file, a host
// key refusal, and a read that gives another driver.
func TestTheDefaultDriverCheckRunsTheBashCheck(t *testing.T) {
	for _, tc := range []struct {
		name, kind     string
		stdout, stderr string
		rc             int
		wantEnd        string
	}{
		{name: "a pass", kind: "KubeOne", stdout: "kubeone\n"},
		{name: "a lo cluster", kind: "Lo", stdout: "lo\n"},
		{name: "a reader that fails", kind: "KubeOne", rc: 1,
			stderr:  "[error] recover: cannot read the driver of SPEC: yq did not finish the read (yq version v4.40.0). The read needs the yq that lo pins: run lo toolchain install.\n",
			wantEnd: "run lo toolchain install.\n" + driverStop},
		{name: "an unknown driver", kind: "Kubeon", rc: 1,
			stderr:  "[error] recover: the kind of SPEC names the driver kubeon, and lo has no such driver (TREE/drivers/kubeon/main), so the provision after the rebuild would stop.\n",
			wantEnd: "so the provision after the rebuild would stop.\n" + driverStop},
		{name: "a host key refusal", kind: "KubeOne", stdout: "kubeone\n", rc: 1,
			stderr:  "[error] kubeone inventory: no pinned host key for cp-0 in PIN.\n",
			wantEnd: "no pinned host key for cp-0 in PIN.\n" + driverStop},
		{name: "another driver", kind: "KubeOne", stdout: "lo\n",
			wantEnd: "reads it as lo, so recover cannot tell which driver the provision runs.\n" + driverStop},
	} {
		t.Run(tc.name, func(t *testing.T) {
			h := newHarness(t)
			kubeoneSpec(t, h, tc.kind)
			h.r.Force = true
			h.r.DriverPreflight = nil
			h.r.TrustHostKeys = []string{"cp-0=SHA256:fdpifSZgtMA8d8oWMAKYSZY3op/bzOVByGAqb6VFBEk"}
			h.r.AcceptNewHostKeys = true
			run := &driverRunner{kc: &fakeKubectl{}, stdout: tc.stdout, stderr: tc.stderr, rc: tc.rc}
			h.r.Exec = run
			err := h.r.Run(t.Context(), "test.dom", false, false)
			if len(run.bash) != 1 {
				t.Fatalf("bash children %d, want 1", len(run.bash))
			}
			c := run.bash[0]
			if len(c.Args) != 5 || c.Args[0] != "-c" || c.Args[1] != driverPreflightScript || c.Args[2] != "lo-recover-driver" || c.Args[3] != "test.dom" || c.Args[4] != h.spec {
				t.Errorf("argv %q", c.Args)
			}
			for _, want := range []string{"LOK8S_TRUST_HOST_KEYS=cp-0=SHA256:fdpifSZgtMA8d8oWMAKYSZY3op/bzOVByGAqb6VFBEk", "LOK8S_ACCEPT_NEW_HOST_KEYS=1", "PATH_LOK8S=" + h.r.Paths.Lok8s} {
				if !slices.Contains(c.Env, want) {
					t.Errorf("env lacks %q", want)
				}
			}
			if tc.wantEnd == "" {
				if err != nil || !h.rebuilt() {
					t.Errorf("Run = %v, rebuilt %v\n%s", err, h.rebuilt(), h.errBuf.String())
				}
				return
			}
			if !errors.Is(err, ErrHandled) || h.rebuilt() || !strings.HasSuffix(h.errBuf.String(), tc.wantEnd) {
				t.Errorf("Run = %v, rebuilt %v\n%s\nwant the end:\n%s", err, h.rebuilt(), h.errBuf.String(), tc.wantEnd)
			}
		})
	}
}
