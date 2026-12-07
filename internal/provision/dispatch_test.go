package provision

// dispatch_test.go ports the dispatch flows of tests/unit/provision_test.bats
// (spec resolution is in spec_test.go, the credential loading in
// creds_test.go). The bats' "kind script missing driver::provision" contract-
// violation case has no Go analogue: the Driver interface enforces the
// contract at compile time.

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
	"github.com/kernpilot/lok8s/internal/testutil"
)

// ── Dispatch ──────────────────────────────────────────────

// bats: "provision::dispatch reads .kind from cluster spec and sources kind script"
func TestDispatchReadsKindAndProvisions(t *testing.T) {
	log := []string{}
	d, _ := loDispatcher(t, &fakeDriver{log: &log})
	if err := d.Dispatch(t.Context(), "test.lok8s.dev", false); err != nil {
		t.Fatal(err)
	}
	if len(log) != 1 || log[0] != "provision:test.lok8s.dev" {
		t.Fatalf("got %v", log)
	}
}

// bats: "provision::dispatch fails for deploy domains"
func TestDispatchRefusesDeployDomain(t *testing.T) {
	p := testPaths(t)
	testutil.WriteFile(t, filepath.Join(p.Clusters, "test.lok8s.dev", "deploy.lok8s.yaml"), deploySpecYAML)
	var errBuf bytes.Buffer
	d := &Dispatcher{Paths: p, Stderr: &errBuf}
	if err := d.Dispatch(t.Context(), "test.lok8s.dev", false); err == nil {
		t.Fatal("expected failure")
	}
	assertContains(t, errBuf.String(), "Cannot provision a deployment domain. Use 'lo deploy test.lok8s.dev' instead.")
	assertContains(t, errBuf.String(), "Deployment domains reference a cluster via spec.clusterRef.domain.")
}

// bats: "provision::dispatch fails for unknown kind"
func TestDispatchUnknownKind(t *testing.T) {
	d, errBuf := loDispatcher(t, nil) // Drivers lookup answers false
	if err := d.Dispatch(t.Context(), "test.lok8s.dev", false); err == nil {
		t.Fatal("expected failure")
	}
	assertContains(t, errBuf.String(), "Unknown cluster kind")
}

// A malformed `.kind` is NEVER defaulted (bash: read_kind rc 2 branch).
func TestDispatchMalformedKind(t *testing.T) {
	p := testPaths(t)
	testutil.WriteFile(t, filepath.Join(p.Clusters, "bad.dev", "cluster.lok8s.yaml"),
		"kind: \"lo; rm -rf /\"\nmetadata:\n  name: x\n")
	var errBuf bytes.Buffer
	d := &Dispatcher{Paths: p, Stderr: &errBuf}
	if err := d.Dispatch(t.Context(), "bad.dev", false); err == nil {
		t.Fatal("expected failure")
	}
	assertContains(t, errBuf.String(), "invalid cluster kind in")
	assertContains(t, errBuf.String(), "(not a bare driver name)")
}

// bats: "provision::dispatch --bootstrap skips driver::provision but runs
// driver::export + bootstrap::apply"
func TestDispatchBootstrapOnlyRunsExportAndBootstrap(t *testing.T) {
	t.Setenv("LOK8S_BOOTSTRAP_ONLY", "") // register restore; Dispatch mutates it
	log := []string{}
	d, _ := loDispatcher(t, fakeExportingDriver{&fakeDriver{log: &log}})
	// An existing kubeconfig so the --bootstrap guard passes.
	testutil.WriteFile(t, filepath.Join(d.Paths.Base, ".kubeconfig", "test-cluster.yaml"), "")
	d.Hooks.BootstrapApply = func(ctx context.Context, domain, yaml, kubeconfig, kind string) error {
		log = append(log, "bootstrap_applied:"+domain)
		if !strings.HasSuffix(kubeconfig, filepath.Join(".kubeconfig", "test-cluster.yaml")) {
			t.Errorf("bootstrap kubeconfig = %s", kubeconfig)
		}
		// The kind that the dispatch read (bash: provision::dispatch passes
		// it to bootstrap::apply).
		if kind != "lo" {
			t.Errorf("bootstrap kind = %q, want lo", kind)
		}
		return nil
	}
	if err := d.Dispatch(t.Context(), "test.lok8s.dev", true); err != nil {
		t.Fatal(err)
	}
	joined := strings.Join(log, ",")
	assertContains(t, joined, "export:test.lok8s.dev")
	assertContains(t, joined, "bootstrap_applied:test.lok8s.dev")
	refuteContains(t, joined, "provision:")
	if os.Getenv("LOK8S_BOOTSTRAP_ONLY") != "1" {
		t.Error("LOK8S_BOOTSTRAP_ONLY not exported as 1")
	}
}

