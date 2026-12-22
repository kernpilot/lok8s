package cli

// hostkeys_flags_test.go covers the wiring of the KubeOne host key pins in
// the command tree: the two opt-out flags of lo provision and lo recover
// (checked before any child, handed to the provider bridge and to the
// recover Runner), and the Go-only lo kubeone host-keys commands. The exec
// seam is a fake; nothing reaches a cluster or bash.

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/driver/kubeone"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/provider/bridge"
	"github.com/kernpilot/lok8s/internal/recover"
	"github.com/kernpilot/lok8s/internal/testutil"
)

const (
	trustCP     = "cp-0=SHA256:fdpifSZgtMA8d8oWMAKYSZY3op/bzOVByGAqb6VFBEk"
	trustWorker = "worker-0=SHA256:a5nKWJuQVNgxGJNZfo9ZO+pJQORRB7xzbDp8/jWOHwE"
)

func TestHostKeyFlagsOnProvisionAndRecoverOnly(t *testing.T) {
	root := NewRoot(synthProject(t))
	for _, name := range []string{"provision", "recover"} {
		cmd, _, err := root.Find([]string{name})
		if err != nil {
			t.Fatal(err)
		}
		trust, accept := cmd.Flags().Lookup(trustHostKeyFlag), cmd.Flags().Lookup(acceptNewHostKeysFlag)
		if trust == nil || trust.Value.Type() != "stringArray" || trust.Usage != trustHostKeyHelp {
			t.Errorf("lo %s --%s = %+v", name, trustHostKeyFlag, trust)
		}
		if accept == nil || accept.Value.Type() != "bool" || accept.Usage != acceptNewHostKeysHelp {
			t.Errorf("lo %s --%s = %+v", name, acceptNewHostKeysFlag, accept)
		}
	}
	for _, name := range []string{"up", "bootstrap", "destroy", "status"} {
		cmd, _, _ := root.Find([]string{name})
		if cmd.Flags().Lookup(trustHostKeyFlag) != nil || cmd.Flags().Lookup(acceptNewHostKeysFlag) != nil {
			t.Errorf("lo %s has a host key opt-out", name)
		}
	}
	// The help texts are the argsh ones of both bash commands.
	for _, lib := range []string{"provision", "recover"} {
		raw, err := os.ReadFile(filepath.Join("..", "assets", "lok8s", "libs", lib))
		if err != nil {
			t.Fatal(err)
		}
		for _, want := range []string{"'trust-host-key|:'", "'" + trustHostKeyHelp + "'", "'accept-new-host-keys|:+'", "'" + acceptNewHostKeysHelp + "'"} {
			if !strings.Contains(string(raw), want) {
				t.Errorf("libs/%s lacks %s", lib, want)
			}
		}
	}
}

// A bad value stops lo provision before any child runs (the scriptRunner
// fails the test on an exec): a typo must not wait for a server reconcile.
func TestProvisionChecksTrustHostKeyFirst(t *testing.T) {
	p, r, _ := orchestrateProject(t)
	for _, tc := range []struct {
		args []string
		want string
	}{
		{[]string{"--trust-host-key", "cp-0=SHA256:short"}, "[error] --trust-host-key takes <name>=SHA256:<fingerprint>: the server name of a host of the descriptor, and the SHA256 fingerprint of its ECDSA host key (SHA256: and 43 base64 characters, as ssh-keygen -l prints it).\n"},
		{[]string{"--trust-host-key", "cp-0=" + strings.TrimPrefix(trustCP, "cp-0=") + "\n"}, "[error] --trust-host-key takes <name>=SHA256:<fingerprint>"},
		{[]string{"--trust-host-key", "../x=SHA256:fdpifSZgtMA8d8oWMAKYSZY3op/bzOVByGAqb6VFBEk"}, "[error] --trust-host-key takes <name>=SHA256:<fingerprint>"},
		{[]string{"--trust-host-key", trustCP, "--trust-host-key", "cp-0=SHA256:a5nKWJuQVNgxGJNZfo9ZO+pJQORRB7xzbDp8/jWOHwE"}, "[error] --trust-host-key names cp-0 twice.\n"},
	} {
		argv := append([]string{"provision", "--domain", "beta.cloud", "-f"}, tc.args...)
		_, stderr, err := runLo(t, NewRoot(p), argv...)
		if !errors.Is(err, ErrHandled) || !strings.Contains(stderr, tc.want) {
			t.Errorf("lo %q: err=%v stderr=%q", argv, err, stderr)
		}
		if strings.Contains(stderr, "lo provision: domain") {
			t.Errorf("lo %q: the check ran after the dispatch started: %q", argv, stderr)
		}
	}
	if len(r.calls) != 0 {
		t.Errorf("children ran: %q", r.calls)
	}
	if _, stderr, err := runLo(t, NewRoot(p), "recover", "beta.cloud", "--trust-host-key", "x"); !errors.Is(err, ErrHandled) || !strings.Contains(stderr, "[error] --trust-host-key takes <name>=SHA256:<fingerprint>") {
		t.Errorf("recover: err=%v stderr=%q", err, stderr)
	}
}

