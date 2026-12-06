package bootstrap

import (
	"context"
	"fmt"
	"io"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"time"

	"github.com/kernpilot/lok8s/internal/addons"
	"github.com/kernpilot/lok8s/internal/build"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/kapply"
	"github.com/kernpilot/lok8s/internal/ui"
)

// raceRe: transient race between an addon's controllers and the resources
// they own. Three symptoms: "ensure CRDs are installed first" and "no
// matches for kind" / "resource mapping not found" (a CR applied before its
// CRD is Established), and "failed calling webhook" (a CR applied before
// its validating/mutating webhook is serving) — bash: the _race regex in
// bootstrap::_apply_one.
var raceRe = regexp.MustCompile(`ensure CRDs are installed first|failed calling webhook|no matches for kind|resource mapping not found`)

// applyOne applies ONE resolved bootstrap entry (bash:
// bootstrap::_apply_one): the hosted platform-owned skip, the KubeOne
// cilium/ccm skip, addons.Render (value-stacking + kustomize build +
// envsubst), the kapply apply, the immutable/terminating fail-fast, the
// CRD/webhook race-retry (the 6-retry class), and — only when job.Wait
// is non-empty — the post-apply WaitReady. Returns 0 on success, 1 on an
// unrecoverable render/apply error. Before the apply, lo leaves out the
// Helm hooks that it never runs (helmhooks.go), and the check of the field
// managers (clientside.go) names each live object whose fields a
// client-side writer owns, or leaves it out (--skip-client-side-owned).
// Then a server dry run checks what the apply sends, and lo deletes the
// live copies of the Helm hooks that it creates again and that the check
// did not leave out. After an apply that worked, the check names the
// labels and annotations that the apply dropped.
//
// The bash MUST-run-in-a-subshell rule (KAPPLY_LAST_OUTPUT isolation across
// concurrent jobs) maps to the Applier being function-local here: each
// invocation owns its own output state, so concurrent goroutines never race.
func (e *Engine) applyOne(ctx context.Context, job Job, stdout, stderr io.Writer) int {
	if reason, skip := e.skipReason(job); skip {
		fmt.Fprintln(stderr, reason)
		return 0
	}
	// An entry's env: may not set lo's own orchestration or safety
	// variables (LOK8S_BOOTSTRAP_*, BOOTSTRAP_*, bootstrap_*, PATH_SECRETS,
	// KUBECONFIG, KUSTOMIZE_PLUGIN_HOME, HELM_PLUGINS): an entry error, on a
	// real run as on a dry run, checked before the render reads the entry.
	env := jobEnv(job)
	if v := addons.ProtectedEnvOverride(env); v != "" {
		ui.ErrorTo(stderr, "bootstrap: %s: env: may not set %s (reserved for lo)", job.Name, v)
		return 1
	}

	// Render via the canonical khelm path (value-stacking + kustomize build
	// + envsubst) — the SAME addons.Render the KubeOne driver stages addons
	// with.
	ui.DebugTo(stderr, "bootstrap: rendering %s", job.Name)
	rendered, err := addons.Render(ctx, e.Paths, e.Runner, stderr, job.Dir, job.Kind, job.Provider, job.Inline, env)
	if err != nil {
		ui.ErrorTo(stderr, "bootstrap: render failed for %s", job.Name)
		return 1
	}
	// The apply guard: a render with a keys-only Secret (lo build
	// --keys-only output saved as an addon resource, or a marker that the
	// entry adds) is not applied: each value in the cluster would become
	// empty. Every apply of the bootstrap (lo up, lo provision, lo
	// bootstrap) passes here.
	if build.RefuseKeysOnlyStream(stderr, "bootstrap", job.Name, []byte(rendered)) != nil {
		return 1
	}

	applier := e.newApplier(job, stdout, stderr)
	kcFlags := []string{"--kubeconfig", job.Kubeconfig}

	// The Helm hooks of the render (helmhooks.go): lo deletes the live
	// copies of the hooks of an install or an upgrade, so that the apply
	// creates them again, and leaves out the hooks of a test, a delete or a
	// rollback. An entry with no hook gets no read and no line, and applies
	// the render as before. From here on, the entry applies and waits for
	// plan.manifest: the render without the hooks that lo leaves out.
	plan, ok := planHooks(stderr, job.Name, rendered)
	if !ok {
		return 1
	}
	// counts prints the line of the counts of the hooks: only when the
	// entry did not fail, after the apply.
	counts := func() {
		if len(plan.recreate)+len(plan.leftOut) > 0 {
			fmt.Fprintln(stderr, hookCountsText(job.Name, plan))
		}
	}
	if len(plan.leftOut) > 0 && strings.TrimSpace(plan.manifest) == "" {
		counts()
		ui.DebugTo(stderr, "bootstrap: %s: nothing is left to apply", job.Name)
		return e.waitAsked(ctx, job, applier, plan.manifest, kcFlags, stderr)
	}

	// The check of the field managers runs before the first delete of a
	// hook: --skip-client-side-owned takes an object of a client-side
	// writer out of the apply, and lo then deletes no live copy of it.
	csa, ok := e.clientSideBefore(ctx, stderr, job.Name, job.Kubeconfig, plan.manifest)
	if !ok {
		return 1
	}
	if csa.readFailed != 0 {
		ui.WarnTo(stderr, "%s", csaReadFailedText(job.Name, csa.readFailed))
	}
	plan.recreate = slices.DeleteFunc(plan.recreate, func(l string) bool { return slices.Contains(csa.dropped, l) })
	target := hookTarget{entry: job.Name, kubeconfig: job.Kubeconfig, rendered: rendered, manifest: csa.manifest, stderr: stderr, live: job.Live,
		checked: e.Options.SkipClientSideOwned, snapshot: csa.live, force: applier.ForceRecreate, gone: job.hooksGone}
	// heal: with a dry run (lo deletes a copy of a hook), the heal of the
	// apply recreates only the objects whose new copy the dry run checked
	// (kapply.Applier.HealScope); with no dry run, nil keeps each object
	// with the kind and the name of an immutable-field error.
	loss, heal, ok := e.recreateHooks(ctx, target, plan)
	applier.HealScope = heal
	// fail ends an entry that fails after its first delete: the [error]
	// line names the live copies of its hooks that are gone or can be
	// gone, on the stderr of the run (Job.Live), as the line of each
	// delete. From the apply on (loss.applied), the line names them as
	// copies that can be missing: the apply can have created them again.
	fail := func() int {
		if !loss.empty() {
			ui.ErrorTo(target.liveOut(), "%s", hookGoneText(job.Name, loss))
		}
		return 1
	}
	if !ok {
		return fail()
	}
	manifest := csa.manifest
	if strings.TrimSpace(manifest) == "" {
		counts()
		ui.DebugTo(stderr, "bootstrap: %s: nothing is left to apply", job.Name)
		return e.waitAsked(ctx, job, applier, plan.manifest, kcFlags, stderr)
	}

	// Apply with server-side + CRD retry. The applier heals immutable /
	// stuck-Terminating conflicts (interactive prompt, or force-recreate),
	// and passes CRD-not-installed / webhook-not-ready errors through
	// unchanged so the transient-race retry below still fires.
	loss.applied = true
	out, rc := applier.Apply(ctx, job.Name, manifest, kcFlags...)

	// Unrecoverable conflict that wasn't healed (declined the prompt, or
	// non-interactive without force-recreate) — fail fast rather than
	// "succeeding" and letting the next `lo up` / Tilt loop hit the same
	// wall.
	if rc != 0 && (kapply.ImmutableRe.MatchString(out) || kapply.TerminatingRe.MatchString(out)) {
		ui.ErrorTo(stderr, "bootstrap: %s has objects blocked by an immutable/terminating conflict — see above (try: lo up --force-recreate)", job.Name)
		return fail()
	}

	// Generic apply failure: non-zero and the output matches NEITHER an
	// immutable/terminating conflict (handled above) NOR the transient
	// CRD/webhook race (retried below). Fail rather than silently
	// "succeeding".
	if rc != 0 && !raceRe.MatchString(out) {
		ui.ErrorTo(stderr, "bootstrap: %s apply failed (rc=%d) — see above", job.Name, rc)
		return fail()
	}

	if raceRe.MatchString(out) {
		ui.DebugTo(stderr, "bootstrap: %s hit a CRD/webhook race — settling deps before retry", job.Name)
		// (1) CRDs must be Established before their CRs resolve.
		_ = kapply.Run("CRDs established", stdout, stderr, func(o, eo io.Writer) error {
			return e.Runner.Run(ctx, execx.Cmd{
				Name: "kubectl",
				Args: append(append([]string{}, kcFlags...),
					"wait", "--for=condition=Established", "crd", "--all", "--timeout=60s"),
				Stdout: o, Stderr: eo,
			})
		})
		// (2) The KEY wait the old single-retry skipped: this addon's own
		// webhook/controller Deployments must be Available before the
		// resources they validate will apply. Wait on THIS addon's
		// rendered workloads.
		_ = applier.WaitReady(ctx, job.Name, 120, plan.manifest, kcFlags...)
		// (3) Retry with backoff to absorb the brief gap between a webhook
		// Deployment going Available and its Service endpoints being Ready.
		const maxRetries = 6
		delay := 3
		retryRC := 1
		for attempt := 1; attempt <= maxRetries; attempt++ {
			label := fmt.Sprintf("%s (retry %d/%d)", job.Name, attempt, maxRetries)
			out, retryRC = applier.Apply(ctx, label, manifest, kcFlags...)
			if retryRC == 0 && !raceRe.MatchString(out) {
				break
			}
			if e.sleep(ctx, time.Duration(delay)*time.Second) != nil {
				return fail()
			}
			if delay < 15 {
				delay += 3
			}
		}
		if retryRC != 0 || raceRe.MatchString(out) {
			ui.ErrorTo(stderr, "bootstrap: %s still failing after %d retries — CRDs/webhook not ready (see above)", job.Name, maxRetries)
			return fail()
		}
	}

	counts()
	e.clientSideAfter(ctx, stderr, job.Name, job.Kubeconfig, csa)
	return e.waitAsked(ctx, job, applier, plan.manifest, kcFlags, stderr)
}

