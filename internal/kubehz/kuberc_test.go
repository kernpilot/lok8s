package kubehz

// kuberc_test.go: every kubectl apply of the agent deploy (the namespace,
// the bind Secret, its server-side dry run, the CronJob agent and the live
// agent) runs with the kubectl user defaults off (execx.KubeRCOff). The
// applies run through applyPrivate: kapply.RunPrivate sets the override
// on each kubectl it runs. The other kubectl children of Context.run get
// it from execx.KubectlEnv, and the reads of the deploy get it from
// deployRead and deployReadBoth. The bash twin is libs/kubehz/deploy (the
// KUBERC=off prefix). The claim patch of `lo kubehz claim` is a write too:
// it sets the override on its own Cmd (the bash twin: libs/kubehz/main). So
// do the delete of the one-off identity bootstrap Job and the untaint of a
// single-node handover receive (the bash twins: libs/kubehz/deploy and
// libs/kubehz/handover).

import (
	"bytes"
	"encoding/base64"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/testutil"
)

// kubercSaveConfig is a kuberc that turns --save-config on for create.
const kubercSaveConfig = `apiVersion: kubectl.config.k8s.io/v1beta1
kind: Preference
defaults:
- command: create
  options:
  - name: save-config
    default: "true"
`

// kubercSavesConfig reports whether kubectl would read a --save-config
// default for c, as kubectl finds its kuberc: none with KUBERC=off, else the
// file that KUBERC names, else $HOME/.kube/kuberc.
func kubercSavesConfig(c execx.Cmd) bool {
	if execx.KubeRCIsOff(c.Env) {
		return false
	}
	path := os.Getenv("KUBERC")
	if path == "" {
		path = filepath.Join(os.Getenv("HOME"), ".kube", "kuberc")
	}
	raw, err := os.ReadFile(path)
	return err == nil && strings.Contains(string(raw), "name: save-config")
}

func TestDeployAppliesRunWithKubeRCOff(t *testing.T) {
	h := newHarness(t)
	work := renderInto(t, h, "operator", "managed")
	writeBindSecret(t, h, "acme.example.com", testBindSecret)
	bindStageLogger(h, "")
	mustOK(t, h.ctx.deployApply(t.Context(), work, "acme.example.com", "operator", "managed"), h.output())
	applies := 0
	for _, c := range h.runner.calls {
		if c.Name != "kubectl" || !slices.Contains(c.Args, "apply") {
			continue
		}
		applies++
		if !execx.KubeRCIsOff(c.Env) {
			t.Errorf("%s runs without %s", argvLine(c), execx.KubeRCOff)
		}
	}
	// The preflight (the namespace, the server-side dry run of the bind
	// Secret), the CronJob agent, the stage (the namespace, the bind
	// Secret), the live agent.
	if applies != 6 {
		t.Errorf("applies = %d, want 6:\n%v", applies, h.runner.lines())
	}
}

// The render of the bind Secret (create secret --dry-run=client) feeds the
// apply, so it runs with the kubectl user defaults off too: a kuberc default
// such as --append-hash would rename the Secret that the apply sends. The
// preflight and the stage render it once each.
func TestBindSecretRenderRunsWithKubeRCOff(t *testing.T) {
	h := newHarness(t)
	work := renderInto(t, h, "operator", "managed")
	writeBindSecret(t, h, "acme.example.com", testBindSecret)
	bindStageLogger(h, "")
	mustOK(t, h.ctx.deployApply(t.Context(), work, "acme.example.com", "operator", "managed"), h.output())
	renders := 0
	for _, c := range h.runner.calls {
		if c.Name != "kubectl" || !slices.Contains(c.Args, "--dry-run=client") {
			continue
		}
		renders++
		if !execx.KubeRCIsOff(c.Env) {
			t.Errorf("the render %s runs with Env %q, want %s as the last KUBERC entry", argvLine(c), c.Env, execx.KubeRCOff)
		}
	}
	if renders != 2 {
		t.Errorf("renders = %d, want 2:\n%v", renders, h.runner.lines())
	}
}

