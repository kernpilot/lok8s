// Package kubeone is the Go port of the KubeOne driver
// (.lok8s/drivers/kubeone/{main,config}): standalone production clusters
// via the kubeone CLI, which stays an exec (the binary owns the node walk).
// Infrastructure is provisioned by the provider contract; KubeOne installs
// Kubernetes on the provisioned nodes.
//
// Work directory: clusters/<domain>/.kubeone/ (kubeone.yaml; a legacy
// output.json, the host list of an older lok8s, stops each kubeone call:
// its hosts have no pinned host key).
//
// The hosted-kubehz branches (kubehz::provision_hosted /
// kubehz::destroy_hosted), the manifest inventory append
// (_append_inventory) and the pre-apply steps (_clean_reinstalled_workers,
// _name_robot_workers, render_addons) are injectable Hooks — nil means
// "not wired yet", exactly like the dispatch tail hooks.
package kubeone

import (
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strings"

	"github.com/kernpilot/lok8s/internal/credentials"
	"github.com/kernpilot/lok8s/internal/driver"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/fsutil"
	"github.com/kernpilot/lok8s/internal/interrupt"
	"github.com/kernpilot/lok8s/internal/ui"
)

// Name is the driver's registry name (spec `kind: KubeOne`).
const Name = "kubeone"

func init() {
	driver.Register(Name, func(deps *driver.Deps) (driver.Driver, error) {
		return New(deps), nil
	})
}

// Hooks are the driver's injectable seams. nil = "not wired yet".
type Hooks struct {
	// ReadKubehzConfig is kubehz::read_config: reads spec.kubehz and
	// returns the hosting mode ("hosted", "self-hosted", ""). nil = the
	// kubehz lib is not wired → the hosted branch never fires.
	ReadKubehzConfig func(clusterYAML string) (hosting string, err error)
	// ProvisionHosted is kubehz::provision_hosted (delegate to the kubehz
	// API). Required once ReadKubehzConfig reports "hosted".
	ProvisionHosted func(ctx context.Context, domain, clusterYAML string) error
	// DestroyHosted is kubehz::destroy_hosted — same rules. Without it a
	// HOSTED cluster must never get the self-hosted teardown (the wrong
	// destroy entirely), so a hosted hosting mode with a nil hook errors.
	DestroyHosted func(ctx context.Context, domain, clusterYAML string) error
	// AppendInventory is _append_inventory: appends apiEndpoint +
	// controlPlane.hosts + staticWorkers.hosts to the rendered
	// kubeone.yaml from the provider's descriptor-anchored inventory
	// (2026-07-10 incident: hosts anchor to server[].name, never label
	// discovery). Ports with the hetzner provider in a later task.
	AppendInventory func(ctx context.Context, configFile, manifest string) error
	// PrepareApply covers the bash pre-apply steps run inside
	// kubeone::apply: _clean_reinstalled_workers, _name_robot_workers and
	// render_addons. Each one that fails stops the apply.
	PrepareApply func(ctx context.Context, workDir, clusterYAML string) error
}

// Driver is the KubeOne driver. Implements driver.Driver and
// driver.Exporter.
type Driver struct {
	deps  *driver.Deps
	Hooks Hooks
}

// New builds the driver over its dispatch-provided dependencies.
func New(deps *driver.Deps) *Driver { return &Driver{deps: deps} }

func (d *Driver) stderr() io.Writer {
	if d.deps.Stderr != nil {
		return d.deps.Stderr
	}
	return os.Stderr
}

func (d *Driver) clusterYAML(domain string) string {
	return filepath.Join(d.deps.Paths.Clusters, domain, "cluster.lok8s.yaml")
}

func (d *Driver) workDir(domain string) string {
	return filepath.Join(d.deps.Paths.Clusters, domain, ".kubeone")
}

// hosted evaluates the kubehz hosting branch (bash: kubehz::read_config →
// LOK8S_KUBEHZ_HOSTING == "hosted"; the read is `|| return 1` guarded).
func (d *Driver) hosted(clusterYAML string) (bool, error) {
	if d.Hooks.ReadKubehzConfig == nil {
		return false, nil
	}
	hosting, err := d.Hooks.ReadKubehzConfig(clusterYAML)
	if err != nil {
		return false, err
	}
	return hosting == "hosted", nil
}

