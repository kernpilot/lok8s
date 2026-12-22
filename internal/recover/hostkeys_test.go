package recover

// hostkeys_test.go: the host key check of a KubeOne cluster (the
// --trust-host-key names, the server names of the descriptor and the pin
// file) runs after the bootstrap preflight and before the doctor, the dry
// run, the consent and the rebuild. Before it, the KubeOne inventory of the
// provision phase found a --trust-host-key name with a typo only after the
// rebuild had reset the nodes.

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

// hostKeysStop is the recover line of a refusal of the host key check.
const hostKeysStop = "[error] recover: the host key check failed (the --trust-host-key names, the server names of the descriptor or host-keys.yaml), so recover stops before the rebuild. Nothing was changed.\n"

// kubeoneSpec writes the spec of the harness with the driver kind.
func kubeoneSpec(t *testing.T, h *harness, kind string) {
	t.Helper()
	testutil.WriteFile(t, h.spec, "kind: "+kind+"\nmetadata:\n  name: test\nspec:\n  provider:\n    name: mock\n")
}

// A refusal of the host key check stops recover before the doctor and the
// rebuild, in a real run (with --force, --skip-rebuild or neither) and in a
// dry run. The check gets the provider config and the pin file of the
// domain.
func TestAHostKeysRefusalStopsBeforeTheDoctorAndTheRebuild(t *testing.T) {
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
			h.r.HostKeysPreflight = func(ctx context.Context, configFile, pinFile string) error {
				h.record = append(h.record, "host-keys "+configFile+" "+pinFile)
				ui.ErrorTo(h.r.errOut(), "kubeone inventory: --trust-host-key names wroker-0, which is not a host of the descriptor.")
				return ErrHandled
			}
			err := h.r.Run(t.Context(), "test.dom", m.skipRebuild, m.dryRun)
			if !errors.Is(err, ErrHandled) {
				t.Fatalf("Run = %v, want ErrHandled", err)
			}
			pin := filepath.Join(h.r.Paths.Clusters, "test.dom", "host-keys.yaml")
			if want := "resolve\nhost-keys " + h.cfg + " " + pin; h.recorded() != want {
				t.Errorf("record:\n%s\nwant:\n%s", h.recorded(), want)
			}
			if !strings.HasSuffix(h.errBuf.String(), "[error] kubeone inventory: --trust-host-key names wroker-0, which is not a host of the descriptor.\n"+hostKeysStop) {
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
func TestAHostKeysErrorThatIsNotPrintedGetsALine(t *testing.T) {
	h := newHarness(t)
	kubeoneSpec(t, h, "KubeOne")
	h.r.Force = true
	h.r.HostKeysPreflight = func(ctx context.Context, configFile, pinFile string) error {
		return errors.New("the bash tree is missing")
	}
	if err := h.r.Run(t.Context(), "test.dom", false, false); !errors.Is(err, ErrHandled) {
		t.Fatalf("Run = %v, want ErrHandled", err)
	}
	if !strings.HasSuffix(h.errBuf.String(), "[error] recover: the bash tree is missing\n"+hostKeysStop) {
		t.Errorf("stderr:\n%s", h.errBuf.String())
	}
	if slices.ContainsFunc(h.record, func(s string) bool { return strings.HasPrefix(s, "rebuild") }) {
		t.Errorf("the rebuild ran: %q", h.record)
	}
}

// The check runs for a KubeOne cluster only: a lo cluster, and a spec
// whose driver cannot be read, have no pins.
func TestTheHostKeysCheckRunsForAKubeOneClusterOnly(t *testing.T) {
	for kind, want := range map[string]bool{"KubeOne": true, "kubeone": true, "Lo": false, "Capi": false} {
		h := newHarness(t)
		kubeoneSpec(t, h, kind)
		h.r.Force = true
		called := false
		h.r.HostKeysPreflight = func(ctx context.Context, configFile, pinFile string) error {
			called = true
			return nil
		}
		if err := h.r.Run(t.Context(), "test.dom", false, false); err != nil {
			t.Fatalf("%s: Run = %v\n%s", kind, err, h.errBuf.String())
		}
		if called != want {
			t.Errorf("%s: the check ran = %v, want %v", kind, called, want)
		}
	}
	// No spec file: no driver, no check.
	h := newHarness(t)
	h.r.Force = true
	h.r.HostKeysPreflight = func(ctx context.Context, configFile, pinFile string) error {
		t.Error("the check ran without a spec")
		return nil
	}
	if err := h.r.Run(t.Context(), "test.dom", false, false); err != nil {
		t.Fatalf("Run = %v", err)
	}
}

// The check fails closed: a spec whose driver cannot be read (no file, no
// kind, a kind that is not a bare name, two documents) stops recover before
// the doctor and the rebuild, also in a dry run.
func TestAHostKeysCheckThatCannotReadTheDriverStopsBeforeTheRebuild(t *testing.T) {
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
				h.r.HostKeysPreflight = func(ctx context.Context, configFile, pinFile string) error {
					t.Error("the bash check ran for a spec whose driver cannot be read")
					return nil
				}
				if err := h.r.Run(t.Context(), "test.dom", false, dryRun); !errors.Is(err, ErrHandled) {
					t.Fatalf("Run = %v, want ErrHandled", err)
				}
				errText := h.errBuf.String()
				if !strings.Contains(errText, "[error] recover: ") || !strings.Contains(errText, h.spec) || !strings.Contains(errText, tc.want) {
					t.Errorf("stderr misses %q:\n%s", tc.want, errText)
				}
				if !strings.HasSuffix(errText, hostKeysStop) {
					t.Errorf("stderr does not end with the recover line:\n%s", errText)
				}
				if h.recorded() != "resolve" {
					t.Errorf("record:\n%s\nwant only resolve", h.recorded())
				}
			})
		}
	}
}