// bats: "provision::dispatch --bootstrap fails when the cluster is not provisioned"
func TestDispatchBootstrapOnlyNeedsExistingCluster(t *testing.T) {
	log := []string{}
	d, errBuf := loDispatcher(t, &fakeDriver{log: &log})
	if err := d.Dispatch(t.Context(), "test.lok8s.dev", true); err == nil {
		t.Fatal("expected failure")
	}
	assertContains(t, errBuf.String(), "existing cluster")
	refuteContains(t, strings.Join(log, ","), "provision:")
}

// dryRunEnvCapturingDriver's Export records LOK8S_BOOTSTRAP_DRYRUN/
// LOK8S_BOOTSTRAP_ALLOW_GENERATORS at the instant it runs — the ONLY way
// to prove ordering (review round 2, item D), since a later read in the
// test body would see runTail's own defer having already restored them.
type dryRunEnvCapturingDriver struct {
	*fakeDriver
	seenDryRun, seenAllow *string
}

func (d dryRunEnvCapturingDriver) Export(ctx context.Context, domain string) error {
	*d.seenDryRun = os.Getenv("LOK8S_BOOTSTRAP_DRYRUN")
	*d.seenAllow = os.Getenv("LOK8S_BOOTSTRAP_ALLOW_GENERATORS")
	return nil
}

// Review round 2, item D: through the REAL dispatch path (runTail), not
// Engine.Apply alone — LOK8S_BOOTSTRAP_DRYRUN/ALLOW_GENERATORS must be
// live BEFORE driver::export runs, so Export's own writes (the Lo driver's
// .registries.json) are gated too, and restored once Dispatch returns.
func TestDispatchBootstrapDryRunSetsEnvBeforeExport(t *testing.T) {
	t.Setenv("LOK8S_BOOTSTRAP_ONLY", "")
	t.Setenv("LOK8S_BOOTSTRAP_DRYRUN", "")
	t.Setenv("LOK8S_BOOTSTRAP_ALLOW_GENERATORS", "")
	var seenDryRun, seenAllow string
	log := []string{}
	d, _ := loDispatcher(t, dryRunEnvCapturingDriver{&fakeDriver{log: &log}, &seenDryRun, &seenAllow})
	testutil.WriteFile(t, filepath.Join(d.Paths.Base, ".kubeconfig", "test-cluster.yaml"), "")
	d.BootstrapDryRun = true
	d.BootstrapAllowGenerators = true
	d.Hooks.BootstrapApply = func(ctx context.Context, domain, yaml, kubeconfig, _ string) error { return nil }
	if err := d.Dispatch(t.Context(), "test.lok8s.dev", true); err != nil {
		t.Fatal(err)
	}
	if seenDryRun != "1" {
		t.Errorf("LOK8S_BOOTSTRAP_DRYRUN during Export = %q, want 1", seenDryRun)
	}
	if seenAllow != "1" {
		t.Errorf("LOK8S_BOOTSTRAP_ALLOW_GENERATORS during Export = %q, want 1", seenAllow)
	}
	if os.Getenv("LOK8S_BOOTSTRAP_DRYRUN") != "" {
		t.Error("LOK8S_BOOTSTRAP_DRYRUN leaked past Dispatch")
	}
	if os.Getenv("LOK8S_BOOTSTRAP_ALLOW_GENERATORS") != "" {
		t.Error("LOK8S_BOOTSTRAP_ALLOW_GENERATORS leaked past Dispatch")
	}
}

