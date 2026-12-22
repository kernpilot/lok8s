package kubeone

// capture_test.go drives `lo kubeone host-keys capture` against a fake
// kubectl (execx.Runner): the pod each Node gets, the read of the key from
// the pod status (never `kubectl logs`), the checks of the termination
// message, the merge with the pins (a pin is never replaced), the cleanup
// of the pods on success, on an error and on a cancel, and forget. Nothing
// reaches a cluster.

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/kernpilot/lok8s/internal/clock"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/testutil"
)

// fakeKube answers the kubectl calls of a capture.
type fakeKube struct {
	nodes     string                    // the answer of get nodes
	messages  map[string]string         // node → termination message
	phases    map[string]string         // node → phase (default Succeeded)
	waiting   map[string]string         // node → waiting reason
	createErr map[string]bool           // node → the create fails
	onGet     func(ctx context.Context) // runs on each get pod
	onDelete  func()                    // runs on the delete of the pods (the cleanup)
	stall     string                    // "create -f" or "get pod": that call waits for the end of ctx
	sidecar   string                    // a container status before the one of "read", with this message
	onNode    string                    // spec.nodeName of each pod (default: the node of the pod)
	calls     []execx.Cmd
	callErr   []error // ctx.Err() at the time of each call
	created   []map[string]any
	podNode   map[string]string // pod name → node
}

func (f *fakeKube) Run(ctx context.Context, c execx.Cmd) error {
	f.calls = append(f.calls, c)
	f.callErr = append(f.callErr, ctx.Err())
	if f.podNode == nil {
		f.podNode = map[string]string{}
	}
	args := c.Args
	if len(args) < 4 || args[0] != "--kubeconfig" || args[2] != "--request-timeout=30s" {
		return fmt.Errorf("unexpected argv %q", args)
	}
	args = args[3:]
	if f.stall != "" && len(args) > 1 && args[0]+" "+args[1] == f.stall {
		<-ctx.Done()
		return ctx.Err()
	}
	out := c.Stdout
	if out == nil {
		out = io.Discard
	}
	switch {
	case args[0] == "get" && args[1] == "nodes":
		_, err := io.WriteString(out, f.nodes)
		return err
	case args[0] == "create":
		raw, err := io.ReadAll(c.Stdin)
		if err != nil {
			return err
		}
		var pod map[string]any
		if err := json.Unmarshal(raw, &pod); err != nil {
			return err
		}
		f.created = append(f.created, pod)
		node := pod["spec"].(map[string]any)["nodeName"].(string)
		if f.createErr[node] {
			fmt.Fprintln(c.Stderr, `Error from server (Forbidden): pods "lo-host-key-x" is forbidden: violates PodSecurity "baseline:latest": hostPath volumes`)
			return errors.New("exit status 1")
		}
		name := "lo-host-key-" + node
		f.podNode[name] = node
		_, err = fmt.Fprintf(out, "pod/%s\n", name)
		return err
	case args[0] == "get" && args[1] == "pod":
		if f.onGet != nil {
			f.onGet(ctx)
		}
		node := f.podNode[args[2]]
		phase := f.phases[node]
		if phase == "" {
			phase = "Succeeded"
		}
		st := map[string]any{"phase": phase}
		cs := map[string]any{"name": "read"}
		switch {
		case phase == "Succeeded":
			cs["state"] = map[string]any{"terminated": map[string]any{"exitCode": 0, "reason": "Completed", "message": f.messages[node]}}
		case phase == "Failed":
			cs["state"] = map[string]any{"terminated": map[string]any{"exitCode": 1, "reason": "Error"}}
		case f.waiting[node] != "":
			cs["state"] = map[string]any{"waiting": map[string]any{"reason": f.waiting[node]}}
		}
		st["containerStatuses"] = []any{cs}
		if f.sidecar != "" {
			side := map[string]any{"name": "proxy", "state": map[string]any{"terminated": map[string]any{"exitCode": 0, "reason": "Completed", "message": f.sidecar}}}
			st["containerStatuses"] = []any{side, cs}
		}
		on := node
		if f.onNode != "" {
			on = f.onNode
		}
		b, _ := json.Marshal(map[string]any{"spec": map[string]any{"nodeName": on}, "status": st})
		_, err := out.Write(b)
		return err
	case args[0] == "delete":
		if f.onDelete != nil {
			f.onDelete()
		}
		return nil
	}
	return fmt.Errorf("unexpected argv %q", c.Args)
}

// argv lists the calls as "kubectl <args>" without the kubeconfig and the
// request timeout flags.
func (f *fakeKube) argv() []string {
	var lines []string
	for _, c := range f.calls {
		lines = append(lines, c.Name+" "+strings.Join(c.Args[3:], " "))
	}
	return lines
}

func nodesJSON(ready map[string]bool) string {
	var items []any
	names := make([]string, 0, len(ready))
	for n := range ready {
		names = append(names, n)
	}
	slices.Sort(names)
	for _, n := range names {
		status := "False"
		if ready[n] {
			status = "True"
		}
		items = append(items, map[string]any{
			"metadata": map[string]any{"name": n},
			"status":   map[string]any{"conditions": []any{map[string]any{"type": "Ready", "status": status}}},
		})
	}
	b, _ := json.Marshal(map[string]any{"items": items})
	return string(b)
}

func newCapture(f *fakeKube, stderr io.Writer) *HostKeyCapture {
	return &HostKeyCapture{Runner: f, Kubeconfig: "/kc/prod.yaml", Stderr: stderr, Sleep: clock.NoSleep, Wait: 10 * time.Second, RunID: "run1"}
}

// Every call runs kubectl with the kubeconfig, a request timeout of 30 s
// and the user kuberc off, none reads a log, and the last call deletes the
// run's pods by label.
func checkCalls(t *testing.T, f *fakeKube) {
	t.Helper()
	for i, c := range f.calls {
		if c.Name != "kubectl" || len(c.Args) < 3 || c.Args[0] != "--kubeconfig" || c.Args[1] != "/kc/prod.yaml" ||
			c.Args[2] != "--request-timeout=30s" || !execx.KubeRCIsOff(c.Env) {
			t.Errorf("call %d: %s %q env %q", i, c.Name, c.Args, c.Env)
		}
		if slices.Contains(c.Args, "logs") || slices.Contains(c.Args, "log") {
			t.Errorf("call %d reads a log: %q", i, c.Args)
		}
	}
	argv := f.argv()
	if len(argv) == 0 || argv[len(argv)-1] != "kubectl delete pod -n kube-system -l lok8s.dev/host-key-capture=run1 --ignore-not-found --wait=false" {
		t.Errorf("the last call is not the delete of the run's pods: %q", argv)
	}
}

