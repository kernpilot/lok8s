package kubeone

// capture.go — `lo kubeone host-keys capture` (Go only): read the ECDSA
// host key of each node of a running cluster through the Kubernetes API,
// with no ssh-keyscan. One short pod per Node reads the one public key file
// of its host and ends; the key comes back in the termination message of
// the pod (pod status), which the kubelet of that node writes over its own
// mutual-TLS connection to the apiserver. `kubectl logs` would go from the
// apiserver to the kubelet, a hop that checks the kubelet certificate only
// when the apiserver has --kubelet-certificate-authority, so the capture
// never reads logs. The trust anchor is the cluster CA in the operator's
// kubeconfig. A compromised node can report a false key for itself, not
// for another node: its kubelet writes the status of its own pods only
// (NodeRestriction). A compromised control plane node is a full loss
// already; for a worker, the check is the comparison of each printed
// fingerprint with the console of the provider.

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"maps"
	"os"
	"strings"
	"syscall"
	"time"

	"github.com/kernpilot/lok8s/internal/clock"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/ui"
)

const (
	// HostKeyImage runs the capture pods: busybox, the stable release of
	// the Docker library image, pinned by the digest of its index.
	HostKeyImage = "docker.io/library/busybox:1.36.1@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662"
	// HostKeyCaptureLabel marks the pods of one capture run (the value is
	// the run id). The cleanup deletes the pods by this label.
	HostKeyCaptureLabel = "lok8s.dev/host-key-capture"
	// hostKeyNamespace holds the capture pods.
	hostKeyNamespace = "kube-system"
	// hostKeyWait is the default bound of a capture: the creation of the
	// pods and the wait for each of them to end, by the clock.
	hostKeyWait = 120 * time.Second
	// hostKeyRequestTimeout bounds each call of kubectl to the apiserver
	// (--request-timeout).
	hostKeyRequestTimeout = "30s"
	// hostKeyContainer is the one container of a capture pod. The capture
	// reads the status of the container with this name only: an admission
	// webhook can add another container to the pod.
	hostKeyContainer = "read"
	// hostKeyPoll is the interval between two reads of a pod.
	hostKeyPoll = 2 * time.Second
)

// HostKeyCapture reads the host keys of nodes through the Kubernetes API.
// Every kubectl call goes through Runner, with --kubeconfig Kubeconfig,
// --request-timeout 30s and the user kuberc off.
type HostKeyCapture struct {
	Runner     execx.Runner
	Kubeconfig string
	Stderr     io.Writer
	// Sleep is the poll wait (nil: clock.Sleep).
	Sleep clock.SleepFunc
	// Wait bounds the capture by the clock (0: 120s): in Run, the read of
	// the Node list, the creation of the pods, the wait for them to end and
	// the wait for the lock of the pin file. The delete of the pods has 30 s
	// of its own after that (cleanup), and a run whose Wait ended in the
	// cleanup writes nothing.
	Wait time.Duration
	// RunID is the label value of the run's pods ("": a random id).
	RunID string

	// beforeWrite runs after the merge, before the last check of the
	// deadline and the write (a test seam: nil in lo).
	beforeWrite func()
}

// NodeState is one Node of the cluster, from `kubectl get nodes`.
type NodeState struct {
	Name  string
	Ready bool
}

func (c *HostKeyCapture) kubectl(ctx context.Context, stdin io.Reader, stdout io.Writer, args ...string) error {
	return c.Runner.Run(ctx, execx.Cmd{
		Name:   "kubectl",
		Args:   append([]string{"--kubeconfig", c.Kubeconfig, "--request-timeout=" + hostKeyRequestTimeout}, args...),
		Env:    []string{execx.KubeRCOff},
		Stdin:  stdin,
		Stdout: stdout,
		Stderr: c.stderr(),
	})
}

