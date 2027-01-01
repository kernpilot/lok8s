#!/usr/bin/env bash
# parity-orchestrate.sh — differential test between the Go lo and the argsh
# lo for the orchestration surface: `lo up`, `lo down`, `lo clean`,
# `lo provision`, `lo destroy`, `lo bootstrap`, `lo status`, `lo registry`.
#
# Modeled on parity-test.sh: for every covered invocation, runs BOTH
# implementations (the Go binary, and the same binary routed to the frozen tree
# by the project file) against a synthetic project and diffs
# stdout, stderr, and exit codes. Absolute project paths are normalized to
# PROJ.
#
# NO LIVE STATE. These verbs create/delete kind clusters, stop Tilt sessions
# and remove docker containers/volumes — none of which a parity harness may
# touch (live kind clusters `local`/`kubehz-dev`, a Tilt on 10466 and live
# registry containers exist on dev machines). The synthetic project
# therefore gets its OWN .bin with STUB tilt/kind/docker/kubectl binaries
# (both implementations resolve tools through that directory first), so
# even the destructive invocations below only ever exec the stubs. Consent
# gates are driven with closed stdin (non-interactive → refusal). The real
# round-trip lives in hack/e2e-go-roundtrip.sh (Go binary only, synthetic
# cluster, opt-in).
#
# Usage: hack/parity-orchestrate.sh [path-to-go-lo]   (default: bin/lo)
source "$(dirname "${BASH_SOURCE[0]}")/lib/parity.sh"
parity::init "${1:-}"
# Creds/CI-ish toggles would change what a child sees (parity::init sets
# KUBECONFIG to a missing file).
unset KUSTOMIZE_PLUGIN_HOME LOK8S_NONINTERACTIVE LOK8S_FORCE_RECREATE LOK8S_REMOTE \
  CLOUD_DRY_RUN CLOUD_DRY_RUN_PATH HCLOUD_TOKEN HROBOT_USER HROBOT_PASSWORD \
  KAPPLY_TTY KAPPLY_POLL_INTERVAL SOURCE_DATE_EPOCH CI TILT_PORT \
  LOK8S_REGISTRY_IP_CACHE LOK8S_REGISTRY_JSON KIND_EXPERIMENTAL_DOCKER_NETWORK \
  KIND_CONFIG KIND_NODE_VERSION LOK8S_BOOTSTRAP_ONLY LOK8S_BOOTSTRAP_PARALLEL \
  KUBEHZ_TOKEN LOK8S_DOMAIN_EXPLICIT

# Registry state (durable configs + locks) must land under ${WORK}, never
# in the operator's real state dir.
export LO_REGISTRY_STATE_DIR="${WORK}/registry-state"
export XDG_STATE_HOME="${WORK}/xdg-state" XDG_CACHE_HOME="${WORK}/xdg-cache"
# Off-tty progress output must be deterministic in BOTH implementations:
# bash's kapply::_tty tests `[[ -w /dev/tty ]]` (true by permission bits even
# with no controlling terminal, after which the progress block sinks to
# /dev/null), the Go port actually opens /dev/tty — so in a tty-less sandbox
# they disagree unless the passthrough is forced. Same pin as the Go driver
# tests and the bats. The consent gates refuse under it exactly as they do
# on a closed stdin.
export LOK8S_NONINTERACTIVE=1
# Like with like on the registry TLS mint: the frozen tree needs the Secret
# plugin BINARY under .kustomize (absent in the synthetic project, so its
# `lo up` fails on "the Secret plugin is not built"), while the Go binary
# serves the generator in-process and would fail later, on the missing
# store. LO_RENDER=exec pins the Go side to the same subprocess pipeline the
# bash runs (docs/reference/go-migration.md, D19); the in-process mint has
# its own gate in internal/driver/lo (TestRegistriesTLSCertMintsInProcess).
export LO_RENDER=exec

# ── synthetic project ────────────────────────────────────────────────────────
parity::new_project "${PROJ}"
printf 'Tiltfile\n' > "${PROJ}/Tiltfile"

# Domains, one per routing axis:
#   alpha.dev    Lo, non-shared registries, tls off (no mkcert), .registries.json
#   shared.dev   Lo with a SHARED .registries.json (the ℹ branch of down)
#   tls.dev      Lo with tls: false spelled explicitly (the header's yq quirk)
#   beta.cloud   KubeOne (real-infrastructure gate; no provider)
#   gamma.app    deploy-only → beta.cloud
#   delta.app    deploy-only, no clusterRef
#   nokind.dev   cluster spec WITHOUT .kind (must never reach driver-destroy)
#   evil.dev     traversal-shaped .kind
mkdir -p "${PROJ}/clusters"/{alpha.dev,shared.dev,tls.dev,beta.cloud,gamma.app,delta.app,nokind.dev,evil.dev}
cat > "${PROJ}/clusters/alpha.dev/cluster.lok8s.yaml" <<'YAML'
kind: Lo
metadata:
  name: alpha
spec:
  runtime: kind
  kubernetes:
    version: v1.31.12@sha256:0f5cc49c5e73c0c2bb6e2df56e7df189240d83cf94edfa30946482eb08ec57d2
  network:
    name: paritynet
    cidr: 10.99.7.0/24
  registries:
    tls: false
YAML
cat > "${PROJ}/clusters/alpha.dev/.registries.json" <<'JSON'
{"shared": false, "project_network": "paritynet", "registries": [{"name": "build"}, {"name": "cache"}]}
JSON
cat > "${PROJ}/clusters/shared.dev/cluster.lok8s.yaml" <<'YAML'
kind: Lo
metadata:
  name: sharedc
spec:
  runtime: kind
  kubernetes:
    version: "v1.31.4"
  network:
    name: sharednet
    cidr: 10.99.8.0/24
  registries:
    shared:
      enabled: true
YAML
cat > "${PROJ}/clusters/shared.dev/.registries.json" <<'JSON'
{"shared": true, "project_network": "sharednet", "registries": [{"name": "build"}, {"name": "cache"}, {"name": "io-docker"}]}
JSON
cat > "${PROJ}/clusters/tls.dev/cluster.lok8s.yaml" <<'YAML'
kind: Lo
metadata:
  name: tlsc
spec:
  runtime: kind
  network:
    name: tlsnet
    cidr: 10.99.9.0/24
  registries:
    tls: false
    shared:
      enabled: false
YAML
printf 'kind: KubeOne\nmetadata:\n  name: beta\nspec:\n  kubernetes:\n    version: "1.31.0"\n  bootstrap:\n    - name: cilium\n    - name: metallb\n' \
  > "${PROJ}/clusters/beta.cloud/cluster.lok8s.yaml"
printf 'kind: Deploy\nspec:\n  clusterRef:\n    domain: beta.cloud\n' > "${PROJ}/clusters/gamma.app/deploy.lok8s.yaml"
printf 'kind: Deploy\nspec: {}\n' > "${PROJ}/clusters/delta.app/deploy.lok8s.yaml"
printf 'metadata:\n  name: prod\nspec:\n  kubernetes:\n    version: "1.31.0"\n' > "${PROJ}/clusters/nokind.dev/cluster.lok8s.yaml"
printf 'kind: ../../evil\nmetadata:\n  name: prod\n' > "${PROJ}/clusters/evil.dev/cluster.lok8s.yaml"

# The project's own .bin, with every live-state tool REPLACED by a stub.
parity::own_bin "${PROJ}"
parity::stub "${PROJ}" tilt <<'SH'
#!/usr/bin/env bash
# Parity stub. doctor: a kind env; get session: no apiserver; ci: fail 7
# (the rc-passthrough probe); everything else: succeed silently.
case "${1:-}" in
  doctor) echo "Env: kind"; exit 0 ;;
  get)    exit 1 ;;
  ci)     echo "stub tilt ci $*"; exit 7 ;;
esac
exit 0
SH
parity::stub_kubectl_fail "${PROJ}"
parity::stub "${PROJ}" kind <<'SH'
#!/usr/bin/env bash
# Parity stub: ONE synthetic cluster "alpha" exists; delete is a no-op. With
# PARITY_KIND_LOG set, create appends the --config file it got to that log.
case "${1:-} ${2:-}" in
  "get clusters")   echo "alpha"; exit 0 ;;
  "delete cluster") echo "stub: kind $*"; exit 0 ;;
  "create cluster")
    echo "stub: kind $*"
    if [[ -n "${PARITY_KIND_LOG:-}" ]]; then
      prev=""
      for arg in "$@"; do
        if [[ "${prev}" == "--config" ]]; then cat "${arg}" >> "${PARITY_KIND_LOG}"; fi
        prev="${arg}"
      done
    fi
    exit 0 ;;
esac
exit 0
SH
parity::stub "${PROJ}" docker <<'SH'
#!/usr/bin/env bash
# Parity stub: a docker that owns nothing. rm/prune succeed; listings are
# empty except the cluster's two named volumes; inspects fail (absent). With
# PARITY_DOCKER_LOG set, every argv is appended to that log.
if [[ -n "${PARITY_DOCKER_LOG:-}" ]]; then echo "docker $*" >> "${PARITY_DOCKER_LOG}"; fi
case "${1:-} ${2:-}" in
  "volume ls")       echo "alpha-data"; echo "alpha-cache"; exit 0 ;;
  "system prune")    echo "stub: docker $*"; exit 0 ;;
  "network inspect") exit 1 ;;
  "inspect "*)       exit 1 ;;
  "ps "*)            exit 0 ;;
esac
exit 0
SH
parity::stub_refuse "${PROJ}" kubeone

# reset_fixtures — the driver REGENERATES clusters/<d>/.registries.json on
# every read of the network config (registry/up/clean/down paths), so a
# stateful check run by the first implementation would change what the
# second one sees. Restore the fixtures before each such check.
reset_fixtures() {
  cat > "${PROJ}/clusters/alpha.dev/.registries.json" <<'JSON'
{"shared": false, "project_network": "paritynet", "registries": [{"name": "build"}, {"name": "cache"}]}
JSON
  cat > "${PROJ}/clusters/shared.dev/.registries.json" <<'JSON'
{"shared": true, "project_network": "sharednet", "registries": [{"name": "build"}, {"name": "cache"}, {"name": "io-docker"}]}
JSON
  rm -f "${PROJ}/clusters/tls.dev/.registries.json"
  rm -rf "${PROJ}/clusters"/*/.containerd "${LO_REGISTRY_STATE_DIR}"
}

# check_parse <argv...> — an argsh PARSE error (stray positional, unknown
# flag): message identical, but argsh exits 2 where cobra exits 1 — the
# documented divergence every ported command shares (cmd_deploy.go). Only
# the rc pair (bash 2, go 1) is tolerated; the streams must still match.
check_parse() {
  parity::run_pair "$@"
  PARITY_PARSE_RC=1 parity::finish "lo $*" - "lo $* (parse error, rc 2→1)"
}

# stateful [allow] <argv...>: check with the fixtures restored before EACH
# implementation's run (the first implementation's side effects must not
# leak into what the second one sees).
stateful() { PARITY_PRE_EACH=reset_fixtures check "$@"; }

# ── lo status ────────────────────────────────────────────────────────────────
check - status --domain alpha.dev                  # lo: Running (stub lists alpha), no kubeconfig → no nodes, no targets, tilt not running
check - status --domain shared.dev                 # lo: NotFound
check - status --domain beta.cloud                 # kubeone driver status, no Tilt section
check - status --domain gamma.app                  # deploy → follows clusterRef
check - status --domain delta.app                  # deploy without clusterRef (error merged into stdout)
# NOT checked: `status --domain nope.dev` (no spec) and `status --domain
# ../evil` (a traversal-shaped domain). Since #269 the bash dispatch_status
# returns 1 when resolve_spec fails, so both twins print the lookup error in
# the Cluster section and carry on with the cluster-free sections. Before,
# the bash died on an unbound LOK8S_SPEC_KIND (`set -u`). No case diffs the
# two domains yet.
check_parse status extra
mkdir -p "${PROJ}/clusters/alpha.dev/targets/zitadel" "${PROJ}/clusters/alpha.dev/targets/api"
: > "${PROJ}/clusters/alpha.dev/artifacts.yaml"
echo "2147480000" > "${PROJ}/.tilt.pid"              # a pid that is virtually certain not to exist
check - status --domain alpha.dev                  # targets listed, built, stale pid
: > "${PROJ}/.tilt.pid"
check - status --domain alpha.dev                  # empty pidfile
rm -f "${PROJ}/.tilt.pid"
# A kubeconfig left behind, as after `lo down` (issue #194): the driver
# says NotFound, and the /readyz probe still runs. This stub passes the
# probe, then prints its arguments and fails each read, so both twins run
# the two reads. The Nodes section shows the arguments of the node read
# (the harness compares the read arguments of both twins), then the same
# `(not reachable)` line. The failed inventory read prints nothing.
mkdir -p "${PROJ}/.kubeconfig"
printf 'apiVersion: v1\n' > "${PROJ}/.kubeconfig/sharedc.yaml"
parity::stub "${PROJ}" kubectl <<'SH'
#!/usr/bin/env bash
# Parity stub: pass the /readyz probe; print the arguments of any other
# call, then fail (no live cluster is reached).
case "$*" in 'get --raw /readyz '*) echo ok; exit 0 ;; esac
echo "stub: kubectl $*"
exit 1
SH
check - status --domain shared.dev                 # lo: NotFound, kubeconfig present → Nodes (not reachable)
parity::stub_kubectl_fail "${PROJ}"
rm -f "${PROJ}/.kubeconfig/sharedc.yaml"
rmdir "${PROJ}/.kubeconfig" 2>/dev/null || true

# ── lo down ──────────────────────────────────────────────────────────────────
check - down --domain nokind.dev                   # spec without .kind → refusal, NEVER driver-destroy
check - down --domain evil.dev                     # traversal-shaped kind → refusal
check - down --domain gamma.app                    # deploy-only → local path, cluster "local" (not listed by the stub)
check - down --domain nope.dev                     # no spec → local path
check - down --domain alpha.dev                    # lo: tilt stop, kind delete, 2 project registries shut down
check - down --domain shared.dev                   # lo, shared registries left up (ℹ lines)
check - down --domain tls.dev                      # lo, no .registries.json
check - down --domain beta.cloud                   # kubeone: gate refuses non-interactively → silent rc 1
check - down --domain beta.cloud -f                # forced: driver destroy fails (no work dir) → orphan line
check - down --domain alpha.dev --cluster other    # spec metadata.name outranks --cluster
check - down --domain gamma.app --cluster alpha    # deploy-only: --cluster names the kind cluster
check - down extra                                 # positionals ignored (argsh)
check - down --bogus                               # unknown flags ignored too (main::down has no :args)

# ── lo clean ─────────────────────────────────────────────────────────────────
stateful - clean --domain alpha.dev                # volumes rm + registry clean (lo gate passes)
stateful - clean --domain alpha.dev --all          # docker system prune
# --domain BEFORE -a: argsh's main() stops scanning global flags at the
# first flag it does not own, so `clean -a --domain x` leaves the ambient
# DOMAIN_NAME/cluster at the default in bash (a quirk cobra does not have).
stateful - clean --domain shared.dev -a
check - clean --domain gamma.app                   # deploy domain: warn, registries skipped
check - clean --domain nope.dev                    # no spec: warn
check - clean --domain beta.cloud                  # down declines → clean stops (rc 1)
check - clean --domain nokind.dev                  # down refuses → clean stops
check_parse clean extra

# ── lo provision ─────────────────────────────────────────────────────────────
check - provision --domain gamma.app               # deploy refusal
check - provision --domain delta.app
check - provision --domain nope.dev
check - provision --domain '../evil'
check - provision --domain nokind.dev              # no .kind
check - provision --domain evil.dev                # malformed kind
check - provision --domain beta.cloud              # gate: refuses non-interactively (rc 3)
check - provision --domain beta.cloud --bootstrap  # gate: bootstrap wording
check - provision -b --domain beta.cloud -f        # forced --bootstrap: no kubeconfig yet
check - provision --domain beta.cloud -f           # forced: kubeone needs spec.provider
check - p --domain gamma.app                       # alias
check_parse provision extra
check_parse provision --bogus

# ── lo destroy ───────────────────────────────────────────────────────────────
check - destroy --domain gamma.app
check - destroy --domain nope.dev
check - destroy --domain nokind.dev
check - destroy --domain beta.cloud                # gate: destroy demands yes; closed stdin → rc 3
check - destroy --domain beta.cloud -f             # forced: driver destroy fails (no work dir)
stateful - destroy --domain alpha.dev              # lo: stub kind delete + registry cleanup
check_parse destroy extra

# ── lo bootstrap ─────────────────────────────────────────────────────────────
check - bootstrap --domain nope.dev
check - bootstrap --domain gamma.app               # no cluster spec
check - bootstrap --domain '../evil'
check - bootstrap --domain nokind.dev
check - bootstrap --domain evil.dev
# A spec with no metadata.name (none, a null, "", a mapping, a list as
# metadata, a name that a merge key or an alias key brings in or hides, or
# an alias on the path of the name in a spec with a key name twice, where
# the bash reader read another name) stops lo bootstrap before the read of
# the kind: the
# kubeconfig would be .kubeconfig/null.yaml or .kubeconfig/.yaml, one file
# for all specs with no name. A spec that does not parse stops it at the read
# of the name. The fixture domains exist for these checks only, so the domain
# lists of the other checks do not change.
name_fixtures=(noname.dev nullname.dev emptyname.dev mapname.dev listmeta.dev mergename.dev topmerge.dev aliasname.dev hidemeta.dev hidename.dev badyaml.dev)
for name_fixture in "${name_fixtures[@]}"; do mkdir -p "${PROJ}/clusters/${name_fixture}"; done
printf 'kind: Lo\n' > "${PROJ}/clusters/noname.dev/cluster.lok8s.yaml"
printf 'kind: Lo\nmetadata:\n  name: ~\n' > "${PROJ}/clusters/nullname.dev/cluster.lok8s.yaml"
printf 'kind: Lo\nmetadata:\n  name: ""\n' > "${PROJ}/clusters/emptyname.dev/cluster.lok8s.yaml"
printf 'kind: Lo\nmetadata:\n  name: {a: b}\n' > "${PROJ}/clusters/mapname.dev/cluster.lok8s.yaml"
printf 'kind: Lo\nmetadata: [prod]\n' > "${PROJ}/clusters/listmeta.dev/cluster.lok8s.yaml"
printf 'b: &b {name: prod}\nkind: Lo\nmetadata: {<<: *b}\n' > "${PROJ}/clusters/mergename.dev/cluster.lok8s.yaml"
printf 'b: &b {x: 1}\n<<: *b\nkind: Lo\nmetadata:\n  name: prod\n' > "${PROJ}/clusters/topmerge.dev/cluster.lok8s.yaml"
printf 'x: &name other\nkind: Lo\nmetadata: {*name : prod}\n' > "${PROJ}/clusters/aliasname.dev/cluster.lok8s.yaml"
printf 'a: &m {name: one}\no: {m: &m {name: prod}, m: 1}\nkind: Lo\nmetadata: *m\n' > "${PROJ}/clusters/hidemeta.dev/cluster.lok8s.yaml"
printf 'a: &n one\no: {m: &n prod, m: 1}\nkind: Lo\nmetadata:\n  name: *n\n' > "${PROJ}/clusters/hidename.dev/cluster.lok8s.yaml"
printf 'kind: Lo\nmetadata: [\n' > "${PROJ}/clusters/badyaml.dev/cluster.lok8s.yaml"
check - bootstrap --domain noname.dev
check - bootstrap --domain nullname.dev
check - bootstrap --domain emptyname.dev
check - bootstrap --domain mapname.dev
check - bootstrap --domain listmeta.dev           # no merge key: the line of a missing name
check - bootstrap --domain mergename.dev          # a merge key in metadata
check - bootstrap --domain topmerge.dev           # a merge key at the top, next to a name
check - bootstrap --domain aliasname.dev          # an alias key in metadata
check - bootstrap --domain hidemeta.dev           # an alias as metadata, a key twice
check - bootstrap --domain hidename.dev           # an alias as the name, a key twice
check - bootstrap --domain badyaml.dev
check - bootstrap --domain noname.dev --dry-run     # the name refusal, rc 2
for name_fixture in "${name_fixtures[@]}"; do rm -rf -- "${PROJ}/clusters/${name_fixture}"; done
check_parse bootstrap extra

# ── lo registry ──────────────────────────────────────────────────────────────
# NOT checked: bare `lo registry` — argsh usage vs cobra help (the global,
# accepted help-format divergence of every ported group command).
check_parse registry bogus
check - registry status --domain beta.cloud        # driver gate: KubeOne domain refused
check - registry status --domain gamma.app         # driver gate: deploy domain refused
check - registry status --domain nope.dev          # driver gate: no readable spec
check - registry down --domain beta.cloud
check - registry clean --domain gamma.app
check - registry up --domain nope.dev
check - r s --domain beta.cloud                    # aliases
stateful - registry status --domain alpha.dev      # stub docker: every registry "not running"
stateful - registry status -S --domain shared.dev  # shared mirrors listed
stateful - registry status --domain shared.dev     # shared mirrors hidden without -S
stateful - registry down --domain alpha.dev
stateful - registry clean --domain alpha.dev
stateful - registry clean --shared --domain shared.dev
check - registry status --bogus                    # unknown flags pass through unparsed (no :args in registry::status)

# ── lo up — the run header ───────────────────────────────────────────────────
check - up --domain gamma.app                      # header "deploy → beta.cloud", then the deploy refusal
check - up --domain delta.app                      # header "deploy → ?"
check - up --domain nope.dev                       # header with empty meta, then no-spec error
check - up --domain nokind.dev                     # header: unreadable kind → empty meta
check - up --domain beta.cloud                     # header "kubeone · 1.31.0", gate refusal (rc 3)
check - up --domain beta.cloud --ci                # same — the gate runs before tilt
check_parse up extra
check_parse up --bogus
# Lo headers: "lo · kind · <version>" + the registries summary line. The
# dispatch then runs the Lo driver against the stubbed docker; the header
# is the parity target, the driver's own lines are diffed too (both impls
# run the same stub answers).
# The kind config is fed via <(echo …) in bash and a temp file in Go — that
# one argv line is allowed to differ.
KIND_CFG='kind create cluster --name .* --config '
stateful "${KIND_CFG}" up --domain alpha.dev
stateful "${KIND_CFG}" up --domain shared.dev
stateful "${KIND_CFG}" up --domain tls.dev

# ── lo provision — the kind node image (spec.kubernetes.version) ─────────────
# An unset version (tls.dev has none, nullver.dev has the literal string
# "null") names no image in the kind config: kind then uses the default node
# image of its own release. A valid version (goodver.dev, with a digest) names
# its image, and so does a version behind a merge key (mergever.dev: the Go
# reader once read it as unset, and kind then made a cluster of its default
# Kubernetes version). A value that is not an image tag (badver.dev) stops the
# provision before the first docker call. The kind stub appends the config it
# gets to PARITY_KIND_LOG, and the docker stub logs every argv: both are
# diffed across the sides and pinned.
mkdir -p "${PROJ}/clusters/nullver.dev" "${PROJ}/clusters/goodver.dev" \
  "${PROJ}/clusters/badver.dev" "${PROJ}/clusters/mergever.dev"
cat > "${PROJ}/clusters/goodver.dev/cluster.lok8s.yaml" <<'YAML'
kind: Lo
metadata:
  name: goodver
spec:
  runtime: kind
  kubernetes:
    version: v1.35.0@sha256:0f5cc49c5e73c0c2bb6e2df56e7df189240d83cf94edfa30946482eb08ec57d2
  network:
    name: goodnet
    cidr: 10.99.14.0/24
  registries:
    tls: false
YAML
cat > "${PROJ}/clusters/nullver.dev/cluster.lok8s.yaml" <<'YAML'
kind: Lo
metadata:
  name: nullver
spec:
  runtime: kind
  kubernetes:
    version: "null"
  network:
    name: nullnet
    cidr: 10.99.12.0/24
  registries:
    tls: false
YAML
cat > "${PROJ}/clusters/badver.dev/cluster.lok8s.yaml" <<'YAML'
kind: Lo
metadata:
  name: badver
spec:
  runtime: kind
  kubernetes:
    version: kindest/node:v1.31.4
  network:
    name: badnet
    cidr: 10.99.13.0/24
  registries:
    tls: false
YAML
cat > "${PROJ}/clusters/mergever.dev/cluster.lok8s.yaml" <<'YAML'
pinned: &pinned
  version: v1.31.4
kind: Lo
metadata:
  name: mergever
spec:
  runtime: kind
  kubernetes:
    <<: *pinned
  network:
    name: mergenet
    cidr: 10.99.15.0/24
  registries:
    tls: false
YAML
export PARITY_KIND_LOG="${WORK}/kind.log" PARITY_DOCKER_LOG="${WORK}/docker.log"
node_pre() { reset_fixtures; rm -f "${PARITY_KIND_LOG}" "${PARITY_DOCKER_LOG}" "${PROJ}/clusters"/{nullver,goodver,badver,mergever,layoutlead,layouttrail,layoutempty,layouttwo}.dev/.registries.json; }
node_post() {  # <impl>: keep the kind config and the docker argv per side (normalized)
  local f
  for f in kind docker; do
    if [[ -f "${WORK}/${f}.log" ]]; then
      sed -E "s|${PROJ}|PROJ|g" "${WORK}/${f}.log" > "${WORK}/${f}.${1}.log"
      rm -f "${WORK}/${f}.log"
    else
      : > "${WORK}/${f}.${1}.log"
    fi
  done
}
node_check() {  # <domain>: lo provision, the streams and the kind config diffed
  PARITY_PRE_EACH=node_pre PARITY_POST_EACH=node_post check "${KIND_CFG}" provision --domain "${1}"
  parity::state_same "${WORK}/kind.bash.log" "${WORK}/kind.go.log" "kind config of lo provision --domain ${1}" || failures=$((failures + 1))
  parity::state_same "${WORK}/docker.bash.log" "${WORK}/docker.go.log" "docker argv of lo provision --domain ${1}" || failures=$((failures + 1))
}
# node_pin <label> <file> <want-count> <regex>: the count of matching lines.
# want-count "+" means one line or more.
node_pin() {
  local n
  n=$(grep -cE -- "${4}" "${2}" || true)
  if [[ "${n}" == "${3}" || ( "${3}" == "+" && "${n}" -gt 0 ) ]]; then echo "ok: ${1}"; else
    echo "FAIL: ${1} — ${n} lines match ${4} in ${2}, want ${3}:"; sed 's/^/  /' "${2}" | head -20
    failures=$((failures + 1))
  fi
}
for d in tls.dev nullver.dev; do
  node_check "${d}"
  for side in bash go; do
    node_pin "${side}: ${d} (unset version) reached kind create" "${WORK}/kind.${side}.log" 1 '^kind: Cluster$'
    node_pin "${side}: ${d} (unset version) names no node image"  "${WORK}/kind.${side}.log" 0 'image:'
  done
done
node_check goodver.dev
for side in bash go; do
  node_pin "${side}: goodver.dev names its node image" "${WORK}/kind.${side}.log" 1 '^    image: "kindest/node:v1\.35\.0@sha256:0f5cc49c5e73c0c2bb6e2df56e7df189240d83cf94edfa30946482eb08ec57d2"$'
  # Positive control for the "no docker command" pin of badver.dev below:
  # the docker stub logs on a provision that runs.
  node_pin "${side}: goodver.dev ran docker commands" "${WORK}/docker.${side}.log" + '^docker '
done
node_check mergever.dev
for side in bash go; do
  node_pin "${side}: mergever.dev names the merged node image" "${WORK}/kind.${side}.log" 1 '^    image: "kindest/node:v1\.31\.4"$'
done
node_check badver.dev
for side in bash go; do
  node_pin "${side}: badver.dev is refused with the reason" "${WORK}/${side}.err" 1 "spec\.kubernetes\.version 'kindest/node:v1\.31\.4' is not a valid image tag\. "
  node_pin "${side}: badver.dev ran no docker command" "${WORK}/docker.${side}.log" 0 '.'
  node_pin "${side}: badver.dev ran no kind create"    "${WORK}/kind.${side}.log" 0 '.'
done

# ── lo provision — the document layout of the spec file ──────────────────────
# Only one YAML document reads the same in the Go readers (first document) and
# the bash readers (yq on every document). layoutlead.dev (one document after a
# `---`) provisions; a trailing `---`, two empty documents before the spec and
# a second document stop the dispatch before the driver is chosen, with one
# [error] line that names the lines to remove, and run no docker command.
lay_cluster() {  # <domain> <before, %b> <after, %b> <cidr>
  mkdir -p "${PROJ}/clusters/${1}"
  printf '%bkind: Lo\nmetadata:\n  name: %s\nspec:\n  runtime: kind\n  network:\n    name: %snet\n    cidr: %s\n  registries:\n    tls: false\n%b' \
    "${2}" "${1%%.*}" "${1%%.*}" "${4}" "${3}" > "${PROJ}/clusters/${1}/cluster.lok8s.yaml"
}
lay_cluster layoutlead.dev  '---\n'      ''                     10.99.16.0/24
lay_cluster layouttrail.dev ''           '---\n'                10.99.17.0/24
lay_cluster layoutempty.dev '---\n---\n' ''                     10.99.18.0/24
lay_cluster layouttwo.dev   ''           '---\nkind: KubeOne\n' 10.99.19.0/24
export PARITY_KIND_LOG="${WORK}/kind.log" PARITY_DOCKER_LOG="${WORK}/docker.log"
node_check layoutlead.dev
for side in bash go; do
  node_pin "${side}: layoutlead.dev (one document after ---) reached kind create" "${WORK}/kind.${side}.log" 1 '^kind: Cluster$'
done
# fd 3: the commands in the loop never read the table.
while IFS='|' read -r -u 3 d problem; do
  node_check "${d}"
  for side in bash go; do
    node_pin "${side}: ${d} is refused with the layout" "${WORK}/${side}.err" 1 "/clusters/${d}/cluster\.lok8s\.yaml ${problem}$"
    node_pin "${side}: ${d} ran no docker command" "${WORK}/docker.${side}.log" 0 '.'
  done
done 3<<'LAYOUT'
layouttrail.dev|holds more than one YAML document\. Remove line 11 \(a '---' line after the spec\)\.
layoutempty.dev|holds an empty YAML document before the spec\. Remove line 2 \(a '---' line\)\.
layouttwo.dev|holds more than one YAML document\. Remove lines 11 to 12 \(the '---' at line 11 and everything after it\)\.
LAYOUT
unset PARITY_KIND_LOG PARITY_DOCKER_LOG
# The other Lo-driver gates read the same layout: `registry status` and
# `image list` refuse layouttwo.dev with the same [error] line.
layout_two="/clusters/layouttwo\.dev/cluster\.lok8s\.yaml holds more than one YAML document\. Remove lines 11 to 12 \(the '---' at line 11 and everything after it\)\.$"
check - registry status --domain layouttwo.dev
for side in bash go; do
  node_pin "${side}: registry status refuses layouttwo.dev with the layout" "${WORK}/${side}.err" 1 "${layout_two}"
done
check - image list --domain layouttwo.dev
for side in bash go; do
  node_pin "${side}: image list refuses layouttwo.dev with the layout" "${WORK}/${side}.err" 1 "${layout_two}"
done

# ── lo up — spec.network.dnsSearch ───────────────────────────────────────────
# dns.dev sets a search list, dnsalias.dev an anchored list with aliased
# entries, any letter case and a trailing dot: the kind stub logs the config
# `kind create` got on each side, the two logs must be byte-identical, and
# both must carry the list as written. dnsbad.dev has bad entries,
# dnslist.dev a value that is not a list, and dnsnl.dev two entries that end
# in a newline (a "…\n" string, a | block scalar): the read pass rejects them
# with the same lines on both sides, and kind create never runs.
# `provision --bootstrap` and `bootstrap` read the spec through
# driver::export (bash) / Export (Go) and must stop there too.
mkdir -p "${PROJ}/clusters"/{dns.dev,dnsalias.dev,dnsmisc.dev,dnsbad.dev,dnslist.dev,dnsnl.dev}
dns_spec() {  # <domain> <name> <slot> <dnsSearch value…>
  printf 'kind: Lo\nmetadata:\n  name: %s\nspec:\n  runtime: kind\n  network:\n    name: %snet\n    cidr: 10.99.%s.0/24\n    dnsSearch: %s\n  registries:\n    tls: false\n    shared:\n      enabled: false\n' \
    "${2}" "${2}" "${3}" "${4}" > "${PROJ}/clusters/${1}/cluster.lok8s.yaml"
}
dns_spec dns.dev dnsc 21 '[corp.example.com, example.ts.net]'
dns_spec dnsbad.dev dnsbad 22 '[corp.example.com, Corp_Example, "", {name: x}, -bad.example, a..example]'
dns_spec dnslist.dev dnslist 23 'corp.example.com'
dns_spec dnsnl.dev dnsnl 25 '
      - "corp.example.com\n"
      - |
        blk.example'
cat > "${PROJ}/clusters/dnsalias.dev/cluster.lok8s.yaml" <<'YAML'
kind: Lo
metadata:
  name: dnsalias
anchors:
  one: &one corp.example.com
  list: &list [*one, Example.TS.net., *one]
spec:
  runtime: kind
  network:
    name: dnsaliasnet
    cidr: 10.99.24.0/24
    dnsSearch: *list
  registries:
    tls: false
    shared:
      enabled: false
YAML
# dnsmisc.dev: a merge key in an unrelated field, alias cycles, a
# self-merging map and a 9^9-entry anchor tree outside spec.network. None
# may slow the read or print a yq merge-key WARN line.
cat > "${PROJ}/clusters/dnsmisc.dev/cluster.lok8s.yaml" <<'YAML'
kind: Lo
metadata:
  name: dnsmisc
base: &base {x: 1}
other: {<<: *base, y: 2}
cyc: &cyc [x.example, *cyc]
more: *cyc
selfm: &selfm {<<: *selfm}
l0: &l0 [x.example, x.example, x.example, x.example, x.example, x.example, x.example, x.example, x.example]
l1: &l1 [*l0, *l0, *l0, *l0, *l0, *l0, *l0, *l0, *l0]
l2: &l2 [*l1, *l1, *l1, *l1, *l1, *l1, *l1, *l1, *l1]
l3: &l3 [*l2, *l2, *l2, *l2, *l2, *l2, *l2, *l2, *l2]
l4: &l4 [*l3, *l3, *l3, *l3, *l3, *l3, *l3, *l3, *l3]
l5: &l5 [*l4, *l4, *l4, *l4, *l4, *l4, *l4, *l4, *l4]
l6: &l6 [*l5, *l5, *l5, *l5, *l5, *l5, *l5, *l5, *l5]
l7: &l7 [*l6, *l6, *l6, *l6, *l6, *l6, *l6, *l6, *l6]
l8: &l8 [*l7, *l7, *l7, *l7, *l7, *l7, *l7, *l7, *l7]
big: *l8
spec:
  runtime: kind
  network:
    name: dnsmiscnet
    cidr: 10.99.26.0/24
    dnsSearch: [corp.example.com]
  registries:
    tls: false
    shared:
      enabled: false
YAML
export PARITY_KIND_LOG="${WORK}/kindcfg.log"
dns_pre() { reset_fixtures; rm -f "${PARITY_KIND_LOG}" "${PROJ}/clusters"/dns*.dev/.registries.json; }
dns_post() { if [[ -f "${PARITY_KIND_LOG}" ]]; then mv "${PARITY_KIND_LOG}" "${WORK}/kindcfg.${1}.log"; else : > "${WORK}/kindcfg.${1}.log"; fi; }
dns_check() { PARITY_PRE_EACH=dns_pre PARITY_POST_EACH=dns_post check "$@"; }
for d in 'dns.dev|  dnsSearch: \["corp\.example\.com", "example\.ts\.net"\]' \
  'dnsalias.dev|  dnsSearch: \["corp\.example\.com", "Example\.TS\.net\.", "corp\.example\.com"\]' \
  'dnsmisc.dev|  dnsSearch: \["corp\.example\.com"\]'; do
  line="${d#*|}"; d="${d%%|*}"
  dns_check "${KIND_CFG}" up --domain "${d}"
  parity::state_same "${WORK}/kindcfg.bash.log" "${WORK}/kindcfg.go.log" "kind config of lo up --domain ${d}" || failures=$((failures + 1))
  for side in bash go; do
    if grep -qx "${line}" "${WORK}/kindcfg.${side}.log"; then
      echo "ok: ${side}: kind create got the spec.network.dnsSearch list of ${d}"
    else fail "${side}: no spec.network.dnsSearch list in ${WORK}/kindcfg.${side}.log (${d})"; fi
    if grep -q 'yaml-fix-merge-anchor-to-spec' "${WORK}/${side}.err" "${WORK}/${side}.out"; then
      fail "${side}: a yq merge-key WARN line in the output of lo up --domain ${d}"
    fi
  done
done
# export_stopped <what> <re> [rc]: the pins of a run that must stop at the
# failed export of the spec of ${d}, on each side. <re> is a basic regular
# expression for the start of the error lines of that export. The status
# is <rc>, or not 0 without <rc>. Stderr ends with those error lines: from
# the first of them to the end, each line is one of them or the end of a
# value that one of them quotes (a value that ends in a newline, as in
# dnsnl.dev: that line starts with '). The stdout names no entry: a run
# that goes on renders the first entry of the spec (cilium). In this
# project that render fails too (no plugin root), so the status alone does
# not show the stop. A bash run of lo bootstrap that goes on prints that
# failure on stdout, a dry run on stderr.
export_stopped() {
  local what="${1}" re="${2}" want="${3:-}" side side_rc after
  for side in bash go; do
    # shellcheck disable=SC2154 # go_rc / bash_rc: set by parity::run_pair (hack/lib/parity.sh)
    if [[ "${side}" == go ]]; then side_rc="${go_rc}"; else side_rc="${bash_rc}"; fi
    if [[ -n "${want}" && "${side_rc}" == "${want}" ]] || [[ -z "${want}" && "${side_rc}" != 0 ]]; then
      echo "ok: ${side}: ${what} exits ${side_rc} at the failed export of ${d}"
    else fail "${side}: ${what} exits ${side_rc} at the failed export of ${d} (want ${want:-not 0})"; fi
    after="$(sed -n "/^${re}/,\$p" "${WORK}/${side}.err" \
      | { grep -v -e "^${re}" -e "^'" || true; } | head -n 1)"
    if grep -q "^${re}" "${WORK}/${side}.err" && [[ -z "${after}" ]]; then
      echo "ok: ${side}: ${what} stops at the failed export of ${d} (stderr ends with its error lines)"
    else fail "${side}: ${what} went on past the failed export of ${d}: stderr has no error line of it, or the line '${after}' after it"; fi
    if grep -q 'cilium' "${WORK}/${side}.out"; then
      fail "${side}: ${what} ran an entry after the failed export of ${d} (see ${WORK}/${side}.out)"
    else echo "ok: ${side}: ${what} runs no entry after the failed export of ${d}"; fi
  done
}
dns_re='error: spec\.network\.dnsSearch'
# --bootstrap needs the cluster's kubeconfig file before it reads the spec.
mkdir -p "${PROJ}/.kubeconfig"
for d in dnsbad.dev dnslist.dev dnsnl.dev; do
  : > "${PROJ}/.kubeconfig/${d%.dev}.yaml"
  dns_check - up --domain "${d}"
  for side in bash go; do
    if grep -q '^error: spec\.network\.dnsSearch' "${WORK}/${side}.err" && [[ ! -s "${WORK}/kindcfg.${side}.log" ]]; then
      echo "ok: ${side}: ${d} rejected in the read pass, no kind create"
    else fail "${side}: ${d} not rejected in the read pass (see ${WORK}/${side}.err)"; fi
  done
  dns_check - provision --domain "${d}" --bootstrap
  export_stopped "provision --bootstrap" "${dns_re}"
  dns_check - bootstrap --domain "${d}"
  export_stopped bootstrap "${dns_re}"
  # A dry run exits 2 on each failure outside the diff of an entry, also
  # on a failed export (bash: bootstrap::_dry_run_exit, Go: the exit of
  # bootstrapModeFlags). A run that goes on also exits 2, so the other two
  # pins show the stop.
  dns_check - bootstrap --domain "${d}" --dry-run
  export_stopped "bootstrap --dry-run" "${dns_re}" 2
  rm -f "${PROJ}/.kubeconfig/${d%.dev}.yaml"
done
unset PARITY_KIND_LOG

# ── A KubeOne spec with no provider ─────────────────────────────────────────
# Only the manifest reads the provider of a KubeOne spec
# (kubeone::generate_config, Go: GenerateConfig). The export of the driver
# (kubeone::extract_vars, Go: ExtractVars) does not read it, so a spec with
# no provider section exports its variables, and lo bootstrap and lo
# provision --bootstrap go on past the export, on both sides.
# noprov.cloud has no provider field: its run goes on to the cilium entry,
# whose render fails here (no plugin root). hosted.cloud has the shape of
# tests/fixtures/kubehz-hosted.lok8s.yaml (kubehz runs the control plane):
# its run reaches the hosted gate of the bootstrap, which cannot reach the
# cluster (the kubectl stub fails) and applies no entry. A real run exits 0
# there, and a dry run exits 2.
# The full lo provision of noprov.cloud still stops before any render or
# apply: it loads no provider plugin (no spec.provider.name), and the
# driver refuses the spec before the manifest.
# The kubeconfig file of each cluster is there. provision is gated for a
# cloud kind, so it runs with -f.
ko_spec() {  # <domain> <name> <spec lines>
  mkdir -p "${PROJ}/clusters/${1}"
  printf 'kind: KubeOne\nmetadata:\n  name: %s\nspec:\n  kubernetes:\n    version: "1.31.0"\n%b  bootstrap:\n    - cilium\n' \
    "${2}" "${3}" > "${PROJ}/clusters/${1}/cluster.lok8s.yaml"
  : > "${PROJ}/.kubeconfig/${2}.yaml"
}
ko_spec noprov.cloud noprov ''
ko_spec hosted.cloud hosted '  cluster:\n    domain: hosted.kubehz.dev\n    namespace: default\n  kubehz:\n    hosting: hosted\n    access: managed\n    apiUrl: https://api.kubehz.dev\n  runner:\n    type: hetzner\n    location: fsn1\n'
noprov_re='\[error\] No provider found in cluster spec: '
# no_provider_stop <what>: the last run read no provider at the export.
no_provider_stop() {
  local side
  for side in bash go; do
    if grep -q "^${noprov_re}" "${WORK}/${side}.err"; then
      fail "${side}: ${1} read the provider at the export of ${d} (see ${WORK}/${side}.err)"
    else echo "ok: ${side}: ${1} goes on past the export of ${d}"; fi
  done
}
d=noprov.cloud
# A dry run renders in a temporary directory with a random name (bash:
# mktemp, Go: os.MkdirTemp). With no khelm ChartRenderer in the plugin tree
# (as in CI), the render of the cilium entry fails, and its error names that
# directory. The random part becomes RANDOM on both sides, so the rest of
# the line stays in the diff (as in parity-kubehz.sh).
parity_normalize() { sed -i -E 's|lok8s-dryrun-[A-Za-z0-9]+/|lok8s-dryrun-RANDOM/|g' "$@"; }
for args in "provision --domain ${d} --bootstrap -f" "bootstrap --domain ${d}" "bootstrap --domain ${d} --dry-run"; do
  # shellcheck disable=SC2086 # args: the words of one command line
  check - ${args}
  no_provider_stop "${args%% *}"
  for side in bash go; do
    if grep -q 'cilium' "${WORK}/${side}.out" "${WORK}/${side}.err"; then
      echo "ok: ${side}: lo ${args} goes on to the cilium entry"
    else fail "${side}: lo ${args} did not reach the cilium entry (see ${WORK}/${side}.err)"; fi
  done
done
check - provision --domain "${d}" -f
for side in bash go; do
  # shellcheck disable=SC2154 # go_rc / bash_rc: set by parity::run_pair (hack/lib/parity.sh)
  if [[ "${side}" == go ]]; then side_rc="${go_rc}"; else side_rc="${bash_rc}"; fi
  if [[ "${side_rc}" != 0 ]] && grep -qF 'KubeOne driver requires spec.provider (no provider loaded)' "${WORK}/${side}.err"; then
    echo "ok: ${side}: lo provision of ${d} refuses a spec with no provider (rc ${side_rc})"
  else fail "${side}: lo provision of ${d} exits ${side_rc} with no refusal of the missing provider (see ${WORK}/${side}.err)"; fi
  if [[ -e "${PROJ}/clusters/${d}/.kubeone/kubeone.yaml" ]] || grep -q 'cilium' "${WORK}/${side}.out" "${WORK}/${side}.err"; then
    fail "${side}: lo provision of ${d} rendered a manifest or ran an entry with no provider"
  else echo "ok: ${side}: lo provision of ${d} stops before any render"; fi
done
d=hosted.cloud
for args in "bootstrap --domain ${d}|0" "bootstrap --domain ${d} --dry-run|2"; do
  want="${args#*|}" args="${args%|*}"
  # shellcheck disable=SC2086 # args: the words of one command line
  check - ${args}
  no_provider_stop "${args%% *}"
  for side in bash go; do
    if [[ "${side}" == go ]]; then side_rc="${go_rc}"; else side_rc="${bash_rc}"; fi
    if [[ "${side_rc}" == "${want}" ]] && grep -qF "[bootstrap] hosted ${d}: cannot reach the cluster" "${WORK}/${side}.err"; then
      echo "ok: ${side}: lo ${args} reaches the hosted gate (rc ${side_rc})"
    else fail "${side}: lo ${args} exits ${side_rc} (want ${want}) or did not reach the hosted gate (see ${WORK}/${side}.err)"; fi
  done
done
unset -f parity_normalize
rm -f "${PROJ}/.kubeconfig"/{noprov,hosted}.yaml

# ── lo up with registry TLS ──────────────────────────────────────────────────
# Both implementations mint the registry cert through the Secret plugin into
# the docker volume <network>-registry-tls (the plugin gets a scratch store
# under the domain dir, the volume is populated and read through a throwaway
# container, every registry mounts the volume). The streams are diffed like
# every other case, AND the docker argv and the plugin's environment are
# diffed byte for byte across the two sides (the scratch dir's random suffix
# normalized). Both sides exec the plugin (LO_RENDER=exec above): a stub that
# logs the store it was handed and answers a fake pair. The docker stub logs
# every argv; `docker cp CTR:PATH -` answers an empty stream (nothing in the
# "volume"), so both sides mint on every run. The store is one
# `docker cp - CTR:/etc/registry/certs` with a tar stream on stdin: the stub
# logs each entry of the stream (mode, owner, size, name) after the argv. PATH_SECRETS is unset on both
# sides (parity::init), CAROOT points at an empty dir so the trust nudge sees
# the same absent CA on both.
mkdir -p "${PROJ}/clusters/mint.dev"
cat > "${PROJ}/clusters/mint.dev/cluster.lok8s.yaml" <<'YAML'
kind: Lo
metadata:
  name: mintc
spec:
  runtime: kind
  network:
    name: mintnet
    cidr: 10.99.10.0/24
  registries:
    tls: true
    shared:
      enabled: false
YAML
mkdir -p "${PROJ}/.kustomize/secrets.lok8s.dev/v1/secret"
cat > "${PROJ}/.kustomize/secrets.lok8s.dev/v1/secret/Secret" <<'SH'
#!/usr/bin/env bash
# Parity stub Secret plugin: log the store it was handed, answer a fake pair
# (base64 FAKECRT / FAKEKEY). It is the plugin of THIS lok8s: `--capabilities`
# lists the dry run (lo bootstrap --dry-run probes it before rendering).
# What the probe saw goes to PARITY_PROBE_LOG: its own path, its directory,
# stdin and environment.
if [[ "${1:-}" == "--capabilities" ]]; then
  if [[ -n "${PARITY_PROBE_LOG:-}" ]]; then
    echo "SELF=$0 PWD=$(pwd -P) ENTRIES=$(ls -A | wc -l | tr -d ' ') STDIN=$(wc -c | tr -d ' ') PATH_SECRETS=${PATH_SECRETS:-<unset>} DISABLE=${LOK8S_SECRETS_DISABLE:-<unset>} KEYS_ONLY=${LOK8S_INTERNAL_SECRETS_KEYS_ONLY:-<unset>} DRYRUN=${LOK8S_BOOTSTRAP_DRYRUN:-<unset>} HOME=${KUSTOMIZE_PLUGIN_HOME:-<unset>} PATH0=${PATH%%:*} TMP=${TMPDIR:-<unset>} STORE=${LOK8S_BOOTSTRAP_DRYRUN_STORE:-<unset>} REPORT=${LOK8S_BOOTSTRAP_DRYRUN_REPORT:-<unset>} HELMP=${HELM_PLUGINS:-<unset>}" >> "${PARITY_PROBE_LOG}"
  fi
  # A slow check, to interrupt the dry run in the middle of it. The mark
  # holds the plugin's pid. The plugin stops on INT or TERM, as the real
  # plugin does (with `sleep` in the foreground, bash would first let it
  # end), and marks a run to its end (<mark>.ended). It first moves to a
  # session of its own (setsid execs in place: the pid stays), so a Ctrl-C
  # to lo's process group does not reach it: only lo's stop ends it (bash:
  # the check's TERM; Go: the runner's SIGINT). Without setsid, the Ctrl-C
  # case does not prove Go's stop; the TERM case still does.
  if [[ -n "${PARITY_CAPS_SLOW_MARK:-}" ]]; then
    if [[ -z "${PARITY_CAPS_OWN_SESSION:-}" ]] && command -v setsid >/dev/null; then
      PARITY_CAPS_OWN_SESSION=1 exec setsid "$0" "$@"
    fi
    trap 'kill "${slow}" 2>/dev/null; exit 1' INT TERM
    sleep 5 &
    slow=$!
    echo "$$" > "${PARITY_CAPS_SLOW_MARK}"
    wait "${slow}"
    : > "${PARITY_CAPS_SLOW_MARK}.ended"
  fi
  echo dry-run; exit 0
fi
[[ -t 0 ]] || cat >/dev/null
echo "PATH_SECRETS=${PATH_SECRETS:-<unset>}" >> "${PARITY_PLUGIN_LOG}"
echo "KEYS_ONLY=${LOK8S_INTERNAL_SECRETS_KEYS_ONLY-<unset>}" >> "${PARITY_PLUGIN_LOG}"
printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: registries-tls\n  namespace: lok8s-system\ntype: kubernetes.io/tls\ndata:\n  tls.crt: RkFLRUNSVA==\n  tls.key: RkFLRUtFWQ==\n'
SH
chmod +x "${PROJ}/.kustomize/secrets.lok8s.dev/v1/secret/Secret"
parity::stub "${PROJ}" docker <<'SH'
#!/usr/bin/env bash
# Parity stub (TLS phase): the plain stub plus an argv log. The cert volume
# is always absent (so the import path runs and the volume is created), the
# read-out finds nothing (so both sides mint on every run). The registry
# image is local, unless PARITY_PULL_FAILS is set: then it is not, and the
# first PARITY_PULL_FAILS pulls fail with a transient network error.
echo "docker $*" >> "${PARITY_DOCKER_LOG}"
if [[ -n "${PARITY_PULL_FAILS:-}" ]]; then
  case "${1:-} ${2:-}" in
    "image inspect") exit 1 ;;
    "pull "*)
      echo x >> "${PARITY_PULL_COUNT}"
      if (( $(wc -l < "${PARITY_PULL_COUNT}") <= PARITY_PULL_FAILS )); then
        printf '%s\n\n' 'Error response from daemon: Get "https://registry-1.docker.io/v2/": proxyconnect tcp: dial tcp http://user:secret@proxy.invalid:3128: i/o timeout' >&2
        exit 1
      fi
      exit 0 ;;
  esac
fi
case "${1:-} ${2:-}" in
  "cp -")
    # The store: a tar stream on stdin. Each entry goes to the log as
    # "tar <mode> <uid>/<gid> <size> <name>".
    tar --numeric-owner -tvf - | while read -r mode owner size _ _ name; do
      echo "tar ${mode} ${owner} ${size} ${name}"
    done >> "${PARITY_DOCKER_LOG}"
    exit 0 ;;
  "volume ls")       echo "alpha-data"; echo "alpha-cache"; exit 0 ;;
  "volume inspect")  exit 1 ;;
  "system prune")    echo "stub: docker $*"; exit 0 ;;
  "network inspect") exit 1 ;;
  "inspect "*)       exit 1 ;;
  "ps "*)            exit 0 ;;
esac
exit 0
SH
export PARITY_DOCKER_LOG="${WORK}/docker.log" PARITY_PLUGIN_LOG="${WORK}/plugin.log"
export CAROOT="${WORK}/caroot"
# The Secret plugin's keys-only setting is internal to `lo build --keys-only`.
# Exported here as 1, it must reach the mint as 0 on both sides.
export LOK8S_INTERNAL_SECRETS_KEYS_ONLY=1
tls_pre() {
  reset_fixtures
  rm -rf "${PROJ}/.secrets" "${PROJ}/clusters/mint.dev/.registries.json"
}
tls_post() {  # <impl>: keep the logs per side (normalized), record the flat store and the scratch state
  local f
  for f in docker plugin; do
    if [[ -f "${WORK}/${f}.log" ]]; then
      sed -E "s|${PROJ}|PROJ|g; s|\.registry-tls-tmp\.[^/ ]+|.registry-tls-tmp.X|g" "${WORK}/${f}.log" > "${WORK}/${f}.${1}.log"
      rm -f "${WORK}/${f}.log"
    else
      : > "${WORK}/${f}.${1}.log"
    fi
  done
  { [[ -e "${PROJ}/.secrets" ]] && echo present || echo absent; } > "${WORK}/flat.${1}"
  { ls -d "${PROJ}/clusters/mint.dev"/.registry-tls-tmp.* 2>/dev/null || true; } > "${WORK}/scratch.${1}"
}
PARITY_PRE_EACH=tls_pre PARITY_POST_EACH=tls_post check "${KIND_CFG}" up --domain mint.dev
parity::state_same "${WORK}/docker.bash.log" "${WORK}/docker.go.log" "docker argv of lo up --domain mint.dev" || failures=$((failures + 1))
parity::state_same "${WORK}/plugin.bash.log" "${WORK}/plugin.go.log" "Secret plugin env of lo up --domain mint.dev" || failures=$((failures + 1))

# Anti-vacuity: the identical argv must be the VOLUME model on both sides.
tls_pin() {  # <label> <file> <regex>
  if grep -qE -- "${3}" "${2}"; then echo "ok: ${1}"; else
    echo "FAIL: ${1} — no line matches ${3} in ${2}:"; sed 's/^/  /' "${2}" | head -20
    failures=$((failures + 1))
  fi
}
tls_absent() {  # <label> <file> <regex>
  if grep -qE -- "${3}" "${2}"; then
    echo "FAIL: ${1} — a line matches ${3} in ${2}:"; grep -E -- "${3}" "${2}" | head -5 | sed 's/^/  /'
    failures=$((failures + 1))
  else echo "ok: ${1}"; fi
}
for side in bash go; do
  tls_pin    "${side}: plugin store = a scratch under the domain dir"  "${WORK}/plugin.${side}.log" "^PATH_SECRETS=PROJ/clusters/mint\.dev/\.registry-tls-tmp\.X$"
  tls_pin    "${side}: the mint pins the keys-only setting to 0"       "${WORK}/plugin.${side}.log" "^KEYS_ONLY=0$"
  tls_absent "${side}: no other keys-only value reaches the mint"      "${WORK}/plugin.${side}.log" "^KEYS_ONLY=[^0]"
  tls_pin    "${side}: the volume is created"                          "${WORK}/docker.${side}.log" "^docker volume create mintnet-registry-tls$"
  tls_pin    "${side}: volume populated through the io container"      "${WORK}/docker.${side}.log" "^docker container create --name mintnet-registry-tls-io --volume mintnet-registry-tls:/etc/registry/certs registry:2\.8\.3$"
  tls_pin    "${side}: the store is one tar stream into the volume"    "${WORK}/docker.${side}.log" "^docker cp - mintnet-registry-tls-io:/etc/registry/certs$"
  tls_pin    "${side}: the stream holds tls.key, 0600, owner 0:0"      "${WORK}/docker.${side}.log" "^tar -rw------- 0/0 [0-9]+ tls\.key$"
  tls_pin    "${side}: the stream holds tls.crt, 0644, owner 0:0"      "${WORK}/docker.${side}.log" "^tar -rw-r--r-- 0/0 [0-9]+ tls\.crt$"
  tls_absent "${side}: no docker argv names the scratch dir"           "${WORK}/docker.${side}.log" "registry-tls-tmp"
  tls_pin    "${side}: registries mount the volume"                    "${WORK}/docker.${side}.log" "^docker run .* --volume mintnet-registry-tls:/etc/registry/certs:ro "
  tls_absent "${side}: no flat store in any docker argv"               "${WORK}/docker.${side}.log" "\.secrets"
  if [[ "$(cat "${WORK}/flat.${side}")" == absent ]]; then echo "ok: ${side}: no <project>/.secrets created"; else fail "${side}: <project>/.secrets was created"; fi
  if [[ ! -s "${WORK}/scratch.${side}" ]]; then echo "ok: ${side}: no scratch dir left under the domain dir"; else fail "${side}: scratch left: $(cat "${WORK}/scratch.${side}")"; fi
done

# The registry image is not local and the first pull fails with a
# transient network error: both sides warn once with the same cause (the
# proxy credentials masked), wait 2 s, pull again and only then create the
# io container. The streams and the docker argv are diffed byte for byte.
tls_pre_pull() { tls_pre; : > "${PARITY_PULL_COUNT}"; }
export PARITY_PULL_COUNT="${WORK}/pulls"
PARITY_PULL_FAILS=1 PARITY_PRE_EACH=tls_pre_pull PARITY_POST_EACH=tls_post check "${KIND_CFG}" up --domain mint.dev
parity::state_same "${WORK}/docker.bash.log" "${WORK}/docker.go.log" "docker argv of lo up --domain mint.dev (one failed pull)" || failures=$((failures + 1))
for side in bash go; do
  if [[ "$(grep -c '^docker pull registry:2\.8\.3$' "${WORK}/docker.${side}.log")" == 2 ]]; then echo "ok: ${side}: the failed pull is retried once"; else fail "${side}: want 2 pulls in ${WORK}/docker.${side}.log"; fi
  if grep -A1 '^docker pull registry:2\.8\.3$' "${WORK}/docker.${side}.log" | tail -1 | grep -q '^docker container create --name mintnet-registry-tls-io '; then
    echo "ok: ${side}: the io container is created after the pull"
  else fail "${side}: the io container does not follow the last pull"; fi
  tls_pin "${side}: one [warn] names the cause, credentials masked" "${WORK}/${side}.err" '^\[warn\] docker pull registry:2\.8\.3 failed \(attempt 1 of 4\): Error response from daemon: Get "https://registry-1\.docker\.io/v2/": proxyconnect tcp: dial tcp http://\*\*\*@proxy\.invalid:3128: i/o timeout\. Retrying in 2s\.$'
  tls_absent "${side}: no credentials on stderr" "${WORK}/${side}.err" 'user:secret'
done
unset PARITY_PULL_COUNT

# The import: a legacy .secrets/tls/registries pair goes into a fresh
# volume, with one [warn] (in the diffed stderr), only when it passes the
# checks of the volume: tls.key is the key of tls.crt, and the certificate
# names exactly the registry hosts of mint.dev. These are lok8s.local and
# lok8s.cache, and the IPs .101 to .106 (the build and cache registries and
# the four default mirrors). The pair is made here once, so both sides get
# the same bytes. lo reads each legacy file once, through the legacy
# directory that its walk checked (bash into a scratch dir under the domain
# dir, Go into memory). It checks those bytes and gives them to docker cp as
# a tar stream, so no docker argv names the legacy path. tls.crt is a link
# to a file in the project: lo reads the file. The stub reads an empty
# volume back, so each side then mints too: two streams with tls.key, the
# import and the mint. A link on the legacy path stops the run before any
# write. A .. in a link text after a link goes up from the target of that
# link, as the kernel resolves the path: both sides read the key there,
# and not the decoy next to the link.
# A legacy file whose links lead out of the project is not read: one
# [warn], and a mint. This holds for a link to a file out of the project,
# and for a link into .secrets/real when .secrets/real links out of the
# project. A link at the domain dir stops the run before the scratch dir:
# lo writes no scratch dir through a link. A pair that fails the checks (two placeholder files) is not
# imported: one [warn], and both sides mint. An incomplete pair is warned
# about, and a fresh cert minted instead. The argv is diffed byte for byte,
# as above.
LEGACY_PAIR="${WORK}/legacy-pair"
mkdir -p "${LEGACY_PAIR}"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 -subj /CN=lok8s.local \
  -addext "subjectAltName=DNS:lok8s.local,IP:10.99.10.101,DNS:lok8s.cache,IP:10.99.10.102,IP:10.99.10.103,IP:10.99.10.104,IP:10.99.10.105,IP:10.99.10.106" \
  -keyout "${LEGACY_PAIR}/tls.key" -out "${LEGACY_PAIR}/tls.crt" 2>/dev/null \
  || { echo "error: openssl could not make the legacy pair of the import case" >&2; exit 2; }
tls_pre_legacy() {
  tls_pre
  mkdir -p "${PROJ}/.secrets/tls/registries" "${PROJ}/.secrets/real"
  cp "${LEGACY_PAIR}/tls.crt" "${PROJ}/.secrets/real/tls.crt"
  ln -s ../../real/tls.crt "${PROJ}/.secrets/tls/registries/tls.crt"
  cp "${LEGACY_PAIR}/tls.key" "${PROJ}/.secrets/tls/registries/tls.key"
}
tls_pre_linked() {  # .secrets is a link to a directory out of the project
  tls_pre
  rm -rf "${WORK}/outside-secrets"
  mkdir -p "${WORK}/outside-secrets/tls/registries"
  cp "${LEGACY_PAIR}/tls.crt" "${LEGACY_PAIR}/tls.key" "${WORK}/outside-secrets/tls/registries/"
  ln -s "${WORK}/outside-secrets" "${PROJ}/.secrets"
}
tls_pre_key_out() {  # tls.key is a link to a file out of the project
  tls_pre
  mkdir -p "${PROJ}/.secrets/tls/registries"
  cp "${LEGACY_PAIR}/tls.crt" "${PROJ}/.secrets/tls/registries/tls.crt"
  cp "${LEGACY_PAIR}/tls.key" "${WORK}/outside-key.pem"
  ln -s "${WORK}/outside-key.pem" "${PROJ}/.secrets/tls/registries/tls.key"
}
tls_pre_key_dir_out() {  # tls.key links into .secrets/real, which links out of the project
  tls_pre
  rm -rf "${WORK}/outside-real"
  mkdir -p "${PROJ}/.secrets/tls/registries" "${WORK}/outside-real"
  cp "${LEGACY_PAIR}/tls.crt" "${PROJ}/.secrets/tls/registries/tls.crt"
  cp "${LEGACY_PAIR}/tls.key" "${WORK}/outside-real/tls.key"
  ln -s "${WORK}/outside-real" "${PROJ}/.secrets/real"
  ln -s ../../real/tls.key "${PROJ}/.secrets/tls/registries/tls.key"
}
tls_pre_domain_link() {  # clusters/mint.dev is a link to a directory out of the project
  tls_pre
  if [[ ! -L "${PROJ}/clusters/mint.dev" ]]; then
    rm -rf "${WORK}/mint-dev-real"
    mv "${PROJ}/clusters/mint.dev" "${WORK}/mint-dev-real"
    ln -s "${WORK}/mint-dev-real" "${PROJ}/clusters/mint.dev"
  fi
}
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "${LEGACY_PAIR}/decoy.key" 2>/dev/null \
  || { echo "error: openssl could not make the decoy key of the import case" >&2; exit 2; }
tls_pre_dotdot() {  # tls.key -> sub/../key.pem, and sub links to .secrets/other/deep
  tls_pre
  mkdir -p "${PROJ}/.secrets/tls/registries" "${PROJ}/.secrets/other/deep"
  cp "${LEGACY_PAIR}/tls.crt" "${PROJ}/.secrets/tls/registries/tls.crt"
  cp "${LEGACY_PAIR}/tls.key" "${PROJ}/.secrets/other/key.pem"
  cp "${LEGACY_PAIR}/decoy.key" "${PROJ}/.secrets/tls/registries/key.pem"
  ln -s ../../other/deep "${PROJ}/.secrets/tls/registries/sub"
  ln -s sub/../key.pem "${PROJ}/.secrets/tls/registries/tls.key"
}
tls_pre_invalid() {
  tls_pre
  mkdir -p "${PROJ}/.secrets/tls/registries"
  printf 'LEGACYCRT' > "${PROJ}/.secrets/tls/registries/tls.crt"
  printf 'LEGACYKEY' > "${PROJ}/.secrets/tls/registries/tls.key"
}
tls_pre_half() {
  tls_pre
  mkdir -p "${PROJ}/.secrets/tls/registries"
  printf 'LEGACYCRT' > "${PROJ}/.secrets/tls/registries/tls.crt"
}
TLS_KEY_ENTRY='^tar -rw------- 0/0 [0-9]+ tls\.key$'
tls_count() {  # <label> <file> <regex> <count>
  local n
  n="$(grep -cE -- "${3}" "${2}" || true)"   # grep -c prints 0 and exits 1 on no match
  if [[ "${n}" == "${4}" ]]; then echo "ok: ${1}"; else
    fail "${1}: ${n} lines match ${3} in ${2}, want ${4}"
  fi
}
PARITY_PRE_EACH=tls_pre_legacy PARITY_POST_EACH=tls_post check "${KIND_CFG}" up --domain mint.dev
parity::state_same "${WORK}/docker.bash.log" "${WORK}/docker.go.log" "docker argv of lo up --domain mint.dev (legacy import)" || failures=$((failures + 1))
for side in bash go; do
  tls_pin    "${side}: the import warns once"                             "${WORK}/${side}.err" "^\[warn\] registry TLS cert imported from .*/\.secrets/tls/registries into volume mintnet-registry-tls\. "
  tls_count  "${side}: the import and the mint store tls.key"            "${WORK}/docker.${side}.log" "${TLS_KEY_ENTRY}" 2
  tls_absent "${side}: no docker argv names the legacy path"              "${WORK}/docker.${side}.log" "\.secrets"
done
rm -rf "${PROJ}/.secrets"
PARITY_PRE_EACH=tls_pre_dotdot PARITY_POST_EACH=tls_post check "${KIND_CFG}" up --domain mint.dev
parity::state_same "${WORK}/docker.bash.log" "${WORK}/docker.go.log" "docker argv of lo up --domain mint.dev (a .. after a link in a legacy link text)" || failures=$((failures + 1))
for side in bash go; do
  tls_pin   "${side}: the key next to the target of the link is imported" "${WORK}/${side}.err" "^\[warn\] registry TLS cert imported from .*/\.secrets/tls/registries into volume mintnet-registry-tls\. "
  tls_count "${side}: the import and the mint store tls.key"              "${WORK}/docker.${side}.log" "${TLS_KEY_ENTRY}" 2
done
rm -rf "${PROJ}/.secrets"
PARITY_PRE_EACH=tls_pre_linked PARITY_POST_EACH=tls_post check "${KIND_CFG}" up --domain mint.dev
parity::state_same "${WORK}/docker.bash.log" "${WORK}/docker.go.log" "docker argv of lo up --domain mint.dev (a link on the legacy path)" || failures=$((failures + 1))
for side in bash go; do
  tls_pin    "${side}: a link on the legacy path stops the import" "${WORK}/${side}.err" "^error: registry TLS: lo does not read the legacy pair in PROJ/\.secrets/tls/registries through the symbolic link PROJ/\.secrets\. Next: remove the legacy files by hand$"
  tls_absent "${side}: no volume is created"                        "${WORK}/docker.${side}.log" "^docker volume create "
done
rm -rf "${PROJ}/.secrets" "${WORK}/outside-secrets"
PARITY_PRE_EACH=tls_pre_key_out PARITY_POST_EACH=tls_post check "${KIND_CFG}" up --domain mint.dev
parity::state_same "${WORK}/docker.bash.log" "${WORK}/docker.go.log" "docker argv of lo up --domain mint.dev (a legacy file that links out of the project)" || failures=$((failures + 1))
for side in bash go; do
  tls_pin   "${side}: the link out of the project is warned about" "${WORK}/${side}.err" "^\[warn\] registry TLS: the legacy file .*/\.secrets/tls/registries/tls\.key is a symbolic link out of the project, which lo does not read\. Minting a fresh certificate\.$"
  tls_count "${side}: only the mint stores tls.key"               "${WORK}/docker.${side}.log" "${TLS_KEY_ENTRY}" 1
done
rm -rf "${PROJ}/.secrets" "${WORK}/outside-key.pem"
PARITY_PRE_EACH=tls_pre_key_dir_out PARITY_POST_EACH=tls_post check "${KIND_CFG}" up --domain mint.dev
parity::state_same "${WORK}/docker.bash.log" "${WORK}/docker.go.log" "docker argv of lo up --domain mint.dev (a legacy file that links through a linked directory out of the project)" || failures=$((failures + 1))
for side in bash go; do
  tls_pin   "${side}: the link through a linked directory is warned about" "${WORK}/${side}.err" "^\[warn\] registry TLS: the legacy file .*/\.secrets/tls/registries/tls\.key is a symbolic link out of the project, which lo does not read\. Minting a fresh certificate\.$"
  tls_count "${side}: only the mint stores tls.key"                        "${WORK}/docker.${side}.log" "${TLS_KEY_ENTRY}" 1
  tls_pin   "${side}: the key out of the project stays"                    <(ls "${WORK}/outside-real") "^tls\.key$"
done
rm -rf "${PROJ}/.secrets" "${WORK}/outside-real"
PARITY_PRE_EACH=tls_pre_domain_link PARITY_POST_EACH=tls_post check "${KIND_CFG}" up --domain mint.dev
parity::state_same "${WORK}/docker.bash.log" "${WORK}/docker.go.log" "docker argv of lo up --domain mint.dev (a linked domain dir)" || failures=$((failures + 1))
for side in bash go; do
  tls_pin    "${side}: a linked domain dir stops the run" "${WORK}/${side}.err" "^error: registry TLS: lo does not make its scratch directory in PROJ/clusters/mint\.dev through the symbolic link PROJ/clusters/mint\.dev\. Next: replace the link with a directory$"
  tls_absent "${side}: no volume is created"               "${WORK}/docker.${side}.log" "^docker volume create "
done
tls_absent "no scratch dir behind the link" <(ls -a "${WORK}/mint-dev-real") "^\.registry-tls-tmp\."
rm -f "${PROJ}/clusters/mint.dev"
mv "${WORK}/mint-dev-real" "${PROJ}/clusters/mint.dev"
PARITY_PRE_EACH=tls_pre_invalid PARITY_POST_EACH=tls_post check "${KIND_CFG}" up --domain mint.dev
parity::state_same "${WORK}/docker.bash.log" "${WORK}/docker.go.log" "docker argv of lo up --domain mint.dev (a legacy pair that fails the checks)" || failures=$((failures + 1))
for side in bash go; do
  tls_pin   "${side}: the pair that fails the checks is warned about" "${WORK}/${side}.err" "^\[warn\] registry TLS: the legacy directory .*/\.secrets/tls/registries holds no valid pair for the registry hosts\. Minting a fresh certificate\.$"
  tls_count "${side}: only the mint stores tls.key"                  "${WORK}/docker.${side}.log" "${TLS_KEY_ENTRY}" 1
done
rm -rf "${PROJ}/.secrets"
PARITY_PRE_EACH=tls_pre_half PARITY_POST_EACH=tls_post check "${KIND_CFG}" up --domain mint.dev
parity::state_same "${WORK}/docker.bash.log" "${WORK}/docker.go.log" "docker argv of lo up --domain mint.dev (incomplete legacy pair)" || failures=$((failures + 1))
for side in bash go; do
  tls_count "${side}: only the mint stores tls.key" "${WORK}/docker.${side}.log" "${TLS_KEY_ENTRY}" 1
done
rm -rf "${PROJ}/.secrets"

# lo registry tls status / renew: the volume is absent (the stub), the
# containers are absent. Every case runs under the TLS hooks so each side's
# docker argv lands in its own log.
tls_check() { PARITY_PRE_EACH=tls_pre PARITY_POST_EACH=tls_post check "$@"; }
tls_check - registry tls status --domain mint.dev
parity::state_same "${WORK}/docker.bash.log" "${WORK}/docker.go.log" "docker argv of lo registry tls status" || failures=$((failures + 1))
tls_check - registry tls status --domain alpha.dev        # tls: false
tls_check - registry tls status --domain beta.cloud       # driver gate
tls_check - registry t s --domain mint.dev                # aliases
tls_check - registry tls renew --domain mint.dev
parity::state_same "${WORK}/docker.bash.log" "${WORK}/docker.go.log" "docker argv of lo registry tls renew" || failures=$((failures + 1))
tls_check - registry tls renew --domain alpha.dev         # tls: false, refuses
check_parse registry tls bogus
unset CAROOT PARITY_DOCKER_LOG PARITY_PLUGIN_LOG LOK8S_INTERNAL_SECRETS_KEYS_ONLY

# ── lo bootstrap — the render's plugin home ──────────────────────────────────
# A shell that exports only PATH (KUSTOMIZE_PLUGIN_HOME is unset above): the
# kustomize child of the addon render must still get <project>/.kustomize on
# BOTH sides (bash: the shim's default; Go: config.KustomizePluginHome).
# v0.4.0 handed the bootstrap render no home on the Go side and every addon
# failed on `unable to find plugin root`. The stub kustomize logs the home it
# was given and fails the build, so the case stops at the render (no kubectl,
# no retry loop); the log is diffed across the sides and pinned to the
# project value.
mkdir -p "${PROJ}/clusters/boot.dev" "${PROJ}/.kubeconfig"
cat > "${PROJ}/clusters/boot.dev/cluster.lok8s.yaml" <<'YAML'
kind: Lo
metadata:
  name: bootc
spec:
  runtime: kind
  network:
    name: bootnet
    cidr: 10.99.11.0/24
  registries:
    tls: false
  bootstrap:
    - cilium
YAML
: > "${PROJ}/.kubeconfig/bootc.yaml"
parity::stub "${PROJ}" kustomize <<'SH'
#!/usr/bin/env bash
# Parity stub kustomize: log the plugin home the render handed over, then
# fail the build (the case stops at the render).
echo "KUSTOMIZE_PLUGIN_HOME=${KUSTOMIZE_PLUGIN_HOME:-<unset>}" >> "${PARITY_KUSTOMIZE_LOG}"
echo "KEYS_ONLY=${LOK8S_INTERNAL_SECRETS_KEYS_ONLY-<unset>}" >> "${PARITY_KUSTOMIZE_LOG}"
# PARITY_KUSTOMIZE_OUT: the render to emit instead (the keys-only guard case).
if [[ -n "${PARITY_KUSTOMIZE_OUT:-}" ]]; then
  printf '%s\n' "${PARITY_KUSTOMIZE_OUT}"
  exit 0
fi
echo "Error: parity stub: no render" >&2
exit 1
SH
export PARITY_KUSTOMIZE_LOG="${WORK}/kustomize.log"
boot_pre() { reset_fixtures; rm -f "${PROJ}/clusters/boot.dev/.registries.json"; }
boot_post() {  # <impl>: keep the log per side (normalized)
  if [[ -f "${WORK}/kustomize.log" ]]; then
    sed -E "s|${PROJ}|PROJ|g" "${WORK}/kustomize.log" > "${WORK}/kustomize.${1}.log"
    rm -f "${WORK}/kustomize.log"
  else
    : > "${WORK}/kustomize.${1}.log"
  fi
}
# The Secret plugin's keys-only setting, exported as 1, reaches the addon
# render as 0 on both sides.
LOK8S_INTERNAL_SECRETS_KEYS_ONLY=1 PARITY_PRE_EACH=boot_pre PARITY_POST_EACH=boot_post check - bootstrap --domain boot.dev
parity::state_same "${WORK}/kustomize.bash.log" "${WORK}/kustomize.go.log" "plugin home of the bootstrap render" || failures=$((failures + 1))
for side in bash go; do
  tls_pin "${side}: the render's kustomize child has the project plugin home" "${WORK}/kustomize.${side}.log" "^KUSTOMIZE_PLUGIN_HOME=PROJ/\.kustomize$"
  tls_pin "${side}: the addon render pins the keys-only setting to 0" "${WORK}/kustomize.${side}.log" "^KEYS_ONLY=0$"
  tls_absent "${side}: no other keys-only value reaches the addon render" "${WORK}/kustomize.${side}.log" "^KEYS_ONLY=[^0]"
done

# ── lo bootstrap — a domain without its own secrets store ────────────────────
# boot.dev has no clusters/boot.dev/secrets. With the store of another domain
# in the project, the bootstrap stops before any render: the flat .secrets/
# store would read and generate values in the wrong place. The other store
# exists for this case only.
mkdir -p "${PROJ}/clusters/storeholder.dev/secrets"
PARITY_PRE_EACH=boot_pre PARITY_POST_EACH=boot_post check - bootstrap --domain boot.dev
for side in bash go; do
  if [[ -s "${WORK}/kustomize.${side}.log" ]]; then
    fail "${side}: a domain without a store reached the render"
  else
    echo "ok: ${side}: a domain without a store stops before the render"
  fi
done
if grep -qF "[error] domain boot.dev has no secrets store: PROJ/clusters/boot.dev/secrets does not exist" "${WORK}/go.err"; then
  echo "ok: go: the bootstrap refusal names the domain"
else
  fail "go: no bootstrap refusal for a domain without a store"
fi
rm -rf "${PROJ}/clusters/storeholder.dev"

# ── lo bootstrap — the keys-only apply guard ─────────────────────────────────
# An entry render with a keys-only Secret (lo build --keys-only output) is
# refused before its apply. A restore.d store working copy with one is
# refused before its apply too, and does not fall back to the .sops.yaml
# file. Both sides print the same refusal; a kubectl that logs its argv
# shows that nothing is applied.
parity::stub "${PROJ}" kubectl <<'SH'
#!/usr/bin/env bash
# Parity stub: log the argv, drain a manifest on stdin, fail (no live
# cluster may be reached).
echo "kubectl $*" >> "${PARITY_KUBECTL_LOG}"
[[ " $* " != *" -f - "* ]] || cat > /dev/null
exit 1
SH
export PARITY_KUBECTL_LOG="${WORK}/kubectl.log"
ko_marked='apiVersion: v1
kind: Secret
metadata:
  name: app
  annotations:
    secrets.lok8s.dev/keys-only: "true"
data:
  PASSWORD: ""'
ko_pre() { boot_pre; rm -f "${PARITY_KUBECTL_LOG}"; }
ko_post() {  # <impl>: boot_post, and the kubectl log (and stdin) per side
  boot_post "${1}"
  if [[ -f "${PARITY_KUBECTL_LOG}" ]]; then mv "${PARITY_KUBECTL_LOG}" "${WORK}/kubectl.${1}.log"; else : > "${WORK}/kubectl.${1}.log"; fi
  rm -f "${WORK}/kubectl.${1}.stdin"
  [[ ! -f "${PARITY_KUBECTL_LOG}.stdin" ]] || mv "${PARITY_KUBECTL_LOG}.stdin" "${WORK}/kubectl.${1}.stdin"
}
# ko_case <label> <want>: the last bootstrap pair refused with <want> (rc 1
# on both sides; an entry's lines go to stdout in its collapsed block, the
# restore.d lines to stderr) and applied nothing.
ko_case() {
  local ok=1 side
  # shellcheck disable=SC2154 # go_rc, bash_rc: set by parity::run_pair (hack/lib/parity.sh)
  if (( go_rc != 1 || bash_rc != 1 )) || ! grep -qF -- "${2}" "${WORK}/go.out" "${WORK}/go.err"; then
    echo "FAIL: ${1} — rc go=${go_rc} bash=${bash_rc}, stdout and stderr:"; sed 's/^/  /' "${WORK}/go.out" "${WORK}/go.err"
    ok=0
  fi
  for side in bash go; do
    if grep -q ' apply ' "${WORK}/kubectl.${side}.log"; then
      echo "FAIL: ${1} — ${side}: kubectl apply ran:"; sed 's/^/  /' "${WORK}/kubectl.${side}.log"
      ok=0
    fi
  done
  parity::record "${ok}" "${1}"
}
mkdir -p "${PROJ}/clusters/boot.dev/secrets"
PARITY_KUSTOMIZE_OUT="${ko_marked}" PARITY_PRE_EACH=ko_pre PARITY_POST_EACH=ko_post check - bootstrap --domain boot.dev
ko_case "lo bootstrap refuses an entry render with a keys-only Secret" \
  "[error] bootstrap: refusing to apply cilium: it holds a keys-only Secret (secrets.lok8s.dev/keys-only), which would replace each value with an empty one"
mkdir -p "${PROJ}/clusters/boot.dev/restore.d" "${PROJ}/clusters/boot.dev/secrets/restore.d"
printf 'cipher\n' > "${PROJ}/clusters/boot.dev/restore.d/tls-a.sops.yaml"
printf '%s\n' "${ko_marked}" > "${PROJ}/clusters/boot.dev/secrets/restore.d/tls-a.yaml"
PARITY_PRE_EACH=ko_pre PARITY_POST_EACH=ko_post check - bootstrap --domain boot.dev
ko_case "lo bootstrap refuses a restore.d working copy with a keys-only Secret" \
  "[error] bootstrap: restore.d: refusing to apply tls-a (store working copy): it holds a keys-only Secret (secrets.lok8s.dev/keys-only), which would replace each value with an empty one"
if grep -qF "lo does not fall back to tls-a.sops.yaml" "${WORK}/go.err" && ! grep -qF "could not decrypt/apply tls-a" "${WORK}/go.err"; then
  echo "ok: go: the refused working copy does not fall back to the sops file"
else
  fail "go: the refused working copy fell back to the sops file, or no warning names it"
fi
# A working copy that does not parse falls back to the .sops.yaml file, as
# a failed apply does (lo checks the decrypted manifest too). The fixture
# does not decrypt, so both sides warn and skip it. The entry render is
# refused, so the run ends with rc 1 before any apply of an entry.
printf 'kind: [Secret\n' > "${PROJ}/clusters/boot.dev/secrets/restore.d/tls-a.yaml"
PARITY_KUSTOMIZE_OUT="${ko_marked}" PARITY_PRE_EACH=ko_pre PARITY_POST_EACH=ko_post check - bootstrap --domain boot.dev
if grep -qF "bootstrap: restore.d: tls-a (store working copy) does not parse as YAML; lo uses tls-a.sops.yaml" "${WORK}/go.err" \
    && grep -qF "could not decrypt/apply tls-a" "${WORK}/go.err"; then
  echo "ok: go: a working copy that does not parse falls back to the sops file"
else
  fail "go: a working copy that does not parse did not fall back to the sops file"
fi
# The working copy reaches kubectl byte for byte: its last literal scalar
# (|+) ends in several newlines. A kubectl that applies, and keeps what it
# gets on stdin, per side.
parity::stub "${PROJ}" kubectl <<'SH'
#!/usr/bin/env bash
# Parity stub: log the argv, keep a manifest on stdin, apply (exit 0).
echo "kubectl $*" >> "${PARITY_KUBECTL_LOG}"
[[ " $* " != *" -f - "* ]] || cat >> "${PARITY_KUBECTL_LOG}.stdin"
exit 0
SH
printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: tls-a\nstringData:\n  tls.crt: |+\n    cert\n\n\n' \
  > "${PROJ}/clusters/boot.dev/secrets/restore.d/tls-a.yaml"
PARITY_KUSTOMIZE_OUT="${ko_marked}" PARITY_PRE_EACH=ko_pre PARITY_POST_EACH=ko_post check - bootstrap --domain boot.dev
ko_exact=1
for ko_side in bash go; do
  if ! cmp -s "${PROJ}/clusters/boot.dev/secrets/restore.d/tls-a.yaml" "${WORK}/kubectl.${ko_side}.stdin"; then
    echo "FAIL: ${ko_side}: kubectl did not get the restore.d working copy byte for byte:"
    od -c "${WORK}/kubectl.${ko_side}.stdin" 2>&1 | tail -n 4 | sed 's/^/  /'
    ko_exact=0
  fi
done
parity::record "${ko_exact}" "lo bootstrap applies the restore.d working copy byte for byte"
rm -rf "${PROJ}/clusters/boot.dev/restore.d" "${PROJ}/clusters/boot.dev/secrets"
unset PARITY_KUBECTL_LOG
parity::stub_kubectl_fail "${PROJ}"
unset PARITY_KUSTOMIZE_LOG

# ── lo bootstrap — the staged values, byte for byte ──────────────────────────
# The values staging keeps yq's bytes. The last value
# of the merged values and of chart.yaml is a keep-chomped block scalar
# (`|+`), whose trailing newlines are part of the value. The stub kustomize
# copies the staged chart.yaml and values.merged.yaml out of the build copy
# and fails the build; the copies are diffed across the sides and pinned.
mkdir -p "${PROJ}/clusters/kept.dev/targets/kept"
cat > "${PROJ}/clusters/kept.dev/cluster.lok8s.yaml" <<'YAML'
kind: Lo
metadata:
  name: keptc
spec:
  runtime: kind
  network:
    name: keptnet
    cidr: 10.99.14.0/24
  registries:
    tls: false
  bootstrap:
    - ./targets/kept
YAML
printf 'apiVersion: khelm.mgoltzsche.github.com/v2\nkind: ChartRenderer\nmetadata:\n  name: kept\nvalueFiles:\n  - values.yaml\nnote: |+\n  beta\n\n' \
  > "${PROJ}/clusters/kept.dev/targets/kept/chart.yaml"
printf 'base: 1\n' > "${PROJ}/clusters/kept.dev/targets/kept/values.yaml"
printf 'driver: 2\nkeep: |+\n  alpha\n\n\n' > "${PROJ}/clusters/kept.dev/targets/kept/values.lo.yaml"
: > "${PROJ}/.kubeconfig/keptc.yaml"
parity::stub "${PROJ}" kustomize <<'SH'
#!/usr/bin/env bash
# Parity stub kustomize: keep the staged files of the build copy, then fail
# the build (the case stops at the render).
d="${@: -1}"
cp "${d}/chart.yaml" "${d}/values.merged.yaml" "${PARITY_STAGED}/" 2>/dev/null
echo "Error: parity stub: no render" >&2
exit 1
SH
export PARITY_STAGED="${WORK}/staged"
kept_pre() { reset_fixtures; rm -rf "${PROJ}/clusters/kept.dev/.registries.json" "${PARITY_STAGED}"; mkdir -p "${PARITY_STAGED}"; }
kept_post() { rm -rf "${WORK}/staged.${1}"; mv "${PARITY_STAGED}" "${WORK}/staged.${1}"; }
PARITY_PRE_EACH=kept_pre PARITY_POST_EACH=kept_post check - bootstrap --domain kept.dev
for f in chart.yaml values.merged.yaml; do
  parity::state_same "${WORK}/staged.bash/${f}" "${WORK}/staged.go/${f}" "the staged ${f} of the bootstrap render" || failures=$((failures + 1))
done
printf 'base: 1\ndriver: 2\nkeep: |+\n  alpha\n\n\n' > "${WORK}/staged.want"
parity::state_same "${WORK}/staged.want" "${WORK}/staged.go/values.merged.yaml" "the staged values.merged.yaml keeps the trailing newlines of a |+ value" \
  || failures=$((failures + 1))
# A chart whose chart.yaml lists its own value files (one of them in another
# folder) and holds a values: map, plus a driver file and inline values. The
# merge reads the listed files from the source folder in their order, then
# the values: map, then the own files, then the inline values. The staged
# chart.yaml lists only values.merged.yaml and has no values: map. The same
# stub kustomize keeps the staged files.
mkdir -p "${PROJ}/clusters/stack.dev/targets/stack" "${PROJ}/clusters/stack.dev/targets/shared"
cat > "${PROJ}/clusters/stack.dev/cluster.lok8s.yaml" <<'YAML'
kind: Lo
metadata:
  name: stackc
spec:
  runtime: kind
  network:
    name: stacknet
    cidr: 10.99.20.0/24
  registries:
    tls: false
  bootstrap:
    - ./targets/stack:
        values:
          all: inline
          inline: 3
YAML
printf 'apiVersion: khelm.mgoltzsche.github.com/v2\nkind: ChartRenderer\nmetadata:\n  name: stack\nvalueFiles:\n  - ../shared/base.yaml\n  - overlay.yaml\nvalues:\n  all: chart\n  nested:\n    b: chart\n' \
  > "${PROJ}/clusters/stack.dev/targets/stack/chart.yaml"
printf 'from: shared\nall: shared\nnested:\n  a: shared\n  b: shared\n' > "${PROJ}/clusters/stack.dev/targets/shared/base.yaml"
printf 'all: overlay\nnested:\n  a: overlay\n' > "${PROJ}/clusters/stack.dev/targets/stack/overlay.yaml"
printf 'all: driver\ndriver: 2\n' > "${PROJ}/clusters/stack.dev/targets/stack/values.lo.yaml"
: > "${PROJ}/.kubeconfig/stackc.yaml"
stack_pre() { reset_fixtures; rm -rf "${PROJ}/clusters/stack.dev/.registries.json" "${PARITY_STAGED}"; mkdir -p "${PARITY_STAGED}"; }
PARITY_PRE_EACH=stack_pre PARITY_POST_EACH=kept_post check - bootstrap --domain stack.dev
for f in chart.yaml values.merged.yaml; do
  parity::state_same "${WORK}/staged.bash/${f}" "${WORK}/staged.go/${f}" "the staged ${f} of a chart with its own value files" || failures=$((failures + 1))
done
printf 'from: shared\nall: inline\nnested:\n  a: overlay\n  b: chart\ndriver: 2\ninline: 3\n' > "${WORK}/stack.want"
parity::state_same "${WORK}/stack.want" "${WORK}/staged.go/values.merged.yaml" "the staged values.merged.yaml stacks the value files and the values: map of chart.yaml under the own files" \
  || failures=$((failures + 1))
printf 'apiVersion: khelm.mgoltzsche.github.com/v2\nkind: ChartRenderer\nmetadata:\n  name: stack\nvalueFiles:\n  - values.merged.yaml\n' > "${WORK}/stack-chart.want"
parity::state_same "${WORK}/stack-chart.want" "${WORK}/staged.go/chart.yaml" "the staged chart.yaml lists only values.merged.yaml and has no values: map" \
  || failures=$((failures + 1))
# The bytes and the meaning of the staged values, and the refusals of a
# chart.yaml that lo cannot stack. Each domain has one entry,
# ./targets/app, a chart; the same stub kustomize keeps the staged files.
# chart_spec <domain> <cidr octet> [entry body]: the Lo spec of the domain,
# with the entry body (the YAML under `- ./targets/app:`) when given.
chart_spec() {
  local d="${1}" n="${1%.dev}"
  mkdir -p "${PROJ}/clusters/${d}/targets/app"
  {
    printf 'kind: Lo\nmetadata:\n  name: %sc\nspec:\n  runtime: kind\n  network:\n    name: %snet\n    cidr: 10.99.%s.0/24\n' "${n}" "${n}" "${2}"
    printf '  registries:\n    tls: false\n  bootstrap:\n'
    if [[ -n "${3:-}" ]]; then printf '    - ./targets/app:\n%s' "${3}"; else printf '    - ./targets/app\n'; fi
  } > "${PROJ}/clusters/${d}/cluster.lok8s.yaml"
  printf 'apiVersion: khelm.mgoltzsche.github.com/v2\nkind: ChartRenderer\nmetadata:\n  name: app\n' \
    > "${PROJ}/clusters/${d}/targets/app/chart.yaml"
  : > "${PROJ}/.kubeconfig/${n}c.yaml"
}
chart_pre() { reset_fixtures; rm -rf "${PROJ}/clusters/${CHART_DOMAIN}/.registries.json" "${PARITY_STAGED}"; mkdir -p "${PARITY_STAGED}"; }
chart_check() { CHART_DOMAIN="${1}" PARITY_PRE_EACH=chart_pre PARITY_POST_EACH=kept_post check - bootstrap --domain "${1}"; }
# The inline values keep the trailing newlines of a multi-line last value.
# Without a space before the line breaks, both sides write a literal block
# and the bytes are the same. With a space, yq writes a literal block and
# yaml.v3 a double-quoted string: the same value, compared as JSON.
chart_spec chartnl.dev 30 $'        values:\n          a: 1\n          text: "alpha\\n\\n\\n"\n'
chart_check chartnl.dev
parity::state_same "${WORK}/staged.bash/values.merged.yaml" "${WORK}/staged.go/values.merged.yaml" "the staged values.merged.yaml of inline values that end in newlines" \
  || failures=$((failures + 1))
printf 'a: 1\ntext: |+\n  alpha\n\n\n' > "${WORK}/chartnl.want"
parity::state_same "${WORK}/chartnl.want" "${WORK}/staged.go/values.merged.yaml" "the staged values.merged.yaml keeps the trailing newlines of the inline values" \
  || failures=$((failures + 1))
chart_spec chartnl.dev 30 $'        values:\n          a: 1\n          text: "alpha \\n\\n\\n"\n'
chart_check chartnl.dev
for side in bash go; do
  "${ROOT}/.bin/yq" -o=json -I=0 '.' "${WORK}/staged.${side}/values.merged.yaml" > "${WORK}/chartnl.${side}.json" 2>&1
done
printf '%s\n' '{"a":1,"text":"alpha \n\n\n"}' > "${WORK}/chartnl.want"
parity::state_same "${WORK}/chartnl.bash.json" "${WORK}/chartnl.go.json" "the staged inline value with a space before its trailing newlines" \
  || failures=$((failures + 1))
parity::state_same "${WORK}/chartnl.want" "${WORK}/chartnl.go.json" "the staged inline value keeps the space and the trailing newlines" \
  || failures=$((failures + 1))
# A value that a later layer sets gets the style of that layer: a quoted
# base under a plain layer (a), a plain base under a quoted layer (b), a
# literal block under a plain layer (c), a single-quoted base under a
# double-quoted layer (d), a double-quoted base under a single-quoted layer
# (e). Helm reads YAML 1.1, where a plain `on` or `yes` is true. (lo
# refuses an explicit tag in a values file, see chartvals.dev below.)
chart_spec chartstyle.dev 31
printf 'a: "off"\nb: on\nc: |\n  yes\nd: '"'"'x'"'"'\ne: "x"\nkeep: "on"\n' > "${PROJ}/clusters/chartstyle.dev/targets/app/values.yaml"
printf 'a: on\nb: "off"\nc: yes\nd: "y"\ne: '"'"'on'"'"'\n' > "${PROJ}/clusters/chartstyle.dev/targets/app/values.lo.yaml"
chart_check chartstyle.dev
parity::state_same "${WORK}/staged.bash/values.merged.yaml" "${WORK}/staged.go/values.merged.yaml" "the staged values.merged.yaml of values with other styles in each layer" \
  || failures=$((failures + 1))
printf 'a: on\nb: "off"\nc: yes\nd: "y"\ne: '"'"'on'"'"'\nkeep: "on"\n' > "${WORK}/chartstyle.want"
parity::state_same "${WORK}/chartstyle.want" "${WORK}/staged.go/values.merged.yaml" "a replaced value of the staged values.merged.yaml has the style of its layer" \
  || failures=$((failures + 1))
# A chart.yaml that lo cannot stack: a valueFiles element with a line break,
# and each form that is not on the allow-list of the values that lo stacks:
# an anchor and an alias, an explicit tag (on a key, a local tag, the
# non-specific !, a core tag), a merge key, a plain key that YAML 1.1 reads
# as a bool, a key that is not a scalar, a second document, a file that
# does not parse, and YAML that lo cannot read: a key twice, an explicit
# key, and an anchor name with a dot (only yq reads it; this form comes
# before an anchor). Both sides refuse it before kustomize with the same streams (the
# refusal is a line of the step output on stdout, exit 1), and stage
# nothing.
chart_spec chartbad.dev 32
printf 'a: 1\n' > "${PROJ}/clusters/chartbad.dev/targets/app/values.yaml"
for bad in 'valueFiles:\n  - "a\\nb"\n|valueFiles: an element holds a line break or another control character' \
  'values:\n  x: &v 1\n  y: *v\n|holds a YAML anchor or alias, which lo does not stack' \
  'values: &v.x {x: 1}\n|holds YAML that lo cannot read, which lo does not stack' \
  '!!binary dmFsdWVz: {x: 1}\n|holds a YAML tag, which lo does not stack' \
  'values: !custom {x: 1}\n|holds a YAML tag, which lo does not stack' \
  'values: ! {x: 1}\n|holds a YAML tag, which lo does not stack' \
  'values: !!map {x: 1}\n|holds a YAML tag, which lo does not stack' \
  'values:\n  <<: {x: 1}\n|holds a merge key (<<), which lo does not stack' \
  'values:\n  on: 1\n|holds a plain mapping key that YAML can read as a number, a bool, a null or a date, which lo does not stack' \
  'values: {x: 1}\nvalues: {x: 2}\n|holds YAML that lo cannot read, which lo does not stack' \
  '? values\n: {x: 1}\n|holds YAML that lo cannot read, which lo does not stack' \
  '[values]: {x: 1}\n|holds a mapping key that is not a scalar, which lo does not stack' \
  '---\nkind: Other\n|holds more than one YAML document, which lo does not stack' \
  'values: [x\n|holds YAML that lo cannot read, which lo does not stack'; do
  printf 'apiVersion: khelm.mgoltzsche.github.com/v2\nkind: ChartRenderer\nmetadata:\n  name: app\n%b' "${bad%%|*}" \
    > "${PROJ}/clusters/chartbad.dev/targets/app/chart.yaml"
  chart_check chartbad.dev
  for side in bash go; do
    # The step output (stdout) carries the refusal; the run exits 1.
    side_rc="${side}_rc"
    if grep -qF "[error] addons::render: PROJ/clusters/chartbad.dev/./targets/app/chart.yaml ${bad#*|}" "${WORK}/${side}.out" \
       && [[ "${!side_rc}" == 1 ]] && [[ ! -e "${WORK}/staged.${side}/values.merged.yaml" ]]; then
      echo "ok: ${side}: chartbad.dev is refused (${bad#*|}) and stages nothing"
    else fail "${side}: chartbad.dev not refused with '${bad#*|}' (rc ${!side_rc}, see ${WORK}/${side}.out)"; fi
  done
done
# A values file of the stack with a form that lo does not stack: values.yaml
# holds a !!binary key, and values.lo.yaml the same key text without the
# tag. Both sides refuse values.yaml before kustomize, with the ./ of the
# entry in the name, and stage nothing. The refusal must come before the
# copy of the addon folder: the folder also holds a file that its owner
# cannot read (mode 000), so a copy fails with another error ("failed to
# copy"), and an order that copies, writes, checks and then removes the
# copy fails this case. The stub kustomize keeps the staged files only when
# a render gets to kustomize, so the check of the staged files alone does
# not see such an order. As root, the file stays readable and the case
# does not prove the order: the line below says so.
# Each side also gets a staging parent folder of its own (TMPDIR) with an
# old modification time, and the case compares its stamp (chart_stamp)
# before and after the run: a file that the render makes and removes again
# changes the stamp, also when the render makes it without mktemp. Both
# sides must keep the stamp. The bash side makes the temp files of its
# scheduler with mktemp before the render: a mktemp stub (below) makes each
# such file in another folder, so that only a write of the render changes
# the stamp.
chart_spec chartvals.dev 33
printf '!!binary eA==: base\n' > "${PROJ}/clusters/chartvals.dev/targets/app/values.yaml"
printf 'eA==: layer\n' > "${PROJ}/clusters/chartvals.dev/targets/app/values.lo.yaml"
chartvals_locked="${PROJ}/clusters/chartvals.dev/targets/app/locked.txt"
printf 'x\n' > "${chartvals_locked}"
chmod 000 "${chartvals_locked}"
[[ ! -r "${chartvals_locked}" ]] \
  || echo "note: chartvals.dev: ${chartvals_locked#"${PROJ}/"} stays readable (root), so the case does not prove that the refusal comes before the copy"
# chart_stamp <folder>: the modification time and the ctime of the folder
# (in nanoseconds, GNU stat), and the inode and the name of each entry (the
# Go twin: folderStamp in internal/addons).
chart_stamp() {
  stat -c '%y|%z' -- "${1}"
  find "${1}" -mindepth 1 -maxdepth 1 -printf '%i %P\n' | LC_ALL=C sort
}
chartvals_tmp="${WORK}/chartvals.tmp"
chartvals_sched="${WORK}/chartvals.sched"
# The bash side: its scheduler and its helpers make their own temp files
# with mktemp before the render. The render makes its folder (lok8s-addon-*,
# which holds the copy of the addon folder and the file of the chart
# values) with mktemp, after its form checks. So for the run
# of each side, the project .bin gets a mktemp that writes each call to a
# log, then runs the real mktemp. Only the forms of the scheduler and of
# the helpers make their file in chartvals_sched instead of TMPDIR: a call
# with no template (mktemp, mktemp -d, mktemp -p "${TMPDIR}"), and a
# template in TMPDIR with a name of a helper (lok8s-dryrun-, lo-yq.,
# lo-kver.). Each other call runs as it is: a file with another name in
# TMPDIR (mktemp -p "${TMPDIR}" probe-XXXXXXXX, also a file that the
# render makes and removes again) changes the stamp of TMPDIR. The log of
# the bash side must hold a call (the stub ran) and no call of the render,
# and the stamp of TMPDIR must stay the same. The form of a call cannot show
# who made it: the render can call mktemp in a form of the scheduler, which
# the stub redirects. So BASH_ENV also gives each bash of the run a mktemp
# function that writes the function stack of the call to a second log, then
# runs the stub. The stack log of the bash side must hold a call of the
# scheduler (the function ran in the bash tree) and no call from
# addons::render, in any form.
chartvals_real_mktemp="$(type -P mktemp)"
chartvals_pre() {
  chart_pre
  rm -rf -- "${chartvals_tmp}" "${chartvals_sched}"
  mkdir -p -- "${chartvals_tmp}" "${chartvals_sched}"
  touch -d @946684800 -- "${chartvals_tmp}"
  chart_stamp "${chartvals_tmp}" > "${WORK}/chartvals.before"
  : > "${WORK}/chartvals.mktemp"
  parity::stub "${PROJ}" mktemp <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "${WORK}/chartvals.mktemp"
orig=("\$@") opts=() rest=() dir=""
while (( \$# )); do
  case "\$1" in
    -p) dir="\${2-}"; shift; [[ \$# == 0 ]] || shift ;;
    -*) opts+=("\$1"); shift ;;
    *) rest+=("\$1"); shift ;;
  esac
done
if (( \${#rest[@]} == 0 )) && [[ -z "\${dir}" || "\${dir}" == "${chartvals_tmp}" ]]; then
  args=("\${opts[@]}")
  [[ -z "\${dir}" ]] || args+=(-p "${chartvals_sched}")
  TMPDIR="${chartvals_sched}" exec "${chartvals_real_mktemp}" "\${args[@]}"
fi
if (( \${#rest[@]} == 1 )) && [[ -z "\${dir}" ]]; then
  case "\${rest[0]}" in
    "${chartvals_tmp}"/lok8s-dryrun-*|"${chartvals_tmp}"/lo-yq.*|"${chartvals_tmp}"/lo-kver.*)
      exec "${chartvals_real_mktemp}" "\${opts[@]}" "${chartvals_sched}/\${rest[0]#"${chartvals_tmp}/"}" ;;
  esac
fi
exec "${chartvals_real_mktemp}" "\${orig[@]}"
SH
  : > "${WORK}/chartvals.stack"
  cat > "${WORK}/chartvals.env" <<SH
mktemp() {
  local IFS=' '
  printf '%s\t%s\n' "\${FUNCNAME[*]:1}" "\$*" >> "${WORK}/chartvals.stack"
  command mktemp "\$@"
}
SH
  chartvals_had_tmp="${TMPDIR+1}" chartvals_saved_tmp="${TMPDIR-}"
  chartvals_had_env="${BASH_ENV+1}" chartvals_saved_env="${BASH_ENV-}"
  export TMPDIR="${chartvals_tmp}" BASH_ENV="${WORK}/chartvals.env"
}
chartvals_post() {
  if [[ -n "${chartvals_had_tmp}" ]]; then export TMPDIR="${chartvals_saved_tmp}"; else unset TMPDIR; fi
  if [[ -n "${chartvals_had_env}" ]]; then export BASH_ENV="${chartvals_saved_env}"; else unset BASH_ENV; fi
  rm -f -- "${PROJ}/.bin/mktemp"
  mv -- "${WORK}/chartvals.mktemp" "${WORK}/chartvals.mktemp.${1}"
  mv -- "${WORK}/chartvals.stack" "${WORK}/chartvals.stack.${1}"
  chart_stamp "${chartvals_tmp}" > "${WORK}/chartvals.after.${1}"
  mv -- "${WORK}/chartvals.before" "${WORK}/chartvals.before.${1}"
  kept_post "${1}"
}
CHART_DOMAIN=chartvals.dev PARITY_PRE_EACH=chartvals_pre PARITY_POST_EACH=chartvals_post check - bootstrap --domain chartvals.dev
if cmp -s "${WORK}/chartvals.before.go" "${WORK}/chartvals.after.go"; then
  echo "ok: go: chartvals.dev wrote nothing in its staging parent folder before the refusal"
else
  fail "go: chartvals.dev changed its staging parent folder before the refusal (a write that the render removed again): $(diff "${WORK}/chartvals.before.go" "${WORK}/chartvals.after.go" | tr '\n' ' ')"
fi
if [[ -s "${WORK}/chartvals.mktemp.bash" ]] && ! grep -qE 'lok8s-(addon|chart-values)-' "${WORK}/chartvals.mktemp.bash" \
   && cmp -s "${WORK}/chartvals.before.bash" "${WORK}/chartvals.after.bash"; then
  echo "ok: bash: chartvals.dev made no temp folder or file of the render, and wrote nothing in its staging parent folder, before the refusal"
else
  fail "bash: chartvals.dev made a temp folder or file of the render, or wrote in its staging parent folder, before the refusal, or its mktemp stub did not run: $(diff "${WORK}/chartvals.before.bash" "${WORK}/chartvals.after.bash" | tr '\n' ' ') mktemp calls: $(tr '\n' ' ' < "${WORK}/chartvals.mktemp.bash")"
fi
chartvals_render_calls="$(awk -F'\t' 'index(" " $1 " ", " addons::render ") { print }' "${WORK}/chartvals.stack.bash")"
if awk -F'\t' 'index($1, "bootstrap::") { f = 1 } END { exit !f }' "${WORK}/chartvals.stack.bash" \
   && [[ -z "${chartvals_render_calls}" ]]; then
  echo "ok: bash: addons::render of chartvals.dev called mktemp in no form before the refusal"
else
  fail "bash: addons::render of chartvals.dev called mktemp before the refusal, or the mktemp function of BASH_ENV did not run in the bash tree: render calls: $(tr '\n' ' ' <<<"${chartvals_render_calls}") stack log: $(tr '\n' ' ' < "${WORK}/chartvals.stack.bash")"
fi
for side in bash go; do
  side_rc="${side}_rc"
  if grep -qF "[error] addons::render: PROJ/clusters/chartvals.dev/./targets/app/values.yaml holds a YAML tag, which lo does not stack" "${WORK}/${side}.out" \
     && ! grep -qF "failed to copy" "${WORK}/${side}.out" "${WORK}/${side}.err" \
     && [[ "${!side_rc}" == 1 ]] && [[ ! -e "${WORK}/staged.${side}/values.merged.yaml" ]]; then
    echo "ok: ${side}: chartvals.dev is refused (a tagged key in values.yaml) before the copy, and stages nothing"
  else fail "${side}: chartvals.dev not refused before the copy for the tagged key of values.yaml (rc ${!side_rc}, see ${WORK}/${side}.out)"; fi
done
chmod 600 "${chartvals_locked}"
rm -f "${chartvals_locked}"
unset PARITY_STAGED

# ── lo bootstrap --dry-run / --only ──────────────────────────────────────────
# A dry run renders every entry like the real run and applies NOTHING. The
# stub kustomize answers a manifest (one ConfigMap, named after the dir it
# renders); the stub kubectl logs every argv, answers `diff` from a script
# (unchanged for the first entry, a canned two-object diff for the second,
# unreachable for the third case) and FAILS LOUDLY on `apply`, so a dry run
# that applies cannot pass on either side. The streams, the exit codes, the
# kubectl argv and the render dir's files are diffed across the two
# implementations; the Go side is also pinned to the contract (exit codes
# 0/1/2, the report lines, no `apply` in the log).
mkdir -p "${PROJ}/clusters/dry.dev/targets/extra"
cat > "${PROJ}/clusters/dry.dev/cluster.lok8s.yaml" <<'YAML'
kind: Lo
metadata:
  name: dryc
spec:
  runtime: kind
  network:
    name: drynet
    cidr: 10.99.12.0/24
  registries:
    tls: false
  bootstrap:
    - cilium
    - ./targets/extra:
        name: extra-cm
        dependsOn: [cilium]
    - ccm
YAML
printf 'resources: []\n' > "${PROJ}/clusters/dry.dev/targets/extra/kustomization.yaml"
: > "${PROJ}/.kubeconfig/dryc.yaml"
parity::stub "${PROJ}" kustomize <<'SH'
#!/usr/bin/env bash
# Parity stub kustomize: one ConfigMap named after the rendered directory
# (a chart addon renders from a temp copy, so the name comes from chart.yaml
# when there is one).
dir="${@: -1}"
name="$(basename "${dir}")"
if [[ -f "${dir}/chart.yaml" ]]; then
  name="$(sed -n 's/^  name: //p' "${dir}/chart.yaml" | head -1)"
fi
# What the render saw: the registry value a real run reads back
# from .registries.json, the sentinel, the plugin home, the flags.
if [[ -n "${PARITY_RENDER_LOG:-}" ]]; then
  echo "BUILD_HOST=${LOK8S_SPEC_REGISTRY_BUILD_HOST:-<unset>} DRYRUN=${LOK8S_BOOTSTRAP_DRYRUN:-<unset>} HOME=${KUSTOMIZE_PLUGIN_HOME:-<unset>} PATH0=${PATH%%:*} HELMP=${HELM_PLUGINS:-<unset>} TMP=${TMPDIR:-<unset>} STORE=${LOK8S_BOOTSTRAP_DRYRUN_STORE:-<unset>} ARGS=$*" >> "${PARITY_RENDER_LOG}"
fi
# A slow render, to kill the dry run in the middle of it.
if [[ -n "${PARITY_SLOW_MARK:-}" ]]; then
  : > "${PARITY_SLOW_MARK}"
  sleep 2
fi
printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: %s\n  namespace: kube-system\n' "${name}"
# A CA Secret whose data changes on every render (a chart that
# mints TLS material per render, as Cilium does).
if [[ -n "${PARITY_ND_COUNTER:-}" ]]; then
  echo x >> "${PARITY_ND_COUNTER}"
  printf -- '---\napiVersion: v1\nkind: Secret\nmetadata:\n  name: %s-ca\n  namespace: kube-system\ndata:\n  ca.crt: Q0Et%s\n' "${name}" "$(wc -l < "${PARITY_ND_COUNTER}" | tr -d ' ')"
fi
# The Helm hooks of a chart, as khelm renders them: two hooks of an install
# or an upgrade (one event in upper case and with spaces), a test Pod, a
# pre-delete Job, a Namespace with an install event, an object with an
# event that Helm does not know, and two hooks with a known and an unknown
# event. PARITY_HOOKS_EXTRA adds one object that makes the plan refuse the
# entry: list (a List with a hook on an item), dup (a second cilium-pre,
# with the kind in lower case) or nonascii (a value with a no-break space);
# or crbdup: an ordinary ClusterRoleBinding cilium-crb in the namespace a
# and a hook ClusterRoleBinding cilium-crb in the namespace b (one object:
# kubectl drops the namespace of a kind with no namespace). crb adds one
# hook ClusterRoleBinding cilium-crb with the namespace a. For the server
# dry run: dry adds the CRD of the kind Thing of example.com (served at
# v1, not at v2), a Thing
# cilium-thing, a Service cilium-hook-svc and a TLS Secret cilium-tls (no
# hooks); anchor and alias add a hook ConfigMap cilium-alias whose name has
# an anchor, or is an alias; bytes adds a hook Job cilium-bytes with an
# octal mode (0755) and a YAML 1.1 bool (yes). keep adds, after the hooks,
# a ConfigMap cilium-keep whose last block has the indicator |+ and three
# line breaks, and then a test hook that lo leaves out: cilium-keep is the
# last object of the diff input of a dry run. keeplast adds the test hook
# first and cilium-keep last: cilium-keep is the last object of the render.
# aliaskey adds a ConfigMap cilium-ak with the alias key *namespace: yq
# reads its namespace as a, kubectl as kube-system.
if [[ -n "${PARITY_HOOKS:-}" && "${name}" == cilium ]]; then
  parity_crb() {  # <namespace> <annotations>
    printf -- '---\napiVersion: rbac.authorization.k8s.io/v1\nkind: ClusterRoleBinding\nmetadata:\n  name: cilium-crb\n  namespace: %s\n%sroleRef:\n  apiGroup: rbac.authorization.k8s.io\n  kind: ClusterRole\n  name: cilium\nsubjects:\n- kind: ServiceAccount\n  name: cilium\n  namespace: kube-system\n' "${1}" "${2}"
  }
  case "${PARITY_HOOKS_EXTRA:-}" in
    crbdup) parity_crb a ''; parity_crb b $'  annotations:\n    helm.sh/hook: pre-install\n' ;;
    crb) parity_crb a $'  annotations:\n    helm.sh/hook: pre-install\n' ;;
    list) printf -- '---\napiVersion: v1\nkind: List\nitems:\n- apiVersion: batch/v1\n  kind: Job\n  metadata:\n    name: cilium-list-cleanup\n    namespace: kube-system\n    annotations:\n      helm.sh/hook: pre-delete\n' ;;
    dup) printf -- '---\napiVersion: v1\nkind: configmap\nmetadata:\n  name: cilium-pre\n  namespace: kube-system\n' ;;
    nonascii) printf -- '---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: cilium-nbsp\n  namespace: kube-system\n  annotations:\n    helm.sh/hook: "\\u00a0pre-delete\\u00a0"\n' ;;
    dry) cat <<'DRY'
---
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: things.example.com
spec:
  group: example.com
  names:
    kind: Thing
    plural: things
  scope: Namespaced
  versions:
  - name: v1
    served: true
    storage: true
  - name: v2
    served: false
    storage: false
---
apiVersion: example.com/v1
kind: Thing
metadata:
  name: cilium-thing
  namespace: kube-system
---
apiVersion: v1
kind: Service
metadata:
  name: cilium-hook-svc
  namespace: kube-system
---
apiVersion: v1
kind: Secret
metadata:
  name: cilium-tls
  namespace: kube-system
type: kubernetes.io/tls
DRY
      ;;
    anchor) printf -- '---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: &n cilium-alias\n  namespace: kube-system\n  annotations:\n    helm.sh/hook: pre-install\ndata:\n  self: *n\n' ;;
    alias) printf -- '---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  labels:\n    app: &n cilium-alias\n  name: *n\n  namespace: kube-system\n  annotations:\n    helm.sh/hook: pre-install\n' ;;
    bytes) cat <<'BYTES'
---
apiVersion: batch/v1
kind: Job
metadata:
  name: cilium-bytes
  namespace: kube-system
  annotations:
    helm.sh/hook: pre-install
spec:
  template:
    spec:
      restartPolicy: Never
      containers:
      - name: c
        image: busybox
        env:
        - name: FLAG
          value: yes
      volumes:
      - name: v
        configMap:
          name: cilium
          defaultMode: 0755
BYTES
      ;;
  esac
  cat <<'HOOKS'
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: cilium-pre
  namespace: kube-system
  annotations:
    helm.sh/hook: " Pre-Install ,pre-upgrade"
    helm.sh/hook-delete-policy: hook-succeeded
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: cilium-sa
  namespace: kube-system
  annotations:
    helm.sh/hook: post-upgrade
---
apiVersion: v1
kind: Pod
metadata:
  name: cilium-test
  namespace: kube-system
  annotations:
    helm.sh/hook: test
spec:
  containers: []
---
apiVersion: batch/v1
kind: Job
metadata:
  name: cilium-pre-delete
  namespace: kube-system
  annotations:
    helm.sh/hook: pre-delete
spec: {}
---
apiVersion: v1
kind: Namespace
metadata:
  name: cilium-ns
  annotations:
    helm.sh/hook: pre-install
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: cilium-old
  namespace: kube-system
  annotations:
    helm.sh/hook: crd-install
---
apiVersion: batch/v1
kind: Job
metadata:
  name: cilium-mixed-delete
  namespace: kube-system
  annotations:
    helm.sh/hook: pre-delete,typo
spec: {}
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: cilium-mixed-install
  namespace: kube-system
  annotations:
    helm.sh/hook: "pre-install, typo"
HOOKS
  parity_keep() { printf -- '---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: cilium-keep\n  namespace: kube-system\ndata:\n  k: |+\n    a\n\n\n'; }
  parity_keep_test() { printf -- '---\napiVersion: v1\nkind: Pod\nmetadata:\n  name: cilium-keep-test\n  namespace: kube-system\n  annotations:\n    helm.sh/hook: test\nspec:\n  containers: []\n'; }
  case "${PARITY_HOOKS_EXTRA:-}" in
    keep) parity_keep; parity_keep_test ;;
    keeplast) parity_keep_test; parity_keep ;;
    aliaskey) printf -- '---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: cilium-ak\n  namespace: kube-system\n  labels: {key: &namespace generateName}\n  *namespace : a\nimmutable: true\n' ;;
  esac
fi
SH
parity::stub "${PROJ}" kubectl <<'SH'
#!/usr/bin/env bash
# Parity stub kubectl (dry run): log the argv; `diff` answers per the
# manifest on stdin (unchanged / a canned two-object diff / unreachable);
# anything that writes must never be reached. The read of the field
# managers answers PARITY_CSA_READ (the first read of a side) and
# PARITY_CSA_AFTER (a later one), or nothing (no live object); with
# PARITY_CSA_FAIL it fails as a forbidden read does. With PARITY_CSA_APPLY
# an apply works (the real-run cases of the check). For the Helm hooks:
# get --raw /api/v1 answers a core API with ConfigMap, Namespace, Pod and
# ServiceAccount, another path answers NotFound, and each path fails with
# PARITY_HOOK_API_FAIL. The read of the live copies answers
# PARITY_HOOK_READ, or nothing; it fails with PARITY_HOOK_READ_FAIL, for a
# missing CRD with PARITY_HOOK_READ_RACE, and with a webhook error after a
# part of PARITY_HOOK_READ with PARITY_HOOK_READ_PARTIAL. A delete --raw must
# have the args "-f -" and a DeleteOptions with the preconditions uid and
# resourceVersion and the policy Background on stdin, else it exits 9. A
# delete and the wait work only with PARITY_HOOK_DELETE; the delete fails
# with PARITY_HOOK_DELETE_FAIL, with a precondition that fails (409) with
# PARITY_HOOK_DELETE_CONFLICT (the delete of cilium-sa only with
# PARITY_HOOK_DELETE_CONFLICT_SA), and answers NotFound (404) with
# PARITY_HOOK_DELETE_NOTFOUND; the wait fails with PARITY_HOOK_WAIT_FAIL.
# The apply of the entry (its stdin has cilium-pre) fails with
# PARITY_HOOK_APPLY_FAIL. With PARITY_HOOK_APPLY_ERR, the first apply of the
# entry prints that stderr (\n is a new line) and fails, and a
# replace --force -f - (the heal of the apply) works; without it, a replace
# exits 7. get --raw /apis/rbac.authorization.k8s.io/v1
# answers the API of ClusterRoleBinding. A delete that the server did and
# whose answer is lost fails with PARITY_HOOK_DELETE_LOST. get --raw
# /apis/batch/v1 answers the API of Job. The server dry run before the
# first delete (apply --server-side --force-conflicts --dry-run=server -f -,
# the request of the apply): a dry run with the bytes of the last read of a
# temporary name is the dry run of a new copy (copy-dry), else a dry run of
# the other objects or of one of them (apply-dry). The read of a temporary
# name (get -f - --ignore-not-found -o name) and a copy-dry must have one
# object with a name that ends with -lodry on stdin, an apply-dry none,
# else they exit 9. The read prints PARITY_HOOK_TMP_OUT, and fails with
# PARITY_HOOK_TMP_FAIL. A copy-dry fails with PARITY_HOOK_COPY_FAIL (1: each
# copy, else the copy <kind>/<name>). PARITY_HOOK_DRY_ERRS is a file of
# lines "<kind>/<name><TAB><stderr>" (\n in <stderr> is a new line): an
# apply-dry of one object prints the <stderr> of the object and fails; an
# apply-dry of more than one object fails when one of them has a line, and
# with PARITY_HOOK_BATCH_FAIL. Any other call exits 7.
# With PARITY_STDIN_LOG, the stdin of the hook read, of each delete, of the
# wait, of the read of a temporary name (tmp-get), of the dry runs
# (copy-dry, apply-dry), of the diff and of the apply of the entry is
# logged byte for byte (the calls of the hooks with their KUBERC, get --raw
# with its path): both sides must send the same bytes.
echo "kubectl $*" >> "${PARITY_KUBECTL_LOG}"
# Only a `-f -` call carries a manifest: never read stdin otherwise (a stub
# that always reads hangs on a terminal or an open pipe).
manifest="" stdin_copy="" dry_kind=""
if [[ " $* " == *" -f - "* ]]; then
  stdin_copy="$(mktemp)"
  trap 'rm -f "${stdin_copy}"' EXIT
  cat > "${stdin_copy}"
  manifest="$(cat "${stdin_copy}")"
fi
if [[ " $* " == *" apply --server-side --force-conflicts --dry-run=server -f - " ]]; then
  dry_kind=apply-dry
  if [[ -f "${PARITY_KUBECTL_LOG}.tmp" ]] && cmp -s "${PARITY_KUBECTL_LOG}.tmp" "${stdin_copy}"; then
    dry_kind=copy-dry
  fi
  rm -f "${PARITY_KUBECTL_LOG}.tmp"
fi
if [[ -n "${stdin_copy}" && -n "${PARITY_STDIN_LOG:-}" ]]; then
  stdin_head=""
  case " $* " in
    *" get -f - --ignore-not-found -o name ") stdin_head="tmp-get KUBERC=${KUBERC:-<unset>}" ;;
    *" --dry-run=server -f - ") stdin_head="${dry_kind} KUBERC=${KUBERC:-<unset>}" ;;
    *" -o go-template="*|*" delete --raw "*|*" wait --for=delete "*) stdin_head="${3:-} KUBERC=${KUBERC:-<unset>}" ;;
    *" diff "*|*" apply --server-side --force-conflicts -f - ") stdin_head="${3:-}" ;;
    *" replace --force -f - ") stdin_head="replace KUBERC=${KUBERC:-<unset>}" ;;
  esac
  if [[ -n "${stdin_head}" ]]; then
    printf '== %s\n' "${stdin_head}" >> "${PARITY_STDIN_LOG}"
    cat "${stdin_copy}" >> "${PARITY_STDIN_LOG}"
    printf '== end\n' >> "${PARITY_STDIN_LOG}"
  fi
fi
# parity_objs: <kind>/<name> of each object on stdin, one on each line.
parity_objs() { printf '%s\n' "${manifest}" | yq -N 'select(. != null) | .kind + "/" + .metadata.name' 2>/dev/null; }
# parity_one_tmp: stdin has one object, with a temporary name.
parity_one_tmp() { [[ "${1}" == */*-lodry && "${1}" != *$'\n'* ]]; }
case " $* " in
  *" get -f - "*" --show-managed-fields "*)
    if [[ -n "${PARITY_CSA_FAIL:-}" ]]; then
      echo "Error from server (Forbidden): configmaps is forbidden: CSA-STDERR-CANARY" >&2
      exit 1
    fi
    if [[ -n "${PARITY_CSA_AFTER:-}" ]] && (( $(grep -c -- ' --show-managed-fields ' "${PARITY_KUBECTL_LOG}") > 1 )); then
      cat "${PARITY_CSA_AFTER}"
    elif [[ -n "${PARITY_CSA_READ:-}" ]]; then
      cat "${PARITY_CSA_READ}"
    fi
    exit 0 ;;
  *" get --raw "*)
    [[ -z "${PARITY_STDIN_LOG:-}" ]] || printf '== api %s KUBERC=%s\n== end\n' "${5:-}" "${KUBERC:-<unset>}" >> "${PARITY_STDIN_LOG}"
    if [[ -n "${PARITY_HOOK_API_FAIL:-}" ]]; then
      echo "Error from server (ServiceUnavailable): HOOK-STDERR-CANARY" >&2
      exit 1
    fi
    if [[ "${5:-}" == /api/v1 ]]; then
      echo '{"kind":"APIResourceList","groupVersion":"v1","resources":[{"name":"configmaps","kind":"ConfigMap","namespaced":true},{"name":"namespaces","kind":"Namespace","namespaced":false},{"name":"pods","kind":"Pod","namespaced":true},{"name":"serviceaccounts","kind":"ServiceAccount","namespaced":true}]}'
      exit 0
    fi
    if [[ "${5:-}" == /apis/rbac.authorization.k8s.io/v1 ]]; then
      echo '{"kind":"APIResourceList","groupVersion":"rbac.authorization.k8s.io/v1","resources":[{"name":"clusterrolebindings","kind":"ClusterRoleBinding","namespaced":false}]}'
      exit 0
    fi
    if [[ "${5:-}" == /apis/batch/v1 ]]; then
      echo '{"kind":"APIResourceList","groupVersion":"batch/v1","resources":[{"name":"jobs","kind":"Job","namespaced":true}]}'
      exit 0
    fi
    echo "Error from server (NotFound): the server could not find the requested resource" >&2
    exit 1 ;;
  *" get -f - --ignore-not-found -o go-template="*)
    if [[ -n "${PARITY_HOOK_READ_PARTIAL:-}" ]]; then
      head -n 1 "${PARITY_HOOK_READ}"
      echo 'Error from server (InternalError): Internal error occurred: failed calling webhook "HOOK-STDERR-CANARY"' >&2
      exit 1
    fi
    if [[ -n "${PARITY_HOOK_READ_FAIL:-}" ]]; then
      echo "Error from server (Forbidden): configmaps is forbidden: HOOK-STDERR-CANARY" >&2
      exit 1
    fi
    if [[ -n "${PARITY_HOOK_READ_RACE:-}" ]]; then
      echo 'error: resource mapping not found for name: "x" namespace: "" from "STDIN": no matches for kind "X" in version "example.com/v1"' >&2
      exit 1
    fi
    [[ -z "${PARITY_HOOK_READ:-}" ]] || cat "${PARITY_HOOK_READ}"
    exit 0 ;;
  *" delete --raw "*" -f - "*)
    hook_del_re='^\{"kind":"DeleteOptions","apiVersion":"v1","preconditions":\{"uid":"[^"]+","resourceVersion":"[^"]+"\},"propagationPolicy":"Background"\}$'
    if (( $# != 7 )) || [[ ! "${manifest}" =~ ${hook_del_re} ]]; then
      echo "parity stub: a delete with no DeleteOptions with the preconditions on stdin" >&2
      exit 9
    fi
    if [[ -n "${PARITY_HOOK_DELETE_FAIL:-}" ]]; then
      echo "Error from server (Forbidden): HOOK-STDERR-CANARY" >&2
      exit 1
    fi
    if [[ -n "${PARITY_HOOK_DELETE_CONFLICT:-}" || ( -n "${PARITY_HOOK_DELETE_CONFLICT_SA:-}" && "${5:-}" == */serviceaccounts/cilium-sa ) ]]; then
      echo 'Error from server (Conflict): Operation cannot be fulfilled on configmaps "cilium-pre": Precondition failed: UID in precondition: u-1, UID in object meta: HOOK-STDERR-CANARY' >&2
      exit 1
    fi
    if [[ -n "${PARITY_HOOK_DELETE_NOTFOUND:-}" ]]; then
      echo 'Warning: HOOK-STDERR-CANARY' >&2
      echo 'Error from server (NotFound): configmaps "cilium-pre" not found' >&2
      exit 1
    fi
    if [[ -n "${PARITY_HOOK_DELETE_LOST:-}" ]]; then
      echo 'Unable to connect to the server: unexpected EOF HOOK-STDERR-CANARY' >&2
      exit 1
    fi
    if [[ -n "${PARITY_HOOK_DELETE:-}" ]]; then
      echo '{"kind":"Status","apiVersion":"v1","status":"Success","details":{"name":"HOOK-STDOUT-CANARY"}}'
      exit 0
    fi ;;
  *" wait --for=delete -f - "*)
    if [[ -n "${PARITY_HOOK_WAIT_FAIL:-}" ]]; then
      echo "error: timed out waiting for HOOK-STDERR-CANARY" >&2
      exit 1
    fi
    [[ -z "${PARITY_HOOK_DELETE:-}" ]] || exit 0 ;;
  *" get -f - --ignore-not-found -o name ")
    objs="$(parity_objs)"
    if (( $# != 8 )) || ! parity_one_tmp "${objs}"; then
      echo "parity stub: a read of a temporary name with no object with a temporary name on stdin" >&2
      exit 9
    fi
    cp "${stdin_copy}" "${PARITY_KUBECTL_LOG}.tmp"
    if [[ -n "${PARITY_HOOK_TMP_FAIL:-}" ]]; then
      echo "Error from server (Forbidden): HOOK-STDERR-CANARY" >&2
      exit 1
    fi
    [[ -z "${PARITY_HOOK_TMP_OUT:-}" ]] || printf '%s\n' "${PARITY_HOOK_TMP_OUT}"
    exit 0 ;;
  *" apply --server-side --force-conflicts --dry-run=server -f - ")
    objs="$(parity_objs)"
    if [[ "${dry_kind}" == copy-dry ]]; then
      if (( $# != 8 )) || ! parity_one_tmp "${objs}"; then
        echo "parity stub: a dry run of a new copy with no object with a temporary name on stdin" >&2
        exit 9
      fi
      if [[ -n "${PARITY_HOOK_COPY_FAIL:-}" && ( "${PARITY_HOOK_COPY_FAIL}" == 1 || "${PARITY_HOOK_COPY_FAIL}" == "${objs}" ) ]]; then
        echo 'The Job "x" is invalid: spec.template.spec.restartPolicy: Unsupported value: "Always" HOOK-STDERR-CANARY' >&2
        exit 1
      fi
      echo "${objs} serverside-applied (server dry run) HOOK-STDOUT-CANARY"
      exit 0
    fi
    if (( $# != 8 )) || [[ -z "${objs}" || "${objs}" == *-lodry || "${objs}" == *-lodry$'\n'* ]]; then
      echo "parity stub: a dry run of the other objects with no object or with a temporary name on stdin" >&2
      exit 9
    fi
    dry_err="" dry_any=""
    if [[ -n "${PARITY_HOOK_DRY_ERRS:-}" ]]; then
      while IFS=$'\t' read -r dry_obj dry_msg; do
        if grep -qxF -- "${dry_obj}" <<< "${objs}"; then
          dry_any=1
          [[ -n "${dry_err}" ]] || dry_err="${dry_msg}"
        fi
      done < "${PARITY_HOOK_DRY_ERRS}"
    fi
    if [[ "${objs}" == *$'\n'* ]]; then
      if [[ -n "${dry_any}" || -n "${PARITY_HOOK_BATCH_FAIL:-}" ]]; then
        echo "Error from server (BadRequest): the parity stub refuses the dry run of the other objects HOOK-STDERR-CANARY" >&2
        exit 1
      fi
    elif [[ -n "${dry_err}" ]]; then
      printf '%b\n' "${dry_err}" >&2
      exit 1
    fi
    echo "configmap/cilium serverside-applied (server dry run) HOOK-STDOUT-CANARY"
    exit 0 ;;
  *" replace --force -f - ")
    [[ -z "${PARITY_HOOK_APPLY_ERR:-}" ]] || exit 0 ;;
  *" apply "*)
    if [[ -n "${PARITY_HOOK_APPLY_FAIL:-}" && "${manifest}" == *"name: cilium-pre"* ]]; then
      echo "Error from server (Forbidden): the parity stub refuses the apply of the entry" >&2
      exit 1
    fi
    if [[ -n "${PARITY_HOOK_APPLY_ERR:-}" && "${manifest}" == *"name: cilium-pre"* ]] &&
      (( $(grep -c -- ' apply --server-side --force-conflicts -f -$' "${PARITY_KUBECTL_LOG}") == 1 )); then
      printf '%b\n' "${PARITY_HOOK_APPLY_ERR}" >&2
      exit 1
    fi
    if [[ -n "${PARITY_CSA_APPLY:-}" ]]; then
      echo "configmap/cilium serverside-applied"
      exit 0
    fi ;;
  *" diff "*)
    case "${manifest}" in
      *"name: cilium-ca"*|*"name: extra-cm"*|*"name: extra"*)
        cat <<'DIFF'
diff -u -N /tmp/LIVE-1/v1.ConfigMap.kube-system.extra /tmp/MERGED-1/v1.ConfigMap.kube-system.extra
--- /tmp/LIVE-1/v1.ConfigMap.kube-system.extra	2026-10-12 10:00:00.000000000 +0000
+++ /tmp/MERGED-1/v1.ConfigMap.kube-system.extra	2026-10-12 10:00:00.000000000 +0000
@@ -3,4 +3,5 @@
 kind: ConfigMap
 metadata:
   name: extra
+  foo: bar
diff -u -N /tmp/LIVE-1/v1.ConfigMap.kube-system.new /tmp/MERGED-1/v1.ConfigMap.kube-system.new
--- /tmp/LIVE-1/v1.ConfigMap.kube-system.new	1970-01-01 00:00:00.000000000 +0000
+++ /tmp/MERGED-1/v1.ConfigMap.kube-system.new	2026-10-12 10:00:00.000000000 +0000
@@ -0,0 +1,4 @@
+apiVersion: v1
+kind: ConfigMap
+metadata:
+  name: new
diff -u -N /tmp/LIVE-1/v1.ConfigMap.kube-system.other /tmp/MERGED-1/v1.ConfigMap.kube-system.other
--- /tmp/LIVE-1/v1.ConfigMap.kube-system.other	1970-01-01 00:00:00.000000000 +0000
+++ /tmp/MERGED-1/v1.ConfigMap.kube-system.other	2026-10-12 10:00:00.000000000 +0000
@@ -0,0 +1,4 @@
+apiVersion: v1
+kind: ConfigMap
+metadata:
+  name: other
DIFF
        exit 1 ;;
      *"name: cilium"*) exit 0 ;;
      *) echo "error: the server could not be reached" >&2; exit 2 ;;
    esac ;;
esac
echo "parity stub: kubectl $1 $2 $3 must not be reached by a dry run" >&2
exit 7
SH
export PARITY_KUBECTL_LOG="${WORK}/kubectl.log"
# The argv log is cleared BEFORE each side: a dry_expect_rc run (the Go
# side alone, no post hook) would otherwise leak its calls into the next case.
dry_pre() { reset_fixtures; rm -rf "${PROJ}/clusters/dry.dev/.registries.json" "${PROJ}/render-out" "${WORK}/kubectl.log"; }
dry_post() {  # <impl>: keep the kubectl log and the render dir per side (normalized)
  if [[ -f "${WORK}/kubectl.log" ]]; then
    sed -E "s|${PROJ}|PROJ|g" "${WORK}/kubectl.log" > "${WORK}/kubectl.${1}.log"
    rm -f "${WORK}/kubectl.log"
  else
    : > "${WORK}/kubectl.${1}.log"
  fi
  rm -rf "${WORK}/render.${1}"
  if [[ -d "${PROJ}/render-out" ]]; then cp -R "${PROJ}/render-out" "${WORK}/render.${1}"; else mkdir -p "${WORK}/render.${1}"; fi
}
dry_check() { PARITY_PRE_EACH=dry_pre PARITY_POST_EACH=dry_post check "$@"; }
dry_expect_rc() { PARITY_PRE_EACH=dry_pre expect_rc "$@"; }
# The three entries: cilium unchanged, extra-cm differs (1 changed, 2 new),
# ccm unreachable (an error) → rc 2, every line reported.
dry_check - bootstrap --domain dry.dev --dry-run --render-dir render-out
parity::state_same "${WORK}/kubectl.bash.log" "${WORK}/kubectl.go.log" "kubectl argv of lo bootstrap --dry-run" || failures=$((failures + 1))
tree_check "${WORK}/render.go" "${WORK}/render.bash" "render dir of lo bootstrap --dry-run"
for side in bash go; do
  tls_absent "${side}: a dry run never applies"  "${WORK}/kubectl.${side}.log" " apply "
  tls_pin    "${side}: three server-side diffs"  "${WORK}/kubectl.${side}.log" "^kubectl --kubeconfig PROJ/\.kubeconfig/dryc\.yaml diff --server-side --force-conflicts -f -$"
  tls_pin    "${side}: cilium unchanged"         "${WORK}/${side}.out" "^bootstrap dry-run: cilium: unchanged$"
  tls_pin    "${side}: extra-cm differs"         "${WORK}/${side}.out" "^bootstrap dry-run: extra-cm: differs changed=1 new=2$"
  tls_pin    "${side}: ccm error"                "${WORK}/${side}.out" "^bootstrap dry-run: ccm: error$"
  tls_pin    "${side}: the summary"              "${WORK}/${side}.out" "^bootstrap dry-run: entries=3 unchanged=1 differs=1 rendered=0 skipped=0 inconclusive=0 errors=1 nondeterministic=0$"
  tls_pin    "${side}: the render dir is named"  "${WORK}/${side}.err" "^bootstrap dry-run: files under render-out$"
  if [[ -s "${WORK}/render.${side}/02-extra-cm.diff" ]]; then echo "ok: ${side}: 02-extra-cm.diff holds the diff"; else fail "${side}: 02-extra-cm.diff empty or missing"; fi
  if [[ -f "${WORK}/render.${side}/01-cilium.diff" && ! -s "${WORK}/render.${side}/01-cilium.diff" ]]; then echo "ok: ${side}: 01-cilium.diff is empty"; else fail "${side}: 01-cilium.diff not an empty file"; fi
  if [[ -s "${WORK}/render.${side}/03-ccm.yaml" ]]; then echo "ok: ${side}: 03-ccm.yaml rendered before the failed diff"; else fail "${side}: 03-ccm.yaml missing"; fi
done
dry_expect_rc 2 bootstrap --domain dry.dev --dry-run --render-dir render-out
# A failed diff without --render-dir: both sides print the same fixed line
# (the <dir> placeholder, the project's kubectl, the paths in single quotes)
# and never the kubectl message.
dry_check - bootstrap --domain dry.dev --dry-run --only ccm
dry_expect_rc 2 bootstrap --domain dry.dev --dry-run --only ccm
for side in bash go; do
  tls_pin    "${side}: ccm error without --render-dir" "${WORK}/${side}.out" "^bootstrap dry-run: ccm: error$"
  tls_pin    "${side}: the failed line names <dir>"   "${WORK}/${side}.err" "^\[error\] bootstrap: kubectl diff failed for ccm \(rc=2\)\. lo does not show the kubectl message: it can quote a value of the manifest\. To see it, do the dry run again with --render-dir <dir> \(<dir> is a directory that you choose\), then run: 'PROJ/\.bin/kubectl' --kubeconfig 'PROJ/\.kubeconfig/dryc\.yaml' diff --server-side --force-conflicts -f '<dir>/[0-9]{2}-ccm\.yaml'$"
  tls_absent "${side}: no kubectl message"            "${WORK}/${side}.err" "could not be reached"
done
# --only narrows the run: one entry; its unchanged diff → rc 0.
dry_check - bootstrap --domain dry.dev --dry-run --only cilium
dry_expect_rc 0 bootstrap --domain dry.dev --dry-run --only cilium
# The addon name of a renamed entry matches; the entry differs → rc 1.
dry_check - bootstrap --domain dry.dev --dry-run --only extra
dry_expect_rc 1 bootstrap --domain dry.dev --dry-run --only extra
# The key as written in spec.bootstrap matches too (`./targets/extra`); the
# report line names the entry the way --only takes it (#281).
dry_check - bootstrap --domain dry.dev --dry-run --only ./targets/extra
dry_expect_rc 1 bootstrap --domain dry.dev --dry-run --only ./targets/extra
for side in bash go; do
  tls_pin "${side}: --only takes the key as written" "${WORK}/${side}.out" "^bootstrap dry-run: extra-cm: differs changed=1 new=2$"
done
# --no-diff: render only, kubectl is never reached (an empty argv log).
dry_check - bootstrap --domain dry.dev --dry-run --no-diff --only cilium,ccm --render-dir render-out
for side in bash go; do
  if [[ ! -s "${WORK}/kubectl.${side}.log" ]]; then echo "ok: ${side}: --no-diff never reached kubectl"; else fail "${side}: --no-diff reached kubectl"; fi
  tls_pin "${side}: ccm rendered" "${WORK}/${side}.out" "^bootstrap dry-run: ccm: rendered$"
done
tree_check "${WORK}/render.go" "${WORK}/render.bash" "render dir of lo bootstrap --dry-run --no-diff"
# An unknown --only name lists the valid names; the flag dependencies.
dry_check - bootstrap --domain dry.dev --only nope
for side in bash go; do
  tls_pin "${side}: the unknown --only name lists the entries" "${WORK}/${side}.err" "bootstrap: --only: unknown entry 'nope' \(valid: cilium, extra-cm, ccm\)"
done
dry_check - bootstrap --domain dry.dev --render-dir render-out
dry_check - bootstrap --domain dry.dev --no-diff
dry_check - provision --domain dry.dev --dry-run
dry_check - provision --domain dry.dev --only cilium
dry_check - provision --domain dry.dev -b --no-diff
# lo provision --bootstrap --dry-run: the same dry run through the provision
# dispatch (kind Lo: no gate either way; the tail's writers are skipped).
dry_check - provision --domain dry.dev --bootstrap --dry-run --only cilium
dry_expect_rc 0 provision --domain dry.dev --bootstrap --dry-run --only cilium
dry_check - provision --domain beta.cloud --bootstrap --dry-run     # cloud kind: NOT gated, stops at the missing kubeconfig (rc 2: a dry run's failure outside the diff; never 3)
dry_expect_rc 2 provision --domain beta.cloud --bootstrap --dry-run

# ── lo bootstrap: the check of the field managers ────────────────────────────
# Before each diff, and before and after each apply, lo reads the field
# managers of the live objects of the entry (kubectl get -f - with a
# jsonpath template). The read names two client-side writers of the live
# cilium ConfigMap (Update entries that own the last-applied annotation),
# with a backslash in a manager name and a control byte in a label key:
# both sides send the same argv (the template included), escape the names
# in the same way and print the same lines. An entry of a writer with
# another apiVersion (v1beta1) does not move to lo, so its label tier is
# not named. A dry run counts the entry as differs (rc 1) although its
# diff is unchanged; --skip-client-side-owned leaves the object out. A read
# that fails is a warning, or under --skip-client-side-owned an error; lo
# never prints its kubectl message.
printf 'O\tv1\tConfigMap\tkube-system\tcilium\tu-c\t1\nM\tkubectl-client-side-apply\tUpdate\t\tv1\t{".":{},"f:team":{},"f:k\\u001bx":{}}\t{".":{},"f:kubectl.kubernetes.io/last-applied-configuration":{},"f:note":{}}\nM\tkubectl-client-side-apply\tUpdate\t\tv1beta1\t{"f:tier":{}}\t\nM\tevil\\\tUpdate\t\tv1\t\t{"f:kubectl.kubernetes.io/last-applied-configuration":{}}\nO\tv1\tList\t\t\t\t\n' > "${WORK}/csa.read"
printf 'O\tv1\tConfigMap\tkube-system\tcilium\tu-c\t2\nM\tkubectl\tApply\t\tv1\t{"f:team":{}}\t\nO\tv1\tList\t\t\t\t\n' > "${WORK}/csa.after"
csa_pin() {  # <label> <file> <fixed text>: a line ends with the text
  # ENVIRON, not -v: awk -v reads backslash escapes in the value.
  if CSA_PIN_TEXT="${3}" awk 'BEGIN { t = ENVIRON["CSA_PIN_TEXT"] }
      length($0) >= length(t) && substr($0, length($0) - length(t) + 1) == t { f = 1 }
      END { exit !f }' "${2}"; then echo "ok: ${1}"; else
    echo "FAIL: ${1}: no line ends with ${3} in ${2}:"; sed 's/^/  /' "${2}" | head -20
    failures=$((failures + 1))
  fi
}
csa_warn='[warn] bootstrap: cilium: ConfigMap kube-system/cilium: client-side writers (evil\\, kubectl-client-side-apply) own fields; the apply moves them to lo and drops what the target does not set: labels k\x1bx, team; annotation note'
csa_failed='[warn] bootstrap: cilium: lo cannot read the field managers of the live objects (kubectl get exited 1), so it cannot name the fields that the apply drops'
PARITY_CSA_READ="${WORK}/csa.read" dry_check - bootstrap --domain dry.dev --dry-run --only cilium
parity::state_same "${WORK}/kubectl.bash.log" "${WORK}/kubectl.go.log" "kubectl argv of the dry run with a client-side writer" || failures=$((failures + 1))
PARITY_CSA_READ="${WORK}/csa.read" dry_expect_rc 1 bootstrap --domain dry.dev --dry-run --only cilium
for side in bash go; do
  tls_pin "${side}: the read before the diff" "${WORK}/kubectl.${side}.log" "^kubectl --kubeconfig PROJ/\.kubeconfig/dryc\.yaml get -f - --ignore-not-found --show-managed-fields -o jsonpath=\{range \.items\[\*\]\}"
  tls_pin "${side}: a client-side writer makes the entry differ" "${WORK}/${side}.out" "^bootstrap dry-run: cilium: differs \(client-side owned: 1\)$"
  csa_pin "${side}: the writers and the keys, escaped" "${WORK}/${side}.err" "${csa_warn}"
done
PARITY_CSA_READ="${WORK}/csa.read" dry_check - bootstrap --domain dry.dev --dry-run --only cilium --skip-client-side-owned
parity::state_same "${WORK}/kubectl.bash.log" "${WORK}/kubectl.go.log" "kubectl argv of the dry run with --skip-client-side-owned" || failures=$((failures + 1))
PARITY_CSA_READ="${WORK}/csa.read" dry_expect_rc 0 bootstrap --domain dry.dev --dry-run --only cilium --skip-client-side-owned
for side in bash go; do
  tls_pin "${side}: the object is left out" "${WORK}/${side}.out" "^bootstrap dry-run: cilium: unchanged \(client-side owned, left out: 1\)$"
  csa_pin "${side}: the left-out object is named" "${WORK}/${side}.err" '[warn] bootstrap: cilium: ConfigMap kube-system/cilium: left out of the apply (--skip-client-side-owned): client-side writers (evil\\, kubectl-client-side-apply) own fields'
done
PARITY_CSA_FAIL=1 dry_check - bootstrap --domain dry.dev --dry-run --only cilium
PARITY_CSA_FAIL=1 dry_expect_rc 0 bootstrap --domain dry.dev --dry-run --only cilium
for side in bash go; do
  csa_pin "${side}: a read that fails is a warning" "${WORK}/${side}.err" "${csa_failed}"
  tls_absent "${side}: no kubectl message of the read" "${WORK}/${side}.err" "CSA-STDERR-CANARY"
done
PARITY_CSA_FAIL=1 dry_check - bootstrap --domain dry.dev --dry-run --only cilium --skip-client-side-owned
PARITY_CSA_FAIL=1 dry_expect_rc 2 bootstrap --domain dry.dev --dry-run --only cilium --skip-client-side-owned
for side in bash go; do
  tls_pin "${side}: a read that fails is an error under --skip-client-side-owned" "${WORK}/${side}.out" "^bootstrap dry-run: cilium: error$"
  tls_absent "${side}: no kubectl message of the read (skip)" "${WORK}/${side}.err" "CSA-STDERR-CANARY"
done
dry_check - provision --domain dry.dev --skip-client-side-owned
for side in bash go; do
  csa_pin "${side}: --skip-client-side-owned requires --bootstrap" "${WORK}/${side}.err" "--skip-client-side-owned requires --bootstrap"
done
dry_check - bootstrap --domain dry.dev --dry-run --no-diff --skip-client-side-owned
dry_expect_rc 2 bootstrap --domain dry.dev --dry-run --no-diff --skip-client-side-owned
for side in bash go; do
  csa_pin "${side}: --skip-client-side-owned does not work with --no-diff" "${WORK}/${side}.err" "--skip-client-side-owned does not work with --no-diff: --no-diff does not read the cluster"
done
# The real run: the warning before the apply, the dropped keys after it
# (the read after the apply finds the label team owned, the rest gone).
# With --skip-client-side-owned nothing of the entry is left: no apply of
# the entry (the cluster inventory is still applied).
PARITY_CSA_APPLY=1 PARITY_CSA_READ="${WORK}/csa.read" PARITY_CSA_AFTER="${WORK}/csa.after" dry_check - bootstrap --domain dry.dev --only cilium
parity::state_same "${WORK}/kubectl.bash.log" "${WORK}/kubectl.go.log" "kubectl argv of the real run with a client-side writer" || failures=$((failures + 1))
for side in bash go; do
  csa_pin "${side}: the real run names the writers" "${WORK}/${side}.out" "${csa_warn}"
  csa_pin "${side}: the real run names the dropped keys" "${WORK}/${side}.out" '[warn] bootstrap: cilium: ConfigMap kube-system/cilium: the apply dropped label k\x1bx; annotation note'
  if [[ "$(grep -c -- ' --show-managed-fields ' "${WORK}/kubectl.${side}.log")" == 2 ]]; then echo "ok: ${side}: a read before and after the apply"; else fail "${side}: not two reads around the apply"; fi
done
PARITY_CSA_APPLY=1 PARITY_CSA_READ="${WORK}/csa.read" dry_check - bootstrap --domain dry.dev --only cilium --skip-client-side-owned
for side in bash go; do
  csa_pin "${side}: the real run names the left-out object" "${WORK}/${side}.out" '[warn] bootstrap: cilium: ConfigMap kube-system/cilium: left out of the apply (--skip-client-side-owned): client-side writers (evil\\, kubectl-client-side-apply) own fields'
  tls_absent "${side}: nothing is left to apply" "${WORK}/kubectl.${side}.log" " apply --server-side --force-conflicts -f -$"
done
PARITY_CSA_APPLY=1 PARITY_CSA_READ="${WORK}/csa.read" dry_expect_rc 0 bootstrap --domain dry.dev --only cilium --skip-client-side-owned

# ── lo bootstrap: the Helm hooks ─────────────────────────────────────────────
# The render of the cilium entry carries Helm hooks (PARITY_HOOKS, see the
# stub kustomize). A dry run reads and deletes nothing for the hooks: it
# diffs the render without the two hooks of an install or an upgrade and
# without the hooks that lo leaves out (the test Pod, the pre-delete Job, the
# three hooks with an event that Helm does not know), and counts them on the
# line of the entry. It cannot see a live object without the annotation,
# which the real run applies in place: the entry is "inconclusive (Helm hooks
# not diffed)", rc 2. The real run reads the API of the two hooks
# (get --raw /api/v1, once) after the check of the field managers, and
# their live copies (KUBERC=off), deletes the copy that has the annotation
# helm.sh/hook with the preconditions uid and resourceVersion of the read
# (delete --raw), waits until it is gone, names the copy without it, and
# applies the render without the hooks that lo leaves out. Before the first
# delete, a server dry run with the request of the apply (apply
# --server-side --force-conflicts --dry-run=server) checks the other objects
# of the entry, and a new copy of each hook to delete under a temporary name
# (the length of the name, the end is -lodry), after a read of that name
# (get -f - --ignore-not-found -o name); when the dry run of the other
# objects fails, each object gets a dry run alone and a verdict: a missing
# CRD, a missing namespace or a webhook whose Service the entry creates is
# excused (a [warn] line); a field that is immutable gives, with
# LOK8S_FORCE_RECREATE, a dry run of a new copy too; each other error (a
# terminating object, another webhook, an immutable field with no force)
# fails the entry with a line that names the object. Before each delete a
# line names the copy. A delete that finds the copy gone (404)
# goes on. A Namespace hook is applied in place, with a [warn] line. Under
# --skip-client-side-owned, lo deletes no copy of a hook that a client-side
# writer owns, also of a ClusterRoleBinding with a namespace in the render
# (kubectl drops it). Each step that fails fails the entry (rc 1), and lo
# never prints the kubectl message: a read of the API, a read of the live
# copies (also for a missing CRD, and a webhook error after a part of the
# output), a live copy that lo did not ask for, a dry run, the read of a
# temporary name, a name that lo cannot change alone (an anchor, an
# alias), a delete, a precondition that fails, a wait, the apply. After a
# delete, the failure names the copies that are gone, and a delete whose
# answer is lost names the copy as one that can be gone; after the apply,
# the copies that can be missing and the path of each; the counts come
# only after the apply worked. The plan refuses a List next to a hook, two objects with
# one identity (two ClusterRoleBindings with one name in two namespaces
# too), and a value that is not ASCII, before any call of the hooks. With
# --no-diff, the line of the entry is "rendered" alone. The stub kubectl
# logs the stdin of the calls (PARITY_STDIN_LOG): both sides must send the
# same bytes, also for the YAML of a new copy (an octal mode and a YAML 1.1
# bool keep their text). A key that a map of the render holds two times is no case
# here: both sides keep the last pair (Go: lastKeyWins, bash: yq), as
# kubectl does (the unit tests TestPlanHooksKeyTwoTimes and the bats "a key
# two times").
printf 'H\tv1\tConfigMap\tkube-system\tcilium-pre\tu-1\t5\thook\nH\tv1\tServiceAccount\tkube-system\tcilium-sa\tu-2\t6\t\n' > "${WORK}/hook.read"
printf 'H\tv1\tConfigMap\tkube-system\tcilium-pre\tu-1\t5\thook\nH\tv1\tNamespace\t\tcilium-ns\tu-3\t7\thook\n' > "${WORK}/hook.read.member"
printf 'H\tv1\tConfigMap\tkube-system\tcilium-pre\tu-1\t5\thook\nH\tv1\tServiceAccount\tkube-system\tcilium-sa\tu-2\t6\thook\n' > "${WORK}/hook.read.two"
printf 'H\tv1\tServiceAccount\tkube-system\tcilium-sa\tu-2\t6\thook\n' > "${WORK}/hook.read.sa"
printf 'H\trbac.authorization.k8s.io/v1\tClusterRoleBinding\t\tcilium-crb\tu-9\t3\thook\n' > "${WORK}/hook.read.crb"
printf 'O\trbac.authorization.k8s.io/v1\tClusterRoleBinding\t\tcilium-crb\tu-9\t3\nM\tkubectl-client-side-apply\tUpdate\t\trbac.authorization.k8s.io/v1\t\t{"f:kubectl.kubernetes.io/last-applied-configuration":{}}\nO\tv1\tConfigMap\tkube-system\tcilium-pre\tu-1\t5\nO\tv1\tList\t\t\t\t\n' > "${WORK}/csa.read.crb"
printf 'O\tv1\tConfigMap\tkube-system\tcilium-pre\tu-1\t5\nM\tkubectl-client-side-apply\tUpdate\t\tv1\t\t{"f:kubectl.kubernetes.io/last-applied-configuration":{}}\nO\tv1\tServiceAccount\tkube-system\tcilium-sa\tu-2\t6\nO\tv1\tList\t\t\t\t\n' > "${WORK}/csa.read.hook"
# Under --skip-client-side-owned, the delete of a copy needs the uid and the
# resourceVersion of the read of the field managers: a copy that changed
# after that read (race: rv 4, the read of the live copies gives 5), and a
# copy that the read did not give (none).
printf 'O\tv1\tConfigMap\tkube-system\tcilium-pre\tu-1\t4\nO\tv1\tServiceAccount\tkube-system\tcilium-sa\tu-2\t6\nO\tv1\tList\t\t\t\t\n' > "${WORK}/csa.read.race"
printf 'O\tv1\tServiceAccount\tkube-system\tcilium-sa\tu-2\t6\nO\tv1\tList\t\t\t\t\n' > "${WORK}/csa.read.none"
printf 'H\tv1\tConfigMap\tkube-system\tcilium-pre\tu-1\t5\thook\nH\tv1\tConfigMap\tkube-system\tcilium-alias\tu-8\t9\thook\n' > "${WORK}/hook.read.alias"
printf 'H\tbatch/v1\tJob\tkube-system\tcilium-bytes\tu-7\t8\thook\n' > "${WORK}/hook.read.bytes"
export PARITY_HOOKS=1 PARITY_STDIN_LOG="${WORK}/stdin.log"
hook_pre() { dry_pre; rm -f "${WORK}/stdin.log" "${WORK}/kubectl.log.tmp"; }
hook_post() {  # <impl>: dry_post, and the stdin log per side (normalized)
  dry_post "${1}"
  if [[ -f "${WORK}/stdin.log" ]]; then
    sed -E "s|${PROJ}|PROJ|g" "${WORK}/stdin.log" > "${WORK}/stdin.${1}.log"
    rm -f "${WORK}/stdin.log"
  else
    : > "${WORK}/stdin.${1}.log"
  fi
}
hook_check() { PARITY_PRE_EACH=hook_pre PARITY_POST_EACH=hook_post check "$@"; }
hook_expect_rc() { PARITY_PRE_EACH=hook_pre expect_rc "$@"; }
hook_both() {  # <side>: stdout and stderr of the side in one file (a real run prints the lines of an entry on stdout)
  cat "${WORK}/${1}.out" "${WORK}/${1}.err" > "${WORK}/${1}.both"
}
hook_block() {  # <side> <header>: the stdin of one call, from the stdin log of the side
  HOOK_HEADER="${2}" awk 'BEGIN { h = ENVIRON["HOOK_HEADER"] }
      $0 == h { on = 1; next }
      on && $0 == "== end" { exit }
      on' "${WORK}/stdin.${1}.log" > "${WORK}/block.${1}"
}
hook_block_is() {  # <side> <header> <label> <want>: the stdin of one call is <want>, byte for byte
  hook_block "${1}" "${2}"
  printf '%s' "${4}" > "${WORK}/block.want"
  if cmp -s "${WORK}/block.want" "${WORK}/block.${1}"; then echo "ok: ${1}: ${3}"; else
    fail "${1}: ${3}: the stdin is:"; sed 's/^/  /' "${WORK}/block.${1}" | head -10
  fi
}
hook_order() {  # <side> <label> <regex>...: the first line of each regex comes in this order in the argv log
  local side="${1}" label="${2}"; shift 2
  if HOOK_RES="$(printf '%s\n' "$@")" awk 'BEGIN { n = split(ENVIRON["HOOK_RES"], re, "\n") }
      { for (i = 1; i <= n; i++) if (!at[i] && $0 ~ re[i]) at[i] = NR }
      END { for (i = 1; i <= n; i++) if (!at[i] || (i > 1 && at[i] <= at[i - 1])) exit 1 }' "${WORK}/kubectl.${side}.log"; then
    echo "ok: ${side}: ${label}"
  else
    fail "${side}: ${label}"
  fi
}
hook_kc='^kubectl --kubeconfig PROJ/\.kubeconfig/dryc\.yaml'
hook_kept='[warn] bootstrap: cilium: Helm hook Namespace cilium-ns: lo does not delete an object of this kind, so it applies the hook in place'
hook_gone_pre='[error] bootstrap: cilium: the live copies of the Helm hooks ConfigMap kube-system/cilium-pre are gone and lo did not create them again: run the entry again to create them'
hook_missing_pre='[error] bootstrap: cilium: lo deleted the live copies of the Helm hooks ConfigMap kube-system/cilium-pre, and the apply that creates them again failed, so they can be missing: to check, read /api/v1/namespaces/kube-system/configmaps/cilium-pre with kubectl get --raw, and run the entry again to create them'
hook_unknown='Helm does not know one of its events, so lo leaves the hook out, as Helm does'
hook_entry_apply=' apply --server-side --force-conflicts -f -$'
hook_delete=" delete --raw /api/v1/namespaces/kube-system/configmaps/cilium-pre -f -$"
hook_wait=" wait --for=delete -f - --timeout=120s$"
hook_dry_apply=' apply --server-side --force-conflicts --dry-run=server -f -$'
hook_tmp_get=' get -f - --ignore-not-found -o name$'
hook_live_pre='bootstrap: cilium: Helm hook ConfigMap kube-system/cilium-pre: lo deletes the live copy, so that the apply creates it again (when the run stops before the apply, run the entry again)'
hook_maybe_pre='[error] bootstrap: cilium: the live copies of the Helm hooks ConfigMap kube-system/cilium-pre can be gone (lo cannot tell from the result of the delete), and lo did not create them again: run the entry again to create them'
hook_no_msg='. lo does not show the kubectl message: it can quote a value of the manifest. To see it, run again with LO_SHOW_SENSITIVE_OUTPUT=1'
hook_dry_no='lo deletes no live copy of a Helm hook and does not apply the entry'
hook_dry_new_fail="[error] bootstrap: cilium: Helm hook ConfigMap kube-system/cilium-pre: the server dry run of a new copy failed (kubectl apply exited 1), so ${hook_dry_no}"
hook_dry_alone_ok="[error] bootstrap: cilium: the server dry run of the other objects of the entry failed (kubectl apply exited 1), and the dry run of each object alone worked, so ${hook_dry_no}"
hook_dry_excused='the server dry run found a missing CRD or namespace that the entry creates, or a webhook whose Service the entry creates: the apply waits for these, so lo goes on'
hook_dry_replace='a field cannot change in place, and the apply recreates the object (--force-recreate): lo dry-runs a new copy under a temporary name'
hook_blocks() {  # <side> <header>: the stdin of each call with the header, from the stdin log of the side
  HOOK_HEADER="${2}" awk 'BEGIN { h = ENVIRON["HOOK_HEADER"] }
      $0 == h { on = 1; next }
      on && $0 == "== end" { on = 0; next }
      on' "${WORK}/stdin.${1}.log" > "${WORK}/block.${1}"
}
hook_dry_before_delete() {  # <side>: each dry run comes before the first delete
  if awk '/ --dry-run=server / { d = NR } / delete --raw / && !x { x = NR } END { exit !(d && x && d < x) }' "${WORK}/kubectl.${1}.log"; then
    echo "ok: ${1}: each dry run comes before the first delete"
  else
    fail "${1}: a dry run after the first delete, or no dry run"
  fi
}
hook_left_out='^  name: cilium-(test|pre-delete|old|mixed-delete|mixed-install)$'
# The dry run.
hook_check - bootstrap --domain dry.dev --dry-run --only cilium
parity::state_same "${WORK}/kubectl.bash.log" "${WORK}/kubectl.go.log" "kubectl argv of the dry run with Helm hooks" || failures=$((failures + 1))
parity::state_same "${WORK}/stdin.bash.log" "${WORK}/stdin.go.log" "kubectl stdin of the dry run with Helm hooks" || failures=$((failures + 1))
hook_expect_rc 2 bootstrap --domain dry.dev --dry-run --only cilium
for side in bash go; do
  hook_both "${side}"
  tls_pin    "${side}: the dry run is inconclusive and counts the Helm hooks" "${WORK}/${side}.out" "^bootstrap dry-run: cilium: inconclusive \(Helm hooks not diffed\) \(Helm hooks: 2 re-created, 5 left out\)$"
  csa_pin    "${side}: the dry run names the Namespace hook" "${WORK}/${side}.both" "${hook_kept}"
  csa_pin    "${side}: the dry run names the unknown event" "${WORK}/${side}.both" "Helm hook ConfigMap kube-system/cilium-old: ${hook_unknown}"
  csa_pin    "${side}: the dry run names an unknown event next to a delete event" "${WORK}/${side}.both" "Helm hook Job kube-system/cilium-mixed-delete: ${hook_unknown}"
  csa_pin    "${side}: the dry run names an unknown event next to an install event" "${WORK}/${side}.both" "Helm hook ConfigMap kube-system/cilium-mixed-install: ${hook_unknown}"
  tls_absent "${side}: the dry run reads no API of a hook" "${WORK}/kubectl.${side}.log" " get --raw "
  tls_absent "${side}: the dry run reads no live copy" "${WORK}/kubectl.${side}.log" " -o go-template="
  tls_absent "${side}: the dry run deletes nothing" "${WORK}/kubectl.${side}.log" " delete "
  tls_absent "${side}: the dry run waits for no delete" "${WORK}/kubectl.${side}.log" " wait --for=delete "
  hook_block "${side}" "== diff"
  tls_pin    "${side}: the diff has the Namespace hook" "${WORK}/block.${side}" "^  name: cilium-ns$"
  tls_absent "${side}: the diff has no hook that the real run creates again" "${WORK}/block.${side}" "^  name: cilium-(pre|sa)$"
  tls_absent "${side}: the diff has no hook that lo leaves out" "${WORK}/block.${side}" "${hook_left_out}"
done
# The diff input keeps the final line breaks of its last object: the
# ConfigMap cilium-keep ends with a block with the indicator |+ and three
# line breaks, and lo leaves out the test hook after it.
PARITY_HOOKS_EXTRA=keep hook_check - bootstrap --domain dry.dev --dry-run --only cilium
parity::state_same "${WORK}/stdin.bash.log" "${WORK}/stdin.go.log" "kubectl stdin of the dry run with a last |+ block" || failures=$((failures + 1))
for side in bash go; do
  tls_pin "${side}: the dry run with a last |+ block counts the test hook" "${WORK}/${side}.out" "^bootstrap dry-run: cilium: inconclusive \(Helm hooks not diffed\) \(Helm hooks: 2 re-created, 6 left out\)$"
  hook_block "${side}" "== diff"
  if [[ "$(cat "${WORK}/block.${side}"; printf .)" == *$'  name: cilium-keep\n  namespace: kube-system\ndata:\n  k: |+\n    a\n\n\n.' ]]; then
    echo "ok: ${side}: the diff input keeps the final line breaks of the |+ block"
  else
    fail "${side}: the diff input lost the final line breaks of the |+ block"; tail -n 4 "${WORK}/block.${side}" | cat -A | sed 's/^/  /'
  fi
done
# The diff input keeps the exact bytes at the end of the render: the
# ConfigMap cilium-keep is the last object of the render, after the test
# hook that lo leaves out.
PARITY_HOOKS_EXTRA=keeplast hook_check - bootstrap --domain dry.dev --dry-run --only cilium
parity::state_same "${WORK}/stdin.bash.log" "${WORK}/stdin.go.log" "kubectl stdin of the dry run with a |+ block at the end of the render" || failures=$((failures + 1))
for side in bash go; do
  tls_pin "${side}: the dry run with a |+ block at the end of the render counts the test hook" "${WORK}/${side}.out" "^bootstrap dry-run: cilium: inconclusive \(Helm hooks not diffed\) \(Helm hooks: 2 re-created, 6 left out\)$"
  hook_block "${side}" "== diff"
  if [[ "$(cat "${WORK}/block.${side}"; printf .)" == *$'  name: cilium-keep\n  namespace: kube-system\ndata:\n  k: |+\n    a\n\n\n.' ]]; then
    echo "ok: ${side}: the diff input keeps the final line breaks at the end of the render"
  else
    fail "${side}: the diff input lost the final line breaks at the end of the render"; tail -n 4 "${WORK}/block.${side}" | cat -A | sed 's/^/  /'
  fi
done
# --no-diff: the line of the entry is "rendered" alone, with no mark of the
# hooks (a gate that renders each entry reads that word), and no kubectl.
hook_check - bootstrap --domain dry.dev --dry-run --no-diff --only cilium
hook_expect_rc 0 bootstrap --domain dry.dev --dry-run --no-diff --only cilium
for side in bash go; do
  tls_pin "${side}: --no-diff with Helm hooks prints rendered" "${WORK}/${side}.out" "^bootstrap dry-run: cilium: rendered$"
  if [[ ! -s "${WORK}/kubectl.${side}.log" ]]; then echo "ok: ${side}: --no-diff with Helm hooks never reached kubectl"; else fail "${side}: --no-diff with Helm hooks reached kubectl"; fi
done
# The real run: a live hook copy and a live object without the annotation.
PARITY_CSA_APPLY=1 PARITY_HOOK_READ="${WORK}/hook.read" PARITY_HOOK_DELETE=1 hook_check - bootstrap --domain dry.dev --only cilium
parity::state_same "${WORK}/kubectl.bash.log" "${WORK}/kubectl.go.log" "kubectl argv of the real run with Helm hooks" || failures=$((failures + 1))
parity::state_same "${WORK}/stdin.bash.log" "${WORK}/stdin.go.log" "kubectl stdin of the real run with Helm hooks" || failures=$((failures + 1))
PARITY_CSA_APPLY=1 PARITY_HOOK_READ="${WORK}/hook.read" PARITY_HOOK_DELETE=1 hook_expect_rc 0 bootstrap --domain dry.dev --only cilium
for side in bash go; do
  hook_both "${side}"
  csa_pin    "${side}: the real run counts the Helm hooks" "${WORK}/${side}.both" "bootstrap: cilium: Helm hooks: 2 re-created, 5 left out"
  csa_pin    "${side}: the real run names the Namespace hook" "${WORK}/${side}.both" "${hook_kept}"
  csa_pin    "${side}: the real run names the unknown event" "${WORK}/${side}.both" "Helm hook ConfigMap kube-system/cilium-old: ${hook_unknown}"
  csa_pin    "${side}: the live object without the annotation stays" "${WORK}/${side}.both" '[warn] bootstrap: cilium: ServiceAccount kube-system/cilium-sa: the live object is not a Helm hook, so lo does not delete it before the apply'
  tls_absent "${side}: no kubectl output" "${WORK}/${side}.both" "HOOK-STD(ERR|OUT)-CANARY"
  tls_pin    "${side}: the read of the API of the hooks" "${WORK}/kubectl.${side}.log" "${hook_kc} get --raw /api/v1$"
  if [[ "$(grep -c -- ' get --raw ' "${WORK}/kubectl.${side}.log")" == 1 ]]; then echo "ok: ${side}: one read of the API"; else
    fail "${side}: the API is read more than once"
  fi
  tls_pin    "${side}: the read of the live copies" "${WORK}/kubectl.${side}.log" "${hook_kc}"' get -f - --ignore-not-found -o go-template=\{\{define "o"\}\}'
  tls_pin    "${side}: the delete of the live copy" "${WORK}/kubectl.${side}.log" "${hook_kc}${hook_delete}"
  tls_pin    "${side}: the wait" "${WORK}/kubectl.${side}.log" "${hook_kc}${hook_wait}"
  hook_order "${side}" "the field managers, the API, the read, the dry runs, the delete, the wait, then the apply of the entry" \
    " --show-managed-fields " " get --raw " " -o go-template=" "${hook_dry_apply}" "${hook_tmp_get}" "${hook_delete}" "${hook_wait}" "${hook_entry_apply}"
  hook_dry_before_delete "${side}"
  if [[ "$(grep -c -- ' --dry-run=server ' "${WORK}/kubectl.${side}.log")" == 2 ]]; then echo "ok: ${side}: one dry run of the other objects and one of the deleted hook"; else
    fail "${side}: not two dry runs"
  fi
  csa_pin    "${side}: a line names the copy before the delete" "${WORK}/${side}.both" "${hook_live_pre}"
  hook_block "${side}" "== apply-dry KUBERC=off"
  tls_pin    "${side}: the dry run of the other objects has the hook that stays" "${WORK}/block.${side}" "^  name: cilium-sa$"
  tls_pin    "${side}: the dry run of the other objects has the Namespace hook" "${WORK}/block.${side}" "^  name: cilium-ns$"
  tls_absent "${side}: the dry run of the other objects has no hook to delete" "${WORK}/block.${side}" "^  name: cilium-pre$"
  tls_absent "${side}: the dry run of the other objects leaves out the hooks that lo leaves out" "${WORK}/block.${side}" "${hook_left_out}"
  hook_block "${side}" "== tmp-get KUBERC=off"
  tls_pin    "${side}: the read of the temporary name has the name" "${WORK}/block.${side}" '^  name: "cili-lodry"$'
  cp "${WORK}/block.${side}" "${WORK}/block.tmp.${side}"
  hook_block "${side}" "== copy-dry KUBERC=off"
  if cmp -s "${WORK}/block.tmp.${side}" "${WORK}/block.${side}"; then echo "ok: ${side}: the dry run of a new copy sends the bytes of the read of the temporary name"; else
    fail "${side}: the dry run of a new copy and the read of the temporary name send other bytes"
  fi
  tls_pin    "${side}: the dry run of a new copy has the temporary name, with the length of the name" "${WORK}/block.${side}" '^  name: "cili-lodry"$'
  tls_pin    "${side}: the dry run of a new copy is in the namespace of the hook" "${WORK}/block.${side}" '^  namespace: kube-system$'
  tls_pin    "${side}: the dry run of a new copy keeps the annotations" "${WORK}/block.${side}" '^    helm\.sh/hook: " Pre-Install ,pre-upgrade"$'
  if [[ "$(grep -c '^kind: ' "${WORK}/block.${side}")" == 1 ]]; then echo "ok: ${side}: the dry run of a new copy has one object"; else
    fail "${side}: the dry run of a new copy is not one object:"; sed 's/^/  /' "${WORK}/block.${side}" | head -5
  fi
  tls_pin    "${side}: the read of the API runs with KUBERC=off" "${WORK}/stdin.${side}.log" "^== api /api/v1 KUBERC=off$"
  hook_block "${side}" "== get KUBERC=off"
  tls_pin    "${side}: the read gets the first hook" "${WORK}/block.${side}" "^  name: cilium-pre$"
  tls_pin    "${side}: the read gets the second hook" "${WORK}/block.${side}" "^  name: cilium-sa$"
  tls_absent "${side}: the read gets only these hooks" "${WORK}/block.${side}" "^  name: cilium(-ns|-old|-test|-pre-delete|-mixed-delete|-mixed-install)?$"
  hook_block_is "${side}" "== delete KUBERC=off" "the delete has the preconditions of the read" \
    '{"kind":"DeleteOptions","apiVersion":"v1","preconditions":{"uid":"u-1","resourceVersion":"5"},"propagationPolicy":"Background"}'$'\n'
  hook_block_is "${side}" "== wait KUBERC=off" "the wait gets the deleted copy only" \
    '{"apiVersion":"v1","kind":"ConfigMap","metadata":{"name":"cilium-pre","namespace":"kube-system"}}'$'\n'
  hook_block "${side}" "== apply"
  tls_pin    "${side}: the apply has the first hook that lo creates again" "${WORK}/block.${side}" "^  name: cilium-pre$"
  tls_pin    "${side}: the apply has the second hook that lo creates again" "${WORK}/block.${side}" "^  name: cilium-sa$"
  tls_pin    "${side}: the apply has the Namespace hook" "${WORK}/block.${side}" "^  name: cilium-ns$"
  tls_absent "${side}: the apply leaves out the hooks that lo leaves out" "${WORK}/block.${side}" "${hook_left_out}"
done
# Two live hook copies: two deletes, then one wait for both. The stdin of
# the wait has one JSON document on each line and no "---" line (kubectl
# fails to parse a JSON stream with one).
PARITY_CSA_APPLY=1 PARITY_HOOK_READ="${WORK}/hook.read.two" PARITY_HOOK_DELETE=1 hook_check - bootstrap --domain dry.dev --only cilium
parity::state_same "${WORK}/stdin.bash.log" "${WORK}/stdin.go.log" "kubectl stdin of the real run with two live hook copies" || failures=$((failures + 1))
for side in bash go; do
  hook_order "${side}" "two deletes, then the wait" "${hook_delete}" " delete --raw /api/v1/namespaces/kube-system/serviceaccounts/cilium-sa -f -$" "${hook_wait}" "${hook_entry_apply}"
  hook_dry_before_delete "${side}"
  if [[ "$(grep -c -- "${hook_tmp_get}" "${WORK}/kubectl.${side}.log")" == 2 && "$(grep -c -- "${hook_dry_apply}" "${WORK}/kubectl.${side}.log")" == 3 ]]; then
    echo "ok: ${side}: a read of the temporary name and a dry run of a new copy for each of the two hooks"
  else
    fail "${side}: not two reads of a temporary name and three dry runs"
  fi
  hook_block_is "${side}" "== wait KUBERC=off" "the wait gets both deleted copies, one on each line" \
    '{"apiVersion":"v1","kind":"ConfigMap","metadata":{"name":"cilium-pre","namespace":"kube-system"}}'$'\n''{"apiVersion":"v1","kind":"ServiceAccount","metadata":{"name":"cilium-sa","namespace":"kube-system"}}'$'\n'
done
# No live copy: no delete, no wait.
PARITY_CSA_APPLY=1 hook_check - bootstrap --domain dry.dev --only cilium
PARITY_CSA_APPLY=1 hook_expect_rc 0 bootstrap --domain dry.dev --only cilium
for side in bash go; do
  tls_absent "${side}: no live copy, no delete" "${WORK}/kubectl.${side}.log" " delete "
  tls_absent "${side}: no live copy, no wait" "${WORK}/kubectl.${side}.log" " wait --for=delete "
  tls_absent "${side}: no live copy, no dry run" "${WORK}/kubectl.${side}.log" " --dry-run=server "
  tls_pin    "${side}: no live copy, the entry is applied" "${WORK}/kubectl.${side}.log" "${hook_entry_apply}"
done
# A delete that finds the copy gone (404) goes on: the wait gets the copy
# too, and the entry is applied.
PARITY_CSA_APPLY=1 PARITY_HOOK_READ="${WORK}/hook.read" PARITY_HOOK_DELETE=1 PARITY_HOOK_DELETE_NOTFOUND=1 hook_check - bootstrap --domain dry.dev --only cilium
parity::state_same "${WORK}/stdin.bash.log" "${WORK}/stdin.go.log" "kubectl stdin of the real run with a delete that finds the copy gone" || failures=$((failures + 1))
PARITY_CSA_APPLY=1 PARITY_HOOK_READ="${WORK}/hook.read" PARITY_HOOK_DELETE=1 PARITY_HOOK_DELETE_NOTFOUND=1 hook_expect_rc 0 bootstrap --domain dry.dev --only cilium
for side in bash go; do
  hook_both "${side}"
  hook_order "${side}" "a 404 at the delete, then the wait and the apply" "${hook_delete}" "${hook_wait}" "${hook_entry_apply}"
  hook_block_is "${side}" "== wait KUBERC=off" "the wait gets the copy that was gone at the delete" \
    '{"apiVersion":"v1","kind":"ConfigMap","metadata":{"name":"cilium-pre","namespace":"kube-system"}}'$'\n'
  csa_pin    "${side}: a 404 at the delete counts the hooks" "${WORK}/${side}.both" "bootstrap: cilium: Helm hooks: 2 re-created, 5 left out"
  tls_absent "${side}: a 404 at the delete is no error" "${WORK}/${side}.both" "\[error\]|HOOK-STD(ERR|OUT)-CANARY"
done
# --skip-client-side-owned: the check of the field managers runs before the
# first delete; lo deletes no copy of a hook that a client-side writer owns,
# and leaves it out of the read of the live copies and of the apply.
PARITY_CSA_APPLY=1 PARITY_CSA_READ="${WORK}/csa.read.hook" PARITY_HOOK_READ="${WORK}/hook.read.sa" PARITY_HOOK_DELETE=1 hook_check - bootstrap --domain dry.dev --only cilium --skip-client-side-owned
parity::state_same "${WORK}/kubectl.bash.log" "${WORK}/kubectl.go.log" "kubectl argv of the real run with a client-side owned hook" || failures=$((failures + 1))
parity::state_same "${WORK}/stdin.bash.log" "${WORK}/stdin.go.log" "kubectl stdin of the real run with a client-side owned hook" || failures=$((failures + 1))
PARITY_CSA_APPLY=1 PARITY_CSA_READ="${WORK}/csa.read.hook" PARITY_HOOK_READ="${WORK}/hook.read.sa" PARITY_HOOK_DELETE=1 hook_expect_rc 0 bootstrap --domain dry.dev --only cilium --skip-client-side-owned
for side in bash go; do
  hook_both "${side}"
  csa_pin    "${side}: the owned hook is left out" "${WORK}/${side}.both" '[warn] bootstrap: cilium: ConfigMap kube-system/cilium-pre: left out of the apply (--skip-client-side-owned): a client-side writer (kubectl-client-side-apply) owns fields'
  csa_pin    "${side}: the owned hook is not counted as re-created" "${WORK}/${side}.both" "bootstrap: cilium: Helm hooks: 1 re-created, 5 left out"
  tls_absent "${side}: no delete of the owned hook" "${WORK}/kubectl.${side}.log" "${hook_delete}"
  tls_pin    "${side}: the delete of the other hook" "${WORK}/kubectl.${side}.log" " delete --raw /api/v1/namespaces/kube-system/serviceaccounts/cilium-sa -f -$"
  hook_order "${side}" "the field managers before the API of the hooks" " --show-managed-fields " " get --raw "
  hook_block "${side}" "== get KUBERC=off"
  tls_absent "${side}: the read of the live copies has no owned hook" "${WORK}/block.${side}" "^  name: cilium-pre$"
  tls_pin    "${side}: the read of the live copies has the other hook" "${WORK}/block.${side}" "^  name: cilium-sa$"
  hook_block "${side}" "== apply"
  tls_absent "${side}: the apply has no owned hook" "${WORK}/block.${side}" "^  name: cilium-pre$"
  tls_pin    "${side}: the apply has the other hook" "${WORK}/block.${side}" "^  name: cilium-sa$"
done
# An apply that fails after the delete: the entry fails, names the copy that
# can be missing (the apply can have created it again) and the path to read,
# and prints no counts.
PARITY_CSA_APPLY=1 PARITY_HOOK_READ="${WORK}/hook.read" PARITY_HOOK_DELETE=1 PARITY_HOOK_APPLY_FAIL=1 hook_check - bootstrap --domain dry.dev --only cilium
PARITY_CSA_APPLY=1 PARITY_HOOK_READ="${WORK}/hook.read" PARITY_HOOK_DELETE=1 PARITY_HOOK_APPLY_FAIL=1 hook_expect_rc 1 bootstrap --domain dry.dev --only cilium
for side in bash go; do
  hook_both "${side}"
  csa_pin    "${side}: an apply that fails names the copy that can be missing" "${WORK}/${side}.both" "${hook_missing_pre}"
  tls_absent "${side}: an apply that fails does not say that the copy is gone" "${WORK}/${side}.both" " are gone and "
  tls_absent "${side}: an apply that fails prints no counts" "${WORK}/${side}.both" " re-created, "
done
# hook_fails <label> <stderr line> <last call regex> <NAME=value...>: a step
# of the hooks that fails fails the entry before its apply (rc 1), with no
# kubectl message and no call after the step (the last call of the argv
# log matches <last call regex>; empty: no check). The NAME=value pairs are
# exported for the case only.
hook_fails() {
  local label="${1}" line="${2}" last="${3}" side kv; shift 3
  for kv in "$@"; do export "${kv?}"; done
  hook_check - bootstrap --domain dry.dev --only cilium
  hook_expect_rc 1 bootstrap --domain dry.dev --only cilium
  for kv in "$@"; do unset "${kv%%=*}"; done
  for side in bash go; do
    hook_both "${side}"
    csa_pin    "${side}: ${label}: the entry fails" "${WORK}/${side}.both" "${line}"
    tls_absent "${side}: ${label}: no kubectl message" "${WORK}/${side}.both" "HOOK-STD(ERR|OUT)-CANARY"
    tls_absent "${side}: ${label}: no apply of the entry" "${WORK}/kubectl.${side}.log" "${hook_entry_apply}"
    if [[ -n "${last}" ]] && ! tail -n 1 "${WORK}/kubectl.${side}.log" | grep -qE -- "${last}"; then
      fail "${side}: ${label}: a call after the step:"; tail -n 3 "${WORK}/kubectl.${side}.log" | sed 's/^/  /'
    else
      echo "ok: ${side}: ${label}: no call after the step"
    fi
  done
}
hook_fails "a read of the API that fails" \
  "[error] bootstrap: cilium: lo cannot read the API /api/v1 (kubectl get --raw exited 1), so it does not apply the entry" \
  " get --raw /api/v1$" PARITY_CSA_APPLY=1 PARITY_HOOK_API_FAIL=1
hook_read_fail="[error] bootstrap: cilium: lo cannot read the live copies of the Helm hooks (kubectl get exited 1), so it does not apply the entry"
hook_fails "a read that fails" "${hook_read_fail}" " -o go-template=" PARITY_CSA_APPLY=1 PARITY_HOOK_READ_FAIL=1
hook_fails "a read that fails for a missing CRD" "${hook_read_fail}" " -o go-template=" PARITY_CSA_APPLY=1 PARITY_HOOK_READ_RACE=1
hook_fails "a webhook error after a part of the read" "${hook_read_fail}" " -o go-template=" \
  PARITY_CSA_APPLY=1 PARITY_HOOK_READ="${WORK}/hook.read" PARITY_HOOK_READ_PARTIAL=1 PARITY_HOOK_DELETE=1
hook_fails "a live copy that lo did not ask for" \
  "[error] bootstrap: cilium: the read gave Namespace cilium-ns, which lo did not ask for, so it does not apply the entry" \
  " -o go-template=" PARITY_CSA_APPLY=1 PARITY_HOOK_READ="${WORK}/hook.read.member" PARITY_HOOK_DELETE=1
hook_fails "a delete that fails" \
  "[error] bootstrap: cilium: lo cannot delete the live copies of the Helm hooks (kubectl delete exited 1), so it does not apply the entry" \
  "${hook_delete}" PARITY_CSA_APPLY=1 PARITY_HOOK_READ="${WORK}/hook.read" PARITY_HOOK_DELETE_FAIL=1
hook_fails "a precondition that fails" \
  "[error] bootstrap: cilium: ConfigMap kube-system/cilium-pre: the live copy changed after the read, so lo does not delete it and does not apply the entry" \
  "${hook_delete}" PARITY_CSA_APPLY=1 PARITY_HOOK_READ="${WORK}/hook.read" PARITY_HOOK_DELETE_CONFLICT=1
hook_fails "a wait that fails" \
  "[error] bootstrap: cilium: lo cannot wait until the live copies of the Helm hooks are gone (kubectl wait exited 1), so it does not apply the entry" \
  "${hook_wait}" PARITY_CSA_APPLY=1 PARITY_HOOK_READ="${WORK}/hook.read" PARITY_HOOK_DELETE=1 PARITY_HOOK_WAIT_FAIL=1
for side in bash go; do
  csa_pin    "${side}: a wait that fails names the copy that is gone" "${WORK}/${side}.both" "${hook_gone_pre}"
  tls_absent "${side}: a wait that fails prints no counts" "${WORK}/${side}.both" " re-created, "
done
hook_fails "a precondition that fails on the second copy" \
  "[error] bootstrap: cilium: ServiceAccount kube-system/cilium-sa: the live copy changed after the read, so lo does not delete it and does not apply the entry" \
  " delete --raw /api/v1/namespaces/kube-system/serviceaccounts/cilium-sa -f -$" \
  PARITY_CSA_APPLY=1 PARITY_HOOK_READ="${WORK}/hook.read.two" PARITY_HOOK_DELETE=1 PARITY_HOOK_DELETE_CONFLICT_SA=1
for side in bash go; do
  csa_pin    "${side}: a precondition that fails on the second copy names the first copy" "${WORK}/${side}.both" "${hook_gone_pre}"
done
# The server dry run before the first delete: a dry run that fails stops
# the entry before any delete, and lo does not show the kubectl message.
hook_fails "a dry run of a new copy that fails" "${hook_dry_new_fail}${hook_no_msg}" "${hook_dry_apply}" \
  PARITY_CSA_APPLY=1 PARITY_HOOK_READ="${WORK}/hook.read" PARITY_HOOK_DELETE=1 PARITY_HOOK_COPY_FAIL=1
for side in bash go; do
  tls_absent "${side}: a dry run that fails sends no delete" "${WORK}/kubectl.${side}.log" " delete "
  tls_absent "${side}: a dry run that fails names no copy to delete" "${WORK}/${side}.both" "lo deletes the live copy|are gone|can be gone"
done
hook_fails "a read of the temporary name that fails" \
  "[error] bootstrap: cilium: Helm hook ConfigMap kube-system/cilium-pre: lo cannot read the temporary name cili-lodry of the dry run (kubectl get exited 1), so ${hook_dry_no}" \
  "${hook_tmp_get}" PARITY_CSA_APPLY=1 PARITY_HOOK_READ="${WORK}/hook.read" PARITY_HOOK_DELETE=1 PARITY_HOOK_TMP_FAIL=1
hook_fails "a live object with the temporary name" \
  "[error] bootstrap: cilium: Helm hook ConfigMap kube-system/cilium-pre: a live object has the temporary name cili-lodry of the dry run, so ${hook_dry_no}" \
  "${hook_tmp_get}" PARITY_CSA_APPLY=1 PARITY_HOOK_READ="${WORK}/hook.read" PARITY_HOOK_DELETE=1 PARITY_HOOK_TMP_OUT=configmap/cili-lodry
hook_fails "a dry run of the other objects that fails when each object alone works" "${hook_dry_alone_ok}" "${hook_dry_apply}" \
  PARITY_CSA_APPLY=1 PARITY_HOOK_READ="${WORK}/hook.read" PARITY_HOOK_DELETE=1 PARITY_HOOK_BATCH_FAIL=1
# LO_SHOW_SENSITIVE_OUTPUT=1 shows the kubectl message of the dry run.
LO_SHOW_SENSITIVE_OUTPUT=1 PARITY_CSA_APPLY=1 PARITY_HOOK_READ="${WORK}/hook.read" PARITY_HOOK_DELETE=1 PARITY_HOOK_COPY_FAIL=1 hook_check - bootstrap --domain dry.dev --only cilium
LO_SHOW_SENSITIVE_OUTPUT=1 PARITY_CSA_APPLY=1 PARITY_HOOK_READ="${WORK}/hook.read" PARITY_HOOK_DELETE=1 PARITY_HOOK_COPY_FAIL=1 hook_expect_rc 1 bootstrap --domain dry.dev --only cilium
for side in bash go; do
  hook_both "${side}"
  csa_pin    "${side}: LO_SHOW_SENSITIVE_OUTPUT=1 shows the message of the dry run" "${WORK}/${side}.both" 'spec.template.spec.restartPolicy: Unsupported value: "Always" HOOK-STDERR-CANARY'
  csa_pin    "${side}: LO_SHOW_SENSITIVE_OUTPUT=1 keeps the line of the dry run" "${WORK}/${side}.both" "${hook_dry_new_fail}"
  tls_absent "${side}: LO_SHOW_SENSITIVE_OUTPUT=1: no delete" "${WORK}/kubectl.${side}.log" " delete "
done
# The verdict of each object of a dry run of the other objects that fails
# (PARITY_HOOKS_EXTRA=dry: the CRD of Thing, the Thing cilium-thing, the
# Service cilium-hook-svc, the TLS Secret cilium-tls; the hook Namespace
# cilium-ns). hook_dry_errs <case> (<kind>/<name> <stderr>)...: the file
# PARITY_HOOK_DRY_ERRS of the case; a warning line with the canary comes
# first in each <stderr> (the verdict skips it).
hook_dry_errs() {
  local f="${WORK}/dry.${1}"; shift
  : > "${f}"
  while (( $# >= 2 )); do printf '%s\t%s%s\n' "${1}" 'Warning: HOOK-STDERR-CANARY\n' "${2}" >> "${f}"; shift 2; done
}
hook_err_crd='error: resource mapping not found for name: "cilium-thing" namespace: "kube-system" from "STDIN": no matches for kind "Thing" in version "example.com/v1"\nensure CRDs are installed first'
hook_err_crd_other='error: resource mapping not found for name: "cilium-thing" namespace: "kube-system" from "STDIN": no matches for kind "Thing" in version "other.example.com/v1"\nensure CRDs are installed first'
hook_err_ns='Error from server (NotFound): namespaces "cilium-ns" not found'
hook_err_ns_other='Error from server (NotFound): namespaces "other-ns" not found'
hook_err_webhook='Error from server (InternalError): Internal error occurred: failed calling webhook "v.example.com": failed to call webhook: Post "https://cilium-hook-svc.kube-system.svc:443/validate?timeout=10s": dial tcp 10.0.0.1:443: connect: connection refused'
hook_err_webhook_other='Error from server (InternalError): Internal error occurred: failed calling webhook "v.example.com": failed to call webhook: Post "https://other-svc.kube-system.svc:443/validate?timeout=10s": no endpoints available for service "other-svc"'
hook_err_term='Error from server (Forbidden): unable to create new content in namespace kube-system because it is being terminated'
hook_err_immutable='The Secret "cilium-tls" is invalid: type: Invalid value: "kubernetes.io/tls": field is immutable'
hook_err_tls='The Secret "cilium-tls" is invalid: \n* type: Invalid value: "kubernetes.io/tls": field is immutable\n* data[tls.crt]: Required value\n* data[tls.key]: Required value'
hook_err_crd_v2='error: resource mapping not found for name: "cilium-thing" namespace: "kube-system" from "STDIN": no matches for kind "Thing" in version "example.com/v2"\nensure CRDs are installed first'
hook_err_sealed="The Secret \"cilium-tls\" is invalid: data: Forbidden: field is immutable when \`immutable\` is set"
hook_err_vap="The secrets \"cilium-tls\" is invalid: : ValidatingAdmissionPolicy 'p' with binding 'b' denied request: field is immutable"
hook_kmsg='HOOK-STD(ERR|OUT)-CANARY|resource mapping|namespaces "|failed calling webhook|being terminated|Invalid value|Required value'
hook_dry_env=(PARITY_HOOKS_EXTRA=dry PARITY_CSA_APPLY=1 "PARITY_HOOK_READ=${WORK}/hook.read" PARITY_HOOK_DELETE=1)
# hook_dry_case <rc> <case> [NAME=value...]: runs the entry with the dry
# extra, the file of <case> and the NAME=value pairs (exported for the
# case only); both sides send the same argv and stdin; the rc of the Go
# side; no kubectl message reaches the output.
hook_dry_case() {
  local want="${1}" name="${2}" kv side; shift 2
  for kv in "${hook_dry_env[@]}" "PARITY_HOOK_DRY_ERRS=${WORK}/dry.${name}" "$@"; do export "${kv?}"; done
  hook_check - bootstrap --domain dry.dev --only cilium
  parity::state_same "${WORK}/kubectl.bash.log" "${WORK}/kubectl.go.log" "kubectl argv of the dry run case ${name} ${*}" || failures=$((failures + 1))
  parity::state_same "${WORK}/stdin.bash.log" "${WORK}/stdin.go.log" "kubectl stdin of the dry run case ${name} ${*}" || failures=$((failures + 1))
  hook_expect_rc "${want}" bootstrap --domain dry.dev --only cilium
  for kv in "${hook_dry_env[@]}" PARITY_HOOK_DRY_ERRS=x "$@"; do unset "${kv%%=*}"; done
  for side in bash go; do
    hook_both "${side}"
    tls_absent "${side}: dry run case ${name} ${*}: no kubectl message" "${WORK}/${side}.both" "${hook_kmsg}"
  done
}
# Each cause excused: a missing kind whose CRD the entry holds, a missing
# namespace that the entry creates, a webhook whose Service the entry
# creates. A [warn] line names each object, and lo goes on.
hook_dry_errs excused Thing/cilium-thing "${hook_err_crd}" ConfigMap/cilium "${hook_err_ns}" Secret/cilium-tls "${hook_err_webhook}"
hook_dry_case 0 excused
for side in bash go; do
  csa_pin    "${side}: a missing kind whose CRD the entry holds is excused" "${WORK}/${side}.both" "[warn] bootstrap: cilium: Thing kube-system/cilium-thing: ${hook_dry_excused}"
  csa_pin    "${side}: a missing namespace that the entry creates is excused" "${WORK}/${side}.both" "[warn] bootstrap: cilium: ConfigMap kube-system/cilium: ${hook_dry_excused}"
  csa_pin    "${side}: a webhook whose Service the entry creates is excused" "${WORK}/${side}.both" "[warn] bootstrap: cilium: Secret kube-system/cilium-tls: ${hook_dry_excused}"
  hook_order "${side}" "excused: the dry runs, the read of the temporary name, the delete, then the apply" "${hook_dry_apply}" "${hook_tmp_get}" "${hook_delete}" "${hook_wait}" "${hook_entry_apply}"
  csa_pin    "${side}: excused: the counts" "${WORK}/${side}.both" "bootstrap: cilium: Helm hooks: 2 re-created, 5 left out"
  hook_blocks "${side}" "== apply-dry KUBERC=off"
  if (( $(grep -c '^kind: ' "${WORK}/block.${side}") > 7 )); then echo "ok: ${side}: excused: a dry run of each object alone"; else
    fail "${side}: excused: no dry run of each object alone"
  fi
done
# Excused, then the apply fails: the copy can be missing.
hook_dry_case 1 excused PARITY_HOOK_APPLY_FAIL=1
for side in bash go; do
  csa_pin    "${side}: excused, then the apply fails: the copy can be missing" "${WORK}/${side}.both" "${hook_missing_pre}"
  tls_absent "${side}: excused, then the apply fails: no counts" "${WORK}/${side}.both" " re-created, "
done
# Each other cause fails the entry before any delete, with a line that
# names the object.
hook_dry_fail() {  # <case> <line> [NAME=value...]: hook_dry_case 1, the line, no delete, no apply
  local name="${1}" line="${2}" side; shift 2
  hook_dry_case 1 "${name}" "$@"
  for side in bash go; do
    csa_pin    "${side}: dry run case ${name} ${*}: the entry fails" "${WORK}/${side}.both" "${line}"
    tls_absent "${side}: dry run case ${name} ${*}: no delete" "${WORK}/kubectl.${side}.log" " delete "
    tls_absent "${side}: dry run case ${name} ${*}: no apply of the entry" "${WORK}/kubectl.${side}.log" "${hook_entry_apply}"
    tls_absent "${side}: dry run case ${name} ${*}: no line of a delete" "${WORK}/${side}.both" "lo deletes the live copy"
  done
}
hook_dry_errs crd Thing/cilium-thing "${hook_err_crd_other}"
hook_dry_fail crd "[error] bootstrap: cilium: Thing kube-system/cilium-thing: the server dry run failed (kubectl apply exited 1), so ${hook_dry_no}${hook_no_msg}"
# A version that the CRD in the entry does not serve.
hook_dry_errs crdv2 Thing/cilium-thing "${hook_err_crd_v2}"
hook_dry_fail crdv2 "[error] bootstrap: cilium: Thing kube-system/cilium-thing: the server dry run failed (kubectl apply exited 1), so ${hook_dry_no}${hook_no_msg}"
# An error in a form that the heal of the apply does not read (a resource
# in lower case, as a ValidatingAdmissionPolicy writes it): failed, also
# with force.
hook_dry_errs vap Secret/cilium-tls "${hook_err_vap}"
hook_dry_fail vap "[error] bootstrap: cilium: Secret kube-system/cilium-tls: the server dry run failed (kubectl apply exited 1), so ${hook_dry_no}${hook_no_msg}" LOK8S_FORCE_RECREATE=1
hook_dry_errs ns ConfigMap/cilium "${hook_err_ns_other}"
hook_dry_fail ns "[error] bootstrap: cilium: ConfigMap kube-system/cilium: the server dry run failed (kubectl apply exited 1), so ${hook_dry_no}${hook_no_msg}"
hook_dry_errs webhook ConfigMap/cilium "${hook_err_ns}" Secret/cilium-tls "${hook_err_webhook_other}"
hook_dry_fail webhook "[error] bootstrap: cilium: Secret kube-system/cilium-tls: the server dry run cannot call the webhook v.example.com, and the entry does not create its Service: wait until the webhook serves, then run the entry again; ${hook_dry_no}${hook_no_msg}"
hook_dry_errs terminating Thing/cilium-thing "${hook_err_term}"
hook_dry_fail terminating "[error] bootstrap: cilium: Thing kube-system/cilium-thing: the object or its namespace is terminating (the server dry run): wait until it is gone, then run the entry again; ${hook_dry_no}${hook_no_msg}"
hook_dry_errs tls Secret/cilium-tls "${hook_err_tls}"
hook_dry_fail tls "[error] bootstrap: cilium: Secret kube-system/cilium-tls: the server dry run failed (kubectl apply exited 1), so ${hook_dry_no}${hook_no_msg}" LOK8S_FORCE_RECREATE=1
# A field that is immutable, with no force: the line holds "field is
# immutable", so the scheduler parks the entry; with no prompt it fails.
hook_dry_errs immutable Secret/cilium-tls "${hook_err_immutable}"
hook_dry_fail immutable "[error] bootstrap: cilium: Secret kube-system/cilium-tls: a field is immutable (the server dry run), so only a recreate can change the object: run again with --force-recreate, or answer yes at the prompt; ${hook_dry_no}${hook_no_msg}"
# With force (LOK8S_FORCE_RECREATE): a dry run of a new copy of the Secret
# too, under its temporary name, after the copy of the hook; then the
# delete and the apply.
hook_dry_case 0 immutable LOK8S_FORCE_RECREATE=1
for side in bash go; do
  csa_pin    "${side}: an immutable field with force: a [warn] line" "${WORK}/${side}.both" "[warn] bootstrap: cilium: Secret kube-system/cilium-tls: ${hook_dry_replace}"
  if [[ "$(grep -c -- "${hook_tmp_get}" "${WORK}/kubectl.${side}.log")" == 2 ]]; then echo "ok: ${side}: an immutable field with force: two reads of a temporary name"; else
    fail "${side}: an immutable field with force: not two reads of a temporary name"
  fi
  hook_blocks "${side}" "== copy-dry KUBERC=off"
  tls_pin    "${side}: an immutable field with force: the dry run of a new copy of the Secret" "${WORK}/block.${side}" '^kind: Secret$'
  tls_pin    "${side}: an immutable field with force: the new copy keeps the type" "${WORK}/block.${side}" '^type: kubernetes\.io/tls$'
  hook_order "${side}" "an immutable field with force: the copy of the hook, the copy of the Secret, the delete" "${hook_tmp_get}" "${hook_delete}" "${hook_entry_apply}"
  csa_pin    "${side}: an immutable field with force: the counts" "${WORK}/${side}.both" "bootstrap: cilium: Helm hooks: 2 re-created, 5 left out"
done
# The scoped heal of the apply runs in both trees. The dry run gives the
# scope (the Secret cilium-tls, whose new copy it checked), then the first
# apply of the entry fails on an immutable field (the stub fails only the
# first apply). An error that names the Secret recreates it
# (replace --force, the same bytes on both sides), and the apply runs
# again. An error that names the ConfigMap cilium, which is not in the
# scope, recreates nothing, and the fixed line says so.
hook_apply_err_tls='Error from server (Invalid): Secret "cilium-tls" is invalid: type: Invalid value: "kubernetes.io/tls": field is immutable'
# shellcheck disable=SC2016 # the backquotes are part of the apiserver's error text, not a substitution
hook_apply_err_cm='Error from server (Invalid): ConfigMap "cilium" is invalid: data: Forbidden: field is immutable when `immutable` is set'
hook_replace=' replace --force -f -$'
hook_unchecked='[warn] kapply: an immutable-field error named an object whose new copy no server dry run checked, so lo does not recreate it'
hook_dry_case 0 immutable LOK8S_FORCE_RECREATE=1 "PARITY_HOOK_APPLY_ERR=${hook_apply_err_tls}"
for side in bash go; do
  csa_pin    "${side}: the scoped heal: the Secret of the scope is recreated" "${WORK}/${side}.both" "[warn]   recreating immutable Secret/cilium-tls"
  hook_order "${side}" "the scoped heal: the apply of the entry, then the replace" "${hook_entry_apply}" "${hook_replace}"
  if [[ "$(grep -c -- "${hook_entry_apply}" "${WORK}/kubectl.${side}.log")" == 2 ]]; then echo "ok: ${side}: the scoped heal: the apply runs again"; else
    fail "${side}: the scoped heal: the apply of the entry did not run two times"
  fi
  hook_blocks "${side}" "== replace KUBERC=off"
  if [[ "$(grep -c '^kind: ' "${WORK}/block.${side}")" == 1 ]] && grep -qx -- '  name: cilium-tls' "${WORK}/block.${side}"; then
    echo "ok: ${side}: the scoped heal: the replace sends the Secret alone"
  else
    fail "${side}: the scoped heal: the replace does not send the Secret alone"; sed 's/^/  /' "${WORK}/block.${side}" | head -10
  fi
  tls_absent "${side}: the scoped heal: no fixed line of an object out of the scope" "${WORK}/${side}.both" 'no server dry run checked'
done
hook_dry_case 0 immutable LOK8S_FORCE_RECREATE=1 "PARITY_HOOK_APPLY_ERR=${hook_apply_err_cm}"
for side in bash go; do
  csa_pin    "${side}: an error out of the scope: the fixed line" "${WORK}/${side}.both" "${hook_unchecked}"
  tls_absent "${side}: an error out of the scope: no replace" "${WORK}/kubectl.${side}.log" "${hook_replace}"
done
hook_dry_fail immutable "[error] bootstrap: cilium: Secret kube-system/cilium-tls: the server dry run of a new copy failed (kubectl apply exited 1), so ${hook_dry_no}${hook_no_msg}" \
  LOK8S_FORCE_RECREATE=1 PARITY_HOOK_COPY_FAIL=Secret/cili-lodry
# The data of a sealed Secret (immutable: true): with no force, the line of
# a field that is immutable; with force, a dry run of a new copy, as for
# another immutable field.
hook_dry_errs sealed Secret/cilium-tls "${hook_err_sealed}"
hook_dry_fail sealed "[error] bootstrap: cilium: Secret kube-system/cilium-tls: a field is immutable (the server dry run), so only a recreate can change the object: run again with --force-recreate, or answer yes at the prompt; ${hook_dry_no}${hook_no_msg}"
hook_dry_case 0 sealed LOK8S_FORCE_RECREATE=1
for side in bash go; do
  csa_pin    "${side}: a sealed Secret with force: a [warn] line" "${WORK}/${side}.both" "[warn] bootstrap: cilium: Secret kube-system/cilium-tls: ${hook_dry_replace}"
  if [[ "$(grep -c -- "${hook_tmp_get}" "${WORK}/kubectl.${side}.log")" == 2 ]]; then echo "ok: ${side}: a sealed Secret with force: two reads of a temporary name"; else
    fail "${side}: a sealed Secret with force: not two reads of a temporary name"
  fi
done
# A name with an anchor, or a name that is an alias: lo cannot change the
# name alone (another value can read it), so both refuse the entry with the
# same line, before any delete.
for hook_extra in anchor alias; do
  hook_fails "a hook name with an ${hook_extra}" \
    "[error] bootstrap: cilium: Helm hook ConfigMap kube-system/cilium-alias: lo cannot build the dry run of a new copy (metadata.name must be one plain string, with no anchor, alias, tag or merge key), so ${hook_dry_no}" \
    "" PARITY_HOOKS_EXTRA="${hook_extra}" PARITY_CSA_APPLY=1 PARITY_HOOK_READ="${WORK}/hook.read.alias" PARITY_HOOK_DELETE=1
  for side in bash go; do
    tls_absent "${side}: a hook name with an ${hook_extra}: no delete" "${WORK}/kubectl.${side}.log" " delete "
  done
done
# An object of the entry with an alias key (the ConfigMap cilium-ak): the
# heal of the apply cannot know which object it is, so both refuse the
# entry with the same line after the read of the live copies, before any
# dry run, delete or replace.
hook_fails "an object with an alias key" \
  "[error] bootstrap: cilium: an object of the entry has a key that is an alias, a map or a list, so lo cannot know which object the heal of the apply recreates; ${hook_dry_no}" \
  " -o go-template=" PARITY_HOOKS_EXTRA=aliaskey PARITY_CSA_APPLY=1 PARITY_HOOK_READ="${WORK}/hook.read" PARITY_HOOK_DELETE=1
for side in bash go; do
  tls_absent "${side}: an object with an alias key: no dry run" "${WORK}/kubectl.${side}.log" " --dry-run=server "
  tls_absent "${side}: an object with an alias key: no delete" "${WORK}/kubectl.${side}.log" " delete "
  tls_absent "${side}: an object with an alias key: no replace" "${WORK}/kubectl.${side}.log" " replace "
done
# The bytes of a new copy: the YAML of the render with the temporary name,
# an octal mode and a YAML 1.1 bool with their text (through JSON, 0755
# would be 493 and yes would be true).
PARITY_HOOKS_EXTRA=bytes PARITY_CSA_APPLY=1 PARITY_HOOK_READ="${WORK}/hook.read.bytes" PARITY_HOOK_DELETE=1 hook_check - bootstrap --domain dry.dev --only cilium
parity::state_same "${WORK}/kubectl.bash.log" "${WORK}/kubectl.go.log" "kubectl argv of the real run with a hook Job" || failures=$((failures + 1))
parity::state_same "${WORK}/stdin.bash.log" "${WORK}/stdin.go.log" "kubectl stdin of the real run with a hook Job" || failures=$((failures + 1))
PARITY_HOOKS_EXTRA=bytes PARITY_CSA_APPLY=1 PARITY_HOOK_READ="${WORK}/hook.read.bytes" PARITY_HOOK_DELETE=1 hook_expect_rc 0 bootstrap --domain dry.dev --only cilium
for side in bash go; do
  hook_block "${side}" "== copy-dry KUBERC=off"
  tls_pin    "${side}: the new copy of the Job has the temporary name" "${WORK}/block.${side}" '^  name: "cilium-lodry"$'
  tls_pin    "${side}: the new copy keeps the octal mode" "${WORK}/block.${side}" '^ +defaultMode: 0755$'
  tls_pin    "${side}: the new copy keeps the YAML 1.1 bool" "${WORK}/block.${side}" '^ +value: yes$'
  tls_pin    "${side}: the delete of the Job" "${WORK}/kubectl.${side}.log" "${hook_kc} delete --raw /apis/batch/v1/namespaces/kube-system/jobs/cilium-bytes -f -$"
done
# --skip-client-side-owned: the delete of a copy needs the uid and the
# resourceVersion of the read of the field managers. A copy that changed
# after that read, and a copy that the read did not give, stop the entry
# before the dry run.
for hook_a3 in "race|the live copy changed after the check of the field managers" "none|the check of the field managers did not read the live copy"; do
  PARITY_CSA_APPLY=1 PARITY_CSA_READ="${WORK}/csa.read.${hook_a3%%|*}" PARITY_HOOK_READ="${WORK}/hook.read" PARITY_HOOK_DELETE=1 hook_check - bootstrap --domain dry.dev --only cilium --skip-client-side-owned
  parity::state_same "${WORK}/kubectl.bash.log" "${WORK}/kubectl.go.log" "kubectl argv of the check of the field managers: ${hook_a3%%|*}" || failures=$((failures + 1))
  PARITY_CSA_APPLY=1 PARITY_CSA_READ="${WORK}/csa.read.${hook_a3%%|*}" PARITY_HOOK_READ="${WORK}/hook.read" PARITY_HOOK_DELETE=1 hook_expect_rc 1 bootstrap --domain dry.dev --only cilium --skip-client-side-owned
  for side in bash go; do
    hook_both "${side}"
    csa_pin    "${side}: ${hook_a3%%|*}: the entry fails" "${WORK}/${side}.both" "[error] bootstrap: cilium: ConfigMap kube-system/cilium-pre: ${hook_a3#*|}, so lo does not delete it and does not apply the entry"
    tls_absent "${side}: ${hook_a3%%|*}: no dry run, no delete, no apply" "${WORK}/kubectl.${side}.log" " --dry-run=server | delete |${hook_entry_apply}"
  done
done
# A delete whose answer is lost (the server can have deleted the copy):
# the entry fails and names the copy as one that can be gone.
hook_fails "a delete whose answer is lost" \
  "[error] bootstrap: cilium: lo cannot delete the live copies of the Helm hooks (kubectl delete exited 1), so it does not apply the entry" \
  "${hook_delete}" PARITY_CSA_APPLY=1 PARITY_HOOK_READ="${WORK}/hook.read" PARITY_HOOK_DELETE_LOST=1
for side in bash go; do
  csa_pin    "${side}: a delete whose answer is lost names the copy that can be gone" "${WORK}/${side}.both" "${hook_maybe_pre}"
  csa_pin    "${side}: a delete whose answer is lost: the line before the delete" "${WORK}/${side}.both" "${hook_live_pre}"
  tls_absent "${side}: a delete whose answer is lost: no line of a copy that is gone" "${WORK}/${side}.both" " are gone and "
done
# The plan refuses the entry before any call of the hooks.
for hook_extra in "list|the manifest holds a List and a Helm hook, so lo does not apply the entry" \
  "dup|the manifest holds ConfigMap kube-system/cilium-pre two times, so lo does not apply the entry" \
  "nonascii|Helm hook ConfigMap kube-system/cilium-nbsp: the value of helm.sh/hook holds a character that is not ASCII, so lo does not apply the entry" \
  "crbdup|the manifest holds ClusterRoleBinding cilium-crb two times, so lo does not apply the entry"; do
  hook_fails "the plan refuses ${hook_extra%%|*}" "[error] bootstrap: cilium: ${hook_extra#*|}" "" \
    PARITY_CSA_APPLY=1 PARITY_HOOK_READ="${WORK}/hook.read" PARITY_HOOK_DELETE=1 PARITY_HOOKS_EXTRA="${hook_extra%%|*}"
  for side in bash go; do
    tls_absent "${side}: the plan refuses ${hook_extra%%|*}: no call of the hooks" "${WORK}/kubectl.${side}.log" " get --raw | -o go-template=| delete | wait --for=delete "
  done
done
# A ClusterRoleBinding with a namespace in the render: kubectl drops the
# namespace. Two of them with one name in two namespaces are one object: the
# plan refuses them under --skip-client-side-owned too, before any call. A
# hook ClusterRoleBinding with a namespace: its delete has no namespace in
# its path. Under --skip-client-side-owned, the field managers of its live
# copy (no namespace) match it: lo leaves it out and does not delete it.
PARITY_HOOKS_EXTRA=crbdup PARITY_CSA_APPLY=1 PARITY_CSA_READ="${WORK}/csa.read.crb" PARITY_HOOK_READ="${WORK}/hook.read.crb" PARITY_HOOK_DELETE=1 hook_check - bootstrap --domain dry.dev --only cilium --skip-client-side-owned
PARITY_HOOKS_EXTRA=crbdup PARITY_CSA_APPLY=1 PARITY_CSA_READ="${WORK}/csa.read.crb" PARITY_HOOK_READ="${WORK}/hook.read.crb" PARITY_HOOK_DELETE=1 hook_expect_rc 1 bootstrap --domain dry.dev --only cilium --skip-client-side-owned
for side in bash go; do
  hook_both "${side}"
  csa_pin    "${side}: the plan refuses two ClusterRoleBindings with one name under --skip-client-side-owned" "${WORK}/${side}.both" "[error] bootstrap: cilium: the manifest holds ClusterRoleBinding cilium-crb two times, so lo does not apply the entry"
  tls_absent "${side}: two ClusterRoleBindings with one name: no call of the hooks" "${WORK}/kubectl.${side}.log" " get --raw | -o go-template=| --dry-run=server | delete | wait --for=delete "
done
PARITY_HOOKS_EXTRA=crb PARITY_CSA_APPLY=1 PARITY_HOOK_READ="${WORK}/hook.read.crb" PARITY_HOOK_DELETE=1 hook_check - bootstrap --domain dry.dev --only cilium
parity::state_same "${WORK}/kubectl.bash.log" "${WORK}/kubectl.go.log" "kubectl argv of the real run with a hook ClusterRoleBinding" || failures=$((failures + 1))
parity::state_same "${WORK}/stdin.bash.log" "${WORK}/stdin.go.log" "kubectl stdin of the real run with a hook ClusterRoleBinding" || failures=$((failures + 1))
PARITY_HOOKS_EXTRA=crb PARITY_CSA_APPLY=1 PARITY_HOOK_READ="${WORK}/hook.read.crb" PARITY_HOOK_DELETE=1 hook_expect_rc 0 bootstrap --domain dry.dev --only cilium
for side in bash go; do
  hook_both "${side}"
  tls_pin    "${side}: the read of the API of a ClusterRoleBinding" "${WORK}/kubectl.${side}.log" "${hook_kc} get --raw /apis/rbac\.authorization\.k8s\.io/v1$"
  tls_pin    "${side}: the delete of a ClusterRoleBinding has no namespace" "${WORK}/kubectl.${side}.log" "${hook_kc} delete --raw /apis/rbac\.authorization\.k8s\.io/v1/clusterrolebindings/cilium-crb -f -$"
  hook_dry_before_delete "${side}"
  csa_pin    "${side}: a line names the ClusterRoleBinding before the delete" "${WORK}/${side}.both" "bootstrap: cilium: Helm hook ClusterRoleBinding cilium-crb: lo deletes the live copy, so that the apply creates it again (when the run stops before the apply, run the entry again)"
  csa_pin    "${side}: the counts with a hook ClusterRoleBinding" "${WORK}/${side}.both" "bootstrap: cilium: Helm hooks: 3 re-created, 5 left out"
  hook_blocks "${side}" "== copy-dry KUBERC=off"
  tls_pin    "${side}: the dry run of a new ClusterRoleBinding has the temporary name" "${WORK}/block.${side}" '^  name: "cili-lodry"$'
  tls_pin    "${side}: the dry run of a new ClusterRoleBinding keeps its kind" "${WORK}/block.${side}" '^kind: ClusterRoleBinding$'
done
PARITY_HOOKS_EXTRA=crb PARITY_CSA_APPLY=1 PARITY_CSA_READ="${WORK}/csa.read.crb" PARITY_HOOK_READ="${WORK}/hook.read" PARITY_HOOK_DELETE=1 hook_check - bootstrap --domain dry.dev --only cilium --skip-client-side-owned
parity::state_same "${WORK}/kubectl.bash.log" "${WORK}/kubectl.go.log" "kubectl argv of the real run with a client-side owned hook ClusterRoleBinding" || failures=$((failures + 1))
parity::state_same "${WORK}/stdin.bash.log" "${WORK}/stdin.go.log" "kubectl stdin of the real run with a client-side owned hook ClusterRoleBinding" || failures=$((failures + 1))
PARITY_HOOKS_EXTRA=crb PARITY_CSA_APPLY=1 PARITY_CSA_READ="${WORK}/csa.read.crb" PARITY_HOOK_READ="${WORK}/hook.read" PARITY_HOOK_DELETE=1 hook_expect_rc 0 bootstrap --domain dry.dev --only cilium --skip-client-side-owned
for side in bash go; do
  hook_both "${side}"
  csa_pin    "${side}: the owned ClusterRoleBinding with a namespace in the render is left out" "${WORK}/${side}.both" '[warn] bootstrap: cilium: ClusterRoleBinding cilium-crb: left out of the apply (--skip-client-side-owned): a client-side writer (kubectl-client-side-apply) owns fields'
  csa_pin    "${side}: the owned ClusterRoleBinding is not counted as re-created" "${WORK}/${side}.both" "bootstrap: cilium: Helm hooks: 2 re-created, 5 left out"
  tls_absent "${side}: no read of the API and no delete of the owned ClusterRoleBinding" "${WORK}/kubectl.${side}.log" "rbac\.authorization\.k8s\.io"
  hook_block "${side}" "== get KUBERC=off"
  tls_absent "${side}: the read of the live copies has no owned ClusterRoleBinding" "${WORK}/block.${side}" "^  name: cilium-crb$"
  hook_block "${side}" "== apply"
  tls_absent "${side}: the apply has no owned ClusterRoleBinding" "${WORK}/block.${side}" "^  name: cilium-crb$"
done
unset PARITY_HOOKS PARITY_STDIN_LOG

# ── The in-place dry run ─────────────────────────────────────────────────────
# A dry run renders IN PLACE, exactly as a real run does. The project now
# carries what the old whole-project copy could not survive — a dangling
# symlink, a directory nobody may read, an 8 GiB sparse file in an ignored
# cache directory: the dry run never walks the project, never writes into it
# (no .registries.json either), and still exports the registry values a real
# run reads back from that file. The stub kustomize logs what the render saw
# (the boundary's temp path normalized to BOUNDARY). The stub Secret plugin
# logs what the plugin check saw: the plugin of the boundary's plugin home,
# run in an empty directory of the boundary (PROBE) with an empty stdin, the
# dry-run render's environment, PATH_SECRETS in that directory, the
# store-free switch on and the keys-only setting off. Not the caller's
# directory, store or settings.
ln -s /nonexistent/lok8s-parity-target "${PROJ}/dangling"
mkdir -p "${PROJ}/locked" "${PROJ}/.cache"
echo x > "${PROJ}/locked/secret"
chmod 000 "${PROJ}/locked"
truncate -s 8G "${PROJ}/.cache/core"
export PARITY_RENDER_LOG="${WORK}/render.log" PARITY_PROBE_LOG="${WORK}/probe.log"
tree_snapshot() {  # the project tree without the files every run rewrites
  find "${PROJ}" -path "${PROJ}/locked" -prune -o ! -name lok8s.yaml -printf '%P %y %s %T@\n' 2>/dev/null | sort
}
r3_pre() { dry_pre; rm -f "${PARITY_RENDER_LOG}" "${PARITY_PROBE_LOG}"; tree_snapshot > "${WORK}/tree.before"; }
r3_post() {  # <impl>
  dry_post "${1}"
  tree_snapshot > "${WORK}/tree.after"
  if diff -q "${WORK}/tree.before" "${WORK}/tree.after" >/dev/null; then : > "${WORK}/tree.${1}.diff"; else diff "${WORK}/tree.before" "${WORK}/tree.after" > "${WORK}/tree.${1}.diff"; fi
  if [[ -e "${PROJ}/clusters/dry.dev/.registries.json" ]]; then echo present > "${WORK}/registries.${1}"; else echo absent > "${WORK}/registries.${1}"; fi
  sed -E 's#lok8s-dryrun-[A-Za-z0-9]+#BOUNDARY#g; s#lok8s-(addon|chart)-[A-Za-z0-9]+#COPY#g' "${PARITY_RENDER_LOG}" > "${WORK}/render.${1}.log" 2>/dev/null || : > "${WORK}/render.${1}.log"
  sed -E 's#lok8s-dryrun-[A-Za-z0-9]+#BOUNDARY#g; s#/probe-[A-Za-z0-9]+#/PROBE#g' "${PARITY_PROBE_LOG}" > "${WORK}/probe.${1}.log" 2>/dev/null || : > "${WORK}/probe.${1}.log"
}
PARITY_PRE_EACH=r3_pre PARITY_POST_EACH=r3_post check - bootstrap --domain dry.dev --dry-run --only cilium
parity::state_same "${WORK}/render.bash.log" "${WORK}/render.go.log" "what the dry run's render saw" || failures=$((failures + 1))
parity::state_same "${WORK}/probe.bash.log" "${WORK}/probe.go.log" "what the dry run's plugin check saw" || failures=$((failures + 1))
for side in bash go; do
  if [[ ! -s "${WORK}/tree.${side}.diff" ]]; then echo "ok: ${side}: the dry run changed nothing in the project tree"; else fail "${side}: the dry run changed the project tree: $(head -5 "${WORK}/tree.${side}.diff")"; fi
  if [[ "$(cat "${WORK}/registries.${side}")" == absent ]]; then echo "ok: ${side}: no .registries.json written"; else fail "${side}: the dry run wrote .registries.json"; fi
  tls_pin    "${side}: the registry value a real run reads back"  "${WORK}/render.${side}.log" "^BUILD_HOST=lok8s\.local DRYRUN=1 "
  tls_pin    "${side}: the boundary's plugin home and stubs"      "${WORK}/render.${side}.log" " HOME=[^ ]*/BOUNDARY/plugins PATH0=[^ ]*/BOUNDARY/bin "
  tls_pin    "${side}: a dry run renders with --enable-alpha-plugins" "${WORK}/render.${side}.log" " ARGS=build --enable-alpha-plugins /[^ ]*BOUNDARY/tmp/COPY/addon$"
  tls_absent "${side}: no --enable-exec in a dry run (absent)"    "${WORK}/render.${side}.log" "--enable-exec"
  tls_pin    "${side}: the boundary's helm plugins, TMPDIR and run store" "${WORK}/render.${side}.log" " HELMP=[^ ]*/BOUNDARY/helm-plugins TMP=[^ ]*/BOUNDARY/tmp STORE=[^ ]*/BOUNDARY/store "
  tls_pin    "${side}: the plugin check runs once, as the render runs the plugin, in an empty probe directory" "${WORK}/probe.${side}.log" \
    "^SELF=[^ ]*/BOUNDARY/plugins/secrets\.lok8s\.dev/v1/secret/Secret PWD=[^ ]*/BOUNDARY/PROBE ENTRIES=0 STDIN=0 PATH_SECRETS=[^ ]*/BOUNDARY/PROBE/store DISABLE=1 KEYS_ONLY=0 DRYRUN=1 HOME=[^ ]*/BOUNDARY/plugins PATH0=[^ ]*/BOUNDARY/bin TMP=[^ ]*/BOUNDARY/tmp STORE=[^ ]*/BOUNDARY/store REPORT=[^ ]*/BOUNDARY/report HELMP=[^ ]*/BOUNDARY/helm-plugins$"
  if [[ "$(grep -c . "${WORK}/probe.${side}.log")" == 1 ]]; then echo "ok: ${side}: one plugin check per dry run"; else fail "${side}: $(grep -c . "${WORK}/probe.${side}.log") plugin checks in one dry run, want 1"; fi
done
dry_expect_rc 0 bootstrap --domain dry.dev --dry-run --only cilium
unset PARITY_RENDER_LOG PARITY_PROBE_LOG

# An entry's env: may not set lo's own variables — checked before anything
# of it is exported: an entry error (dry run rc 2, real run rc 1), and the
# render never runs. The earlier escapes are the names below.
mkdir -p "${PROJ}/clusters/envx.dev/targets/app"
printf 'resources: []\n' > "${PROJ}/clusters/envx.dev/targets/app/kustomization.yaml"
: > "${PROJ}/.kubeconfig/envxc.yaml"
for reserved in LOK8S_BOOTSTRAP_DRYRUN BOOTSTRAP_PROTECTED_ENV_NAMES bootstrap_render_dir HELM_PLUGINS; do
  cat > "${PROJ}/clusters/envx.dev/cluster.lok8s.yaml" <<YAML
kind: Lo
metadata:
  name: envxc
spec:
  runtime: kind
  network:
    name: envxnet
    cidr: 10.99.13.0/24
  registries:
    tls: false
  bootstrap:
    - ./targets/app:
        env:
          LOK8S_USER_OK: fine
          ${reserved}: "0"
YAML
  dry_check - bootstrap --domain envx.dev --dry-run
  dry_expect_rc 2 bootstrap --domain envx.dev --dry-run
  for side in bash go; do
    tls_pin "${side}: ${reserved} in an entry env is an entry error" "${WORK}/${side}.err" "bootstrap: app: env: may not set ${reserved} \(reserved for lo\)"
    tls_absent "${side}: the render never ran for ${reserved}" "${WORK}/kubectl.${side}.log" " diff "
  done
  dry_check - bootstrap --domain envx.dev
  dry_expect_rc 1 bootstrap --domain envx.dev
done

# The exit contract at both command boundaries: 1 only for a diff that found
# a change, 2 for every other failure of a dry run (a missing spec, an
# unknown --only name, a flag combination, a parse error), the real run's
# codes unchanged.
dry_check - bootstrap --domain missing.dev --dry-run
dry_expect_rc 2 bootstrap --domain missing.dev --dry-run
dry_expect_rc 1 bootstrap --domain missing.dev
dry_check - bootstrap --domain dry.dev --dry-run --only nope
dry_expect_rc 2 bootstrap --domain dry.dev --dry-run --only nope
dry_expect_rc 2 provision --domain dry.dev --bootstrap --dry-run --only nope
dry_expect_rc 2 provision --domain dry.dev --dry-run
dry_check - bootstrap --domain dry.dev --dry-run --bogus
dry_expect_rc 2 bootstrap --domain dry.dev --dry-run --bogus
dry_expect_rc 2 provision --domain dry.dev --bootstrap --dry-run --bogus
# The flag errors of a dry run are rc 2 too —
# --only given but blank, --with-restore without --only — at both command
# boundaries; --ignore-nondeterministic needs --bootstrap and --dry-run (a
# real run's flag error stays rc 1).
dry_check - bootstrap --domain dry.dev --dry-run --only=
dry_expect_rc 2 bootstrap --domain dry.dev --dry-run --only=
dry_check - provision --domain dry.dev --bootstrap --dry-run --only=
dry_expect_rc 2 provision --domain dry.dev --bootstrap --dry-run --only=
dry_check - bootstrap --domain dry.dev --dry-run --with-restore
dry_expect_rc 2 bootstrap --domain dry.dev --dry-run --with-restore
dry_check - provision --domain dry.dev --bootstrap --dry-run --with-restore
dry_expect_rc 2 provision --domain dry.dev --bootstrap --dry-run --with-restore
dry_check - bootstrap --domain dry.dev --ignore-nondeterministic
dry_expect_rc 1 bootstrap --domain dry.dev --ignore-nondeterministic

# A relative plugin home: the boundary's links to its plugins would not
# resolve, so both sides refuse the dry run before the plugin check, with
# one message.
KUSTOMIZE_PLUGIN_HOME=.kustomize dry_check - bootstrap --domain dry.dev --dry-run --only cilium
KUSTOMIZE_PLUGIN_HOME=.kustomize dry_expect_rc 2 bootstrap --domain dry.dev --dry-run --only cilium
for side in bash go; do
  tls_pin "${side}: a relative plugin home is refused" "${WORK}/${side}.err" "bootstrap dry-run: the kustomize plugin home \.kustomize is a relative path, so the dry run's links to its plugins would not resolve — set KUSTOMIZE_PLUGIN_HOME to an absolute path$"
done
dry_check - provision --domain dry.dev --dry-run --ignore-nondeterministic
dry_expect_rc 2 provision --domain dry.dev --dry-run --ignore-nondeterministic

# Every entry renders twice; an object whose content
# differs between the two renders is listed as regenerated on every apply.
# The verdict stays honest (the stub's diff sees the Secret: rc 1);
# --ignore-nondeterministic judges the entry without it (rc 0) and still
# lists it.
export PARITY_ND_COUNTER="${WORK}/nd.count"
dry_check - bootstrap --domain dry.dev --dry-run --only cilium
dry_expect_rc 1 bootstrap --domain dry.dev --dry-run --only cilium
for side in bash go; do
  tls_pin "${side}: the entry differs, its regenerated object counted" "${WORK}/${side}.out" "^bootstrap dry-run: cilium: differs changed=1 new=2 \(non-deterministic: 1\)$"
  tls_pin "${side}: the regenerated object is listed" "${WORK}/${side}.out" "^bootstrap dry-run: cilium: non-deterministic \(regenerated on every apply\): v1 Secret kube-system/cilium-ca$"
  tls_pin "${side}: the summary counts it" "${WORK}/${side}.out" " errors=0 nondeterministic=1$"
done
dry_check - bootstrap --domain dry.dev --dry-run --only cilium --ignore-nondeterministic
dry_expect_rc 0 bootstrap --domain dry.dev --dry-run --only cilium --ignore-nondeterministic
dry_expect_rc 0 provision --domain dry.dev --bootstrap --dry-run --only cilium --ignore-nondeterministic
for side in bash go; do
  tls_pin "${side}: --ignore-nondeterministic: unchanged, still listed" "${WORK}/${side}.out" "^bootstrap dry-run: cilium: unchanged \(non-deterministic: 1\)$"
done
unset PARITY_ND_COUNTER

# A dry run killed by SIGTERM in the middle of a render leaves no temp file
# behind (the bash twin removes its boundary from a chained EXIT trap, the
# Go binary from the cancelled context's defers).
export PARITY_SLOW_MARK="${WORK}/slow.started"
for side in bash go; do
  sig_tmp="${WORK}/sigterm-tmp.${side}"
  rm -rf "${sig_tmp}" "${PARITY_SLOW_MARK}"; mkdir -p "${sig_tmp}"
  parity::select "${PROJ}" "${side}"
  ( cd "${PROJ}" && TMPDIR="${sig_tmp}" exec "${LO_BIN}" bootstrap --domain dry.dev --dry-run --only cilium </dev/null >/dev/null 2>&1 ) &
  sig_pid=$!
  for (( i = 0; i < 100; i++ )); do [[ -e "${PARITY_SLOW_MARK}" ]] && break; sleep 0.1; done
  if [[ -e "${PARITY_SLOW_MARK}" ]]; then echo "ok: ${side}: the dry run reached the render"; else fail "${side}: the dry run never reached the render"; fi
  kill -TERM "${sig_pid}" 2>/dev/null || true
  wait "${sig_pid}" 2>/dev/null || true
  sleep 3   # the stub render's own sleep ends; an orphan must not write either
  if [[ -z "$(ls -A "${sig_tmp}")" ]]; then echo "ok: ${side}: SIGTERM mid-render left no temp file"; else fail "${side}: SIGTERM left $(ls -A "${sig_tmp}")"; fi
done
unset PARITY_SLOW_MARK sig_tmp sig_pid

# Ctrl-C in the dry run's check of the Secret plugin: both sides name the
# interrupt, not a plugin without the dry run, end with 130, stop the
# plugin and leave no temp file. The INT goes to the process group of the
# run, as a terminal sends it (set -m: the run is a group of its own).
export PARITY_CAPS_SLOW_MARK="${WORK}/caps.started"
# caps_plugin_stopped <side> <what>: lo stopped the slow Secret plugin (its
# pid is in the mark): when lo has ended, the plugin no longer runs (after
# at most 1.5 s), and it did not run to its end (5 s).
caps_plugin_stopped() {
  local pid i
  pid=$(cat "${PARITY_CAPS_SLOW_MARK}" 2>/dev/null)
  if [[ ! "${pid}" =~ ^[0-9]+$ ]]; then fail "${1}: ${2} in the check: the mark holds no pid of the Secret plugin"; return; fi
  for (( i = 0; i < 15; i++ )); do kill -0 "${pid}" 2>/dev/null || break; sleep 0.1; done
  if kill -0 "${pid}" 2>/dev/null; then
    fail "${1}: ${2} in the check left the Secret plugin running"
  elif [[ -e "${PARITY_CAPS_SLOW_MARK}.ended" ]]; then
    fail "${1}: ${2} in the check let the Secret plugin run to its end"
  else
    echo "ok: ${1}: ${2} in the check stopped the Secret plugin"
  fi
}
for side in bash go; do
  caps_tmp="${WORK}/caps-tmp.${side}"
  rm -rf "${caps_tmp}" "${PARITY_CAPS_SLOW_MARK}" "${PARITY_CAPS_SLOW_MARK}.ended"; mkdir -p "${caps_tmp}"
  parity::select "${PROJ}" "${side}"
  set -m
  ( cd "${PROJ}" && TMPDIR="${caps_tmp}" exec "${LO_BIN}" bootstrap --domain dry.dev --dry-run --only cilium </dev/null >"${WORK}/caps-int.${side}.out" 2>"${WORK}/caps-int.${side}.err" ) &
  caps_pid=$!
  set +m
  for (( i = 0; i < 100; i++ )); do [[ -e "${PARITY_CAPS_SLOW_MARK}" ]] && break; sleep 0.1; done
  if [[ -e "${PARITY_CAPS_SLOW_MARK}" ]]; then echo "ok: ${side}: the dry run reached the check of the Secret plugin"; else fail "${side}: the dry run never reached the check of the Secret plugin"; fi
  kill -INT -- "-${caps_pid}" 2>/dev/null || true
  caps_rc=0
  wait "${caps_pid}" 2>/dev/null || caps_rc=$?
  if (( caps_rc == 130 )); then echo "ok: ${side}: Ctrl-C in the check exits 130"; else fail "${side}: Ctrl-C in the check exited ${caps_rc}, want 130"; fi
  tls_pin "${side}: Ctrl-C in the check names the interrupt" "${WORK}/caps-int.${side}.err" "bootstrap dry-run: the check of the Secret plugin \.kustomize/secrets\.lok8s\.dev/v1/secret/Secret was interrupted \(SIGINT\)$"
  if grep -qF "does not support a dry run" "${WORK}/caps-int.${side}.err"; then fail "${side}: Ctrl-C in the check blames the plugin"; else echo "ok: ${side}: Ctrl-C in the check does not blame the plugin"; fi
  if [[ -z "$(ls -A "${caps_tmp}")" ]]; then echo "ok: ${side}: Ctrl-C in the check left no temp file"; else fail "${side}: Ctrl-C in the check left $(ls -A "${caps_tmp}")"; fi
  caps_plugin_stopped "${side}" "Ctrl-C"
done
parity::state_same "${WORK}/caps-int.bash.out" "${WORK}/caps-int.go.out" "stdout of Ctrl-C in the check of lo bootstrap --dry-run" || failures=$((failures + 1))
parity::state_same "${WORK}/caps-int.bash.err" "${WORK}/caps-int.go.err" "stderr of Ctrl-C in the check of lo bootstrap --dry-run" || failures=$((failures + 1))

# A TERM to lo itself (kill <pid of lo>, not its process group) in the dry
# run's check of the Secret plugin: both sides name the interrupt, not a
# plugin without the dry run, end with 143, stop the plugin and leave no
# temp file. Only lo gets the signal, so lo stops the check itself (bash:
# lo's shell sends TERM to the check's subshell; Go: the cancelled
# context).
for side in bash go; do
  caps_tmp="${WORK}/caps-term-tmp.${side}"
  rm -rf "${caps_tmp}" "${PARITY_CAPS_SLOW_MARK}" "${PARITY_CAPS_SLOW_MARK}.ended"; mkdir -p "${caps_tmp}"
  parity::select "${PROJ}" "${side}"
  ( cd "${PROJ}" && TMPDIR="${caps_tmp}" exec "${LO_BIN}" bootstrap --domain dry.dev --dry-run --only cilium </dev/null >"${WORK}/caps-term.${side}.out" 2>"${WORK}/caps-term.${side}.err" ) &
  caps_pid=$!
  for (( i = 0; i < 100; i++ )); do [[ -e "${PARITY_CAPS_SLOW_MARK}" ]] && break; sleep 0.1; done
  if [[ -e "${PARITY_CAPS_SLOW_MARK}" ]]; then echo "ok: ${side}: the dry run reached the check of the Secret plugin (TERM)"; else fail "${side}: the dry run never reached the check of the Secret plugin (TERM)"; fi
  kill -TERM "${caps_pid}" 2>/dev/null || true
  caps_rc=0
  wait "${caps_pid}" 2>/dev/null || caps_rc=$?
  if (( caps_rc == 143 )); then echo "ok: ${side}: TERM to lo in the check exits 143"; else fail "${side}: TERM to lo in the check exited ${caps_rc}, want 143"; fi
  tls_pin "${side}: TERM to lo in the check names the interrupt" "${WORK}/caps-term.${side}.err" "bootstrap dry-run: the check of the Secret plugin \.kustomize/secrets\.lok8s\.dev/v1/secret/Secret was interrupted \(SIGTERM\)$"
  if grep -qF "does not support a dry run" "${WORK}/caps-term.${side}.err"; then fail "${side}: TERM to lo in the check blames the plugin"; else echo "ok: ${side}: TERM to lo in the check does not blame the plugin"; fi
  if [[ -z "$(ls -A "${caps_tmp}")" ]]; then echo "ok: ${side}: TERM to lo in the check left no temp file"; else fail "${side}: TERM to lo in the check left $(ls -A "${caps_tmp}")"; fi
  caps_plugin_stopped "${side}" "TERM to lo"
done
parity::state_same "${WORK}/caps-term.bash.out" "${WORK}/caps-term.go.out" "stdout of TERM to lo in the check of lo bootstrap --dry-run" || failures=$((failures + 1))
parity::state_same "${WORK}/caps-term.bash.err" "${WORK}/caps-term.go.err" "stderr of TERM to lo in the check of lo bootstrap --dry-run" || failures=$((failures + 1))
unset PARITY_CAPS_SLOW_MARK caps_tmp caps_pid caps_rc
unset -f caps_plugin_stopped
chmod 755 "${PROJ}/locked"
rm -rf "${PROJ}/locked" "${PROJ}/dangling" "${PROJ}/.cache/core"
unset PARITY_KUBECTL_LOG
parity::stub_kubectl_fail "${PROJ}"

# ── lo provision — the KubeOne manifest (spec.auditLog, spec.oidc, flags) ────
# A mock provider whose provision succeeds (and says so on stderr) and whose
# output holds no inventory: the driver checks spec.auditLog and
# spec.controlPlane.apiServer.flags, provisions, renders kubeone.yaml
# (generate_config: the core template, then the spec.oidc, spec.auditLog and
# apiserver flags merges), then stops at the inventory step ("ssh private
# key not found"), before kubeone apply. The streams are diffed, and so is the
# rendered manifest. The Go merge writes with yaml.v3 and the bash with yq
# (kubeone::_yq_edit), so the CONTENT is the contract: both sides are compared
# as sorted JSON. A refused spec.auditLog or apiserver flag must stop BEFORE
# the provision ("mock provision ran" absent) and leave no manifest and no
# temp file.
mkdir -p "${PROJ}/.lok8s/providers/mock"
cat > "${PROJ}/.lok8s/providers/mock/main" <<'SH'
#!/usr/bin/env argsh
# mock — parity-harness provider: provision succeeds without touching
# anything; the output holds no inventory, so the driver stops right after
# the manifest render.
provider::validate() { return 0; }
provider::credential_data() { return 0; }
provider::provision() { echo "mock provision ran" >&2; return 0; }
provider::destroy() { echo "mock destroy must not run" >&2; return 1; }
provider::output() { printf '{}\n'; }
SH
# ko_spec <domain> [spec lines…]: a KubeOne spec on the mock provider.
ko_spec() {
  local domain="${1}"; shift
  mkdir -p "${PROJ}/clusters/${domain}"
  printf 'cluster_name: %s\n' "${domain%%.*}" > "${PROJ}/clusters/${domain}/provider.yaml"
  {
    printf 'kind: KubeOne\nmetadata:\n  name: %s\nspec:\n  kubernetes:\n    version: "1.31.0"\n' "${domain%%.*}"
    printf '  provider:\n    name: mock\n    configRef: provider.yaml\n'
    if (( $# )); then printf '%s\n' "$@"; fi
  } > "${PROJ}/clusters/${domain}/cluster.lok8s.yaml"
}
ko_policy() {  # <file> [kind]: an audit Policy (or another kind)
  printf 'apiVersion: audit.k8s.io/v1\nkind: %s\nrules:\n  - level: Metadata\n    resources:\n      - group: ""\n        resources: ["secrets"]\n  - level: None\n' "${2:-Policy}" > "${1}"
}
ko_spec audit.cloud '  oidc:' '    issuer: https://id.example.com' '    clientID: kubectl' \
  '  auditLog:' '    policy: audit-policy.yaml' '    maxAge: 30' '    maxBackup: 10' '    maxSize: 100'
ko_policy "${PROJ}/clusters/audit.cloud/audit-policy.yaml"
ko_spec auditmin.cloud '  auditLog:' '    policy: ./sub/../../audit.cloud/audit-policy.yaml' '    maxBackup: 5'
ko_spec auditnone.cloud
ko_spec auditkind.cloud '  auditLog:' '    policy: audit-policy.yaml'
ko_policy "${PROJ}/clusters/auditkind.cloud/audit-policy.yaml" Event
ko_spec auditmiss.cloud '  auditLog:' '    policy: missing.yaml'
ko_spec auditkey.cloud '  auditLog:' '    policy: audit-policy.yaml' '    maxBackups: 3'
ko_spec auditlim.cloud '  auditLog:' '    policy: audit-policy.yaml' '    maxSize: "100"'
ko_spec auditmap.cloud '  auditLog: true'
# spec.controlPlane.apiServer.flags: each value lands as a string under
# controlPlaneComponents.apiServer.flags; an empty mapping adds nothing.
ko_spec flags.cloud '  controlPlane:' '    apiServer:' '      flags:' \
  '        etcd-servers: https://192.0.2.11:2379,https://192.0.2.12:2379' '        shutdown-delay-duration: 10s' \
  '        profiling: false' '        max-requests-inflight: 800'
ko_spec flagsnone.cloud '  controlPlane:' '    replicas: 1' '    apiServer:' '      flags: {}'
ko_spec flagsdash.cloud '  controlPlane:' '    apiServer:' '      flags:' '        --etcd-servers: https://192.0.2.11:2379'
ko_spec flagsoidc.cloud '  controlPlane:' '    apiServer:' '      flags:' '        oidc-issuer-url: https://id.example.com'
ko_spec flagsmap.cloud '  controlPlane:' '    apiServer:' '      flags:' '        etcd-servers: {a: b}'
ko_spec flagskey.cloud '  controlPlane:' '    apiServer:' '      flag:' '        profiling: "false"'
# ko_anchors <domain> <line…>: lines at the top of the spec of <domain>, for
# the anchors (&name) that its spec lines name.
ko_anchors() {
  local f="${PROJ}/clusters/${1}/cluster.lok8s.yaml"
  shift
  { printf '%s\n' "$@"; cat "${f}"; } > "${f}.tmp" && mv "${f}.tmp" "${f}"
}
# The flags through an alias at spec.controlPlane, and through a merge list
# at spec.controlPlane.apiServer (the first mapping of the list wins). The
# merge key is not at spec.controlPlane: the bash read of
# spec.controlPlane.replicas (kubeone::extract_vars) reads without
# --yaml-fix-merge-anchor-to-spec, so yq prints a warning there, and the
# binary prints none.
ko_spec flagsalias.cloud '  controlPlane: *cp'
ko_anchors flagsalias.cloud 'cp: &cp {replicas: 1, apiServer: {flags: {shutdown-delay-duration: 10s}}}'
ko_spec flagsmerge.cloud '  controlPlane:' '    apiServer: {<<: [*a, *b]}'
ko_anchors flagsmerge.cloud 'a: &a {flags: {shutdown-delay-duration: 10s}}' 'b: &b {flags: {profiling: "true"}}'
# boolno.cloud: each field of the export that the manifest takes is a tagged
# !!bool no. yq's `//` takes it as false and gives the default, on both
# sides. The Go spec decoded these fields into Go types before, and a tagged
# !!bool no stopped the load of the spec.
ko_spec boolno.cloud '  network:' '    podSubnet: !!bool no' '    serviceSubnet: !!bool no' \
  '    cni: !!bool no' '    kubeProxy: !!bool no' '  controlPlane:' '    replicas: !!bool no' \
  '  ssh:' '    port: !!bool no' '  addons:' '    enabled: !!bool no'

# ko_check <domain> <argv…>: one case, plus the rendered manifest diffed.
ko_pre() { rm -rf "${PROJ}/clusters/${KO_DOMAIN}/.kubeone"; }
# A run that stops at the inventory step keeps kubeone.yaml as it was and
# leaves its render in its staging file, kubeone.staging.<random>
# (kubeone::_build_manifest): the snapshot is that render then, with a line
# that names the file.
ko_post() {  # <impl>: the manifest as sorted JSON (or "absent"), then the temp-file count
  local m="${PROJ}/clusters/${KO_DOMAIN}/.kubeone/kubeone.yaml" staged
  staged="$(find "${PROJ}/clusters/${KO_DOMAIN}/.kubeone" -maxdepth 1 -name 'kubeone.staging.*' 2>/dev/null | head -n 1)"
  if [[ -f "${m}" ]]; then
    "${ROOT}/.bin/yq" -o=json -P 'sort_keys(..)' "${m}" | sed "s|${PROJ}|PROJ|g" > "${WORK}/kubeone.${1}.json"
  elif [[ -n "${staged}" && -f "${staged}" ]]; then
    { echo "staged, not published:"; "${ROOT}/.bin/yq" -o=json -P 'sort_keys(..)' "${staged}" | sed "s|${PROJ}|PROJ|g"; } > "${WORK}/kubeone.${1}.json"
  else
    echo absent > "${WORK}/kubeone.${1}.json"
  fi
  printf 'temp files: %s\n' "$(find "${PROJ}/clusters/${KO_DOMAIN}" -name '.kubeone.yaml.*' 2>/dev/null | wc -l)" >> "${WORK}/kubeone.${1}.json"
}
# ko_run_pair <pre> <post> <argv…>: parity::run_pair with these hooks, and
# the random name of the KubeOne staging file normalized. The staging file
# of a run has a random name (mktemp in bash, os.CreateTemp in Go), and the
# message of an inventory that stops names it: the two names compare as
# one. ko_check and hk_check run their pairs through it.
ko_run_pair() {
  local pre="${1}" post="${2}"
  shift 2
  parity_normalize() { sed -i -E 's/kubeone\.(staging|unlocked)\.[A-Za-z0-9]+/kubeone.\1.RANDOM/g' "$@"; }
  PARITY_PRE_EACH="${pre}" PARITY_POST_EACH="${post}" parity::run_pair "$@"
  unset -f parity_normalize
}
ko_check() {
  KO_DOMAIN="${1}"; shift
  local ok=1
  ko_run_pair ko_pre ko_post "$@"
  parity::compare "lo $*" - || ok=0
  parity::state_same "${WORK}/kubeone.bash.json" "${WORK}/kubeone.go.json" "kubeone.yaml of lo $*" || ok=0
  parity::record "${ok}" "lo $*"
}
# ko_has / ko_lacks <label> <file> <fixed string>: anti-vacuity pins. Parity
# also passes when both sides drift together (or render nothing), so the Go
# side's output is pinned to the contract as well.
ko_has() {
  if grep -qF -- "${3}" "${2}"; then echo "ok: ${1}"; else
    echo "FAIL: ${1} — '${3}' not in ${2}:"; sed 's/^/  /' "${2}" | head -40
    failures=$((failures + 1))
  fi
}
ko_lacks() {
  if grep -qF -- "${3}" "${2}"; then
    echo "FAIL: ${1} — '${3}' found in ${2}"; failures=$((failures + 1))
  else echo "ok: ${1}"; fi
}
# ko_refused <label>: the last case stopped BEFORE the provision and left no
# manifest and no temp file (the whole snapshot, compared exactly).
ko_refused() {
  ko_lacks "go: ${1} refused before the provision" "${WORK}/go.err" "mock provision ran"
  if [[ "$(cat "${WORK}/kubeone.go.json")" == $'absent\ntemp files: 0' ]]; then
    echo "ok: go: ${1} left no manifest and no temp file"
  else
    echo "FAIL: go: ${1} left a manifest or a temp file:"; sed 's/^/  /' "${WORK}/kubeone.go.json" | head -5
    failures=$((failures + 1))
  fi
}
ko_check audit.cloud provision --domain audit.cloud -f          # oidc + auditLog with every limit
for want in '"staticAuditLog": {' '"enable": true' \
  '"policyFilePath": "PROJ/clusters/audit.cloud/audit-policy.yaml"' \
  '"logMaxAge": 30' '"logMaxBackup": 10' '"logMaxSize": 100' '"openidConnect": {' '"encryptionProviders": {'; do
  ko_has "go: kubeone.yaml of audit.cloud has ${want}" "${WORK}/kubeone.go.json" "${want}"
done
ko_has "go: the provision stopped at the inventory step" "${WORK}/go.err" "ssh private key not found"
ko_has "go: audit.cloud provisioned after the check" "${WORK}/go.err" "mock provision ran"
ko_has "go: audit.cloud left no temp file" "${WORK}/kubeone.go.json" "temp files: 0"
ko_check auditmin.cloud provision --domain auditmin.cloud -f    # a relative path with .. cleaned; unset limits omitted
ko_has "go: auditmin.cloud resolves the shared policy" "${WORK}/kubeone.go.json" '"policyFilePath": "PROJ/clusters/audit.cloud/audit-policy.yaml"'
ko_lacks "go: auditmin.cloud leaves logMaxAge to KubeOne" "${WORK}/kubeone.go.json" '"logMaxAge"'
ko_check auditnone.cloud provision --domain auditnone.cloud -f  # no spec.auditLog: no staticAuditLog
ko_has "go: auditnone.cloud rendered a manifest" "${WORK}/kubeone.go.json" '"encryptionProviders": {'
ko_lacks "go: auditnone.cloud has no staticAuditLog" "${WORK}/kubeone.go.json" 'staticAuditLog'
ko_lacks "go: auditnone.cloud has no controlPlaneComponents" "${WORK}/kubeone.go.json" 'controlPlaneComponents'
ko_check boolno.cloud provision --domain boolno.cloud -f        # each field a tagged !!bool no: the defaults
for want in '"podSubnet": "10.244.0.0/16"' '"serviceSubnet": "10.96.0.0/12"' '"canal": {}' '"skipInstallation": false'; do
  ko_has "go: kubeone.yaml of boolno.cloud has ${want}" "${WORK}/kubeone.go.json" "${want}"
done
ko_has "go: boolno.cloud stopped at the inventory step" "${WORK}/go.err" "ssh private key not found"
ko_check auditkind.cloud provision --domain auditkind.cloud -f  # the policy file is not a Policy
ko_has "go: auditkind.cloud refused" "${WORK}/go.err" "is not an audit Policy"
ko_refused auditkind.cloud
ko_check auditmiss.cloud provision --domain auditmiss.cloud -f  # the policy file does not exist
ko_has "go: auditmiss.cloud refused" "${WORK}/go.err" "policy file not found: PROJ/clusters/auditmiss.cloud/missing.yaml"
ko_refused auditmiss.cloud
ko_check auditkey.cloud provision --domain auditkey.cloud -f    # an unknown field
ko_has "go: auditkey.cloud refused" "${WORK}/go.err" "spec.auditLog.maxBackups in PROJ/clusters/auditkey.cloud/cluster.lok8s.yaml is not a known field"
ko_refused auditkey.cloud
ko_check auditlim.cloud provision --domain auditlim.cloud -f    # a limit as text
ko_has "go: auditlim.cloud refused" "${WORK}/go.err" "(found !!str '100')"
ko_refused auditlim.cloud
ko_check auditmap.cloud provision --domain auditmap.cloud -f    # spec.auditLog is not a mapping
ko_has "go: auditmap.cloud refused" "${WORK}/go.err" "spec.auditLog in PROJ/clusters/auditmap.cloud/cluster.lok8s.yaml is not a mapping"
ko_refused auditmap.cloud
ko_check flags.cloud provision --domain flags.cloud -f          # apiserver flags: each value a string
for want in '"controlPlaneComponents": {' '"etcd-servers": "https://192.0.2.11:2379,https://192.0.2.12:2379"' \
  '"shutdown-delay-duration": "10s"' '"profiling": "false"' '"max-requests-inflight": "800"' '"encryptionProviders": {'; do
  ko_has "go: kubeone.yaml of flags.cloud has ${want}" "${WORK}/kubeone.go.json" "${want}"
done
ko_has "go: flags.cloud stopped at the inventory step" "${WORK}/go.err" "ssh private key not found"
ko_has "go: flags.cloud provisioned after the check" "${WORK}/go.err" "mock provision ran"
ko_check flagsnone.cloud provision --domain flagsnone.cloud -f  # an empty flags mapping: no controlPlaneComponents
ko_has "go: flagsnone.cloud rendered a manifest" "${WORK}/kubeone.go.json" '"encryptionProviders": {'
ko_lacks "go: flagsnone.cloud has no controlPlaneComponents" "${WORK}/kubeone.go.json" 'controlPlaneComponents'
ko_check flagsdash.cloud provision --domain flagsdash.cloud -f  # a flag name with its leading dashes
ko_has "go: flagsdash.cloud refused" "${WORK}/go.err" "spec.controlPlane.apiServer.flags.--etcd-servers in PROJ/clusters/flagsdash.cloud/cluster.lok8s.yaml is not a valid flag name"
ko_refused flagsdash.cloud
ko_check flagsoidc.cloud provision --domain flagsoidc.cloud -f  # a flag that spec.oidc owns
ko_has "go: flagsoidc.cloud refused" "${WORK}/go.err" "spec.controlPlane.apiServer.flags.oidc-issuer-url in PROJ/clusters/flagsoidc.cloud/cluster.lok8s.yaml is not supported. Use spec.oidc"
ko_refused flagsoidc.cloud
ko_check flagsmap.cloud provision --domain flagsmap.cloud -f    # a value that is a mapping
ko_has "go: flagsmap.cloud refused" "${WORK}/go.err" "is not a single value (found !!map)"
ko_refused flagsmap.cloud
ko_check flagskey.cloud provision --domain flagskey.cloud -f    # an unknown field of spec.controlPlane.apiServer
ko_has "go: flagskey.cloud refused" "${WORK}/go.err" "spec.controlPlane.apiServer.flag in PROJ/clusters/flagskey.cloud/cluster.lok8s.yaml is not a known field"
ko_refused flagskey.cloud
ko_check flagsalias.cloud provision --domain flagsalias.cloud -f  # an alias at spec.controlPlane
ko_has "go: flagsalias.cloud follows the alias" "${WORK}/kubeone.go.json" '"shutdown-delay-duration": "10s"'
ko_has "go: flagsalias.cloud stopped at the inventory step" "${WORK}/go.err" "ssh private key not found"
ko_check flagsmerge.cloud provision --domain flagsmerge.cloud -f  # a merge list at spec.controlPlane.apiServer
ko_has "go: flagsmerge.cloud follows the merge key" "${WORK}/kubeone.go.json" '"shutdown-delay-duration": "10s"'
ko_lacks "go: flagsmerge.cloud takes the first mapping of the merge list" "${WORK}/kubeone.go.json" '"profiling"'
ko_has "go: flagsmerge.cloud stopped at the inventory step" "${WORK}/go.err" "ssh private key not found"
for side in bash go; do
  ko_lacks "${side}: flagsmerge.cloud printed no yq merge-key warning" "${WORK}/${side}.err" 'yaml-fix-merge-anchor-to-spec'
done

# The policy-file check over the shared fixtures
# (tests/fixtures/audit-policy/<verdict>--<case>.yaml; the Go and bats tests
# read the same files). yq and yaml.v3 read some YAML differently (a
# "--- # comment" header, a value on a --- line, an empty first document, a
# directive, an anchor or alias, a merge key, a duplicate key): each such
# case is a fixture here, so a future divergence fails.
declare -A ko_reason=(
  [ok]="ssh private key not found"
  [directive]="has a YAML directive (a line that starts with %)"
  [marker]="has a value on a document marker line (--- or ...)"
  [invalid]="is not valid YAML"
  [emptyfirst]="starts with an empty YAML document"
  [duplicate]="has a duplicate key"
  [alias]="has an anchor or an alias (&name, *name)"
  [merge]="has a merge key (<<)"
  [notpolicy]="is not an audit Policy"
  [norules]="has no rules"
)
ko_n=0
for fixture in "${ROOT}"/tests/fixtures/audit-policy/*--*.yaml; do
  ko_n=$((ko_n + 1))
  verdict="${fixture##*/}"; verdict="${verdict%%--*}"
  domain="pf${ko_n}.cloud"
  ko_spec "${domain}" '  auditLog:' '    policy: audit-policy.yaml'
  cp "${fixture}" "${PROJ}/clusters/${domain}/audit-policy.yaml"
  ko_check "${domain}" provision --domain "${domain}" -f          # fixture ${fixture##*/}
  ko_has "go: ${fixture##*/} → ${verdict}" "${WORK}/go.err" "${ko_reason[${verdict}]}"
  if [[ "${verdict}" == ok ]]; then
    ko_has "go: ${fixture##*/} merged" "${WORK}/kubeone.go.json" '"staticAuditLog": {'
  else
    ko_refused "${fixture##*/}"
  fi
done
(( ko_n >= 20 )) || fail "only ${ko_n} audit policy fixtures found"

# ── lo provision — the pinned ssh host keys of the KubeOne inventory ────────
# A mock provider (mockinv) with a real inventory: cp-0 on port 22 and
# worker-0 on port 2222, both declared in the descriptor. The inventory
# (_append_inventory: the Go driver runs the same bash function through the
# provider bridge) writes the pin of each host from host-keys.yaml as
# sshHostPublicKey, and stops on a host with no pin before it writes the
# inventory. --trust-host-key and --accept-new-host-keys read a key with
# ssh-keyscan (a stub that answers the fixture keys and logs its argv) and
# record it; ssh-keygen is the one on PATH. ssh is a stub that fails like an
# unreachable host, so the cleanup session before kubeone apply stops at
# once. A pinned run passes the inventory and stops at the addon render
# (the mock is not Hetzner), before kubeone. The streams, the manifest and
# the pin file are diffed across the sides, and the Go side is pinned to
# the contract.
# shellcheck source=/dev/null
source "${ROOT}/internal/driver/kubeone/testdata/host-key-fixtures.env"
mkdir -p "${PROJ}/.lok8s/providers/mockinv"
cat > "${PROJ}/.lok8s/providers/mockinv/main" <<'SH'
#!/usr/bin/env argsh
# mockinv — parity-harness provider: provision succeeds without touching
# anything; the output is an inventory of two hosts.
provider::validate() { return 0; }
provider::credential_data() { return 0; }
provider::provision() { return 0; }
provider::destroy() { echo "mockinv destroy must not run" >&2; return 1; }
provider::output() {
  jq -n --arg key "${1%/*}/id_test" \
    '{api: {endpoint: "198.51.100.1", privateEndpoint: "", port: 6443},
      access: [{id: "default", type: "ssh", user: "root", port: 22, privateKey: $key, publicKey: ""}],
      nodes: [
        {name: "cp-0", role: "control-plane", public_ip: "203.0.113.1", private_ip: "10.0.0.1", ssh_user: "root", ssh_port: 22, labels: {}},
        {name: "worker-0", role: "worker", public_ip: "203.0.113.2", private_ip: "10.0.0.2", ssh_user: "root", ssh_port: 2222, labels: {}}
      ],
      network: {id: "", name: "", cidr: ""}}'
}
SH
mkdir -p "${PROJ}/clusters/hk.cloud"
printf 'cluster_name: hk\nserver:\n  - name: cp-0\n  - name: worker-0\n' > "${PROJ}/clusters/hk.cloud/provider.yaml"
printf 'kind: KubeOne\nmetadata:\n  name: hk\nspec:\n  kubernetes:\n    version: "1.31.0"\n  provider:\n    name: mockinv\n    configRef: provider.yaml\n' \
  > "${PROJ}/clusters/hk.cloud/cluster.lok8s.yaml"
: > "${PROJ}/clusters/hk.cloud/id_test"
export PARITY_KEYSCAN_LOG="${WORK}/keyscan.log"
parity::stub "${PROJ}" ssh-keyscan <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "\${PARITY_KEYSCAN_LOG}"
case "\${!#}" in
  203.0.113.1) echo "203.0.113.1 ecdsa-sha2-nistp256 \${PARITY_SCAN_CP:-${EC1}}" ;;
  203.0.113.2) echo "[203.0.113.2]:2222 ecdsa-sha2-nistp256 \${PARITY_SCAN_WORKER:-${EC2}}" ;;
  *) exit 1 ;;
esac
SH
parity::stub "${PROJ}" ssh <<'SH'
#!/usr/bin/env bash
echo "ssh: connect to host ${!#}: Connection refused" >&2
exit 255
SH
# hk_pins <name>=[<type>:]<fixture>…: the pin file of the next cases (none:
# no file). The type of a pin is the type of its fixture (ED25519:
# ssh-ed25519, P384: ecdsa-sha2-nistp384, else ecdsa-sha2-nistp256);
# <type>: gives a pin another type than its key, a mislabeled pin.
hk_pins() {
  HK_PINS="${WORK}/hk-pins.yaml"
  rm -f "${HK_PINS}"
  (( $# )) || return 0
  local arg fx type
  {
    printf 'apiVersion: lok8s.dev/v1alpha1\nkind: HostKeys\nhosts:\n'
    for arg in "$@"; do
      fx="${arg#*=}"
      case "${fx}" in
        *:*) type="${fx%%:*}"; fx="${fx#*:}" ;;
        ED25519) type=ssh-ed25519 ;;
        P384) type=ecdsa-sha2-nistp384 ;;
        *) type=ecdsa-sha2-nistp256 ;;
      esac
      printf '  "%s": "%s %s"\n' "${arg%%=*}" "${type}" "${!fx}"
    done
  } > "${HK_PINS}"
}
hk_pre() {
  rm -rf "${PROJ}/clusters/hk.cloud/.kubeone" "${PROJ}/clusters/hk.cloud/host-keys.yaml"
  [[ ! -f "${HK_PINS}" ]] || cp "${HK_PINS}" "${PROJ}/clusters/hk.cloud/host-keys.yaml"
  : > "${PARITY_KEYSCAN_LOG}"
}
hk_post() {  # <impl>: the manifest as sorted JSON, the pin file, the keyscan argv
  KO_DOMAIN=hk.cloud ko_post "${1}"
  if [[ -f "${PROJ}/clusters/hk.cloud/host-keys.yaml" ]]; then
    cp "${PROJ}/clusters/hk.cloud/host-keys.yaml" "${WORK}/pins.${1}"
  else
    echo absent > "${WORK}/pins.${1}"
  fi
  cp "${PARITY_KEYSCAN_LOG}" "${WORK}/keyscan.${1}"
}
# hk_check <argv…>: one case on hk.cloud: the streams, the manifest, the pin
# file and the keyscan argv of both sides.
hk_check() {
  local ok=1
  ko_run_pair hk_pre hk_post "$@"
  parity::compare "lo $*" - || ok=0
  parity::state_same "${WORK}/kubeone.bash.json" "${WORK}/kubeone.go.json" "kubeone.yaml of lo $*" || ok=0
  parity::state_same "${WORK}/pins.bash" "${WORK}/pins.go" "host-keys.yaml of lo $*" || ok=0
  parity::state_same "${WORK}/keyscan.bash" "${WORK}/keyscan.go" "ssh-keyscan argv of lo $*" || ok=0
  parity::record "${ok}" "lo $*"
}
hk_pins cp-0=EC1 worker-0=EC2
hk_check provision --domain hk.cloud -f                            # pinned: the inventory carries both keys
ko_has "go: hk.cloud renders the pin of cp-0" "${WORK}/kubeone.go.json" "\"sshHostPublicKey\": \"${EC1}\""
ko_has "go: hk.cloud renders the pin of worker-0" "${WORK}/kubeone.go.json" "\"sshHostPublicKey\": \"${EC2}\""
ko_has "go: hk.cloud passed the inventory step" "${WORK}/go.err" "[error] render_addons: unsupported cloudProvider (only Hetzner is supported)"
ko_lacks "go: a pinned run reads no key" "${WORK}/keyscan.go" "203.0.113"
hk_pins cp-0=EC1
hk_check provision --domain hk.cloud -f                            # worker-0 has no pin: stop before the inventory
ko_has "go: hk.cloud names the host without a pin" "${WORK}/go.err" "[error] kubeone inventory: no pinned host key for worker-0 in PROJ/clusters/hk.cloud/host-keys.yaml. On a running cluster: lo kubeone host-keys capture --domain hk.cloud."
ko_lacks "go: hk.cloud wrote no inventory" "${WORK}/kubeone.go.json" '"controlPlane"'
ko_lacks "go: hk.cloud stopped before the addon render" "${WORK}/go.err" "render_addons"
hk_pins
LOK8S_TRUST_HOST_KEYS="worker-0=${EC2_FP}" LOK8S_ACCEPT_NEW_HOST_KEYS=1 \
  hk_check provision --domain hk.cloud -f                          # the opt-outs from the environment: no effect
ko_has "go: an inherited opt-out has no effect" "${WORK}/go.err" "no pinned host key for cp-0, worker-0 in PROJ/clusters/hk.cloud/host-keys.yaml"
ko_lacks "go: an inherited opt-out reads no key" "${WORK}/keyscan.go" "203.0.113"
hk_pins cp-0=EC1
hk_check provision --domain hk.cloud -f --trust-host-key "worker-0=${EC2_FP}"     # the fingerprint matches: recorded
ko_has "go: --trust-host-key records worker-0" "${WORK}/pins.go" "\"worker-0\": \"ecdsa-sha2-nistp256 ${EC2}\""
ko_has "go: --trust-host-key reads worker-0 on its port" "${WORK}/keyscan.go" "-T 10 -t ecdsa -p 2222 -- 203.0.113.2"
ko_has "go: --trust-host-key renders the new pin" "${WORK}/kubeone.go.json" "\"sshHostPublicKey\": \"${EC2}\""
hk_check provision --domain hk.cloud -f --trust-host-key "worker-0=${EC3_FP}"     # another fingerprint: stop, nothing written
ko_has "go: --trust-host-key refuses another key" "${WORK}/go.err" "shows a host key with the fingerprint ${EC2_FP}, not ${EC3_FP}"
ko_lacks "go: a refused trust writes no pin" "${WORK}/pins.go" "worker-0"
hk_check provision --domain hk.cloud -f --accept-new-host-keys                    # trust on first use: worker-0 only
ko_has "go: --accept-new-host-keys warns" "${WORK}/go.err" "[warn] kubeone inventory: --accept-new-host-keys trusts the host key of worker-0 on first use, with no check (${EC2_FP})."
ko_has "go: --accept-new-host-keys records worker-0" "${WORK}/pins.go" "\"worker-0\": \"ecdsa-sha2-nistp256 ${EC2}\""
PARITY_SCAN_CP="${EC3}" hk_check provision --domain hk.cloud -f --accept-new-host-keys   # a pinned host with another key: stop
ko_has "go: --accept-new-host-keys checks a pinned host" "${WORK}/go.err" "cp-0 at 203.0.113.1:22 shows another host key (${EC3_FP}) than its pin"
hk_pins cp-0=EC1 worker-0=EC2
hk_check provision --domain hk.cloud -f --accept-new-host-keys                    # nothing to accept: refused
ko_has "go: --accept-new-host-keys is refused with every pin" "${WORK}/go.err" "pins a key for each host, so there is no new host key to accept"
hk_pins cp-0=ED25519 worker-0=EC2
hk_check provision --domain hk.cloud -f                            # an ssh-ed25519 pin: stop, the type named
ko_has "go: an ed25519 pin is refused by its type" "${WORK}/go.err" "the key of cp-0 in PROJ/clusters/hk.cloud/host-keys.yaml has the type ssh-ed25519."
hk_pins cp-0=ecdsa-sha2-nistp256:ED25519 worker-0=EC2
hk_check provision --domain hk.cloud -f                            # an ed25519 key with the ecdsa type: stop, the form named
ko_has "go: a mislabeled ed25519 pin is refused" "${WORK}/go.err" "the key of cp-0 in PROJ/clusters/hk.cloud/host-keys.yaml is not \"ecdsa-sha2-nistp256 <base64>\""
hk_pins cp-0=BAD worker-0=EC2
hk_check provision --domain hk.cloud -f                            # a point off the curve: ssh-keygen refuses it
ko_has "go: a key off the curve is refused" "${WORK}/go.err" "the key of cp-0 in PROJ/clusters/hk.cloud/host-keys.yaml is not an ECDSA P-256 key that ssh-keygen can read."
hk_check provision --domain hk.cloud -f --trust-host-key cp-0=SHA256:short        # a bad value: stop before the dispatch
ko_has "go: a bad --trust-host-key value is refused" "${WORK}/go.err" "[error] --trust-host-key takes <name>=SHA256:<fingerprint>"
ko_lacks "go: a bad --trust-host-key value stops before the dispatch" "${WORK}/go.err" "lo provision: domain"
hk_check provision --domain hk.cloud -f --trust-host-key "cp-0=${EC1_FP}" --trust-host-key "cp-0=${EC2_FP}"   # a name twice
ko_has "go: a name twice is refused" "${WORK}/go.err" "[error] --trust-host-key names cp-0 twice."

# ── lo provision — the registry network's gateway priority ───────────────────
# A shared-registries cluster whose project network ("zz-gwnet") sorts after
# "lok8s-registries": with the same gateway priority, Docker gives the default
# route to the registry network. The stubs: kind reports two nodes (with
# PARITY_HA=1 also kind's HA load balancer, whose image has no `ip`: a docker
# exec in it fails with 127); docker answers `docker version` with
# PARITY_DOCKER_VERSION, `docker inspect <node>` with the kind role, a running
# state, the gateway of the node's endpoint on the project network (empty with
# PARITY_NO_GATEWAY=1) and, when asked, the gateway priority of its registry
# endpoint (PARITY_GW_PRIO, default 0), and the in-node `ip` reads (a default
# route through the registry network on eth1, the project network on eth0).
# The registry network always has two foreign members (another cluster's
# node, a registry that is not one of this project's mirrors);
# PARITY_ATTACHED=1 lists the cluster's containers too.
# `docker network inspect` reports no gateway for the project network: the
# shape of every Docker up to 28.5 for a network created with --subnet and no
# --gateway. Docker 28+: the connect carries --gw-priority -1 and the route is
# not touched. Docker 27: a plain connect, then the route replace. An attached
# node: no connect, the route replace, also when shared is off (gwprio-off.dev,
# a cluster created under the old shared default). No gateway: one warning per
# node, the route is not read. HA: the load balancer is never exec'd and never
# named in a warning; at priority -1 on Docker 29 no node is exec'd either.
# The docker argv is diffed across the sides and pinned.
mkdir -p "${PROJ}/clusters/gwprio.dev" "${PROJ}/clusters/gwprio-off.dev"
cat > "${PROJ}/clusters/gwprio.dev/cluster.lok8s.yaml" <<'YAML'
kind: Lo
metadata:
  name: zz-gwprio
spec:
  runtime: kind
  kubernetes:
    version: v1.31.4
  network:
    name: zz-gwnet
    cidr: 10.99.16.0/24
  registries:
    tls: false
    shared:
      enabled: true
YAML
cat > "${PROJ}/clusters/gwprio-off.dev/cluster.lok8s.yaml" <<'YAML'
kind: Lo
metadata:
  name: zz-gwprio
spec:
  runtime: kind
  kubernetes:
    version: v1.31.4
  network:
    name: zz-gwnet
    cidr: 10.99.16.0/24
  registries:
    tls: false
YAML
parity::stub "${PROJ}" kind <<'SH'
#!/usr/bin/env bash
# Parity stub (gateway priority): no cluster exists; two nodes, and the HA
# load balancer with PARITY_HA=1.
case "${1:-} ${2:-}" in
  "get nodes")
    printf 'zz-gwprio-control-plane\nzz-gwprio-worker\n'
    if [[ "${PARITY_HA:-0}" == 1 ]]; then echo zz-gwprio-external-load-balancer; fi
    exit 0 ;;
  "create cluster") echo "stub: kind $*"; exit 0 ;;
esac
exit 0
SH
parity::stub "${PROJ}" docker <<'SH'
#!/usr/bin/env bash
# Parity stub (gateway priority): the argv log, the version, the endpoint
# gateways, the members of the registry network and the in-node `ip` reads.
# PARITY_GW_PRIO and PARITY_ALIASES are the priority and the aliases of the
# registry endpoint; PARITY_PAUSED=1 pauses the worker. A network connect or
# disconnect succeeds (the default below).
echo "docker $*" >> "${PARITY_DOCKER_LOG}"
case "${1:-} ${2:-}" in
  "version --format") echo "${PARITY_DOCKER_VERSION}"; exit 0 ;;
  "network inspect")
    case "$*" in
      *".Gateway"*)    echo " "; exit 0 ;;
      *".Containers"*)
        if [[ "${3}" == lok8s-registries ]]; then
          printf 'other-control-plane lok8s-registry-zz-foreign '
          if [[ "${PARITY_ATTACHED:-0}" == 1 ]]; then
            printf 'zz-gwprio-control-plane zz-gwprio-worker '
            if [[ "${PARITY_HA:-0}" == 1 ]]; then printf 'zz-gwprio-external-load-balancer '; fi
          fi
          echo
          exit 0
        fi ;;
    esac
    exit 1 ;;
  "exec zz-gwprio-external-load-balancer")
    echo 'OCI runtime exec failed: exec: "ip": executable file not found in $PATH' >&2
    exit 127 ;;
  "exec "*)
    case "$*" in
      *"ip -4 route show default") echo "default via 10.125.200.128 dev eth1"; exit 0 ;;
      *"ip -o -4 route get 10.99.16.1") echo "10.99.16.1 dev eth0 src 10.99.16.193 uid 0"; exit 0 ;;
    esac
    exit 0 ;;
  "inspect "*)
    case "$*" in
      *'{{index .Config.Labels "io.x-k8s.kind.role"}}'*'Networks "zz-gwnet"}}{{.Gateway}}{{end}}'*)
        role=worker
        case "${2}" in
          *-external-load-balancer) role=external-load-balancer ;;
          *-control-plane)          role=control-plane ;;
        esac
        gw=10.99.16.1
        if [[ "${PARITY_NO_GATEWAY:-0}" == 1 ]]; then gw=""; fi
        paused=false
        if [[ "${PARITY_PAUSED:-0}" == 1 && "${2}" == *-worker ]]; then paused=true; fi
        out="${role}|true|${paused}|${gw}"
        if [[ "$*" == *GwPriority* ]]; then out+="|${PARITY_GW_PRIO:-0}|${PARITY_ALIASES:-}"; fi
        echo "${out}"
        exit 0 ;;
    esac
    exit 1 ;;
esac
exit 0
SH
export PARITY_DOCKER_LOG="${WORK}/docker.log"
gw_pre() {
  reset_fixtures
  rm -f "${PARITY_DOCKER_LOG}" "${PROJ}/clusters/gwprio.dev/.registries.json" "${PROJ}/clusters/gwprio-off.dev/.registries.json"
}
gw_post() {  # <impl>: keep the docker argv per side (normalized)
  if [[ -f "${PARITY_DOCKER_LOG}" ]]; then
    sed -E "s|${PROJ}|PROJ|g" "${PARITY_DOCKER_LOG}" > "${WORK}/docker.${1}.log"
    rm -f "${PARITY_DOCKER_LOG}"
  else
    : > "${WORK}/docker.${1}.log"
  fi
}
gw_check() {  # <label> [domain]: lo provision --domain <domain>, streams and docker argv diffed
  local domain="${2:-gwprio.dev}"
  PARITY_PRE_EACH=gw_pre PARITY_POST_EACH=gw_post check "${KIND_CFG}" provision --domain "${domain}"
  parity::state_same "${WORK}/docker.bash.log" "${WORK}/docker.go.log" "docker argv of lo provision --domain ${domain} (${1})" || failures=$((failures + 1))
}
gw_pin() {  # <label> <file> <want-count> <regex>
  local n
  n=$(grep -cE -- "${4}" "${2}" || true)
  if [[ "${n}" == "${3}" ]]; then echo "ok: ${1}"; else
    echo "FAIL: ${1} — ${n} lines match ${4} in ${2}, want ${3}:"; sed 's/^/  /' "${2}" | head -40
    failures=$((failures + 1))
  fi
}
export PARITY_DOCKER_VERSION="29.6.2 29.6.2"
gw_check "Docker 29"
for side in bash go; do
  gw_pin "${side}: Docker 29: one version read"                 "${WORK}/docker.${side}.log" 1 '^docker version '
  gw_pin "${side}: Docker 29: both nodes connect at priority -1" "${WORK}/docker.${side}.log" 2 '^docker network connect --gw-priority -1 lok8s-registries zz-gwprio-(control-plane|worker)$'
  gw_pin "${side}: Docker 29: no plain connect"                  "${WORK}/docker.${side}.log" 0 '^docker network connect lok8s-registries '
  gw_pin "${side}: Docker 29: the route is not touched"          "${WORK}/docker.${side}.log" 0 '^docker exec .* ip '
done
export PARITY_DOCKER_VERSION="27.5.1 27.5.1"
gw_check "Docker 27"
for side in bash go; do
  gw_pin "${side}: Docker 27: no --gw-priority"                  "${WORK}/docker.${side}.log" 0 'gw-priority'
  gw_pin "${side}: Docker 27: both nodes connect plainly"        "${WORK}/docker.${side}.log" 2 '^docker network connect lok8s-registries zz-gwprio-(control-plane|worker)$'
  gw_pin "${side}: Docker 27: both routes move to the project network" "${WORK}/docker.${side}.log" 2 '^docker exec zz-gwprio-(control-plane|worker) ip route replace default via 10\.99\.16\.1 dev eth0$'
  gw_pin "${side}: Docker 27: the move is reported"              "${WORK}/${side}.err" 2 'zz-gwprio-(control-plane|worker): the default route did not go through zz-gwnet — moved it there \(via 10\.99\.16\.1 dev eth0\)'
  gw_pin "${side}: Docker 27: the gateway comes from each node endpoint" "${WORK}/docker.${side}.log" 2 '^docker inspect zz-gwprio-(control-plane|worker) --format .*\{\{with index \.NetworkSettings\.Networks "zz-gwnet"\}\}\{\{\.Gateway\}\}\{\{end\}\}'
  gw_pin "${side}: Docker 27: GwPriority is not asked"           "${WORK}/docker.${side}.log" 0 'GwPriority'
  gw_pin "${side}: Docker 27: the network gateway is not read"   "${WORK}/docker.${side}.log" 0 '^docker network inspect zz-gwnet .*\.Gateway'
done
export PARITY_NO_GATEWAY=1
gw_check "Docker 27, no gateway on the endpoint"
for side in bash go; do
  gw_pin "${side}: no gateway: the route is not read"            "${WORK}/docker.${side}.log" 0 '^docker exec .* ip '
  gw_pin "${side}: no gateway: one warning per node"             "${WORK}/${side}.err" 2 'zz-gwprio-(control-plane|worker): found no IPv4 gateway for network zz-gwnet \(docker inspect: ""\)\. lo did not examine the default route\.'
done
unset PARITY_NO_GATEWAY
export PARITY_DOCKER_VERSION="29.6.2 29.6.2" PARITY_ATTACHED=1 PARITY_ALIASES="node-a "
gw_check "attached at priority 0"
for side in bash go; do
  gw_pin "${side}: attached: one disconnect per node"            "${WORK}/docker.${side}.log" 2 '^docker network disconnect lok8s-registries zz-gwprio-(control-plane|worker)$'
  gw_pin "${side}: attached: both nodes connect again at -1, with the alias" "${WORK}/docker.${side}.log" 2 '^docker network connect --gw-priority -1 --alias node-a lok8s-registries zz-gwprio-(control-plane|worker)$'
  gw_pin "${side}: attached: no plain connect"                   "${WORK}/docker.${side}.log" 0 '^docker network connect (--alias [^ ]+ )*lok8s-registries '
  gw_pin "${side}: attached: the route is not touched"           "${WORK}/docker.${side}.log" 0 '^docker exec .* ip '
  gw_pin "${side}: attached: the reconnect is reported"          "${WORK}/${side}.err" 2 'zz-gwprio-(control-plane|worker): the endpoint on lok8s-registries had gateway priority 0\. lo connected the node to lok8s-registries again with gateway priority -1, so the default route stays on zz-gwnet after a node restart\.'
done
gw_check "shared off, attached under the old shared default" gwprio-off.dev
for side in bash go; do
  gw_pin "${side}: shared off, attached: one disconnect per node" "${WORK}/docker.${side}.log" 2 '^docker network disconnect lok8s-registries zz-gwprio-(control-plane|worker)$'
  gw_pin "${side}: shared off, attached: both nodes connect again at -1" "${WORK}/docker.${side}.log" 2 '^docker network connect --gw-priority -1 --alias node-a lok8s-registries zz-gwprio-(control-plane|worker)$'
  gw_pin "${side}: shared off, attached: the route is not touched" "${WORK}/docker.${side}.log" 0 '^docker exec .* ip '
done
export PARITY_PAUSED=1
gw_check "attached at priority 0, the worker paused"
for side in bash go; do
  gw_pin "${side}: paused: the worker is not changed or read"    "${WORK}/docker.${side}.log" 0 '^docker (network (dis)?connect .* zz-gwprio-worker|exec zz-gwprio-worker )'
  gw_pin "${side}: paused: the control plane connects again at -1" "${WORK}/docker.${side}.log" 1 '^docker network connect --gw-priority -1 --alias node-a lok8s-registries zz-gwprio-control-plane$'
  gw_pin "${side}: paused: one warning"                          "${WORK}/${side}.err" 1 'lo: zz-gwprio-worker: the node is paused \(State\.Paused: "true"\)\. lo did not examine the default route\. Unpause the node \(docker unpause zz-gwprio-worker\)\. Then run lo up again\.'
done
unset PARITY_PAUSED PARITY_ALIASES
export PARITY_ATTACHED=0
gw_check "shared off, not attached" gwprio-off.dev
for side in bash go; do
  gw_pin "${side}: shared off, not attached: no connect"         "${WORK}/docker.${side}.log" 0 '^docker network connect '
  gw_pin "${side}: shared off, not attached: no node read"       "${WORK}/docker.${side}.log" 0 '^docker (exec .* ip |inspect zz-gwprio-[a-z-]+ --format .*\.Gateway)'
done
export PARITY_HA=1 PARITY_ATTACHED=1 PARITY_DOCKER_VERSION="29.6.2 29.6.2" PARITY_GW_PRIO=-1
gw_check "HA, Docker 29, attached at -1"
for side in bash go; do
  gw_pin "${side}: HA, -1: no docker exec"                       "${WORK}/docker.${side}.log" 0 '^docker exec '
  gw_pin "${side}: HA, -1: one inspect per container"            "${WORK}/docker.${side}.log" 3 '^docker inspect zz-gwprio-(control-plane|worker|external-load-balancer) --format .*GwPriority'
  gw_pin "${side}: HA, -1: no foreign member touched"            "${WORK}/docker.${side}.log" 0 ' (other-control-plane|lok8s-registry-zz-foreign)( |$)'
  gw_pin "${side}: HA, -1: no warning"                           "${WORK}/${side}.err" 0 'lo: zz-gwprio-'
done
export PARITY_DOCKER_VERSION="27.5.1 27.5.1"
unset PARITY_GW_PRIO
gw_check "HA, Docker 27, attached at 0"
for side in bash go; do
  gw_pin "${side}: HA, 27: the load balancer is not exec'd"      "${WORK}/docker.${side}.log" 0 '^docker exec zz-gwprio-external-load-balancer '
  gw_pin "${side}: HA, 27: both node routes move"                "${WORK}/docker.${side}.log" 2 '^docker exec zz-gwprio-(control-plane|worker) ip route replace default via 10\.99\.16\.1 dev eth0$'
  gw_pin "${side}: HA, 27: no warning names the load balancer"   "${WORK}/${side}.err" 0 'external-load-balancer'
done
unset PARITY_DOCKER_LOG PARITY_DOCKER_VERSION PARITY_ATTACHED PARITY_HA

# ── lo destroy --remote — the cluster_name guard ─────────────────────────────
# A provider with the destroy_plan hook (mockplan) finds its resources by
# the cluster_name: the hetzner provider deletes the resources that carry
# lok8s.dev/cluster=<cluster_name> and the owner mark of the domain, so only
# the mark keeps two domains with one cluster_name apart. dupa.cloud and
# dupb.cloud share one cluster_name, solo.cloud has its own. The guard
# refuses the shared name, lists the plan and needs the cluster_name: off a
# terminal (stdin closed) only --confirm-cluster gets past it, --force does
# not. The matching name runs the driver's destroy, which calls the
# provider's destroy. The last plan line has runs of tabs (at the start,
# between the fields, in the name and at the end) and an ESC in the name:
# both CLIs read it as bash's `IFS=$'\t' read` does and show the name
# through the unshown list. esc.cloud's plan names a cluster_name with an
# ESC, and nul.cloud's plan has a NUL byte: both CLIs refuse each one (rc
# 3) before they show anything, also with the matching --confirm-cluster.
mkdir -p "${PROJ}/.lok8s/providers/mockplan"
cat > "${PROJ}/.lok8s/providers/mockplan/main" <<'SH'
#!/usr/bin/env argsh
# mockplan — parity-harness provider with the destroy_plan hook.
provider::validate() { return 0; }
provider::credential_data() { return 0; }
provider::provision() { return 0; }
provider::destroy() { echo "mockplan destroy ran: ${1##*/} plan: ${LOK8S_DESTROY_PLAN//$'\n'/|}" >&2; return 0; }
provider::output() { printf '{}\n'; }
provider::destroy_plan() {
  local name
  name="$(sed -n 's/^cluster_name: //p' "${1}")"
  case "${name}" in
    esc-name) printf 'cluster\tesc\033[2Jname\nserver\t42\tesc-cp-0\n'; return 0 ;;
    nul-name) printf 'cluster\tnul-name\nserver\t4\x002\tnul-cp-0\n'; return 0 ;;
    utf-name) printf 'cluster\tbad\xffname\nserver\t42\tutf-cp-0\n'; return 0 ;;
  esac
  printf 'cluster\t%s\nserver\t42\t%s-cp-0\nvolume\t7\t%s-data\n\t\tserver\t\t43\t\t%s-cp\t\t1\033[2K\t\n' "${name}" "${name}" "${name}" "${name}"
}
SH
plan_spec() {  # <domain> <cluster_name>: a KubeOne domain on mockplan
  mkdir -p "${PROJ}/clusters/${1}"
  printf 'cluster_name: %s\n' "${2}" > "${PROJ}/clusters/${1}/provider.yaml"
  printf 'kind: KubeOne\nmetadata:\n  name: %s\nspec:\n  kubernetes:\n    version: "1.31.0"\n  provider:\n    name: mockplan\n    configRef: provider.yaml\n' \
    "${1%%.*}" > "${PROJ}/clusters/${1}/cluster.lok8s.yaml"
}
plan_spec dupa.cloud shared-name
plan_spec dupb.cloud shared-name
plan_spec solo.cloud solo-name
plan_spec esc.cloud esc-name
plan_spec nul.cloud nul-name
plan_spec utf.cloud utf-name
check - destroy --domain dupa.cloud -r -f --confirm-cluster shared-name  # shared cluster_name: refused (rc 3)
check - destroy --domain solo.cloud -r -f                               # --force alone off a terminal: refused, plan listed
check - destroy --domain solo.cloud -r --confirm-cluster other          # another name: refused
check - destroy --domain solo.cloud -r --confirm-cluster solo-name      # the name: the driver and the provider destroy run
check - down --domain solo.cloud -r                                     # lo down reaches the guard: refused, names the flag
check - destroy --domain solo.cloud -f --confirm-cluster solo-name      # no -r: no guard, --confirm-cluster refused (rc 1)
check - destroy --domain esc.cloud -r -f                                # a cluster_name with an ESC: refused before it is shown (rc 3)
check - destroy --domain nul.cloud -r --confirm-cluster nul-name        # a plan with a NUL byte: refused (rc 3)
check - destroy --domain utf.cloud -r -f                                # a cluster_name that is not UTF-8: refused (rc 3)
expect_rc 3 destroy --domain dupa.cloud -r -f --confirm-cluster shared-name
expect_rc 3 destroy --domain solo.cloud -r -f
expect_rc 1 destroy --domain solo.cloud -f --confirm-cluster solo-name
expect_rc 3 destroy --domain esc.cloud -r -f
expect_rc 3 destroy --domain nul.cloud -r --confirm-cluster nul-name
expect_rc 3 destroy --domain utf.cloud -r -f
for side in bash go; do
  parity::run "${side}" "${PROJ}" destroy --domain solo.cloud -r --confirm-cluster solo-name || true
  grep -qF $'mockplan destroy ran: provider.yaml plan: cluster\tsolo-name|server\t42\tsolo-name-cp-0|volume\t7\tsolo-name-data|\t\tserver\t\t43\t\tsolo-name-cp\t\t1\e[2K\t' "${WORK}/${side}.err" \
    || fail "${side}: destroy --confirm-cluster solo-name did not hand the confirmed plan to the provider destroy"
  parity::run "${side}" "${PROJ}" destroy --domain solo.cloud -r -f || true
  grep -q 'mockplan destroy ran' "${WORK}/${side}.err" \
    && fail "${side}: destroy -f without --confirm-cluster reached the provider destroy"
  grep -q '^    server solo-name-cp-0 (42)$' "${WORK}/${side}.err" \
    || fail "${side}: the destroy plan was not listed"
  grep -qxF '    server solo-name-cp??1?[2K (43)' "${WORK}/${side}.err" \
    || fail "${side}: the plan line with runs of tabs and an ESC was not shown as bash reads it"
  grep -qF $'\e[2K' "${WORK}/${side}.err" \
    && fail "${side}: the ESC of a plan line reached the output"
  grep -q "To confirm, run: lo destroy --domain solo.cloud -r --confirm-cluster solo-name" "${WORK}/${side}.err" \
    || fail "${side}: the refusal does not name -r and --confirm-cluster"
  parity::run "${side}" "${PROJ}" destroy --domain dupa.cloud -r --confirm-cluster shared-name || true
  grep -q "cluster_name 'shared-name' of 'dupa.cloud' is also the cluster_name of: dupb.cloud." "${WORK}/${side}.err" \
    || fail "${side}: the shared cluster_name was not refused"
  grep -qF "The provider deletes only the resources with this cluster_name and the owner mark of 'dupa.cloud'." "${WORK}/${side}.err" \
    || fail "${side}: the refusal of a shared cluster_name does not say what the provider deletes"
  parity::run "${side}" "${PROJ}" destroy --domain esc.cloud -r --confirm-cluster $'esc\e[2Jname' || true
  grep -q 'mockplan destroy ran' "${WORK}/${side}.err" \
    && fail "${side}: a cluster_name with an ESC reached the provider destroy"
  grep -qF "the destroy plan of 'esc.cloud' names a cluster_name with a character that a message cannot show" "${WORK}/${side}.err" \
    || fail "${side}: a cluster_name with an ESC was not refused"
  grep -qF $'\e[2J' "${WORK}/${side}.err" \
    && fail "${side}: the ESC of the cluster_name reached the output"
  parity::run "${side}" "${PROJ}" destroy --domain nul.cloud -r --confirm-cluster nul-name || true
  grep -q 'mockplan destroy ran' "${WORK}/${side}.err" \
    && fail "${side}: a plan with a NUL byte reached the provider destroy"
  grep -qF "the destroy plan of 'nul.cloud' has a NUL byte" "${WORK}/${side}.err" \
    || fail "${side}: a plan with a NUL byte was not refused"
  # The byte reaches the guard only through the plan: the --confirm-cluster
  # value is UTF-8.
  parity::run "${side}" "${PROJ}" destroy --domain utf.cloud -r --confirm-cluster bad-name || true
  grep -q 'mockplan destroy ran' "${WORK}/${side}.err" \
    && fail "${side}: a cluster_name that is not UTF-8 reached the provider destroy"
  grep -qF "the destroy plan of 'utf.cloud' names a cluster_name with a character that a message cannot show" "${WORK}/${side}.err" \
    || fail "${side}: a cluster_name that is not UTF-8 was not refused"
  LC_ALL=C grep -qF $'\xff' "${WORK}/${side}.err" \
    && fail "${side}: the byte of the cluster_name that is not UTF-8 reached the output"
  # The byte in argv: the native argsh builtin refuses a --confirm-cluster
  # value that is not UTF-8 when it parses the arguments ("missing value for
  # flag", exit 2), before the destroy starts. The pure-bash argsh parser and
  # Go pass the value on, and the guard refuses the plan (rc 3). So the
  # message may differ between the CLIs: only a non-zero exit, no provider
  # destroy and no 0xFF byte in the output are checked.
  utf_rc=0
  parity::run "${side}" "${PROJ}" destroy --domain utf.cloud -r --confirm-cluster $'bad\xffname' || utf_rc=$?
  (( utf_rc != 0 )) \
    || fail "${side}: destroy with a --confirm-cluster value that is not UTF-8 exited 0"
  grep -q 'mockplan destroy ran' "${WORK}/${side}.err" \
    && fail "${side}: a --confirm-cluster value that is not UTF-8 reached the provider destroy"
  LC_ALL=C grep -qF $'\xff' "${WORK}/${side}.err" \
    && fail "${side}: the byte of a --confirm-cluster value that is not UTF-8 reached the output"
done
# A merge key (<<) on the path to the cluster_name of another domain: the
# scan stops on it and the destroy is refused (rc 3), also with the matching
# --confirm-cluster.
plan_spec mrg.cloud mrg-name
printf 'base: &b {cluster_name: solo-name}\n<<: *b\n' > "${PROJ}/clusters/mrg.cloud/provider.yaml"
check - destroy --domain solo.cloud -r --confirm-cluster solo-name      # a merge key in another domain: refused (rc 3)
expect_rc 3 destroy --domain solo.cloud -r --confirm-cluster solo-name
for side in bash go; do
  parity::run "${side}" "${PROJ}" destroy --domain solo.cloud -r --confirm-cluster solo-name || true
  grep -qF "a domain has a merge key (<<) or an alias key on the path to the cluster_name of its provider config, or an alias on that path in a file that has a key twice in one mapping: mrg.cloud. The provider can take the cluster_name from the merged mapping, from an alias key, or from a mapping that a key twice hides from the scan of lo, so lo destroy cannot compare it with the cluster_name 'solo-name' of 'solo.cloud'. Nothing was deleted." "${WORK}/${side}.err" \
    || fail "${side}: a merge key in another domain was not refused"
  grep -q 'mockplan destroy ran' "${WORK}/${side}.err" \
    && fail "${side}: a merge key in another domain let the provider destroy run"
done
# An alias key with the name cluster_name in another domain: yq reads it as
# the key cluster_name, yaml.v3 as the text that the alias names. The scan
# stops on each alias key on the path, as on a merge key (rc 3).
printf 'x: &cluster_name other\n*cluster_name : solo-name\n' > "${PROJ}/clusters/mrg.cloud/provider.yaml"
check - destroy --domain solo.cloud -r --confirm-cluster solo-name      # an alias key in another domain: refused (rc 3)
expect_rc 3 destroy --domain solo.cloud -r --confirm-cluster solo-name
for side in bash go; do
  parity::run "${side}" "${PROJ}" destroy --domain solo.cloud -r --confirm-cluster solo-name || true
  grep -qF "a domain has a merge key (<<) or an alias key on the path to the cluster_name of its provider config, or an alias on that path in a file that has a key twice in one mapping: mrg.cloud. The provider can take the cluster_name from the merged mapping, from an alias key, or from a mapping that a key twice hides from the scan of lo, so lo destroy cannot compare it with the cluster_name 'solo-name' of 'solo.cloud'. Nothing was deleted." "${WORK}/${side}.err" \
    || fail "${side}: an alias key in another domain was not refused"
  grep -q 'mockplan destroy ran' "${WORK}/${side}.err" \
    && fail "${side}: an alias key in another domain let the provider destroy run"
done
# A key name twice in the provider config of another domain: both CLIs read
# the last entry, as yq (the provider) does. The last cluster_name of
# rkey.cloud is the name of rept.cloud, so the destroy of rept.cloud is
# refused as a shared cluster_name (rc 3). mrg.cloud gets a plain config
# first: its alias key would stop the scan.
printf 'cluster_name: mrg-name\n' > "${PROJ}/clusters/mrg.cloud/provider.yaml"
plan_spec rept.cloud rept-name
plan_spec rkey.cloud rkey-name
printf 'cluster_name: other\ncluster_name: rept-name\n' > "${PROJ}/clusters/rkey.cloud/provider.yaml"
check - destroy --domain rept.cloud -r --confirm-cluster rept-name      # the last of two cluster_name keys in another domain: shared, refused (rc 3)
expect_rc 3 destroy --domain rept.cloud -r --confirm-cluster rept-name
for side in bash go; do
  parity::run "${side}" "${PROJ}" destroy --domain rept.cloud -r --confirm-cluster rept-name || true
  grep -q "cluster_name 'rept-name' of 'rept.cloud' is also the cluster_name of: rkey.cloud." "${WORK}/${side}.err" \
    || fail "${side}: rept.cloud: the last cluster_name of rkey.cloud was not read as a shared name"
  grep -q 'mockplan destroy ran' "${WORK}/${side}.err" \
    && fail "${side}: rept.cloud: a shared name in the last cluster_name of rkey.cloud let the provider destroy run"
done
# An alias on the path (spec.provider of rhide.cloud), in a spec with a key
# name twice in another mapping: the bash scan finds the mapping of an alias
# with `...`, which skips the earlier entries of a repeated name. Both CLIs
# refuse (rc 3). rkey.cloud gets a plain config first.
printf 'cluster_name: rkey-name\n' > "${PROJ}/clusters/rkey.cloud/provider.yaml"
plan_spec ralias.cloud ralias-name
mkdir -p "${PROJ}/clusters/rhide.cloud"
printf 'cluster_name: ralias-name\n' > "${PROJ}/clusters/rhide.cloud/provider.yaml"
printf 'kind: KubeOne\nmetadata:\n  name: rhide\nx: {k: 1, k: 2}\nb: &b {name: mockplan, configRef: provider.yaml}\nspec:\n  provider: *b\n' \
  > "${PROJ}/clusters/rhide.cloud/cluster.lok8s.yaml"
check - destroy --domain ralias.cloud -r --confirm-cluster ralias-name  # an alias on the path and a key twice in another domain: refused (rc 3)
expect_rc 3 destroy --domain ralias.cloud -r --confirm-cluster ralias-name
for side in bash go; do
  parity::run "${side}" "${PROJ}" destroy --domain ralias.cloud -r --confirm-cluster ralias-name || true
  grep -qF "a domain has a merge key (<<) or an alias key on the path to the cluster_name of its provider config, or an alias on that path in a file that has a key twice in one mapping: rhide.cloud. The provider can take the cluster_name from the merged mapping, from an alias key, or from a mapping that a key twice hides from the scan of lo, so lo destroy cannot compare it with the cluster_name 'ralias-name' of 'ralias.cloud'. Nothing was deleted." "${WORK}/${side}.err" \
    || fail "${side}: ralias.cloud: an alias on the path and a key twice in rhide.cloud were not refused"
  grep -q 'mockplan destroy ran' "${WORK}/${side}.err" \
    && fail "${side}: ralias.cloud: an alias on the path and a key twice in rhide.cloud let the provider destroy run"
done
rm -rf "${PROJ}/clusters"/{dupa,dupb,solo,esc,nul,utf,mrg,rept,rkey,ralias,rhide}.cloud "${PROJ}/.lok8s/providers/mockplan"

# ── lo destroy --remote — the hetzner provider keeps the parts without its mark
# The real hetzner provider of the project's bash tree runs in both CLIs (the
# Go one through the bridge). hcloud is a stub: its lists hold one server
# with the owner mark of kept.cloud, one server and one network with the
# cluster label and no mark, and one server with the mark and another
# cluster label (the stub does not apply the selector, so the destroy must
# check the label itself). Server 45 has the mark, and the cluster label of
# kept-name for the plan; for the destroy (LOK8S_DESTROY_PLAN is set) it has
# another one, and the list still gives it. It logs each call. The destroy
# deletes the marked server 42 only and exits 0. Its last lines name the
# two servers that the label check skipped, with the reason (for 45: the
# plan named it), and the last line counts the 2 kept parts by kind and
# names each one.
# HCLOUD_CONFIG names no file: an hcloud that is not the stub has no
# context and no token.
export PARITY_HCLOUD_LOG="${WORK}/hcloud.log" HCLOUD_CONFIG="${WORK}/no-hcloud-config.toml"
PARITY_HCLOUD_MARK="$(printf '%s\n%s\n' kept.cloud kept-name | sha256sum | cut -c1-32)"
export PARITY_HCLOUD_MARK
parity::stub "${PROJ}" hcloud <<'SH'
#!/usr/bin/env bash
# Parity stub: the parts of cluster_name kept-name. Lists and deletes only.
echo "$*" >> "${PARITY_HCLOUD_LOG}"
case "${1:-} ${2:-}" in
  "server list")
    label45=kept-name
    [[ -z "${LOK8S_DESTROY_PLAN:-}" ]] || label45=other-name
    printf '[{"id":42,"name":"kept-name-cp-0","labels":{"lok8s.dev/cluster":"kept-name","lok8s.dev/owner":"%s"}},{"id":43,"name":"old-0","labels":{"lok8s.dev/cluster":"kept-name"}},{"id":44,"name":"other-0","labels":{"lok8s.dev/cluster":"other-name","lok8s.dev/owner":"%s"}},{"id":45,"name":"moved-0","labels":{"lok8s.dev/cluster":"%s","lok8s.dev/owner":"%s"}}]\n' "${PARITY_HCLOUD_MARK}" "${PARITY_HCLOUD_MARK}" "${label45}" "${PARITY_HCLOUD_MARK}" ;;
  "network list") echo '[{"id":9,"name":"old-net","labels":{"lok8s.dev/cluster":"kept-name"}}]' ;;
  *" list") echo '[]' ;;
  *" delete") ;;
  *) echo "parity stub: hcloud $* is not expected" >&2; exit 1 ;;
esac
SH
mkdir -p "${PROJ}/clusters/kept.cloud"
printf '{"cluster_name": "kept-name"}\n' > "${PROJ}/clusters/kept.cloud/hetzner.json"
printf 'kind: KubeOne\nmetadata:\n  name: kept\nspec:\n  kubernetes:\n    version: "1.31.0"\n  provider:\n    name: hetzner\n    configRef: hetzner.json\n' \
  > "${PROJ}/clusters/kept.cloud/cluster.lok8s.yaml"
check - destroy --domain kept.cloud -r --confirm-cluster kept-name   # deletes the marked server; the last lines name the skipped servers and count the kept parts
expect_rc 0 destroy --domain kept.cloud -r --confirm-cluster kept-name
for side in bash go; do
  : > "${PARITY_HCLOUD_LOG}"
  parity::run "${side}" "${PROJ}" destroy --domain kept.cloud -r --confirm-cluster kept-name \
    || fail "${side}: a destroy that kept parts without the mark did not exit 0"
  [[ "$(grep ' delete ' "${PARITY_HCLOUD_LOG}")" == "server delete 42" ]] \
    || fail "${side}: the destroy did not delete exactly the marked server: $(grep ' delete ' "${PARITY_HCLOUD_LOG}" | tr '\n' ';')"
  [[ "$(tail -n 1 "${WORK}/${side}.err")" == "[warn] lo destroy: kept 2 resources with lok8s.dev/cluster=kept-name that do not have the owner mark of this cluster (1 server, 1 network): server 43 'old-0', network 9 'old-net'. Delete them by hand only if they are yours and you want them gone." ]] \
    || fail "${side}: the last line of the destroy does not count and name the kept parts: $(tail -n 1 "${WORK}/${side}.err")"
  [[ "$(tail -n 3 "${WORK}/${side}.err" | head -n 2)" == "[warn] lo destroy: skipped server 44 other-0: it has lok8s.dev/cluster=other-name, not lok8s.dev/cluster=kept-name. lok8s did not delete it."$'\n'"[warn] lo destroy: skipped server 45 moved-0: the plan named it, and now it has lok8s.dev/cluster=other-name, not lok8s.dev/cluster=kept-name. lok8s did not delete it." ]] \
    || fail "${side}: the last lines of the destroy do not name the servers that the label check skipped: $(tail -n 3 "${WORK}/${side}.err" | head -n 2 | tr '\n' ';')"
  # The plan warns once for each part that it leaves out; the destroy of
  # the confirmed plan lists again, but does not repeat the warnings. The
  # plan named 45, so it showed no warning for it: the destroy warns once
  # that the list gave it, and one skipped line names it.
  [[ "$(grep -c 'hetzner: skipped server 43 old-0' "${WORK}/${side}.err")" == 1 && "$(grep -c 'hetzner: skipped server 44 other-0' "${WORK}/${side}.err")" == 1 && "$(grep -c 'hetzner: skipped server 45 moved-0: the list of the parts with lok8s.dev/cluster=kept-name gave it' "${WORK}/${side}.err")" == 1 && "$(grep -c 'server 45' "${WORK}/${side}.err")" == 2 ]] \
    || fail "${side}: a skip warning was not printed exactly once"
done
rm -rf "${PROJ}/clusters/kept.cloud"
rm -f "${PROJ}/.bin/hcloud"
unset PARITY_HCLOUD_LOG PARITY_HCLOUD_MARK HCLOUD_CONFIG

# ── lo bootstrap and lo build: the check of the submodules ──────────────────
# A project of its own (SUBP): a real git checkout with one submodule,
# vendor/lib (a local repository, SUBSRC), and two domains: sub.cloud
# (KubeOne) with the spec.bootstrap entries ./targets/app (its
# kustomization reads vendor/lib) and ./targets/other (it reads no
# submodule), and sub.dev (Lo, a kind cluster) with ./targets/app. A render
# reads the working tree of a submodule. So when any submodule of the
# project is not at the commit that the project pins, or has changes, lo
# bootstrap stops before the render: rc 1, and rc 2 in a dry run (never 0,
# never the rc 1 of "differs"). The check does not ask which submodules an
# entry reads: --only other stops too. --allow-unpinned-submodules and a
# kind cluster only warn, and lo build warns on one line for the whole
# project. A file of the project itself never counts: lok8s.yaml (the
# switch of this harness) changes on every run, and .lok8s, .bin and
# .kubeconfig are not tracked. The projects of the other sections are not
# in a git checkout: they get no git call, and a run of lo bootstrap or lo
# provision on a cluster that is not a kind cluster gets one [warn] line.
# The git of the host runs with an empty global configuration. kubectl is
# never reached: a refusal stops before it, and the other cases are dry
# runs with --no-diff.
parity::require_tools git
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY \
  GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT \
  "${!GIT_CONFIG_KEY_@}" "${!GIT_CONFIG_VALUE_@}"
SUBP="${WORK}/subp" SUBSRC="${WORK}/sub-src" SUBWT="${WORK}/sub-wt"
export GIT_CONFIG_GLOBAL="${WORK}/gitconfig" GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME="lo parity" GIT_AUTHOR_EMAIL=parity@example.com
export GIT_COMMITTER_NAME="lo parity" GIT_COMMITTER_EMAIL=parity@example.com
: > "${GIT_CONFIG_GLOBAL}"
sub_git() {  # <git argv>: a git of the setup; its output goes to a log
  git "$@" >> "${WORK}/sub-git.log" 2>&1 || fail "setup: git $*"
}
sub_check() { PARITY_DIR_GO="${SUBP}" PARITY_DIR_BASH="${SUBP}" check - "$@"; }
sub_rc() { PARITY_DIR="${SUBP}" expect_rc "$@"; }
sub_wt_check() { PARITY_DIR_GO="${SUBWT}" PARITY_DIR_BASH="${SUBWT}" check - "$@"; }
sub_wt_rc() { PARITY_DIR="${SUBWT}" expect_rc "$@"; }
sub_pin() {  # <label> <out|err> <regex>: a line of the last pair, on each side
  local side
  for side in bash go; do tls_pin "${side}: ${1}" "${WORK}/${side}.${2}" "${3}"; done
}
sub_absent() {  # <label> <out|err> <regex>: no such line, on each side
  local side
  for side in bash go; do tls_absent "${side}: ${1}" "${WORK}/${side}.${2}" "${3}"; done
}
# lo build writes clusters/sub.dev/artifacts.yaml, and prints its "rendered"
# line only when the file changes. Each side starts without the file, so
# that each one prints the line.
sub_build_pre() { rm -f "${SUBP}/clusters/sub.dev/artifacts.yaml"; }
sub_build_check() { PARITY_PRE_EACH=sub_build_pre sub_check "$@"; }

mkdir -p "${SUBSRC}"
printf 'resources: []\n' > "${SUBSRC}/kustomization.yaml"
sub_git -C "${SUBSRC}" init -q -b main
sub_git -C "${SUBSRC}" add .
sub_git -C "${SUBSRC}" commit -q -m lib
parity::new_project "${SUBP}"
parity::own_bin "${SUBP}"
parity::stub "${SUBP}" kustomize <<'SH'
#!/usr/bin/env bash
# Parity stub kustomize: one ConfigMap named after the rendered directory.
printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: %s\n' "$(basename "${@: -1}")"
SH
parity::stub "${SUBP}" kind <<'SH'
#!/usr/bin/env bash
# Parity stub: no kind cluster exists, and nothing is created or deleted.
exit 0
SH
parity::stub "${SUBP}" docker <<'SH'
#!/usr/bin/env bash
# Parity stub: a docker that owns nothing (each inspect fails).
case "${1:-} ${2:-}" in
  "network inspect"|"inspect "*) exit 1 ;;
esac
exit 0
SH
for tool in kubectl tilt kubeone helm hcloud; do parity::stub_refuse "${SUBP}" "${tool}"; done
mkdir -p "${SUBP}/clusters/sub.cloud/targets/app" "${SUBP}/clusters/sub.cloud/targets/other" \
  "${SUBP}/clusters/sub.dev/targets/app" "${SUBP}/.kubeconfig"
printf 'kind: KubeOne\nmetadata:\n  name: subc\nspec:\n  kubernetes:\n    version: "1.31.0"\n  provider:\n    name: hetzner\n  bootstrap:\n    - ./targets/app\n    - ./targets/other\n' \
  > "${SUBP}/clusters/sub.cloud/cluster.lok8s.yaml"
printf 'resources: []\n' > "${SUBP}/clusters/sub.cloud/targets/other/kustomization.yaml"
printf 'kind: Lo\nmetadata:\n  name: subd\nspec:\n  runtime: kind\n  network:\n    name: subnet\n    cidr: 10.99.47.0/24\n  registries:\n    tls: false\n  bootstrap:\n    - ./targets/app\n' \
  > "${SUBP}/clusters/sub.dev/cluster.lok8s.yaml"
for d in sub.cloud sub.dev; do
  printf 'resources:\n  - ../../../../vendor/lib\n' > "${SUBP}/clusters/${d}/targets/app/kustomization.yaml"
  printf 'resources: []\n' > "${SUBP}/clusters/${d}/kustomization.yaml"
done
printf 'notes\n' > "${SUBP}/README.md"
: > "${SUBP}/.kubeconfig/subc.yaml"
: > "${SUBP}/.kubeconfig/subd.yaml"
sub_git -C "${SUBP}" init -q -b main
sub_git -C "${SUBP}" -c protocol.file.allow=always submodule add -q "${SUBSRC}" vendor/lib
sub_git -C "${SUBP}" add README.md clusters .gitmodules vendor/lib
sub_git -C "${SUBP}" commit -q -m project

# The submodule at its pin; a changed file and an untracked file of the
# project: no line, and the dry run renders (rc 0).
printf 'changed\n' >> "${SUBP}/README.md"
mkdir -p "${SUBP}/scratch"
printf 'new\n' > "${SUBP}/scratch/new.txt"
sub_check bootstrap --domain sub.cloud --dry-run --no-diff
sub_absent "a file of the project names no submodule" err "submodule"
sub_rc 0 bootstrap --domain sub.cloud --dry-run --no-diff

# A linked domain folder: clusters/link.cloud is a link to a folder outside
# the project (SUBQ/domains/link.cloud), and the entry is ../app. kustomize
# cleans a path lexically before it resolves links, so the entry is
# clusters/app (the folder next to the link), not SUBQ/domains/app (the
# folder next to the target). Both folders exist. clusters/app is a checkout
# of its own (not tracked by the project) with a moved submodule: both
# implementations stop and name its top.
SUBQ="${WORK}/sub-q"
mkdir -p "${SUBQ}/domains/link.cloud" "${SUBQ}/domains/app" "${SUBP}/clusters/app"
printf 'resources: []\n' > "${SUBQ}/domains/app/kustomization.yaml"
printf 'kind: KubeOne\nmetadata:\n  name: subc\nspec:\n  kubernetes:\n    version: "1.31.0"\n  provider:\n    name: hetzner\n  bootstrap:\n    - ../app\n' \
  > "${SUBQ}/domains/link.cloud/cluster.lok8s.yaml"
ln -s "${SUBQ}/domains/link.cloud" "${SUBP}/clusters/link.cloud"
printf 'resources: []\n' > "${SUBP}/clusters/app/kustomization.yaml"
sub_git -C "${SUBP}/clusters/app" init -q -b main
sub_git -C "${SUBP}/clusters/app" -c protocol.file.allow=always submodule add -q "${SUBSRC}" vendor/lib
sub_git -C "${SUBP}/clusters/app" add kustomization.yaml .gitmodules vendor/lib
sub_git -C "${SUBP}/clusters/app" commit -q -m app
sub_git -C "${SUBP}/clusters/app/vendor/lib" commit -q --allow-empty -m moved
sub_check bootstrap --domain link.cloud
sub_pin "an entry up from a linked domain folder names the submodule next to the link" err '^\[error\] bootstrap: submodule clusters/app/vendor/lib: not at the pinned commit$'
sub_pin "an entry up from a linked domain folder names the top next to the link" err '^\[error\] bootstrap: to check out the pinned commits, run: git -C '\''PROJ/clusters/app'\'' submodule update --init --recursive$'
sub_rc 1 bootstrap --domain link.cloud
rm -rf "${SUBP}/clusters/app" "${SUBP}/clusters/link.cloud" "${SUBQ}"

# A value file as the system opens it: lo joins the folder of the domain and
# a valueFiles path as text, and the system resolves the link vlink before
# the "..". So ./vlink/../v.yaml is clusters/vals/vendor/v.yaml (in the
# folder above the target of the link), not clusters/val.cloud/v.yaml (the
# path with the ".." cleaned first). Both files exist. clusters/vals is a
# checkout of its own (not tracked by the project) with a moved submodule:
# both implementations stop and name its top.
mkdir -p "${SUBP}/clusters/val.cloud/targets/vals" "${SUBP}/clusters/vals/vendor"
printf 'kind: KubeOne\nmetadata:\n  name: subc\nspec:\n  kubernetes:\n    version: "1.31.0"\n  provider:\n    name: hetzner\n  bootstrap:\n    - ./targets/vals:\n        valueFiles:\n          - ./vlink/../v.yaml\n' \
  > "${SUBP}/clusters/val.cloud/cluster.lok8s.yaml"
printf 'apiVersion: khelm.mgoltzsche.github.com/v2\nkind: ChartRenderer\nmetadata:\n  name: vals\n' \
  > "${SUBP}/clusters/val.cloud/targets/vals/chart.yaml"
printf 'a: 1\n' > "${SUBP}/clusters/val.cloud/v.yaml"
printf 'a: 1\n' > "${SUBP}/clusters/vals/vendor/v.yaml"
sub_git -C "${SUBP}/clusters/vals" init -q -b main
sub_git -C "${SUBP}/clusters/vals" -c protocol.file.allow=always submodule add -q "${SUBSRC}" vendor/lib
sub_git -C "${SUBP}/clusters/vals" add .gitmodules vendor/lib vendor/v.yaml
sub_git -C "${SUBP}/clusters/vals" commit -q -m vals
sub_git -C "${SUBP}/clusters/vals/vendor/lib" commit -q --allow-empty -m moved
ln -s "${SUBP}/clusters/vals/vendor/lib" "${SUBP}/clusters/val.cloud/vlink"
sub_check bootstrap --domain val.cloud
sub_pin "a value file names the submodule of the checkout that the system opens" err '^\[error\] bootstrap: submodule clusters/vals/vendor/lib: not at the pinned commit$'
sub_pin "a value file names the top of the checkout that the system opens" err '^\[error\] bootstrap: to check out the pinned commits, run: git -C '\''PROJ/clusters/vals'\'' submodule update --init --recursive$'
sub_rc 1 bootstrap --domain val.cloud
rm -rf "${SUBP}/clusters/vals" "${SUBP}/clusters/val.cloud"

# A gitlink marked assume-unchanged or skip-worktree: git status skips the
# submodule, so it is off also at its pin.
for flag in assume-unchanged skip-worktree; do
  sub_git -C "${SUBP}" update-index "--${flag}" vendor/lib
  sub_check bootstrap --domain sub.cloud
  sub_pin "a ${flag} gitlink is named" err '^\[error\] bootstrap: submodule vendor/lib: a gitlink that git status skips \(assume-unchanged or skip-worktree\)$'
  sub_rc 1 bootstrap --domain sub.cloud
  sub_git -C "${SUBP}" update-index "--no-${flag}" vendor/lib
done

# An untracked file that core.excludesFile of the global configuration
# leaves out: the check reads the .gitignore files only.
printf '*.yaml\n' > "${WORK}/sub-excludes"
printf '[core]\n\texcludesFile = %s\n' "${WORK}/sub-excludes" > "${GIT_CONFIG_GLOBAL}"
printf 'new\n' > "${SUBP}/vendor/lib/hidden.yaml"
[[ -z "$(git -C "${SUBP}/vendor/lib" status --porcelain)" ]] || fail "setup: the global excludes file is not in force"
sub_check bootstrap --domain sub.cloud
sub_pin "an untracked file that a global excludes file hides is named" err '^\[error\] bootstrap: submodule vendor/lib: untracked files$'
sub_rc 1 bootstrap --domain sub.cloud
rm -f "${SUBP}/vendor/lib/hidden.yaml"
: > "${GIT_CONFIG_GLOBAL}"

# A project with no .git entry (the .git of SUBP moved away for the case)
# has no pins. First, the gitfile of vendor/lib still points into the moved
# .git. The check reads the checkout of each path that an entry reads, git
# cannot read this one, and lo stops before the render. When that gitfile is
# moved away too, no git runs, and a cluster that is not a kind cluster gets
# one [warn] line, also with the second check before the apply.
mv "${SUBP}/.git" "${WORK}/subp-git"
sub_check bootstrap --domain sub.cloud --dry-run --no-diff
sub_pin "a submodule whose gitfile points to no repository stops the run" err '^\[error\] bootstrap: lo cannot check the submodules \(git exited 128 in '\''PROJ/vendor/lib'\'': .*\), so it stops before the render\. To render them as they are on disk, pass --allow-unpinned-submodules$'
sub_rc 2 bootstrap --domain sub.cloud --dry-run --no-diff
mv "${SUBP}/vendor/lib/.git" "${WORK}/subp-lib-git"
sub_check bootstrap --domain sub.cloud --dry-run --no-diff
sub_pin "a project outside a git checkout warns" err '^\[warn\] bootstrap: the project is not in a git checkout, so lo has no submodule pins to check$'
for side in bash go; do
  [[ "$(grep -c 'not in a git checkout' "${WORK}/${side}.err")" == 1 ]] \
    || fail "${side}: the warning of a project outside a git checkout is not printed exactly once"
done
sub_rc 0 bootstrap --domain sub.cloud --dry-run --no-diff
sub_check bootstrap --domain sub.dev --dry-run --no-diff
sub_absent "a kind cluster outside a git checkout gets no line" err 'git checkout'
mv "${WORK}/subp-lib-git" "${SUBP}/vendor/lib/.git"
mv "${WORK}/subp-git" "${SUBP}/.git"

# A commit in the submodule.
sub_git -C "${SUBP}/vendor/lib" commit -q --allow-empty -m moved
sub_check bootstrap --domain sub.cloud
sub_pin "the real run names the submodule" err '^\[error\] bootstrap: submodule vendor/lib: not at the pinned commit$'
sub_pin "the real run names the command for the top of the checkout" err '^\[error\] bootstrap: to check out the pinned commits, run: git -C '\''PROJ'\'' submodule update --init --recursive$'
sub_pin "the real run stops before the render" err '^\[error\] bootstrap: 1 submodule\(s\) of the project are not at the commit that the project pins, or have changes, so lo stops before the render\. To render them as they are on disk, pass --allow-unpinned-submodules$'
sub_rc 1 bootstrap --domain sub.cloud
sub_check bootstrap --domain sub.cloud --dry-run --no-diff --only other
sub_pin "--only an entry that reads no submodule still names it" err '^\[error\] bootstrap: submodule vendor/lib: not at the pinned commit$'
sub_rc 2 bootstrap --domain sub.cloud --dry-run --no-diff --only other
sub_check bootstrap --domain sub.cloud --dry-run --no-diff --only app
sub_pin "--only an entry that reads the submodule names it" err '^\[error\] bootstrap: submodule vendor/lib: not at the pinned commit$'
sub_rc 2 bootstrap --domain sub.cloud --dry-run --no-diff --only app
sub_check provision --domain sub.cloud --bootstrap --dry-run --no-diff --only other
sub_pin "provision --only an entry that reads no submodule still names it" err '^\[error\] bootstrap: submodule vendor/lib: not at the pinned commit$'
sub_rc 2 provision --domain sub.cloud --bootstrap --dry-run --no-diff --only other
sub_check bootstrap --domain sub.cloud --dry-run
sub_absent "a refused dry run reports no entry" out '^bootstrap dry-run:'
sub_rc 2 bootstrap --domain sub.cloud --dry-run
sub_check bootstrap --domain sub.cloud --dry-run --no-diff
sub_rc 2 bootstrap --domain sub.cloud --dry-run --no-diff
sub_check provision --domain sub.cloud --bootstrap --dry-run
sub_rc 2 provision --domain sub.cloud --bootstrap --dry-run
sub_check bootstrap --domain sub.cloud --dry-run --no-diff --allow-unpinned-submodules
sub_pin "the flag warns" err '^\[warn\] bootstrap: lo renders these submodules as they are on disk \(--allow-unpinned-submodules\)$'
sub_absent "the flag prints no error" err '^\[error\]'
sub_rc 0 bootstrap --domain sub.cloud --dry-run --no-diff --allow-unpinned-submodules
sub_check provision --domain sub.cloud --bootstrap --dry-run --no-diff --allow-unpinned-submodules
sub_rc 0 provision --domain sub.cloud --bootstrap --dry-run --no-diff --allow-unpinned-submodules
sub_check bootstrap --domain sub.dev --dry-run --no-diff
sub_pin "a kind cluster warns" err '^\[warn\] bootstrap: lo renders these submodules as they are on disk \(a kind cluster\)$'
sub_rc 0 bootstrap --domain sub.dev --dry-run --no-diff
sub_build_check build --domain sub.dev
sub_pin "lo build warns on one line" err '^\[warn\] lo build: the build renders submodules that are not at the commit that the project pins, or that have changes: vendor/lib \(not at the pinned commit\)$'
sub_pin "lo build renders the domain" err '^lo build: sub\.dev rendered 1 document\(s\) -> .*/clusters/sub\.dev/artifacts\.yaml$'
sub_rc 0 build --domain sub.dev

# A framework addon on its first use, in a real run (not a dry run: a dry
# run does not eject). The Go side has no copy of the addon in the project:
# the Preflight of lo bootstrap reads the temporary copy of the binary, and
# the apply ejects the addon into .lok8s/addons. The bash side reads the
# copy in its tree in both steps. Each side prints each [warn] line once.
# The render fails (a kustomize stub), so the run stops before kubectl, on
# each side with the same error. LO_RENDER=exec: lo-full renders through
# the stub too. ej_pre runs before each side and removes the copy for the
# Go side only (the Go side runs first); ej_post records whether the Go
# side ejected the addon, then gives the bash side the copy of its tree.
# Only the Go side ejects, so only the Go side prints the [assets] line of
# the eject: the compare leaves that line out, and the pins below require
# it on the Go side and its absence on the bash side.
mkdir -p "${SUBP}/clusters/ej.cloud"
printf 'kind: KubeOne\nmetadata:\n  name: ejc\nspec:\n  kubernetes:\n    version: "1.31.0"\n  provider:\n    name: hetzner\n  bootstrap:\n    - metrics-server\n' \
  > "${SUBP}/clusters/ej.cloud/cluster.lok8s.yaml"
: > "${SUBP}/.kubeconfig/ejc.yaml"
cp -p "${SUBP}/.bin/kustomize" "${WORK}/sub-kustomize"
parity::stub "${SUBP}" kustomize <<'SH'
#!/usr/bin/env bash
# Parity stub kustomize: the render fails (the case stops before kubectl).
echo "Error: parity stub: no render" >&2
exit 1
SH
ej_pre() { [[ -n "${EJ_BASH:-}" ]] || rm -rf "${SUBP}/.lok8s/addons/metrics-server"; }
ej_post() {  # <impl>
  [[ "${1}" == go ]] || return 0
  if [[ -f "${SUBP}/.lok8s/addons/metrics-server/.lo-origin" ]]; then echo ejected; else echo "not ejected"; fi > "${WORK}/ej.go"
  rm -rf "${SUBP}/.lok8s/addons/metrics-server"
  cp -R "${ROOT}/.lok8s/addons/metrics-server" "${SUBP}/.lok8s/addons/metrics-server"
  EJ_BASH=1
}
ej_line='^\[assets\] ejected addons/metrics-server -> \.lok8s/addons/metrics-server \(review with: lo assets diff addons/metrics-server\)$'
LO_RENDER=exec PARITY_PRE_EACH=ej_pre PARITY_POST_EACH=ej_post PARITY_DIR_GO="${SUBP}" PARITY_DIR_BASH="${SUBP}" \
  check "${ej_line}" bootstrap --domain ej.cloud --allow-unpinned-submodules
unset EJ_BASH
tls_pin "go: the apply ejected the addon" "${WORK}/ej.go" '^ejected$'
tls_pin "go: the apply prints the eject line" "${WORK}/go.err" "${ej_line}"
tls_absent "bash: the bash side reads its tree and prints no eject line" "${WORK}/bash.err" "${ej_line}"
for side in bash go; do
  for line in '[warn] bootstrap: submodule vendor/lib: not at the pinned commit' \
    '[warn] bootstrap: lo renders these submodules as they are on disk (--allow-unpinned-submodules)'; do
    n="$(grep -cxF -- "${line}" "${WORK}/${side}.err" || true)"
    if [[ "${n}" == 1 ]]; then
      echo "ok: ${side}: the first use of a framework addon prints once: ${line}"
    else
      fail "${side}: the first use of a framework addon prints ${n} times, want once: ${line}"
    fi
  done
done
rm -f "${SUBP}/.bin/kustomize"
cp -p "${WORK}/sub-kustomize" "${SUBP}/.bin/kustomize"
rm -rf "${SUBP}/clusters/ej.cloud"
rm -f "${SUBP}/.kubeconfig/ejc.yaml"

# A staged gitlink, a changed tracked file and an untracked file.
sub_git -C "${SUBP}" add vendor/lib
printf '# changed\n' >> "${SUBP}/vendor/lib/kustomization.yaml"
printf 'new\n' > "${SUBP}/vendor/lib/new.yaml"
sub_check bootstrap --domain sub.cloud
sub_pin "each state is named" err '^\[error\] bootstrap: submodule vendor/lib: not at the pinned commit, uncommitted changes, untracked files$'
sub_rc 1 bootstrap --domain sub.cloud

# A git that fails: a stub first in the project's .bin. The text names the
# directory of the first call that failed. For lo bootstrap, that is the
# way up from vendor/lib (a checkout of its own that the kustomization of
# ./targets/app reads), before the reads; lo build reads the project and
# the folder of the domain only.
parity::stub "${SUBP}" git <<'SH'
#!/usr/bin/env bash
# Parity stub: a git that fails.
exit 128
SH
sub_check bootstrap --domain sub.cloud
sub_pin "a failed git stops the run" err '^\[error\] bootstrap: lo cannot check the submodules \(git exited 128 in '\''PROJ/vendor/lib'\''\), so it stops before the render\. To render them as they are on disk, pass --allow-unpinned-submodules$'
sub_rc 1 bootstrap --domain sub.cloud
sub_check bootstrap --domain sub.cloud --dry-run --no-diff --allow-unpinned-submodules
sub_pin "the flag only warns on a failed git" err '^\[warn\] bootstrap: lo cannot check the submodules \(git exited 128 in '\''PROJ/vendor/lib'\''\)$'
sub_rc 0 bootstrap --domain sub.cloud --dry-run --no-diff --allow-unpinned-submodules
sub_check bootstrap --domain sub.dev --dry-run --no-diff
sub_pin "a kind cluster only warns on a failed git" err '^\[warn\] bootstrap: lo cannot check the submodules \(git exited 128 in '\''PROJ/vendor/lib'\''\)$'
sub_rc 0 bootstrap --domain sub.dev --dry-run --no-diff
sub_build_check build --domain sub.dev
sub_pin "lo build warns on a failed git" err '^\[warn\] lo build: lo cannot check the submodules \(git exited 128 in '\''PROJ'\''\)$'
sub_rc 0 build --domain sub.dev

# A git that is not found (rc 127) in a checkout with no .gitmodules file:
# the index, not .gitmodules, lists the submodules, so the run stops.
parity::stub "${SUBP}" git <<'SH'
#!/usr/bin/env bash
# Parity stub: a git that is not found.
exit 127
SH
mv "${SUBP}/.gitmodules" "${WORK}/subp-gitmodules"
sub_check bootstrap --domain sub.cloud
sub_pin "a git that is not found stops the run" err '^\[error\] bootstrap: lo cannot check the submodules \(git exited 127 in '\''PROJ/vendor/lib'\''\), so it stops before the render\. To render them as they are on disk, pass --allow-unpinned-submodules$'
sub_rc 1 bootstrap --domain sub.cloud
mv "${WORK}/subp-gitmodules" "${SUBP}/.gitmodules"
rm -f "${SUBP}/.bin/git"

# A git that is not on PATH at all: no stub, no file (the stub above exits
# 127). The run gets a PATH of one folder: a link to each tool of the PATH
# of the harness (the first file of each name), but none to git. Go does
# not find git (execx.Look), and bash gets the 127 of env, or of timeout(1)
# when it is on PATH.
SUBNOGIT="${WORK}/sub-nogit"
sub_nogit_path() {
  local d f n IFS=:
  mkdir -p "${SUBNOGIT}"
  for d in ${PATH}; do
    [[ "${d}" == /* && -d "${d}" ]] || continue
    for f in "${d}"/*; do
      n="${f##*/}"
      [[ "${n}" != git && -f "${f}" && -x "${f}" && ! -e "${SUBNOGIT}/${n}" && ! -L "${SUBNOGIT}/${n}" ]] || continue
      ln -s "${f}" "${SUBNOGIT}/${n}"
    done
  done
}
sub_nogit_path
if [[ -n "$(PATH="${SUBNOGIT}"; hash -r; type -P git || true)" || -e "${SUBP}/.bin/git" ]]; then
  fail "setup: git is on the PATH of the case without git"
fi
hash -r
PATH="${SUBNOGIT}" sub_check bootstrap --domain sub.cloud
hash -r
sub_pin "a git that is not on PATH stops the run" err '^\[error\] bootstrap: lo cannot check the submodules \(git exited 127 in '\''PROJ/vendor/lib'\''\), so it stops before the render\. To render them as they are on disk, pass --allow-unpinned-submodules$'
PATH="${SUBNOGIT}" sub_rc 1 bootstrap --domain sub.cloud
hash -r
PATH="${SUBNOGIT}" sub_build_check build --domain sub.dev
hash -r
sub_pin "lo build warns on a git that is not on PATH" err '^\[warn\] lo build: lo cannot check the submodules \(git exited 127 in '\''PROJ'\''\)$'
PATH="${SUBNOGIT}" sub_rc 0 build --domain sub.dev
hash -r
rm -rf "${SUBNOGIT}"
[[ ! -e "${ROOT}/.bin/git" ]] || ln -s "${ROOT}/.bin/git" "${SUBP}/.bin/git"

# The project in a linked worktree (its .git is a file): the check reads
# the submodules of the worktree, not those of the main checkout (which is
# off in each state above). The vendor/lib of the worktree is not
# initialised first (no line), then at its pin (no line), then it has a
# commit of its own.
sub_git -C "${SUBP}" worktree add -q -b sub-wt "${SUBWT}"
[[ -f "${SUBWT}/.git" ]] || fail "the worktree has no .git file"
cp -R "${ROOT}/.lok8s" "${SUBWT}/.lok8s"
ln -s "${SUBP}/.bin" "${SUBWT}/.bin"
cp -R "${SUBP}/.kubeconfig" "${SUBWT}/.kubeconfig"
sub_wt_check bootstrap --domain sub.cloud --dry-run --no-diff
sub_absent "a submodule that is not initialised does not count" err "submodule"
sub_wt_rc 0 bootstrap --domain sub.cloud --dry-run --no-diff
sub_git -C "${SUBWT}" -c protocol.file.allow=always submodule update --init -q
sub_wt_check bootstrap --domain sub.cloud --dry-run --no-diff
sub_absent "a submodule at its pin in the worktree does not count" err "submodule"
sub_git -C "${SUBWT}/vendor/lib" commit -q --allow-empty -m wt-moved
sub_wt_check bootstrap --domain sub.cloud --dry-run --no-diff
sub_pin "the worktree names its own submodule state" err '^\[error\] bootstrap: submodule vendor/lib: not at the pinned commit$'
sub_wt_rc 2 bootstrap --domain sub.cloud --dry-run --no-diff
unset GIT_CONFIG_GLOBAL GIT_CONFIG_NOSYSTEM GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL \
  SUBP SUBSRC SUBWT SUBQ

report
