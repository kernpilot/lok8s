package bootstrap

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/kernpilot/lok8s/internal/addons"
	"github.com/kernpilot/lok8s/internal/assets"
	"github.com/kernpilot/lok8s/internal/clock"
	"github.com/kernpilot/lok8s/internal/config"
	domainpkg "github.com/kernpilot/lok8s/internal/domain"
	"github.com/kernpilot/lok8s/internal/driver"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/fsutil"
	"github.com/kernpilot/lok8s/internal/kapply"
	"github.com/kernpilot/lok8s/internal/ui"
	"github.com/kernpilot/lok8s/internal/yqsem"
	"gopkg.in/yaml.v3"
)

// Job is one scheduled bootstrap entry as handed to the per-entry apply
// (bash: the argv of bootstrap::_apply_one).
type Job struct {
	Name     string
	Dir      string
	Kind     string
	Provider string
	// Kubeconfig is the --kubeconfig path threaded through every kubectl.
	Kubeconfig string
	// Inline is the merged inline helm values ("" when none).
	Inline string
	// Wait is set when the scheduler wants the post-apply readiness wait:
	// a dep-target or a wait-gate. A pure leaf runs without it.
	Wait bool
	// Hosted marks a hosted cluster: the platform owns the CNI and the
	// cloud integration, so those addons are skipped.
	Hosted bool
	// BootstrapOnly is LOK8S_BOOTSTRAP_ONLY=1: the KubeOne driver did not
	// apply cilium/ccm on this run, so the engine reconciles them.
	BootstrapOnly bool
	// EnvLines is the newline-separated KEY=value envsubst overrides.
	EnvLines string
	// Force re-applies under LOK8S_FORCE_RECREATE=1 semantics (the
	// resolve-parked foreground heal).
	Force bool
	// NonInteractive marks a backgrounded apply (bash: the exported
	// LOK8S_NONINTERACTIVE=1 on every concurrent subshell — no shared
	// /dev/tty, so kapply never prompts and never draws).
	NonInteractive bool
	// Private, when set, receives the kubectl output of the entry's apply
	// passes (kapply.Applier.Private): the scheduler parks and counts from
	// it, and never prints it (bash: KAPPLY_PRIVATE_LOG of the background
	// job). nil for a foreground apply.
	Private io.Writer
	// Live, when set, is the stderr of the run, which the scheduler does
	// not buffer: the line of each delete of a Helm hook and the line of
	// the copies that are gone go there at once, so that a cancel does not
	// drop them with the buffer of the entry (bash: the descriptor
	// _BS_LIVE_FD). The scheduler sets it for a background job; nil: the
	// stderr of the entry.
	Live io.Writer
	// hooksGone is the memory of the entry for one bootstrap run: the live
	// copies of its Helm hooks that lo deleted and whose end the wait saw
	// (hookTarget.gone). The scheduler gives each run of the entry the
	// same memory, so the re-apply of a parked entry reads what its first
	// run deleted (bash: the file _BS_HOOK_GONE). nil: no memory.
	hooksGone *[]hookCopy
}

// Engine drives the bootstrap addon system. Zero-value fields fall back to
// the same env/tty defaults the bash implementation read.
type Engine struct {
	Paths  *config.Paths
	Runner execx.Runner
	Stdout io.Writer
	Stderr io.Writer

	// ApplyOne overrides the per-entry apply (tests stub it exactly like
	// the bats redefine bootstrap::_apply_one). nil → the real applyOne.
	// Returns the entry's exit code (0 ok, non-zero failed).
	ApplyOne func(ctx context.Context, job Job, stdout, stderr io.Writer) int

	// Interactive/Ask are the batched-recreate prompt's tty seams (bash:
	// bootstrap::_interactive / bootstrap::_ask). One place touches
	// /dev/tty, which is what makes the prompt TEXT assertable in a test.
	Interactive func() bool
	Ask         func(prompt string) bool

	// Sleep is the retry/backoff seam (tests install clock.NoSleep). nil =
	// clock.Sleep, which ends with the context.
	Sleep clock.SleepFunc

	// SopsDecrypt decrypts one restore.d/*.sops.yaml in memory (nil → the
	// secrets package's sops library decrypt — NEVER a sops|kubectl pipe).
	SopsDecrypt func(path string) ([]byte, error)

	// Options are the run modes (--dry-run, --render-dir, --no-diff,
	// --only); the zero value is the plain apply.
	Options Options

	// Kind is the kind of the spec that the caller read (bash: the <kind>
	// argument of bootstrap::preflight and bootstrap::apply). Dispatch sets
	// it, and so do the seams of the provision dispatch (ProvisionHooks).
	// Preflight and Apply then do not read the kind again, so the whole run
	// uses the kind that selected the driver, also when the export of the
	// driver changes the spec file. "" = they read the kind of the spec
	// file (kindOf).
	Kind string

	// boundary is the dry run's render boundary, set for the length of a
	// dry run (apply).
	boundary *addons.DryRunBoundary

	// submodulesSeen is the state of the submodules that Preflight found
	// (nil when no Preflight ran, or it found no entry). apply checks them
	// again, and prints no line again for the same state.
	submodulesSeen *checkState
}

func (e *Engine) stdout() io.Writer {
	if e.Stdout != nil {
		return e.Stdout
	}
	return os.Stdout
}

func (e *Engine) stderr() io.Writer {
	if e.Stderr != nil {
		return e.Stderr
	}
	return os.Stderr
}

func (e *Engine) sleep(ctx context.Context, d time.Duration) error {
	if e.Sleep != nil {
		return e.Sleep(ctx, d)
	}
	return clock.Sleep(ctx, d)
}

func (e *Engine) applyOneFn() func(ctx context.Context, job Job, stdout, stderr io.Writer) int {
	if e.ApplyOne != nil {
		return e.ApplyOne
	}
	return e.applyOne
}

// errorf prints the bash error() line and returns it as a handled error.
func (e *Engine) errorf(format string, a ...any) error {
	ui.ErrorTo(e.stderr(), format, a...)
	return ui.Handled(fmt.Errorf(format, a...))
}

var parallelRe = regexp.MustCompile(`^[0-9]+$`)

func maxParallel() int {
	v := os.Getenv("LOK8S_BOOTSTRAP_PARALLEL")
	if parallelRe.MatchString(v) {
		if n, err := strconv.Atoi(v); err == nil && n >= 1 {
			return n
		}
	}
	return 8
}