// Nodes lists the Nodes of the cluster with their Ready condition.
func (c *HostKeyCapture) Nodes(ctx context.Context) ([]NodeState, error) {
	var out bytes.Buffer
	if err := c.kubectl(ctx, nil, &out, "get", "nodes", "-o", "json"); err != nil {
		return nil, fmt.Errorf("cannot list the Nodes of the cluster: %w", err)
	}
	var list struct {
		Items []struct {
			Metadata struct {
				Name string `json:"name"`
			} `json:"metadata"`
			Status struct {
				Conditions []struct {
					Type   string `json:"type"`
					Status string `json:"status"`
				} `json:"conditions"`
			} `json:"status"`
		} `json:"items"`
	}
	if err := json.Unmarshal(out.Bytes(), &list); err != nil {
		return nil, fmt.Errorf("cannot read the Node list: %w", err)
	}
	nodes := make([]NodeState, 0, len(list.Items))
	for _, it := range list.Items {
		n := NodeState{Name: it.Metadata.Name}
		for _, cond := range it.Status.Conditions {
			if cond.Type == "Ready" {
				n.Ready = cond.Status == "True"
			}
		}
		nodes = append(nodes, n)
	}
	return nodes, nil
}

// HostKeyPod is the capture pod of one node: bound to the node by nodeName
// (its kubelet runs it, no scheduler), no service account token, user and
// group nobody, a read-only root file system, no capability, no privilege
// escalation, the RuntimeDefault seccomp profile, the image by digest, and
// one volume: the one public key file of the host, read-only. The key goes
// to the termination message (pod status), never to the log.
func HostKeyPod(node, runID string) map[string]any {
	f := false
	t := true
	return map[string]any{
		"apiVersion": "v1",
		"kind":       "Pod",
		"metadata": map[string]any{
			"generateName": "lo-host-key-",
			"namespace":    hostKeyNamespace,
			"labels":       map[string]any{HostKeyCaptureLabel: runID},
		},
		"spec": map[string]any{
			"nodeName":                      node,
			"restartPolicy":                 "Never",
			"activeDeadlineSeconds":         int(hostKeyWait / time.Second),
			"automountServiceAccountToken":  f,
			"enableServiceLinks":            f,
			"terminationGracePeriodSeconds": 0,
			"tolerations":                   []any{map[string]any{"operator": "Exists"}},
			"securityContext": map[string]any{
				"runAsNonRoot":   t,
				"runAsUser":      65534,
				"runAsGroup":     65534,
				"seccompProfile": map[string]any{"type": "RuntimeDefault"},
			},
			"containers": []any{map[string]any{
				"name":                     hostKeyContainer,
				"image":                    HostKeyImage,
				"imagePullPolicy":          "IfNotPresent",
				"command":                  []any{"/bin/sh", "-c", "cat /k/key.pub > /dev/termination-log"},
				"terminationMessagePath":   "/dev/termination-log",
				"terminationMessagePolicy": "File",
				"resources": map[string]any{
					"requests": map[string]any{"cpu": "10m", "memory": "8Mi"},
					"limits":   map[string]any{"cpu": "100m", "memory": "32Mi"},
				},
				"securityContext": map[string]any{
					"readOnlyRootFilesystem":   t,
					"allowPrivilegeEscalation": f,
					"privileged":               f,
					"capabilities":             map[string]any{"drop": []any{"ALL"}},
				},
				"volumeMounts": []any{map[string]any{"name": "key", "mountPath": "/k/key.pub", "readOnly": t}},
			}},
			"volumes": []any{map[string]any{
				"name":     "key",
				"hostPath": map[string]any{"path": HostKeyPubFile, "type": "File"},
			}},
		},
	}
}

// podState is the part of a pod that the capture reads.
type podState struct {
	Spec struct {
		NodeName string `json:"nodeName"`
	} `json:"spec"`
	Status struct {
		Phase             string `json:"phase"`
		Reason            string `json:"reason"`
		ContainerStatuses []struct {
			Name  string `json:"name"`
			State struct {
				Waiting    *podWaiting    `json:"waiting"`
				Terminated *podTerminated `json:"terminated"`
			} `json:"state"`
		} `json:"containerStatuses"`
	} `json:"status"`
}

