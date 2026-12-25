#!/usr/bin/env bash
# parity-kubehz.sh — differential test between the Go `lo kubehz` and the
# argsh implementation (same structure as hack/parity-test.sh).
#
# Every case runs BOTH implementations (the Go binary, and the same binary
# routed to the frozen tree by the project file) against a synthetic
# project and diffs stdout, stderr and exit codes. Every case is
# cluster-free: config validation refusals, usage/flag errors, `status` with
# no registration, the hosting-axis routing of every subcommand, the
# handover bundle checks, the first kubectl calls of `deploy` (the
# bind-secret stage) and its Ready-timeout hint, all against a stub kubectl.
# No case reaches a kubeconfig, a
# real kubectl, the platform api or the Hetzner api. Some sections talk to
# one local https stub (hack/lib/kubehz-api-stub.py, a self-signed
# certificate that both implementations trust through SSL_CERT_FILE and
# CURL_CA_BUNDLE): the agent tools, the node maintenance verbs of a Space
# (`lo kubehz node cordon|uncordon|drain`, with `lo kubehz status`), the
# refusals of re-enroll and of deregister, and the register request bodies
# (the last section). There the harness also diffs
# the requests that each implementation sent. KUBEHZ_TOKEN and HCLOUD_TOKEN
# are unset except for dummy values in those sections.
#
# The provision path renders a SERVER string too (the api's own refusal
# message, scrubbed and clipped),
# and no case here reaches it: spec.kubehz.apiUrl of a provision case is
# not the stub. That rendering is pinned by a golden PAIR both suites read:
# internal/kubehz/testdata/golden/space-above-shared-message.txt (the
# hostile input) and space-above-shared.txt (the bytes both must print),
# asserted by TestProvisionSharedScrubsTheSharedCeilingMessage and by
# tests/unit/kubehz_shared_test.bats.
#
# Known, deliberate divergences (allowed via the per-check regex):
#   - argsh parse errors exit 2, the Go binary exits 1 (the cli-wide
#     convention): check_parse tolerates exactly that rc pair.
#   - `lo kubehz register|join` in bash print a spurious
#     "LOK8S_SPEC_FILE: unbound variable" line (validate_config reads a
#     variable only provision::resolve_spec sets, and register calls it
#     AFTER validate) — a bash defect; the Go port passes the spec path.
#     The same defect makes validate_config's PER-KIND rules dead on those
#     two verbs (kind reads as ""), so the kind-rule domains are exercised
#     through `deploy`, where the bash sets LOK8S_SPEC_FILE itself.
#   - an unparsable spec: the bash surfaces yq's own "Error: bad file …"
#     line, the Go port its "[error] cannot parse cluster spec: …" line —
#     same rc, allowed via PARSEERR.
#   - `lo kubehz node … --cluster X`: through the real `lo`, argsh's
#     inherited global flag consumes --cluster BEFORE node::reject_global_
#     cluster_flag sees argv, so the bash guard (pinned by the bats suite on
#     a direct node::join call) is dead on dispatch and the flag is silently
#     ignored. The Go port refuses it as the guard intends — not a parity
#     case. The same is true for node::reject_space_cluster_flag on
#     cordon, uncordon and drain.
#
# Usage: hack/parity-kubehz.sh [path-to-go-lo]   (default: bin/lo)
source "$(dirname "${BASH_SOURCE[0]}")/lib/parity.sh"
parity::init "${1:-}"
# The kubehz tokens and agent keys are unset so no path can reach a real
# api or token endpoint; XDG_CACHE_HOME is unset so the token cache lives
# under the isolated HOME below.
unset KUBEHZ_TOKEN HCLOUD_TOKEN HCLOUD_API_BASE \
  KUBEHZ_HANDOVER_K8S_DIR KUBEHZ_HANDOVER_ETCD_DIR KUBEHZ_HANDOVER_ETCD_IMAGE_TAG \
  KUBEHZ_AGENT_CLIENT_ID KUBEHZ_AGENT_CLIENT_SECRET KUBEHZ_AGENT_TOKEN_URL KUBEHZ_AGENT_SCOPE \
  KUBEHZ_API_URL SSL_CERT_FILE CURL_CA_BUNDLE XDG_CACHE_HOME KUBERNETES_EXEC_INFO

# Isolated HOME so neither implementation can find a real ~/.kube/config.
export HOME="${WORK}/home"
mkdir -p "${HOME}"

CL="${PROJ}/clusters"
parity::new_project "${PROJ}"
# `kubehz claim-code` reads the agent Secret from the cluster in scope. With
# the real kubectl on PATH that call reaches whatever cluster the developer's
# ambient context points at (a live one, on a dev machine) and stalls the
# harness on its timeout. Stub it: no parity case may touch a cluster.
parity::own_bin "${PROJ}"
parity::stub_kubectl_fail "${PROJ}"
echo "alpha.dev" > "${CL}/.active"

# ── Synthetic domains ────────────────────────────────────────────────────────
mk() { mkdir -p "${CL}/$1"; cat > "${CL}/$1/cluster.lok8s.yaml"; }

# alpha.dev — Lo, no kubehz block: hosting self / access none everywhere.
mk alpha.dev <<'EOF'
kind: Lo
metadata:
  name: alpha
EOF
# hosting-no.dev: spec.kubehz.hosting is !!bool no. The `//` of yq reads
# each !!bool that is not y, yes, on or true as no value, so the hosting is
# the default self, as for alpha.dev.
mk hosting-no.dev <<'EOF'
kind: Lo
metadata:
  name: hosting-no
spec:
  kubehz:
    hosting: !!bool no
EOF
# reg.dev — self-hosted, registered, https api: routing without a token.
mk reg.dev <<'EOF'
kind: KubeOne
metadata:
  name: reg
spec:
  kubehz:
    access: registered
    apiUrl: https://api.kubehz.example
EOF
# shared.dev — a Space: the shared-hosting routing of every verb.
mk shared.dev <<'EOF'
kind: Kubehz
metadata:
  name: shared
spec:
  kubehz:
    hosting: shared
    apiUrl: https://api.kubehz.example
EOF
# closed.dev — a Space whose api URL names a closed port: a transport
# failure before the send.
mk closed.dev <<'EOF'
kind: Kubehz
metadata:
  name: closed
spec:
  kubehz:
    hosting: shared
    apiUrl: https://127.0.0.1:1
EOF
# space-*.dev — the SHAPE checks lo still makes on the three numbers. The
# ceiling is the account's and lives on the platform, so lo refuses only what
# can never be a ceiling: zero, a negative number, and a value that is not a
# whole number at all.
mk space-nodes-0.dev <<'EOF'
kind: Kubehz
spec:
  kubehz:
    hosting: shared
    apiUrl: https://api.kubehz.example
    space:
      limits:
        nodes: 0
EOF
mk space-nodes-neg.dev <<'EOF'
kind: Kubehz
spec:
  kubehz:
    hosting: shared
    apiUrl: https://api.kubehz.example
    space:
      limits:
        nodes: -1
EOF
mk space-cap-0.dev <<'EOF'
kind: Kubehz
spec:
  kubehz:
    hosting: shared
    apiUrl: https://api.kubehz.example
    space:
      limits:
        objectCapKiB: 0
EOF
mk space-nodes-float.dev <<'EOF'
kind: Kubehz
spec:
  kubehz:
    hosting: shared
    apiUrl: https://api.kubehz.example
    space:
      limits:
        nodes: 2.5
EOF
mk space-nodes-bool.dev <<'EOF'
kind: Kubehz
spec:
  kubehz:
    hosting: shared
    apiUrl: https://api.kubehz.example
    space:
      limits:
        nodes: true
EOF
mk space-ns-map.dev <<'EOF'
kind: Kubehz
spec:
  kubehz:
    hosting: shared
    apiUrl: https://api.kubehz.example
    space:
      limits:
        namespaces:
          a: 1
EOF
# The scalar contract is digits only, and it is the FROZEN TREE's: a sign, a
# padded value and a value past the integer range are refused on both sides,
# and a leading zero is a decimal (008 is eight, never octal).
mk space-nodes-plus.dev <<'EOF'
kind: Kubehz
spec:
  kubehz:
    hosting: shared
    apiUrl: https://api.kubehz.example
    space:
      limits:
        nodes: +5
EOF
mk space-nodes-padded.dev <<'EOF'
kind: Kubehz
spec:
  kubehz:
    hosting: shared
    apiUrl: https://api.kubehz.example
    space:
      limits:
        nodes: " 5 "
EOF
mk space-nodes-huge.dev <<'EOF'
kind: Kubehz
spec:
  kubehz:
    hosting: shared
    apiUrl: https://api.kubehz.example
    space:
      limits:
        nodes: 99999999999999999999
EOF
mk space-nodes-008.dev <<'EOF'
kind: Kubehz
spec:
  kubehz:
    hosting: shared
    apiUrl: https://api.kubehz.example
    space:
      limits:
        nodes: 008
EOF
# space-above-ceiling.dev — numbers the PLATFORM refuses and lo does not.
# Both implementations must let these through to the api, which answers with
# the account's real ceiling.
mk space-above-ceiling.dev <<'EOF'
kind: Kubehz
spec:
  kubehz:
    hosting: shared
    apiUrl: https://api.kubehz.example
    space:
      limits:
        nodes: 6
        namespaces: 4
        objectCapKiB: 513
EOF
# space-plan.dev — a retired plan; space-limits-list.dev — the machine-name
# list put under limits.nodes (the two fields confused).
mk space-plan.dev <<'EOF'
kind: Kubehz
spec:
  kubehz:
    hosting: shared
    apiUrl: https://api.kubehz.example
    space:
      plan: shared-s
EOF
# A plan that yq's `//` reads as absent: still a plan, still refused.
mk space-plan-false.dev <<'EOF'
kind: Kubehz
spec:
  kubehz:
    hosting: shared
    apiUrl: https://api.kubehz.example
    space:
      plan: false
EOF
mk space-limits-list.dev <<'EOF'
kind: Kubehz
spec:
  kubehz:
    hosting: shared
    apiUrl: https://api.kubehz.example
    space:
      limits:
        nodes: [worker-1, worker-2]
EOF
# hosted-http.dev — hosted with a plain-http apiUrl: the https gate.
mk hosted-http.dev <<'EOF'
kind: KubeOne
metadata:
  name: hosted
spec:
  kubehz:
    hosting: hosted
    access: managed
    apiUrl: http://api.kubehz.example
EOF
# bad-access.dev / bad-agent.dev / bad-channel.dev / bad-mw.dev — one
# validate_config refusal each.
mk bad-access.dev <<'EOF'
kind: KubeOne
spec:
  kubehz:
    access: weird
    apiUrl: https://api.kubehz.example
EOF
mk bad-agent.dev <<'EOF'
kind: KubeOne
spec:
  kubehz:
    access: registered
    apiUrl: https://api.kubehz.example
    agent: sidecar
EOF
mk bad-channel.dev <<'EOF'
kind: KubeOne
spec:
  kubehz:
    access: registered
    apiUrl: https://api.kubehz.example
    upgrades:
      channel: major
EOF
mk bad-mw.dev <<'EOF'
kind: KubeOne
spec:
  kubehz:
    access: registered
    apiUrl: https://api.kubehz.example
    maintenanceWindow:
      exclusions: ["2026-12-20/2027-01-06", "christmas week"]
EOF
# lo-hosted.dev — kind Lo + hosted without spec.runner (the per-kind rule).
mk lo-hosted.dev <<'EOF'
kind: Lo
spec:
  kubehz:
    hosting: hosted
    access: managed
    apiUrl: https://api.kubehz.example
EOF
# kubehz-self.dev — kind Kubehz without hosting: shared.
mk kubehz-self.dev <<'EOF'
kind: Kubehz
spec:
  kubehz:
    access: none
EOF
# shared-reg.dev — hosting shared + access registered (a Space has no agent).
mk shared-reg.dev <<'EOF'
kind: Kubehz
spec:
  kubehz:
    hosting: shared
    access: registered
    apiUrl: https://api.kubehz.example
EOF
# operator-none.dev — agent operator with access none.
mk operator-none.dev <<'EOF'
kind: KubeOne
spec:
  kubehz:
    agent: operator
EOF
# op-reg.dev — agent operator, access registered, no bind secret on disk.
mk op-reg.dev <<'EOF'
kind: KubeOne
spec:
  kubehz:
    agent: operator
    access: registered
    apiUrl: https://api.kubehz.example
EOF
# bind-cron.dev / bind-op.dev — a register stored a bind secret: the deploy
# stages it before it changes an agent, in both directions, so no agent
# registers without it.
mk bind-cron.dev <<'EOF'
kind: KubeOne
spec:
  kubehz:
    access: registered
    apiUrl: https://api.kubehz.example
EOF
mk bind-op.dev <<'EOF'
kind: KubeOne
spec:
  kubehz:
    agent: operator
    access: registered
    apiUrl: https://api.kubehz.example
EOF
for d in bind-cron.dev bind-op.dev; do
  printf %s 9f1c2b3a4d5e6f70819a2b3c4d5e6f70819a2b3c4d5e6f70819a2b3c4d5e6f70 > "${CL}/${d}/.kubehz-bind"
done
# bind-pfx.dev — the khzb_ form (digits and letters in the hex) is staged
# as it is.
mk bind-pfx.dev <<'EOF'
kind: KubeOne
spec:
  kubehz:
    access: registered
    apiUrl: https://api.kubehz.example
