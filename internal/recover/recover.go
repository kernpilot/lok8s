// Package recover is the Go port of `lo recover <domain>` — rebuild a
// cluster from bare metal (disaster recovery); .lok8s/libs/recover, bash
// wins on any divergence.
//
// It orchestrates already-merged pieces into a single, hands-off
// bare-metal-up recovery:
//
//	resolve → preflight → doctor → consent → rebuild → provision → verify
//
// It is a THIN orchestrator: every step reuses an existing, tested
// primitive — provision.ResolveSpec / provision::dispatch (= `lo
// provision`), the provider contract's OPTIONAL provider::rebuild
// (destructive node reset, atomic preflight, honors CLOUD_DRY_RUN) and
// provider::doctor (read-only advisory diagnosis). It adds only the glue:
// transparency (doctor BEFORE anything destructive), the destructive-consent
// prompt (the guard lives HERE, not in the provider hooks), per-phase timing,
// and a Ready-vs-inventory verify.
//
// DESIGN (converged with the operator):
//   - doctor ADVISES (never blocks); provider::rebuild ENFORCES (its own
//     atomic preflight refuses to touch anything if any node fails
//     validation).
//   - CONSENT lives here. `--force` / LOK8S_NONINTERACTIVE opt out of the
//     prompt. NOTE the asymmetry with the provision gate: LOK8S_NONINTERACTIVE
//     means REFUSE there (provision.Dispatcher.interactive) while it means
//     CONSENT here — deliberate: recover is an explicit DR command whose
//     entry already demanded a literal yes; up/provision are ambient and
//     fail closed.
//   - `--dry-run` is genuinely safe: it exports CLOUD_DRY_RUN so
//     provider::rebuild takes its dry-run branches (prints the plan, reimages
//     NOTHING), then STOPS before any real provision/verify.
//   - A cluster_name that another domain also has is refused at resolve
//     (guardClusterName), as `lo destroy` refuses it. --force,
//     LOK8S_NONINTERACTIVE and --dry-run do not skip this check.
//   - The check of the bootstrap that needs no cluster (the entries of
//     spec.bootstrap and the submodules of the project) runs after resolve,
//     before the doctor, the dry run, the consent and the rebuild, with the
//     rc rules of `lo provision`: a cluster that is not a kind cluster stops
//     there, unless --allow-unpinned-submodules is given (then the lines are
//     [warn] lines). The provision phase checks again after the rebuild, with
//     the same flag.
//
// Providers and the provision dispatch are BASH plugins today (no Go
// hetzner provider; the Go provision.Dispatcher has no provider loader and
// the KubeOne driver's inventory/pre-apply hooks are not wired) — so the
// provider hooks and the provision phase are delegated to bash children
// running the ORIGINAL libs (bridge.go), the same way `lo doctor` runs its
// provider section. Every child goes through execx.Runner, so the whole
// sequence is hermetic under a fake runner.
package recover

import (
	"bufio"
	"bytes"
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
	"time"
	"unicode/utf8"

	"golang.org/x/term"
	"gopkg.in/yaml.v3"

	"github.com/kernpilot/lok8s/internal/bootstrap"
	"github.com/kernpilot/lok8s/internal/config"
	"github.com/kernpilot/lok8s/internal/domain"
	"github.com/kernpilot/lok8s/internal/driver"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/fsutil"
	"github.com/kernpilot/lok8s/internal/provision"
	"github.com/kernpilot/lok8s/internal/toolchain"
	"github.com/kernpilot/lok8s/internal/ui"
	"github.com/kernpilot/lok8s/internal/yqsem"
)

// ErrHandled marks a failure whose diagnostic was already printed.
var ErrHandled = ui.ErrHandled // one sentinel for every package; see internal/ui

// Provider is the slice of the provider contract recover consumes
// (utils/provider.sh): the OPTIONAL rebuild + doctor hooks and the
// inventory output. Implemented by the bash bridge, and by fakes in tests.
type Provider interface {
	// HasRebuild is `declare -F provider::rebuild`.
	HasRebuild() bool
	// HasDoctor is `declare -F provider::doctor`.
	HasDoctor() bool
	// Doctor is `provider::doctor <config> 2>/dev/null`: the stdout report
	// (one `<status>\t<message>` line per check). Its exit is ignored.
	Doctor(ctx context.Context, configFile string) string
	// Rebuild is `provider::rebuild <config> <work_dir>` — DESTRUCTIVE,
	// does not prompt (the caller owns consent); under CLOUD_DRY_RUN it
	// reimages nothing. Output passes through.
	Rebuild(ctx context.Context, configFile, workDir string) error
	// Output is `provider::output <config> 2>/dev/null`: the inventory JSON.
	Output(ctx context.Context, configFile string) ([]byte, error)
	// Expand is `envsubst <config` in the shell of the provider, the step of
	// the rebuild that expands the variables of the config
	// (template::descriptor_json): the same envsubst on PATH and the same
	// environment, up to the variables that the rebuild sets itself. It
	// changes nothing.
	Expand(ctx context.Context, configFile string) ([]byte, error)
}