type podWaiting struct {
	Reason string `json:"reason"`
}

type podTerminated struct {
	ExitCode int    `json:"exitCode"`
	Reason   string `json:"reason"`
	Message  string `json:"message"`
}

// wait is Wait, or 120 s.
func (c *HostKeyCapture) wait() time.Duration {
	if c.Wait > 0 {
		return c.Wait
	}
	return hostKeyWait
}

// Capture reads the host key of each node. It creates one pod per node,
// waits for each to end, reads the termination message from the pod
// status, and checks it (ParseHostKeyLine). Wait bounds all of it by the
// clock, also a call of kubectl that does not return: when the time is
// up, the capture stops with the pod that has not ended. It asks the
// apiserver to delete the pods of the run by their label on every return:
// on success, on an error, and after ctx ends (SIGINT, SIGTERM and a
// caught SIGHUP cancel it), with a context of its own (cleanup). The
// result maps each node to its key.
func (c *HostKeyCapture) Capture(ctx context.Context, nodes []string) (map[string]HostKey, error) {
	runID := c.RunID
	if runID == "" {
		b := make([]byte, 8)
		if _, err := rand.Read(b); err != nil {
			return nil, err
		}
		runID = hex.EncodeToString(b)
	}
	defer c.cleanup(ctx, runID)

	wait := c.wait()
	ctx, cancel := context.WithTimeout(ctx, wait)
	defer cancel()

	pods := map[string]string{}
	for _, node := range nodes {
		manifest, err := json.Marshal(HostKeyPod(node, runID))
		if err != nil {
			return nil, err
		}
		var out bytes.Buffer
		if err := c.kubectl(ctx, bytes.NewReader(manifest), &out, "create", "-f", "-", "-o", "name"); err != nil {
			if errors.Is(ctx.Err(), context.DeadlineExceeded) {
				return nil, fmt.Errorf("%s: the creation of the capture pod did not end in %s", node, wait)
			}
			return nil, fmt.Errorf("cannot create the capture pod for %s (its message is above; an admission policy or a Pod Security level of %s can refuse a hostPath volume): %w", node, hostKeyNamespace, err)
		}
		name, ok := strings.CutPrefix(strings.TrimSpace(out.String()), "pod/")
		if !ok || name == "" || strings.ContainsAny(name, " \t\n/") {
			return nil, fmt.Errorf("kubectl create printed no pod name for %s", node)
		}
		pods[node] = name
	}

	sleep := c.Sleep
	if sleep == nil {
		sleep = clock.Sleep
	}
	tries := int(wait/hostKeyPoll) + 1
	keys := map[string]HostKey{}
	for _, node := range nodes {
		msg, err := c.waitPod(ctx, sleep, tries, wait, node, pods[node])
		if err != nil {
			return nil, err
		}
		key, err := ParseHostKeyLine(msg)
		if err != nil {
			return nil, fmt.Errorf("%s: the capture pod reported no valid %s key (%s): %w", node, HostKeyType, HostKeyPubFile, err)
		}
		keys[node] = key
	}
	return keys, nil
}

