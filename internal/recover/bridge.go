package recover

// bridge.go — the bash children recover delegates to. Providers are BASH
// plugins (providers/<name>/main in the bash tree, sourcing the argsh
// runtime) and the provision dispatch is still the bash lib (the Go
// provision.Dispatcher has no provider loader yet and the KubeOne driver's
// inventory/pre-apply hooks are unwired), so both run as `bash -c` children
// over the ORIGINAL libs — the precedent is `lo doctor`'s provider section
// (cli/cmd_doctor.go). The tree is the project's checkout or ejected tree
// when it has one, else the embedded copy in the versioned cache
// (assets.BashTree). Every child goes through execx.Runner (hermetic under
// a fake).

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"

	"github.com/kernpilot/lok8s/internal/assets"
	"github.com/kernpilot/lok8s/internal/config"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/provider/bridge"
)

// bridgePATH is .bin, then the bash tree, then PATH (cli.shimEnv's PATH).
func bridgePATH(p *config.Paths, tree string) string {
	return execx.PrependPATH(p.Bin, tree)
}

// bridgeEnv is the environment the argsh entrypoint would have derived:
// the prepared PATH plus every PATH_* the libs read; PATH_LOK8S and
// PATH_SCRIPTS point at the bash tree.
func bridgeEnv(p *config.Paths, tree string) []string {
	secretsVal := p.SecretsEnv
	if secretsVal == "" {
		secretsVal = filepath.Join(p.Base, ".secrets")
	}
	return []string{
		"PATH=" + bridgePATH(p, tree),
		"PATH_BASE=" + p.Base,
		"PATH_BIN=" + p.Bin,
		"PATH_LOK8S=" + tree,
		"PATH_CLUSTERS=" + p.Clusters,
		"PATH_SECRETS=" + secretsVal,
		"PATH_SCRIPTS=" + tree,
	}
}

// env resolves the bash tree once (assets.BashTree) and builds the child
// environment over it.
func (r *Runner) env() ([]string, error) {
	r.treeOnce.Do(func() {
		t, err := assets.BashTree(r.Paths)
		r.treeDir, r.treeErr = t.Dir, err
	})
	if r.treeErr != nil {
		return nil, r.treeErr
	}
	return bridgeEnv(r.Paths, r.treeDir), nil
}

// providerProbeScript loads the provider through utils/provider.sh
// (provider::load: source + contract check, its diagnostics on stderr) and
// reports which OPTIONAL hooks it implements (bash: `declare -F`).
const providerProbeScript = `set -euo pipefail
source "${PATH_BIN}/argsh"
import ^utils/provider
provider::load "${1}" >/dev/null
declare -F provider::rebuild >/dev/null && echo rebuild || true
declare -F provider::doctor >/dev/null && echo doctor || true`

// providerCallScript re-loads the provider quietly (it already announced
// itself during the probe) and calls ONE contract function with the
// remaining argv.
const providerCallScript = `set -euo pipefail
source "${PATH_BIN}/argsh"
import ^utils/provider
provider::load "${1}" >/dev/null 2>&1
fn="${2}"; shift 2
"${fn}" "${@}"`

// provisionScript is recover::_provision: provision::dispatch with the
// same libs `lo` has loaded (the dispatch tail probes them with declare -f)
// and the gate pre-authorized (force=1, the argsh dynamic-scope idiom).
// The second argument is --allow-unpinned-submodules (1 or 0), set as
// bootstrap_allow_unpinned in the same way: the check of the submodules in
// the dispatch (bootstrap::preflight and bootstrap::apply) then decides as
// the preflight of recover decided. The script sets it in every run, so a
// variable of that name in the environment never reaches the check.
const provisionScript = `set -euo pipefail
source "${PATH_BIN}/argsh"
import ^libs/provision
import ^libs/bootstrap
import ^libs/kubehz/main
import ^libs/inventory/main
import ^libs/gitops
force=1
bootstrap_allow_unpinned="${2}"
provision::dispatch "${1}"`

// driverPreflightScript is recover::_driver_preflight: the bash
// recover::driver_preflight <domain> <spec>, with the libs of the provision
// child (provisionScript) and libs/recover. It prints the driver of the
// bash read on stdout. `|| exit 1` keeps errexit off inside the function,
// as in the bash caller.
const driverPreflightScript = `set -euo pipefail
source "${PATH_BIN}/argsh"
import ^libs/provision
import ^libs/bootstrap
import ^libs/kubehz/main
import ^libs/inventory/main
import ^libs/gitops
import ^libs/recover
recover::driver_preflight "${1}" "${2}" || exit 1`

// bashDriverPreflight is the default DriverPreflight: the bash check in a
// child with the host key opt-outs of this run in its environment
// (bridge.HostKeyEnv), as the provision phase gets them. Its [error] line
// is printed; the error is ErrHandled. It returns the driver that the bash
// read gives: the one line of its stdout.
func (r *Runner) bashDriverPreflight(ctx context.Context, domainName, specFile string) (string, error) {
	env, err := r.env()
	if err != nil {
		return "", err
	}
	env = append(env, bridge.HostKeyEnv(r.TrustHostKeys, r.AcceptNewHostKeys)...)
	var out strings.Builder
	err = r.exec().Run(ctx, execx.Cmd{
		Name:   "bash",
		Args:   []string{"-c", driverPreflightScript, "lo-recover-driver", domainName, specFile},
		Dir:    r.Paths.Base,
		Env:    env,
		Stdout: &out,
		Stderr: r.errOut(),
	})
	if err != nil {
		return "", ErrHandled
	}
	return strings.TrimSuffix(out.String(), "\n"), nil
}