// node is one DAG entry's scheduler state.
type node struct {
	entry      *Entry
	edeps      []int // effective dependency parents
	deps       map[int]bool
	dependents []int
	isTarget   bool // something depends on this entry → readiness-wait it
	started    bool
	completed  bool
	skipped    bool
	buf        *bytes.Buffer
	// priv is the kubectl output of the entry's apply passes
	// (Job.Private). The reap reads it to park and count; it never
	// prints it.
	priv *bytes.Buffer
	// hooksGone is the memory of the Helm hooks of the entry (Job.hooksGone).
	hooksGone []hookCopy
}

// Apply reads spec.bootstrap from the cluster YAML and runs the entries as
// a topological-parallel DAG capped at LOK8S_BOOTSTRAP_PARALLEL (default 8)
// — bash: bootstrap::apply. Edge semantics:
//
//   - `dependsOn: [name, …]` — an explicit edge: wait for those entries'
//     READINESS.
//   - `wait: true` — a GLOBAL gate: it depends on ALL entries before it,
//     and every entry after it depends on it.
//
// An entry waits for its own workloads to be Ready IFF something depends on
// it OR it is a wait-gate; a pure leaf just applies and is done.
//
// FAILURE is isolated to the failed entry's SUBTREE — not the whole run:
// only its TRANSITIVE dependents are skipped; every unrelated entry still
// applies. A failed wait-gate skips everything after it automatically. This
// is deliberate bootstrap policy: apply as much as possible, then report
// non-zero if anything failed or was skipped (so the caller re-runs `lo up`
// to converge).
func (e *Engine) Apply(ctx context.Context, domain, clusterYAML, kubeconfig string) error {
	err := e.apply(ctx, domain, clusterYAML, kubeconfig)
	return e.remapDryRunExit(err)
}

// remapDryRunExit maps ANY error a dry run returns onto its contract (exit
// 0 clean, 1 something would change, >1 everything else: a launch failure,
// a planning error, a missing kubeconfig, a --render-dir failure, …) — the
// bare "anything else → 1" driver.ExitCode falls back to otherwise would
// read as "something would change" to a caller that only checks rc!=0.
// Real-apply exit codes are untouched (only called when e.Options.DryRun).
func (e *Engine) remapDryRunExit(err error) error {
	if err == nil || !e.Options.DryRun {
		return err
	}
	if errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) {
		return err // a cancelled run reports ctx.Err(), not a remapped code
	}
	if errors.Is(err, ErrDryRunDiffers) {
		return err // already the correct rc 1 — "something would change"
	}
	if _, ok := errors.AsType[*driver.ExitError](err); ok {
		return err // already carries an explicit code (e.g. runDryRun's rc 2)
	}
	return &driver.ExitError{Code: 2, Err: err}
}