EOF
printf 'khzb_%s' "$(printf '0123456789abcdef%.0s' 1 2 3 4)" > "${CL}/bind-pfx.dev/.kubehz-bind"
# bind-bad.dev / bind-nul.dev — the file holds no bind secret (a trailing
# newline; 64 hex, a NUL and 4 bytes): the deploy warns and stages nothing.
for d in bind-bad.dev bind-nul.dev; do
  mk "${d}" <<'EOF'
kind: KubeOne
spec:
  kubehz:
    access: registered
    apiUrl: https://api.kubehz.example
EOF
done
printf '%s\n' 9f1c2b3a4d5e6f70819a2b3c4d5e6f70819a2b3c4d5e6f70819a2b3c4d5e6f70 > "${CL}/bind-bad.dev/.kubehz-bind"
printf '%s\0abcd' 9f1c2b3a4d5e6f70819a2b3c4d5e6f70819a2b3c4d5e6f70819a2b3c4d5e6f70 > "${CL}/bind-nul.dev/.kubehz-bind"
# broken.dev — unparsable spec.
mkdir -p "${CL}/broken.dev"
printf '{{ not yaml' > "${CL}/broken.dev/cluster.lok8s.yaml"

# An incomplete handover bundle (a directory missing one key) and a plain
# file that is not an archive.
mkdir -p "${WORK}/bundle"
for k in ca.crt ca.key sa.pub sa.key front-proxy-ca.crt front-proxy-ca.key encryption-key snapshot-location; do
  printf 'x\n' > "${WORK}/bundle/${k}"
done
printf 'not an archive\n' > "${WORK}/notarchive"

# check_parse — an argsh parse error (rc 2 there, rc 1 here; message equal).
check_parse() { PARITY_PARSE_RC=1 check "$@"; }

UNBOUND='LOK8S_SPEC_FILE: unbound variable'
PARSEERR='bad file|cannot parse cluster spec'

# ── status: no registration, every hosting axis stops locally ───────────────
check - kubehz status
check - kh s
check - kubehz status --domain alpha.dev
check - kubehz status --domain hosting-no.dev   # !!bool no: the default hosting self
check - kubehz status --domain nonexist.dev
check "${PARSEERR}" kubehz status --domain broken.dev

# ── the three numbers: the shapes lo refuses, and the one it passes on ─────
check - kubehz status --domain space-nodes-0.dev
check - kubehz status --domain space-nodes-neg.dev
check - kubehz status --domain space-cap-0.dev
check - kubehz status --domain space-nodes-float.dev
check - kubehz status --domain space-nodes-bool.dev
check - kubehz status --domain space-ns-map.dev
check - kubehz status --domain space-nodes-plus.dev
check - kubehz status --domain space-nodes-padded.dev
check - kubehz status --domain space-nodes-huge.dev
check - kubehz status --domain space-plan.dev
check - kubehz status --domain space-plan-false.dev
check - kubehz status --domain space-limits-list.dev

# ── register / deregister: config validation refusals ───────────────────────
check "${UNBOUND}" kubehz register
check "${UNBOUND}" kubehz r
check "${UNBOUND}" kubehz register --domain shared.dev
check - kubehz register --domain bad-access.dev
check - kubehz register --domain bad-agent.dev
check - kubehz register --domain bad-channel.dev
check - kubehz register --domain bad-mw.dev
check - kubehz register --domain hosted-http.dev
check - kubehz register --domain shared-reg.dev
check - kubehz register --domain operator-none.dev
check "${PARSEERR}" kubehz register --domain broken.dev
check - kubehz deregister
check - kubehz d --domain alpha.dev
check - kubehz deregister --domain nonexist.dev

# ── deploy / re-enroll / assess: routing without a cluster ──────────────────
check - kubehz deploy
check - kubehz deploy --domain shared.dev
# Numbers the PLATFORM refuses and lo does not: validate_config reads them,
# accepts them, and deploy stops on the hosting rule. `status` cannot carry
# this case, because nothing local stops it and it would reach the api.
check - kubehz deploy --domain space-above-ceiling.dev
check - kubehz deploy --domain space-nodes-008.dev
check - kubehz deploy --domain hosted-http.dev
check - kubehz deploy --domain bad-agent.dev
check - kubehz deploy --domain operator-none.dev
check - kubehz deploy --domain lo-hosted.dev
check - kubehz deploy --domain kubehz-self.dev
check "${PARSEERR}" kubehz deploy --domain broken.dev

# ── deploy: the bind secret goes in while the CronJob agent is suspended ───
# A kubectl that names each call on stderr. It answers the CronJob path (the
# live-agent removal, an empty pod list, the CronJob apply, the delete of its
# Jobs, the patch that ends the suspend), the three staging calls, the server
# dry run of the preflight of the operator direction before the CronJob
# apply, an identity Secret that holds an agent-token, and the dry-run
# render, and fails every other call: in operator mode the first one is the
# live agent apply. The dry-run create
# prints the SHA-256 of its stdin, so the stdin of the server-side apply (and
# of its dry run) shows which bytes were staged. A call whose argv contains
# PARITY_BIND_FAIL fails too. The diff then covers the calls in order. The
# render dir is a new temporary dir on each run, in both twins, so the stub
# prints it as <work>. Each line ends with the KUBERC value of the call, so
# the diff also covers which calls run with the kuberc off.
parity::stub "${PROJ}" kubectl <<'SH'
#!/usr/bin/env bash
# Parity stub: no live cluster may be reached.
printf 'kubectl %s [KUBERC=%s]\n' "$*" "${KUBERC-<unset>}" | sed -E 's#[^ =]*/(agent|live-agent)\b#<work>/\1#g' >&2
[[ -z "${PARITY_BIND_FAIL:-}" || "$*" != *"${PARITY_BIND_FAIL}"* ]] || exit 1
case "$*" in
  "apply -k "*/agent) exit 0 ;;
  "delete -k "*/live-agent/managed" --ignore-not-found=true") exit 0 ;;
  "-n kubehz-system delete deployment -l "*) exit 0 ;;
  "-n kubehz-system delete job -l app=kubehz-heartbeat,app.kubernetes.io/name=kubehz-agent --ignore-not-found=true") exit 0 ;;
  "-n kubehz-system get pods "*) exit 0 ;;
  "-n kubehz-system patch cronjob kubehz-heartbeat --type=merge -p "*) exit 0 ;;
  "-n kubehz-system get secret kubehz-agent -o go-template="*) printf 'agent-token\n'; exit 0 ;;
  "apply -f "*/agent/namespace.yaml) exit 0 ;;
  *"create secret generic kubehz-agent-bind "*"--dry-run=client -o yaml")
    printf 'kind: Secret\nbind-secret-sha256: %s\n' "$(sha256sum | cut -d' ' -f1)"; exit 0 ;;
  "apply --server-side --force-conflicts -f -") sed 's/^/stdin: /' >&2; exit 0 ;;
  "apply --server-side --force-conflicts --dry-run=server -f -") sed 's/^/dry-run stdin: /' >&2; exit 0 ;;
  "kustomize "*) printf 'kind: Rendered\n'; exit 0 ;;
esac
exit 1
SH
check - kubehz deploy --domain bind-cron.dev
check - kubehz deploy --domain bind-op.dev
check - kubehz deploy --domain bind-pfx.dev              # the khzb_ form, staged as it is
check - kubehz deploy --domain reg.dev                   # no bind secret: warn, then today's order
check - kubehz deploy --domain op-reg.dev
check - kubehz deploy --domain bind-bad.dev              # no bind secret in the file: warn, stage nothing
check - kubehz deploy --domain bind-nul.dev              # a NUL in the file: warn, stage nothing
check - kubehz deploy --dry-run --domain bind-cron.dev    # the Secret line follows the CronJob agent
check - kubehz deploy --dry-run --domain bind-op.dev
check - kubehz deploy --dry-run --domain reg.dev
# A failed stage stops the deploy with the CronJob agent suspended. In the
# operator direction the same calls run first as the preflight, so a failed
# namespace apply, dry-run create or server dry run stops the deploy before
# the CronJob agent.
export PARITY_BIND_FAIL=namespace.yaml
check - kubehz deploy --domain bind-cron.dev
check - kubehz deploy --domain bind-op.dev               # the preflight fails: the namespace apply can have changed it
export PARITY_BIND_FAIL=--dry-run=client
check - kubehz deploy --domain bind-op.dev               # the preflight fails: only the namespace was applied
export PARITY_BIND_FAIL=--dry-run=server
check - kubehz deploy --domain bind-op.dev
# The real server-side apply only (its dry run passes): the preflight
# passes, and the stage after the CronJob agent fails.
export PARITY_BIND_FAIL="--force-conflicts -f -"
check - kubehz deploy --domain bind-cron.dev
check - kubehz deploy --domain bind-op.dev
# The delete of the CronJob agent's Jobs fails: no stage, and the CronJob
# stays suspended. The patch that ends the suspend fails: after the stage.
export PARITY_BIND_FAIL="delete job -l"
check - kubehz deploy --domain bind-cron.dev
check - kubehz deploy --domain bind-op.dev
export PARITY_BIND_FAIL="patch cronjob"
check - kubehz deploy --domain bind-cron.dev
check - kubehz deploy --domain bind-op.dev
unset PARITY_BIND_FAIL
# A kubectl that fails every call: the deploy stops at its first call and
# stages nothing.
parity::stub_kubectl_fail "${PROJ}"
check - kubehz deploy --domain bind-cron.dev
check - kubehz deploy --domain bind-op.dev

# ── deploy: a Ready timeout names an image pull that fails or hangs ─────────
# A kubectl that answers every call of the operator path, and a rollout wait
# that times out. The pod read and the events read after it answer from
# PULL_PODS and PULL_EVENTS (PULL_PODS_FAIL: the pod read fails), or from the
# files PULL_PODS_FILE and PULL_EVENTS_FILE when set (a variable cannot hold
# a NUL byte). Each call
# goes to PULL_LOG, which joins stdout, so the diff covers the argv of both
# reads and the hint on stderr. Each line ends with the KUBERC value of the
# call, so the diff also covers which calls run with the kuberc off.
parity::stub "${PROJ}" kubectl <<'SH'
#!/usr/bin/env bash
# Parity stub: no live cluster may be reached.
printf 'kubectl %s [KUBERC=%s]\n' "$*" "${KUBERC-<unset>}" | sed -E 's#[^ =]*/(agent|live-agent)\b#<work>/\1#g' >> "${PULL_LOG}"
case "$*" in
  "apply -k "*) exit 0 ;;
  "-n kubehz-system get pods -l app=kubehz-heartbeat "*) exit 0 ;;
  # The delete of the CronJob agent's Jobs, the poll for their pods (none),
  # and the patch that ends the suspend.
  "-n kubehz-system delete job -l app=kubehz-heartbeat,app.kubernetes.io/name=kubehz-agent --ignore-not-found=true") exit 0 ;;
  "-n kubehz-system get pods -l app=kubehz-heartbeat,app.kubernetes.io/name=kubehz-agent "*) exit 0 ;;
  "-n kubehz-system patch cronjob kubehz-heartbeat --type=merge -p "*) exit 0 ;;
  # The identity probe: the Secret holds an agent-token, so no bootstrap runs.
  "-n kubehz-system get secret kubehz-agent -o go-template="*) printf 'agent-token'; exit 0 ;;
  "-n kubehz-system rollout status "*) echo 'error: timed out waiting for the condition' >&2; exit 1 ;;
  "-n kubehz-system get pods -l app.kubernetes.io/name=kubehz-live-agent "*)
    [[ -z "${PULL_PODS_FAIL:-}" ]] || exit 1
    if [[ -n "${PULL_PODS_FILE:-}" ]]; then cat "${PULL_PODS_FILE}"; else printf '%s' "${PULL_PODS:-}"; fi
    exit 0 ;;
  "-n kubehz-system get events "*)
    if [[ -n "${PULL_EVENTS_FILE:-}" ]]; then cat "${PULL_EVENTS_FILE}"; else printf '%s' "${PULL_EVENTS:-}"; fi
    exit 0 ;;