// Runner drives one recovery. Zero-value seams fall back to the real
// implementations (bash: the primitives the bats replace with fakes).
type Runner struct {
	Paths  *config.Paths
	Exec   execx.Runner
	Stdout io.Writer
	Stderr io.Writer
	// In is the consent prompt's input (bash: `read -r ans` on stdin). No
	// child reads it before the consent: every child gets an empty stdin
	// (execx.WithoutStdin), and only the rebuild and the provision, after
	// the consent, get In, and only when it is a terminal.
	In io.Reader
	// InIsTerminal overrides the terminal check of In (nil → In is an
	// *os.File on a terminal).
	InIsTerminal func() bool

	// Force is the global --force|-f (bash: the dynamic-scope ${force}).
	Force bool

	// AllowUnpinnedSubmodules is --allow-unpinned-submodules (bash: the
	// dynamic-scope ${bootstrap_allow_unpinned}): the preflight and the
	// provision phase render the submodules of the project as they are on
	// disk, with [warn] lines, when one is not at the commit that the
	// project pins or has changes.
	AllowUnpinnedSubmodules bool

	// TrustHostKeys and AcceptNewHostKeys are --trust-host-key (checked
	// <name>=SHA256:<fingerprint> values) and --accept-new-host-keys (bash:
	// the dynamic-scope LOK8S_TRUST_HOST_KEYS and LOK8S_ACCEPT_NEW_HOST_KEYS
	// of recover::_run). The provision phase hands them to the KubeOne
	// inventory, which reads the key of a host with no pin only with them.
	TrustHostKeys     []string
	AcceptNewHostKeys bool

	// ResolveSpec overrides provision.ResolveSpec (bats: provision::resolve_spec).
	ResolveSpec func(domainName string) (*provision.Spec, error)
	// LoadProvider overrides the provider load (bats: recover::_load_provider):
	// returns the loaded provider + the resolved config path. nil → the real
	// resolution (spec.provider.name → config → bash bridge).
	LoadProvider func(ctx context.Context, specFile string) (name, configFile string, cleanup func(), prov Provider, err error)
	// NewProvider overrides only the provider CONSTRUCTION inside the real
	// LoadProvider (nil → the bash bridge).
	NewProvider func(ctx context.Context, name string) (Provider, error)
	// Preflight overrides the preflight phase (bats: bootstrap::preflight);
	// nil → bootstrap.Engine.Preflight with AllowUnpinnedSubmodules.
	Preflight func(ctx context.Context, domainName, clusterYAML string) error
	// DriverPreflight overrides the bash half of the check of the driver
	// and of the host keys (bats: recover::_driver_preflight): it returns
	// the driver that the bash read gives. nil → recover::driver_preflight
	// through the bridge (bashDriverPreflight).
	DriverPreflight func(ctx context.Context, domainName, specFile string) (string, error)
	// Provision overrides the provision phase (bats: provision::dispatch);
	// nil → the bash bridge running provision::dispatch under force=1.
	Provision func(ctx context.Context, domainName string) error
	// DriverKubeconfig overrides driver::kubeconfig (nil → the Go driver
	// registry, looked up by the spec's kind).
	DriverKubeconfig func(ctx context.Context, domainName string) (string, error)
	// KubectlAvailable overrides `command -v kubectl` (nil → execx.Look).
	KubectlAvailable func() bool
	// Now overrides the clock (timings).
	Now func() time.Time

	// Module state (bash: the _RECOVER_* globals), set by resolve and
	// consumed by the phases.
	domain      string
	spec        string
	config      string
	provider    string
	clusterName string
	workDir     string
	prov        Provider
	timings     []string
	// configCleanup removes an inline-config temp file (bash: the EXIT trap).
	configCleanup func()

	promptReader *bufio.Reader

	// The bash tree the children source (assets.BashTree), resolved once.
	treeOnce sync.Once
	treeDir  string
	treeErr  error
}

func (r *Runner) out() io.Writer {
	if r.Stdout != nil {
		return r.Stdout
	}
	return os.Stdout
}

func (r *Runner) errOut() io.Writer {
	if r.Stderr != nil {
		return r.Stderr
	}
	return os.Stderr
}

func (r *Runner) in() io.Reader {
	if r.In != nil {
		return r.In
	}
	return os.Stdin
}

// exec is the runner of every child. A child with no Stdin gets an empty
// one, never the process stdin: the consent prompt reads that stdin, and a
// child that inherits it (an ssh probe in provider::doctor) reads a piped
// answer to the end before the prompt asks.
func (r *Runner) exec() execx.Runner {
	if r.Exec != nil {
		return execx.WithoutStdin(r.Exec)
	}
	return execx.WithoutStdin(execx.NewRunner(r.Paths))
}

// ttyIn is the stdin of a child after the consent (the rebuild, the
// provision): In when it is a terminal, so a child can still ask the
// operator something, else an empty reader. A pipe is the prompt's input.
func (r *Runner) ttyIn() io.Reader {
	isTerminal := false
	if r.InIsTerminal != nil {
		isTerminal = r.InIsTerminal()
	} else if f, ok := r.in().(*os.File); ok {
		isTerminal = term.IsTerminal(int(f.Fd()))
	}
	return execx.TerminalOrEmpty(r.in(), isTerminal)
}

func (r *Runner) now() time.Time {
	if r.Now != nil {
		return r.Now()
	}
	return time.Now()
}