// Provision provisions a KubeOne cluster (bash: driver::provision).
func (d *Driver) Provision(ctx context.Context, domain string) error {
	cy := d.clusterYAML(domain)

	// Hosted path: delegate to the kubehz API.
	hosted, err := d.hosted(cy)
	if err != nil {
		return err
	}
	if hosted {
		if d.Hooks.ProvisionHosted == nil {
			return errors.New("kubeone: hosted provisioning is not wired (Hooks.ProvisionHosted)")
		}
		return d.Hooks.ProvisionHosted(ctx, domain, cy)
	}

	workDir := d.workDir(domain)
	if err := os.MkdirAll(workDir, 0o755); err != nil {
		return err
	}

	// 1. The provider is loaded + validated by the dispatch.
	if d.deps.Provider == nil {
		ui.ErrorTo(d.stderr(), "KubeOne driver requires spec.provider (no provider loaded)")
		return ui.Handled(errors.New("kubeone: no provider loaded"))
	}

	// 1b. Check spec.auditLog and its policy file BEFORE the infrastructure
	// step: a typo must not wait for a full server reconcile. The merge in
	// GenerateConfig checks it again.
	if _, err := d.readAuditLog(cy); err != nil {
		return err
	}
	// 1c. Check spec.controlPlane.apiServer.flags BEFORE the infrastructure
	// step too. The merge in GenerateConfig checks it again.
	if _, err := d.readAPIServerFlags(cy); err != nil {
		return err
	}

	// 1d. Check the Robot credentials BEFORE the infrastructure step too: a
	// control character in HROBOT_USER or HROBOT_PASSWORD stops the apply,
	// and it must not do so after the servers exist. Apply checks them
	// again for a direct caller. The bash twin checks only inside
	// kubeone::apply, after the servers exist.
	if err := credentials.NoControl(os.Getenv, d.stderr(), "HROBOT_USER", "HROBOT_PASSWORD"); err != nil {
		return err
	}

	// 2. Provision infrastructure via the provider contract. Guarded:
	// without it a failed INFRASTRUCTURE reconcile would fall through to
	// the manifest render and `kubeone apply` against hosts that were
	// never created (issue #91's family).
	if err := d.deps.Provider.Provision(ctx, d.deps.ProviderConfigFile, workDir); err != nil {
		return err
	}

	// 3-4. The manifest with its host inventory (buildManifest): generated
	// and inventoried in a staging file, then put in place of kubeone.yaml.
	if err := d.buildManifest(ctx, cy, workDir); err != nil {
		return err
	}

	// 5. Run kubeone apply. Guarded — and this is the one that actually
	// bit: the kubeconfig check below decided the function's exit status,
	// and on a worker re-join the file already existed, so a failed apply
	// was masked by a stale kubeconfig (issue #91).
	if err := d.Apply(ctx, workDir, cy); err != nil {
		return err
	}

	// 6. Copy the kubeconfig to the standard location, named by
	// metadata.name (framework convention — bootstrap reads it).
	clusterName := metadataName(cy)
	src := KubeconfigPath(workDir, clusterName)
	if !fsutil.FileExists(src) {
		ui.ErrorTo(d.stderr(), "Kubeconfig not found at %s after kubeone apply", src)
		return ui.Handled(fmt.Errorf("kubeone: kubeconfig not found at %s", src))
	}
	dstDir := filepath.Join(d.deps.Paths.Base, ".kubeconfig")
	if err := os.MkdirAll(dstDir, 0o755); err != nil {
		return err
	}
	dst := filepath.Join(dstDir, clusterName+".yaml")
	raw, err := os.ReadFile(src)
	if err != nil {
		return err
	}
	if err := os.WriteFile(dst, raw, 0o600); err != nil {
		return err
	}
	// chmod even when the file pre-existed with looser bits (bash: cp then
	// chmod 600).
	return os.Chmod(dst, 0o600)
}