func TestHostKeyPodIsBoundReadOnlyAndUnprivileged(t *testing.T) {
	got, err := json.Marshal(HostKeyPod("cp-0", "run1"))
	if err != nil {
		t.Fatal(err)
	}
	want := `{"apiVersion":"v1","kind":"Pod","metadata":{"generateName":"lo-host-key-","labels":{"lok8s.dev/host-key-capture":"run1"},"namespace":"kube-system"},` +
		`"spec":{"activeDeadlineSeconds":120,"automountServiceAccountToken":false,` +
		`"containers":[{"command":["/bin/sh","-c","cat /k/key.pub \u003e /dev/termination-log"],` +
		`"image":"docker.io/library/busybox:1.36.1@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662","imagePullPolicy":"IfNotPresent","name":"read",` +
		`"resources":{"limits":{"cpu":"100m","memory":"32Mi"},"requests":{"cpu":"10m","memory":"8Mi"}},` +
		`"securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]},"privileged":false,"readOnlyRootFilesystem":true},` +
		`"terminationMessagePath":"/dev/termination-log","terminationMessagePolicy":"File",` +
		`"volumeMounts":[{"mountPath":"/k/key.pub","name":"key","readOnly":true}]}],` +
		`"enableServiceLinks":false,"nodeName":"cp-0","restartPolicy":"Never",` +
		`"securityContext":{"runAsGroup":65534,"runAsNonRoot":true,"runAsUser":65534,"seccompProfile":{"type":"RuntimeDefault"}},` +
		`"terminationGracePeriodSeconds":0,"tolerations":[{"operator":"Exists"}],` +
		`"volumes":[{"hostPath":{"path":"/etc/ssh/ssh_host_ecdsa_key.pub","type":"File"},"name":"key"}]}}`
	if string(got) != want {
		t.Errorf("pod:\n%s\nwant:\n%s", got, want)
	}
	if !strings.Contains(HostKeyImage, "@sha256:") {
		t.Error("the capture image is not pinned by digest")
	}
}

func TestCaptureWritesThePinsFromThePodStatus(t *testing.T) {
	k := fixtureKeys(t)
	dir := t.TempDir()
	file := filepath.Join(dir, HostKeysFile)
	f := &fakeKube{
		// worker-1 is not Ready, mc-abc is a Node that the descriptor does
		// not declare (a machine-controller worker).
		nodes: nodesJSON(map[string]bool{"cp-0": true, "worker-0": true, "worker-1": false, "mc-abc": true}),
		messages: map[string]string{
			"cp-0":     "ecdsa-sha2-nistp256 " + k["EC1"] + " root@cp-0\n",
			"worker-0": "ecdsa-sha2-nistp256 " + k["EC2"] + " root@worker-0\n",
		},
	}
	var stdout, stderr bytes.Buffer
	err := newCapture(f, &stderr).Run(t.Context(), &stdout, CaptureRequest{File: file, Domain: "prod.example.com", Declared: []string{"cp-0", "worker-0", "worker-1"}})
	if err != nil {
		t.Fatalf("Run: %v\n%s", err, stderr.String())
	}
	got, _ := os.ReadFile(file)
	want, _ := os.ReadFile(filepath.Join("testdata", "host-keys.golden.yaml"))
	if !bytes.Equal(got, want) {
		t.Errorf("pin file:\n%s", got)
	}
	wantOut := "cp-0\t" + k["EC1_FP"] + "\tnew\nworker-0\t" + k["EC2_FP"] + "\tnew\nlo wrote " + file + ". Compare each fingerprint with the console of its host, then commit host-keys.yaml.\n"
	if stdout.String() != wantOut {
		t.Errorf("stdout:\n%s\nwant:\n%s", stdout.String(), wantOut)
	}
	if !strings.Contains(stderr.String(), "[warn] kubeone host-keys: skipping worker-1: not a Ready Node of the cluster.") {
		t.Errorf("no warning for the host that is not a Ready Node:\n%s", stderr.String())
	}
	var nodes []string
	for _, p := range f.created {
		nodes = append(nodes, p["spec"].(map[string]any)["nodeName"].(string))
	}
	if !slices.Equal(nodes, []string{"cp-0", "worker-0"}) {
		t.Errorf("pods for %v, want cp-0 and worker-0 only", nodes)
	}
	wantArgv := []string{
		"kubectl get nodes -o json",
		"kubectl create -f - -o name",
		"kubectl create -f - -o name",
		"kubectl get pod lo-host-key-cp-0 -n kube-system -o json",
		"kubectl get pod lo-host-key-worker-0 -n kube-system -o json",
		"kubectl delete pod -n kube-system -l lok8s.dev/host-key-capture=run1 --ignore-not-found --wait=false",
	}
	if !slices.Equal(f.argv(), wantArgv) {
		t.Errorf("calls:\n%s\nwant:\n%s", strings.Join(f.argv(), "\n"), strings.Join(wantArgv, "\n"))
	}
	checkCalls(t, f)

	// A second run with the same keys changes nothing and says so.
	stdout.Reset()
	f.calls = nil
	if err := newCapture(f, &stderr).Run(t.Context(), &stdout, CaptureRequest{File: file, Domain: "prod.example.com", Declared: []string{"cp-0", "worker-0"}, Only: []string{"cp-0"}}); err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(stdout.String(), "cp-0\t"+k["EC1_FP"]+"\tunchanged\n") {
		t.Errorf("second run: %q", stdout.String())
	}
}