esac
exit 1
SH
pull_reset() { : > "${PULL_LOG}"; }
pull_record() { { echo "--- kubectl"; cat "${PULL_LOG}"; } >> "${WORK}/${1}.out"; }
pull_check() { PARITY_PRE_EACH=pull_reset PARITY_POST_EACH=pull_record check "$@"; }
export PULL_LOG="${WORK}/pull-kubectl.log"
PULL_POD=kubehz-live-agent-6b7c9d8f5-x2k4q
PULL_IMAGE=ghcr.io/kernpilot/kubehz-agent@sha256:474994f0a64acf179fa5d8524aac8ee963b347ae29407895c8a8f51ec6d064aa
# Events answer <involvedObject.fieldPath>|<reason>; only the agent
# container's events count.
export PULL_PODS="${PULL_POD}|worker-1|ContainerCreating|${PULL_IMAGE}"$'\n'
export PULL_EVENTS=$'|Scheduled\nspec.containers{sidecar}|Pulled\nspec.containers{agent}|Pulling\n'
pull_check - kubehz deploy --domain op-reg.dev           # a pull that started and did not finish
export PULL_EVENTS=$'|Scheduled\nspec.containers{agent}|Pulling\nspec.containers{agent}|Pulled\n|FailedMount\n'
pull_check - kubehz deploy --domain op-reg.dev           # the pull finished: no pull hint
export PULL_EVENTS=$'|Scheduled\nspec.containers{sidecar}|Pulling\n'
pull_check - kubehz deploy --domain op-reg.dev           # another container pulls: no pull hint
export PULL_PODS="${PULL_POD}|worker-1|ImagePullBackOff|registry.example.com:5000/kubehz-agent@sha256:474994f0"$'\n'
pull_check - kubehz deploy --domain op-reg.dev           # a failed pull; the registry of the pod's image
export PULL_PODS="${PULL_POD}"$'\e'"[31m|worker-1|ImagePullBackOff|${PULL_IMAGE}"$'\n'
pull_check - kubehz deploy --domain op-reg.dev           # an escape in a field: no pull hint
export PULL_PODS="${PULL_POD}|worker-1|ImagePullBackOff|ghcr.io/kernpilot/"$'\xe2\x80\xae'"kubehz-agent@sha256:474994f0"$'\n'
pull_check - kubehz deploy --domain op-reg.dev           # a bidi override (U+202E) in the image: no pull hint
# A non-ASCII letter in the image, in a UTF-8 locale. There bash's [A-Za-z]
# also matches é, and the Go regexp does not: the bash twin must match with
# LC_ALL=C. The case needs a locale in which the range widens.
if LC_ALL=en_US.UTF-8 bash -c 're="^[A-Za-z]+$"; [[ $1 =~ $re ]]' _ $'\xc3\xa9' 2>/dev/null; then
  export PULL_PODS="${PULL_POD}|worker-1|ImagePullBackOff|ghcr.io/kernpilot/kubehz-ag"$'\xc3\xa9'"nt@sha256:474994f0"$'\n'
  LC_ALL=en_US.UTF-8 pull_check - kubehz deploy --domain op-reg.dev   # no pull hint in either twin
else
  echo "skip: the non-ASCII image case needs an en_US.UTF-8 locale in which [A-Za-z] matches é"