// A non-dry-run Export must see NEITHER variable, even with
// BootstrapAllowGenerators left set from a prior flag parse (it has no
// effect without BootstrapDryRun).
func TestDispatchRealRunExportSeesNoDryRunEnv(t *testing.T) {
	t.Setenv("LOK8S_BOOTSTRAP_ONLY", "")
	t.Setenv("LOK8S_BOOTSTRAP_DRYRUN", "")
	t.Setenv("LOK8S_BOOTSTRAP_ALLOW_GENERATORS", "")
	var seenDryRun, seenAllow string
	log := []string{}
	d, _ := loDispatcher(t, dryRunEnvCapturingDriver{&fakeDriver{log: &log}, &seenDryRun, &seenAllow})
	d.BootstrapAllowGenerators = true
	if err := d.Dispatch(t.Context(), "test.lok8s.dev", false); err != nil {
		t.Fatal(err)
	}
	if seenDryRun != "" || seenAllow != "" {
		t.Errorf("a real run's Export saw DRYRUN=%q ALLOW=%q, want both empty", seenDryRun, seenAllow)
	}
}

// bats: "provision::dispatch invokes driver::post_provision when defined"
func TestDispatchInvokesPostProvision(t *testing.T) {
	log := []string{}
	d, _ := loDispatcher(t, fakePostProvisionDriver{&fakeDriver{log: &log}})
	if err := d.Dispatch(t.Context(), "test.lok8s.dev", false); err != nil {
		t.Fatal(err)
	}
	assertContains(t, strings.Join(log, ","), "post_provision:test.lok8s.dev")
}

// bats: "provision::dispatch triggers gitops bootstrap when configured"
func TestDispatchTriggersGitops(t *testing.T) {
	log := []string{}
	d, _ := loDispatcher(t, &fakeDriver{log: &log})
	testutil.WriteFile(t, filepath.Join(d.Paths.Clusters, "test.lok8s.dev", "cluster.lok8s.yaml"),
		loSpecYAML+"  gitops:\n    provider: flux\n")
	gitopsCalled := ""
	d.Hooks.GitopsBootstrap = func(ctx context.Context, domain, provider string) error {
		gitopsCalled = domain + ":" + provider
		return nil
	}
	if err := d.Dispatch(t.Context(), "test.lok8s.dev", false); err != nil {
		t.Fatal(err)
	}
	if gitopsCalled != "test.lok8s.dev:flux" {
		t.Fatalf("gitops hook got %q", gitopsCalled)
	}
}

// rc 100 (ErrFullLifecycle): remote CI handled everything — dispatch
// reports success and skips the whole tail.
func TestDispatchFullLifecycleSentinel(t *testing.T) {
	log := []string{}
	d, _ := loDispatcher(t, &fakeDriver{log: &log, provisionErr: driver.ErrFullLifecycle})
	tailRan := false
	d.Hooks.BootstrapApply = func(ctx context.Context, domain, yaml, kubeconfig, _ string) error {
		tailRan = true
		return nil
	}
	if err := d.Dispatch(t.Context(), "test.lok8s.dev", false); err != nil {
		t.Fatalf("rc 100 must map to success, got %v", err)
	}
	if tailRan {
		t.Fatal("post-provision tail must be skipped on ErrFullLifecycle")
	}
}

// ── DispatchDestroy / DispatchStatus ──────────────────────

// bats: "provision::dispatch_destroy calls driver::destroy"
func TestDispatchDestroyCallsDriver(t *testing.T) {
	log := []string{}
	d, _ := loDispatcher(t, &fakeDriver{log: &log})
	if err := d.DispatchDestroy(t.Context(), "test.lok8s.dev"); err != nil {
		t.Fatal(err)
	}
	if len(log) != 1 || log[0] != "destroy:test.lok8s.dev" {
		t.Fatalf("got %v", log)
	}
}

// bats: "provision::dispatch_destroy fails for deploy domains"
func TestDispatchDestroyRefusesDeployDomain(t *testing.T) {
	p := testPaths(t)
	testutil.WriteFile(t, filepath.Join(p.Clusters, "test.lok8s.dev", "deploy.lok8s.yaml"), deploySpecYAML)
	var errBuf bytes.Buffer
	d := &Dispatcher{Paths: p, Stderr: &errBuf}
	if err := d.DispatchDestroy(t.Context(), "test.lok8s.dev"); err == nil {
		t.Fatal("expected failure")
	}
	assertContains(t, errBuf.String(), "Cannot destroy a deployment domain. Destroy the cluster domain instead.")
}

// bats: "provision::dispatch_status calls driver::status"
func TestDispatchStatusCallsDriver(t *testing.T) {
	log := []string{}
	d, _ := loDispatcher(t, &fakeDriver{log: &log})
	var out bytes.Buffer
	d.Stdout = &out
	if err := d.DispatchStatus(t.Context(), "test.lok8s.dev"); err != nil {
		t.Fatal(err)
	}
	if out.String() != "Running\n" {
		t.Fatalf("stdout = %q", out.String())
	}
}