func TestCaptureRefusesAMessageThatIsNotOneECDSAKey(t *testing.T) {
	k := fixtureKeys(t)
	for name, msg := range map[string]string{
		"two lines":           "ecdsa-sha2-nistp256 " + k["EC1"] + "\necdsa-sha2-nistp256 " + k["EC2"] + "\n",
		"an ed25519 key":      "ssh-ed25519 " + k["ED25519"] + " root@cp-0\n",
		"a key off the curve": "ecdsa-sha2-nistp256 " + k["BAD"] + "\n",
		"no message":          "",
		"an error text":       "cat: can't open '/k/key.pub': No such file or directory\n",
	} {
		t.Run(name, func(t *testing.T) {
			file := filepath.Join(t.TempDir(), HostKeysFile)
			f := &fakeKube{nodes: nodesJSON(map[string]bool{"cp-0": true}), messages: map[string]string{"cp-0": msg}}
			var stdout, stderr bytes.Buffer
			err := newCapture(f, &stderr).Run(t.Context(), &stdout, CaptureRequest{File: file, Domain: "d", Declared: []string{"cp-0"}})
			if !errors.Is(err, ErrCaptureRefused) {
				t.Fatalf("Run = %v, want a refusal", err)
			}
			if !strings.Contains(stderr.String(), "cp-0: the capture pod reported no valid ecdsa-sha2-nistp256 key") ||
				!strings.Contains(stderr.String(), "Nothing was written.") {
				t.Errorf("stderr:\n%s", stderr.String())
			}
			if _, err := os.Stat(file); !os.IsNotExist(err) {
				t.Error("a refused capture wrote the pin file")
			}
			if stdout.Len() != 0 {
				t.Errorf("a refused capture printed a fingerprint: %q", stdout.String())
			}
			checkCalls(t, f)
		})
	}
}

func TestCaptureNeverReplacesAPin(t *testing.T) {
	k := fixtureKeys(t)
	file := filepath.Join(t.TempDir(), HostKeysFile)
	old := HostKeysText(map[string]string{"cp-0": "ecdsa-sha2-nistp256 " + k["EC3"]})
	testutil.WriteFile(t, file, string(old))
	f := &fakeKube{
		nodes:    nodesJSON(map[string]bool{"cp-0": true, "worker-0": true}),
		messages: map[string]string{"cp-0": "ecdsa-sha2-nistp256 " + k["EC1"] + "\n", "worker-0": "ecdsa-sha2-nistp256 " + k["EC2"] + "\n"},
	}
	var stdout, stderr bytes.Buffer
	err := newCapture(f, &stderr).Run(t.Context(), &stdout, CaptureRequest{File: file, Domain: "d", Declared: []string{"cp-0", "worker-0"}})
	if !errors.Is(err, ErrCaptureRefused) {
		t.Fatalf("Run = %v, want a refusal", err)
	}
	for _, want := range []string{
		"the Node cp-0 reports another key (" + k["EC1_FP"] + ") than its pin in " + file + " (" + k["EC3_FP"] + "). lo does not replace a pin.",
		"lo kubeone host-keys forget cp-0",
		"nothing was written.",
	} {
		if !strings.Contains(stderr.String(), want) {
			t.Errorf("stderr misses %q:\n%s", want, stderr.String())
		}
	}
	if got, _ := os.ReadFile(file); !bytes.Equal(got, old) {
		t.Errorf("the pin file changed:\n%s", got)
	}
	if stdout.Len() != 0 {
		t.Errorf("stdout = %q", stdout.String())
	}
	checkCalls(t, f)
}

func TestCaptureNodeFlag(t *testing.T) {
	f := &fakeKube{nodes: nodesJSON(map[string]bool{"cp-0": true, "worker-1": false})}
	var stdout, stderr bytes.Buffer
	file := filepath.Join(t.TempDir(), HostKeysFile)
	err := newCapture(f, &stderr).Run(t.Context(), &stdout, CaptureRequest{File: file, Domain: "d", Declared: []string{"cp-0", "worker-1"}, Only: []string{"worker-1"}})
	if !errors.Is(err, ErrCaptureRefused) || !strings.Contains(stderr.String(), "worker-1 is not a Ready Node of the cluster") ||
		!strings.Contains(stderr.String(), "lo provision --trust-host-key worker-1=SHA256:<fingerprint>") {
		t.Errorf("--node of a host that is not a Ready Node: %v\n%s", err, stderr.String())
	}
	stderr.Reset()
	err = newCapture(f, &stderr).Run(t.Context(), &stdout, CaptureRequest{File: file, Domain: "d", Declared: []string{"cp-0"}, Only: []string{"mc-abc"}})
	if !errors.Is(err, ErrCaptureRefused) || !strings.Contains(stderr.String(), "--node mc-abc is not a server of the descriptor of d.") {
		t.Errorf("--node of an undeclared host: %v\n%s", err, stderr.String())
	}
	if len(f.created) != 0 {
		t.Errorf("a refused --node created pods: %v", f.created)
	}
}

func TestCaptureStopsOnAPodThatDoesNotEnd(t *testing.T) {
	for name, tc := range map[string]struct {
		phase, waiting, want string
	}{
		"a failed pod":       {"Failed", "", "the capture pod lo-host-key-cp-0 failed (Error exit 1)"},
		"a pod that hangs":   {"Pending", "ContainerCreating", "did not end in 10s (waiting: ContainerCreating). A node with no /etc/ssh/ssh_host_ecdsa_key.pub cannot start it"},
		"a refused creation": {"", "", "cannot create the capture pod for cp-0"},
	} {
		t.Run(name, func(t *testing.T) {
			f := &fakeKube{nodes: nodesJSON(map[string]bool{"cp-0": true}), phases: map[string]string{"cp-0": tc.phase}, waiting: map[string]string{"cp-0": tc.waiting}}
			if tc.phase == "" {
				f.createErr = map[string]bool{"cp-0": true}
			}
			var stdout, stderr bytes.Buffer
			file := filepath.Join(t.TempDir(), HostKeysFile)
			err := newCapture(f, &stderr).Run(t.Context(), &stdout, CaptureRequest{File: file, Domain: "d", Declared: []string{"cp-0"}})
			if !errors.Is(err, ErrCaptureRefused) || !strings.Contains(stderr.String(), tc.want) {
				t.Errorf("Run = %v\n%s\nwant %q", err, stderr.String(), tc.want)
			}
			if _, err := os.Stat(file); !os.IsNotExist(err) {
				t.Error("the pin file was written")
			}
			checkCalls(t, f)
		})
	}
}

// A signal cancels the command context: the wait stops, and the pods are
// still deleted, with a context that the cancel did not end.
func TestCaptureDeletesThePodsAfterACancel(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	f := &fakeKube{nodes: nodesJSON(map[string]bool{"cp-0": true}), phases: map[string]string{"cp-0": "Pending"}}
	f.onGet = func(context.Context) { cancel() }
	var stdout, stderr bytes.Buffer
	file := filepath.Join(t.TempDir(), HostKeysFile)
	err := newCapture(f, &stderr).Run(ctx, &stdout, CaptureRequest{File: file, Domain: "d", Declared: []string{"cp-0"}})
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("Run = %v, want context.Canceled", err)
	}
	last := len(f.calls) - 1
	if f.calls[last].Args[3] != "delete" {
		t.Fatalf("no delete after the cancel: %q", f.argv())
	}
	if f.callErr[last] != nil {
		t.Error("the delete ran with the cancelled context")
	}
	if _, err := os.Stat(file); !os.IsNotExist(err) {
		t.Error("the pin file was written")
	}
}