fi
# The image limit is 511 bytes, a separate check in both twins (a regex
# bound above 255 does not compile on every libc).
PULL_PAD=ghcr.io/kernpilot/kubehz-agent:
PULL_PAD="${PULL_PAD}$(printf '%*s' $(( 511 - ${#PULL_PAD} )) '' | tr ' ' a)"
[[ ${#PULL_PAD} -eq 511 ]] || { echo "parity-kubehz: the 511-byte image is ${#PULL_PAD} bytes" >&2; exit 1; }
export PULL_PODS="${PULL_POD}|worker-1|ImagePullBackOff|${PULL_PAD}"$'\n'
pull_check - kubehz deploy --domain op-reg.dev           # an image of 511 bytes: the pull hint
export PULL_PODS="${PULL_POD}|worker-1|ImagePullBackOff|${PULL_PAD}a"$'\n'
pull_check - kubehz deploy --domain op-reg.dev           # an image of 512 bytes: no pull hint
# A NUL byte: bash command substitution drops it, the Go binary does not.
export PULL_PODS_FILE="${WORK}/pull-pods.nul" PULL_EVENTS_FILE="${WORK}/pull-events.nul"
printf '%s|worker-1|ImagePullBackOff|ghcr.io/kernpilot/kubehz-agent\0@sha256:474994f0\n' "${PULL_POD}" > "${PULL_PODS_FILE}"
: > "${PULL_EVENTS_FILE}"
pull_check - kubehz deploy --domain op-reg.dev           # a NUL in the image: no pull hint
printf '%s|worker-1|ContainerCreating|%s\n' "${PULL_POD}" "${PULL_IMAGE}" > "${PULL_PODS_FILE}"
printf 'spec.containers{agent}|Pul\0ling\n' > "${PULL_EVENTS_FILE}"
pull_check - kubehz deploy --domain op-reg.dev           # a NUL in the events reason: no pull hint
unset PULL_PODS_FILE PULL_EVENTS_FILE PULL_PAD
export PULL_PODS_FAIL=1
pull_check - kubehz deploy --domain op-reg.dev           # the pod read fails: no pull hint
unset PULL_LOG PULL_PODS PULL_EVENTS PULL_PODS_FAIL PULL_POD PULL_IMAGE
parity::stub_kubectl_fail "${PROJ}"

check - kubehz re-enroll
check - kubehz re-enroll --domain shared.dev
check - kubehz re-enroll --domain hosted-http.dev
check - kubehz assess
check - kubehz a --domain shared.dev
check - kubehz assess --domain hosted-http.dev

# ── join (space ticket) / claim: usage errors and local refusals ────────────
check_parse - kubehz join
check - kubehz join n1
check "${UNBOUND}" kubehz join n1 --domain shared.dev
check "${UNBOUND}" kubehz j n1 --domain shared-reg.dev
check_parse - kubehz claim
check - kubehz claim --nonce bad
check - kubehz claim -n khzn_short
# --nonce - reads the nonce from stdin in both: a bad one, and none.
PARITY_STDIN="  khzn_short  " check - kubehz claim --nonce -
check - kubehz claim --nonce -
check - kubehz claim-code                                # no cluster reachable → local refusal

# ── token (agent-key exec plugin): the local refusals, no endpoint reached ──
check - kubehz token
check - kubehz token --token-url http://id.example/t --scope s
check - kubehz token --token-url https://id.example/t --scope s    # no key in the env
check - kubehz token --format yaml
check_parse - kubehz token --token-url https://id.example/t --scope s extra

# The success path, without a network: a seeded cache entry that both
# implementations must find under the same name and print the same way.
# id.example never resolves, so a cache miss would fail both sides, not
# reach an endpoint.
token_cache="${HOME}/.cache/lok8s/kubehz-token"
mkdir -p "${token_cache}" && chmod 700 "${token_cache}"
token_entry="${token_cache}/$(printf '%s\n%s\n%s' https://id.example/t parity-cid s | sha256sum | cut -c1-32).json"
printf '{"access_token":"parity-jwt","expires_at":4102444800}\n' > "${token_entry}"
chmod 600 "${token_entry}"
export KUBEHZ_AGENT_CLIENT_ID=parity-cid KUBEHZ_AGENT_CLIENT_SECRET=parity-secret
check - kubehz token --token-url https://id.example/t --scope s
# rc 0 only on a cache hit: a miss cannot reach id.example and fails.
expect_rc 0 kubehz token --token-url https://id.example/t --scope s
check - kubehz token --token-url https://id.example/t --scope s --format token
KUBERNETES_EXEC_INFO='{"apiVersion":"client.authentication.k8s.io/v1beta1","kind":"ExecCredential"}' \
  check - kubehz token --token-url https://id.example/t --scope s
unset KUBEHZ_AGENT_CLIENT_ID KUBEHZ_AGENT_CLIENT_SECRET

# ── agent tools (space / cluster): the local refusals, no api reached ───────
check - kubehz space list                                # KUBEHZ_API_URL unset
KUBEHZ_API_URL=http://api.kubehz.example check - kubehz cluster list
export KUBEHZ_API_URL=https://127.0.0.1:1
check - kubehz space list                                # no credential
KUBEHZ_AGENT_CLIENT_ID=cid check - kubehz space list     # half an agent key
KUBEHZ_TOKEN=$'a\nb' check - kubehz cluster list          # a line break in the bearer
check_parse - kubehz space get
check_parse - kubehz space get sp-1a2b3c4d sp-2
check_parse - kubehz cluster list extra
check - kubehz space get ../clusters
check - kubehz cluster get sp-1a2b3c4d
check - kubehz space get sp-1a2b3c4d -o xml
check_parse - kubehz space lease sp-1a2b3c4d
check - kubehz space lease sp-1a2b3c4d --hours 721
check - kubehz cluster lease cl-1a2b3c4d --hours 0x1
check_parse - kubehz space create --name Acme
check_parse - kubehz space create --slug acme
check - kubehz space create --name Acme --slug acme --nodes 0
check - kubehz space create --name Acme --slug acme --namespaces 99999999999999999999
check - kubehz space create --name Acme --slug acme --lease-hours 0
check_parse - kubehz cluster kubeconfig cl-1a2b3c4d
check_parse - kubehz space bogus
check_parse - kubehz cluster bogus
# Nothing listens on port 1: both answer "did not answer" the same way.
KUBEHZ_TOKEN=khzt_parity check - kubehz space get sp-1a2b3c4d
unset KUBEHZ_API_URL

# ── the https stub of the api (the agent tools and the register cases) ──────
# One local server, hack/lib/kubehz-api-stub.py, with a self-signed
# certificate: SSL_CERT_FILE hands it to Go and CURL_CA_BUNDLE to curl. Go
# reads SSL_CERT_FILE on Linux only, so the two sections that need the stub
# run on Linux only. The stub appends each request to STUB_LOG as one JSON
# line, never with the value of a credential. Without Linux, python3 or
# openssl both sections are skipped, except under CI. A stub that does not
# start is a failure.
STUB_API_PID=""
STUB_PORT=""
STUB_LOG="${WORK}/stub.log"
parity_cleanup() { [[ -z "${STUB_API_PID}" ]] || kill "${STUB_API_PID}" 2>/dev/null || :; }
api_stub() {
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 -subj /CN=127.0.0.1 \
    -addext subjectAltName=IP:127.0.0.1 -keyout "${WORK}/stub.key" -out "${WORK}/stub.pem" >/dev/null 2>&1 || return 1
  STUB_RACE_FILE="${PROJ}/kc.yaml" python3 "${PARITY_LIB_DIR}/kubehz-api-stub.py" "${WORK}/stub.pem" "${WORK}/stub.key" \
    "${WORK}/stub.port" "${STUB_LOG}" >"${WORK}/stub.out" 2>&1 &
  STUB_API_PID=$!
  local _
  for _ in $(seq 1 100); do
    if [[ -s "${WORK}/stub.port" ]]; then
      STUB_PORT="$(cat "${WORK}/stub.port")"
      return 0
    fi
    sleep 0.1
  done
  return 1
}
if [[ "$(uname -s)" != Linux ]] || ! command -v python3 >/dev/null 2>&1 || ! command -v openssl >/dev/null 2>&1; then
  if [[ -n "${CI:-}" ]]; then
    fail "the https stub needs Linux, python3 and openssl, and the CI runner has them"
  else
    echo "skip: the agent tools, the node maintenance cases and the register cases (the https stub needs Linux, python3 and openssl)"
  fi
elif ! api_stub; then
  fail "the https stub of the api did not start: $(head -c 300 "${WORK}/stub.out")"
fi

# ── agent tools against the https stub ──────────────────────────────────────
# Both implementations call the stub with the agent key: each run mints its
# own token (the cache is cleared before every run), so the request logs
# carry the grant too. check_api diffs the logs on top of the outputs, and
# refuses an empty log (two empty logs prove nothing).

# The kubeconfig fixtures (KC_SETUP names one; agent_pre runs it before each
# implementation): kc.yaml as a file that exists, a link to a file, a link
# to a directory, a link to nothing, a link to a file in a directory that
# others can write, a link to itself (a loop), a link to a file with a
# trailing "/", a link through a missing name and "..", a link to a FIFO,
# a FIFO.
kc_exists() { echo contexts > "${PROJ}/kc.yaml"; }
kc_link_file() { mkdir -p "${PROJ}/kube"; echo contexts > "${PROJ}/kube/real"; ln -s kube/real "${PROJ}/kc.yaml"; }
kc_link_dir() { mkdir -p "${PROJ}/kc-dir"; ln -s kc-dir "${PROJ}/kc.yaml"; }
kc_link_nothing() { ln -s gone "${PROJ}/kc.yaml"; }
kc_link_foreign() { ln -s /etc/passwd "${PROJ}/kc.yaml"; }
kc_link_proc() { ln -s /proc/self/fd/1 "${PROJ}/kc.yaml"; }
kc_link_open() { mkdir -m 777 "${PROJ}/kube"; echo contexts > "${PROJ}/kube/real"; ln -s kube/real "${PROJ}/kc.yaml"; }
kc_link_loop() { ln -s kc.yaml "${PROJ}/kc.yaml"; }
kc_link_slash() { mkdir -p "${PROJ}/kube"; echo contexts > "${PROJ}/kube/real"; ln -s kube/real/ "${PROJ}/kc.yaml"; }
kc_link_dotdot() { mkdir -p "${PROJ}/kube"; echo contexts > "${PROJ}/kube/real"; ln -s missing/../kube/real "${PROJ}/kc.yaml"; }
kc_link_fifo() { mkdir -p "${PROJ}/kube"; mkfifo "${PROJ}/kube/real"; ln -s kube/real "${PROJ}/kc.yaml"; }
kc_fifo() { mkdir -p "${PROJ}/kube"; mkfifo "${PROJ}/kube/real"; }

agent_pre() {
  rm -rf "${HOME}/.cache/lok8s/kubehz-token" "${PROJ}/kc.yaml" "${PROJ}/kube" "${PROJ}/kc-dir"
  : > "${STUB_LOG}"
  [[ -z "${KC_SETUP:-}" ]] || "${KC_SETUP}"
}
# agent_post: the requests, and what kc.yaml is afterwards: a link or a
# file, its content and mode (followed), and the content of kube/real.
agent_post() {
  cp "${STUB_LOG}" "${WORK}/req.${1}"
  if [[ -e "${PROJ}/kc.yaml" || -L "${PROJ}/kc.yaml" ]]; then
    {
      if [[ -L "${PROJ}/kc.yaml" ]]; then echo "link -> $(readlink "${PROJ}/kc.yaml")"; else echo file; fi
      # A link into /proc would name this block's own output file.
      if [[ -f "${PROJ}/kc.yaml" && "$(readlink "${PROJ}/kc.yaml")" != /proc/* ]]; then
        cat "${PROJ}/kc.yaml"; stat -L -c '%a' "${PROJ}/kc.yaml"
      fi
      if [[ -f "${PROJ}/kube/real" ]]; then echo "kube/real:"; cat "${PROJ}/kube/real"; ls -A "${PROJ}/kube"; fi
    } > "${WORK}/kc.${1}"
  else
    rm -f "${WORK}/kc.${1}"
  fi
}

# check_api <allow|-> <argv...>: check, then the request logs must match and
# hold at least the grant.
check_api() {
  PARITY_PRE_EACH=agent_pre PARITY_POST_EACH=agent_post check "$@"
  shift
  if [[ ! -s "${WORK}/req.go" ]]; then
    fail "requests lo $* — the Go run sent nothing; the diff proves nothing"
  elif diff -q "${WORK}/req.bash" "${WORK}/req.go" >/dev/null; then
    echo "ok: requests lo $*"
  else
    fail "requests lo $* — the two implementations sent different requests:"
    diff "${WORK}/req.bash" "${WORK}/req.go" | head -10 | sed 's/^/  /' || true
  fi
}

# mcp_call <route> <tool> <arguments-json> <ok|error> <text> <request>: one
# tools/call through `lo mcp start --allow-destructive` in ${PROJ}. The
# result must be ok or an error and hold <text>. The stub log must hold
# <request>, or, when it is empty, no api request at all.
mcp_call() {
  local route="${1}" tool="${2}" arguments="${3}" want="${4}" text="${5}" request="${6}" label
  label="mcp (${route}) ${tool} ${arguments}"
  : > "${STUB_LOG}"
  rm -rf "${HOME}/.cache/lok8s/kubehz-token"
  if ! (cd "${PROJ}" && python3 "${ROOT}/hack/lib/mcp-call.py" "${LO_BIN}" "${tool}" "${arguments}" \
    > "${WORK}/mcp.out" 2>"${WORK}/mcp.err")
  then
    fail "${label} — the MCP client failed: $(head -c 300 "${WORK}/mcp.err")"
    return
  fi
  if [[ "$(head -n 1 "${WORK}/mcp.out")" != "${want}" ]] || ! grep -qF -- "${text}" "${WORK}/mcp.out"; then
    fail "${label} — want ${want} with ${text}, got: $(head -c 400 "${WORK}/mcp.out")"
  elif [[ -n "${request}" ]] && ! grep -qF -- "${request}" "${STUB_LOG}"; then
    fail "${label} — the api did not get ${request}"
  elif [[ -z "${request}" && -s "${STUB_LOG}" ]]; then
    fail "${label} — a refused call reached the api"
  else
    echo "ok: ${label}"
  fi
}

# check_api_none <allow|-> <argv...>: check, then neither implementation may
# have sent a request (a local refusal costs no grant and no download).
check_api_none() {
  PARITY_PRE_EACH=agent_pre PARITY_POST_EACH=agent_post check "$@"
  shift
  if [[ -s "${WORK}/req.go" || -s "${WORK}/req.bash" ]]; then
    fail "requests lo $* — a local refusal sent requests"
  else
    echo "ok: no requests lo $*"
  fi
}

# kc_reason <label> <text>: the stderr of both implementations names the
# reason <text> (two equal outputs could both give the wrong reason).
kc_reason() {
  if grep -qF -- "${2}" "${WORK}/go.err" && grep -qF -- "${2}" "${WORK}/bash.err"; then
    echo "ok: the reason (${1})"
  else
    fail "the reason (${1}) — want ${2} in both, got: $(head -c 300 "${WORK}/go.err")"
  fi
}

# kc_state <label>: kc.yaml (and a link target) is the same in both, and
# exists (a missing file in both would prove nothing).
kc_state() {
  if [[ ! -e "${WORK}/kc.go" ]]; then
    fail "kubeconfig file (${1}) — the Go run left no kc.yaml"
  elif ! parity::state_same "${WORK}/kc.bash" "${WORK}/kc.go" "kubeconfig file (${1})"; then
    failures=$((failures + 1))
  fi
}

if [[ -n "${STUB_PORT}" ]]; then
  export SSL_CERT_FILE="${WORK}/stub.pem" CURL_CA_BUNDLE="${WORK}/stub.pem"
  export KUBEHZ_API_URL="https://127.0.0.1:${STUB_PORT}/"
  export KUBEHZ_AGENT_CLIENT_ID=parity-cid KUBEHZ_AGENT_CLIENT_SECRET=parity-secret
  export KUBEHZ_AGENT_TOKEN_URL="https://127.0.0.1:${STUB_PORT}/oauth/v2/token" KUBEHZ_AGENT_SCOPE=parity-scope

  for format in text json yaml; do
    check_api - kubehz space list -o "${format}"
    check_api - kubehz space get sp-1a2b3c4d -o "${format}"
    check_api - kubehz cluster list -o "${format}"     # a short page: the warning
    check_api - kubehz cluster get cl-1a2b3c4d -o "${format}"
    check_api - kubehz space delete sp-1a2b3c4d -o "${format}"
    check_api - kubehz space lease sp-1a2b3c4d --hours 024 -o "${format}"
    check_api - kubehz cluster lease cl-1a2b3c4d --hours 3 -o "${format}"
    check_api - kubehz space create --name 'Acme Prod' --slug acme -o "${format}"
  done
  check_api - kubehz space create --name Acme --slug acme --nodes 2 --namespaces 008 \
    --object-cap-kib 256 --region fsn1 --lease-hours 0720
  for slug in taken big full capped; do
    check_api - kubehz space create --name Acme --slug "${slug}"
  done
  for id in sp-gone0001 sp-broken01 sp-boom0001 sp-hostile1 sp-noread01 sp-numeric1; do
    check_api - kubehz space get "${id}"
  done
  check_api - kubehz space delete sp-gone0001
  check_api - kubehz space lease sp-capped01 --hours 2
  check_api - kubehz cluster lease cl-self0001 --hours 3
  check_api - kubehz cluster lease cl-viewer01 --hours 3
  check_api - kubehz cluster kubeconfig cl-pending1 --file kc.yaml

  # The kubeconfig: the same bytes and mode in both, the path on stdout.
  for format in text json; do
    check_api - kubehz space kubeconfig sp-1a2b3c4d --file kc.yaml -o "${format}"
    kc_state "-o ${format}"
  done
  # The path rules: a directory or a link to one is refused, a path that
  # exists needs --force, --force writes through a link.
  check_api_none - kubehz cluster kubeconfig cl-1a2b3c4d --file clusters
  KC_SETUP=kc_link_dir check_api_none - kubehz cluster kubeconfig cl-1a2b3c4d --file kc.yaml --force
  KC_SETUP=kc_exists check_api_none - kubehz space kubeconfig sp-1a2b3c4d --file kc.yaml
  kc_state "a file that exists, no --force"
  KC_SETUP=kc_link_nothing check_api_none - kubehz space kubeconfig sp-1a2b3c4d --file kc.yaml
  KC_SETUP=kc_link_nothing check_api_none - kubehz space kubeconfig sp-1a2b3c4d --file kc.yaml --force
  KC_SETUP=kc_exists check_api - kubehz space kubeconfig sp-1a2b3c4d --file kc.yaml --force
  kc_state "--force replaces a file"
  KC_SETUP=kc_link_file check_api - kubehz space kubeconfig sp-1a2b3c4d --file kc.yaml -f
  kc_state "-f writes through a link"
  # Without --force, a file that appears during the download stays.
  check_api - kubehz space kubeconfig sp-race0001 --file kc.yaml
  kc_state "a file that appears during the download"
  # A link to another user's file is never written through.
  if [[ "$(id -u)" != 0 ]]; then
    KC_SETUP=kc_link_foreign check_api_none - kubehz space kubeconfig sp-1a2b3c4d --file kc.yaml --force
  else
    echo "skip: a link to another user's file (root owns /etc/passwd)"
  fi
  # A link walk that another user could redirect is refused: the directory
  # of the target can be written by others, or the link is a loop (the hop
  # limit).
  KC_SETUP=kc_link_open check_api_none - kubehz space kubeconfig sp-1a2b3c4d --file kc.yaml --force
  kc_reason "the open directory" "kube is writable by others and has no sticky bit"
  KC_SETUP=kc_link_loop check_api_none - kubehz space kubeconfig sp-1a2b3c4d --file kc.yaml --force
  kc_reason "the loop" "kc.yaml is link 9 on the way, and lo follows at most 8"
  # The kernel's path rules, in the target of a link and in the argument:
  # a name that a "/" follows must be a directory that exists. The target
  # must be a regular file.
  KC_SETUP=kc_link_slash check_api_none - kubehz space kubeconfig sp-1a2b3c4d --file kc.yaml --force
  kc_reason "a link to kube/real/" "cannot write kc.yaml: PROJ/kube/real is not a directory"
  KC_SETUP=kc_link_dotdot check_api_none - kubehz space kubeconfig sp-1a2b3c4d --file kc.yaml --force
  kc_reason "a link to missing/../kube/real" "cannot write kc.yaml: PROJ/missing does not exist or cannot be read"
  KC_SETUP=kc_link_fifo check_api_none - kubehz space kubeconfig sp-1a2b3c4d --file kc.yaml --force
  kc_reason "a link to a FIFO" "kc.yaml is a link, and its target PROJ/kube/real is not a regular file"
  KC_SETUP=kc_fifo check_api_none - kubehz space kubeconfig sp-1a2b3c4d --file kube/real --force
  kc_reason "a FIFO" "kubeconfig sp-1a2b3c4d: kube/real is not a regular file"
  KC_SETUP=kc_link_file check_api_none - kubehz space kubeconfig sp-1a2b3c4d --file kube/real/ --force
  kc_reason "the argument kube/real/" "cannot write kube/real/: kube/real is not a directory"
  # /proc and /dev are refused, also through a link. /proc/self resolves
  # against the process that asks: fd 1 of lo is the harness's output file.
  if [[ -d /proc/self/fd ]]; then
    check_api_none - kubehz space kubeconfig sp-1a2b3c4d --file /proc/self/fd/1 --force
    check_api_none - kubehz space kubeconfig sp-1a2b3c4d --file /dev/stdout --force
    KC_SETUP=kc_link_proc check_api_none - kubehz space kubeconfig sp-1a2b3c4d --file kc.yaml --force
  else
    echo "skip: /proc and /dev (this system has no /proc)"
  fi

  # The grant follows no redirect: the stub's redirect route would hand
  # the client secret to the token endpoint, and no request may reach it.
  KUBEHZ_AGENT_TOKEN_URL="https://127.0.0.1:${STUB_PORT}/oauth/v2/redirect" check_api - kubehz space list
  if grep -q '"/oauth/v2/token"' "${WORK}/req.go" "${WORK}/req.bash"; then
    fail "a token grant followed the redirect"
  else
    echo "ok: no grant followed the redirect"
  fi

  # KUBEHZ_TOKEN without a key: no grant; the minted token is the stub's
  # bearer, so the same value passes, another one is refused.
  unset KUBEHZ_AGENT_CLIENT_ID KUBEHZ_AGENT_CLIENT_SECRET
  KUBEHZ_TOKEN=parity-jwt check_api - kubehz space list -o json
  KUBEHZ_TOKEN=parity-jwt check_api - kubehz space get sp-noread01   # the api's help, not lo's hint
  KUBEHZ_TOKEN=wrong check_api - kubehz space get sp-1a2b3c4d
  export KUBEHZ_AGENT_CLIENT_ID=parity-cid KUBEHZ_AGENT_CLIENT_SECRET=parity-secret
  # The contract on the Go side alone: 0 on success, 1 on a refusal.
  expect_rc 0 kubehz space list
  expect_rc 1 kubehz space get sp-gone0001

  # Real tool calls through `lo mcp start` (the Go server, whatever the
  # project routes): an allowed call runs with its argv unchanged, also when
  # the project routes kubehz to the argsh tree, which has no "--" marker.
  # A positional argument that starts with "-" is refused, and nothing runs.
  for route in go bash kubehz; do
    case "${route}" in
      go) parity::implementation "${PROJ}" go ;;
      bash) parity::implementation "${PROJ}" bash ;;
      kubehz) parity::implementation "${PROJ}" go kubehz ;;
    esac
    mcp_call "${route}" lo_kubehz_space_lease '{"flags":{"hours":"2"},"args":["sp-1a2b3c4d"]}' \
      ok 'space sp-1a2b3c4d: the lease ends 2026-10-05T12:00:00.000Z' '"PATCH"'
    mcp_call "${route}" lo_kubehz_space_get '{"flags":{},"args":["sp-1a2b3c4d","-o","json"]}' \
      error 'starts with a dash' ''
    mcp_call "${route}" lo_kubehz_space_get '{"flags":{"output":"json"},"args":["sp-1a2b3c4d"]}' \
      ok '"endpoint": "https://acme.k8s.kubehz.example"' '"GET"'
  done

  unset SSL_CERT_FILE CURL_CA_BUNDLE KUBEHZ_API_URL KUBEHZ_AGENT_CLIENT_ID KUBEHZ_AGENT_CLIENT_SECRET \
    KUBEHZ_AGENT_TOKEN_URL KUBEHZ_AGENT_SCOPE
fi

# ── node: the hosting gate, the https gate, the global --cluster trap ───────
check - kubehz node join
check - kubehz n j --domain shared.dev
check - kubehz node join --domain hosted-http.dev
check - kubehz node join --domain nonexist.dev
# The refusals before the mint (a refusal costs no ticket): the name, the
# shape of --node-ip, --print-only with --node-ip, and kubeadm absent (the
# harness has no kubeadm). --cluster-id and --pool keep the api out of it.
# The read of the join line (the control set, the pin) comes after the
# mint, and the stub has no join-token route; the version and temp-dir
# checks come after the root check, and the harness is not root.
node_join=(kubehz node join --domain lo-hosted.dev --cluster-id cl-1234abcd --pool metal)
KUBEHZ_TOKEN=parity-dummy check - "${node_join[@]}" --name Bad_
KUBEHZ_TOKEN=parity-dummy check - "${node_join[@]}" --node-ip 203.0.113.7/24
KUBEHZ_TOKEN=parity-dummy check - "${node_join[@]}" --node-ip 203.0.113.7,198.51.100.2,2001:db8::1
KUBEHZ_TOKEN=parity-dummy check - "${node_join[@]}" --print-only --node-ip 203.0.113.7
KUBEHZ_TOKEN=parity-dummy check - "${node_join[@]}" --node-ip 203.0.113.7,2001:db8::7
KUBEHZ_TOKEN=parity-dummy expect_rc 1 "${node_join[@]}" --node-ip 203.0.113.7/24
check_parse - kubehz node remove
check - kubehz node remove --name Bad_
check - kubehz node remove --name ../../clusters
check - kubehz node status --domain hosted-http.dev
check - kubehz node status --domain alpha.dev
# A Space: the hint names the Space join and where to read the nodes.
check - kubehz node status --domain shared.dev
check - kubehz node remove --name worker-1 --domain shared.dev

# ── node maintenance (a Space): the local refusals, no api reached ──────────
# cordon, uncordon and drain act on the nodes of a Space only. A missing
# --name is a parse error; a self-hosted or hosted domain, a name or a
# timeout of the wrong shape, and a missing KUBEHZ_TOKEN stop before a
# request. A bad --space-id stops before a request too, so it is safe here
# with a dummy token against an api URL that is not the stub.
check_parse - kubehz node cordon
check_parse - kubehz node uncordon
check_parse - kubehz node drain
check_parse - kubehz node cordon --name worker-1 --timeout 600
check_parse - kubehz node uncordon --name worker-1 --evict-unmanaged
check - kubehz node cordon --name worker-1
check - kubehz n cordon -n worker-1 --domain alpha.dev
check - kubehz node uncordon --name worker-1 --domain hosted-http.dev
check - kubehz node drain --name worker-1 --domain kubehz-self.dev
check - kubehz node drain --name worker-1 --domain nonexist.dev
check "${PARSEERR}" kubehz node cordon --name worker-1 --domain broken.dev
check - kubehz node drain --name worker-1 --domain shared.dev
check - kubehz node uncordon --name worker-1 --domain shared.dev --space-id sp-1a2b3c4d
check - kubehz node cordon --name Bad_ --domain shared.dev
check - kubehz node drain --name '' --domain shared.dev
check - kubehz node cordon --name ../../clusters --domain shared.dev
# A backslash that the user types prints as typed in both (error() of the
# bash tree prints the message as it is).
check - kubehz node cordon --name '\e[2J' --domain shared.dev
check - kubehz node remove --name 'a\\b\e[31m'
check - kubehz node remove --name ''
for timeout in 59 3601 0 00000 abc 0x10 6e2 99999 ' 600' '\e[31m'; do
  check - kubehz node drain --name worker-1 --domain shared.dev --timeout "${timeout}"
done
for id in ../sp-1 sp-1/nodes 'sp 1' 'sp-1?x=1' 'sp-1%2F' '\e[2J'; do
  KUBEHZ_TOKEN=parity-dummy check - kubehz node cordon --name worker-1 --domain shared.dev --space-id "${id}"
done
# The global --force/-f is not `kubectl drain --force`: a drain refuses it
# at any place in argv, with the --evict-unmanaged hint. A cordon does not.
check - kubehz node drain --name worker-1 --domain shared.dev --force
check - kubehz node drain -f --name worker-1 --domain shared.dev --evict-unmanaged
check - --force kubehz node drain --name worker-1 --domain shared.dev
check - kubehz node cordon --name worker-1 --domain shared.dev --force
# A failure before the send (nothing listens on the port): both print the
# "unreachable" line, and not the lines of an unknown result. curl -sS
# prints its own line first; the Go binary has no such line.
for verb in cordon uncordon drain; do
  KUBEHZ_TOKEN=parity-dummy check '^curl: \([0-9]+\) ' kubehz node "${verb}" --name worker-1 --domain closed.dev --space-id sp-1a2b3c4d
done
KUBEHZ_TOKEN=parity-dummy check '^curl: \([0-9]+\) ' kubehz node drain --name worker-1 --domain closed.dev --space-id sp-1a2b3c4d --timeout 600 --evict-unmanaged
KUBEHZ_TOKEN=parity-dummy check '^curl: \([0-9]+\) ' kubehz node cordon --name worker-1 --domain closed.dev

# ── handover: usage errors and bundle checks (no node touched) ──────────────
check_parse - kubehz handover receive
check_parse - kubehz handover preseed --bundle "${WORK}/bundle"
check - kubehz handover receive --bundle /nonexistent
check - kubehz handover receive --bundle "${WORK}/bundle" --snapshot /nonexistent
check - kubehz handover preseed --bundle "${WORK}/bundle" --node 203.0.113.7
check - kubehz handover preseed --bundle /nonexistent --node 203.0.113.7
check - kubehz handover receive --bundle "${WORK}/notarchive"
check - kubehz h r -b "${WORK}/notarchive"

# ── dispatch: unknown subcommands ───────────────────────────────────────────
check_parse - kubehz bogus
check_parse - kubehz node bogus
check_parse - kubehz handover bogus

# ── node maintenance (a Space) against the https stub ───────────────────────
# The stub answers POST /api/spaces/sp-1a2b3c4d/nodes/<name>/<action> by the
# node name: an accepted request, each `replaced` value, a 2xx that is not
# the answer of the route, each refusal code of the three routes, the
# answers of a gateway (504, 502, a 503 with no code), a connection that
# ends with no answer, a hostile refusal, and a 404 for any other name.
# acme.dev finds the space by its slug (acme), yes.dev finds the space with
# the hostile name (slug yes, no maintenance routes), nospace.dev finds none.
# `lo kubehz status` reads the node list with the cordon and maintenance
# fields.
if [[ -n "${STUB_PORT}" ]]; then
  for slug in acme yes nospace; do
    mk "${slug}.dev" <<EOF
kind: Kubehz
metadata:
  name: ${slug}
spec:
  kubehz:
    hosting: shared
    apiUrl: https://127.0.0.1:${STUB_PORT}
EOF
  done
  # bslug.dev: a slug with backslashes, as typed (no space has it).
  # hstub.dev: a hosted cluster on the stub, for the token check of the
  # hosted node commands.
  mk bslug.dev <<EOF
kind: Kubehz
metadata:
  name: bslug
spec:
  kubehz:
    hosting: shared
    apiUrl: https://127.0.0.1:${STUB_PORT}
    space:
      slug: 'a\\\\b\e[31m'
EOF
  mk hstub.dev <<EOF
kind: KubeOne
metadata:
  name: hstub
spec:
  kubehz:
    hosting: hosted
    access: managed
    apiUrl: https://127.0.0.1:${STUB_PORT}
EOF
  # hstub-moved.dev: a hosted cluster whose live read replies with a
  # redirect.
  mk hstub-moved.dev <<EOF
kind: KubeOne
metadata:
  name: hstub-moved
spec:
  kubehz:
    hosting: hosted
    access: managed
    apiUrl: https://127.0.0.1:${STUB_PORT}
EOF
  export SSL_CERT_FILE="${WORK}/stub.pem" CURL_CA_BUNDLE="${WORK}/stub.pem" KUBEHZ_TOKEN=parity-jwt

  check_api - kubehz node cordon --name worker-1 --domain acme.dev
  check_api - kubehz node uncordon --name worker-1 --domain acme.dev
  check_api - kubehz node drain --name worker-1 --domain acme.dev
  check_api - kubehz node drain -n worker-1 --domain acme.dev --timeout 0600 --evict-unmanaged
  check_api - kubehz node drain --name worker-1 --domain acme.dev --evict-unmanaged
  check_api - kubehz node drain --name worker-2 --domain acme.dev --timeout 3600
  check_api - kubehz node cordon --name worker-2 --domain acme.dev
  check_api - kubehz node uncordon --name worker-2 --domain acme.dev
  check_api - kubehz node cordon --name html-1 --domain acme.dev
  check_api - kubehz node cordon --name odd-1 --domain acme.dev
  check_api - kubehz node drain --name worker-10 --domain acme.dev
  check_api - kubehz node cordon --name worker-11 --domain acme.dev
  check_api - kubehz node uncordon --name worker-12 --domain acme.dev
  # No answer after the send. curl -sS prints its own line first (its code
  # and text depend on the curl and TLS versions: 52 "Empty reply from
  # server", or 56 "unexpected eof"); the Go binary has no such line.
  check_api '^curl: \([0-9]+\) ' kubehz node cordon --name drop-1 --domain acme.dev
  check_api - kubehz node cordon --name joining-1 --domain acme.dev
  check_api - kubehz node drain --name worker-3 --domain acme.dev
  check_api - kubehz node drain --name worker-4 --domain acme.dev
  for name in worker-5 worker-6 worker-7 worker-9 hostile-1; do
    check_api - kubehz node cordon --name "${name}" --domain acme.dev
  done
  check_api - kubehz node uncordon --name worker-8 --domain acme.dev
  # No call of the space API follows a redirect: it is refused, with its
  # status and the host that the Location names, and the stub log holds
  # one request (moved-2 points at a path of this stub). A Location with a
  # user part, none, and one that does not parse name no host.
  check_api - kubehz node cordon --name moved-1 --domain acme.dev
  kc_reason "cordon, a redirect with a user part" "the api replied to POST /api/spaces/sp-1a2b3c4d/nodes/moved-1/cordon with HTTP 302, a redirect to an unknown address."
  kc_reason "cordon, a redirect, the help" "  lo follows no redirect on this call, because it carries the token. Set spec.kubehz.apiUrl to the address that replies without a redirect."
  check_api - kubehz node cordon --name moved-4 --domain acme.dev
  kc_reason "cordon, a Location that does not parse" "the api replied to POST /api/spaces/sp-1a2b3c4d/nodes/moved-4/cordon with HTTP 302, a redirect to an unknown address."
  check_api - kubehz node drain --name moved-2 --domain acme.dev
  kc_reason "drain, a redirect to this stub" "the api replied to POST /api/spaces/sp-1a2b3c4d/nodes/moved-2/drain with HTTP 308, a redirect to 127.0.0.1:${STUB_PORT}."
  check_api - kubehz node uncordon --name moved-3 --domain acme.dev
  kc_reason "uncordon, a redirect with no Location" "with HTTP 303, a redirect to an unknown address."
  check_api - kubehz node drain --name ghost-1 --domain acme.dev
  check_api - kubehz node cordon --name worker-1 --domain yes.dev
  check_api - kubehz node cordon --name worker-1 --domain nospace.dev
  check_api - kubehz node cordon --name worker-1 --domain nospace.dev --space-id sp-1a2b3c4d
  KUBEHZ_TOKEN=wrong check_api - kubehz node cordon --name worker-1 --domain acme.dev
  KUBEHZ_TOKEN=wrong check_api - kubehz node cordon --name worker-1 --domain acme.dev --space-id sp-1a2b3c4d
  check_api - kubehz status --domain acme.dev
  check_api_none - kubehz node drain --name worker-1 --domain acme.dev --timeout 30
  check_api_none - kubehz node cordon --name worker-1 --domain acme.dev --space-id 'sp-1/../x'
  # A control character in KUBEHZ_TOKEN (a CR from a file with CRLF line
  # ends, a tab): both refuse it in the shared node preflight with the same
  # two lines, and neither sends a request: with --space-id, with the space
  # list, and on the hosted node commands (status, join --print-only and
  # remove, with --cluster-id and with the cluster of the domain).
  for token in $'parity-jwt\r' $'parity\tjwt'; do
    KUBEHZ_TOKEN="${token}" check_api_none - kubehz node cordon --name worker-1 --domain acme.dev --space-id sp-1a2b3c4d
    KUBEHZ_TOKEN="${token}" check_api_none - kubehz node drain --name worker-1 --domain acme.dev --space-id sp-1a2b3c4d --timeout 600
    KUBEHZ_TOKEN="${token}" check_api_none - kubehz node uncordon --name worker-1 --domain acme.dev
    KUBEHZ_TOKEN="${token}" check_api_none - kubehz node status --domain hstub.dev --cluster-id cl-1a2b3c4d
    KUBEHZ_TOKEN="${token}" check_api_none - kubehz node status --domain hstub.dev
    KUBEHZ_TOKEN="${token}" check_api_none - kubehz node join --print-only --domain hstub.dev --cluster-id cl-1a2b3c4d --pool metal
    KUBEHZ_TOKEN="${token}" check_api_none - kubehz node join --print-only --domain hstub.dev
    KUBEHZ_TOKEN="${token}" check_api_none - kubehz node remove --name worker-1 --domain hstub.dev --cluster-id cl-1a2b3c4d
    KUBEHZ_TOKEN="${token}" check_api_none - kubehz node remove --name worker-1 --domain hstub.dev
  done
  # The 503 refusals of a hosted node remove: NODE_NOT_REMOVED names the
  # wait of the body in seconds, NODE_REMOVE_RESULT_UNKNOWN sends the user
  # to the node list first, JOIN_TICKET_BUSY names the wait too, the value
  # of the wait counts and not its form (1000.0), and a wait that is
  # absent, a string, a fraction or above an hour gives "shortly". Each
  # kc_reason holds the whole help line of its code: two equal outputs
  # could both be wrong.
  check_api - kubehz node status --domain hstub.dev --cluster-id cl-moved301
  kc_reason "status, a redirect to http" "the api replied to GET /api/clusters/cl-moved301/nodes with HTTP 302, a redirect to 127.0.0.1:${STUB_PORT}."
  check_api - kubehz node status --domain hstub.dev --cluster-id cl-moved302
  kc_reason "status, a redirect to another host" "the api replied to GET /api/clusters/cl-moved302/nodes with HTTP 302, a redirect to elsewhere.example."
  # The live read of a hosted cluster follows no redirect either: lo
  # status refuses it and shows the status of the list.
  check_api - kubehz status --domain hstub-moved.dev
  kc_reason "status, a redirect of the live read" "the api replied to GET /api/clusters/cl-moved303 with HTTP 302, a redirect to elsewhere.example."
  if grep -qF -- "Status:  Creating (id: cl-moved303, from the list: lo could not read the live status)" "${WORK}/go.out"; then
    echo "ok: the status of the list (status, a redirect of the live read)"
  else
    fail "the status of the list (status, a redirect of the live read): $(head -c 300 "${WORK}/go.out")"
  fi
  check_api - kubehz node remove --name moved-1 --domain hstub.dev --cluster-id cl-1a2b3c4d
  kc_reason "remove, a redirect" "the api replied to DELETE /api/clusters/cl-1a2b3c4d/nodes/moved-1 with HTTP 307, a redirect to 127.0.0.1:${STUB_PORT}."
  check_api - kubehz node remove --name remove-1 --domain hstub.dev --cluster-id cl-1a2b3c4d
  kc_reason "remove, not removed, 5 seconds" "The node is still in the cluster. Run this command again in 5 seconds."
  check_api - kubehz node remove --name remove-2 --domain hstub.dev --cluster-id cl-1a2b3c4d
  kc_reason "remove, result unknown" "Read the node list before a retry:  lo kubehz node status"
  check_api - kubehz node remove --name remove-3 --domain hstub.dev --cluster-id cl-1a2b3c4d
  kc_reason "remove, no wait" "The node is still in the cluster. Run this command again shortly."
  check_api - kubehz node remove --name remove-4 --domain hstub.dev --cluster-id cl-1a2b3c4d
  kc_reason "remove, result unknown, 1 second" "If the node is still there, run this command again in 1 second."
  check_api - kubehz node remove --name remove-5 --domain hstub.dev --cluster-id cl-1a2b3c4d
  kc_reason "remove, a wait that is a string" "The node is still in the cluster. Run this command again shortly."
  check_api - kubehz node remove --name remove-6 --domain hstub.dev --cluster-id cl-1a2b3c4d
  kc_reason "remove, a wait above an hour" "The node is still in the cluster. Run this command again shortly."
  check_api - kubehz node remove --name remove-8 --domain hstub.dev --cluster-id cl-1a2b3c4d
  kc_reason "remove, a whole wait in the form of a fraction" "The node is still in the cluster. Run this command again in 1000 seconds."
  check_api - kubehz node remove --name remove-9 --domain hstub.dev --cluster-id cl-1a2b3c4d
  kc_reason "remove, a fraction" "The node is still in the cluster. Run this command again shortly."
  # Number forms that json.dumps does not write (the stub sends them as
  # written): the value counts, not its form. 36.01e2 is above an hour, and
  # 1e400 is too large for a float.
  check_api - kubehz node remove --name remove-10 --domain hstub.dev --cluster-id cl-1a2b3c4d
  kc_reason "remove, 5e0" "The node is still in the cluster. Run this command again in 5 seconds."
  check_api - kubehz node remove --name remove-11 --domain hstub.dev --cluster-id cl-1a2b3c4d
  kc_reason "remove, 1E3" "The node is still in the cluster. Run this command again in 1000 seconds."
  check_api - kubehz node remove --name remove-12 --domain hstub.dev --cluster-id cl-1a2b3c4d
  kc_reason "remove, 36.01e2" "The node is still in the cluster. Run this command again shortly."
  check_api - kubehz node remove --name remove-13 --domain hstub.dev --cluster-id cl-1a2b3c4d
  kc_reason "remove, 1e400" "The node is still in the cluster. Run this command again shortly."
  check_api - kubehz node remove --name remove-7 --domain hstub.dev --cluster-id cl-1a2b3c4d
  kc_reason "remove, join changes busy" "The platform is busy with other join changes."
  kc_reason "remove, join changes busy, the wait" "  Run this command again in 5 seconds."
  # The 503 refusals of a hosted join mint: JOIN_TICKET_NOT_MINTED names the
  # wait of the body, JOIN_TICKET_RESULT_UNKNOWN says that a ticket for the
  # node can exist, that it holds a node slot, that the next mint revokes
  # it and how to free the slot, and JOIN_TICKET_BUSY with no wait gives
  # "shortly".
  check_api - kubehz node join --print-only --name moved-1 --domain hstub.dev --cluster-id cl-1a2b3c4d --pool metal
  kc_reason "join, a redirect of the mint" "the api replied to POST /api/clusters/cl-1a2b3c4d/nodes/join-token with HTTP 302, a redirect to elsewhere.example."
  check_api - kubehz node join --print-only --name mint-1 --domain hstub.dev --cluster-id cl-1a2b3c4d --pool metal
  kc_reason "join, not minted" "No join ticket was minted for this node."
  kc_reason "join, not minted, the wait" "  Run this command again in 5 seconds."
  check_api - kubehz node join --print-only --name mint-2 --domain hstub.dev --cluster-id cl-1a2b3c4d --pool metal
  kc_reason "join, result unknown" "exist, but lo did not get it. It holds a node slot for about ten minutes."
  kc_reason "join, result unknown, the revoke" "The next mint for this node name revokes that ticket."
  kc_reason "join, result unknown, the wait" "Run this command again in 5 seconds, or free the slot now:"
  kc_reason "join, result unknown, the remove" "    lo kubehz node remove --name <node-name>"
  check_api - kubehz node join --print-only --name mint-3 --domain hstub.dev --cluster-id cl-1a2b3c4d --pool metal
  kc_reason "join, busy" "The platform is busy with other join changes."
  kc_reason "join, busy, no wait" "  Run this command again shortly."
  # A backslash in the slug prints as typed in both (error() of the bash
  # tree prints the message as it is).
  check_api - kubehz node cordon --name worker-1 --domain bslug.dev

  # `lo kubehz join` with no join script from the api: each implementation
  # writes the ticket to a fresh private directory below TMPDIR and prints
  # its path (the random part normalized). join_post records the file
  # (its bytes, 0600 in a 0700 directory) and the count of entries; the
  # records must match, and each must match the EXPECTED record (the
  # stub's ticket and a newline, the modes): two equal wrong records fail
  # too. A ticket with a trailing newline, a NUL or a CR is
  # refused by both, with no file. A path-shaped node name is refused
  # before the mint: the space lookup (a GET) goes out, no join-token POST.
  join_pre() {
    agent_pre
    rm -rf "${WORK}/jtmp"
    mkdir -m 700 "${WORK}/jtmp"
  }
  join_post() {
    agent_post "${1}"
    local f
    {
      for f in "${WORK}"/jtmp/kubehz-join-*/kubehz-join-*.token; do
        [[ -e "${f}" ]] || continue
        echo "${f##*/}"
        stat -c '%a' "${f%/*}" "${f}"
        od -An -c "${f}"
      done
      echo "entries: $(find "${WORK}/jtmp" -mindepth 1 | wc -l)"
    } > "${WORK}/join.${1}"
  }
  parity_normalize() { sed -i -E 's|kubehz-join-[A-Za-z0-9]+/|kubehz-join-RANDOM/|g' "$@"; }
  # join_expect <want> <node>: the record join_post must write. The
  # ticket is the stub's (built here from its two parts).
  join_expect() {
    if [[ "${1}" == file ]]; then
      printf '%s.%s\n' a1b2c3 d4e5f6g7h8i9j0k1 > "${WORK}/join.ticket"
      {
        echo "kubehz-join-${2}.token"
        printf '%s\n' 700 600
        od -An -c "${WORK}/join.ticket"
        echo "entries: 2"
      } > "${WORK}/join.expect"
    else
      echo "entries: 0" > "${WORK}/join.expect"
    fi
  }
  # check_join <allow|-> <want-file|no-file> <argv...>: check_api with the
  # ticket files compared.
  check_join() {
    local allow="${1}" want="${2}"
    shift 2
    TMPDIR="${WORK}/jtmp" PARITY_PRE_EACH=join_pre PARITY_POST_EACH=join_post check "${allow}" "$@"
    if [[ "${want}" == file ]] && ! grep -q '^entries: 2$' "${WORK}/join.go"; then
      fail "ticket file lo $* — the Go run wrote no ticket file: $(head -c 200 "${WORK}/join.go")"
    elif [[ "${want}" == no-file ]] && ! grep -q '^entries: 0$' "${WORK}/join.go"; then
      fail "ticket file lo $* — the Go run wrote a file: $(head -c 200 "${WORK}/join.go")"
    elif ! parity::state_same "${WORK}/join.bash" "${WORK}/join.go" "ticket file lo $*"; then
      failures=$((failures + 1))
    fi
    join_expect "${want}" "${3}"
    parity::state_same "${WORK}/join.expect" "${WORK}/join.go" "expected ticket file (Go) lo $*" || failures=$((failures + 1))
    parity::state_same "${WORK}/join.expect" "${WORK}/join.bash" "expected ticket file (bash) lo $*" || failures=$((failures + 1))
    if [[ ! -s "${WORK}/req.go" ]]; then
      fail "requests lo $* — the Go run sent nothing; the diff proves nothing"
    elif diff -q "${WORK}/req.bash" "${WORK}/req.go" >/dev/null; then
      echo "ok: requests lo $*"
    else
      fail "requests lo $* — the two implementations sent different requests:"
      diff "${WORK}/req.bash" "${WORK}/req.go" | head -10 | sed 's/^/  /' || true
    fi
  }
  check_join "${UNBOUND}" file kubehz join worker-1 --domain acme.dev
  # The join ticket of a Space follows no redirect either.
  check_api "${UNBOUND}" kubehz join moved-1 --domain acme.dev
  kc_reason "space join, a redirect" "the api replied to POST /api/spaces/sp-1a2b3c4d/join-token with HTTP 302, a redirect to elsewhere.example."
  for node in worker-nl worker-nul worker-cr; do
    check_join "${UNBOUND}" no-file kubehz join "${node}" --domain acme.dev
  done
  TMPDIR="${WORK}/jtmp" check_api "${UNBOUND}" kubehz join ../escaped --domain acme.dev
  if grep -q 'join-token' "${WORK}/req.go" "${WORK}/req.bash"; then
    fail "lo kubehz join ../escaped --domain acme.dev — a refused node name was minted"
  else
    echo "ok: no mint lo kubehz join ../escaped --domain acme.dev"
  fi
  # TMPDIR=<safe>/link/.. with link pointing to <unsafe>/child: ".." goes
  # up from the target of the link (the kernel's walk), so both check
  # <unsafe>, which its group can write, and refuse it before the mint (the
  # space lookup goes out, no join-token POST). A lexical clean of the
  # path would check <safe>, pass and mint.
  rm -rf "${WORK}/jlink"
  mkdir -m 700 "${WORK}/jlink" "${WORK}/jlink/safe"
  mkdir -m 770 "${WORK}/jlink/unsafe"
  mkdir -m 700 "${WORK}/jlink/unsafe/child"
  ln -s "${WORK}/jlink/unsafe/child" "${WORK}/jlink/safe/link"
  TMPDIR="${WORK}/jlink/safe/link/.." check_api "${UNBOUND}" kubehz join worker-1 --domain acme.dev
  if grep -q 'join-token' "${WORK}/req.go" "${WORK}/req.bash"; then
    fail "lo kubehz join worker-1 (TMPDIR <safe>/link/..) — a TMPDIR its group can write was minted"
  elif ! grep -q 'jlink/unsafe is writable by its group' "${WORK}/go.err" \
    || ! grep -q 'jlink/unsafe is writable by its group' "${WORK}/bash.err"; then
    fail "lo kubehz join worker-1 (TMPDIR <safe>/link/..) — the check did not read the target of the link"
  else
    echo "ok: .. after a link lo kubehz join worker-1 --domain acme.dev"
  fi
  rm -rf "${WORK}/jlink"
  unset -f parity_normalize
  # The contract on the Go side alone: 0 on success, 1 on a refusal.
  expect_rc 0 kubehz node cordon --name worker-1 --domain acme.dev
  expect_rc 1 kubehz node cordon --name joining-1 --domain acme.dev
  expect_rc 1 kubehz node drain --name ghost-1 --domain acme.dev
  expect_rc 1 kubehz node cordon --name html-1 --domain acme.dev
  expect_rc 1 kubehz node drain --name worker-10 --domain acme.dev
  expect_rc 1 kubehz node cordon --name drop-1 --domain acme.dev

  unset SSL_CERT_FILE CURL_CA_BUNDLE KUBEHZ_TOKEN
fi

# ── re-enroll against the https stub: a refused lookup and rotation ─────────
# The stub answers the cluster list by the domain of the query. It refuses
# the lookup of reenroll-read.dev (a token without the read scope: the help
# names both scopes), reenroll-hostile.dev (an OSC title, a BEL, a CR and
# a LF before a line of lo, a code that is not a code, and a message past
# 256 characters), reenroll-bare.dev (the code and the message outside
# .data), reenroll-odd.dev (a .data string and a message object),
# reenroll-nlcode.dev (a line break in the code and in the message),
# reenroll-twovalue.dev and reenroll-twocode.dev (two JSON values: the second
# one holds a line of lo, or another code) and reenroll-trailing.dev (text
# after the JSON value). lo reads only the first JSON value of an answer.
# reenroll-rotate.dev and reenroll-long.dev have one cluster each, and the
# stub refuses their rotation: a 403 of an agent key, and a 409 with the
# hostile message outside .data. kubectl gives both implementations the
# same agent token, so the request logs also compare the hash of the POST.
# stderr_line <label> <line>: both stderr files hold the line as a whole.
# A failure shows both stderr files, with cat -v: a server string can hold
# control characters.
stderr_line() {
  if grep -qxF -- "${2}" "${WORK}/go.err" && grep -qxF -- "${2}" "${WORK}/bash.err"; then
    echo "ok: ${1} prints: ${2}"
  else
    fail "${1}: want the line ${2} in both, got go: $(head -c 300 "${WORK}/go.err" | cat -v), bash: $(head -c 300 "${WORK}/bash.err" | cat -v)"
  fi
}
# reenroll_line <case> <line>: stderr_line for a re-enroll case.
reenroll_line() { stderr_line "re-enroll ${1}" "${2}"; }
REENROLL_CASES=(read hostile bare odd nlcode twovalue twocode trailing rotate long moved rotmoved)
if [[ -n "${STUB_PORT}" ]]; then
  for c in "${REENROLL_CASES[@]}"; do
    mk "reenroll-${c}.dev" <<EOF2
kind: KubeOne
metadata:
  name: reenroll-${c}
spec:
  kubehz:
    access: registered
    apiUrl: https://127.0.0.1:${STUB_PORT}
EOF2
  done
  parity::stub "${PROJ}" kubectl <<'SH'
#!/usr/bin/env bash
# Parity stub: the agent token of re-enroll (base64 of khz_agt_parity), and
# no other call.
[[ "$*" == "-n kubehz-system get secret kubehz-agent -o jsonpath={.data.agent-token}" ]] || exit 1
printf '%s' a2h6X2FndF9wYXJpdHk=
SH
  export SSL_CERT_FILE="${WORK}/stub.pem" CURL_CA_BUNDLE="${WORK}/stub.pem" KUBEHZ_TOKEN=parity-jwt
  for c in "${REENROLL_CASES[@]}"; do
    check_api - kubehz re-enroll --domain "reenroll-${c}.dev"
    refused="[error] kubehz: the cluster lookup for reenroll-${c}.dev was refused"
    case "${c}" in
      read | rotate)
        kc_reason "re-enroll ${c}, the help of a 403" \
          "the read scope for the lookup and the clusters:write scope for the rotation" ;;
      hostile | long)
        # Two equal outputs could both show the server string as it came.
        if grep -q -e $'\e' -e $'\a' -e '^\[info\]' "${WORK}/go.out" "${WORK}/go.err" "${WORK}/bash.out" "${WORK}/bash.err"; then
          fail "re-enroll ${c}: a control character or a line of the server string"
        elif ! grep -qF -- $'x\xe2\x80\xa6' "${WORK}/go.err"; then
          fail "re-enroll ${c}: the message is not clipped"
        else
          echo "ok: re-enroll ${c} prints the server string on one line, clipped"
        fi ;;
      bare) reenroll_line "${c}" "${refused} (HTTP 401 UNAUTHORIZED): Invalid or expired API token" ;;
      odd) reenroll_line "${c}" "${refused} (HTTP 400 BAD_REQUEST)" ;;
      nlcode) reenroll_line "${c}" "${refused} (HTTP 400): slug: invalid" ;;
      twovalue)
        reenroll_line "${c}" "${refused} (HTTP 409): a"
        if grep -q -e '^\[info\]' "${WORK}/go.out" "${WORK}/go.err" "${WORK}/bash.out" "${WORK}/bash.err"; then
          fail "re-enroll ${c}: the second JSON value printed a line"
        fi ;;
      twocode) reenroll_line "${c}" "${refused} (HTTP 409 FIRST): a" ;;
      trailing) reenroll_line "${c}" "${refused} (HTTP 409 CONFLICT): taken" ;;
      moved)
        # A redirect of the lookup: the refusal, and no line of re-enroll.
        kc_reason "re-enroll ${c}, a redirect of the lookup" "the api replied to GET /api/clusters with HTTP 302, a redirect to elsewhere.example."
        if grep -q -e 'was refused' -e 'no cluster found' "${WORK}/go.err" "${WORK}/bash.err"; then
          fail "re-enroll ${c}: a line of re-enroll after the refusal"
        fi ;;
      rotmoved)
        # A redirect of the rotation: the refusal, and no line of re-enroll.
        kc_reason "re-enroll ${c}, a redirect of the rotation" "the api replied to POST /api/clusters/cl-0e0e0003/agent-token with HTTP 307, a redirect to elsewhere.example."
        if grep -q -e 're-enroll refused' -e 'scope' "${WORK}/go.err" "${WORK}/bash.err"; then
          fail "re-enroll ${c}: a line of re-enroll after the refusal"
        fi ;;
    esac
  done
  # The status command on the same domain: the refusal, and the HTTP
  # status with no advice about the token.
  check_api - kubehz status --domain reenroll-moved.dev
  kc_reason "status, a redirect of the list" "the api replied to GET /api/clusters with HTTP 302, a redirect to elsewhere.example."
  if grep -qxF -- "Status:  unknown (HTTP 302)" "${WORK}/go.out"; then
    echo "ok: the status of a redirected list"
  else
    fail "status, a redirect of the list: $(head -c 300 "${WORK}/go.out")"
  fi
  # The contract on the Go side alone: 1 on each refusal.
  expect_rc 1 kubehz re-enroll --domain reenroll-read.dev
  expect_rc 1 kubehz re-enroll --domain reenroll-rotate.dev
  parity::stub_kubectl_fail "${PROJ}"
  unset SSL_CERT_FILE CURL_CA_BUNDLE KUBEHZ_TOKEN