// bats: "provision::dispatch_status follows clusterRef for deploy domains"
func TestDispatchStatusFollowsClusterRef(t *testing.T) {
	log := []string{}
	d, _ := loDispatcher(t, &fakeDriver{log: &log})
	testutil.WriteFile(t, filepath.Join(d.Paths.Clusters, "staging.lok8s.dev", "deploy.lok8s.yaml"), deploySpecYAML)
	var out bytes.Buffer
	d.Stdout = &out
	if err := d.DispatchStatus(t.Context(), "staging.lok8s.dev"); err != nil {
		t.Fatal(err)
	}
	if out.String() != "Running\n" {
		t.Fatalf("stdout = %q", out.String())
	}
	assertContains(t, strings.Join(log, ","), "status:test.lok8s.dev")
}

// bats: "provision::dispatch_status fails for deploy domain without clusterRef"
func TestDispatchStatusDeployMissingClusterRef(t *testing.T) {
	p := testPaths(t)
	testutil.WriteFile(t, filepath.Join(p.Clusters, "orphan.lok8s.dev", "deploy.lok8s.yaml"),
		"apiVersion: cluster.lok8s.dev/v1beta1\nkind: Deploy\nmetadata:\n  name: orphan-apps\nspec: {}\n")
	var errBuf bytes.Buffer
	d := &Dispatcher{Paths: p, Stderr: &errBuf}
	if err := d.DispatchStatus(t.Context(), "orphan.lok8s.dev"); err == nil {
		t.Fatal("expected failure")
	}
	assertContains(t, errBuf.String(), "missing spec.clusterRef.domain")
}

// The one-document rule holds for provision, destroy and status
// (ResolveSpec): a spec file with a second document stops each before the
// driver, with one [error] line that names the lines to remove. Also for a
// deploy spec, and for the cluster spec that a deploy spec names. Bash twin:
// "provision::dispatch, dispatch_destroy and dispatch_status refuse a spec
// file with a second document" in tests/unit/provision_test.bats.
func TestDispatchRefusesASecondDocument(t *testing.T) {
	const want = " holds more than one YAML document. Remove line 8 (a '---' line after the spec).\n"
	for name, call := range map[string]func(*Dispatcher, string) error{
		"provision": func(d *Dispatcher, dom string) error { return d.Dispatch(t.Context(), dom, false) },
		"bootstrap": func(d *Dispatcher, dom string) error { return d.Dispatch(t.Context(), dom, true) },
		"destroy":   func(d *Dispatcher, dom string) error { return d.DispatchDestroy(t.Context(), dom) },
		"status":    func(d *Dispatcher, dom string) error { return d.DispatchStatus(t.Context(), dom) },
	} {
		t.Run(name+"/cluster spec", func(t *testing.T) {
			log := []string{}
			d, errBuf := loDispatcher(t, &fakeDriver{log: &log})
			spec := filepath.Join(d.Paths.Clusters, "test.lok8s.dev", "cluster.lok8s.yaml")
			testutil.WriteFile(t, spec, loSpecYAML+"---\n")
			if err := call(d, "test.lok8s.dev"); err == nil {
				t.Fatal("expected failure")
			}
			if len(log) != 0 {
				t.Errorf("the driver ran: %v", log)
			}
			if got := errBuf.String(); got != "[error] "+spec+want {
				t.Errorf("stderr = %q\nwant     %q", got, "[error] "+spec+want)
			}
		})
	}
	t.Run("status/the cluster spec that a deploy spec names", func(t *testing.T) {
		log := []string{}
		d, errBuf := loDispatcher(t, &fakeDriver{log: &log})
		spec := filepath.Join(d.Paths.Clusters, "test.lok8s.dev", "cluster.lok8s.yaml")
		testutil.WriteFile(t, spec, loSpecYAML+"---\n")
		testutil.WriteFile(t, filepath.Join(d.Paths.Clusters, "staging.lok8s.dev", "deploy.lok8s.yaml"), deploySpecYAML)
		if err := d.DispatchStatus(t.Context(), "staging.lok8s.dev"); err == nil {
			t.Fatal("expected failure")
		}
		if len(log) != 0 {
			t.Errorf("the driver ran: %v", log)
		}
		if got := errBuf.String(); got != "[error] "+spec+want {
			t.Errorf("stderr = %q\nwant     %q", got, "[error] "+spec+want)
		}
	})
	t.Run("status/deploy spec", func(t *testing.T) {
		log := []string{}
		d, errBuf := loDispatcher(t, &fakeDriver{log: &log})
		spec := filepath.Join(d.Paths.Clusters, "staging.lok8s.dev", "deploy.lok8s.yaml")
		testutil.WriteFile(t, spec, deploySpecYAML+"---\n")
		if err := d.DispatchStatus(t.Context(), "staging.lok8s.dev"); err == nil {
			t.Fatal("expected failure")
		}
		if len(log) != 0 {
			t.Errorf("the driver ran: %v", log)
		}
		if got := errBuf.String(); got != "[error] "+spec+want {
			t.Errorf("stderr = %q\nwant     %q", got, "[error] "+spec+want)
		}
	})
}