// waitPod reads the pod until it ends and returns its termination message.
// The deadline of ctx (Capture) ends the wait with the error of a pod that
// did not end; another end of ctx (a cancel) returns ctx.Err().
func (c *HostKeyCapture) waitPod(ctx context.Context, sleep clock.SleepFunc, tries int, wait time.Duration, node, pod string) (string, error) {
	last := "no status yet"
	notEnded := func() error {
		return fmt.Errorf("%s: the capture pod %s did not end in %s (%s). A node with no %s cannot start it: lo pins the ECDSA P-256 host key only, so a host whose sshd has Ed25519 host keys only gets no pin", node, pod, wait, last, HostKeyPubFile)
	}
	for i := range tries {
		if i > 0 {
			if err := sleep(ctx, hostKeyPoll); err != nil {
				if errors.Is(err, context.DeadlineExceeded) {
					return "", notEnded()
				}
				return "", err
			}
		}
		var out bytes.Buffer
		if err := c.kubectl(ctx, nil, &out, "get", "pod", pod, "-n", hostKeyNamespace, "-o", "json"); err != nil {
			if errors.Is(ctx.Err(), context.DeadlineExceeded) {
				last = "the read of the pod did not return"
				return "", notEnded()
			}
			if ctx.Err() != nil {
				return "", ctx.Err()
			}
			last = "the read of the pod failed"
			continue
		}
		var st podState
		if err := json.Unmarshal(out.Bytes(), &st); err != nil {
			last = "the pod status does not parse"
			continue
		}
		if st.Spec.NodeName != node {
			return "", fmt.Errorf("%s: the capture pod %s runs on the node %q, not on %s", node, pod, st.Spec.NodeName, node)
		}
		var term *podTerminated
		for _, cs := range st.Status.ContainerStatuses {
			if cs.Name != hostKeyContainer {
				continue
			}
			term = cs.State.Terminated
			if w := cs.State.Waiting; w != nil && w.Reason != "" {
				last = "waiting: " + w.Reason
			}
		}
		switch st.Status.Phase {
		case "Succeeded":
			if term == nil {
				return "", fmt.Errorf("%s: the capture pod %s ended with no termination message of its container %s", node, pod, hostKeyContainer)
			}
			return term.Message, nil
		case "Failed":
			reason := st.Status.Reason
			if term != nil {
				reason = strings.TrimSpace(fmt.Sprintf("%s exit %d", term.Reason, term.ExitCode))
			}
			return "", fmt.Errorf("%s: the capture pod %s failed (%s). A node with no %s cannot run it: lo pins the ECDSA P-256 host key only, so a host whose sshd has Ed25519 host keys only gets no pin", node, pod, reason, HostKeyPubFile)
		}
		if st.Status.Phase != "" && last == "no status yet" {
			last = "phase " + st.Status.Phase
		}
	}
	return "", notEnded()
}

// pinFileState is the pin file at the start of a capture: its state (nil:
// there is no file), and the file held open when it is a regular file.
// While the file is open, no later file can get its inode, so a write by
// another run shows as another file (written), also on a file system with
// coarse modification times.
type pinFileState struct {
	fi os.FileInfo
	f  *os.File
}

// openPinFileState takes the state of the pin file file (pinFileState).
func openPinFileState(file string) (*pinFileState, error) {
	fi, err := os.Lstat(file)
	if errors.Is(err, fs.ErrNotExist) {
		return &pinFileState{}, nil
	}
	if err != nil {
		return nil, fmt.Errorf("cannot read %s: %w", file, err)
	}
	if !fi.Mode().IsRegular() {
		return &pinFileState{fi: fi}, nil
	}
	f, err := os.OpenFile(file, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0) // #nosec G304 -- the pin file of the domain
	if err != nil {
		return nil, fmt.Errorf("cannot read %s: %w", file, err)
	}
	if fi, err = f.Stat(); err != nil {
		_ = f.Close()
		return nil, fmt.Errorf("cannot read %s: %w", file, err)
	}
	return &pinFileState{fi: fi, f: f}, nil
}

// close lets the file go.
func (s *pinFileState) close() {
	if s.f != nil {
		_ = s.f.Close()
	}
}