fi

# ── deregister: a refused delete prints the server strings on one line ──────
# The stub has one cluster for each domain and refuses its delete:
# delete-hostile.dev with server strings (an OSC title, a BEL, CR and LF, a
# line of lo, more than 256 characters) and a code of another shape, and
# delete-twovalue.dev with two JSON values, the second one holding the line
# of a removed cluster. lo reads only the first JSON value of an answer.
# HCLOUD_TOKEN is not set here, so deregister makes no Hetzner call. Neither
# implementation of deregister reads the kind; KubeOne is the kind of the
# other registered domains here (reg.dev).
DELETE_CASES=(hostile twovalue moved delmoved)
if [[ -n "${STUB_PORT}" ]]; then
  for c in "${DELETE_CASES[@]}"; do
    mk "delete-${c}.dev" <<EOF2
kind: KubeOne
metadata:
  name: delete-${c}
spec:
  cluster:
    domain: delete-${c}.dev
  kubehz:
    access: registered
    apiUrl: https://127.0.0.1:${STUB_PORT}
EOF2
  done
  export SSL_CERT_FILE="${WORK}/stub.pem" CURL_CA_BUNDLE="${WORK}/stub.pem" KUBEHZ_TOKEN=parity-jwt
  for c in "${DELETE_CASES[@]}"; do
    check_api - kubehz deregister --domain "delete-${c}.dev"
    case "${c}" in
      hostile)
        # Two equal outputs could both show the server string as it came.
        if grep -q -e $'\e' -e $'\a' -e '^\[info\]' "${WORK}/go.out" "${WORK}/go.err" "${WORK}/bash.out" "${WORK}/bash.err"; then
          fail "deregister ${c}: a control character or a line of the server string"
        elif ! grep -qF -- $'x\xe2\x80\xa6. The registration was not removed.' "${WORK}/go.err"; then
          fail "deregister ${c}: the message is not clipped"
        else
          echo "ok: deregister ${c} prints the server string on one line, clipped"
        fi ;;
      twovalue)
        stderr_line "deregister ${c}" "[error] kubehz: delete refused for delete-${c}.dev (cl-0d0d0002): HTTP 409 FIRST: a. The registration was not removed."
        if grep -q -e 'removed from the platform' "${WORK}/go.out" "${WORK}/go.err" "${WORK}/bash.out" "${WORK}/bash.err"; then
          fail "deregister ${c}: the second JSON value printed a line"
        fi ;;
      moved)
        # A redirect of the lookup: the refusal, no line of deregister,
        # and no delete.
        kc_reason "deregister ${c}, a redirect of the lookup" "the api replied to GET /api/clusters with HTTP 302, a redirect to elsewhere.example."
        if grep -q -e 'cannot read the cluster registry' "${WORK}/go.err" "${WORK}/bash.err"; then
          fail "deregister ${c}: a line of deregister after the refusal"
        fi ;;
      delmoved)
        # A redirect of the delete: the refusal, then the refused delete
        # with the status alone.
        kc_reason "deregister ${c}, a redirect of the delete" "the api replied to DELETE /api/clusters/cl-0d0d0003 with HTTP 302, a redirect to elsewhere.example."
        stderr_line "deregister ${c}" "[error] kubehz: delete refused for delete-${c}.dev (cl-0d0d0003): HTTP 302. The registration was not removed." ;;
    esac
  done
  # The contract on the Go side alone: 1 on a refused delete.
  expect_rc 1 kubehz deregister --domain delete-hostile.dev
  unset SSL_CERT_FILE CURL_CA_BUNDLE KUBEHZ_TOKEN