// ── LoadProviderCreds ─────────────────────────────────────

// The provider is loaded and validated BEFORE the driver is built, so the
// driver's Deps carry it from construction on (the seams bound at
// construction, bridge.KubeoneAppendInventory and the kubehz fingerprint
// reader, see it). Same on the destroy path in remote mode.
func TestDispatchLoadsProviderBeforeDriverConstruction(t *testing.T) {
	p := testPaths(t)
	testutil.WriteFile(t, filepath.Join(p.Clusters, "cloud.dev", "cluster.lok8s.yaml"), `kind: KubeOne
metadata:
  name: cloud
spec:
  provider:
    name: hetzner
    config:
      location: fsn1
`)
	log := []string{}
	var seen []string
	loader := &fakeLoader{}
	d := &Dispatcher{
		Paths: p, Stderr: &bytes.Buffer{}, Stdout: &bytes.Buffer{},
		Force:     true,
		Remote:    true,
		Providers: loader,
		Drivers: func(name string) (driver.Factory, bool) {
			return func(deps *driver.Deps) (driver.Driver, error) {
				got := "none"
				if deps.Provider != nil {
					got = deps.ProviderName + ":" + filepath.Base(deps.ProviderConfigFile)
				}
				seen = append(seen, got)
				return &fakeDriver{log: &log}, nil
			}, true
		},
	}
	if err := d.Dispatch(t.Context(), "cloud.dev", false); err != nil {
		t.Fatal(err)
	}
	if err := d.DispatchDestroy(t.Context(), "cloud.dev"); err != nil {
		t.Fatal(err)
	}
	if len(seen) != 2 || !strings.HasPrefix(seen[0], "hetzner:lok8s-provider-config.") || !strings.HasPrefix(seen[1], "hetzner:lok8s-provider-config.") {
		t.Errorf("the driver was built without the provider: %v (loaded %v)", seen, loader.loaded)
	}
	if fmt.Sprint(log) != "[provision:cloud.dev destroy:cloud.dev]" {
		t.Errorf("driver calls = %v", log)
	}
}

// A bootstrap dry run is read-only: no gate, no registration, no inventory,
// no gitops — only the export and the bootstrap hook run.
func TestDispatchBootstrapDryRunSkipsGateAndWriters(t *testing.T) {
	t.Setenv("LOK8S_BOOTSTRAP_ONLY", "")
	log := []string{}
	d, errBuf := loDispatcher(t, fakeExportingDriver{&fakeDriver{log: &log}})
	// A cloud kind so the gate would refuse without --force.
	testutil.WriteFile(t, filepath.Join(d.Paths.Clusters, "test.lok8s.dev", "cluster.lok8s.yaml"),
		"kind: KubeOne\nmetadata:\n  name: test-cluster\nspec:\n  kubernetes:\n    version: \"1.31.0\"\n  gitops:\n    provider: flux\n")
	d.Drivers = func(name string) (driver.Factory, bool) {
		if name != "kubeone" {
			return nil, false
		}
		return func(deps *driver.Deps) (driver.Driver, error) {
			return fakeExportingDriver{&fakeDriver{log: &log}}, nil
		}, true
	}
	d.Interactive = func() bool { return false }
	d.BootstrapDryRun = true
	testutil.WriteFile(t, filepath.Join(d.Paths.Base, ".kubeconfig", "test-cluster.yaml"), "")
	d.Hooks.KubehzRegister = func(ctx context.Context, domain, yaml string) error {
		log = append(log, "registered")
		return nil
	}
	d.Hooks.BootstrapApply = func(ctx context.Context, domain, yaml, kubeconfig, _ string) error {
		log = append(log, "bootstrap_applied:"+domain)
		return nil
	}
	d.Hooks.InventoryPublish = func(ctx context.Context, domain, yaml, kubeconfig string) {
		log = append(log, "inventory")
	}
	d.Hooks.GitopsBootstrap = func(ctx context.Context, domain, provider string) error {
		log = append(log, "gitops")
		return nil
	}
	if err := d.Dispatch(t.Context(), "test.lok8s.dev", true); err != nil {
		t.Fatalf("Dispatch: %v\n%s", err, errBuf.String())
	}
	if joined := strings.Join(log, ","); joined != "export:test.lok8s.dev,bootstrap_applied:test.lok8s.dev" {
		t.Errorf("log = %s", joined)
	}
	refuteContains(t, errBuf.String(), "real infrastructure")
	// Without --bootstrap the field is inert: the gate still asks.
	d.BootstrapDryRun = true
	log = nil
	if err := d.Dispatch(t.Context(), "test.lok8s.dev", false); !errors.Is(err, driver.ErrDeclined) {
		t.Errorf("a full provision with the dry-run field set must still be gated, got %v", err)
	}
}