// written reports whether another run wrote file after the state was taken:
// another file at its path (each writer of lo replaces the file by a
// rename: writeHostKeysRaw; bash: kubeone::_host_keys_write, so a write
// gives another file, also when it writes the bytes that were there), a
// file where there was none or none where there was one, or another size
// or modification time (an edit in place).
func (s *pinFileState) written(file string) (bool, error) {
	fi, err := os.Lstat(file)
	if errors.Is(err, fs.ErrNotExist) {
		return s.fi != nil, nil
	}
	if err != nil {
		return false, fmt.Errorf("cannot read %s: %w", file, err)
	}
	if s.fi == nil {
		return true, nil
	}
	return !os.SameFile(s.fi, fi) || s.fi.Size() != fi.Size() || !s.fi.ModTime().Equal(fi.ModTime()), nil
}

// cleanup asks the apiserver to delete the pods of the run by their label.
// It runs with a context of its own (30 s), so it also runs after ctx
// ended. The delete does not wait for the pods to go (--wait=false): a
// pod can stay for a short time after lo ends. When the request fails, a
// warning names the command that deletes them.
func (c *HostKeyCapture) cleanup(ctx context.Context, runID string) {
	cctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 30*time.Second)
	defer cancel()
	err := c.kubectl(cctx, nil, io.Discard, "delete", "pod", "-n", hostKeyNamespace,
		"-l", HostKeyCaptureLabel+"="+runID, "--ignore-not-found", "--wait=false")
	if err != nil {
		ui.WarnTo(c.stderr(), "cannot delete the capture pods. Delete them by hand: kubectl --kubeconfig %s -n %s delete pod -l %s=%s", c.Kubeconfig, hostKeyNamespace, HostKeyCaptureLabel, runID)
	}
}

func (c *HostKeyCapture) stderr() io.Writer {
	if c.Stderr != nil {
		return c.Stderr
	}
	return os.Stderr
}

// CaptureRequest is one run of `lo kubeone host-keys capture`.
type CaptureRequest struct {
	// File is the pin file (HostKeysPath).
	File string
	// Domain names the domain in the messages.
	Domain string
	// Declared are the server names of the descriptor
	// (kubeone::declared_hosts).
	Declared []string
	// Only are the --node values: capture these hosts, and stop on one that
	// is not a Ready Node. Empty: each declared host that is a Ready Node,
	// with a warning for each other one.
	Only []string
}

// ErrCaptureRefused marks a run that wrote nothing; its [error] lines are
// printed.
var ErrCaptureRefused = errors.New("host key capture refused")

// captureDeclared is the set of the server names of the descriptor of a
// capture (req.Declared): a name twice, and a descriptor with no server
// name, stop the capture. A name that is not a server name is left out.
func captureDeclared(stderr io.Writer, req CaptureRequest) (map[string]bool, error) {
	declared := map[string]bool{}
	for _, n := range req.Declared {
		if !HostNameRe.MatchString(n) {
			continue
		}
		if declared[n] {
			ui.ErrorTo(stderr, "kubeone host-keys: the descriptor of %s declares %s twice (server[].name), so lo cannot tell which host has which pin. Give each server its own name.", req.Domain, n)
			return nil, ErrCaptureRefused
		}
		declared[n] = true
	}
	if len(declared) == 0 {
		ui.ErrorTo(stderr, "kubeone host-keys: the descriptor of %s declares no server (server[].name), so no host can have a pin.", req.Domain)
		return nil, ErrCaptureRefused
	}
	return declared, nil
}