// hostKeysRunner answers the bash child of the default check: it records
// the argv and the environment, prints a refusal and fails.
type hostKeysRunner struct {
	kc   *fakeKubectl
	bash []execx.Cmd
	fail bool
}

func (r *hostKeysRunner) Run(ctx context.Context, c execx.Cmd) error {
	if c.Name != "bash" {
		return r.kc.Run(ctx, c)
	}
	r.bash = append(r.bash, c)
	if r.fail {
		fmt.Fprintln(c.Stderr, "[error] kubeone inventory: the descriptor declares worker-0 twice, so lo cannot tell which host has which pin. Give each server its own name.")
		return rcError(1)
	}
	return nil
}

// The default check is the bash kubeone::host_keys_preflight in a child,
// with the config, the pin file and the host key opt-outs of this run in
// its environment. Its refusal stops recover before the rebuild.
func TestTheDefaultHostKeysCheckRunsTheBashCheck(t *testing.T) {
	for _, fail := range []bool{false, true} {
		h := newHarness(t)
		kubeoneSpec(t, h, "KubeOne")
		h.r.Force = true
		h.r.HostKeysPreflight = nil
		h.r.TrustHostKeys = []string{"cp-0=SHA256:fdpifSZgtMA8d8oWMAKYSZY3op/bzOVByGAqb6VFBEk"}
		h.r.AcceptNewHostKeys = true
		run := &hostKeysRunner{kc: &fakeKubectl{}, fail: fail}
		h.r.Exec = run
		err := h.r.Run(t.Context(), "test.dom", false, false)
		if len(run.bash) != 1 {
			t.Fatalf("fail %v: bash children %d, want 1", fail, len(run.bash))
		}
		c := run.bash[0]
		pin := filepath.Join(h.r.Paths.Clusters, "test.dom", "host-keys.yaml")
		if len(c.Args) != 5 || c.Args[0] != "-c" || c.Args[1] != hostKeysPreflightScript || c.Args[2] != "lo-recover-host-keys" || c.Args[3] != h.cfg || c.Args[4] != pin {
			t.Errorf("fail %v: argv %q", fail, c.Args)
		}
		for _, want := range []string{"LOK8S_TRUST_HOST_KEYS=cp-0=SHA256:fdpifSZgtMA8d8oWMAKYSZY3op/bzOVByGAqb6VFBEk", "LOK8S_ACCEPT_NEW_HOST_KEYS=1"} {
			if !slices.Contains(c.Env, want) {
				t.Errorf("fail %v: env lacks %q", fail, want)
			}
		}
		rebuilt := slices.ContainsFunc(h.record, func(s string) bool { return strings.HasPrefix(s, "rebuild") })
		if fail {
			if !errors.Is(err, ErrHandled) || rebuilt || !strings.HasSuffix(h.errBuf.String(), "Give each server its own name.\n"+hostKeysStop) {
				t.Errorf("a refusal: Run = %v, rebuilt %v\n%s", err, rebuilt, h.errBuf.String())
			}
		} else if err != nil || !rebuilt {
			t.Errorf("a pass: Run = %v, rebuilt %v\n%s", err, rebuilt, h.errBuf.String())
		}
	}
}
