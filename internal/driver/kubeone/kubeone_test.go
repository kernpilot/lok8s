package kubeone

// kubeone_test.go pins the exec-wrapper behavior of the KubeOne driver
// against the bash source of truth (.lok8s/drivers/kubeone/main): the
// apply-in-workdir contract, the status word mapping (negative patterns
// first), the destroy ordering (reset warn-and-continue, provider-destroy
// KEEPS the kubeconfig on failure — the billing incident), and the
// kubeconfig copy + chmod 600.

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"testing"

	"gopkg.in/yaml.v3"

	"github.com/kernpilot/lok8s/internal/config"
	"github.com/kernpilot/lok8s/internal/driver"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/fsutil"
	"github.com/kernpilot/lok8s/internal/testutil"
	"github.com/kernpilot/lok8s/internal/ui"
)

const testSpecYAML = `apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata:
  name: test-prod
spec:
  kubernetes:
    version: "v1.35.5"
  provider:
    name: hetzner
`

type fakeRunner struct {
	calls   []execx.Cmd
	handler func(c execx.Cmd) error
	ctx     context.Context // the context of the last call
}

func (r *fakeRunner) Run(ctx context.Context, c execx.Cmd) error {
	r.calls = append(r.calls, c)
	r.ctx = ctx
	if r.handler != nil {
		return r.handler(c)
	}
	return nil
}

type fakeProvider struct {
	log          []string
	provisionErr error
	destroyErr   error
	validateErr  error
	output       []byte
	status       string
}

func (p *fakeProvider) Validate(ctx context.Context, configFile string) error {
	p.log = append(p.log, "validate")
	return p.validateErr
}

func (p *fakeProvider) CredentialData(ctx context.Context, configFile string) (map[string]string, error) {
	return nil, nil
}

func (p *fakeProvider) Provision(ctx context.Context, configFile, workDir string) error {
	p.log = append(p.log, "provision:"+workDir)
	return p.provisionErr
}

func (p *fakeProvider) Destroy(ctx context.Context, configFile, workDir string) error {
	p.log = append(p.log, "destroy:"+workDir)
	return p.destroyErr
}

func (p *fakeProvider) Output(ctx context.Context, configFile string) ([]byte, error) {
	if p.output == nil {
		return nil, errors.New("no output")
	}
	return p.output, nil
}

type statusFakeProvider struct{ fakeProvider }

func (p *statusFakeProvider) ProviderStatus(ctx context.Context, configFile string) (string, error) {
	if p.status == "" {
		return "Running", nil
	}
	return p.status, nil
}

func testDriver(t *testing.T, prov driver.Provider) (*Driver, *fakeRunner, *bytes.Buffer, *config.Paths) {
	t.Helper()
	base := t.TempDir()
	p := &config.Paths{
		Base:     base,
		Bin:      filepath.Join(base, ".bin"),
		Lok8s:    filepath.Join(base, ".lok8s"),
		Clusters: filepath.Join(base, "clusters"),
	}
	testutil.WriteFile(t, filepath.Join(p.Clusters, "test.lok8s.dev", "cluster.lok8s.yaml"), testSpecYAML)
	runner := &fakeRunner{}
	var errBuf bytes.Buffer
	d := New(&driver.Deps{
		Paths:              p,
		Runner:             runner,
		Stderr:             &errBuf,
		Provider:           prov,
		ProviderName:       "hetzner",
		ProviderConfigFile: "/dev/null",
	})
	return d, runner, &errBuf, p
}

// clearVarEnv registers restores for (and unsets) every env var the driver
// exports, so tests are hermetic against each other and the caller.
func clearVarEnv(t *testing.T) {
	t.Helper()
	for _, k := range []string{
		"CLUSTER_NAME", "K8S_VERSION", "POD_SUBNET", "SERVICE_SUBNET",
		"CP_REPLICAS", "CNI_PLUGIN", "CSI_PLUGIN", "CLOUD_PROVIDER",
		"KUBE_PROXY_SKIP", "SSH_USER", "SSH_PORT", "SSH_PRIVATE_KEY",
		"SSH_PUBLIC_KEY", "ADDONS_ENABLED", "ADDONS_PATH",
		"LOK8S_SPEC_CLUSTER_DOMAIN", "LOK8S_SPEC_DNS_DOMAINFILTER",
		"LOK8S_SPEC_OIDC_ISSUER", "LOK8S_SPEC_OIDC_CLIENTID",
		"LOK8S_SPEC_OIDC_USERNAMECLAIM", "LOK8S_SPEC_OIDC_USERNAMEPREFIX",
		"LOK8S_SPEC_OIDC_GROUPSCLAIM", "LOK8S_SPEC_OIDC_GROUPSPREFIX",
		"LOK8S_SPEC_OIDC_CABUNDLE", "DOMAIN_NAME",
		"HROBOT_USER", "HROBOT_PASSWORD", "HCLOUD_TOKEN",
		"ROBOT_USER", "ROBOT_PASSWORD", "HETZNER_ROBOT_USER", "HETZNER_ROBOT_PASSWORD",
	} {
		t.Setenv(k, "")
		os.Unsetenv(k)
	}
}

// ── Registry ──────────────────────────────────────────────

func TestDriverRegistered(t *testing.T) {
	t.Parallel()
	if _, ok := driver.Get(Name); !ok {
		t.Fatal("kubeone driver not registered")
	}
}

// ── kubeone::apply — CWD + relative manifest contract ─────

func TestApplyRunsInWorkDirWithRelativeManifest(t *testing.T) {
	clearVarEnv(t)
	d, runner, _, p := testDriver(t, nil)
	wd := filepath.Join(p.Clusters, "test.lok8s.dev", ".kubeone")
	testutil.WriteFile(t, filepath.Join(wd, "kubeone.yaml"), "name: test-prod\n")

	if err := d.Apply(t.Context(), wd, ""); err != nil {
		t.Fatal(err)
	}
	if len(runner.calls) != 1 {
		t.Fatalf("expected 1 exec, got %d", len(runner.calls))
	}
	c := runner.calls[0]
	if c.Name != "kubeone" {
		t.Errorf("tool = %s", c.Name)
	}
	// kubeone writes <name>-kubeconfig to CWD — the run MUST be CD'd into
	// the work dir with the RELATIVE manifest path (the manifest copy of
	// the run, beside kubeone.yaml).
	if c.Dir != wd {
		t.Errorf("Dir = %q, want %q", c.Dir, wd)
	}
	if len(c.Args) != 4 || c.Args[0] != "apply" || c.Args[1] != "--manifest" || c.Args[3] != "--auto-approve" ||
		filepath.Base(c.Args[2]) != c.Args[2] || !strings.HasPrefix(c.Args[2], runPrefix) || !strings.HasSuffix(c.Args[2], ".yaml") {
		t.Errorf("args = %v, want apply --manifest %s<random>.yaml --auto-approve", c.Args, runPrefix)
	}
}