const (
	// stagingPrefix starts the name of the staging file of a build, in the
	// work dir: kubeone.staging.<random> (os.CreateTemp; bash: mktemp).
	stagingPrefix = "kubeone.staging."
	// ManifestLockFile is the lock of the build of kubeone.yaml, in the
	// work dir (bash: kubeone::_build_manifest takes the same flock).
	ManifestLockFile = ".manifest.lock"
)

// buildManifest generates the manifest (generateConfig) and appends the
// host inventory to it (Hooks.AppendInventory: apiEndpoint,
// controlPlane.hosts, staticWorkers.hosts, each host with its pin), in a
// staging file of this run beside it, <workDir>/kubeone.staging.<random>
// (mode 0600; bash: kubeone::_build_manifest). Manifest fields are
// versioned and strictly validated by kubeone, unlike the legacy tfjson
// envelope, whose schema drifted under us. Only when both steps pass does
// the staging file replace kubeone.yaml, and only then does the legacy
// host list (output.json) go. So a run that stops (a host with no pin: the
// first provision after the pins came) keeps kubeone.yaml and output.json
// as they were, with the inventory of the cluster.
//
// The run holds the lock of the build (ManifestLockFile, lockFile) from the
// render to the publish, so two provisions of one domain never build at
// the same time, and a run publishes only its own staging file. Under the
// lock, a run first removes the staging files of earlier runs (each is
// left by a run that stopped), so only the staging file of the last run
// that stopped stays: the manifest that lo rendered, without its inventory
// (in the git-ignored work dir, as kubeone.yaml; it can hold registry
// credentials). A render that fails leaves no staging file.
func (d *Driver) buildManifest(ctx context.Context, clusterYAML, workDir string) error {
	manifest := filepath.Join(workDir, "kubeone.yaml")
	release, err := lockFile(ctx, filepath.Join(workDir, ManifestLockFile), manifest)
	if err != nil {
		ui.ErrorTo(d.stderr(), "kubeone: %v. lo changed nothing.", err)
		return ui.Handled(fmt.Errorf("kubeone: the lock of %s: %w", manifest, err))
	}
	defer release()
	entries, err := os.ReadDir(workDir)
	if err != nil {
		ui.ErrorTo(d.stderr(), "kubeone: cannot read %s: %v. lo changed nothing.", workDir, err)
		return ui.Handled(fmt.Errorf("kubeone: cannot read %s: %w", workDir, err))
	}
	for _, e := range entries {
		if !strings.HasPrefix(e.Name(), stagingPrefix) {
			continue
		}
		old := filepath.Join(workDir, e.Name())
		if err := os.Remove(old); err != nil {
			ui.ErrorTo(d.stderr(), "kubeone: cannot remove %s, the staging file of an earlier run. Remove it, then run lo provision again. lo changed nothing.", old)
			return ui.Handled(fmt.Errorf("kubeone: cannot remove %s: %w", old, err))
		}
	}
	f, err := os.CreateTemp(workDir, stagingPrefix+"*")
	if err != nil {
		ui.ErrorTo(d.stderr(), "kubeone: cannot make a staging file in %s. Check the free disk space and the permissions of %s, then run lo provision again. lo changed nothing.", workDir, workDir)
		return ui.Handled(fmt.Errorf("kubeone: cannot make a staging file: %w", err))
	}
	staging := f.Name()
	_ = f.Close()
	if err := d.generateConfig(ctx, clusterYAML, d.deps.ProviderName, workDir, filepath.Base(staging)); err != nil {
		_ = os.Remove(staging)
		return err
	}
	if d.Hooks.AppendInventory != nil {
		if err := d.Hooks.AppendInventory(ctx, d.deps.ProviderConfigFile, staging); err != nil {
			ui.ErrorTo(d.stderr(), "kubeone: lo provision stopped before it changed %s: the manifest and the host list of the cluster stay as they were. The manifest of this run, without its inventory, is %s.", manifest, staging)
			return ui.Handled(fmt.Errorf("kubeone: inventory: %w", err))
		}
	}
	if fi, err := os.Stat(manifest); (err == nil && fi.IsDir()) || os.Rename(staging, manifest) != nil {
		ui.ErrorTo(d.stderr(), "cannot replace %s. Check the permissions of %s, then run lo provision again.", manifest, workDir)
		return ui.Handled(fmt.Errorf("kubeone: cannot replace %s", manifest))
	}
	// The legacy host list goes now; a removal that fails (other than a
	// file that is not there) stops the run before the pre-apply steps
	// (bash: the same message).
	if err := os.Remove(filepath.Join(workDir, "output.json")); err != nil && !errors.Is(err, fs.ErrNotExist) {
		ui.ErrorTo(d.stderr(), "kubeone: cannot remove the legacy host list %s, so lo runs no kubeone apply. Remove it, then run lo provision again.", filepath.Join(workDir, "output.json"))
		return ui.Handled(fmt.Errorf("kubeone: cannot remove output.json: %w", err))
	}
	return nil
}