fi

# ── register: lo sends its stored bind secret ──────────────────────────────
# Every register mode sends the value of .kubehz-bind as bindSecret, so a
# re-run keeps the same cluster record. These cases need an api, so they run
# against the https stub (see its section above). After each run, the
# request log and the stored .kubehz-bind join that run's stdout, so the
# diff covers the request bodies and the stored secret.
BIND_STORED=9f1c2b3a4d5e6f70819a2b3c4d5e6f70819a2b3c4d5e6f70819a2b3c4d5e6f70
if [[ -n "${STUB_PORT}" ]]; then
  mk bind-reg.dev <<EOF
kind: Lo
metadata:
  name: bind-reg
spec:
  cluster:
    domain: bind-reg.dev
  kubehz:
    access: registered
    apiUrl: https://127.0.0.1:${STUB_PORT}
EOF
  export SSL_CERT_FILE="${WORK}/stub.pem" CURL_CA_BUNDLE="${WORK}/stub.pem"
  # BIND_FIXTURE: what the slot .kubehz-bind holds before each run: a valid
  # value, one with a trailing newline, one in upper case, a valid value in
  # a file nobody may read, a valid value with 200 kB after it, a
  # directory, a link to a directory, or no file. The khzb_ form too: a
  # valid one (digits and letters in the hex), one with an upper-case
  # prefix, and 64 hex, a newline and 4 bytes (69 bytes with a line of 64
  # hex). And 64 hex with a NUL and 4 bytes after or before it (69 bytes, no
  # newline), 64 hex with khzb_ at the end, and 69 hex with no prefix.
  BIND_PREFIXED="khzb_$(printf '0123456789abcdef%.0s' 1 2 3 4)"
  bind_reset() {
    rm -rf "${CL}/bind-reg.dev/.kubehz-bind" "${WORK}/bind-target"
    : > "${STUB_LOG}"
    case "${BIND_FIXTURE}" in
      valid) printf %s "${BIND_STORED}" > "${CL}/bind-reg.dev/.kubehz-bind" ;;
      newline) printf '%s\n' "${BIND_STORED}" > "${CL}/bind-reg.dev/.kubehz-bind" ;;
      upper) printf %s "${BIND_STORED^^}" > "${CL}/bind-reg.dev/.kubehz-bind" ;;
      prefixed) printf %s "${BIND_PREFIXED}" > "${CL}/bind-reg.dev/.kubehz-bind" ;;
      prefixed-upper) printf %s "KHZB_${BIND_PREFIXED#khzb_}" > "${CL}/bind-reg.dev/.kubehz-bind" ;;
      prefixed-nl69) printf '%s\nabcd' "${BIND_STORED}" > "${CL}/bind-reg.dev/.kubehz-bind" ;;
      nul69) printf '%s\0abcd' "${BIND_STORED}" > "${CL}/bind-reg.dev/.kubehz-bind" ;;
      nul69-first) printf 'abcd\0%s' "${BIND_STORED}" > "${CL}/bind-reg.dev/.kubehz-bind" ;;
      suffix) printf %s "${BIND_STORED}khzb_" > "${CL}/bind-reg.dev/.kubehz-bind" ;;
      hex69) printf %s "${BIND_STORED}${BIND_STORED:0:5}" > "${CL}/bind-reg.dev/.kubehz-bind" ;;
      unreadable)
        printf %s "${BIND_STORED}" > "${CL}/bind-reg.dev/.kubehz-bind"
        chmod 000 "${CL}/bind-reg.dev/.kubehz-bind"
        ;;
      oversized)
        { printf %s "${BIND_STORED}"; head -c 200000 /dev/zero | tr '\0' a; } > "${CL}/bind-reg.dev/.kubehz-bind"
        ;;
      directory) mkdir "${CL}/bind-reg.dev/.kubehz-bind" ;;
      dirlink)
        mkdir "${WORK}/bind-target"
        ln -s "${WORK}/bind-target" "${CL}/bind-reg.dev/.kubehz-bind"
        ;;
    esac
  }
  bind_record() {
    {
      echo "--- requests"
      cat "${STUB_LOG}"
      echo "--- .kubehz-bind"
      cat "${CL}/bind-reg.dev/.kubehz-bind" 2>/dev/null || echo "(none)"
      echo
      echo "--- clusters/bind-reg.dev"
      ls -A "${CL}/bind-reg.dev"
      echo "--- link target"
      ls -A "${WORK}/bind-target" 2>/dev/null || echo "(none)"
    } >> "${WORK}/${1}.out"
  }
  bind_check() { PARITY_PRE_EACH=bind_reset PARITY_POST_EACH=bind_record check "$@"; }
  BIND_FIXTURES=(valid newline upper prefixed prefixed-upper prefixed-nl69 nul69 nul69-first suffix hex69
    oversized directory dirlink missing)
  # root reads a 0000 file, so the case proves nothing there.
  [[ "$(id -u)" == 0 ]] || BIND_FIXTURES+=(unreadable)
  for BIND_FIXTURE in "${BIND_FIXTURES[@]}"; do
    bind_check "${UNBOUND}" kubehz register --domain bind-reg.dev            # fingerprint announce
    export KUBEHZ_TOKEN=khzt_parity
    bind_check "${UNBOUND}" kubehz register --domain bind-reg.dev            # bearer (direct claim)
    unset KUBEHZ_TOKEN
    export HCLOUD_TOKEN=hc_parity HCLOUD_API_BASE="https://127.0.0.1:${STUB_PORT}"
    bind_check "${UNBOUND}" kubehz register --domain bind-reg.dev            # claim key
    unset HCLOUD_TOKEN HCLOUD_API_BASE
  done

  # ── register: an answer whose bind secret is not one ──────────────────────
  # The stub answers these domains with a bindSecret that is no bind secret
  # (BAD_BIND in the stub): a final LF, a NUL inside, upper case, a number.
  # Each run starts with a valid stored .kubehz-bind. lo keeps it as it is and
  # warns once. The request log and the stored file join stdout.
  for BAD_DOMAIN in bad-lf.dev bad-nul.dev bad-upper.dev bad-number.dev; do
    mk "${BAD_DOMAIN}" <<EOF