// apply is Apply's body (bash: bootstrap::apply). A dry run renders in
// place, exactly as a real run does (the same project, HOME, credentials
// and CA); see dryrun.go and internal/addons/dryrun.go for what it does
// differently. Order matters for --dry-run and --only: the WHOLE graph is
// validated — including --only — before any writer runs (restore.d, an
// addon apply, assets ejection), so "--only typo" or any other planning
// error can never land a partial write first and only then fail.
func (e *Engine) apply(ctx context.Context, domain, clusterYAML, kubeconfig string) error {
	stderr := e.stderr()
	// The state that a Preflight found covers this Apply only (an early
	// return included).
	seen := e.submodulesSeen
	e.submodulesSeen = nil

	// LOK8S_BOOTSTRAP_DRYRUN/LOK8S_BOOTSTRAP_ALLOW_GENERATORS: the
	// sentinel every lo state writer checks at its source (dryrunenv.go).
	// The dispatcher sets it before driver.Exporter.Export already; setting
	// it again here is idempotent and keeps a direct caller of Engine.Apply
	// (a test) correct too.
	defer SetDryRunEnv(e.Options.DryRun, e.Options.AllowGenerators)()

	// The per-domain secrets store, on a real run and a dry run alike (lo
	// provision drives the bootstrap directly, not via `lo build`, so the
	// store is not exported yet — mirror libs/build::_export_secrets_path).
	// A dry run reads it; the secrets plugin never writes it then. A domain
	// without its own store in a project that keeps one per domain stops
	// here (domain.CheckSecretsStore): the flat store would read and generate
	// values in the wrong place.
	if err := domainpkg.CheckSecretsStore(e.Paths.Clusters, domain, config.FlatSecretsStore(e.Paths), stderr); err != nil {
		return err
	}
	if secretsDir := e.Paths.Clusters + "/" + domain + "/secrets"; fsutil.DirExists(secretsDir) {
		os.Setenv("PATH_SECRETS", secretsDir)
	}

	if !fsutil.FileExists(kubeconfig) {
		return e.errorf("bootstrap: kubeconfig not found: %s", kubeconfig)
	}

	// Detect driver kind and provider for default policy + values resolution.
	// A read of the provider or of the hosting that fails stops the run
	// (bash: the same line): an empty provider drops the values of the
	// provider, and an empty hosting reads as self.
	kind, err := e.kindOf(clusterYAML)
	if err != nil {
		return err
	}
	providerName, hosting, err := readProviderHosting(clusterYAML)
	if err != nil {
		return e.errorf("bootstrap: failed to read %s", clusterYAML)
	}

	// LOK8S_BOOTSTRAP_ONLY gates the KubeOne cilium/ccm skip in applyOne.
	// Both entry points set it EXPLICITLY before calling us; the default
	// here is a pure safety floor for a direct caller that sets nothing:
	// 0 (defer to the driver) so it can never trigger a spurious re-apply
	// that races `kubeone apply` for SSA field ownership.
	bootstrapOnly := os.Getenv("LOK8S_BOOTSTRAP_ONLY")
	if bootstrapOnly == "" {
		bootstrapOnly = "0"
	}
	os.Setenv("LOK8S_BOOTSTRAP_ONLY", bootstrapOnly)
	// base is what every Job of this run shares; the launch sites add the
	// entry's own fields.
	base := Job{
		Kind: kind, Provider: providerName, Kubeconfig: kubeconfig,
		Hosted: hosting == "hosted", BootstrapOnly: bootstrapOnly == "1",
	}

	// The entries give the inline values of the render, so the spec file
	// holds only the forms on the allow-list for spec.bootstrap
	// (SpecFormError), also a spec with no entry: a form outside
	// spec.bootstrap (an explicit key ?bootstrap, a key twice) can hide its
	// entries from one implementation. A file that lo cannot read stops the
	// run here. The check comes before the first write.
	if err := SpecFormError(stderr, clusterYAML); err != nil {
		return err
	}
	entries, err := ResolveEntries(clusterYAML, kind)
	if err != nil {
		return err
	}
	if len(entries) == 0 {
		ui.DebugTo(stderr, "%s", nothingToApplyDebug(domain, kind))
		return nil
	}

	// ── Hosted gate ─────────────────────────────────────────────────
	// AFTER the empty-entries return on purpose: a spec with no bootstrap
	// entries must not probe the cluster at all. A render-only dry run
	// (--no-diff) never touches the cluster, so it does not probe either.
	//
	// A REAL run skips the provision WITHOUT failing it on a probe miss
	// (the cluster itself is fine; re-running later is idempotent) — that
	// is unchanged. A DRY run is an explicit ask to assess the cluster, so
	// the SAME miss is the opposite of "nothing would change": it means
	// the assessment could not be done at all, which must never read as a
	// clean exit 0 to a caller gating a change window on this exit code.
	if base.Hosted && (!e.Options.DryRun || !e.Options.NoDiff) {
		proceed, err := e.hostedGate(ctx, domain, kubeconfig)
		if err != nil {
			return err
		}
		if !proceed {
			if e.Options.DryRun {
				return e.errorf("bootstrap dry-run: assessment not done (hosted cluster unreachable or not ready — see above)")
			}
			return nil
		}
	}

	// Export the API server endpoint (host + port) parsed from the
	// kubeconfig so addons can target the real control-plane LB endpoint
	// via envsubst — e.g. cilium k8sServiceHost on KubeOne, where the
	// in-cluster ClusterIP is unreachable from a bare-metal worker across
	// the Hetzner vSwitch. Picked up by the envsubst whitelist
	// (LOK8S_USER_* vars).
	exportAPIEndpoint(stderr, kubeconfig)

	nodes, err := e.loadNodes(stderr, domain, kind, entries)
	if err != nil || len(nodes) == 0 {
		return err
	}
	// The whole graph is validated (names, edges, cycles) BEFORE --only
	// narrows it, so a typo in a dependsOn is reported either way.
	if err := planDAG(stderr, nodes); err != nil {
		return err
	}
	if len(e.Options.Only) > 0 {
		if nodes, err = selectOnly(stderr, nodes, e.Options.Only); err != nil {
			return err
		}
	}

	// The submodules of the project (submodules.go), also after a Preflight:
	// the driver step between the two can take long. After the plan is
	// valid, and before the dry run's boundary (which puts a refusing git
	// first on the render's PATH), restore.d and anything that renders or
	// writes. A state that the Preflight found gets no line again.
	if _, err := e.checkSubmodules(ctx, stderr, kind, domain, nodes, seen); err != nil {
		return err
	}

	// The dry run's render boundary (internal/addons/dryrun.go): the
	// restricted plugin home, the refusing stubs, the run store, the
	// render's TMPDIR, the report file. Built once, after the plan is valid
	// and before anything is written or reported; removed on every exit path
	// (an interrupt cancels ctx and returns here).
	if e.Options.DryRun {
		b, err := addons.NewDryRunBoundary(ctx, e.Paths, e.Runner)
		if err != nil {
			herr := e.errorf("bootstrap dry-run: %v", err)
			// An interrupt (the check of the Secret plugin names it) is
			// not a refusal: the run reports ctx.Err(), so the dry run's
			// rc 2 does not replace the 128+n that main ends lo with
			// (bash: bootstrap::_dry_run_exit).
			if ctx.Err() != nil {
				return ctx.Err()
			}
			return herr
		}
		defer b.Close()
		e.boundary = b
		defer func() { e.boundary = nil }()
	}

	// --render-dir is prepared HERE: after the boundary (a refusal there
	// leaves no directory behind) and before the restore.d preview below,
	// which writes restore.d.{yaml,diff} into it too.
	if e.Options.DryRun && e.Options.RenderDir != "" {
		if err := prepareRenderDir(e.Options.RenderDir, stderr); err != nil {
			return e.errorf("bootstrap: --render-dir: %v", err)
		}
		fmt.Fprintf(stderr, "bootstrap dry-run: %s holds the rendered manifests in plaintext, Secrets included\n", e.Options.RenderDir)
	}

	// ── restore.d: pre-bootstrap DR restore (sops-encrypted manifests) ──
	// Applied BEFORE any addon so restored state exists when the addons'
	// reconcilers first look for it (canonical use: issued wildcard TLS
	// Secrets — cert-manager REUSES instead of re-issuing via ACME, keeping
	// clear of the Let's Encrypt duplicate-cert limit).
	//
	// Moved here — AFTER --only is validated — on purpose: restore.d is a
	// WRITER (it applies Secrets to the live cluster), and "--only typo"
	// must fail before any writer runs, restore.d included. --only also
	// takes restore.d out of scope by DEFAULT: it names addons, never
	// restore.d, so an operator scoping a run to one addon must not have
	// restore.d silently come along uninvited — --with-restore opts back
	// in (item H), applying restore.d exactly as if --only were absent.
	var restoreDResult *dryResult
	switch {
	case len(e.Options.Only) > 0 && !e.Options.WithRestore:
		if names := restoreDFiles(e.Paths.Clusters + "/" + domain); len(names) > 0 {
			if e.Options.DryRun {
				fmt.Fprintf(stderr, "[bootstrap] --only: restore.d skipped (not applied) — %d file(s) under clusters/%s/restore.d\n", len(names), domain)
			} else {
				warnRestoreDSkipped(stderr, domain, names)
			}
		}
	case e.Options.DryRun:
		// Reported as its own line inside runDryRun, not a bare "not
		// applied" — an operator previewing a bootstrap needs to see
		// what restore.d would actually change, the same as any addon.
		restoreDResult = e.dryRunRestoreD(ctx, domain, kubeconfig)
	default:
		e.restoreD(ctx, domain, kubeconfig)
	}

	if e.Options.DryRun {
		return e.runDryRun(ctx, nodes, base, restoreDResult)
	}
	return e.runDAG(ctx, stderr, nodes, base)
}