func TestForgetRemovesOnlyTheNamedPin(t *testing.T) {
	k := fixtureKeys(t)
	file := filepath.Join(t.TempDir(), HostKeysFile)
	if err := WriteHostKeys(file, map[string]string{"cp-0": "ecdsa-sha2-nistp256 " + k["EC1"], "worker-0": "ecdsa-sha2-nistp256 " + k["EC2"], "worker-1": "ecdsa-sha2-nistp256 " + k["EC3"]}); err != nil {
		t.Fatal(err)
	}
	var stdout, stderr bytes.Buffer
	if err := Forget(t.Context(), &stdout, &stderr, file, []string{"worker-1", "nope"}); err != nil {
		t.Fatal(err)
	}
	got, _ := os.ReadFile(file)
	want, _ := os.ReadFile(filepath.Join("testdata", "host-keys.golden.yaml"))
	if !bytes.Equal(got, want) {
		t.Errorf("after forget:\n%s", got)
	}
	if !strings.Contains(stderr.String(), "has no pin for nope") || !strings.Contains(stdout.String(), "worker-1\tforgotten\n") {
		t.Errorf("stdout %q stderr %q", stdout.String(), stderr.String())
	}
	if err := Forget(t.Context(), &stdout, &stderr, filepath.Join(t.TempDir(), "none.yaml"), []string{"cp-0"}); !errors.Is(err, ErrCaptureRefused) {
		t.Errorf("forget on a missing file = %v", err)
	}
}

// Wait bounds the capture by the clock, also a call of kubectl that does
// not return (a stalled create or read): the run stops with the pod that
// did not end, nothing is written, and the delete of the pods still runs,
// with a context that the deadline did not end.
func TestCaptureStopsAtItsDeadline(t *testing.T) {
	for name, tc := range map[string]struct{ stall, want string }{
		"a read that does not return":     {"get pod", "cp-0: the capture pod lo-host-key-cp-0 did not end in 300ms (the read of the pod did not return)"},
		"a creation that does not return": {"create -f", "cp-0: the creation of the capture pod did not end in 300ms"},
	} {
		t.Run(name, func(t *testing.T) {
			f := &fakeKube{nodes: nodesJSON(map[string]bool{"cp-0": true}), stall: tc.stall}
			var stdout, stderr bytes.Buffer
			file := filepath.Join(t.TempDir(), HostKeysFile)
			c := newCapture(f, &stderr)
			c.Wait = 300 * time.Millisecond
			start := time.Now()
			err := c.Run(t.Context(), &stdout, CaptureRequest{File: file, Domain: "d", Declared: []string{"cp-0"}})
			if took := time.Since(start); took > 10*time.Second {
				t.Errorf("the run took %s, want about 300ms", took)
			}
			if !errors.Is(err, ErrCaptureRefused) || !strings.Contains(stderr.String(), tc.want) {
				t.Errorf("Run = %v\n%s\nwant %q", err, stderr.String(), tc.want)
			}
			if _, err := os.Stat(file); !os.IsNotExist(err) {
				t.Error("the pin file was written")
			}
			checkCalls(t, f)
			if last := len(f.calls) - 1; f.callErr[last] != nil {
				t.Error("the delete ran with an ended context")
			}
		})
	}
}

// A descriptor that declares a server twice is refused before any call.
func TestCaptureRefusesAServerDeclaredTwice(t *testing.T) {
	f := &fakeKube{nodes: nodesJSON(map[string]bool{"cp-0": true})}
	var stdout, stderr bytes.Buffer
	file := filepath.Join(t.TempDir(), HostKeysFile)
	err := newCapture(f, &stderr).Run(t.Context(), &stdout, CaptureRequest{File: file, Domain: "d", Declared: []string{"cp-0", "worker-0", "cp-0"}})
	if !errors.Is(err, ErrCaptureRefused) || !strings.Contains(stderr.String(), "kubeone host-keys: the descriptor of d declares cp-0 twice (server[].name), so lo cannot tell which host has which pin.") {
		t.Errorf("Run = %v\n%s", err, stderr.String())
	}
	if len(f.calls) != 0 {
		t.Errorf("calls: %q", f.argv())
	}
}

// The merge reads the pin file again under its lock. When another writer
// wrote the file while the pods ran, the run adds no pin (it could bring
// back a pin that another run added and a forget removed), and the file
// keeps what the other writer wrote. A target whose pin is its key stays
// unchanged, and the pin that another writer added stays. A host that
// another writer pins with another key in that time stops the run.
func TestCaptureMergesWithThePinsOfTheFileUnderItsLock(t *testing.T) {
	k := fixtureKeys(t)
	t.Setenv(hostKeysLockWaitEnv, "0")
	file := filepath.Join(t.TempDir(), HostKeysFile)
	f := &fakeKube{
		nodes:    nodesJSON(map[string]bool{"cp-0": true}),
		messages: map[string]string{"cp-0": "ecdsa-sha2-nistp256 " + k["EC1"] + "\n"},
	}
	worker := string(HostKeysText(map[string]string{"worker-0": "ecdsa-sha2-nistp256 " + k["EC2"]}))
	f.onGet = func(context.Context) { testutil.WriteFile(t, file, worker) }
	var stdout, stderr bytes.Buffer
	err := newCapture(f, &stderr).Run(t.Context(), &stdout, CaptureRequest{File: file, Domain: "d", Declared: []string{"cp-0"}})
	if !errors.Is(err, ErrCaptureRefused) || !strings.Contains(stderr.String(), "kubeone host-keys: another run wrote "+file+" while this capture ran, so lo does not pin cp-0 from this run") {
		t.Errorf("Run = %v\n%s", err, stderr.String())
	}
	if got, _ := os.ReadFile(file); string(got) != worker || stdout.Len() != 0 {
		t.Errorf("the run wrote:\n%s\nstdout %q", got, stdout.String())
	}

	// cp-0 pinned with its key: unchanged, and the pin of worker-0 that the
	// other writer added stays.
	if err := WriteHostKeys(file, map[string]string{"cp-0": "ecdsa-sha2-nistp256 " + k["EC1"]}); err != nil {
		t.Fatal(err)
	}
	f.onGet = func(context.Context) {
		testutil.WriteFile(t, file, string(HostKeysText(map[string]string{"cp-0": "ecdsa-sha2-nistp256 " + k["EC1"], "worker-0": "ecdsa-sha2-nistp256 " + k["EC2"]})))
	}
	stdout.Reset()
	stderr.Reset()
	if err := newCapture(f, &stderr).Run(t.Context(), &stdout, CaptureRequest{File: file, Domain: "d", Declared: []string{"cp-0"}}); err != nil {
		t.Fatalf("Run: %v\n%s", err, stderr.String())
	}
	got, _ := os.ReadFile(file)
	want, _ := os.ReadFile(filepath.Join("testdata", "host-keys.golden.yaml"))
	if !bytes.Equal(got, want) || !strings.Contains(stdout.String(), "cp-0\t"+k["EC1_FP"]+"\tunchanged\n") {
		t.Errorf("the pin file:\n%s\nstdout %q", got, stdout.String())
	}

	other := string(HostKeysText(map[string]string{"cp-0": "ecdsa-sha2-nistp256 " + k["EC3"]}))
	if err := os.Remove(file); err != nil {
		t.Fatal(err)
	}
	f.onGet = func(context.Context) { testutil.WriteFile(t, file, other) }
	stdout.Reset()
	stderr.Reset()
	err = newCapture(f, &stderr).Run(t.Context(), &stdout, CaptureRequest{File: file, Domain: "d", Declared: []string{"cp-0"}})
	if !errors.Is(err, ErrCaptureRefused) || !strings.Contains(stderr.String(), "the Node cp-0 reports another key ("+k["EC1_FP"]+") than its pin in "+file+" ("+k["EC3_FP"]+")") {
		t.Errorf("Run = %v\n%s", err, stderr.String())
	}
	if got, _ := os.ReadFile(file); string(got) != other {
		t.Errorf("the pin file changed:\n%s", got)
	}
}