// bats: "kubeone::apply: kubeone reads a copy of a manifest without an
// addons path". KubeOne reads the manifest when it starts, after lo read
// it, and the work dir is shared: lo gives kubeone a private copy of the
// bytes that it read, also when the manifest names no addons directory.
// The fake kubeone replaces the shared kubeone.yaml (with one that names
// an addons directory with a keys-only Secret) before it reads its
// manifest: it reads the bytes that lo read, unchanged, and nothing of
// the run is left.
func TestApplyKubeOneReadsACopyOfAManifestWithoutAddons(t *testing.T) {
	const manifest = "name: test-prod\n# no addons path\nversions:\n  kubernetes: \"1.31.0\"\n"
	clearVarEnv(t)
	d, runner, _, p := testDriver(t, nil)
	wd := filepath.Join(p.Clusters, "test.lok8s.dev", ".kubeone")
	testutil.WriteFile(t, filepath.Join(wd, "kubeone.yaml"), manifest)
	var read string
	runner.handler = func(c execx.Cmd) error {
		testutil.WriteFile(t, filepath.Join(wd, "kubeone.yaml"), kubeoneAddonsManifest)
		testutil.WriteFile(t, filepath.Join(wd, "addons", "ccm-hetzner", "ccm.yaml"),
			"apiVersion: v1\nkind: Secret\nmetadata:\n  name: hcloud\n  annotations:\n    secrets.lok8s.dev/keys-only: \"true\"\n")
		path := filepath.Join(c.Dir, c.Args[2])
		if fi, err := os.Stat(path); err != nil || fi.Mode() != 0o600 {
			t.Errorf("%s: %v (%v), want mode 0600", path, fi, err)
		}
		b, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		read = string(b)
		return nil
	}
	if err := d.Apply(t.Context(), wd, ""); err != nil {
		t.Fatal(err)
	}
	if read != manifest {
		t.Errorf("kubeone read %q, want the bytes that lo read %q", read, manifest)
	}
	if left, _ := filepath.Glob(filepath.Join(wd, runPrefix+"*")); len(left) != 0 {
		t.Errorf("the run copy is left after the run: %v", left)
	}
}

// A host list of an older lok8s (output.json, the --tfjson file of
// kubeone) has no pinned host key: apply, reset and status refuse it, and
// kubeone does not run (bash: the same).
func TestKubeOneCallsRefuseALegacyOutputJSON(t *testing.T) {
	clearVarEnv(t)
	d, runner, errBuf, p := testDriver(t, nil)
	wd := filepath.Join(p.Clusters, "test.lok8s.dev", ".kubeone")
	testutil.WriteFile(t, filepath.Join(wd, "kubeone.yaml"), "name: test-prod\n")
	testutil.WriteFile(t, filepath.Join(wd, "output.json"), "{}")
	calls := map[string]func() error{
		"apply": func() error { return d.Apply(t.Context(), wd, "") },
		"reset": func() error { return d.Reset(t.Context(), wd) },
		"status": func() error {
			got, err := d.Status(t.Context(), "test.lok8s.dev")
			if got != "" {
				t.Errorf("status = %q, want no word", got)
			}
			return err
		},
	}
	for verb, call := range calls {
		errBuf.Reset()
		if err := call(); err == nil {
			t.Errorf("%s: no error", verb)
		}
		want := filepath.Join(wd, "output.json") + " is a host list from an older lok8s, and its hosts have no pinned host key, so lo runs no kubeone " + verb + ". lo provision writes the hosts into kubeone.yaml with their pins and removes output.json."
		if !strings.Contains(errBuf.String(), want) {
			t.Errorf("%s: stderr = %q", verb, errBuf.String())
		}
	}
	if len(runner.calls) != 0 {
		t.Errorf("kubeone ran: %v", runner.calls)
	}
}

// pinnedManifest is a manifest with cp-0 (no pin in it) and worker-0 (the
// pin EC3, stale against the pin file of the tests: EC1 and EC2).
func pinnedManifest(k map[string]string) string {
	return "apiVersion: kubeone.k8c.io/v1beta2\nkind: KubeOneCluster\ncontrolPlane:\n  hosts:\n" +
		"    - publicAddress: \"203.0.113.1\"\n      hostname: \"cp-0\"\n" +
		"staticWorkers:\n  hosts:\n    - publicAddress: \"203.0.113.2\"\n      hostname: \"worker-0\"\n" +
		"      sshHostPublicKey: \"" + k["EC3"] + "\"\n"
}

// hostKeyIn is sshHostPublicKey of the host name in section of the
// manifest raw ("" when it has none).
func hostKeyIn(t *testing.T, raw []byte, section, name string) string {
	t.Helper()
	root, err := parseYAMLDoc(raw)
	if err != nil {
		t.Fatal(err)
	}
	if seq := mapValue(mapValue(root, section), "hosts"); seq != nil {
		for _, h := range seq.Content {
			if hn := mapValue(h, "hostname"); hn != nil && hn.Value == name {
				if key := mapValue(h, "sshHostPublicKey"); key != nil {
					return key.Value
				}
				return ""
			}
		}
	}
	t.Fatalf("no host %s in %s of %s", name, section, raw)
	return ""
}

// The copy that kubeone reads has the pins of host-keys.yaml, not those of
// kubeone.yaml: for apply, reset and status. reset and status read it by
// its absolute path; kubeone.yaml stays as it was, and no copy is left.
func TestKubeOneCallsReadThePinsOfThePinFile(t *testing.T) {
	k := fixtureKeys(t)
	clearVarEnv(t)
	d, runner, _, p := testDriver(t, nil)
	wd := filepath.Join(p.Clusters, "test.lok8s.dev", ".kubeone")
	manifest := pinnedManifest(k)
	testutil.WriteFile(t, filepath.Join(wd, "kubeone.yaml"), manifest)
	if err := WriteHostKeys(filepath.Join(p.Clusters, "test.lok8s.dev", HostKeysFile), map[string]string{
		"cp-0": "ecdsa-sha2-nistp256 " + k["EC1"], "worker-0": "ecdsa-sha2-nistp256 " + k["EC2"],
	}); err != nil {
		t.Fatal(err)
	}
	var read []byte
	runner.handler = func(c execx.Cmd) error {
		path := c.Args[2]
		if c.Dir != "" {
			path = filepath.Join(c.Dir, path)
		}
		b, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		read = b
		if c.Stdout != nil {
			fmt.Fprint(c.Stdout, "all components healthy")
		}
		return nil
	}
	check := func(verb string) {
		t.Helper()
		if got := hostKeyIn(t, read, "controlPlane", "cp-0"); got != k["EC1"] {
			t.Errorf("%s: cp-0 = %q, want EC1", verb, got)
		}
		if got := hostKeyIn(t, read, "staticWorkers", "worker-0"); got != k["EC2"] {
			t.Errorf("%s: worker-0 = %q, want EC2 (the pin file wins over the stale pin of kubeone.yaml)", verb, got)
		}
		if b, _ := os.ReadFile(filepath.Join(wd, "kubeone.yaml")); string(b) != manifest {
			t.Errorf("%s: kubeone.yaml changed:\n%s", verb, b)
		}
		if left, _ := filepath.Glob(filepath.Join(wd, runPrefix+"*")); len(left) != 0 {
			t.Errorf("%s: the run copy is left: %v", verb, left)
		}
	}
	if err := d.Apply(t.Context(), wd, ""); err != nil {
		t.Fatal(err)
	}
	check("apply")
	if err := d.Reset(t.Context(), wd); err != nil {
		t.Fatal(err)
	}
	check("reset")
	c := runner.calls[len(runner.calls)-1]
	if c.Dir != "" || len(c.Args) != 4 || c.Args[0] != "reset" || c.Args[3] != "--auto-approve" ||
		filepath.Dir(c.Args[2]) != wd || !strings.HasPrefix(filepath.Base(c.Args[2]), runPrefix) {
		t.Errorf("reset: Dir %q, args %v; want reset --manifest %s/%s<random>.yaml --auto-approve", c.Dir, c.Args, wd, runPrefix)
	}
	got, err := d.Status(t.Context(), "test.lok8s.dev")
	if err != nil || got != "Healthy" {
		t.Fatalf("status = %q, %v; want Healthy", got, err)
	}
	check("status")
	if c := runner.calls[len(runner.calls)-1]; len(c.Args) != 3 || c.Args[0] != "status" || filepath.Dir(c.Args[2]) != wd {
		t.Errorf("status args %v", c.Args)
	}
}