// warnRestoreDSkipped is the LOUD form of the --only/restore.d notice,
// printed on a REAL (non-dry) run (item H): skipping restore.d is a DR/
// renewal-posture decision, not a quiet aside — naming an addon with
// --only must never silently leave a wildcard TLS Secret un-restored and
// let its owner ACME-reissue instead, which can hit the Let's Encrypt
// rate limit on a cluster with several such Secrets.
func warnRestoreDSkipped(stderr io.Writer, domain string, names []string) {
	// The marker is coloured on a terminal only: piped stderr is plain text.
	fmt.Fprintf(stderr, "\n%s bootstrap: --only applies WITHOUT restoring restore.d (%d file(s) under clusters/%s/restore.d):\n", ui.For(stderr).Warn("!"), len(names), domain)
	for _, n := range names {
		fmt.Fprintf(stderr, "    %s\n", n)
	}
	fmt.Fprintln(stderr, " if one of these is a wildcard TLS Secret an addon (e.g. cert-manager) would")
	fmt.Fprintln(stderr, " otherwise REUSE, skipping it here means that addon ACME-reissues instead —")
	fmt.Fprintln(stderr, " repeated reissuance can hit the Let's Encrypt rate limit. Pass --with-restore")
	fmt.Fprintln(stderr, " to apply restore.d first.")
}

// boolEnv is "1" for true, "" (unset) for false — the env-sentinel
// convention LOK8S_BOOTSTRAP_DRYRUN/LOK8S_BOOTSTRAP_ALLOW_GENERATORS use.
func boolEnv(b bool) string {
	if b {
		return "1"
	}
	return ""
}

// setEnvScoped sets key to value (or unsets it, for "") for the duration of
// the call, returning a restore func that puts the PRIOR value back (or
// unsets it, if it was never set) — os.Setenv alone would leak the dry-run
// sentinel across sequential Apply calls in the same process.
func setEnvScoped(key, value string) (restore func()) {
	prev, had := os.LookupEnv(key)
	if value == "" {
		os.Unsetenv(key)
	} else {
		os.Setenv(key, value)
	}
	return func() {
		if had {
			os.Setenv(key, prev)
		} else {
			os.Unsetenv(key)
		}
	}
}

// restoreDFiles lists the clusters/<domain>/restore.d/*.sops.yaml file
// names the real run would apply before the DAG.
func restoreDFiles(domainDir string) []string {
	matches, _ := filepath.Glob(filepath.Join(domainDir, "restore.d", "*.sops.yaml"))
	names := make([]string, len(matches))
	for i, m := range matches {
		names[i] = filepath.Base(m)
	}
	return names
}

// loadNodes parses every entry and resolves its addon dir (ejecting a
// framework addon on first use). An empty result (every entry blank) is
// the "nothing to apply" debug line, like the empty-entries return above.
func (e *Engine) loadNodes(stderr io.Writer, domain, kind string, entries []string) ([]*node, error) {
	var nodes []*node
	for _, entry := range entries {
		if entry == "" {
			continue
		}
		parsed, err := ParseEntry(e.Paths, stderr, domain, entry)
		if err != nil {
			return nil, err
		}
		if parsed.Builtin {
			// First use of a framework addon: eject it into the project
			// (default policy) so what this cluster applies is pinned on
			// disk, or serve the embedded copy under --no-eject.
			// The unit is the addon DIR's name, not parsed.Name (an
			// explicit `name:` override renames the entry, not the addon).
			//
			// A dry run NEVER ejects, whatever the project's policy — Peek
			// instead of Resolve: a read-only preview must not plant a new
			// addon directory in the project just because it looked at it.
			// Resolve's ejection is otherwise harmless and idempotent, so a
			// real run keeps it.
			rel := "addons/" + filepath.Base(parsed.Dir)
			resolveAsset := assets.Resolve
			if e.Options.DryRun {
				resolveAsset = assets.Peek
			}
			dir, origin, err := resolveAsset(e.Paths, rel)
			if err != nil {
				return nil, e.errorf("bootstrap: %v", err)
			}
			parsed.Dir = dir
			parsed.Embedded = origin == assets.OriginEmbedded
			parsed.Ejected = origin == assets.OriginEjected
		}
		if !fsutil.DirExists(parsed.Dir) {
			return nil, e.errorf("bootstrap: addon not found: %s (resolved to %s)", entry, parsed.Dir)
		}
		nodes = append(nodes, &node{entry: parsed, deps: map[int]bool{}})
	}
	if len(nodes) == 0 {
		ui.DebugTo(stderr, "%s", nothingToApplyDebug(domain, kind))
	}
	return nodes, nil
}

// planDAG resolves the entries' names and edges in place and rejects a
// cycle (bash: the name index, edge and Kahn blocks of bootstrap::apply).
func planDAG(stderr io.Writer, nodes []*node) error {
	// name → indices sharing it (a multimap). Handling depends on WHY it
	// collides and whether anything references it:
	//   • an explicit name: on a colliding entry               → hard error
	//   • a basename/map-key collision referenced by dependsOn → hard error
	//   • a basename/map-key collision NOTHING dependsOn       → warn
	//     (last-wins), so a barrier-only config with colliding basenames
	//     still applies.
	name2idxs := map[string][]int{}
	var nameOrder []string
	for i, nd := range nodes {
		if _, seen := name2idxs[nd.entry.Name]; !seen {
			nameOrder = append(nameOrder, nd.entry.Name)
		}
		name2idxs[nd.entry.Name] = append(name2idxs[nd.entry.Name], i)
	}
	for _, nd := range nodes {
		if !nd.entry.Explicit {
			continue
		}
		if share := name2idxs[nd.entry.Name]; len(share) > 1 {
			return planError(stderr, "bootstrap: duplicate entry name '%s' — name: must be unique (%d entries share it)", nd.entry.Name, len(share))
		}
	}

	// Effective dependency edges (child depends on parent). Three unioned
	// sources: explicit dependsOn; every wait-gate positionally before i;
	// and, for a wait-gate itself, ALL entries before it.
	for i, nd := range nodes {
		for _, dname := range nd.entry.Deps {
			if dname == "" {
				continue
			}
			cand := name2idxs[dname]
			if len(cand) == 0 {
				return planError(stderr, "bootstrap: '%s': dependsOn: unknown entry '%s'", nd.entry.Name, dname)
			}
			// A reference that resolves to a COLLIDED name is ambiguous —
			// error (the warn-only path is reserved for collisions nobody
			// dependsOn).
			if len(cand) > 1 {
				return planError(stderr, "bootstrap: '%s': dependsOn: ambiguous entry '%s' (%d entries share it — set an explicit name:)", nd.entry.Name, dname, len(cand))
			}
			nd.deps[cand[0]] = true
		}
		for g := range i {
			if nodes[g].entry.Wait {
				nd.deps[g] = true
			}
			if nd.entry.Wait {
				nd.deps[g] = true
			}
		}
	}

	// Collisions still standing here are basename/map-key clashes that
	// NOTHING dependsOn — warn (last-wins), it must NOT break a
	// barrier-only config that happens to reuse a basename.
	for _, cn := range nameOrder {
		if ids := name2idxs[cn]; len(ids) > 1 {
			ui.WarnTo(stderr, "bootstrap: duplicate entry name '%s' — %d entries share it; a dependsOn on it would be ambiguous (set an explicit name:)", cn, len(ids))
		}
	}

	return checkCycle(stderr, nodes, deriveEdges(nodes))
}