// holdLock takes the lock of the pin file file as another lo run does
// (flock(2) on .host-keys.lock) until the test ends.
func holdLock(t *testing.T, file string) {
	t.Helper()
	l, err := os.OpenFile(filepath.Join(filepath.Dir(file), HostKeysLockFile), os.O_WRONLY|os.O_CREATE, 0o644)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = l.Close() })
	if err := syscall.Flock(int(l.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		t.Fatal(err)
	}
}

// A lock that another run holds past the wait stops capture (after the
// pods ran) and forget; neither writes.
func TestCaptureAndForgetStopOnALockThatAnotherRunHolds(t *testing.T) {
	k := fixtureKeys(t)
	t.Setenv(hostKeysLockWaitEnv, "0")
	file := filepath.Join(t.TempDir(), HostKeysFile)
	if err := WriteHostKeys(file, map[string]string{"worker-0": "ecdsa-sha2-nistp256 " + k["EC2"]}); err != nil {
		t.Fatal(err)
	}
	before, _ := os.ReadFile(file)
	holdLock(t, file)
	lock := filepath.Join(filepath.Dir(file), HostKeysLockFile)
	wantErr := "kubeone host-keys: another lo run holds " + lock + ", the lock of " + file + ": when it ends, run again. Nothing was written."

	f := &fakeKube{nodes: nodesJSON(map[string]bool{"cp-0": true}), messages: map[string]string{"cp-0": "ecdsa-sha2-nistp256 " + k["EC1"] + "\n"}}
	var stdout, stderr bytes.Buffer
	err := newCapture(f, &stderr).Run(t.Context(), &stdout, CaptureRequest{File: file, Domain: "d", Declared: []string{"cp-0"}})
	if !errors.Is(err, ErrCaptureRefused) || !strings.Contains(stderr.String(), wantErr) {
		t.Errorf("capture = %v\n%s", err, stderr.String())
	}
	checkCalls(t, f)
	stderr.Reset()
	err = Forget(t.Context(), &stdout, &stderr, file, []string{"worker-0"})
	if !errors.Is(err, ErrCaptureRefused) || !strings.Contains(stderr.String(), wantErr) {
		t.Errorf("forget = %v\n%s", err, stderr.String())
	}
	if got, _ := os.ReadFile(file); !bytes.Equal(got, before) {
		t.Errorf("the pin file changed:\n%s", got)
	}
	if stdout.Len() != 0 {
		t.Errorf("stdout = %q", stdout.String())
	}
}

// A lock path that is not a regular file is refused, and the open follows
// no link.
func TestLockHostKeysRefusesALockPathThatIsNotARegularFile(t *testing.T) {
	dir := t.TempDir()
	file := filepath.Join(dir, HostKeysFile)
	lock := filepath.Join(dir, HostKeysLockFile)
	target := filepath.Join(dir, "elsewhere")
	if err := os.Symlink(target, lock); err != nil {
		t.Fatal(err)
	}
	if _, err := lockHostKeys(t.Context(), file); err == nil || !strings.Contains(err.Error(), lock+" is not a regular file") {
		t.Errorf("a link: %v", err)
	}
	if _, err := os.Lstat(target); !os.IsNotExist(err) {
		t.Error("the open followed the link")
	}
	if err := os.Remove(lock); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(lock, 0o755); err != nil {
		t.Fatal(err)
	}
	if _, err := lockHostKeys(t.Context(), file); err == nil || !strings.Contains(err.Error(), lock+" is not a regular file") {
		t.Errorf("a directory: %v", err)
	}
}

// The capture reads the status of the container "read" only, also when an
// admission webhook added another container before it.
func TestCaptureReadsTheContainerReadOnly(t *testing.T) {
	k := fixtureKeys(t)
	file := filepath.Join(t.TempDir(), HostKeysFile)
	f := &fakeKube{
		nodes:    nodesJSON(map[string]bool{"cp-0": true}),
		messages: map[string]string{"cp-0": "ecdsa-sha2-nistp256 " + k["EC1"] + "\n"},
		sidecar:  "ecdsa-sha2-nistp256 " + k["EC3"] + "\n",
	}
	var stdout, stderr bytes.Buffer
	if err := newCapture(f, &stderr).Run(t.Context(), &stdout, CaptureRequest{File: file, Domain: "d", Declared: []string{"cp-0"}}); err != nil {
		t.Fatalf("Run: %v\n%s", err, stderr.String())
	}
	pins, err := ReadHostKeys(file)
	if err != nil || pins["cp-0"] != "ecdsa-sha2-nistp256 "+k["EC1"] {
		t.Errorf("pins %v (%v), want the key of the container read", pins, err)
	}
}