// waitAsked is the health wait after the apply. It runs only when the
// scheduler asks (Wait set): when something depends on THIS entry being
// Ready, a dep-target or a wait-gate. A pure leaf skips it. A timeout is a
// warning, not a failure: the caller decides. Returns 0. The bash twin:
// bootstrap::_wait_asked.
func (e *Engine) waitAsked(ctx context.Context, job Job, applier *kapply.Applier, rendered string, kcFlags []string, stderr io.Writer) int {
	if job.Wait {
		ui.DebugTo(stderr, "bootstrap: waiting for %s workloads to become ready", job.Name)
		_ = applier.WaitReady(ctx, job.Name, 180, rendered, kcFlags...)
	}
	return 0
}

// jobEnv parses the job's env overrides. They reach the render's processes
// only, never lo's own state (bash: addons::render passes them to kustomize
// and envsubst, never to the orchestration shell). Name the keys
// LOK8S_USER_*/LOK8S_SPEC_* — the same convention the addons reference;
// other names are passed to the render process but not
// envsubst-whitelisted.
func jobEnv(job Job) map[string]string {
	return EnvMap(job.EnvLines)
}

// EnvMap parses the KEY=value lines of an entry's env (Entry.EnvLines) into
// the map that addons.Render takes. `lo doctor` renders an entry with it as
// the bootstrap does.
func EnvMap(lines string) map[string]string {
	env := map[string]string{}
	if lines == "" {
		return env
	}
	for kv := range strings.SplitSeq(lines, "\n") {
		if kv == "" {
			continue
		}
		k, v, _ := strings.Cut(kv, "=")
		env[k] = v
	}
	return env
}