// deriveEdges derives, from each node's deps set, the per-entry effective
// deps, the dep-target flag and the reverse adjacency (used by the cycle
// check, the runner and the --only subset), returning the in-degrees.
func deriveEdges(nodes []*node) []int {
	indeg := make([]int, len(nodes))
	for i, nd := range nodes {
		for pi := range nd.deps {
			nd.edeps = append(nd.edeps, pi)
			nodes[pi].isTarget = true
			nodes[pi].dependents = append(nodes[pi].dependents, i)
			indeg[i]++
		}
	}
	return indeg
}

// checkCycle is the cycle detection (Kahn): peel off in-degree-0 nodes;
// anything left sits in (or behind) a cycle — which would deadlock the
// runner. Fail fast with the offending names.
func checkCycle(stderr io.Writer, nodes []*node, indeg []int) error {
	n := len(nodes)
	kahn := append([]int{}, indeg...)
	var queue []int
	for i := range n {
		if kahn[i] == 0 {
			queue = append(queue, i)
		}
	}
	processed := 0
	for head := 0; head < len(queue); head++ {
		u := queue[head]
		processed++
		for _, v := range nodes[u].dependents {
			kahn[v]--
			if kahn[v] == 0 {
				queue = append(queue, v)
			}
		}
	}
	if processed < n {
		var cyc []string
		for i := range n {
			if kahn[i] > 0 {
				cyc = append(cyc, nodes[i].entry.Name)
			}
		}
		return planError(stderr, "bootstrap: dependsOn: cycle detected (%s)", strings.Join(cyc, " "))
	}
	return nil
}

// planError is Engine.errorf for the plan (no engine state needed).
func planError(stderr io.Writer, format string, a ...any) error {
	ui.ErrorTo(stderr, format, a...)
	return ui.Handled(fmt.Errorf(format, a...))
}

// lockedWriter is a writer that many goroutines share: each Write holds
// the lock, so that two lines do not mix.
type lockedWriter struct {
	mu sync.Mutex
	w  io.Writer
}

func (l *lockedWriter) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.w.Write(p)
}

// Style is the style of the writer that l wraps (ui.Styler): on a
// terminal, a line that the scheduler or a job writes to l (Job.Live)
// keeps its colour, and a pipe or a buffer stays plain. The buffer of a
// background job (node.buf) stays plain on a terminal too: the reap reads
// its text to park the entry, and kapply.RenderCaptured prints its lines
// dimmed, as one block. The bash twin does the same: a worker writes to a
// file, so its [warn] lines have no colour.
func (l *lockedWriter) Style() ui.Style { return ui.For(l.w) }

// finished is one reaped background apply.
type finished struct {
	idx int
	rc  int
}

// runDAG launches every entry whose deps are done, up to the cap, and
// reaps them (bash: the runner loop of bootstrap::apply).
//
// TERMINATION: every iteration either launches an entry, reaps an
// in-flight one, resolves the parked set, or (nothing in flight after a
// full launch pass, nothing parked) breaks — so it can't hang.
func (e *Engine) runDAG(ctx context.Context, stderr io.Writer, nodes []*node, base Job) error {
	sched := &schedule{nodes: nodes, forceEnv: os.Getenv("LOK8S_FORCE_RECREATE") != ""}
	// live is stderr for the jobs too (Job.Live): one lock for the lines of
	// the jobs and of this loop.
	live := &lockedWriter{w: stderr}
	stderr = live
	done := make(chan finished, len(nodes))
	inflight := 0
	apply := e.applyOneFn()
	launch := func(i int) {
		nd := nodes[i]
		nd.started = true
		nd.buf = &bytes.Buffer{}
		nd.priv = &bytes.Buffer{}
		// wait: true GATES run through the SAME background path as
		// everything else — the barrier is enforced by DAG edges, NOT
		// by foreground execution. Immutable/terminating heal is
		// uniform: kapply errors under the non-interactive job, the
		// reap PARKS the entry, and the drain point batch-heals.
		job := base
		job.Name, job.Dir, job.Inline, job.EnvLines = nd.entry.Name, nd.entry.Dir, nd.entry.Inline, nd.entry.EnvLines
		job.Wait = sched.wait(nodes, i)
		job.Force, job.NonInteractive = sched.forceEnv, true
		job.Private, job.Live = nd.priv, live
		job.hooksGone = &nd.hooksGone
		buf := nd.buf
		go func() {
			rc := apply(ctx, job, buf, buf)
			done <- finished{i, rc}
		}()
		inflight++
	}

	for {
		// Launch phase: every not-yet-started, not-skipped entry whose
		// effective deps have all COMPLETED, capped at maxParallel
		// concurrent.
		for i := 0; i < len(nodes) && inflight < maxParallel(); i++ {
			if nodes[i].ready(nodes) {
				launch(i)
			}
		}

		// Nothing in flight after a full launch pass → everything left is
		// completed or skipped — UNLESS entries parked on an
		// immutable/terminating conflict. Resolve those (batch heal) at
		// this quiescent drain point, where the scheduler owns the tty for
		// a single prompt, then loop: resolving a parked entry completes
		// it, unblocking dependents the next launch pass picks up.
		if inflight == 0 {
			if len(sched.parked) == 0 {
				break
			}
			e.resolveParked(ctx, sched, nodes, base)
			continue
		}

		// A cancelled context (SIGINT) ends the run here; the in-flight
		// applies stop on their own through the same context, and the
		// buffered channel lets their goroutines finish. An apply that
		// finished because of the cancel can land on done first (select
		// picks at random when both are ready), so the cancel is checked
		// again after the receive: a cancelled run always reports
		// ctx.Err(), never a failed entry.
		var f finished
		select {
		case f = <-done:
			if ctx.Err() != nil {
				return ctx.Err()
			}
		case <-ctx.Done():
			return ctx.Err()
		}
		inflight--
		e.reap(stderr, sched, nodes, f)
	}

	// Non-zero if anything failed OR was skipped behind a failure; 0 only
	// when every entry completed cleanly (skips only ever come from
	// skipDependents, whose both call sites set overallRC first). Bash
	// returns a bare 1 here — the per-entry errors already told the story,
	// so the error carries no extra output.
	if sched.overallRC != 0 {
		return ErrEntriesFailed
	}
	return nil
}