// Run is the phase orchestrator (bash: recover::_run). Honors the global
// --force and LOK8S_NONINTERACTIVE for the confirm. Every failure prints
// its diagnostic and returns ErrHandled (bash: return 1).
func (r *Runner) Run(ctx context.Context, domainName string, skipRebuild, dryRun bool) error {
	stderr := r.errOut()

	// Reset module state for this run.
	r.timings = nil
	r.domain = domainName
	r.spec, r.config, r.provider, r.clusterName, r.prov = "", "", "", "", nil
	r.configCleanup = nil
	defer func() {
		if r.configCleanup != nil {
			r.configCleanup()
		}
	}()
	// A work dir is required before anything destructive; abort cleanly if
	// none can be made (its diagnostic is already printed). Nothing has been
	// touched yet.
	wd, err := r.workdir(domainName)
	if err != nil {
		return err
	}
	r.workDir = wd

	t0 := r.now()
	fmt.Fprintf(stderr, "\n\033[1;36m━━━ recover %s ━━━\033[0m\n", domainName)

	// 1. resolve — spec + provider + rebuild-capability. FATAL on failure
	//    (before anything is touched).
	if err := r.timed("resolve", func() error { return r.resolve(ctx) }); err != nil {
		return err
	}

	// 1b. preflight: the check of the bootstrap that needs no cluster (the
	//     entries of spec.bootstrap and the submodules of the project).
	//     FATAL, also in a dry run: it runs before the doctor, the dry run,
	//     the consent and the rebuild, so a refusal changes nothing. Without
	//     it, the same check in the provision phase stopped the run after the
	//     rebuild had reset the nodes.
	if err := r.preflight(ctx); err != nil {
		if !errors.Is(err, ui.ErrHandled) {
			ui.ErrorTo(stderr, "recover: %v", err)
		}
		ui.ErrorTo(stderr, "recover: the bootstrap check failed (the entries of spec.bootstrap or the submodules of the project), so recover stops before the rebuild. Nothing was changed.")
		return ErrHandled
	}

	// 1c. the check of the driver and, for a KubeOne cluster, of the host
	//     keys (driverPreflight): the driver that the provision dispatch
	//     will run, the pins, the --trust-host-key names and the server
	//     names of the descriptor. FATAL, also in a dry run, for the same
	//     reason.
	if err := r.driverPreflight(ctx); err != nil {
		if !errors.Is(err, ui.ErrHandled) {
			ui.ErrorTo(stderr, "recover: %v", err)
		}
		ui.ErrorTo(stderr, "recover: the check of the driver and of the host keys failed (the driver of the spec, the pins of host-keys.yaml, the --trust-host-key names or the server names of the descriptor), so recover stops before the rebuild. Nothing was changed.")
		return ErrHandled
	}

	// 2. doctor — transparent, READ-ONLY infrastructure diagnosis. The
	//    operator sees the infra state + advice BEFORE any destructive
	//    action. Advisory: it never blocks.
	_ = r.timed("doctor", func() error { r.doctor(ctx); return nil })

	// 3. decide / consent.
	if dryRun {
		// Genuinely safe preview: CLOUD_DRY_RUN flows into provider::rebuild's
		// dry-run branches — it prints the exact per-node plan and reimages
		// NOTHING.
		os.Setenv("CLOUD_DRY_RUN", "1")
		os.Setenv("CLOUD_DRY_RUN_PATH", filepath.Join(r.workDir, "dry-run"))
		err := r.timed("rebuild", func() error { return r.rebuild(ctx) })
		// Tidy up: don't leave CLOUD_DRY_RUN in the environment behind us.
		os.Unsetenv("CLOUD_DRY_RUN")
		os.Unsetenv("CLOUD_DRY_RUN_PATH")
		if err != nil {
			return ErrHandled
		}
		fmt.Fprintf(stderr, "\n  \033[2mlo provision WOULD run next (fresh install incl. #wipe-devices), then verify.\033[0m\n")
		r.summary(t0)
		fmt.Fprintf(stderr, "\n\033[1;33m━━━ DRY RUN — nothing changed ━━━\033[0m\n")
		return nil
	}

	// Destructive from here. The confirm is THE guard (honors --force /
	// LOK8S_NONINTERACTIVE). Decline → abort, touch nothing. skipRebuild
	// shapes the prompt wording to what actually happens.
	if !r.confirm(ctx, skipRebuild) {
		ui.WarnTo(stderr, "recover: aborted by operator — nothing was changed")
		return ErrHandled
	}

	// 4. rebuild — DESTRUCTIVE node reset. On failure, do NOT continue to
	//    provision on a half-reset cluster.
	if skipRebuild {
		ui.WarnTo(stderr, "recover: --skip-rebuild — skipping the node rebuild (provision + verify only)")
		r.timings = append(r.timings, "rebuild=skipped")
	} else if err := r.timed("rebuild", func() error { return r.rebuild(ctx) }); err != nil {
		ui.ErrorTo(stderr, "recover: rebuild failed — NOT provisioning on a half-reset cluster")
		return ErrHandled
	}

	// 5. provision — fresh install (`lo provision`; the bare-metal path
	//    applies #wipe-devices). On failure, stop.
	if err := r.timed("provision", func() error { return r.provision(ctx) }); err != nil {
		ui.ErrorTo(stderr, "recover: provision failed")
		return ErrHandled
	}

	// 6. verify — node-Ready count vs inventory count. Advisory (never fatal).
	_ = r.timed("verify", func() error { r.verify(ctx); return nil })

	r.summary(t0)
	return nil
}

// ── phase: resolve ─────────────────────────────────────────
// Resolve the spec, require a cluster domain, load the provider, and require
// the provider implements the rebuild hook (bash: recover::_resolve).
func (r *Runner) resolve(ctx context.Context) error {
	stderr := r.errOut()
	var spec *provision.Spec
	var err error
	if r.ResolveSpec != nil {
		spec, err = r.ResolveSpec(r.domain)
	} else {
		spec, err = provision.ResolveSpec(r.Paths, r.domain, stderr)
	}
	if err != nil {
		return ErrHandled
	}

	// Load provider creds NOW — the bare-metal provider::doctor +
	// provider::rebuild phases (which run BEFORE provision) need
	// HCLOUD_TOKEN/HROBOT_* to resolve node IPs. provision::dispatch loads
	// them itself, but only after rebuild — too late for recover, whose
	// dry-run otherwise aborts "no resolvable public IP".
	_ = provision.LoadProviderCreds(r.Paths, r.domain)

	if spec.Kind != provision.SpecKindCluster {
		kind := spec.Kind
		if kind == "" {
			kind = "none"
		}
		ui.ErrorTo(stderr, "recover: '%s' is not a cluster domain (kind=%s) — recover rebuilds a cluster from bare metal; a deploy domain has nothing to reset", r.domain, kind)
		return ErrHandled
	}
	r.spec = spec.File

	if err := r.loadProvider(ctx); err != nil {
		return err
	}

	if !r.prov.HasRebuild() {
		name := r.provider
		if name == "" {
			name = "unknown"
		}
		ui.ErrorTo(stderr, "provider '%s' does not support recover (no provider::rebuild)", name)
		return ErrHandled
	}

	r.clusterName = r.resolveClusterName()
	// The debug line shows the name, so it comes after the guard: the guard
	// refuses a name that a message cannot show as it is.
	if err := r.guardClusterName(ctx); err != nil {
		return err
	}
	ui.DebugTo(stderr, "recover: resolved %s → provider=%s cluster=%s", r.domain, r.provider, r.clusterName)
	return nil
}