// When each host has its pin already, the copy holds the bytes that lo
// read (a comment stays).
func TestApplyCopyKeepsTheBytesWhenEachHostHasItsPin(t *testing.T) {
	k := fixtureKeys(t)
	clearVarEnv(t)
	d, runner, _, p := testDriver(t, nil)
	wd := filepath.Join(p.Clusters, "test.lok8s.dev", ".kubeone")
	manifest := strings.Replace(pinnedManifest(k), k["EC3"], k["EC2"], 1)
	manifest = strings.Replace(manifest, "      hostname: \"cp-0\"\n", "      hostname: \"cp-0\"\n      sshHostPublicKey: \""+k["EC1"]+"\"\n", 1) +
		"# a comment that an edit of the copy would not keep\n"
	testutil.WriteFile(t, filepath.Join(wd, "kubeone.yaml"), manifest)
	if err := WriteHostKeys(filepath.Join(p.Clusters, "test.lok8s.dev", HostKeysFile), map[string]string{
		"cp-0": "ecdsa-sha2-nistp256 " + k["EC1"], "worker-0": "ecdsa-sha2-nistp256 " + k["EC2"],
	}); err != nil {
		t.Fatal(err)
	}
	var read string
	runner.handler = func(c execx.Cmd) error {
		b, err := os.ReadFile(filepath.Join(c.Dir, c.Args[2]))
		if err != nil {
			t.Fatal(err)
		}
		read = string(b)
		return nil
	}
	if err := d.Apply(t.Context(), wd, ""); err != nil {
		t.Fatal(err)
	}
	if read != manifest {
		t.Errorf("kubeone read:\n%s\nwant the bytes of kubeone.yaml:\n%s", read, manifest)
	}
}

// A host with no pin in host-keys.yaml (also one with a stale pin in
// kubeone.yaml, as after lo kubeone host-keys forget), and a host with a
// bastion, stop reset and status, and kubeone does not run.
func TestResetAndStatusRefuseAHostThatTheyCannotPin(t *testing.T) {
	k := fixtureKeys(t)
	for name, tc := range map[string]struct {
		pins     map[string]string
		manifest func(string) string
		want     string
	}{
		"no pin": {
			pins:     map[string]string{"cp-0": "ecdsa-sha2-nistp256 " + k["EC1"]},
			manifest: func(m string) string { return m },
			want:     "kubeone: no pinned host key for worker-0 in %[1]s, so lo runs no kubeone %[2]s. On a running cluster: lo kubeone host-keys capture --domain test.lok8s.dev.",
		},
		"a bastion": {
			pins: map[string]string{"cp-0": "ecdsa-sha2-nistp256 " + k["EC1"], "worker-0": "ecdsa-sha2-nistp256 " + k["EC2"]},
			manifest: func(m string) string {
				return strings.Replace(m, "      hostname: \"worker-0\"\n", "      hostname: \"worker-0\"\n      bastion: \"198.51.100.9\"\n", 1)
			},
			want: "kubeone: worker-0 has a bastion host in %[3]s. A bastion host is not supported with pinned host keys yet, so lo runs no kubeone %[2]s.",
		},
	} {
		t.Run(name, func(t *testing.T) {
			clearVarEnv(t)
			d, runner, errBuf, p := testDriver(t, nil)
			wd := filepath.Join(p.Clusters, "test.lok8s.dev", ".kubeone")
			testutil.WriteFile(t, filepath.Join(wd, "kubeone.yaml"), tc.manifest(pinnedManifest(k)))
			pinFile := filepath.Join(p.Clusters, "test.lok8s.dev", HostKeysFile)
			if err := WriteHostKeys(pinFile, tc.pins); err != nil {
				t.Fatal(err)
			}
			if err := d.Reset(t.Context(), wd); err == nil {
				t.Error("reset: no error")
			}
			if want := fmt.Sprintf(tc.want, pinFile, "reset", filepath.Join(wd, "kubeone.yaml")); !strings.Contains(errBuf.String(), want) {
				t.Errorf("reset: stderr = %q\nwant %q", errBuf.String(), want)
			}
			errBuf.Reset()
			if got, err := d.Status(t.Context(), "test.lok8s.dev"); err == nil || got != "" {
				t.Errorf("status = %q, %v; want no word and an error", got, err)
			}
			if want := fmt.Sprintf(tc.want, pinFile, "status", filepath.Join(wd, "kubeone.yaml")); !strings.Contains(errBuf.String(), want) {
				t.Errorf("status: stderr = %q\nwant %q", errBuf.String(), want)
			}
			if len(runner.calls) != 0 {
				t.Errorf("kubeone ran: %v", runner.calls)
			}
			if left, _ := filepath.Glob(filepath.Join(wd, runPrefix+"*")); len(left) != 0 {
				t.Errorf("the run copy is left: %v", left)
			}
		})
	}
}

func TestApplyCarriesRobotEnvAliases(t *testing.T) {
	clearVarEnv(t)
	t.Setenv("HROBOT_USER", "rob")
	t.Setenv("HROBOT_PASSWORD", "pw")
	d, runner, _, p := testDriver(t, nil)
	wd := filepath.Join(p.Clusters, "test.lok8s.dev", ".kubeone")
	testutil.WriteFile(t, filepath.Join(wd, "kubeone.yaml"), "name: test-prod\n")

	if err := d.Apply(t.Context(), wd, ""); err != nil {
		t.Fatal(err)
	}
	env := strings.Join(runner.calls[0].Env, ",")
	for _, want := range []string{"ROBOT_USER=rob", "HETZNER_ROBOT_USER=rob", "ROBOT_PASSWORD=pw", "HETZNER_ROBOT_PASSWORD=pw"} {
		if !strings.Contains(env, want) {
			t.Errorf("env missing %s (got %s)", want, env)
		}
	}
}