// ready reports a not-yet-started, not-skipped entry whose effective deps
// have all COMPLETED.
func (nd *node) ready(nodes []*node) bool {
	if nd.started || nd.skipped {
		return false
	}
	for _, d := range nd.edeps {
		if !nodes[d].completed {
			return false
		}
	}
	return true
}

// reap accounts one finished background apply: parks it on an
// immutable/terminating conflict, else completes it and flushes its
// buffered output, skipping its dependents when it failed.
func (e *Engine) reap(stderr io.Writer, sched *schedule, nodes []*node, f finished) {
	nd := nodes[f.idx]
	out := nd.buf.String()
	// priv is the kubectl output of the entry's apply passes: read to park
	// and to count, never printed (it can quote a value of the manifest).
	// The classification reads it and the printed buffer, which holds the
	// kubectl output too under LO_SHOW_SENSITIVE_OUTPUT=1.
	priv := ""
	if nd.priv != nil {
		priv = nd.priv.String()
	}
	classify := priv + "\n" + out
	// PARK check FIRST. A background kapply runs non-interactive, so on
	// an immutable/terminating conflict it can't prompt — it errors and
	// the kubectl output names the conflict. Detect that pair and PARK
	// the entry: record it for the drain-point batch heal and DON'T
	// complete it / DON'T OR overall rc.
	if f.rc != 0 && (kapply.ImmutableRe.MatchString(classify) || kapply.TerminatingRe.MatchString(classify)) {
		sched.parked = append(sched.parked, f.idx)
		// Harvest the namespaces this conflict would force-finalize
		// BEFORE the buffered output is discarded — the drain prompt
		// has to name them. Same extractor the terminating heal acts
		// on, so the prompt cannot name a different set than the heal
		// destroys.
		for _, ns := range kapply.TerminatingNamespaces(classify) {
			if !slices.Contains(sched.parkedNS, ns) {
				sched.parkedNS = append(sched.parkedNS, ns)
			}
		}
		// Print the entry's block NOW (we own the foreground): its fixed
		// lines name the entry and the exit code, and say how to see the
		// kubectl output (it stays private).
		kapply.RenderCaptured(e.stdout(), nd.entry.Name, 1, strings.NewReader(kapply.CountedLines(priv)+out))
		fmt.Fprintf(stderr, "\033[33m⏸\033[0m %s \033[2m· needs recreate (immutable/terminating) — will confirm at the end\033[0m\n", nd.entry.Name)
		nd.buf, nd.priv = nil, nil
		return
	}
	nd.completed = true
	sched.done++
	jrc := 0
	if f.rc != 0 {
		sched.overallRC = 1
		jrc = 1
	}
	// Flush this entry's buffered output as ONE de-interleaved block,
	// now that we own the foreground: collapsed on success, errors
	// surfaced on failure. The count comes from the private kubectl
	// output (its <type>/<name> lines only, which RenderCaptured counts
	// and never prints). Under DEBUG (lo -v): honor kapply's "print
	// everything, don't aggregate" contract — still de-interleaved,
	// but verbatim: the printed buffer only (kapply's [debug] line
	// carries the exit code and the count), never the private output.
	if os.Getenv("DEBUG") != "" {
		_, _ = io.Copy(e.stdout(), strings.NewReader(out))
	} else {
		kapply.RenderCaptured(e.stdout(), nd.entry.Name, jrc, strings.NewReader(kapply.CountedLines(priv)+out))
	}
	nd.buf, nd.priv = nil, nil
	// iff this entry FAILED, skip only its transitive dependents (they
	// would fail behind the broken dep). A failure no longer stops the
	// world.
	if jrc != 0 {
		e.skipDependents(stderr, nodes, f.idx)
	}
}

// ErrEntriesFailed is Apply's bare non-zero exit (bash: `return 1` at the
// bottom of bootstrap::apply — the per-entry errors were already printed).
var ErrEntriesFailed = ui.Handled(errors.New("bootstrap: one or more entries failed or were skipped"))

// schedule is the run-scoped scheduler state (bash: the _BS_* globals,
// reset at the top of every run — Go scopes them per call instead).
type schedule struct {
	nodes     []*node
	done      int
	overallRC int
	parked    []int
	parkedNS  []string
	forceEnv  bool
}

// wait: readiness wait IFF something needs this entry Ready — a
// dep-target or a wait-gate. A pure leaf gets false → applyOne skips
// WaitReady (the point of the scheduler refactor).
func (s *schedule) wait(nodes []*node, i int) bool {
	return nodes[i].isTarget || nodes[i].entry.Wait
}

// skipDependents BFSes the reverse-adjacency (parent → children) from the
// failed entry and adds every not-yet-accounted dependent to the skip set,
// logging the cause (bash: bootstrap::_skip_dependents). The cause reported
// is the ORIGINAL failed entry's name, propagated to the whole invalidated
// subtree. stderr is the stderr of the run (runDAG: the lockedWriter that
// the jobs share).
func (e *Engine) skipDependents(stderr io.Writer, nodes []*node, failed int) {
	cause := nodes[failed].entry.Name
	queue := []int{failed}
	for head := 0; head < len(queue); head++ {
		u := queue[head]
		for _, c := range nodes[u].dependents {
			if nodes[c].skipped { // already skipped (visited)
				continue
			}
			if nodes[c].completed { // already completed — leave it
				continue
			}
			nodes[c].skipped = true
			ui.WarnTo(stderr, "bootstrap: skipping '%s' — a dependency failed (%s)", nodes[c].entry.Name, cause)
			queue = append(queue, c)
		}
	}
}