// guardClusterName refuses a cluster_name that another domain under
// clusters/ also has in its provider config (bash:
// recover::_cluster_name_guard). It is the check of the destroy guard
// (provision guardDestroy): the hetzner provider::rebuild resets the servers
// with lok8s.dev/cluster=<cluster_name> and the owner mark of this domain. A
// domain copied from another one that kept the cluster_name and the token
// labels its servers the same way, and only the mark keeps the two apart: a
// server of the other domain with a wrong mark would be reset.
//
// It reads the cluster_name of the provider config only, because the
// provider finds its servers by that name. The other names of
// resolveClusterName (the spec metadata.name, the domain) are names for the
// prompt. A config without a cluster_name is not checked: the hetzner
// rebuild refuses it. The check fails closed. It refuses:
//
//  1. a provider config that gives no plain cluster_name
//     (configClusterName): one that does not parse, has more than one
//     document or a top that is not a mapping, has a merge key (<<) or an
//     alias key at the top, or a cluster_name that is not a text. A config
//     that parses only after the expansion of the rebuild gets a text that
//     names the likely cause: a variable outside quotes;
//  2. a cluster_name that a message cannot show as it is: the rule of the
//     destroy guard (a character of ui.Unshown, a backslash, U+FFFD or a
//     byte that is not UTF-8), before a message shows the name (the debug
//     line of resolve comes after this check too);
//  3. a cluster_name with a '$': the rebuild expands the variables of the
//     config, so the name that it uses can differ from the text here;
//  4. a provider config that gives another cluster_name (or none) when the
//     variables are expanded as the rebuild expands them: envsubst in the
//     shell of the provider (Provider.Expand), and then the end newlines
//     dropped, as template::descriptor_json does. A variable outside the
//     cluster_name can add or change one. The variables that the rebuild
//     sets itself are not set yet (CLOUD_LOG_FILE, and CLOUD_DRY_RUN and
//     CLOUD_DRY_RUN_PATH under --dry-run);
//  5. a cluster_name that another domain also has, and a provider config of
//     another domain that has a merge key (<<) or an alias key on the
//     path to its cluster_name (domain.MergeKeyError).
//
// As in the destroy guard, nothing skips this check: not --force, not
// LOK8S_NONINTERACTIVE, not --dry-run. It runs at the end of resolve, before
// the doctor, the dry run and the consent.
func (r *Runner) guardClusterName(ctx context.Context) error {
	w := r.errOut()
	if !fsutil.IsRegular(r.config) {
		return nil
	}
	name, read := "", readConfig
	if raw, err := os.ReadFile(r.config); err == nil {
		name, read = configClusterName(raw)
	}
	switch read {
	case readConfig:
		// A config that parses only after the expansion of the rebuild: a
		// variable outside quotes is the likely cause, so the text says it.
		if expanded, err := r.prov.Expand(ctx, r.config); err == nil {
			if _, k := configClusterName(bytes.TrimRight(expanded, "\n")); k != readConfig {
				ui.ErrorTo(w, "recover: the provider config of '%s' parses only after its variables are expanded. recover reads the cluster_name before and after the expansion, so it cannot compare it with the other domains. A variable outside quotes can cause this. Nothing was changed. Write each variable of the provider config in quotes, then run lo recover again.", r.domain)
				return ErrHandled
			}
		}
		ui.ErrorTo(w, "recover: the provider config of '%s' is not one YAML or JSON document whose top is a mapping with a plain cluster_name (not an alias, a mapping or a list), so recover cannot compare its cluster_name with the other domains. Nothing was changed. Correct the provider config, then run lo recover again.", r.domain)
		return ErrHandled
	case readMerge:
		ui.ErrorTo(w, "recover: the provider config of '%s' has a merge key (<<) or an alias key at the top. The rebuild can take the cluster_name from the merged mapping or from an alias key, so recover cannot compare it with the cluster_name of the other domains. Nothing was changed. Write cluster_name as a literal key, without a merge key or an alias key, then run lo recover again.", r.domain)
		return ErrHandled
	case readQuote:
		ui.ErrorTo(w, "recover: the cluster_name of the provider config of '%s' is not a text: YAML reads it as a number, as true or as another type. The rebuild writes it as JSON, which can change how it is written, so recover cannot compare it with the cluster_name of the other domains. Nothing was changed. Write the cluster_name in quotes, then run lo recover again.", r.domain)
		return ErrHandled
	}
	if name != "" {
		if !utf8.ValidString(name) ||
			strings.Contains(name, "\uFFFD") ||
			strings.ContainsRune(name, '\\') ||
			strings.ContainsFunc(name, ui.Unshown) {
			ui.ErrorTo(w, "recover: the provider config of '%s' names a cluster_name with a character that a message cannot show as it is (a control, separator, bidi or invisible character, a backslash, U+FFFD, or a byte that is not UTF-8). Nothing was changed. Correct the cluster_name in the provider config, then run lo recover again.", r.domain)
			return ErrHandled
		}
		if strings.Contains(name, "$") {
			ui.ErrorTo(w, "recover: the cluster_name '%s' of '%s' has a '$'. The rebuild expands the variables in the provider config, so the cluster_name that it uses can differ from this text, and recover cannot compare it with the cluster_name of the other domains. Nothing was changed. Write the cluster_name without a variable, then run lo recover again.", name, r.domain)
			return ErrHandled
		}
	}
	expanded, err := r.prov.Expand(ctx, r.config)
	if err != nil {
		ui.ErrorTo(w, "recover: could not expand the variables of the provider config of '%s' as the rebuild does (the provider shell or envsubst failed). Nothing was changed. Check the provider config, that the provider loads and that envsubst runs, then run lo recover again.", r.domain)
		return ErrHandled
	}
	if n, k := configClusterName(bytes.TrimRight(expanded, "\n")); n != name || k != read {
		ui.ErrorTo(w, "recover: the provider config of '%s' gives another cluster_name when the rebuild expands its variables (a variable adds or changes it), so recover cannot compare the cluster_name that the rebuild uses with the other domains. Nothing was changed. Write the provider config so that no variable sets or changes the cluster_name, then run lo recover again.", r.domain)
		return ErrHandled
	}
	if name == "" {
		return nil
	}
	users, err := domain.ProviderClusterNameUsers(r.Paths.Clusters, r.domain, name)
	if merge := (*domain.MergeKeyError)(nil); errors.As(err, &merge) {
		ui.ErrorTo(w, "recover: a domain has a merge key (<<) or an alias key on the path to the cluster_name of its provider config, or an alias on that path in a file that has a key twice in one mapping: %s. The provider can take the cluster_name from the merged mapping, from an alias key, or from a mapping that a key twice hides from the scan of lo, so recover cannot compare it with the cluster_name '%s' of '%s'. Nothing was changed. Write cluster_name as a literal key, without a merge key or an alias key on its path, in the provider config and the cluster.lok8s.yaml of that domain. For an alias on that path in cluster.lok8s.yaml (spec, spec.provider, spec.provider.config), remove the alias, or write each key of that file once. Then run lo recover again.", strings.Join(merge.Domains, ", "), name, r.domain)
		return ErrHandled
	}
	if err != nil {
		unread := domain.UnreadableDir(err, r.Paths.Clusters)
		ui.ErrorTo(w, "recover: could not check if another domain has the cluster_name '%s' of '%s': lo cannot read the directory %s. Nothing was changed. Make %s a directory that you can read and search, then run lo recover again.", name, r.domain, unread, unread)
		return ErrHandled
	}
	if len(users) == 0 {
		return nil
	}
	ui.ErrorTo(w, "recover: cluster_name '%s' of '%s' is also the cluster_name of: %s. The rebuild resets only the servers with this cluster_name and the owner mark of '%s'. The servers of those domains have the same cluster label, so only the mark keeps them apart: a server of another domain with a wrong mark would be reset. Nothing was changed. Give each domain its own cluster_name, then run lo recover again.", name, r.domain, strings.Join(users, ", "), r.domain)
	return ErrHandled
}