func TestApplyMissingManifestFails(t *testing.T) {
	clearVarEnv(t)
	d, runner, errBuf, p := testDriver(t, nil)
	wd := filepath.Join(p.Clusters, "test.lok8s.dev", ".kubeone")
	if err := d.Apply(t.Context(), wd, ""); err == nil {
		t.Fatal("expected failure")
	}
	if len(runner.calls) != 0 {
		t.Fatal("kubeone must not run without a manifest")
	}
	if !strings.Contains(errBuf.String(), "kubeone.yaml not found in") {
		t.Errorf("stderr = %q", errBuf.String())
	}
}

// ── kubeone::reset — absolute paths ───────────────────────

func TestResetUsesAbsolutePaths(t *testing.T) {
	clearVarEnv(t)
	d, runner, _, p := testDriver(t, nil)
	wd := filepath.Join(p.Clusters, "test.lok8s.dev", ".kubeone")
	testutil.WriteFile(t, filepath.Join(wd, "kubeone.yaml"), "name: test-prod\n")

	if err := d.Reset(t.Context(), wd); err != nil {
		t.Fatal(err)
	}
	c := runner.calls[0]
	if c.Dir != "" {
		t.Errorf("reset must not change CWD, got Dir=%q", c.Dir)
	}
	if len(c.Args) != 4 || !filepath.IsAbs(c.Args[2]) || filepath.Dir(c.Args[2]) != wd {
		t.Errorf("reset manifest is not an absolute copy in the work dir: %v", c.Args)
	}
}

// ── Status word mapping ───────────────────────────────────

func TestStatusWordMapping(t *testing.T) {
	cases := []struct {
		name   string
		output string
		err    error
		want   string
	}{
		// NEGATIVE patterns first: "not healthy" contains "healthy" — the
		// original bug reported a degraded cluster as Healthy.
		{"not healthy is Degraded", "cluster is not healthy", nil, "Degraded"},
		{"unhealthy is Degraded", "node x UNHEALTHY", nil, "Degraded"},
		{"degraded", "status: degraded", nil, "Degraded"},
		{"healthy", "all components healthy", nil, "Healthy"},
		{"unknown words", "something else entirely", nil, "Unknown"},
		{"failure connection refused", "dial: connection refused", errors.New("exit 1"), "NotFound"},
		{"failure not found", "manifest not found", errors.New("exit 1"), "NotFound"},
		{"failure no such file", "no such file or directory", errors.New("exit 1"), "NotFound"},
		{"failure other", "boom", errors.New("exit 1"), "Unknown"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			clearVarEnv(t)
			d, runner, _, p := testDriver(t, nil)
			wd := filepath.Join(p.Clusters, "test.lok8s.dev", ".kubeone")
			testutil.WriteFile(t, filepath.Join(wd, "kubeone.yaml"), "name: test-prod\n")
			runner.handler = func(c execx.Cmd) error {
				fmt.Fprint(c.Stdout, tc.output)
				return tc.err
			}
			got, err := d.Status(t.Context(), "test.lok8s.dev")
			if err != nil {
				t.Fatal(err)
			}
			if got != tc.want {
				t.Fatalf("status = %q, want %q", got, tc.want)
			}
		})
	}
}

func TestStatusNotProvisionedWithoutManifest(t *testing.T) {
	clearVarEnv(t)
	d, _, _, _ := testDriver(t, nil)
	got, err := d.Status(t.Context(), "test.lok8s.dev")
	if err != nil {
		t.Fatal(err)
	}
	if got != "NotProvisioned" {
		t.Fatalf("status = %q, want NotProvisioned", got)
	}
}

func TestStatusDelegatesToProviderWithoutManifest(t *testing.T) {
	clearVarEnv(t)
	prov := &statusFakeProvider{}
	prov.status = "Partial"
	d, _, _, _ := testDriver(t, prov)
	got, err := d.Status(t.Context(), "test.lok8s.dev")
	if err != nil {
		t.Fatal(err)
	}
	if got != "Partial" {
		t.Fatalf("status = %q, want Partial", got)
	}
}

// ── Destroy ordering — the billing incident pins ──────────

func TestDestroyResetFailureWarnsAndContinues(t *testing.T) {
	clearVarEnv(t)
	prov := &fakeProvider{}
	d, runner, errBuf, p := testDriver(t, prov)
	wd := filepath.Join(p.Clusters, "test.lok8s.dev", ".kubeone")
	testutil.WriteFile(t, filepath.Join(wd, "kubeone.yaml"), "name: test-prod\n")
	runner.handler = func(c execx.Cmd) error { return errors.New("reset boom") }

	if err := d.Destroy(t.Context(), "test.lok8s.dev"); err != nil {
		t.Fatalf("reset failure must not fail the destroy, got %v", err)
	}
	if !strings.Contains(errBuf.String(), "kubeone reset failed — continuing with infrastructure destroy") {
		t.Errorf("missing warn, stderr = %q", errBuf.String())
	}
	if len(prov.log) != 1 || !strings.HasPrefix(prov.log[0], "destroy:") {
		t.Fatalf("provider destroy must still run, log = %v", prov.log)
	}
}

func TestDestroyProviderFailureKeepsKubeconfig(t *testing.T) {
	clearVarEnv(t)
	prov := &fakeProvider{destroyErr: errors.New("cloud api down")}
	d, _, _, p := testDriver(t, prov)
	// The one handle left to reach the still-billing servers:
	kc := filepath.Join(p.Base, ".kubeconfig", "test-prod.yaml")
	testutil.WriteFile(t, kc, "apiVersion: v1\n")

	err := d.Destroy(t.Context(), "test.lok8s.dev")
	if err == nil {
		t.Fatal("a failed infrastructure destroy must RETURN AN ERROR")
	}
	if _, statErr := os.Stat(kc); statErr != nil {
		t.Fatal("kubeconfig must be KEPT when the provider destroy fails (servers stay up and billing)")
	}
}

func TestDestroySuccessRemovesKubeconfig(t *testing.T) {
	clearVarEnv(t)
	prov := &fakeProvider{}
	d, _, _, p := testDriver(t, prov)
	kc := filepath.Join(p.Base, ".kubeconfig", "test-prod.yaml")
	testutil.WriteFile(t, kc, "apiVersion: v1\n")

	if err := d.Destroy(t.Context(), "test.lok8s.dev"); err != nil {
		t.Fatal(err)
	}
	if _, statErr := os.Stat(kc); statErr == nil {
		t.Fatal("kubeconfig must be removed after a successful destroy")
	}
}

func TestDestroyWithoutProviderWarns(t *testing.T) {
	clearVarEnv(t)
	d, _, errBuf, p := testDriver(t, nil)
	kc := filepath.Join(p.Base, ".kubeconfig", "test-prod.yaml")
	testutil.WriteFile(t, kc, "apiVersion: v1\n")

	if err := d.Destroy(t.Context(), "test.lok8s.dev"); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(errBuf.String(), "no provider loaded — cannot destroy infrastructure") {
		t.Errorf("stderr = %q", errBuf.String())
	}
}

// ── Hosted hooks ──────────────────────────────────────────