kind: Lo
metadata:
  name: ${BAD_DOMAIN%%.*}
spec:
  cluster:
    domain: ${BAD_DOMAIN}
  kubehz:
    access: registered
    apiUrl: https://127.0.0.1:${STUB_PORT}
EOF
  done
  bad_reset() { printf %s "${BIND_STORED}" > "${CL}/${BAD_DOMAIN}/.kubehz-bind"; : > "${STUB_LOG}"; }
  bad_record() {
    {
      echo "--- requests"
      cat "${STUB_LOG}"
      echo "--- .kubehz-bind"
      cat "${CL}/${BAD_DOMAIN}/.kubehz-bind"
      echo
    } >> "${WORK}/${1}.out"
  }
  bad_check() { PARITY_PRE_EACH=bad_reset PARITY_POST_EACH=bad_record check "$@"; }
  for BAD_DOMAIN in bad-lf.dev bad-nul.dev bad-upper.dev bad-number.dev; do
    bad_check "${UNBOUND}" kubehz register --domain "${BAD_DOMAIN}"         # fingerprint announce
    export KUBEHZ_TOKEN=khzt_parity
    bad_check "${UNBOUND}" kubehz register --domain "${BAD_DOMAIN}"         # bearer (direct claim)
    unset KUBEHZ_TOKEN
    export HCLOUD_TOKEN=hc_parity HCLOUD_API_BASE="https://127.0.0.1:${STUB_PORT}"
    bad_check "${UNBOUND}" kubehz register --domain "${BAD_DOMAIN}"         # claim key
    unset HCLOUD_TOKEN HCLOUD_API_BASE
  done
  unset BAD_DOMAIN

  # ── register: a platform that stays unavailable (#312) ────────────────────
  # The stub refuses these domains every time: busy-reg.dev with 503 and
  # Retry-After 0, limit-reg.dev with 429 and Retry-After 00, bare-reg.dev
  # with 503 and no Retry-After, date-reg.dev with 503 and the date form,
  # odd-reg.dev with 503, Retry-After 0 and an escape sequence as its code.
  # Both implementations try 3 times and stop with the same error (no fall
  # back), or, without a Retry-After they read, try once and fall back with
  # the same warnings. The request log joins stdout. (The 60 s cap is pinned
  # by TestRegisterRetryBoundMatchesBash: a stub that makes both wait it
  # would add minutes to the harness.) moved-reg.dev replies with a
  # redirect: both refuse it, send one register call, and stop.
  for UNAV_DOMAIN in busy-reg.dev limit-reg.dev bare-reg.dev date-reg.dev odd-reg.dev moved-reg.dev; do
    mk "${UNAV_DOMAIN}" <<EOF