// nameRead is the verdict of configClusterName.
type nameRead int

const (
	readNone   nameRead = iota // no cluster_name
	readName                   // a cluster_name that is a text
	readConfig                 // not one document whose top is a mapping, or an alias, a mapping or a list as the cluster_name
	readMerge                  // a merge key (<<) or an alias key at the top
	readQuote                  // a cluster_name that is not a text: a number, true, a timestamp, another tag
)

// configClusterName reads the cluster_name of a provider config text as the
// bash twin reads it (recover::_config_name): yq on stdin, so the text is
// YAML (JSON is YAML too) whatever the extension of its file, as the rebuild
// reads it by its content (template::descriptor_json). The verdicts:
//
//   - readNone: an empty text, a null document, a mapping without the key,
//     a null cluster_name, or a false one (yq `// ""`);
//   - readName: a !!str cluster_name, the text as it is;
//   - readConfig: the text does not parse, holds more than one document, or
//     its top is not a mapping (a !!map); or the cluster_name is an alias, a
//     mapping or a list;
//   - readMerge: the top mapping has a key << (a merge key or the text
//     "<<"), a key with the tag !!merge or an alias key
//     (domain.IsMergeKey): yq and the rebuild can take the cluster_name
//     from the merged mapping or from an alias key;
//   - readQuote: the cluster_name has another tag (!!int, !!float, true,
//     !!timestamp, a custom tag): the rebuild writes it as JSON (jq), which
//     can change it (0123 is 123).
//
// With two cluster_name keys, the last one counts, as in yq.
func configClusterName(raw []byte) (string, nameRead) {
	dec := yaml.NewDecoder(bytes.NewReader(raw))
	var doc yaml.Node
	if err := dec.Decode(&doc); err != nil {
		if errors.Is(err, io.EOF) {
			return "", readNone
		}
		return "", readConfig
	}
	var next yaml.Node
	if err := dec.Decode(&next); !errors.Is(err, io.EOF) {
		return "", readConfig
	}
	if len(doc.Content) == 0 {
		return "", readNone
	}
	top := doc.Content[0]
	if top.Kind == yaml.ScalarNode && top.ShortTag() == "!!null" {
		return "", readNone
	}
	if top.Kind != yaml.MappingNode || top.ShortTag() != "!!map" {
		return "", readConfig
	}
	var v *yaml.Node
	for i := 0; i+1 < len(top.Content); i += 2 {
		switch k := top.Content[i]; {
		case domain.IsMergeKey(k):
			return "", readMerge
		case k.Value == "cluster_name":
			v = top.Content[i+1]
		}
	}
	if v == nil {
		return "", readNone
	}
	if v.Kind != yaml.ScalarNode {
		return "", readConfig
	}
	switch v.ShortTag() {
	case "!!null":
		return "", readNone
	case "!!str":
		return v.Value, readName
	case "!!bool":
		if yqsem.Or(v, "") == "" {
			return "", readNone
		}
	}
	return "", readQuote
}