// newDispatcher hands the flags to the provider bridge, which gives them to
// the inventory child (bridge.HostKeyEnv).
func TestProvisionHandsTheHostKeyFlagsToTheBridge(t *testing.T) {
	p := synthProject(t)
	for _, tc := range []struct {
		argv   []string
		trust  []string
		accept bool
	}{
		{[]string{"--trust-host-key", trustCP, "--trust-host-key=" + trustWorker, "--accept-new-host-keys"}, []string{trustCP, trustWorker}, true},
		{nil, nil, false},
	} {
		cmd, _, err := NewRoot(p).Find([]string{"provision"})
		if err != nil {
			t.Fatal(err)
		}
		if err := cmd.ParseFlags(tc.argv); err != nil {
			t.Fatal(err)
		}
		loader, ok := newDispatcher(cmd, p).Providers.(*bridge.Loader)
		if !ok {
			t.Fatal("the dispatcher's providers are not the bridge")
		}
		if strings.Join(loader.TrustHostKeys, ",") != strings.Join(tc.trust, ",") || loader.AcceptNewHostKeys != tc.accept {
			t.Errorf("%q: loader trust=%q accept=%t", tc.argv, loader.TrustHostKeys, loader.AcceptNewHostKeys)
		}
	}
	// A command without the flags (up) gives the bridge none.
	cmd, _, _ := NewRoot(p).Find([]string{"up"})
	if loader := newDispatcher(cmd, p).Providers.(*bridge.Loader); len(loader.TrustHostKeys) != 0 || loader.AcceptNewHostKeys {
		t.Errorf("lo up: loader trust=%q accept=%t", loader.TrustHostKeys, loader.AcceptNewHostKeys)
	}
}

func TestRecoverGivesTheHostKeyFlagsToTheRunner(t *testing.T) {
	p := synthProject(t)
	t.Setenv("DOMAIN_NAME", "")
	old := runRecover
	t.Cleanup(func() { runRecover = old })
	var got *recover.Runner
	runRecover = func(_ context.Context, r *recover.Runner, _ string, _, _ bool) error {
		got = r
		return nil
	}
	if _, stderr, err := runLo(t, NewRoot(p), "recover", "sub.cloud", "--trust-host-key", trustCP, "--accept-new-host-keys"); err != nil {
		t.Fatalf("err=%v stderr=%q", err, stderr)
	}
	if got == nil || strings.Join(got.TrustHostKeys, ",") != trustCP || !got.AcceptNewHostKeys {
		t.Errorf("Runner = %+v", got)
	}
	got = nil
	if _, _, err := runLo(t, NewRoot(p), "recover", "sub.cloud", "--trust-host-key", "cp-0"); !errors.Is(err, ErrHandled) || got != nil {
		t.Errorf("a bad value: err=%v, Runner built: %t", err, got != nil)
	}
}

// kubeoneProject is orchestrateProject with the kubeconfig of beta.cloud
// and the declared-host read replaced (it would run bash).
func kubeoneProject(t *testing.T) (*scriptRunner, string) {
	t.Helper()
	p, r, _ := orchestrateProject(t)
	// provision.WriteProviderConfig exports both: restore them after the test.
	t.Setenv("PROVIDER_DOMAIN", "")
	t.Setenv("PROVIDER_CONFIG_FILE", "")
	testutil.WriteFile(t, filepath.Join(p.Base, ".kubeconfig", "beta.yaml"), "apiVersion: v1\nkind: Config\n")
	old := hostKeyDeclared
	hostKeyDeclared = func(context.Context, *bridge.Loader, string) ([]string, error) {
		return []string{"beta-cp", "beta-w"}, nil
	}
	t.Cleanup(func() { hostKeyDeclared = old })
	return r, p.Base
}

func fixtureKey(t *testing.T, name string) string {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join("..", "driver", "kubeone", "testdata", "host-key-fixtures.env"))
	if err != nil {
		t.Fatal(err)
	}
	for line := range strings.SplitSeq(string(raw), "\n") {
		if v, ok := strings.CutPrefix(line, name+"="); ok {
			return v
		}
	}
	t.Fatalf("fixture %s missing", name)
	return ""
}

// kubectlWords splits the argv of a kubectl call of the capture: the
// kubeconfig, and the words after the global flags (--kubeconfig <file>,
// --request-timeout=<d>), so a fake reads the verb wherever the flags end.
func kubectlWords(args []string) (kubeconfig string, words []string) {
	for i := 0; i < len(args); i++ {
		switch a := args[i]; {
		case a == "--kubeconfig" && i+1 < len(args):
			kubeconfig = args[i+1]
			i++
		case strings.HasPrefix(a, "--request-timeout="):
		default:
			return kubeconfig, args[i:]
		}
	}
	return kubeconfig, nil
}