// captureTargets is the hosts that a capture reads, from the declared
// names and the Node list: with req.Only, each named host (it must be a
// declared server and a Ready Node); else each declared server that is a
// Ready Node (the others get a warning), at least one.
func captureTargets(stderr io.Writer, req CaptureRequest, declared map[string]bool, nodes []NodeState) ([]string, error) {
	ready := map[string]bool{}
	for _, n := range nodes {
		ready[n.Name] = n.Ready
	}
	var targets []string
	if len(req.Only) > 0 {
		seen := map[string]bool{}
		for _, n := range req.Only {
			if seen[n] {
				continue
			}
			seen[n] = true
			if !declared[n] {
				ui.ErrorTo(stderr, "kubeone host-keys: --node %s is not a server of the descriptor of %s.", ui.Shown(n), req.Domain)
				return nil, ErrCaptureRefused
			}
			if !ready[n] {
				ui.ErrorTo(stderr, "kubeone host-keys: %s is not a Ready Node of the cluster, so no pod can read its key. For a host that is not in the cluster: lo provision --trust-host-key %s=SHA256:<fingerprint> (the fingerprint from the console of the provider).", n, n)
				return nil, ErrCaptureRefused
			}
			targets = append(targets, n)
		}
		return targets, nil
	}
	for _, n := range req.Declared {
		if !declared[n] {
			continue
		}
		if !ready[n] {
			ui.WarnTo(stderr, "kubeone host-keys: skipping %s: not a Ready Node of the cluster. For a host that is not in the cluster: lo provision --trust-host-key %s=SHA256:<fingerprint>.", n, n)
			continue
		}
		targets = append(targets, n)
	}
	if len(targets) == 0 {
		ui.ErrorTo(stderr, "kubeone host-keys: no server of the descriptor of %s is a Ready Node of the cluster. Nothing was written.", req.Domain)
		return nil, ErrCaptureRefused
	}
	return targets, nil
}

// captureLock takes the lock of the pin file file for the merge of a
// capture (lockHostKeys), within the deadline of ctx: a signal (parent)
// returns its error, a wait that the deadline ends and a lock that fails
// stop the capture with a line.
func captureLock(ctx, parent context.Context, stderr io.Writer, file string, wait time.Duration) (func(), error) {
	release, err := lockHostKeys(ctx, file)
	if err == nil {
		return release, nil
	}
	if parent.Err() != nil {
		return nil, parent.Err()
	}
	if errors.Is(err, context.DeadlineExceeded) {
		ui.ErrorTo(stderr, "kubeone host-keys: the wait for the lock of %s did not end within the %s of the capture. Nothing was written.", file, wait)
		return nil, ErrCaptureRefused
	}
	ui.ErrorTo(stderr, "kubeone host-keys: %v. Nothing was written.", err)
	return nil, ErrCaptureRefused
}

// mergeCapture reads the pin file file again (the caller holds its lock)
// and merges the keys of the targets into it: a new pin for a target with
// none, unless another run removed its pin (first, the read at the start)
// or wrote the file (state) while the capture ran; a target whose pin is
// its key stays unchanged; a target with another pin, or a pin that does
// not parse, stops the capture. It returns the pins to write and the
// status of each target ("new" or "unchanged").
func mergeCapture(stderr io.Writer, file string, targets []string, keys map[string]HostKey, first map[string]string, state *pinFileState) (map[string]string, map[string]string, error) {
	pins, err := ReadHostKeys(file)
	if err != nil {
		ui.ErrorTo(stderr, "kubeone host-keys: %v. Nothing was written.", err)
		return nil, nil, ErrCaptureRefused
	}
	written, err := state.written(file)
	if err != nil {
		ui.ErrorTo(stderr, "kubeone host-keys: %v. Nothing was written.", err)
		return nil, nil, ErrCaptureRefused
	}
	merged := maps.Clone(pins)
	refused := false
	status := map[string]string{}
	for _, n := range targets {
		key := keys[n]
		old, ok := pins[n]
		_, hadPin := first[n]
		switch {
		case !ok && hadPin:
			ui.ErrorTo(stderr, "kubeone host-keys: another run removed the pin of %s from %s while this capture ran (lo kubeone host-keys forget). lo does not pin it again from this run: check the host, then capture again.", n, file)
			refused = true
		case !ok && written:
			ui.ErrorTo(stderr, "kubeone host-keys: another run wrote %s while this capture ran, so lo does not pin %s from this run: a pin that another run added and a forget removed in that time would come back. Capture again.", file, n)
			refused = true
		case !ok:
			merged[n] = key.Value
			status[n] = "new"
		case old == key.Value:
			status[n] = "unchanged"
		default:
			k, perr := ParseHostKey(old)
			if perr != nil {
				ui.ErrorTo(stderr, "kubeone host-keys: %s lo does not replace a pin. Check the host, then run lo kubeone host-keys forget %s and capture again.", HostKeyProblem(n, file, perr), n)
				refused = true
				continue
			}
			ui.ErrorTo(stderr, "kubeone host-keys: the Node %s reports another key (%s) than its pin in %s (%s). lo does not replace a pin. If the host was rebuilt, check it, then run lo kubeone host-keys forget %s and capture again.", n, key.Fingerprint, file, k.Fingerprint, n)
			refused = true
		}
	}
	if refused {
		ui.ErrorTo(stderr, "kubeone host-keys: nothing was written.")
		return nil, nil, ErrCaptureRefused
	}
	return merged, status, nil
}

