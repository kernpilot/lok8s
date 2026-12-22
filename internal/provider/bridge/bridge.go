// Package bridge runs the BASH infrastructure providers
// (providers/<name>/main in the bash tree) as children of the Go dispatch.
//
// Why a bridge and not a port: the only provider today is hetzner — ~1650
// lines of argsh driving the hcloud CLI, the Robot REST API (curl) and a
// cloud-init generator with its own template tree. That is a task of its
// own; until it lands, the Go provision.Dispatcher needs SOME
// provision.ProviderLoader or every cloud domain fails with "provider not
// found". So each provider contract call becomes a `bash -c` child over
// the ORIGINAL libs — the precedent is internal/recover/bridge.go (and `lo
// doctor`'s provider section). Every child goes through execx.Runner, so
// the dispatch stays hermetic under a fake.
//
// The bash tree the children source is resolved once per Loader through
// assets.BashTree: the project's checkout or ejected tree when it has one,
// else the copy embedded in the binary, extracted into the versioned
// cache. No checkout is required.
//
// The provider is loaded ONCE per call (a fresh bash has no memory): the
// state a provider needs lives at the cloud (hcloud labels) or on disk
// (<work_dir>/hetzner.dump.json), never in shell variables, which is what
// makes per-call loading correct. PROVIDER_CONFIG_FILE / PROVIDER_NAME ride
// the inherited environment (the dispatch exports them, like bash did) and
// are ALSO passed positionally, so a provider that reads either works.
//
// The kubeone driver's inventory + pre-apply seams (kubeone.Hooks
// {AppendInventory, PrepareApply}) are hetzner-inventory bound — the bash
// functions call provider::output and the Robot naming helpers — so they
// ride this bridge too (KubeoneAppendInventory / KubeonePrepareApply). A Go
// hetzner port replaces all of it in one place.
package bridge

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"

	"github.com/kernpilot/lok8s/internal/assets"
	"github.com/kernpilot/lok8s/internal/config"
	"github.com/kernpilot/lok8s/internal/driver"
	"github.com/kernpilot/lok8s/internal/execx"
)