func TestKubeoneHostKeysCaptureEndToEnd(t *testing.T) {
	r, base := kubeoneProject(t)
	ec1 := fixtureKey(t, "EC1")
	r.handler = func(c execx.Cmd) error {
		kc, words := kubectlWords(c.Args)
		if c.Name != "kubectl" || kc != filepath.Join(base, ".kubeconfig", "beta.yaml") || len(words) == 0 {
			return fmt.Errorf("unexpected %s %q", c.Name, c.Args)
		}
		switch words[0] {
		case "get":
			if len(words) > 1 && words[1] == "nodes" {
				_, err := io.WriteString(c.Stdout, `{"items":[{"metadata":{"name":"beta-cp"},"status":{"conditions":[{"type":"Ready","status":"True"}]}}]}`)
				return err
			}
			read := map[string]any{"name": "read", "state": map[string]any{"terminated": map[string]any{"message": "ecdsa-sha2-nistp256 " + ec1 + " root@beta-cp\n"}}}
			status := map[string]any{"phase": "Succeeded", "containerStatuses": []any{read}}
			b, _ := json.Marshal(map[string]any{"spec": map[string]any{"nodeName": "beta-cp"}, "status": status})
			_, err := c.Stdout.Write(b)
			return err
		case "create":
			_, _ = io.Copy(io.Discard, c.Stdin)
			_, err := io.WriteString(c.Stdout, "pod/lo-host-key-x1\n")
			return err
		case "delete":
			return nil
		}
		return fmt.Errorf("unexpected %q", c.Args)
	}
	stdout, stderr, err := runLo(t, NewRoot(synthProjectAt(t, base)), "kubeone", "host-keys", "capture", "--domain", "beta.cloud")
	if err != nil {
		t.Fatalf("err=%v\n%s", err, stderr)
	}
	if !strings.HasPrefix(stdout, "beta-cp\t"+fixtureKey(t, "EC1_FP")+"\tnew\n") || !strings.Contains(stderr, "[warn] kubeone host-keys: skipping beta-w") {
		t.Errorf("stdout=%q stderr=%q", stdout, stderr)
	}
	pins, err := kubeone.ReadHostKeys(filepath.Join(base, "clusters", "beta.cloud", "host-keys.yaml"))
	if err != nil || pins["beta-cp"] != "ecdsa-sha2-nistp256 "+ec1 || len(pins) != 1 {
		t.Errorf("pins = %v, %v", pins, err)
	}
	if !r.has("kubectl --kubeconfig " + filepath.Join(base, ".kubeconfig", "beta.yaml") + " --request-timeout=30s delete pod -n kube-system -l lok8s.dev/host-key-capture=") {
		t.Errorf("no delete of the pods: %q", r.calls)
	}

	stdout, stderr, err = runLo(t, NewRoot(synthProjectAt(t, base)), "kubeone", "host-keys", "forget", "beta-cp", "--domain", "beta.cloud")
	if err != nil || stdout != "beta-cp\tforgotten\nlo wrote "+filepath.Join(base, "clusters", "beta.cloud", "host-keys.yaml")+". Commit host-keys.yaml.\n" {
		t.Errorf("forget: err=%v stdout=%q stderr=%q", err, stdout, stderr)
	}
}

func TestKubeoneHostKeysRefusals(t *testing.T) {
	r, base := kubeoneProject(t)
	for _, tc := range []struct {
		argv []string
		want string
	}{
		{[]string{"--domain", "alpha.dev"}, "[error] kubeone host-keys: alpha.dev is a lo cluster, not a KubeOne cluster.\n"},
		{[]string{"--domain", "gamma.app"}, "[error] kubeone host-keys: gamma.app is a deployment domain"},
		{[]string{"--domain", "nope.dev"}, "No cluster.lok8s.yaml or deploy.lok8s.yaml found in clusters/nope.dev/"},
		{[]string{"--domain", "beta.cloud", "extra"}, "Error: too many arguments: extra"},
	} {
		argv := append([]string{"kubeone", "host-keys", "capture"}, tc.argv...)
		_, stderr, err := runLo(t, NewRoot(synthProjectAt(t, base)), argv...)
		if err == nil || !strings.Contains(stderr, tc.want) {
			t.Errorf("lo %q: err=%v stderr=%q", argv, err, stderr)
		}
	}
	if err := os.Remove(filepath.Join(base, ".kubeconfig", "beta.yaml")); err != nil {
		t.Fatal(err)
	}
	_, stderr, err := runLo(t, NewRoot(synthProjectAt(t, base)), "kubeone", "host-keys", "capture", "--domain", "beta.cloud")
	if !errors.Is(err, ErrHandled) || !strings.Contains(stderr, "[error] kubeone host-keys: no kubeconfig at "+filepath.Join(base, ".kubeconfig", "beta.yaml")) {
		t.Errorf("no kubeconfig: err=%v stderr=%q", err, stderr)
	}
	if len(r.calls) != 0 {
		t.Errorf("children ran: %q", r.calls)
	}
}