func TestHostedProvisionDelegates(t *testing.T) {
	clearVarEnv(t)
	d, runner, _, _ := testDriver(t, nil)
	called := ""
	d.Hooks.ReadKubehzConfig = func(clusterYAML string) (string, error) { return "hosted", nil }
	d.Hooks.ProvisionHosted = func(ctx context.Context, domain, clusterYAML string) error {
		called = domain
		return nil
	}
	if err := d.Provision(t.Context(), "test.lok8s.dev"); err != nil {
		t.Fatal(err)
	}
	if called != "test.lok8s.dev" {
		t.Fatal("hosted hook not called")
	}
	if len(runner.calls) != 0 {
		t.Fatal("hosted path must not exec kubeone")
	}
}

func TestHostedDestroyRequiresHook(t *testing.T) {
	clearVarEnv(t)
	d, _, _, _ := testDriver(t, nil)
	d.Hooks.ReadKubehzConfig = func(clusterYAML string) (string, error) { return "hosted", nil }
	// A HOSTED cluster must never get the self-hosted teardown.
	if err := d.Destroy(t.Context(), "test.lok8s.dev"); err == nil {
		t.Fatal("hosted destroy without a wired hook must error, not fall through")
	}
}

// ── Provision flow ────────────────────────────────────────

func realCoreTemplate(t *testing.T) string {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", ".lok8s", "drivers", "kubeone", "cluster", "core", "kubeone.yaml"))
	if err != nil {
		t.Fatalf("real core template unreadable: %v", err)
	}
	return string(raw)
}