// Export is driver::export: the spec-derived env consumed by spec.bootstrap
// addons (LOK8S_SPEC_*). Reuses ExtractVars (pure spec→env; the extra
// kubeone-config vars it also sets are harmless). Idempotent — the dispatch
// calls it on BOTH the full provision and the --bootstrap path. ExtractVars
// does not read the provider (only GenerateConfig does), so a spec with no
// provider section, such as a hosted spec, exports its variables.
func (d *Driver) Export(ctx context.Context, domain string) error {
	return d.ExtractVars(ctx, d.clusterYAML(domain))
}

// Destroy tears down a KubeOne cluster (bash: driver::destroy).
func (d *Driver) Destroy(ctx context.Context, domain string) error {
	cy := d.clusterYAML(domain)

	// Hosted path: delegate to the kubehz API. Without the hosting read a
	// HOSTED cluster would get the self-hosted teardown — the wrong destroy
	// entirely.
	hosted, err := d.hosted(cy)
	if err != nil {
		return err
	}
	if hosted {
		if d.Hooks.DestroyHosted == nil {
			return errors.New("kubeone: hosted destroy is not wired (Hooks.DestroyHosted)")
		}
		return d.Hooks.DestroyHosted(ctx, domain, cy)
	}

	workDir := d.workDir(domain)

	// 0. Check the Robot credentials before any step. Reset refuses a
	// control character in them, and a failed reset only warns: the
	// provider destroy would then delete the cloud servers, and the
	// bare-metal workers would keep their Kubernetes install with no
	// control plane left to reset them. So a refusal here resets nothing,
	// destroys nothing and keeps the kubeconfig. The bash twin has no
	// check in driver::destroy.
	if err := credentials.NoControl(os.Getenv, d.stderr(), "HROBOT_USER", "HROBOT_PASSWORD"); err != nil {
		return err
	}

	// 1. Reset Kubernetes (kubeone reset). Fail-soft: warn and continue
	// with the infrastructure destroy.
	if fsutil.FileExists(filepath.Join(workDir, "kubeone.yaml")) {
		if err := d.Reset(ctx, workDir); err != nil {
			ui.WarnTo(d.stderr(), "kubeone reset failed — continuing with infrastructure destroy")
		}
	}

	// 2. Destroy infrastructure via the provider contract. A failed
	// INFRASTRUCTURE destroy RETURNS HERE, keeping the kubeconfig: falling
	// through to the cleanup below once returned SUCCESS while the servers
	// stayed up and billing, AND deleted the one handle left to reach them.
	if d.deps.Provider != nil {
		if err := d.deps.Provider.Destroy(ctx, d.deps.ProviderConfigFile, workDir); err != nil {
			return err
		}
	} else {
		ui.WarnTo(d.stderr(), "no provider loaded — cannot destroy infrastructure")
	}

	// 3. Clean up the kubeconfig (named by metadata.name).
	_ = os.Remove(filepath.Join(d.deps.Paths.Base, ".kubeconfig", metadataName(cy)+".yaml"))
	return nil
}