// A kuberc with a --save-config default for create puts the annotation
// kubectl.kubernetes.io/last-applied-configuration on the rendered bind
// Secret, and that annotation holds the Secret data. The render runs with
// the kuberc off, so the applies (the server dry run of the preflight and
// the stage) send the Secret without it. The fake kubectl reads the kuberc
// as kubectl does (kubercSavesConfig). bats: "stage_bind_secret: a kuberc
// with --save-config for create does not reach the rendered bind Secret".
func TestBindSecretRenderIgnoresAKubercWithSaveConfig(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("KUBERC", "")
	testutil.WriteFile(t, filepath.Join(home, ".kube", "kuberc"), kubercSaveConfig)
	if !kubercSavesConfig(execx.Cmd{Name: "kubectl"}) {
		t.Fatal("the fake kubectl does not find the kuberc with --save-config")
	}
	h := newHarness(t)
	work := renderInto(t, h, "operator", "managed")
	writeBindSecret(t, h, "acme.example.com", testBindSecret)
	bindStageLogger(h, "")
	staged := h.runner.handler
	h.runner.handler = func(c execx.Cmd, stdin string) error {
		if !strings.Contains(argvLine(c), "create secret generic kubehz-agent-bind") || !kubercSavesConfig(c) {
			return staged(c, stdin)
		}
		// kubectl create --save-config: the annotation holds the object,
		// the Secret data too.
		out := c.Stdout
		var rendered bytes.Buffer
		c.Stdout = &rendered
		if err := staged(c, stdin); err != nil {
			return err
		}
		annotation := "metadata:\n  annotations:\n    kubectl.kubernetes.io/last-applied-configuration: " +
			`'{"data":{"bind-secret":"` + base64.StdEncoding.EncodeToString([]byte(stdin)) + `"}}'` + "\n"
		io.WriteString(out, strings.Replace(rendered.String(), "metadata:\n", annotation, 1))
		return nil
	}
	mustOK(t, h.ctx.deployApply(t.Context(), work, "acme.example.com", "operator", "managed"), h.output())
	applied := stdinsOf(h, "apply --server-side")
	if len(applied) != 2 {
		t.Fatalf("server-side applies of the bind Secret = %d, want 2 (the preflight and the stage):\n%v", len(applied), h.runner.lines())
	}
	for _, in := range applied {
		if !strings.Contains(in, "name: kubehz-agent-bind") {
			t.Errorf("an apply sends no bind Secret:\n%s", in)
		}
		if strings.Contains(in, "last-applied-configuration") {
			t.Errorf("an apply sends the rendered bind Secret with the kuberc annotation:\n%s", in)
		}
	}
}

// The claim patch runs with KUBERC=off; the read of the ConfigMap before it
// keeps the kuberc of the user.
func TestClaimPatchRunsWithKubeRCOff(t *testing.T) {
	h := newHarness(t)
	kubectlStub(h, false, false)
	mustOK(t, h.ctx.Claim(t.Context(), "khzn_batsPlacedNonce_43charsBase64urlValue000"), h.output())
	patches := 0
	for _, c := range h.runner.calls {
		if c.Name != "kubectl" || !slices.Contains(c.Args, "patch") {
			if execx.KubeRCIsOff(c.Env) {
				t.Errorf("the read %s runs with %s", argvLine(c), execx.KubeRCOff)
			}
			continue
		}
		patches++
		if !execx.KubeRCIsOff(c.Env) {
			t.Errorf("%s runs without %s", argvLine(c), execx.KubeRCOff)
		}
	}
	if patches != 1 {
		t.Errorf("patches = %d, want 1:\n%v", patches, h.runner.lines())
	}
}

// The deploy deletes the one-off identity bootstrap Job after it completed,
// with the kubectl user defaults off: a kuberc default such as
// --dry-run=client would keep the Job.
func TestIdentityBootstrapJobDeleteRunsWithKubeRCOff(t *testing.T) {
	h := newHarness(t)
	work := renderInto(t, h, "operator", "managed")
	// Empty before the bootstrap, filled once the one-off Job completed.
	completed := false
	kubectlLogger(h, func(c execx.Cmd) (bool, error) {
		if strings.Contains(argvLine(c), "wait --for=condition=complete") {
			completed = true
			return false, nil
		}
		if strings.Contains(argvLine(c), "get secret kubehz-agent ") && !completed {
			return true, nil
		}
		return false, nil
	})
	mustOK(t, h.ctx.deployApply(t.Context(), work, "acme.example.com", "operator", "managed"), h.output())
	deletes := 0
	for _, c := range h.runner.calls {
		if c.Name != "kubectl" || !slices.Contains(c.Args, "delete") {
			continue
		}
		if !slices.ContainsFunc(c.Args, func(a string) bool { return strings.HasPrefix(a, "kubehz-heartbeat-bootstrap-") }) {
			continue
		}
		deletes++
		if !execx.KubeRCIsOff(c.Env) {
			t.Errorf("%s runs without %s", argvLine(c), execx.KubeRCOff)
		}
	}
	if deletes != 1 {
		t.Errorf("deletes of the bootstrap Job = %d, want 1:\n%v", deletes, h.runner.lines())
	}
}

// A single-node handover receive removes the control-plane taint, with the
// kubectl user defaults off.
func TestHandoverUntaintRunsWithKubeRCOff(t *testing.T) {
	ho := newHandover(t)
	taints := 0
	ho.mockNodeBinaries(map[string]func(c execx.Cmd) error{
		"kubectl": func(c execx.Cmd) error {
			if slices.Contains(c.Args, "taint") {
				taints++
				if !execx.KubeRCIsOff(c.Env) {
					t.Errorf("%s runs without %s", argvLine(c), execx.KubeRCOff)
				}
			}
			return nil
		},
	})
	mustOK(t, ho.receive(ReceiveOpts{Snapshot: ho.snapshot, SingleNode: true}), ho.output())
	if taints != 1 {
		t.Errorf("taints = %d, want 1:\n%s", taints, strings.Join(ho.calls, "\n"))
	}
}