// interactive is the batched-prompt tty gate (bash: bootstrap::_interactive
// — interactive iff both std fds are terminals AND /dev/tty is usable).
func (e *Engine) interactive() bool {
	if e.Interactive != nil {
		return e.Interactive()
	}
	for _, f := range []*os.File{os.Stdin, os.Stdout} {
		fi, err := f.Stat()
		if err != nil || fi.Mode()&os.ModeCharDevice == 0 {
			return false
		}
	}
	tty, err := os.OpenFile("/dev/tty", os.O_RDWR, 0)
	if err != nil {
		return false
	}
	_ = tty.Close()
	return true
}

func (e *Engine) askPrompt(prompt string) bool {
	if e.Ask != nil {
		return e.Ask(prompt)
	}
	tty, err := os.OpenFile("/dev/tty", os.O_RDWR, 0)
	if err != nil {
		return false
	}
	defer func() { _ = tty.Close() }()
	fmt.Fprint(tty, prompt)
	buf := make([]byte, 64)
	nRead, err := tty.Read(buf)
	if err != nil || nRead == 0 {
		return false
	}
	ans := strings.TrimSpace(string(buf[:nRead]))
	return strings.HasPrefix(ans, "y") || strings.HasPrefix(ans, "Y")
}

// RecreatePrompt composes the batched recreate prompt (bash:
// bootstrap::_recreate_prompt). Split out because this text IS the safety
// control — the single consent gate for every heal in the batch — so it has
// to be assertable rather than buried in a tty write.
//
// The prompt REPLACES kapply's pointed per-object confirms for accepted
// entries (they re-apply under force, which returns 0 from both the
// sealed-Secret and the ns-finalize confirm without asking). Everything
// those confirms would have said must therefore be said here, or it is not
// said at all.
func RecreatePrompt(count int, list string, stuckNS []string) string {
	var b strings.Builder
	fmt.Fprintf(&b, "\n\033[33m?\033[0m bootstrap: %d addon(s) need recreate to reconcile (immutable/terminating):%s\n", count, list)
	b.WriteString(" recreate them? deletes + recreates the blocked object(s) (restarts pods);\n")
	b.WriteString(" \033[31m!\033[0m any SEALED Secret among them is RE-KEYED by this.\n")
	// The namespace case is strictly worse than a re-key: accepting
	// force-finalizes these via the raw /finalize API, which COMPLETES
	// their deletion — everything still inside dies with them. One accept
	// at an earlier prompt that did NOT name the namespaces destroyed live
	// cluster data, hence the explicit list. Only printed when there ARE
	// such namespaces: a warning that shows up every time is one nobody
	// reads by the third time.
	if len(stuckNS) > 0 {
		fmt.Fprintf(&b, " \033[31m!!\033[0m %d namespace(s) stuck Terminating will be FORCE-FINALIZED:\n", len(stuckNS))
		for _, ns := range stuckNS {
			fmt.Fprintf(&b, "      %s\n", ns)
		}
		b.WriteString(" \033[31m!!\033[0m that COMPLETES their deletion — EVERY object still in them is\n")
		b.WriteString("      DESTROYED IRREVERSIBLY (volume data, runtime-minted Secrets, buckets).\n")
	}
	b.WriteString(" [y/N] ")
	return b.String()
}

// resolveParked batch-heals the entries parked on an immutable/terminating
// conflict (bash: bootstrap::_resolve_parked). Called at the quiescent
// drain point (nothing in flight), so the scheduler owns /dev/tty for a
// SINGLE prompt covering ALL parked entries.
//
// Decision: --force / --force-recreate auto-accepts; else an interactive
// tty gets ONE y/N; else fail-fast per entry with actionable guidance.
// Accepted entries are re-applied FOREGROUND with force so kapply deletes +
// recreates the blocked object; each is then marked completed (unblocking
// dependents on the next launch pass) or, on failure, fails + skips its
// dependents.
func (e *Engine) resolveParked(ctx context.Context, s *schedule, nodes []*node, base Job) {
	parked := s.parked
	stuckNS := s.parkedNS
	s.parked = nil
	s.parkedNS = nil

	var list strings.Builder
	for _, pi := range parked {
		list.WriteString(" " + nodes[pi].entry.Name)
	}

	accept := false
	if s.forceEnv {
		accept = true // --force / --force-recreate → no prompt, just heal
	} else if e.interactive() {
		accept = e.askPrompt(RecreatePrompt(len(parked), list.String(), stuckNS))
	}

	apply := e.applyOneFn()
	for _, pi := range parked {
		nd := nodes[pi]
		if accept {
			job := base
			job.Name, job.Dir, job.Inline, job.EnvLines = nd.entry.Name, nd.entry.Dir, nd.entry.Inline, nd.entry.EnvLines
			// Same readiness rule as the launch loop: wait IFF a dep-target
			// or a wait-gate.
			job.Wait = nd.isTarget || nd.entry.Wait
			job.Force = true
			job.hooksGone = &nd.hooksGone
			rc := apply(ctx, job, e.stdout(), e.stderr())
			nd.completed = true
			s.done++
			if rc != 0 {
				s.overallRC = 1
				e.skipDependents(e.stderr(), nodes, pi)
			} else {
				fmt.Fprintf(e.stderr(), "\033[32m✓\033[0m %s \033[2m· recreated\033[0m\n", nd.entry.Name)
			}
		} else {
			// Declined (or non-interactive with no --force): announce WHY +
			// how to fix, then mark completed + skip its dependents (a
			// failed heal fails the entry).
			nd.completed = true
			s.done++
			s.overallRC = 1
			ui.ErrorTo(e.stderr(), "bootstrap: %s needs recreate (immutable/terminating) — re-run with --force (or --force-recreate) to auto-recreate, or resolve by hand", nd.entry.Name)
			e.skipDependents(e.stderr(), nodes, pi)
		}
	}
}