// Status reports the cluster status word (bash: driver::status →
// kubeone::status).
func (d *Driver) Status(ctx context.Context, domain string) (string, error) {
	workDir := d.workDir(domain)

	if !fsutil.FileExists(filepath.Join(workDir, "kubeone.yaml")) {
		// No kubeone config — check via the provider when available.
		if sp, ok := d.deps.Provider.(driver.ProviderStatuser); ok {
			return sp.ProviderStatus(ctx, d.deps.ProviderConfigFile)
		}
		return "NotProvisioned", nil
	}
	return d.kubeoneStatus(ctx, workDir)
}

// Kubeconfig returns the standard kubeconfig path (bash:
// driver::kubeconfig).
func (d *Driver) Kubeconfig(ctx context.Context, domain string) (string, error) {
	return filepath.Join(d.deps.Paths.Base, ".kubeconfig", metadataName(d.clusterYAML(domain))+".yaml"), nil
}

// ── kubeone CLI operations ─────────────────────────────────

// Apply runs kubeone apply (bash: kubeone::apply). The process runs WITH
// ITS CWD SET INTO the work dir — kubeone writes <cluster>-kubeconfig into
// the CWD (no output flag) — using a RELATIVE --manifest (the manifest
// copy of stageRun, beside kubeone.yaml, with the pin of each host) and
// --auto-approve. Hetzner Robot credentials ride along in the environment
// for the CCM.
func (d *Driver) Apply(ctx context.Context, workDir, clusterYAML string) error {
	if !fsutil.FileExists(filepath.Join(workDir, "kubeone.yaml")) {
		ui.ErrorTo(d.stderr(), "kubeone.yaml not found in %s", workDir)
		return ui.Handled(fmt.Errorf("kubeone: kubeone.yaml not found in %s", workDir))
	}
	// The Robot credentials go to the pre-apply steps (the bridge child that
	// names the Robot servers and renders the CCM Secret) and to kubeone
	// (robotEnv). A control character in either is refused first, with the
	// two lines of http::credential_ok and no child. The bash twin checks in
	// kubeone::_name_robot_workers, after the stale-worker cleanup and only
	// when both are set; here each set value is checked, before every step,
	// because robotEnv passes each one on alone.
	if err := credentials.NoControl(os.Getenv, d.stderr(), "HROBOT_USER", "HROBOT_PASSWORD"); err != nil {
		return err
	}

	// Pre-apply steps (stale-worker cleanup, Robot naming, addon render) —
	// injectable, ports with the addon engine.
	if d.Hooks.PrepareApply != nil {
		if err := d.Hooks.PrepareApply(ctx, workDir, clusterYAML); err != nil {
			return err
		}
	}
	// KubeOne reads the manifest and the addons from a private copy of the
	// bytes that lo read and checked, not from the shared files. The copy
	// can hold the CCM token: the deferred cleanup removes it when the run
	// ends, on the first SIGINT or SIGTERM too (cli.WatchInterrupt cancels
	// ctx, so kubeone stops and Apply returns). A SIGHUP, which
	// WatchInterrupt does not catch, Apply catches while the copy exists
	// (interrupt.CatchHangup): it cancels the command context, so kubeone
	// stops, Apply removes the copy and returns, and each caller returns
	// and runs its cleanup (the temporary provider config of lo
	// provision). main then ends lo with the SIGHUP (interrupt.Exit). A
	// SIGKILL, or a second signal, can leave the copy.
	ctx, stopHangup := interrupt.CatchHangup(ctx)
	// Apply ignores the bool of stop on purpose: after a SIGHUP, main ends
	// lo with 129, and the bash implementation ends after its EXIT trap.
	defer stopHangup()
	manifest, cleanup, err := stageRun(d.stderr(), workDir, "apply", true)
	if err != nil {
		return err
	}
	defer cleanup()
	args := []string{"apply", "--manifest", manifest, "--auto-approve"}

	ui.DebugTo(d.stderr(), "Running (in %s): kubeone %s", workDir, strings.Join(args, " "))
	return d.deps.Runner.Run(ctx, execx.Cmd{
		Name: "kubeone",
		Args: args,
		Dir:  workDir,
		Env:  robotEnv(),
	})
}