// Run captures the keys, checks them against the pins of the file, and
// writes the new pins. A pin is never replaced: a host whose Node reports
// another key than its pin stops the run, and the run then writes nothing.
// A pin that was there when the run started and is gone when it merges
// (another run of lo kubeone host-keys forget) stops it too: the run does
// not undo the forget. And when another run wrote the pin file while this
// run ran (pinFileState), the run adds no pin: a pin that
// another run added and a forget removed in that time leaves the bytes of
// the file as they were, and only the file itself shows the writes. Wait
// bounds the run by the clock from its start: the read of the Node list,
// the pods, and the wait for the lock. The run writes only within Wait: it
// checks the deadline (and a signal) before it takes the lock, after it
// took the lock and right before the write.
// stdout gets one line per host: the name, the SHA256 fingerprint and
// "new" or "unchanged", then the file to commit.
func (c *HostKeyCapture) Run(ctx context.Context, stdout io.Writer, req CaptureRequest) error {
	stderr := c.stderr()
	// parent ends on a signal; ctx also ends at the deadline of the run.
	parent := ctx
	wait := c.wait()
	ctx, cancel := context.WithTimeout(ctx, wait)
	defer cancel()
	declared, err := captureDeclared(stderr, req)
	if err != nil {
		return err
	}
	// The state of the file first, then its pins: a write between the two
	// makes the merge refuse, never accept, a new pin.
	state, err := openPinFileState(req.File)
	if err != nil {
		ui.ErrorTo(stderr, "kubeone host-keys: %v", err)
		return ErrCaptureRefused
	}
	defer state.close()
	pins, err := ReadHostKeys(req.File)
	if err != nil {
		ui.ErrorTo(stderr, "kubeone host-keys: %v", err)
		return ErrCaptureRefused
	}
	nodes, err := c.Nodes(ctx)
	if err != nil {
		if parent.Err() != nil {
			return parent.Err()
		}
		if errors.Is(ctx.Err(), context.DeadlineExceeded) {
			ui.ErrorTo(stderr, "kubeone host-keys: the read of the Node list did not end in %s. Nothing was written.", wait)
			return ErrCaptureRefused
		}
		ui.ErrorTo(stderr, "kubeone host-keys: %v", err)
		return ErrCaptureRefused
	}
	targets, err := captureTargets(stderr, req, declared, nodes)
	if err != nil {
		return err
	}

	keys, err := c.Capture(ctx, targets)
	if err != nil {
		if parent.Err() != nil {
			return parent.Err()
		}
		ui.ErrorTo(stderr, "kubeone host-keys: %v. Nothing was written.", err)
		return ErrCaptureRefused
	}

	// ended is the check of the deadline from here to the write. The
	// cleanup of the pods (in Capture) has 30 s of its own, so the deadline
	// can end after the pods returned, and the lock of a file that no other
	// run holds does not wait: without the checks, a run could write after
	// its deadline or after a signal.
	ended := func() error {
		if parent.Err() != nil {
			return parent.Err()
		}
		if ctx.Err() != nil {
			ui.ErrorTo(stderr, "kubeone host-keys: the capture did not end within %s (the delete of the pods or the wait for the lock took the rest). Nothing was written.", wait)
			return ErrCaptureRefused
		}
		return nil
	}
	if err := ended(); err != nil {
		return err
	}

	// The merge reads the pin file again under its lock: another writer
	// can have added a pin while the pods ran, and that pin stays.
	release, err := captureLock(ctx, parent, stderr, req.File, wait)
	if err != nil {
		return err
	}
	defer release()
	if err := ended(); err != nil {
		return err
	}
	merged, status, err := mergeCapture(stderr, req.File, targets, keys, pins, state)
	if err != nil {
		return err
	}
	if c.beforeWrite != nil {
		c.beforeWrite()
	}
	if err := ended(); err != nil {
		return err
	}
	// One rule for the pins that this run did not add, in both
	// implementations: they stay as they are (writeHostKeysRaw; bash:
	// kubeone::_host_keys_add). A retired pin that does not parse does not
	// stop the write; the pins of this run parse (ParseHostKeyLine). The
	// write checks the deadline and a signal again right before its rename
	// (ended), so the temp file of a run that ended goes, and the pin file
	// stays as it was.
	if err := writeHostKeysRaw(req.File, merged, ended); err != nil {
		if parent.Err() != nil {
			return parent.Err()
		}
		if errors.Is(err, ErrCaptureRefused) {
			return ErrCaptureRefused
		}
		ui.ErrorTo(stderr, "kubeone host-keys: cannot write %s: %v. Nothing was written.", req.File, err)
		return ErrCaptureRefused
	}
	// The fingerprints go out after the write, so a line of stdout is a
	// pin in the file.
	for _, n := range targets {
		fmt.Fprintf(stdout, "%s\t%s\t%s\n", n, keys[n].Fingerprint, status[n])
	}
	fmt.Fprintf(stdout, "lo wrote %s. Compare each fingerprint with the console of its host, then commit host-keys.yaml.\n", req.File)
	return nil
}