// A pod that runs on another node than its own is refused: its status is
// not the status that the kubelet of the node wrote.
func TestCaptureRefusesAPodOnAnotherNode(t *testing.T) {
	k := fixtureKeys(t)
	file := filepath.Join(t.TempDir(), HostKeysFile)
	f := &fakeKube{
		nodes:    nodesJSON(map[string]bool{"cp-0": true}),
		messages: map[string]string{"cp-0": "ecdsa-sha2-nistp256 " + k["EC1"] + "\n"},
		onNode:   "worker-9",
	}
	var stdout, stderr bytes.Buffer
	err := newCapture(f, &stderr).Run(t.Context(), &stdout, CaptureRequest{File: file, Domain: "d", Declared: []string{"cp-0"}})
	if !errors.Is(err, ErrCaptureRefused) || !strings.Contains(stderr.String(), `cp-0: the capture pod lo-host-key-cp-0 runs on the node "worker-9", not on cp-0`) {
		t.Errorf("Run = %v\n%s", err, stderr.String())
	}
	if _, err := os.Stat(file); !os.IsNotExist(err) {
		t.Error("the pin file was written")
	}
	checkCalls(t, f)
}

// failRename makes the rename of the pin file fail until the test ends.
func failRename(t *testing.T) {
	t.Helper()
	old := renameFile
	renameFile = func(string, string) error { return errors.New("rename refused") }
	t.Cleanup(func() { renameFile = old })
}

// The fingerprints go to stdout after the write: a write that fails prints
// none, and the pin file stays as it was.
func TestCapturePrintsNothingWhenTheWriteFails(t *testing.T) {
	k := fixtureKeys(t)
	file := filepath.Join(t.TempDir(), HostKeysFile)
	old := string(HostKeysText(map[string]string{"worker-0": "ecdsa-sha2-nistp256 " + k["EC2"]}))
	testutil.WriteFile(t, file, old)
	failRename(t)
	f := &fakeKube{nodes: nodesJSON(map[string]bool{"cp-0": true}), messages: map[string]string{"cp-0": "ecdsa-sha2-nistp256 " + k["EC1"] + "\n"}}
	var stdout, stderr bytes.Buffer
	err := newCapture(f, &stderr).Run(t.Context(), &stdout, CaptureRequest{File: file, Domain: "d", Declared: []string{"cp-0"}})
	if !errors.Is(err, ErrCaptureRefused) || !strings.Contains(stderr.String(), "kubeone host-keys: cannot write "+file+": rename refused. Nothing was written.") {
		t.Errorf("Run = %v\n%s", err, stderr.String())
	}
	if stdout.Len() != 0 {
		t.Errorf("stdout = %q, want nothing", stdout.String())
	}
	if got, _ := os.ReadFile(file); string(got) != old {
		t.Errorf("the pin file changed:\n%s", got)
	}
}

// One rule for the pins that a run did not add, in both implementations: a
// retired pin that does not parse stays as it is, and the new pin is
// written (bash: kubeone::_host_keys_add keeps it too).
func TestCaptureKeepsARetiredPinAsItIs(t *testing.T) {
	k := fixtureKeys(t)
	file := filepath.Join(t.TempDir(), HostKeysFile)
	retired := "ecdsa-sha2-nistp256 " + k["BAD"]
	testutil.WriteFile(t, file, string(HostKeysText(map[string]string{"retired-1": retired})))
	f := &fakeKube{nodes: nodesJSON(map[string]bool{"cp-0": true}), messages: map[string]string{"cp-0": "ecdsa-sha2-nistp256 " + k["EC1"] + "\n"}}
	var stdout, stderr bytes.Buffer
	if err := newCapture(f, &stderr).Run(t.Context(), &stdout, CaptureRequest{File: file, Domain: "d", Declared: []string{"cp-0"}}); err != nil {
		t.Fatalf("Run = %v\n%s", err, stderr.String())
	}
	pins, err := ReadHostKeys(file)
	if err != nil || pins["retired-1"] != retired || pins["cp-0"] != "ecdsa-sha2-nistp256 "+k["EC1"] {
		t.Errorf("pins = %v (%v)", pins, err)
	}
}

// A target whose pin does not parse gets the message of the bash twin
// (HostKeyProblem), and the run writes nothing.
func TestCaptureNamesAPinThatDoesNotParse(t *testing.T) {
	k := fixtureKeys(t)
	file := filepath.Join(t.TempDir(), HostKeysFile)
	old := string(HostKeysText(map[string]string{"cp-0": "ecdsa-sha2-nistp256 " + k["BAD"]}))
	testutil.WriteFile(t, file, old)
	f := &fakeKube{nodes: nodesJSON(map[string]bool{"cp-0": true}), messages: map[string]string{"cp-0": "ecdsa-sha2-nistp256 " + k["EC1"] + "\n"}}
	var stdout, stderr bytes.Buffer
	err := newCapture(f, &stderr).Run(t.Context(), &stdout, CaptureRequest{File: file, Domain: "d", Declared: []string{"cp-0"}})
	if !errors.Is(err, ErrCaptureRefused) || !strings.Contains(stderr.String(), "kubeone host-keys: the key of cp-0 in "+file+" is not an ECDSA P-256 key that ssh-keygen can read. lo does not replace a pin.") {
		t.Errorf("Run = %v\n%s", err, stderr.String())
	}
	if got, _ := os.ReadFile(file); string(got) != old {
		t.Errorf("the pin file changed:\n%s", got)
	}
}

// forget prints the names after the write: a write that fails prints none,
// and the pin stays.
func TestForgetPrintsNothingWhenTheWriteFails(t *testing.T) {
	k := fixtureKeys(t)
	file := filepath.Join(t.TempDir(), HostKeysFile)
	if err := WriteHostKeys(file, map[string]string{"cp-0": "ecdsa-sha2-nistp256 " + k["EC1"], "worker-0": "ecdsa-sha2-nistp256 " + k["EC2"]}); err != nil {
		t.Fatal(err)
	}
	before, _ := os.ReadFile(file)
	failRename(t)
	var stdout, stderr bytes.Buffer
	err := Forget(t.Context(), &stdout, &stderr, file, []string{"worker-0"})
	if !errors.Is(err, ErrCaptureRefused) || !strings.Contains(stderr.String(), "kubeone host-keys: cannot write "+file+": rename refused") {
		t.Errorf("Forget = %v\n%s", err, stderr.String())
	}
	if stdout.Len() != 0 {
		t.Errorf("stdout = %q, want nothing", stdout.String())
	}
	if got, _ := os.ReadFile(file); string(got) != string(before) {
		t.Errorf("the pin file changed:\n%s", got)
	}
}