// Reset runs kubeone reset (bash: kubeone::reset) on a private copy of the
// manifest with the pin of each host (stageRun, no addons), by its
// absolute path, with no CWD change (reset writes nothing the work dir
// needs to catch). The copy is removed when Reset returns, after a SIGHUP
// too (interrupt.CatchHangup, as in Apply).
func (d *Driver) Reset(ctx context.Context, workDir string) error {
	manifest := filepath.Join(workDir, "kubeone.yaml")
	if !fsutil.FileExists(manifest) {
		ui.ErrorTo(d.stderr(), "kubeone.yaml not found in %s", workDir)
		return ui.Handled(fmt.Errorf("kubeone: kubeone.yaml not found in %s", workDir))
	}
	// kubeone reset gets the Robot credentials too (robotEnv): the same
	// check as in Apply, for a direct caller. The bash kubeone::reset has
	// none. Destroy checks them before it calls Reset.
	if err := credentials.NoControl(os.Getenv, d.stderr(), "HROBOT_USER", "HROBOT_PASSWORD"); err != nil {
		return err
	}
	ctx, stopHangup := interrupt.CatchHangup(ctx)
	defer stopHangup()
	copyName, cleanup, err := stageRun(d.stderr(), workDir, "reset", false)
	if err != nil {
		return err
	}
	defer cleanup()
	args := []string{"reset", "--manifest", filepath.Join(workDir, copyName), "--auto-approve"}
	ui.DebugTo(d.stderr(), "Running: kubeone %s", strings.Join(args, " "))
	return d.deps.Runner.Run(ctx, execx.Cmd{Name: "kubeone", Args: args, Env: robotEnv()})
}

// kubeoneStatus parses `kubeone status` output into a single word (bash:
// kubeone::status): Healthy | Degraded | NotFound | Unknown. NEGATIVE
// patterns are tested FIRST — "not healthy" contains "healthy", so testing
// "healthy" first reported a degraded cluster as Healthy. kubeone reads a
// private copy of the manifest with the pin of each host (stageRun, no
// addons); a manifest that lo cannot pin gives no word, and the error.
func (d *Driver) kubeoneStatus(ctx context.Context, workDir string) (string, error) {
	ctx, stopHangup := interrupt.CatchHangup(ctx)
	defer stopHangup()
	copyName, cleanup, err := stageRun(d.stderr(), workDir, "status", false)
	if err != nil {
		return "", err
	}
	defer cleanup()
	args := []string{"status", "--manifest", filepath.Join(workDir, copyName)}
	var buf strings.Builder
	err = d.deps.Runner.Run(ctx, execx.Cmd{Name: "kubeone", Args: args, Stdout: &buf, Stderr: &buf})
	out := strings.ToLower(buf.String())
	if err == nil {
		switch {
		case containsAny(out, "degraded", "not healthy", "unhealthy"):
			return "Degraded", nil
		case strings.Contains(out, "healthy"):
			return "Healthy", nil
		default:
			return "Unknown", nil
		}
	}
	if containsAny(out, "no such file", "not found", "connection refused") {
		return "NotFound", nil
	}
	return "Unknown", nil
}

// KubeconfigPath is where kubeone apply writes the kubeconfig (bash:
// kubeone::kubeconfig_path): <work_dir>/<cluster_name>-kubeconfig.
func KubeconfigPath(workDir, clusterName string) string {
	return filepath.Join(workDir, clusterName+"-kubeconfig")
}

// robotEnv mirrors the env exports of the bash apply subshell: the Hetzner
// Robot credentials ride along under every alias the CCM tooling reads.
// Apply and Reset refuse a value with a control character before they call
// it (credentials.NoControl).
func robotEnv() []string {
	var env []string
	if u := os.Getenv("HROBOT_USER"); u != "" {
		env = append(env, "ROBOT_USER="+u, "HETZNER_ROBOT_USER="+u)
	}
	if p := os.Getenv("HROBOT_PASSWORD"); p != "" {
		env = append(env, "ROBOT_PASSWORD="+p, "HETZNER_ROBOT_PASSWORD="+p)
	}
	return env
}

func containsAny(s string, subs ...string) bool {
	for _, sub := range subs {
		if strings.Contains(s, sub) {
			return true
		}
	}
	return false
}