// Forget removes the pins of names from the pin file: the first step of
// the refresh of a rebuilt host. A name with no pin is a warning. It holds
// the lock of the pin file from the read to the write (lockHostKeys).
func Forget(ctx context.Context, stdout, stderr io.Writer, file string, names []string) error {
	if _, err := os.Stat(file); err != nil {
		ui.ErrorTo(stderr, "kubeone host-keys: %s does not exist.", file)
		return ErrCaptureRefused
	}
	release, err := lockHostKeys(ctx, file)
	if err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		ui.ErrorTo(stderr, "kubeone host-keys: %v. Nothing was written.", err)
		return ErrCaptureRefused
	}
	defer release()
	pins, err := ReadHostKeys(file)
	if err != nil {
		ui.ErrorTo(stderr, "kubeone host-keys: %v", err)
		return ErrCaptureRefused
	}
	var removed []string
	for _, n := range names {
		if _, ok := pins[n]; !ok {
			ui.WarnTo(stderr, "kubeone host-keys: %s has no pin for %s.", file, ui.Shown(n))
			continue
		}
		delete(pins, n)
		removed = append(removed, n)
	}
	if len(removed) == 0 {
		return nil
	}
	// The pins that stay are written back as they are: a pin that does not
	// parse stays for the inventory to name, and is never dropped here.
	if err := writeHostKeysRaw(file, pins, ctx.Err); err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		ui.ErrorTo(stderr, "kubeone host-keys: cannot write %s: %v. Nothing was written.", file, err)
		return ErrCaptureRefused
	}
	// The names go out after the write, so a line of stdout is a pin that
	// is gone from the file.
	for _, n := range removed {
		fmt.Fprintf(stdout, "%s\tforgotten\n", n)
	}
	fmt.Fprintf(stdout, "lo wrote %s. Commit host-keys.yaml.\n", file)
	return nil
}