// skipReason decides whether the entry is left alone, and names why (the
// stderr line of the real run). Shared by the apply and the dry run, so the
// dry run reports exactly what the real run would not touch.
//
// HOSTED clusters: the CNI + cloud integration belong to the PLATFORM —
// the hosted control plane manages cilium as a system application in the
// user cluster and runs the cloud integration on its side. Unconditional
// (not existence-gated): even mid-install, bootstrapping our own copy
// would fight the platform for ownership of the datapath. The list lives
// in PlatformOwned — one place to extend.
//
// KubeOne applies cilium + the hcloud CCM itself during `kubeone apply`
// (rendered custom addons) to break the cni:external deadlock. On a FULL
// provision that reconcile has just run — re-applying here would steal
// SSA field ownership and the next `kubeone apply` fights back, so defer
// to the driver. On `lo provision --bootstrap` the infra reconcile is
// SKIPPED — bootstrap is the ONLY applier and MUST reconcile cilium/ccm
// from spec.bootstrap. So gate on the PATH — LOK8S_BOOTSTRAP_ONLY — NOT
// on "does the DaemonSet exist": that check can never tell a fresh
// driver-apply from a weeks-old DS, so it silently blocked EVERY
// cilium/ccm reconcile through --bootstrap. Keyed on the addon DIRECTORY
// basename: a `name:` override changes job.Name, not job.Dir, so a
// renamed cilium/ccm can't defeat the skip and double-apply the driver's
// own.
func (e *Engine) skipReason(job Job) (string, bool) {
	adBase := filepath.Base(job.Dir)
	if job.Hosted && slices.Contains(PlatformOwned, adBase) {
		return fmt.Sprintf("[bootstrap] %s is platform-owned on a hosted cluster (the platform manages the CNI/cloud integration) — skipping", adBase), true
	}
	if job.Kind == "kubeone" && !job.BootstrapOnly && (adBase == "cilium" || adBase == "ccm") {
		return fmt.Sprintf("[bootstrap] %s is applied by the KubeOne driver on a full provision — skipping (use 'lo provision --bootstrap' to reconcile it from spec.bootstrap)", adBase), true
	}
	return "", false
}

// newApplier builds the per-job kapply Applier: force from the job (the
// resolve-parked re-apply, or an inherited --force), non-interactive for
// backgrounded jobs (bash: the exported LOK8S_NONINTERACTIVE=1 on every
// concurrent subshell).
func (e *Engine) newApplier(job Job, stdout, stderr io.Writer) *kapply.Applier {
	a := kapply.NewApplier(e.Runner, stdout, stderr)
	if job.Force {
		a.ForceRecreate = true
	}
	if job.NonInteractive {
		a.NonInteractive = true
	}
	// The scheduler's private buffer of a background job (nil for a
	// foreground apply): kapply copies the kubectl output there, never to
	// the job's printed buffer.
	a.Private = job.Private
	if e.Sleep != nil {
		a.Sleep = e.Sleep
	}
	return a
}