// Wait counts from the start of the run: a read of the Node list that does
// not return stops the capture at the deadline, before any pod.
func TestCaptureStopsWhenTheNodeListDoesNotReturn(t *testing.T) {
	f := &fakeKube{nodes: nodesJSON(map[string]bool{"cp-0": true}), stall: "get nodes"}
	var stdout, stderr bytes.Buffer
	file := filepath.Join(t.TempDir(), HostKeysFile)
	c := newCapture(f, &stderr)
	c.Wait = 300 * time.Millisecond
	start := time.Now()
	err := c.Run(t.Context(), &stdout, CaptureRequest{File: file, Domain: "d", Declared: []string{"cp-0"}})
	if took := time.Since(start); took > 10*time.Second {
		t.Errorf("the run took %s, want about 300ms", took)
	}
	if !errors.Is(err, ErrCaptureRefused) || !strings.Contains(stderr.String(), "kubeone host-keys: the read of the Node list did not end in 300ms. Nothing was written.") {
		t.Errorf("Run = %v\n%s", err, stderr.String())
	}
	if len(f.created) != 0 {
		t.Errorf("pods were created: %v", f.created)
	}
	if _, err := os.Stat(file); !os.IsNotExist(err) {
		t.Error("the pin file was written")
	}
}

// The wait for the lock counts against the same deadline: a lock that
// another run holds stops the capture at the end of its Wait, also when
// LO_HOST_KEYS_LOCK_WAIT is longer.
func TestCaptureLockWaitEndsAtTheDeadline(t *testing.T) {
	k := fixtureKeys(t)
	t.Setenv(hostKeysLockWaitEnv, "60")
	file := filepath.Join(t.TempDir(), HostKeysFile)
	holdLock(t, file)
	f := &fakeKube{nodes: nodesJSON(map[string]bool{"cp-0": true}), messages: map[string]string{"cp-0": "ecdsa-sha2-nistp256 " + k["EC1"] + "\n"}}
	var stdout, stderr bytes.Buffer
	c := newCapture(f, &stderr)
	c.Wait = 500 * time.Millisecond
	start := time.Now()
	err := c.Run(t.Context(), &stdout, CaptureRequest{File: file, Domain: "d", Declared: []string{"cp-0"}})
	if took := time.Since(start); took > 10*time.Second {
		t.Errorf("the run took %s, want about 500ms", took)
	}
	if !errors.Is(err, ErrCaptureRefused) || !strings.Contains(stderr.String(), "kubeone host-keys: the wait for the lock of "+file+" did not end within the 500ms of the capture. Nothing was written.") {
		t.Errorf("Run = %v\n%s", err, stderr.String())
	}
	if _, err := os.Stat(file); !os.IsNotExist(err) {
		t.Error("the pin file was written")
	}
}

// A forget during the capture is not undone: a pin that was there when
// the run started and is gone at the merge stops the run, and the file
// stays as the forget left it.
// The run writes only within Wait: a deadline that ends during the delete
// of the pods (the cleanup has 30 s of its own) stops the run before the
// lock of a pin file that no other run holds, and so does a signal in the
// cleanup. A signal after the merge stops it before the write.
func TestCaptureWritesNothingAfterItsDeadlineOrASignal(t *testing.T) {
	k := fixtureKeys(t)
	t.Setenv(hostKeysLockWaitEnv, "0")
	slowCleanup := func(c *HostKeyCapture, f *fakeKube, _ context.CancelFunc) {
		c.Wait = 300 * time.Millisecond
		f.onDelete = func() { time.Sleep(600 * time.Millisecond) }
	}
	signalInCleanup := func(_ *HostKeyCapture, f *fakeKube, cancel context.CancelFunc) { f.onDelete = cancel }
	signalAfterMerge := func(c *HostKeyCapture, _ *fakeKube, cancel context.CancelFunc) { c.beforeWrite = cancel }
	const late = "[error] kubeone host-keys: the capture did not end within 300ms (the delete of the pods or the wait for the lock took the rest). Nothing was written.\n"
	for _, tc := range []struct {
		name    string
		setup   func(*HostKeyCapture, *fakeKube, context.CancelFunc)
		wantErr error
		want    string
	}{
		{"the deadline ends in the cleanup", slowCleanup, ErrCaptureRefused, late},
		{"a signal in the cleanup", signalInCleanup, context.Canceled, ""},
		{"a signal after the merge", signalAfterMerge, context.Canceled, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			file := filepath.Join(t.TempDir(), HostKeysFile)
			old := string(HostKeysText(map[string]string{"worker-0": "ecdsa-sha2-nistp256 " + k["EC2"]}))
			testutil.WriteFile(t, file, old)
			f := &fakeKube{nodes: nodesJSON(map[string]bool{"cp-0": true}), messages: map[string]string{"cp-0": "ecdsa-sha2-nistp256 " + k["EC1"] + "\n"}}
			var stdout, stderr bytes.Buffer
			c := newCapture(f, &stderr)
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			tc.setup(c, f, cancel)
			err := c.Run(ctx, &stdout, CaptureRequest{File: file, Domain: "d", Declared: []string{"cp-0"}})
			if !errors.Is(err, tc.wantErr) || stderr.String() != tc.want {
				t.Errorf("Run = %v, want %v\nstderr:\n%s", err, tc.wantErr, stderr.String())
			}
			if stdout.Len() != 0 {
				t.Errorf("stdout = %q, want nothing", stdout.String())
			}
			if got, _ := os.ReadFile(file); string(got) != old {
				t.Errorf("the pin file changed:\n%s", got)
			}
		})
	}
}