// providerNameRe is provider::read_name's allowlist.
var providerNameRe = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9_-]*$`)

// readProviderName is provider::read_name WITH its diagnostic: the invalid-
// name error surfaces on stderr (recover deliberately does not suppress it,
// so an invalid name stays distinguishable from a missing one). "" + false
// when missing or invalid.
func readProviderName(stderr io.Writer, specFile string) (string, bool) {
	var doc struct {
		Spec struct {
			Provider struct {
				Name any `yaml:"name"`
			} `yaml:"provider"`
		} `yaml:"spec"`
	}
	raw, err := os.ReadFile(specFile)
	if err != nil || yaml.Unmarshal(raw, &doc) != nil || doc.Spec.Provider.Name == nil {
		return "", false
	}
	name := fmt.Sprint(doc.Spec.Provider.Name)
	if name == "" || name == "false" {
		return "", false
	}
	if !providerNameRe.MatchString(name) {
		ui.ErrorTo(stderr, "provider name '%s' is invalid (must be alphanumeric + hyphens/underscores)", name)
		return "", false
	}
	return name, true
}

// loadProvider resolves + loads the cluster's infrastructure provider
// (bash: recover::_load_provider), setting provider + config.
func (r *Runner) loadProvider(ctx context.Context) error {
	stderr := r.errOut()
	if r.LoadProvider != nil {
		name, cfg, cleanup, prov, err := r.LoadProvider(ctx, r.spec)
		if err != nil {
			return err
		}
		r.configCleanup = cleanup
		r.provider, r.config, r.prov = name, cfg, prov
		return nil
	}

	pname, ok := readProviderName(stderr, r.spec)
	if !ok {
		ui.ErrorTo(stderr, "recover: cluster '%s' has no usable spec.provider (recover needs a provider that supports rebuild)", r.domain)
		return ErrHandled
	}
	cfg, cleanup, err := provision.WriteProviderConfig(r.spec, stderr)
	if err != nil {
		ui.ErrorTo(stderr, "recover: could not resolve provider config for '%s'", pname)
		return ErrHandled
	}
	// bash: the inline temp config lives until process exit (EXIT trap) —
	// every later phase reads it. Released when Run returns.
	r.configCleanup = cleanup
	newProv := r.NewProvider
	if newProv == nil {
		// The bash plugin sources ${PATH_BIN}/argsh. Name the fix before
		// the child fails with a raw bash error (a git worktree without
		// `b install`, 2026-10-23).
		if argsh, fix, ok := toolchain.Argsh(r.Paths.Bin); !ok {
			ui.ErrorTo(stderr, "recover: argsh is missing at %s: the provider plugin %s runs on it (fix: %s)", config.RelTo(r.Paths.Base, argsh), pname, fix)
			return ErrHandled
		}
		newProv = r.bashProvider
	}
	prov, err := newProv(ctx, pname)
	if err != nil {
		ui.ErrorTo(stderr, "recover: provider '%s' failed to load", pname)
		return ErrHandled
	}
	r.provider, r.config, r.prov = pname, cfg, prov
	return nil
}

// ── phase: doctor ──────────────────────────────────────────
// Render the provider's read-only diagnosis, mirroring `lo doctor`'s
// "provider / infrastructure" section (bash: recover::_doctor). Advisory:
// never mutates.
func (r *Runner) doctor(ctx context.Context) {
	out := r.out()
	fmt.Fprintln(out)
	fmt.Fprintf(out, "--- provider / infrastructure (%s) ---\n", r.provider)
	if !r.prov.HasDoctor() {
		fmt.Fprintf(out, "  \033[33m!\033[0m provider has no doctor hook — infrastructure diagnosis unavailable\n")
		return
	}
	report := r.prov.Doctor(ctx, r.config)
	for line := range strings.SplitSeq(strings.TrimSuffix(report, "\n"), "\n") {
		// bash: IFS=$'\t' read -r status msg — tab-split; leading/trailing
		// tabs are IFS whitespace and stripped from both fields.
		line = strings.Trim(line, "\t")
		status, msg, _ := strings.Cut(line, "\t")
		msg = strings.Trim(msg, "\t")
		switch status {
		case "ok":
			fmt.Fprintf(out, "  \033[32m✓\033[0m %s\n", msg)
		case "warn":
			fmt.Fprintf(out, "  \033[33m!\033[0m %s\n", msg)
		case "summary":
			fmt.Fprintf(out, "    %s\n", msg)
		case "":
		default:
			if msg != "" {
				msg = " " + msg
			}
			fmt.Fprintf(out, "    %s%s\n", status, msg)
		}
	}
}

// ── phase: preflight ───────────────────────────────────────
// The check of the bootstrap that needs no cluster (bash: recover::_preflight
// → bootstrap::preflight): the entries of spec.bootstrap must plan, and the
// submodules of the project must be at the commits that the project pins
// and have no changes. On a cluster that is not a kind cluster an off
// submodule, or a check that cannot run, is an error, unless
// --allow-unpinned-submodules is given: then, and on a kind cluster, the
// lines are [warn] lines and the run goes on. The provision phase checks
// again after the rebuild (provision::dispatch, with the same flag), and
// prints its lines again: the rebuild can take long, and the state can
// change in that time.
func (r *Runner) preflight(ctx context.Context) error {
	if r.Preflight != nil {
		return r.Preflight(ctx, r.domain, r.spec)
	}
	e := &bootstrap.Engine{
		Paths:   r.Paths,
		Runner:  r.exec(),
		Stdout:  r.out(),
		Stderr:  r.errOut(),
		Options: bootstrap.Options{AllowUnpinnedSubmodules: r.AllowUnpinnedSubmodules},
	}
	return e.Preflight(ctx, r.domain, r.spec)
}

// driverPreflight is the check of the driver before the doctor, the dry
// run, the consent and the rebuild (bash: recover::_driver_preflight). The
// provision phase runs the bash dispatch, which reads the driver again with
// its own reader (yq) and needs a driver file of the bash tree. So recover
// reads the driver in Go first (SpecDriver: an error, never an empty kind,
// for a spec without a kind), then runs recover::driver_preflight through
// bash: the read of the dispatch, the driver file, and for a KubeOne
// cluster the host key check in the environment of the dispatch
// (kubeone::host_keys_preflight). The two reads must give one driver. The
// check fails closed: a driver that either read cannot read, a driver with
// no driver file, and two different drivers stop recover with an [error]
// line.
func (r *Runner) driverPreflight(ctx context.Context) error {
	kind, err := domain.SpecDriver(r.spec, "")
	switch {
	case errors.Is(err, domain.ErrMalformedDriver):
		ui.ErrorTo(r.errOut(), "recover: the kind of %s is not one bare driver name (or the file holds more than one YAML document), so recover cannot tell whether the cluster has pinned host keys.", r.spec)
		return ErrHandled
	case err != nil || kind == "":
		ui.ErrorTo(r.errOut(), "recover: %s has no kind that lo can read, so recover cannot tell whether the cluster has pinned host keys.", r.spec)
		return ErrHandled
	}
	run := r.DriverPreflight
	if run == nil {
		run = r.bashDriverPreflight
	}
	bashKind, err := run(ctx, r.domain, r.spec)
	if err != nil {
		return err
	}
	if bashKind != kind {
		shown := ui.Shown(bashKind)
		if shown == "" {
			shown = "no driver"
		}
		ui.ErrorTo(r.errOut(), "recover: lo reads the driver of %s as %s, and the bash read of the provision dispatch reads it as %s, so recover cannot tell which driver the provision runs.", r.spec, kind, shown)
		return ErrHandled
	}
	return nil
}

// ── phase: rebuild ─────────────────────────────────────────
// Reset the cluster's existing nodes from bare metal (provider::rebuild).
// DESTRUCTIVE but does not prompt — consent already happened.
func (r *Runner) rebuild(ctx context.Context) error {
	return r.prov.Rebuild(ctx, r.config, r.workDir)
}

// ── phase: provision ───────────────────────────────────────
// Fresh install on the reset nodes (= `lo provision`). Consent already
// happened at recover's entry — the dispatch's real-infrastructure gate is
// pre-authorized (force=1) so DR never stalls on a prompt mid-recovery.
func (r *Runner) provision(ctx context.Context) error {
	if r.Provision != nil {
		return r.Provision(ctx, r.domain)
	}
	return r.bashProvision(ctx, r.domain, r.AllowUnpinnedSubmodules)
}

// ── phase: verify ──────────────────────────────────────────
// Compare Ready nodes (kubectl) to the inventory count (provider::output).
// KUBECONFIG is PINNED to the RECOVERED cluster's OWN kubeconfig — NEVER the
// ambient one — so a false green against a DIFFERENT >=N-Ready cluster is
// impossible; a missing kubeconfig reports the shortfall, it does NOT fall
// back. Advisory (bash: recover::_verify).
func (r *Runner) verify(ctx context.Context) {
	out, stderr := r.out(), r.errOut()
	want, known := r.inventoryCount(ctx)
	// An UNRESOLVED inventory is the sentinel, NOT a real 0 — show it as
	// "unknown" and NEVER declare success against it.
	wantDisp := "unknown"
	if known {
		wantDisp = fmt.Sprint(want)
	}
	fmt.Fprintln(out)
	fmt.Fprintln(out, "--- verify ---")
	kubeconfig := r.kubeconfigPath(ctx)
	if !fsutil.FileExists(kubeconfig) {
		fmt.Fprintf(stderr, "  \033[33m!\033[0m recovered kubeconfig not found (%s) — cannot confirm node readiness\n", kubeconfig)
	}
	ready := r.readyNodes(ctx, kubeconfig)
	fmt.Fprintf(out, "  nodes Ready: %d/%s\n", ready, wantDisp)
	if known && want > 0 && ready >= want {
		fmt.Fprintf(out, "  \033[32m✓\033[0m all %d node(s) Ready — cluster back from bare metal\n", want)
	} else {
		fmt.Fprintf(out, "  \033[33m!\033[0m only %d/%s node(s) Ready — run: lo status %s (app/data restore is a separate step)\n", ready, wantDisp, r.domain)
	}
}

// inventoryCount is the number of nodes the provider resolves (bash:
// recover::_inventory_count). known=false is the EMPTY sentinel: a failed
// provider::output (missing creds / API error) or non-JSON output. Callers
// MUST distinguish it from a genuine 0.
func (r *Runner) inventoryCount(ctx context.Context) (int, bool) {
	raw, err := r.prov.Output(ctx, r.config)
	if err != nil {
		return 0, false
	}
	// jq '(.nodes // []) | length'
	var top map[string]json.RawMessage
	if err := json.Unmarshal(raw, &top); err != nil {
		return 0, false
	}
	nodes, present := top["nodes"]
	if !present || string(nodes) == "null" || string(nodes) == "false" {
		return 0, true
	}
	var arr []json.RawMessage
	if json.Unmarshal(nodes, &arr) == nil {
		return len(arr), true
	}
	var obj map[string]json.RawMessage
	if json.Unmarshal(nodes, &obj) == nil {
		return len(obj), true
	}
	var s string
	if json.Unmarshal(nodes, &s) == nil {
		return len([]rune(s)), true
	}
	return 0, false
}

// readyNodes counts Ready nodes and prints per-node detail to stderr (bash:
// recover::_ready_nodes). Reads the PINNED kubeconfig. No kubectl / no such
// kubeconfig → 0. A cordoned-but-Ready node shows `Ready,SchedulingDisabled`
// — it IS Ready, so any status STARTING with `Ready` counts.
func (r *Runner) readyNodes(ctx context.Context, kubeconfig string) int {
	if !r.kubectlAvailable() {
		return 0
	}
	if kubeconfig == "" || !fsutil.FileExists(kubeconfig) {
		return 0
	}
	var buf strings.Builder
	err := r.exec().Run(ctx, execx.Cmd{
		Name:   "kubectl",
		Args:   []string{"get", "nodes", "--no-headers"},
		Env:    []string{"KUBECONFIG=" + kubeconfig},
		Stdout: &buf,
		Stderr: io.Discard,
	})
	if err != nil {
		return 0
	}
	stderr := r.errOut()
	count := 0
	for line := range strings.SplitSeq(buf.String(), "\n") {
		fields := strings.Fields(line)
		if len(fields) == 0 {
			continue
		}
		name, status := fields[0], ""
		if len(fields) > 1 {
			status = fields[1]
		}
		if strings.HasPrefix(status, "Ready") {
			fmt.Fprintf(stderr, "  \033[32m✓\033[0m %s %s\n", name, status)
			count++
		} else {
			if status == "" {
				status = "Unknown"
			}
			fmt.Fprintf(stderr, "  \033[33m!\033[0m %s %s\n", name, status)
		}
	}
	return count
}

func (r *Runner) kubectlAvailable() bool {
	if r.KubectlAvailable != nil {
		return r.KubectlAvailable()
	}
	_, ok := execx.Look(r.Paths, "kubectl")
	return ok
}

// ── consent ────────────────────────────────────────────────
// The destructive guard (bash: recover::_confirm). `--force` (global) or
// LOK8S_NONINTERACTIVE opt out of the prompt; otherwise require a literal
// "yes" read from In.
//   - The node count comes from inventoryCount; an unresolved inventory
//     says "an unknown number of nodes" rather than a misleading "0".
//   - Under --skip-rebuild the prompt describes the re-provision (still
//     destructive) — NOT a bare-metal reset. Consent is still required.
func (r *Runner) confirm(ctx context.Context, skipRebuild bool) bool {
	if r.Force || os.Getenv("LOK8S_NONINTERACTIVE") != "" {
		return true
	}
	cluster := r.clusterName
	if cluster == "" {
		cluster = r.domain
	}
	count := "an unknown number of nodes"
	if n, ok := r.inventoryCount(ctx); ok {
		count = fmt.Sprintf("%d node(s)", n)
	}
	var action string
	if skipRebuild {
		action = fmt.Sprintf("re-provision %s of cluster %s (reinstalling Kubernetes, may wipe data disks) — the bare-metal node reset is SKIPPED", count, cluster)
	} else {
		action = fmt.Sprintf("reset %s of cluster %s from bare metal and reinstall them", count, cluster)
	}
	fmt.Fprintf(r.errOut(), "\033[31m!\033[0m recover: this will %s — continue? [type yes to continue] ", action)
	ans, err := r.readAnswer()
	if err != nil {
		return false
	}
	return ans == "yes"
}

// readAnswer is `read -r ans`: one line, IFS whitespace trimmed; EOF with
// no data is a failed read.
func (r *Runner) readAnswer() (string, error) {
	if r.promptReader == nil {
		r.promptReader = bufio.NewReader(r.in())
	}
	line, err := r.promptReader.ReadString('\n')
	if err != nil && line == "" {
		return "", err
	}
	return strings.Trim(line, " \t\n"), nil
}

// ── helpers ────────────────────────────────────────────────

// workdir is the provider scratch dir (bash: recover::_workdir): the
// per-domain .provider/ (already gitignored) when the domain passes the
// SAME guard resolve_spec uses — this runs BEFORE resolve, so an
// unvalidated domain must not drive a mkdir (path traversal). A bad — or
// unwritable — domain falls back to a private temp dir; if even that fails
// it errors (NO shared /tmp last resort).
func (r *Runner) workdir(domainName string) (string, error) {
	if domain.NameRe.MatchString(domainName) {
		wd := filepath.Join(r.Paths.Clusters, domainName, ".provider")
		if err := os.MkdirAll(wd, 0o755); err == nil {
			return wd, nil
		}
	}
	tmp, err := os.MkdirTemp("", "tmp.")
	if err != nil {
		ui.ErrorTo(r.errOut(), "recover: could not create a work directory (mktemp failed)")
		return "", ErrHandled
	}
	return tmp, nil
}

// kubeconfigPath is the RECOVERED cluster's OWN kubeconfig (bash:
// recover::_kubeconfig_path). Prefers the driver's own resolver so the path
// stays in LOCKSTEP with wherever the driver writes it; falls back to the
// local reimplementation (PATH_BASE/.kubeconfig/<metadata.name>.yaml,
// defaulting to the cluster name / domain).
func (r *Runner) kubeconfigPath(ctx context.Context) string {
	if path, err := r.driverKubeconfig(ctx); err == nil && path != "" {
		return path
	}
	name := ""
	if fsutil.FileExists(r.spec) {
		name = specMetadataName(r.spec)
	}
	if name == "" || name == "null" {
		name = r.clusterName
		if name == "" {
			name = r.domain
		}
	}
	return filepath.Join(r.Paths.Base, ".kubeconfig", name+".yaml")
}

func (r *Runner) driverKubeconfig(ctx context.Context) (string, error) {
	if r.DriverKubeconfig != nil {
		return r.DriverKubeconfig(ctx, r.domain)
	}
	kind, err := domain.SpecDriver(r.spec, "")
	if err != nil {
		return "", err
	}
	factory, ok := driver.Get(kind)
	if !ok {
		return "", fmt.Errorf("no driver %s", kind)
	}
	drv, err := factory(&driver.Deps{Paths: r.Paths, Runner: r.exec(), Stderr: io.Discard})
	if err != nil {
		return "", err
	}
	return drv.Kubeconfig(ctx, r.domain)
}

// resolveClusterName is the human name for the consent prompt (bash:
// recover::_cluster_name): provider descriptor .cluster_name, else spec
// metadata.name, else the domain.
func (r *Runner) resolveClusterName() string {
	n := ""
	if fsutil.FileExists(r.config) {
		n = yamlScalar(r.config, "cluster_name")
	}
	if (n == "" || n == "null") && fsutil.FileExists(r.spec) {
		n = specMetadataName(r.spec)
	}
	if n == "" || n == "null" {
		n = r.domain
	}
	return n
}

// timed runs one phase, prints + records "<label>=XmYs", and returns the
// phase's error so the caller can abort the sequence (bash: recover::_timed).
func (r *Runner) timed(label string, fn func() error) error {
	s := r.now()
	err := fn()
	d := int(r.now().Unix() - s.Unix())
	fmt.Fprintf(r.errOut(), "\n\033[1;35m━━━ ⏱ %s took %dm %ds ━━━\033[0m\n", label, d/60, d%60)
	r.timings = append(r.timings, fmt.Sprintf("%s=%dm%ds", label, d/60, d%60))
	return err
}

// summary prints the wall-clock total + per-phase breakdown.
func (r *Runner) summary(t0 time.Time) {
	d := int(r.now().Unix() - t0.Unix())
	fmt.Fprintf(r.errOut(), "\n\033[1;35m━━━ DONE in %dm %ds — phases: %s ━━━\033[0m\n", d/60, d%60, strings.Join(r.timings, " "))
}

// PickDomain: the positional outranks --domain/active (bash:
// recover::_pick_domain). A second positional is a hard error — on a command
// that reimages a fleet a mistyped flag must fail loudly, never be
// swallowed. An empty positional falls through to the fallback.
func PickDomain(stderr io.Writer, fallback string, positionals []string) (string, error) {
	if len(positionals) > 1 {
		ui.ErrorTo(stderr, "too many arguments: %s", strings.Join(positionals[1:], " "))
		return "", ErrHandled
	}
	if len(positionals) == 1 && positionals[0] != "" {
		return positionals[0], nil
	}
	return fallback, nil
}

// specMetadataName is `yq -r '.metadata.name // ""'` ("" when unreadable).
func specMetadataName(path string) string {
	var doc struct {
		Metadata struct {
			Name any `yaml:"name"`
		} `yaml:"metadata"`
	}
	raw, err := os.ReadFile(path)
	if err != nil || yaml.Unmarshal(raw, &doc) != nil || doc.Metadata.Name == nil {
		return ""
	}
	return fmt.Sprint(doc.Metadata.Name)
}

// yamlScalar is `yq -r '.<key> // ""'` on a top-level key of a YAML/JSON
// file ("" on any failure).
func yamlScalar(path, key string) string {
	raw, err := os.ReadFile(path)
	if err != nil {
		return ""
	}
	var doc map[string]any
	if yaml.Unmarshal(raw, &doc) != nil || doc[key] == nil {
		return ""
	}
	return fmt.Sprint(doc[key])
}