// hostedGate probes a hosted cluster before applying (bash: the hosted gate
// block in bootstrap::apply). Two things make a hosted apply pointless
// right now, and they need DIFFERENT messages (conflating them sends users
// chasing the wrong fix):
//  1. The default hosted kubeconfig is OIDC/kubelogin — headless kubectl
//     fails outright. That is an AUTH/reachability problem, not "no
//     workers".
//  2. A CP-only cluster (no Ready workers yet) can't run addon workloads
//     and wait-gated entries would hang.
//
// Both skip WITHOUT failing the provision (proceed=false, err=nil).
func (e *Engine) hostedGate(ctx context.Context, domain, kubeconfig string) (bool, error) {
	stderr := e.stderr()
	var out strings.Builder
	// Bounded: kubectl's default request timeout is unlimited — a transient
	// API problem must not stall the provisioning path.
	err := e.Runner.Run(ctx, execx.Cmd{
		Name:   "kubectl",
		Args:   []string{"--kubeconfig", kubeconfig, "--request-timeout=15s", "get", "nodes", "--no-headers"},
		Stdout: &out, Stderr: &out,
	})
	if err != nil {
		fmt.Fprintf(stderr, "[bootstrap] hosted %s: cannot reach the cluster with %s\n", domain, kubeconfig)
		fmt.Fprintln(stderr, "[bootstrap] the default hosted kubeconfig is OIDC (kubelogin + a browser sign-in) — install the")
		fmt.Fprintln(stderr, "[bootstrap] kubelogin plugin and run interactively, then re-run 'lo provision' or 'lo bootstrap'.")
		fmt.Fprintf(stderr, "[bootstrap] bootstrap addons NOT applied. (kubectl: %s)\n", firstLine(out.String()))
		return false, nil
	}
	// Ready may read "Ready" or "Ready,SchedulingDisabled" — match the
	// prefix. Control-plane-ROLE nodes don't count as workers (KKP-hosted
	// user clusters register none — the CP runs as pods on the platform
	// seed — but other hosted shapes might, and the message says "workers").
	ready := 0
	for line := range strings.SplitSeq(out.String(), "\n") {
		fields := strings.Fields(line)
		if len(fields) < 3 {
			continue
		}
		status, roles := fields[1], fields[2]
		if (status == "Ready" || strings.HasPrefix(status, "Ready,")) &&
			!strings.Contains(roles, "control-plane") && !strings.Contains(roles, "master") {
			ready++
		}
	}
	if ready == 0 {
		fmt.Fprintf(stderr, "[bootstrap] hosted %s: control plane is up but has no Ready workers yet —\n", domain)
		fmt.Fprintln(stderr, "[bootstrap] skipping bootstrap addons; re-run 'lo provision' (or 'lo bootstrap') after workers join.")
		return false, nil
	}
	fmt.Fprintf(stderr, "[bootstrap] hosted %s: %d Ready worker(s) — applying bootstrap addons\n", domain, ready)
	return true, nil
}

func firstLine(s string) string {
	line, _, _ := strings.Cut(s, "\n")
	return line
}

// kindOf gives the kind of the run: e.Kind when the caller read it, else
// the kind of the spec file through domain.SpecDriver, the one reader of
// the kind (bash: the read of the kind in bootstrap::preflight and
// bootstrap::apply). No kind and a kind that is not a bare driver name
// (domain.ErrNoDriver, domain.ErrMalformedDriver; bash rc 1 and rc 2) give
// "": the kind then only selects the values of the driver and its default
// entries (the two dispatches refuse such a spec before the bootstrap).
// Any other error stops the run with the line of bash rc 3. SpecDriver has
// no such error today, so this branch only keeps a new error from reading
// as no kind.
func (e *Engine) kindOf(clusterYAML string) (string, error) {
	if e.Kind != "" {
		return e.Kind, nil
	}
	kind, err := domainpkg.SpecDriver(clusterYAML, "")
	switch {
	case err == nil:
		return kind, nil
	case errors.Is(err, domainpkg.ErrNoDriver), errors.Is(err, domainpkg.ErrMalformedDriver):
		return "", nil
	}
	return "", e.errorf("bootstrap: failed to read %s", clusterYAML)
}

// readProviderHosting reads spec.provider.name and spec.kubehz.hosting
// (default self) of the spec file. A file that lo cannot read or that does
// not parse is an error (bash: the yq reads of bootstrap::apply fail).
func readProviderHosting(clusterYAML string) (provider, hosting string, err error) {
	raw, err := os.ReadFile(clusterYAML)
	if err != nil {
		return "", "", err
	}
	var root yaml.Node
	if err := yaml.Unmarshal(raw, &root); err != nil {
		return "", "", err
	}
	hosting = "self"
	spec := yqsem.MapGet(yqsem.Deref(&root), "spec")
	if pn := yqsem.MapGet(yqsem.MapGet(spec, "provider"), "name"); pn != nil && pn.Kind == yaml.ScalarNode && pn.Tag != "!!null" {
		provider = pn.Value
	}
	if hn := yqsem.MapGet(yqsem.MapGet(spec, "kubehz"), "hosting"); hn != nil && hn.Kind == yaml.ScalarNode && hn.Tag != "!!null" && hn.Value != "" {
		hosting = hn.Value
	}
	return provider, hosting, nil
}

// exportAPIEndpoint parses the kubeconfig's first cluster server URL into
// LOK8S_USER_API_HOST/PORT (bash: the API-endpoint export block).
func exportAPIEndpoint(stderr io.Writer, kubeconfig string) {
	raw, err := os.ReadFile(kubeconfig)
	if err != nil {
		return
	}
	var doc struct {
		Clusters []struct {
			Cluster struct {
				Server string `yaml:"server"`
			} `yaml:"cluster"`
		} `yaml:"clusters"`
	}
	if yaml.Unmarshal(raw, &doc) != nil || len(doc.Clusters) == 0 {
		return
	}
	hostport := doc.Clusters[0].Cluster.Server
	hostport = strings.TrimPrefix(hostport, "https://")
	hostport = strings.TrimPrefix(hostport, "http://")
	if hostport == "" {
		return
	}
	host, port, found := strings.Cut(hostport, ":")
	if !found || port == "" {
		port = "6443"
	}
	os.Setenv("LOK8S_USER_API_HOST", host)
	os.Setenv("LOK8S_USER_API_PORT", port)
	ui.DebugTo(stderr, "bootstrap: API endpoint %s:%s (for addon envsubst)", host, port)
}