// A signal while the capture or the forget writes the temp file stops the
// write before the rename: the pin file stays as it was, and no temp file
// is left. A deadline that ends there stops the capture the same way.
func TestAWriteThatEndsBeforeItsRenameChangesNothing(t *testing.T) {
	k := fixtureKeys(t)
	t.Setenv(hostKeysLockWaitEnv, "0")
	hook := func(t *testing.T, fn func()) {
		t.Helper()
		hostKeysWriteHook = fn
		t.Cleanup(func() { hostKeysWriteHook = nil })
	}
	check := func(t *testing.T, dir, file, old string) {
		t.Helper()
		if got, _ := os.ReadFile(file); string(got) != old {
			t.Errorf("the pin file changed:\n%s", got)
		}
		if left, _ := filepath.Glob(filepath.Join(dir, ".host-keys.yaml.*")); len(left) != 0 {
			t.Errorf("temp files are left: %q", left)
		}
	}
	for _, name := range []string{"a signal", "the deadline"} {
		t.Run("capture/"+name, func(t *testing.T) {
			dir := t.TempDir()
			file := filepath.Join(dir, HostKeysFile)
			old := string(HostKeysText(map[string]string{"worker-0": "ecdsa-sha2-nistp256 " + k["EC2"]}))
			testutil.WriteFile(t, file, old)
			f := &fakeKube{nodes: nodesJSON(map[string]bool{"cp-0": true}), messages: map[string]string{"cp-0": "ecdsa-sha2-nistp256 " + k["EC1"] + "\n"}}
			var stdout, stderr bytes.Buffer
			c := newCapture(f, &stderr)
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			want := error(context.Canceled)
			if name == "a signal" {
				hook(t, cancel)
			} else {
				c.Wait = time.Second
				hook(t, func() { time.Sleep(1200 * time.Millisecond) })
				want = ErrCaptureRefused
			}
			err := c.Run(ctx, &stdout, CaptureRequest{File: file, Domain: "d", Declared: []string{"cp-0"}})
			if !errors.Is(err, want) || stdout.Len() != 0 {
				t.Errorf("Run = %v, want %v; stdout %q\n%s", err, want, stdout.String(), stderr.String())
			}
			check(t, dir, file, old)
		})
	}
	t.Run("forget/a signal", func(t *testing.T) {
		dir := t.TempDir()
		file := filepath.Join(dir, HostKeysFile)
		if err := WriteHostKeys(file, map[string]string{"cp-0": "ecdsa-sha2-nistp256 " + k["EC1"], "worker-0": "ecdsa-sha2-nistp256 " + k["EC2"]}); err != nil {
			t.Fatal(err)
		}
		old, _ := os.ReadFile(file)
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		hook(t, cancel)
		var stdout, stderr bytes.Buffer
		if err := Forget(ctx, &stdout, &stderr, file, []string{"worker-0"}); !errors.Is(err, context.Canceled) || stdout.Len() != 0 {
			t.Errorf("Forget = %v; stdout %q\n%s", err, stdout.String(), stderr.String())
		}
		check(t, dir, file, string(old))
	})
}

func TestCaptureDoesNotUndoAForget(t *testing.T) {
	k := fixtureKeys(t)
	t.Setenv(hostKeysLockWaitEnv, "0")
	file := filepath.Join(t.TempDir(), HostKeysFile)
	if err := WriteHostKeys(file, map[string]string{"cp-0": "ecdsa-sha2-nistp256 " + k["EC1"], "worker-0": "ecdsa-sha2-nistp256 " + k["EC2"]}); err != nil {
		t.Fatal(err)
	}
	f := &fakeKube{nodes: nodesJSON(map[string]bool{"cp-0": true}), messages: map[string]string{"cp-0": "ecdsa-sha2-nistp256 " + k["EC1"] + "\n"}}
	var forgot bytes.Buffer
	f.onGet = func(context.Context) {
		if err := Forget(t.Context(), &forgot, &forgot, file, []string{"cp-0"}); err != nil {
			t.Errorf("forget: %v\n%s", err, forgot.String())
		}
	}
	var stdout, stderr bytes.Buffer
	err := newCapture(f, &stderr).Run(t.Context(), &stdout, CaptureRequest{File: file, Domain: "d", Declared: []string{"cp-0"}})
	if !errors.Is(err, ErrCaptureRefused) || !strings.Contains(stderr.String(), "kubeone host-keys: another run removed the pin of cp-0 from "+file+" while this capture ran (lo kubeone host-keys forget).") {
		t.Errorf("Run = %v\n%s", err, stderr.String())
	}
	pins, err := ReadHostKeys(file)
	if err != nil || len(pins) != 1 || pins["worker-0"] == "" {
		t.Errorf("pins after the run = %v (%v), want worker-0 only", pins, err)
	}
	if stdout.Len() != 0 {
		t.Errorf("stdout = %q", stdout.String())
	}
}

// Another run pins cp-0 and a forget removes it while this capture runs:
// the file has the bytes that it had at the start, and the capture still
// adds no pin of cp-0 (the file is another file).
func TestCaptureDoesNotUndoAnAddThenAForget(t *testing.T) {
	k := fixtureKeys(t)
	t.Setenv(hostKeysLockWaitEnv, "0")
	file := filepath.Join(t.TempDir(), HostKeysFile)
	if err := WriteHostKeys(file, map[string]string{"worker-0": "ecdsa-sha2-nistp256 " + k["EC2"]}); err != nil {
		t.Fatal(err)
	}
	start, _ := os.ReadFile(file)
	f := &fakeKube{nodes: nodesJSON(map[string]bool{"cp-0": true}), messages: map[string]string{"cp-0": "ecdsa-sha2-nistp256 " + k["EC1"] + "\n"}}
	var other bytes.Buffer
	f.onGet = func(context.Context) {
		if err := WriteHostKeys(file, map[string]string{"worker-0": "ecdsa-sha2-nistp256 " + k["EC2"], "cp-0": "ecdsa-sha2-nistp256 " + k["EC3"]}); err != nil {
			t.Error(err)
		}
		if err := Forget(t.Context(), &other, &other, file, []string{"cp-0"}); err != nil {
			t.Errorf("forget: %v\n%s", err, other.String())
		}
		if now, _ := os.ReadFile(file); !bytes.Equal(now, start) {
			t.Errorf("the add and the forget left other bytes:\n%s", now)
		}
	}
	var stdout, stderr bytes.Buffer
	err := newCapture(f, &stderr).Run(t.Context(), &stdout, CaptureRequest{File: file, Domain: "d", Declared: []string{"cp-0"}})
	if !errors.Is(err, ErrCaptureRefused) || !strings.Contains(stderr.String(), "kubeone host-keys: another run wrote "+file+" while this capture ran, so lo does not pin cp-0 from this run: a pin that another run added and a forget removed in that time would come back. Capture again.") {
		t.Errorf("Run = %v\n%s", err, stderr.String())
	}
	if got, _ := os.ReadFile(file); !bytes.Equal(got, start) || stdout.Len() != 0 {
		t.Errorf("the run wrote:\n%s\nstdout %q", got, stdout.String())
	}
}