// bashProviderImpl is the Provider over the bash plugin.
type bashProviderImpl struct {
	r       *Runner
	name    string
	rebuild bool
	doctor  bool
}

// bashProvider is the default NewProvider: probe the plugin once (bash:
// provider::load + the declare -F checks in recover::_resolve).
func (r *Runner) bashProvider(ctx context.Context, name string) (Provider, error) {
	env, err := r.env()
	if err != nil {
		return nil, err
	}
	var out strings.Builder
	err = r.exec().Run(ctx, execx.Cmd{
		Name:   "bash",
		Args:   []string{"-c", providerProbeScript, "lo-recover-provider", name},
		Dir:    r.Paths.Base,
		Env:    env,
		Stdout: &out,
		Stderr: r.errOut(),
	})
	if err != nil {
		return nil, err
	}
	p := &bashProviderImpl{r: r, name: name}
	for line := range strings.SplitSeq(out.String(), "\n") {
		switch strings.TrimSpace(line) {
		case "rebuild":
			p.rebuild = true
		case "doctor":
			p.doctor = true
		}
	}
	return p, nil
}

func (p *bashProviderImpl) HasRebuild() bool { return p.rebuild }
func (p *bashProviderImpl) HasDoctor() bool  { return p.doctor }

// call runs one contract function. stdin nil is an empty stdin (exec's
// execx.WithoutStdin): only the rebuild, after the consent, passes the
// terminal.
func (p *bashProviderImpl) call(ctx context.Context, fn string, stdin io.Reader, stdout, stderr io.Writer, args ...string) error {
	env, err := p.r.env()
	if err != nil {
		return err
	}
	argv := append([]string{"-c", providerCallScript, "lo-recover-provider", p.name, fn}, args...)
	return p.r.exec().Run(ctx, execx.Cmd{
		Name:   "bash",
		Args:   argv,
		Dir:    p.r.Paths.Base,
		Env:    env,
		Stdin:  stdin,
		Stdout: stdout,
		Stderr: stderr,
	})
}

// Doctor: `provider::doctor <config> 2>/dev/null </dev/null` — exit ignored.
func (p *bashProviderImpl) Doctor(ctx context.Context, configFile string) string {
	var out strings.Builder
	_ = p.call(ctx, "provider::doctor", nil, &out, io.Discard, configFile)
	return out.String()
}

// Rebuild: `provider::rebuild <config> <work_dir>` — output passes through;
// stdin is the terminal, or empty when the input is not a terminal.
func (p *bashProviderImpl) Rebuild(ctx context.Context, configFile, workDir string) error {
	return p.call(ctx, "provider::rebuild", p.r.ttyIn(), p.r.out(), p.r.errOut(), configFile, workDir)
}

// Expand: `envsubst <config 2>/dev/null`, after the provider load of every
// call, as provider::rebuild expands the config (template::descriptor_json
// runs `envsubst < "${file}"`). The output holds the expanded variables
// (credentials too): it stays in memory.
func (p *bashProviderImpl) Expand(ctx context.Context, configFile string) ([]byte, error) {
	f, err := os.Open(configFile)
	if err != nil {
		return nil, err
	}
	// A read-only file: its Close error says nothing about the expanded data.
	defer func() { _ = f.Close() }()
	var out bytes.Buffer
	if err := p.call(ctx, "envsubst", f, &out, io.Discard); err != nil {
		return nil, err
	}
	return out.Bytes(), nil
}

// Output: `provider::output <config> 2>/dev/null </dev/null`.
func (p *bashProviderImpl) Output(ctx context.Context, configFile string) ([]byte, error) {
	var out strings.Builder
	if err := p.call(ctx, "provider::output", nil, &out, io.Discard, configFile); err != nil {
		return nil, err
	}
	return []byte(out.String()), nil
}

// bashProvision is the default Provision phase: provision::dispatch in a
// bash child (see provisionScript), with --allow-unpinned-submodules as
// allowUnpinned. Output passes through; stdin is the
// terminal, or empty when the input is not a terminal; DEBUG /
// LOK8S_NONINTERACTIVE / the loaded HCLOUD_*/HROBOT_* creds ride the
// inherited environment. The host key opt-outs (--trust-host-key,
// --accept-new-host-keys) ride the environment of this child only
// (bridge.HostKeyEnv): the KubeOne inventory of the dispatch reads them.
func (r *Runner) bashProvision(ctx context.Context, domainName string, allowUnpinned bool) error {
	env, err := r.env()
	if err != nil {
		return err
	}
	env = append(env, bridge.HostKeyEnv(r.TrustHostKeys, r.AcceptNewHostKeys)...)
	allow := "0"
	if allowUnpinned {
		allow = "1"
	}
	err = r.exec().Run(ctx, execx.Cmd{
		Name:   "bash",
		Args:   []string{"-c", provisionScript, "lo-recover-provision", domainName, allow},
		Dir:    r.Paths.Base,
		Env:    env,
		Stdin:  r.ttyIn(),
		Stdout: r.out(),
		Stderr: r.errOut(),
	})
	if err != nil {
		return fmt.Errorf("recover: provision::dispatch: %w", err)
	}
	return nil
}