// nameRe is the provider-name allowlist (bash: provider::read_name) — the
// name lands in a path the child sources.
var nameRe = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9_-]*$`)

// Loader implements provision.ProviderLoader over the bash providers.
type Loader struct {
	Paths  *config.Paths
	Runner execx.Runner
	// Stdout/Stderr are where a provider's streamed output (provision,
	// destroy, validate) lands; nil = the process streams.
	Stdout io.Writer
	Stderr io.Writer

	// TrustHostKeys and AcceptNewHostKeys are --trust-host-key (checked
	// <name>=SHA256:<fingerprint> values) and --accept-new-host-keys of lo
	// provision. KubeoneAppendInventory hands both to the bash inventory
	// (driver.TrustHostKeysEnv, driver.AcceptNewHostKeysEnv) in every call,
	// empty and "0" without the flags.
	TrustHostKeys     []string
	AcceptNewHostKeys bool

	treeOnce sync.Once
	treeDir  string
	treeErr  error
}

// tree resolves the bash tree once (assets.BashTree) and memoizes it.
func (l *Loader) tree() (string, error) {
	l.treeOnce.Do(func() {
		t, err := assets.BashTree(l.Paths)
		l.treeDir, l.treeErr = t.Dir, err
	})
	return l.treeDir, l.treeErr
}

func (l *Loader) out() io.Writer {
	if l.Stdout != nil {
		return l.Stdout
	}
	return os.Stdout
}

func (l *Loader) errOut() io.Writer {
	if l.Stderr != nil {
		return l.Stderr
	}
	return os.Stderr
}

func (l *Loader) runner() execx.Runner {
	if l.Runner != nil {
		return l.Runner
	}
	return execx.NewRunner(l.Paths)
}

// PathEnv is .bin, then the bash tree, then PATH (cli.shimEnv's PATH).
func PathEnv(p *config.Paths, tree string) string {
	return execx.PrependPATH(p.Bin, tree)
}

// Env is the environment the argsh entrypoint would have derived: the
// prepared PATH plus every PATH_* the libs read. tree is the bash tree
// (assets.BashTree): PATH_LOK8S and PATH_SCRIPTS point there, the project
// paths stay the project's.
func Env(p *config.Paths, tree string) []string {
	secretsVal := p.SecretsEnv
	if secretsVal == "" {
		secretsVal = filepath.Join(p.Base, ".secrets")
	}
	return []string{
		"PATH=" + PathEnv(p, tree),
		"PATH_BASE=" + p.Base,
		"PATH_BIN=" + p.Bin,
		"PATH_LOK8S=" + tree,
		"PATH_CLUSTERS=" + p.Clusters,
		"PATH_SECRETS=" + secretsVal,
		"PATH_SCRIPTS=" + tree,
		// The bash libs run kustomize with the project's plugin home, as the
		// shim does for this binary's own kustomize children. Without it a
		// clean shell's `lo provision` (kubeone driver) failed in the
		// driver's render with "unable to find plugin root".
		config.KustomizePluginHomeEnv + "=" + config.KustomizePluginHome(p),
	}
}

// probeScript is provider::load with its diagnostics visible (bash:
// provision::dispatch's provider::load — the not-found and missing-contract
// errors print there).
const probeScript = `set -euo pipefail
source "${PATH_BIN}/argsh"
import ^utils/provider
provider::load "${1}" >/dev/null`

// callScript re-loads the provider quietly (it already announced itself
// during the probe) and calls ONE contract function with the remaining
// argv.
const callScript = `set -euo pipefail
source "${PATH_BIN}/argsh"
import ^utils/provider
provider::load "${1}" >/dev/null 2>&1
fn="${2}"; shift 2
"${fn}" "${@}"`

// kubeoneScript sources the bash kubeone driver over a loaded provider
// (empty name = no provider) and calls ONE of its functions.
const kubeoneScript = `set -euo pipefail
source "${PATH_BIN}/argsh"
import ^utils/provider
if [[ -n "${1}" ]]; then provider::load "${1}" >/dev/null 2>&1; fi
source "${PATH_LOK8S}/drivers/kubeone/main"
fn="${2}"; shift 2
"${fn}" "${@}"`

// kubeonePrepareApplyScript is the pre-apply trio inside kubeone::apply,
// with its exact guards: each step stops the trio. The stale-worker
// cleanup runs as in the bash (`|| return 1` there, `|| exit 1` here), so
// errexit is off inside it in both, and its failure (a host with no pin or
// with another key) stops the apply before the Robot naming and the addon
// render. The Robot naming and the addon render stop the trio through
// errexit here (`|| return 1` in the bash).
const kubeonePrepareApplyScript = `set -euo pipefail
source "${PATH_BIN}/argsh"
import ^utils/provider
if [[ -n "${1}" ]]; then provider::load "${1}" >/dev/null 2>&1; fi
source "${PATH_LOK8S}/drivers/kubeone/main"
kubeone::_clean_reinstalled_workers "${2}" || exit 1
kubeone::_name_robot_workers "${2}/kubeone.yaml"
kubeone::render_addons "${2}" "${3}"`

// Load probes the plugin once (bash: provider::load + provider::check_contract
// — its diagnostics print on Stderr) and returns the bridged provider.
func (l *Loader) Load(ctx context.Context, name string) (driver.Provider, error) {
	if !nameRe.MatchString(name) {
		return nil, fmt.Errorf("bridge: invalid provider name %q", name)
	}
	env, err := l.env(name)
	if err != nil {
		return nil, err
	}
	err = l.runner().Run(ctx, execx.Cmd{
		Name:   "bash",
		Args:   []string{"-c", probeScript, "lo-provider", name},
		Dir:    l.Paths.Base,
		Env:    env,
		Stdout: io.Discard,
		Stderr: l.errOut(),
	})
	if err != nil {
		return nil, fmt.Errorf("provider %s: %w", name, err)
	}
	return &Provider{l: l, name: name}, nil
}

func (l *Loader) env(name string) ([]string, error) {
	tree, err := l.tree()
	if err != nil {
		return nil, err
	}
	env := Env(l.Paths, tree)
	if name != "" {
		env = append(env, "PROVIDER_NAME="+name)
	}
	return env, nil
}

// call runs one provider contract function in a child.
func (l *Loader) call(ctx context.Context, name, fn string, stdout, stderr io.Writer, args ...string) error {
	env, err := l.env(name)
	if err != nil {
		return err
	}
	argv := append([]string{"-c", callScript, "lo-provider", name, fn}, args...)
	return l.runner().Run(ctx, execx.Cmd{
		Name:   "bash",
		Args:   argv,
		Dir:    l.Paths.Base,
		Env:    env,
		Stdout: stdout,
		Stderr: stderr,
	})
}

// Provider is the driver.Provider (and driver.ProviderStatuser) over one
// bash plugin.
type Provider struct {
	l    *Loader
	name string
}

// Name is the plugin's name (bash: PROVIDER_NAME).
func (p *Provider) Name() string { return p.name }

// Validate is provider::validate <config> — output passes through.
func (p *Provider) Validate(ctx context.Context, configFile string) error {
	return p.l.call(ctx, p.name, "provider::validate", p.l.out(), p.l.errOut(), configFile)
}

// CredentialData is provider::credential_data: `key=value` lines on stdout.
func (p *Provider) CredentialData(ctx context.Context, configFile string) (map[string]string, error) {
	var out strings.Builder
	if err := p.l.call(ctx, p.name, "provider::credential_data", &out, p.l.errOut(), configFile); err != nil {
		return nil, err
	}
	data := map[string]string{}
	for line := range strings.SplitSeq(out.String(), "\n") {
		k, v, ok := strings.Cut(line, "=")
		if !ok || k == "" {
			continue
		}
		data[k] = v
	}
	return data, nil
}

// Provision is provider::provision <config> <work_dir> — output passes
// through.
func (p *Provider) Provision(ctx context.Context, configFile, workDir string) error {
	return p.l.call(ctx, p.name, "provider::provision", p.l.out(), p.l.errOut(), configFile, workDir)
}

// Destroy is provider::destroy <config> <work_dir> — output passes through.
func (p *Provider) Destroy(ctx context.Context, configFile, workDir string) error {
	return p.l.call(ctx, p.name, "provider::destroy", p.l.out(), p.l.errOut(), configFile, workDir)
}

// Output is provider::output <config> — the inventory JSON on stdout. Some
// bash callers run it `2>/dev/null`, others show its stderr (the lo
// driver's destroy and remote provision), so the stderr is not streamed:
// its last stderrTailLines lines come back in a driver.ProviderCallError
// when the call fails, and the caller decides (driver.ProviderMessage). A
// call that succeeds drops it, as before.
func (p *Provider) Output(ctx context.Context, configFile string) ([]byte, error) {
	var out strings.Builder
	var errTail tailBuffer
	if err := p.l.call(ctx, p.name, "provider::output", &out, &errTail, configFile); err != nil {
		return nil, &driver.ProviderCallError{Err: err, Stderr: errTail.lines(stderrTailLines)}
	}
	return []byte(out.String()), nil
}

// The bound of the stderr that a failed provider::output gives back: the
// last stderrTailLines lines, read from at most the last stderrTailBytes
// bytes (a provider that prints a lot cannot fill the memory).
const (
	stderrTailLines = 20
	stderrTailBytes = 16 << 10
)

// tailBuffer is an io.Writer that keeps only the last stderrTailBytes
// bytes written to it.
type tailBuffer struct {
	b   []byte
	cut bool // bytes before b were dropped
}

func (t *tailBuffer) Write(p []byte) (int, error) {
	n := len(p)
	if len(p) >= stderrTailBytes {
		t.cut = t.cut || len(t.b) > 0 || len(p) > stderrTailBytes
		t.b = append(t.b[:0], p[len(p)-stderrTailBytes:]...)
		return n, nil
	}
	if over := len(t.b) + len(p) - stderrTailBytes; over > 0 {
		t.cut = true
		t.b = append(t.b[:0], t.b[over:]...)
	}
	t.b = append(t.b, p...)
	return n, nil
}

// lines is the end of the text: its last keep lines, without trailing
// newlines. A first line of "[...]" says that earlier text is left out.
func (t *tailBuffer) lines(keep int) string {
	text := strings.TrimRight(string(t.b), "\n")
	if text == "" {
		return ""
	}
	all := strings.Split(text, "\n")
	cut := t.cut
	if cut && len(all) > 1 {
		all = all[1:] // the first line can be a part of a line
	}
	if len(all) > keep {
		all, cut = all[len(all)-keep:], true
	}
	if cut {
		all = append([]string{"[...]"}, all...)
	}
	return strings.Join(all, "\n")
}

// ProviderStatus is the optional provider::status hook: one word (Running |
// Partial | NotFound), then an optional detail in parentheses. A plugin
// without it fails the call — the bash driver only calls it after a
// `declare -F` probe; callers here should do the same via the returned
// error.
func (p *Provider) ProviderStatus(ctx context.Context, configFile string) (string, error) {
	var out strings.Builder
	if err := p.l.call(ctx, p.name, "provider::status", &out, p.l.errOut(), configFile); err != nil {
		return "", err
	}
	return strings.TrimRight(out.String(), "\n"), nil
}

// destroyPlanScript calls the OPTIONAL provider::destroy_plan hook. The
// first output line is "plan" when the plugin has the hook; a plugin
// without it prints nothing and exits 0.
const destroyPlanScript = `set -euo pipefail
source "${PATH_BIN}/argsh"
import ^utils/provider
provider::load "${1}" >/dev/null 2>&1
declare -F provider::destroy_plan >/dev/null || exit 0
echo plan
provider::destroy_plan "${2}" "${3}"`

// DestroyPlan is the optional provider::destroy_plan hook (READ-ONLY): the
// text the hook prints, and ok=false when the plugin has no such hook.
func (p *Provider) DestroyPlan(ctx context.Context, configFile, workDir string) (string, bool, error) {
	env, err := p.l.env(p.name)
	if err != nil {
		return "", false, err
	}
	var out strings.Builder
	err = p.l.runner().Run(ctx, execx.Cmd{
		Name:   "bash",
		Args:   []string{"-c", destroyPlanScript, "lo-provider", p.name, configFile, workDir},
		Dir:    p.l.Paths.Base,
		Env:    env,
		Stdout: &out,
		Stderr: p.l.errOut(),
	})
	if err != nil {
		return "", false, err
	}
	plan, ok := strings.CutPrefix(out.String(), "plan\n")
	return plan, ok, nil
}

// ErrNoProvider reports a kubeone seam invoked with no provider loaded —
// the bash _append_inventory calls provider::output unconditionally, so a
// missing provider is a hard error there too.
var ErrNoProvider = errors.New("bridge: no provider loaded")

// providerNameOf reads the loaded provider's name off the driver deps at
// CALL time — the dispatch fills deps.Provider after the driver factory
// ran, so the hooks must not snapshot it at construction.
func providerNameOf(deps *driver.Deps) string {
	if deps == nil || deps.Provider == nil {
		return ""
	}
	if bp, ok := deps.Provider.(*Provider); ok {
		return bp.name
	}
	return deps.ProviderName
}

// HostKeyEnv is the environment of the host key opt-outs for the bash
// inventory: both names in every call, so a value that the binary did not
// set never reaches the check (os/exec keeps the last entry of a name, and
// Cmd.Env comes after the inherited environment).
func HostKeyEnv(trust []string, acceptNew bool) []string {
	accept := "0"
	if acceptNew {
		accept = "1"
	}
	return []string{
		driver.TrustHostKeysEnv + "=" + strings.Join(trust, "\n"),
		driver.AcceptNewHostKeysEnv + "=" + accept,
	}
}

// KubeoneAppendInventory is kubeone.Hooks.AppendInventory: the bash
// _append_inventory <config> <manifest> over the loaded provider. The
// inventory reads the pins of host-keys.yaml and stops on a host with no
// pin; the host key opt-outs of lo provision ride its environment
// (HostKeyEnv).
func (l *Loader) KubeoneAppendInventory(deps *driver.Deps) func(ctx context.Context, configFile, manifest string) error {
	// Deps are complete at driver construction (the dispatch loads the
	// provider first), so the name is read once here.
	name := providerNameOf(deps)
	return func(ctx context.Context, configFile, manifest string) error {
		if name == "" {
			return ErrNoProvider
		}
		env, err := l.env(name)
		if err != nil {
			return err
		}
		env = append(env, HostKeyEnv(l.TrustHostKeys, l.AcceptNewHostKeys)...)
		return l.runner().Run(ctx, execx.Cmd{
			Name:   "bash",
			Args:   []string{"-c", kubeoneScript, "lo-kubeone", name, "_append_inventory", configFile, manifest},
			Dir:    l.Paths.Base,
			Env:    env,
			Stdout: l.out(),
			Stderr: l.errOut(),
		})
	}
}

// KubeoneDeclaredHosts is the bash kubeone::declared_hosts <config>: the
// server names that the descriptor declares (server[].name, read after
// envsubst), which anchor the host inventory and the pins of
// host-keys.yaml. It loads no provider. The stderr of the child (the
// message of a descriptor that does not parse) passes through.
func (l *Loader) KubeoneDeclaredHosts(ctx context.Context, configFile string) ([]string, error) {
	env, err := l.env("")
	if err != nil {
		return nil, err
	}
	var out strings.Builder
	err = l.runner().Run(ctx, execx.Cmd{
		Name:   "bash",
		Args:   []string{"-c", kubeoneScript, "lo-kubeone", "", "kubeone::declared_hosts", configFile},
		Dir:    l.Paths.Base,
		Env:    env,
		Stdout: &out,
		Stderr: l.errOut(),
	})
	if err != nil {
		return nil, err
	}
	var names []string
	if err := json.Unmarshal([]byte(out.String()), &names); err != nil {
		return nil, fmt.Errorf("bridge: kubeone::declared_hosts printed no list of names: %w", err)
	}
	return names, nil
}

// KubeonePrepareApply is kubeone.Hooks.PrepareApply: the pre-apply trio
// (_clean_reinstalled_workers, _name_robot_workers, render_addons) with
// the bash guards: the first step that fails stops it. Works without a provider loaded
// (the trio reads the manifest + spec, not the cloud).
func (l *Loader) KubeonePrepareApply(deps *driver.Deps) func(ctx context.Context, workDir, clusterYAML string) error {
	name := providerNameOf(deps)
	return func(ctx context.Context, workDir, clusterYAML string) error {
		env, err := l.env(name)
		if err != nil {
			return err
		}
		return l.runner().Run(ctx, execx.Cmd{
			Name:   "bash",
			Args:   []string{"-c", kubeonePrepareApplyScript, "lo-kubeone", name, workDir, clusterYAML},
			Dir:    l.Paths.Base,
			Env:    env,
			Stdout: l.out(),
			Stderr: l.errOut(),
		})
	}
}