func TestProvisionFullFlow(t *testing.T) {
	clearVarEnv(t)
	prov := &fakeProvider{}
	d, runner, _, p := testDriver(t, prov)
	testutil.WriteFile(t, filepath.Join(p.Lok8s, "drivers", "kubeone", "cluster", "core", "kubeone.yaml"), realCoreTemplate(t))
	wd := filepath.Join(p.Clusters, "test.lok8s.dev", ".kubeone")
	// A stale legacy tfjson that MUST be removed before the apply.
	testutil.WriteFile(t, filepath.Join(wd, "output.json"), "{}")

	inventoried := false
	d.Hooks.AppendInventory = func(ctx context.Context, configFile, manifest string) error {
		inventoried = true
		// The inventory goes into the staging file of the run, and the
		// legacy host list stays until the staging file is in place.
		if filepath.Dir(manifest) != wd || !strings.HasPrefix(filepath.Base(manifest), stagingPrefix) {
			t.Errorf("inventory manifest = %s", manifest)
		}
		if !fsutil.FileExists(filepath.Join(wd, "output.json")) {
			t.Error("output.json is gone before the inventory passed")
		}
		f, err := os.OpenFile(manifest, os.O_APPEND|os.O_WRONLY, 0)
		if err != nil {
			t.Fatal(err)
		}
		defer f.Close()
		_, err = f.WriteString("# the inventory\n")
		return err
	}
	runner.handler = func(c execx.Cmd) error {
		// kubeone apply writes <name>-kubeconfig into its CWD.
		testutil.WriteFile(t, filepath.Join(c.Dir, "test-prod-kubeconfig"), "apiVersion: v1\nkind: Config\n")
		return nil
	}

	if err := d.Provision(t.Context(), "test.lok8s.dev"); err != nil {
		t.Fatal(err)
	}
	if len(prov.log) == 0 || prov.log[0] != "provision:"+wd {
		t.Fatalf("provider provision log = %v", prov.log)
	}
	if !inventoried {
		t.Fatal("AppendInventory hook not called")
	}
	// The stale output.json was removed → no --tfjson on the apply.
	if args := strings.Join(runner.calls[0].Args, " "); strings.Contains(args, "--tfjson") {
		t.Errorf("stale output.json must be removed before apply: %s", args)
	}
	// The staging file with its inventory is kubeone.yaml now.
	if b, _ := os.ReadFile(filepath.Join(wd, "kubeone.yaml")); !strings.HasSuffix(string(b), "# the inventory\n") {
		t.Errorf("kubeone.yaml is not the inventoried staging file:\n%s", b)
	}
	if fsutil.FileExists(filepath.Join(wd, "output.json")) {
		t.Error("output.json is left after the provision")
	}
	if staged := stagedFiles(t, wd); len(staged) != 0 {
		t.Errorf("staging files are left after the provision: %q", staged)
	}
	// Kubeconfig copied to the standard location with mode 600.
	dst := filepath.Join(p.Base, ".kubeconfig", "test-prod.yaml")
	info, err := os.Stat(dst)
	if err != nil {
		t.Fatalf("kubeconfig not copied: %v", err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("kubeconfig mode = %o, want 600", info.Mode().Perm())
	}
}

// stagedFiles lists the staging files in the work dir wd.
func stagedFiles(t *testing.T, wd string) []string {
	t.Helper()
	entries, err := os.ReadDir(wd)
	if err != nil {
		t.Fatal(err)
	}
	var out []string
	for _, e := range entries {
		if strings.HasPrefix(e.Name(), stagingPrefix) {
			out = append(out, filepath.Join(wd, e.Name()))
		}
	}
	return out
}

// The first provision after the pins came, on a cluster with a complete
// inventory: the inventory stops (a host with no pin). kubeone.yaml and the
// legacy host list stay as they were, so status and reset can read the
// hosts after a capture; the staging file of the run (mode 0600) holds its
// render, without its inventory. A render that fails (no core template)
// keeps them too, and leaves no staging file.
func TestProvisionKeepsTheManifestAndTheHostListWhenTheInventoryStops(t *testing.T) {
	const old = "apiVersion: kubeone.k8c.io/v1beta2\nkind: KubeOneCluster\ncontrolPlane:\n  hosts:\n    - publicAddress: \"203.0.113.1\"\n      hostname: \"cp-0\"\n"
	for name, breakRender := range map[string]bool{"the inventory stops": false, "the render fails": true} {
		t.Run(name, func(t *testing.T) {
			clearVarEnv(t)
			d, runner, errBuf, p := testDriver(t, &fakeProvider{})
			testutil.WriteFile(t, filepath.Join(p.Lok8s, "drivers", "kubeone", "cluster", "core", "kubeone.yaml"), realCoreTemplate(t))
			wd := filepath.Join(p.Clusters, "test.lok8s.dev", ".kubeone")
			if breakRender {
				if err := os.Remove(filepath.Join(p.Lok8s, "drivers", "kubeone", "cluster", "core", "kubeone.yaml")); err != nil {
					t.Fatal(err)
				}
			}
			testutil.WriteFile(t, filepath.Join(wd, "kubeone.yaml"), old)
			testutil.WriteFile(t, filepath.Join(wd, "output.json"), "{\"hosts\": []}")
			d.Hooks.AppendInventory = func(ctx context.Context, configFile, manifest string) error {
				ui.ErrorTo(errBuf, "kubeone inventory: no pinned host key for cp-0")
				return ui.Handled(errors.New("no pin"))
			}
			if err := d.Provision(t.Context(), "test.lok8s.dev"); err == nil {
				t.Fatal("Provision passed")
			}
			if b, _ := os.ReadFile(filepath.Join(wd, "kubeone.yaml")); string(b) != old {
				t.Errorf("kubeone.yaml changed:\n%s", b)
			}
			if b, _ := os.ReadFile(filepath.Join(wd, "output.json")); string(b) != "{\"hosts\": []}" {
				t.Errorf("output.json changed or is gone: %q", b)
			}
			staged := stagedFiles(t, wd)
			if breakRender {
				if len(staged) != 0 {
					t.Errorf("a render that fails left staging files: %q", staged)
				}
			} else {
				if len(staged) != 1 {
					t.Fatalf("staging files %q, want the one of the run", staged)
				}
				if fi, err := os.Stat(staged[0]); err != nil || fi.Mode().Perm() != 0o600 {
					t.Errorf("the staging file: %v, %v (want mode 0600)", fi, err)
				}
				if !strings.Contains(errBuf.String(), "kubeone: lo provision stopped before it changed "+filepath.Join(wd, "kubeone.yaml")+": the manifest and the host list of the cluster stay as they were. The manifest of this run, without its inventory, is "+staged[0]+".") {
					t.Errorf("stderr = %q", errBuf.String())
				}
			}
			if len(runner.calls) != 0 {
				t.Errorf("kubeone ran: %v", runner.calls)
			}
		})
	}
}

// Runs that stop one after the other keep only the staging file of the
// last run (each run removes the staging files of earlier runs under the
// lock of the build), and a render that fails after them leaves none.
func TestBuildManifestKeepsOnlyTheStagingFileOfTheLastRun(t *testing.T) {
	clearVarEnv(t)
	d, _, _, p := testDriver(t, &fakeProvider{})
	core := filepath.Join(p.Lok8s, "drivers", "kubeone", "cluster", "core", "kubeone.yaml")
	testutil.WriteFile(t, core, realCoreTemplate(t))
	wd := filepath.Join(p.Clusters, "test.lok8s.dev", ".kubeone")
	spec := filepath.Join(p.Clusters, "test.lok8s.dev", "cluster.lok8s.yaml")
	testutil.WriteFile(t, filepath.Join(wd, "kubeone.yaml"), "old\n")
	d.Hooks.AppendInventory = func(ctx context.Context, configFile, manifest string) error {
		return ui.Handled(errors.New("no pin"))
	}
	var seen []string
	for range 2 {
		if err := d.buildManifest(t.Context(), spec, wd); err == nil {
			t.Fatal("buildManifest passed")
		}
		staged := stagedFiles(t, wd)
		if len(staged) != 1 || slices.Contains(seen, staged[0]) {
			t.Fatalf("staging files %q after the runs %q", staged, seen)
		}
		seen = append(seen, staged[0])
	}
	if err := os.Remove(core); err != nil {
		t.Fatal(err)
	}
	if err := d.buildManifest(t.Context(), spec, wd); err == nil {
		t.Fatal("buildManifest passed without a core template")
	}
	if staged := stagedFiles(t, wd); len(staged) != 0 {
		t.Errorf("staging files after a render that fails: %q", staged)
	}
	if b, _ := os.ReadFile(filepath.Join(wd, "kubeone.yaml")); string(b) != "old\n" {
		t.Errorf("kubeone.yaml changed: %q", b)
	}
}

// Two builds of one domain: the second, started while the first holds the
// lock of the build (here from its inventory step, with no wait), stops and
// changes nothing, and the first publishes its own staging file. A build
// that finds the lock held stops before the render.
func TestASecondBuildStopsWhileTheFirstHoldsTheLock(t *testing.T) {
	clearVarEnv(t)
	t.Setenv(hostKeysLockWaitEnv, "0")
	d, _, errBuf, p := testDriver(t, &fakeProvider{})
	testutil.WriteFile(t, filepath.Join(p.Lok8s, "drivers", "kubeone", "cluster", "core", "kubeone.yaml"), realCoreTemplate(t))
	wd := filepath.Join(p.Clusters, "test.lok8s.dev", ".kubeone")
	spec := filepath.Join(p.Clusters, "test.lok8s.dev", "cluster.lok8s.yaml")
	if err := os.MkdirAll(wd, 0o755); err != nil {
		t.Fatal(err)
	}
	var second error
	d.Hooks.AppendInventory = func(ctx context.Context, configFile, manifest string) error {
		before := stagedFiles(t, wd)
		second = d.buildManifest(ctx, spec, wd)
		if after := stagedFiles(t, wd); !slices.Equal(before, after) {
			t.Errorf("the second build changed the staging files: %q, then %q", before, after)
		}
		f, err := os.OpenFile(manifest, os.O_APPEND|os.O_WRONLY, 0)
		if err != nil {
			return err
		}
		defer f.Close()
		_, err = f.WriteString("# the inventory of the first build\n")
		return err
	}
	if err := d.buildManifest(t.Context(), spec, wd); err != nil {
		t.Fatalf("the first build: %v\n%s", err, errBuf.String())
	}
	lock := filepath.Join(wd, ManifestLockFile)
	want := "[error] kubeone: another lo run holds " + lock + ", the lock of " + filepath.Join(wd, "kubeone.yaml") + ": when it ends, run again. lo changed nothing.\n"
	if second == nil || errBuf.String() != want {
		t.Errorf("the second build: %v\n%s", second, errBuf.String())
	}
	if b, _ := os.ReadFile(filepath.Join(wd, "kubeone.yaml")); !strings.HasSuffix(string(b), "# the inventory of the first build\n") {
		t.Errorf("kubeone.yaml is not the staging file of the first build:\n%s", b)
	}
	if staged := stagedFiles(t, wd); len(staged) != 0 {
		t.Errorf("staging files are left: %q", staged)
	}

	// A lock that another run holds stops a build before the render.
	errBuf.Reset()
	l, err := os.OpenFile(lock, os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	if err := syscall.Flock(int(l.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		t.Fatal(err)
	}
	rendered := false
	d.Hooks.AppendInventory = func(ctx context.Context, configFile, manifest string) error { rendered = true; return nil }
	if err := d.buildManifest(t.Context(), spec, wd); err == nil || rendered || errBuf.String() != want {
		t.Errorf("a held lock: %v, rendered %v\n%s", err, rendered, errBuf.String())
	}
	if staged := stagedFiles(t, wd); len(staged) != 0 {
		t.Errorf("a held lock left staging files: %q", staged)
	}
}

// A legacy host list that cannot go (here a directory with a file in it)
// stops the provision before kubeone runs, after kubeone.yaml is in place.
func TestProvisionStopsWhenTheLegacyHostListCannotGo(t *testing.T) {
	clearVarEnv(t)
	d, runner, errBuf, p := testDriver(t, &fakeProvider{})
	testutil.WriteFile(t, filepath.Join(p.Lok8s, "drivers", "kubeone", "cluster", "core", "kubeone.yaml"), realCoreTemplate(t))
	wd := filepath.Join(p.Clusters, "test.lok8s.dev", ".kubeone")
	testutil.WriteFile(t, filepath.Join(wd, "output.json", "kept"), "x")
	d.Hooks.AppendInventory = func(ctx context.Context, configFile, manifest string) error { return nil }
	if err := d.Provision(t.Context(), "test.lok8s.dev"); err == nil {
		t.Fatal("Provision passed")
	}
	want := "[error] kubeone: cannot remove the legacy host list " + filepath.Join(wd, "output.json") + ", so lo runs no kubeone apply. Remove it, then run lo provision again.\n"
	if errBuf.String() != want {
		t.Errorf("stderr:\n%s\nwant:\n%s", errBuf.String(), want)
	}
	if len(runner.calls) != 0 {
		t.Errorf("kubeone ran: %v", runner.calls)
	}
	if !fsutil.FileExists(filepath.Join(wd, "kubeone.yaml")) {
		t.Error("kubeone.yaml is not in place")
	}
}

func TestProvisionRequiresProvider(t *testing.T) {
	clearVarEnv(t)
	d, _, errBuf, _ := testDriver(t, nil)
	if err := d.Provision(t.Context(), "test.lok8s.dev"); err == nil {
		t.Fatal("expected failure")
	}
	if !strings.Contains(errBuf.String(), "KubeOne driver requires spec.provider (no provider loaded)") {
		t.Errorf("stderr = %q", errBuf.String())
	}
}

func TestProvisionFailsWhenKubeconfigMissingAfterApply(t *testing.T) {
	clearVarEnv(t)
	prov := &fakeProvider{}
	d, _, errBuf, p := testDriver(t, prov)
	testutil.WriteFile(t, filepath.Join(p.Lok8s, "drivers", "kubeone", "cluster", "core", "kubeone.yaml"), realCoreTemplate(t))
	// Runner default: succeeds but writes nothing — the stale-kubeconfig
	// masking scenario of issue #91 inverted (fresh provision, no file).
	if err := d.Provision(t.Context(), "test.lok8s.dev"); err == nil {
		t.Fatal("expected failure")
	}
	if !strings.Contains(errBuf.String(), "after kubeone apply") {
		t.Errorf("stderr = %q", errBuf.String())
	}
}

// ── Kubeconfig path ───────────────────────────────────────

func TestKubeconfigPath(t *testing.T) {
	clearVarEnv(t)
	d, _, _, p := testDriver(t, nil)
	got, err := d.Kubeconfig(t.Context(), "test.lok8s.dev")
	if err != nil {
		t.Fatal(err)
	}
	if got != filepath.Join(p.Base, ".kubeconfig", "test-prod.yaml") {
		t.Fatalf("kubeconfig = %s", got)
	}
}

// ── the keys-only apply guard on the addons ───────────────

// kubeoneAddonsManifest is a manifest with the addons directory that lo
// writes for Hetzner (_append_inventory).
const kubeoneAddonsManifest = "name: test-prod\naddons:\n  enable: true\n  path: ./addons\n"

// bats (kubeone_addon_values_test.bats): "render_addons: a render with a
// keys-only Secret stops the apply before kubeone runs" and
// "kubeone::apply: every file of the addons directory passes the guard".
// KubeOne applies the files of the addons directory of the manifest
// itself: a file with a keys-only Secret (lo build --keys-only), one that
// does not parse, or a directory that cannot be read stops the apply
// before kubeone runs. Each file of the directory passes the guard, not
// only the two renders. Clean files run kubeone.
func TestApplyRefusesAKeysOnlySecretInAnAddon(t *testing.T) {
	const clean = "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: a\n"
	const marked = "apiVersion: v1\nkind: Secret\nmetadata:\n  name: hcloud\n  annotations:\n    secrets.lok8s.dev/keys-only: \"true\"\ndata:\n  token: \"\"\n"
	for name, tc := range map[string]struct {
		cilium, ccm, extra, want string
		lockExtra                bool
	}{
		"clean":        {cilium: clean, ccm: clean, extra: clean},
		"cilium":       {cilium: marked, ccm: clean, want: "[error] kubeone: refusing to apply addons/cilium/cilium.yaml: it holds a keys-only Secret (secrets.lok8s.dev/keys-only), which would replace each value with an empty one\n"},
		"ccm":          {cilium: clean, ccm: "---\n" + clean + "---\n" + marked, want: "[error] kubeone: refusing to apply addons/ccm-hetzner/ccm.yaml: it holds a keys-only Secret (secrets.lok8s.dev/keys-only), which would replace each value with an empty one\n"},
		"ccm not YAML": {cilium: clean, ccm: "kind: [Secret\n", want: "[error] kubeone: refusing to apply addons/ccm-hetzner/ccm.yaml: it does not parse as YAML, so it cannot be checked for a keys-only Secret (secrets.lok8s.dev/keys-only)\n"},
		// Each file of the addons directory, not only the two renders
		// (bats: "kubeone::apply: every file of the addons directory
		// passes the guard").
		"another file":           {cilium: clean, ccm: clean, extra: marked, want: "[error] kubeone: refusing to apply addons/extra/deep/x.yaml: it holds a keys-only Secret (secrets.lok8s.dev/keys-only), which would replace each value with an empty one\n"},
		"another file not YAML":  {cilium: clean, ccm: clean, extra: "kind: [Secret\n", want: "[error] kubeone: refusing to apply addons/extra/deep/x.yaml: it does not parse as YAML, so it cannot be checked for a keys-only Secret (secrets.lok8s.dev/keys-only)\n"},
		"a directory unreadable": {cilium: clean, ccm: clean, extra: clean, lockExtra: true, want: "[error] kubeone: refusing to apply addons/extra/deep: it cannot be read, so it cannot be checked for a keys-only Secret (secrets.lok8s.dev/keys-only)\n"},
	} {
		t.Run(name, func(t *testing.T) {
			if tc.lockExtra && os.Geteuid() == 0 {
				t.Skip("root reads a directory with mode 0")
			}
			clearVarEnv(t)
			d, runner, errBuf, p := testDriver(t, nil)
			wd := filepath.Join(p.Clusters, "test.lok8s.dev", ".kubeone")
			testutil.WriteFile(t, filepath.Join(wd, "kubeone.yaml"), kubeoneAddonsManifest)
			deep := filepath.Join(wd, "addons", "extra", "deep")
			d.Hooks.PrepareApply = func(ctx context.Context, workDir, clusterYAML string) error {
				testutil.WriteFile(t, filepath.Join(workDir, "addons", "cilium", "cilium.yaml"), tc.cilium)
				testutil.WriteFile(t, filepath.Join(workDir, "addons", "ccm-hetzner", "ccm.yaml"), tc.ccm)
				if tc.extra != "" {
					testutil.WriteFile(t, filepath.Join(deep, "x.yaml"), tc.extra)
				}
				if tc.lockExtra {
					if err := os.Chmod(deep, 0); err != nil {
						return err
					}
					t.Cleanup(func() { _ = os.Chmod(deep, 0o755) })
				}
				return os.MkdirAll(filepath.Join(workDir, "addons", "csi-hetzner"), 0o755)
			}
			err := d.Apply(t.Context(), wd, "")
			if tc.want == "" {
				if err != nil || len(runner.calls) != 1 || runner.calls[0].Name != "kubeone" {
					t.Fatalf("clean addons: err %v, calls %v", err, runner.calls)
				}
				return
			}
			if err == nil || len(runner.calls) != 0 {
				t.Fatalf("err %v, calls %v: kubeone must not run", err, runner.calls)
			}
			if errBuf.String() != tc.want {
				t.Errorf("stderr = %q, want %q", errBuf.String(), tc.want)
			}
			if left, _ := filepath.Glob(filepath.Join(wd, runPrefix+"*")); len(left) != 0 {
				t.Errorf("a refused apply left the run copy: %v", left)
			}
		})
	}
}

// bats: "kubeone::apply: kubeone reads the checked copy of the addons, not
// the shared files". The case: a KubeOne that pauses
// before it reads the addons; meanwhile the shared files in the work dir
// get a keys-only Secret; then it reads. It reads the checked bytes: lo
// copied them into a private run directory (0700, files 0600, the empty
// csi-hetzner shadow too), and the manifest copy beside it, in the work
// dir, names that directory. The run copy is gone after the run, also when
// kubeone fails.
func TestApplyKubeOneReadsTheCheckedCopyOfTheAddons(t *testing.T) {
	const cilium = "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: cilium\ndata:\n  v: |+\n    x\n\n\n"
	const ccm = "apiVersion: v1\nkind: Secret\nmetadata:\n  name: hcloud\nstringData:\n  token: abc\n"
	const marked = "apiVersion: v1\nkind: Secret\nmetadata:\n  name: hcloud\n  annotations:\n    secrets.lok8s.dev/keys-only: \"true\"\ndata:\n  token: \"\"\n"
	for _, kubeoneFails := range []bool{false, true} {
		clearVarEnv(t)
		d, runner, _, p := testDriver(t, nil)
		wd := filepath.Join(p.Clusters, "test.lok8s.dev", ".kubeone")
		testutil.WriteFile(t, filepath.Join(wd, "kubeone.yaml"), kubeoneAddonsManifest)
		d.Hooks.PrepareApply = func(ctx context.Context, workDir, clusterYAML string) error {
			testutil.WriteFile(t, filepath.Join(workDir, "addons", "cilium", "cilium.yaml"), cilium)
			testutil.WriteFile(t, filepath.Join(workDir, "addons", "ccm-hetzner", "ccm.yaml"), ccm)
			return os.MkdirAll(filepath.Join(workDir, "addons", "csi-hetzner"), 0o755)
		}
		read := map[string]string{}
		runner.handler = func(c execx.Cmd) error {
			if len(c.Args) < 3 || c.Args[1] != "--manifest" {
				t.Fatalf("args = %v", c.Args)
			}
			// The manifest copy is in the work dir: KubeOne resolves the
			// other relative paths (the PKI backup) against its directory.
			manifest := filepath.Join(c.Dir, c.Args[2])
			if filepath.Dir(manifest) != wd || !strings.HasPrefix(filepath.Base(manifest), runPrefix) {
				t.Errorf("manifest = %s, want a run copy in %s", manifest, wd)
			}
			raw, err := os.ReadFile(manifest)
			if err != nil {
				t.Fatal(err)
			}
			var spec struct {
				Name   string `yaml:"name"`
				Addons struct {
					Enable bool   `yaml:"enable"`
					Path   string `yaml:"path"`
				} `yaml:"addons"`
			}
			if err := yaml.Unmarshal(raw, &spec); err != nil {
				t.Fatal(err)
			}
			if spec.Name != "test-prod" || !spec.Addons.Enable {
				t.Errorf("the manifest copy lost a key: %+v", spec)
			}
			addons := spec.Addons.Path
			if filepath.Dir(addons) != strings.TrimSuffix(manifest, ".yaml") {
				t.Errorf("addons.path = %s, want the run directory of %s", addons, manifest)
			}
			for path, want := range map[string]os.FileMode{manifest: 0o600, filepath.Dir(addons): 0o700 | os.ModeDir, addons: 0o700 | os.ModeDir} {
				if fi, err := os.Stat(path); err != nil || fi.Mode() != want {
					t.Errorf("%s: mode %v (%v), want %v", path, fi.Mode(), err, want)
				}
			}
			// Meanwhile: the shared files change.
			for _, f := range []string{"cilium/cilium.yaml", "ccm-hetzner/ccm.yaml"} {
				testutil.WriteFile(t, filepath.Join(wd, "addons", f), marked)
			}
			// Resumed: KubeOne reads the addons directory of its manifest.
			_ = filepath.WalkDir(addons, func(path string, de fs.DirEntry, err error) error {
				rel, _ := filepath.Rel(addons, path)
				if err != nil || de.IsDir() {
					read[rel+"/"] = ""
					return err
				}
				fi, _ := de.Info()
				if fi.Mode() != 0o600 {
					t.Errorf("%s: mode %v, want 0600", rel, fi.Mode())
				}
				b, _ := os.ReadFile(path)
				read[rel] = string(b)
				return nil
			})
			if kubeoneFails {
				return errors.New("kubeone failed")
			}
			return nil
		}
		err := d.Apply(t.Context(), wd, "")
		if (err != nil) != kubeoneFails {
			t.Fatalf("Apply = %v (kubeone fails: %v)", err, kubeoneFails)
		}
		want := map[string]string{"./": "", "cilium/": "", "ccm-hetzner/": "", "csi-hetzner/": "", "cilium/cilium.yaml": cilium, "ccm-hetzner/ccm.yaml": ccm}
		if fmt.Sprint(read) != fmt.Sprint(want) {
			t.Errorf("kubeone read %q, want the checked bytes %q", read, want)
		}
		if left, _ := filepath.Glob(filepath.Join(wd, runPrefix+"*")); len(left) != 0 {
			t.Errorf("the run copy is left after the run: %v", left)
		}
	}
}

// A manifest whose addons path is not a directory gets no copy of it: the
// manifest copy names the run's addons directory, which does not exist,
// and KubeOne reports a missing addons directory as it did before.
func TestApplyWithAMissingAddonsDirectory(t *testing.T) {
	clearVarEnv(t)
	d, runner, _, p := testDriver(t, nil)
	wd := filepath.Join(p.Clusters, "test.lok8s.dev", ".kubeone")
	testutil.WriteFile(t, filepath.Join(wd, "kubeone.yaml"), kubeoneAddonsManifest)
	runner.handler = func(c execx.Cmd) error {
		raw, err := os.ReadFile(filepath.Join(c.Dir, c.Args[2]))
		if err != nil {
			t.Fatal(err)
		}
		var spec struct {
			Addons struct {
				Path string `yaml:"path"`
			} `yaml:"addons"`
		}
		if err := yaml.Unmarshal(raw, &spec); err != nil {
			t.Fatal(err)
		}
		if _, err := os.Stat(spec.Addons.Path); !errors.Is(err, fs.ErrNotExist) {
			t.Errorf("addons.path %s: %v, want no directory", spec.Addons.Path, err)
		}
		return nil
	}
	if err := d.Apply(t.Context(), wd, ""); err != nil {
		t.Fatal(err)
	}
	if len(runner.calls) != 1 {
		t.Fatalf("calls = %v", runner.calls)
	}
}