// The Preflight hook (the check of the bootstrap that needs no cluster)
// runs after the driver-existence check, and before the gate and the
// driver: its error stops the dispatch before either. Bash twin:
// "provision::dispatch runs bootstrap::preflight before the gate".
func TestDispatchRunsThePreflightBeforeTheGateAndTheDriver(t *testing.T) {
	log := []string{}
	d, errBuf := loDispatcher(t, &fakeDriver{log: &log})
	d.Hooks.Preflight = func(ctx context.Context, domain, yaml, kind string) error {
		log = append(log, "preflight:"+domain)
		if !strings.HasSuffix(yaml, filepath.Join("test.lok8s.dev", "cluster.lok8s.yaml")) {
			t.Errorf("preflight spec = %s", yaml)
		}
		if kind != "lo" {
			t.Errorf("preflight kind = %q, want lo", kind)
		}
		return nil
	}
	if err := d.Dispatch(t.Context(), "test.lok8s.dev", false); err != nil {
		t.Fatal(err)
	}
	if joined := strings.Join(log, ","); joined != "preflight:test.lok8s.dev,provision:test.lok8s.dev" {
		t.Errorf("log = %s", joined)
	}

	// A cloud kind, so that the gate would refuse: the error of the
	// Preflight comes first, and nothing else runs.
	testutil.WriteFile(t, filepath.Join(d.Paths.Clusters, "test.lok8s.dev", "cluster.lok8s.yaml"),
		"kind: KubeOne\nmetadata:\n  name: test-cluster\nspec:\n  kubernetes:\n    version: \"1.31.0\"\n")
	d.Drivers = func(name string) (driver.Factory, bool) {
		if name != "kubeone" {
			return nil, false
		}
		return func(deps *driver.Deps) (driver.Driver, error) {
			log = append(log, "driver made")
			return &fakeDriver{log: &log}, nil
		}, true
	}
	d.Interactive = func() bool { return false }
	refused := errors.New("refused")
	for _, bootstrapOnly := range []bool{false, true} {
		log = nil
		d.Hooks.Preflight = func(ctx context.Context, domain, yaml, kind string) error {
			log = append(log, "preflight:"+kind)
			return refused
		}
		if err := d.Dispatch(t.Context(), "test.lok8s.dev", bootstrapOnly); !errors.Is(err, refused) {
			t.Errorf("bootstrapOnly=%v: err = %v, want the error of the Preflight", bootstrapOnly, err)
		}
		// The Preflight gets the kind of this spec, as the dispatch read it.
		if joined := strings.Join(log, ","); joined != "preflight:kubeone" {
			t.Errorf("bootstrapOnly=%v: log = %s, want the Preflight only", bootstrapOnly, joined)
		}
	}
	refuteContains(t, errBuf.String(), "real infrastructure")

	// An unknown kind stops before the Preflight.
	log = nil
	d.Drivers = func(string) (driver.Factory, bool) { return nil, false }
	if err := d.Dispatch(t.Context(), "test.lok8s.dev", false); err == nil || len(log) != 0 {
		t.Errorf("unknown kind: err = %v, log = %v, want an error and no Preflight", err, log)
	}
}