kind: Lo
metadata:
  name: ${UNAV_DOMAIN%%.*}
spec:
  cluster:
    domain: ${UNAV_DOMAIN}
  kubehz:
    access: registered
    apiUrl: https://127.0.0.1:${STUB_PORT}
EOF
  done
  unav_reset() { : > "${STUB_LOG}"; }
  unav_record() { { echo "--- requests"; cat "${STUB_LOG}"; } >> "${WORK}/${1}.out"; }
  unav_check() { PARITY_PRE_EACH=unav_reset PARITY_POST_EACH=unav_record check "$@"; }
  unav_check "${UNBOUND}" kubehz register --domain busy-reg.dev            # fingerprint announce
  unav_check "${UNBOUND}" kubehz register --domain limit-reg.dev           # 429
  unav_check "${UNBOUND}" kubehz register --domain date-reg.dev            # the date form: one try, the fall back
  unav_check "${UNBOUND}" kubehz register --domain odd-reg.dev             # the code is dropped
  moved_check() {
    unav_check "${UNBOUND}" kubehz register --domain moved-reg.dev
    kc_reason "register moved-reg.dev ${1}" "the api replied to POST /api/clusters/register with HTTP 307, a redirect to elsewhere.example."
    local n
    n=$(grep -c -e '"path": "/api/clusters/register"' "${WORK}/go.out")
    [[ "${n}" == 1 ]] || fail "register moved-reg.dev ${1}: ${n} register calls, want 1"
  }
  moved_check "(fingerprint announce)"
  export KUBEHZ_TOKEN=khzt_parity
  unav_check "${UNBOUND}" kubehz register --domain busy-reg.dev            # bearer (direct claim)
  unav_check "${UNBOUND}" kubehz register --domain bare-reg.dev            # one try each, then the fall back
  moved_check "(direct claim)"
  unset KUBEHZ_TOKEN
  export HCLOUD_TOKEN=hc_parity HCLOUD_API_BASE="https://127.0.0.1:${STUB_PORT}"
  unav_check "${UNBOUND}" kubehz register --domain busy-reg.dev            # claim key
  moved_check "(claim key)"
  unset HCLOUD_TOKEN HCLOUD_API_BASE UNAV_DOMAIN

  # ── register / deregister: the claim key in a shared Hetzner project ────
  # register replaces, and deregister deletes, only the claim key that lo
  # made for the cluster (the label lok8s.dev/kubehz-claim); a key without
  # the label (a person's, or one of an older lo) and a key of another
  # cluster stay, with a warning. The stub answers the key list by the key
  # name (SSH_KEYS). The request log joins stdout. Each run starts with no
  # .kubehz-bind: the claim-key answer hands out a bind secret, and the run
  # of the other implementation must not send it.
  for KEY_DOMAIN in own-key.dev legacy-key.dev other-key.dev moved-key.dev; do
    mk "${KEY_DOMAIN}" <<EOF
kind: Lo
metadata:
  name: ${KEY_DOMAIN%%.*}
spec:
  cluster:
    domain: ${KEY_DOMAIN}
  kubehz:
    access: registered
    apiUrl: https://127.0.0.1:${STUB_PORT}
EOF
  done
  key_reset() { rm -f "${CL}/${KEY_DOMAIN}/.kubehz-bind"; : > "${STUB_LOG}"; }
  key_check() { PARITY_PRE_EACH=key_reset PARITY_POST_EACH=unav_record check "$@"; }
  # The stdout of the harness is not a terminal, so a register prints the
  # placeholder in place of the one-time claim ticket (aa:bb in the stub),
  # and with --print-token it prints the ticket. ticket_record checks the
  # output of each implementation itself (TICKET_WANT: shown, hidden, or
  # none for a key that lo does not replace), before the request log joins
  # it: the comparison of the two outputs alone passes a bug that both
  # implementations share.
  ticket_record() {
    local out="${WORK}/${1}.out" err="${WORK}/${1}.err"
    local hidden_fp="  fingerprint: <hidden: one-time claim ticket>   (in Hetzner Console -> Security -> SSH keys, key 'kubehz-claim-${KEY_DOMAIN}'; 'lo kubehz register --domain ${KEY_DOMAIN} --print-token' registers again and shows a new ticket)"
    if [[ "${TICKET_WANT}" == shown ]]; then
      grep -qxF -- "  fingerprint: aa:bb   (also visible in Hetzner Console -> Security -> SSH keys)" "${out}" ||
        fail "${1}: lo kubehz register --domain ${KEY_DOMAIN} --print-token: no claim ticket on stdout"
    else
      ! grep -qF -- "aa:bb" "${out}" "${err}" ||
        fail "${1}: lo kubehz register --domain ${KEY_DOMAIN}: the claim ticket is in the output"
      [[ "${TICKET_WANT}" != hidden ]] || grep -qxF -- "${hidden_fp}" "${out}" ||
        fail "${1}: lo kubehz register --domain ${KEY_DOMAIN}: no placeholder line on stdout"
    fi
    unav_record "${1}"
  }
  ticket_check() { PARITY_PRE_EACH=key_reset PARITY_POST_EACH=ticket_record check "$@"; }
  export HCLOUD_TOKEN=hc_parity HCLOUD_API_BASE="https://127.0.0.1:${STUB_PORT}"
  for KEY_DOMAIN in own-key.dev legacy-key.dev other-key.dev; do
    TICKET_WANT=none
    [[ "${KEY_DOMAIN}" != own-key.dev ]] || TICKET_WANT=hidden
    ticket_check "${UNBOUND}" kubehz register --domain "${KEY_DOMAIN}"
  done
  # moved-key.dev: the key list replies with a redirect. Both refuse it,
  # upload no key, and fall back to the fingerprint announce.
  KEY_DOMAIN=moved-key.dev TICKET_WANT=none
  ticket_check "${UNBOUND}" kubehz register --domain "${KEY_DOMAIN}"
  kc_reason "register moved-key.dev" "the Hetzner Cloud api replied to GET /v1/ssh_keys with HTTP 302, a redirect to elsewhere.example."
  if grep -q -e '"path": "/v1/ssh_keys"' "${WORK}/go.out"; then
    fail "register moved-key.dev: a next call to the Hetzner Cloud api"
  fi
  KEY_DOMAIN=own-key.dev TICKET_WANT=shown
  ticket_check "${UNBOUND}" kubehz register --domain "${KEY_DOMAIN}" --print-token
  export KUBEHZ_TOKEN=parity-jwt
  for KEY_DOMAIN in own-key.dev legacy-key.dev other-key.dev moved-key.dev; do
    key_check - kubehz deregister --domain "${KEY_DOMAIN}"
  done
  kc_reason "deregister moved-key.dev" "the Hetzner Cloud api replied to GET /v1/ssh_keys with HTTP 302, a redirect to elsewhere.example."
  unset KUBEHZ_TOKEN HCLOUD_TOKEN HCLOUD_API_BASE KEY_DOMAIN TICKET_WANT
  unset SSL_CERT_FILE CURL_CA_BUNDLE BIND_FIXTURE BIND_FIXTURES BIND_PREFIXED
fi

report
