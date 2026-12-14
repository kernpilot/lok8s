#!/usr/bin/env bash
# parity-loop.sh — differential test between the Go lo and the argsh lo for
# the Tilt-loop surface: `lo tilt`, `lo image`, `lo env`, `lo hooks`.
#
# Modeled on parity-test.sh: for every covered invocation, runs BOTH
# implementations (the Go binary, and the same binary routed to the frozen tree
# by the project file) against a synthetic project and diffs
# stdout, stderr, and exit codes.
#
# READ-ONLY / ERROR PATHS ONLY. This surface's destructive verbs talk to live
# Tilt sessions, kind clusters and the docker daemon — none of which a parity
# harness may touch. The synthetic project therefore gets its own .bin with
# STUB tilt/kubectl/docker/kind binaries (both implementations resolve tools
# through that directory first), so even the "destructive" invocations below
# only ever exec the stubs. The genuinely dangerous flows (tilt down with a
# pid file → kill/pkill, image cache pulls, image clean, kapply patches) are
# covered by hermetic unit tests with fake runners instead.
#
# Usage: hack/parity-loop.sh [path-to-go-lo]   (default: bin/lo)
source "$(dirname "${BASH_SOURCE[0]}")/lib/parity.sh"
parity::init "${1:-}"
unset TILT_PORT LOK8S_SERVICE_CONFIG \
  LOK8S_REGISTRY_IP_CACHE LOK8S_REGISTRY_JSON LOK8S_PREFLIGHT \
  LOK8S_FORCE_CLEAR_TERMINATING KIND_EXPERIMENTAL_DOCKER_NETWORK \
  DOCKER_REGISTRY DOCKER_PROJECT DOCKER_TAG PARITY_TAG \
  LO_SHOW_SENSITIVE_OUTPUT

# indent — prefix every line on stdin with two spaces (a per-line anchor is
# not expressible as a parameter expansion, so no sed; keeps SC2001 quiet).
indent() { while IFS= read -r line; do printf '  %s\n' "${line}"; done; }

STUB_HTTP_PID=""
parity_cleanup() { [[ -n "${STUB_HTTP_PID}" ]] && kill "${STUB_HTTP_PID}" 2>/dev/null || :; }

# mkproj <dir> — one synthetic project: three domains (Lo / KubeOne /
# deploy), the framework tree, and a guarded .bin (real yq/jq/argsh, GNU
# envsubst, STUBS for every tool that could reach live state).
mkproj() {
  local dir="${1}"
  parity::new_project "${dir}"
  parity::own_bin "${dir}"
  mkdir -p "${dir}/clusters/alpha.dev" "${dir}/clusters/beta.cloud" "${dir}/clusters/gamma.app"
  printf 'kind: Lo\nmetadata:\n  name: alpha\nspec:\n  network:\n    name: paritynet\n    cidr: 10.99.7.0/24\n' \
    > "${dir}/clusters/alpha.dev/cluster.lok8s.yaml"
  printf 'kind: KubeOne\nmetadata:\n  name: beta\n' > "${dir}/clusters/beta.cloud/cluster.lok8s.yaml"
  printf 'kind: Deploy\nspec:\n  clusterRef:\n    domain: beta.cloud\n' > "${dir}/clusters/gamma.app/deploy.lok8s.yaml"
  printf 'Tiltfile\n' > "${dir}/Tiltfile"

  # The live-state tools REPLACED by stubs.
  parity::stub "${dir}" tilt <<'SH'
#!/usr/bin/env bash
# Parity stub. doctor: a kind env; get session: no apiserver; ci: fail 7
# (the rc-passthrough probe); everything else: succeed silently.
case "${1:-}" in
  doctor) echo "Env: kind"; exit 0 ;;
  get)    exit 1 ;;
  ci)     exit 7 ;;
esac
exit 0
SH
  parity::stub_kubectl_fail "${dir}"
  parity::stub_refuse "${dir}" docker
  parity::stub_refuse "${dir}" kind
  # GNU envsubst, pinned: the dev PATH may resolve a non-GNU envsubst whose
  # semantics differ; the Go port implements the GNU contract.
  if [[ -x /usr/bin/envsubst ]]; then
    ln -sf /usr/bin/envsubst "${dir}/.bin/envsubst"
  fi
}

mkproj "${PROJ}"

# check_stdin <manifest> <argv...> — like check, with a manifest on stdin
# (the `lo tilt preflight` shape: local(..., stdin = artifacts)).
check_stdin() {
  local stdin="${1}"; shift
  PARITY_STDIN="${stdin}" parity::run_pair "$@"
  parity::finish "lo $* (stdin)"
}

# check_stop <rc> <line> <argv...>: like check, and both implementations
# exit <rc> with <line> as one line of stderr. check alone passes when both
# implementations drift the same way, so the exit code and the line are
# pinned too. PARITY_CASE, when set, names the case in the label, for
# cases that run the same argv in other projects (PARITY_DIR_GO and
# PARITY_DIR_BASH).
check_stop() {
  local want_rc="${1}" want_line="${2}" ok=1 label
  shift 2
  label="lo $*${PARITY_CASE:+ (${PARITY_CASE})}"
  parity::run_pair "$@"
  parity::compare "${label}" || ok=0
  # shellcheck disable=SC2154 # go_rc, bash_rc: set by parity::run_pair (hack/lib/parity.sh)
  if (( go_rc != want_rc || bash_rc != want_rc )) || ! grep -qxF -- "${want_line}" "${WORK}/go.err"; then
    echo "FAIL: ${label}: rc go=${go_rc} bash=${bash_rc}, want ${want_rc} and the stderr line: ${want_line}"
    indent < "${WORK}/go.err"
    ok=0
  fi
  parity::record "${ok}" "${label}"
}

# ── lo env services ──────────────────────────────────────────────────────────

check - env services                       # no services.yaml → {}
cat > "${PROJ}/services.yaml" <<'YAML'
registry:
  prefix: lok8s.local
  endpoint: ghcr.io/myorg
  branch: parity
  tag: ${PARITY_TAG}
defaults:
  build: false
services:
  api:
    build: true
  worker:
    build: false
  pinned:
    image: ghcr.io/external/pinned:v1.2.3
YAML
check - env services
check - env services --only-services
check - env services --only-registry
# argsh routes the -s/-r shorthands to the INHERITED globals here (cluster /
# remote), not to --only-*; both are consumed no-ops for the output.
check - env services -s somecluster
check - env services -r
export PARITY_TAG=v42
check - env services --only-registry      # envsubst pass (defined var)
unset PARITY_TAG
cat > "${PROJ}/services.local.yaml" <<'YAML'
services:
  api:
    build: false
YAML
export LOK8S_SERVICE_CONFIG=local
check - env services
check - env services --only-services
unset LOK8S_SERVICE_CONFIG

# ── lo env kustomization — state parity (per-impl clones) ────────────────────
# Stateful (writes clusters/<domain>/artifacts/); each implementation gets its
# OWN clone and the produced files must be byte-identical.

for impl in go bash; do
  mkproj "${WORK}/envk-${impl}"
  cp "${PROJ}/services.yaml" "${WORK}/envk-${impl}/services.yaml"
  printf '# placeholder\n' > "${WORK}/envk-${impl}/clusters/alpha.dev/artifacts.yaml"
done
PARITY_DIR_GO="${WORK}/envk-go" PARITY_DIR_BASH="${WORK}/envk-bash" \
  parity::run_pair --domain alpha.dev env kustomization --no-build
envk_ok=1
parity::compare "env kustomization" || envk_ok=0
for state in clusters/alpha.dev/artifacts/kustomization.yaml clusters/alpha.dev/artifacts/.cache-queue; do
  parity::state_same "${WORK}/envk-bash/${state}" "${WORK}/envk-go/${state}" "${state}" || envk_ok=0
done
parity::record "${envk_ok}" "lo env kustomization --no-build (state)"

# ── lo env kustomization: enabled and build as Tilt reads them ──────────────
# The rows of enabledBuildFixture (internal/env/env_test.go). Tilt reads
# enabled with the truthiness of Starlark after the decode of YAML 1.1, and
# build as a boolean of YAML 1.1. The services.yaml goes through the yq
# merge of `lo env services`, as in Tilt. Both implementations must write
# the same overlay and queue, and the pin holds the set of the image swaps:
# the services run-* and swap-*.
ENVB_SERVICES='registry:
  endpoint: r.example
  branch: b
  tag: t
defaults:
  build: Off
services:
  run-absent: {}
  run-true: {enabled: true}
  run-yes: {enabled: yes}
  run-quoted-false: {enabled: "false"}
  run-str-zero: {enabled: !!str 0}
  run-one: {enabled: 1}
  run-text: {enabled: x}
  run-list: {enabled: [x]}
  run-map: {enabled: &m {a: 1}}
  run-alias-map: {enabled: *m}
  run-bang-zero: {enabled: ! 0}
  run-bang-false: {enabled: ! false}
  skip-false: {enabled: &f false}
  skip-no: {enabled: no}
  skip-off: {enabled: Off}
  skip-null: {enabled: ~}
  skip-empty:
    enabled:
  skip-zero: {enabled: 0}
  skip-zero-float: {enabled: 0.0}
  skip-zero-hex: {enabled: 0x0}
  skip-zero-underscore: {enabled: 0_0}
  skip-zero-dot: {enabled: .0_0}
  skip-quoted-empty: {enabled: ""}
  skip-list: {enabled: &el []}
  skip-map: {enabled: {}}
  skip-int-tag: {enabled: !!int "0"}
  skip-alias: {enabled: *f}
  skip-alias-list: {enabled: *el}
  skip-n: &skip {enabled: n}
  skip-entry-alias: *skip
  skip-bang-empty: {enabled: ! ""}
  skip-bang-none:
    enabled: !
  build-yes: {build: yes}
  build-on: {build: On}
  build-bool-tag: {build: !!bool "yes"}
  build-y: {build: &y Y}
  build-alias: {build: *y}
  swap-build-no: {build: no}
  swap-build-quoted: {build: "true"}
  swap-build-maybe: {build: maybe}
  swap-build-bang: {build: ! true}'
for impl in go bash; do
  mkproj "${WORK}/envb-${impl}"
  printf '%s\n' "${ENVB_SERVICES}" > "${WORK}/envb-${impl}/services.yaml"
  printf '# placeholder\n' > "${WORK}/envb-${impl}/clusters/alpha.dev/artifacts.yaml"
done
PARITY_DIR_GO="${WORK}/envb-go" PARITY_DIR_BASH="${WORK}/envb-bash" \
  parity::run_pair --domain alpha.dev env kustomization --no-build
envb_ok=1
parity::compare "env kustomization (enabled and build)" || envb_ok=0
for state in clusters/alpha.dev/artifacts/kustomization.yaml clusters/alpha.dev/artifacts/.cache-queue; do
  parity::state_same "${WORK}/envb-bash/${state}" "${WORK}/envb-go/${state}" "enabled and build: ${state}" || envb_ok=0
done
envb_got="$(sed -n 's#^  - name: lok8s\.local/##p' "${WORK}/envb-go/clusters/alpha.dev/artifacts/kustomization.yaml" | LC_ALL=C sort | tr '\n' ' ')"
envb_want='run-absent run-alias-map run-bang-false run-bang-zero run-list run-map run-one run-quoted-false run-str-zero run-text run-true run-yes swap-build-bang swap-build-maybe swap-build-no swap-build-quoted '
if [[ "${envb_got}" != "${envb_want}" ]]; then
  echo "FAIL: env kustomization (enabled and build): the image swaps are ${envb_got}"
  envb_ok=0
fi
parity::record "${envb_ok}" "lo env kustomization --no-build (enabled and build as Tilt reads them)"

# ── lo env kustomization: merge keys as Tilt reads them ──────────────────────
# _merge_fixture of tests/unit/env_test.bats (mergeFixture in
# internal/env/merge_test.go). Tilt reads services.yaml with yaml.v2: a key
# after << wins, a key before << loses, the first map of a merge list wins,
# a merge in a merged map counts, an inline merge map counts, and a quoted
# "<<" is a plain key. Both implementations must write the same overlay and
# queue and print no warning of yq, and the pin holds each image swap.
ENVM_SERVICES='metadata:
  reg: &reg {endpoint: r.example, branch: main, tag: t1}
  def: &def {build: false}
  off: &off {enabled: false, image: off.example/app:0}
  p1: &p1 {image: one.example/app:1}
  p2: &p2 {image: two.example/app:2}
  n: &n {<<: *p2, enabled: true}
registry: {<<: *reg}
defaults: {<<: *def}
services:
  after: {<<: *off, enabled: true}
  before: {enabled: true, <<: *off}
  list: {<<: [*p1, *p2]}
  nested: {<<: *n}
  inline: {<<: {image: in.example/app:3}}
  inlist: {<<: [{image: il.example/app:4}, *p2]}
  quoted: {"<<": *p1}
  bang: {<<: *off, enabled: ! 0}'
for impl in go bash; do
  mkproj "${WORK}/envm-${impl}"
  printf '%s\n' "${ENVM_SERVICES}" > "${WORK}/envm-${impl}/services.yaml"
  printf '# placeholder\n' > "${WORK}/envm-${impl}/clusters/alpha.dev/artifacts.yaml"
done
PARITY_DIR_GO="${WORK}/envm-go" PARITY_DIR_BASH="${WORK}/envm-bash" \
  parity::run_pair --domain alpha.dev env kustomization --no-build
envm_ok=1
parity::compare "env kustomization (merge keys)" || envm_ok=0
for state in clusters/alpha.dev/artifacts/kustomization.yaml clusters/alpha.dev/artifacts/.cache-queue; do
  parity::state_same "${WORK}/envm-bash/${state}" "${WORK}/envm-go/${state}" "merge keys: ${state}" || envm_ok=0
done
envm_got="$(awk '/^  - name: lok8s\.local\//{n = substr($3, 13)} /^    newName: /{m = $2} /^    newTag: /{gsub(/"/, "", $2); print n "=" m ":" $2}' \
  "${WORK}/envm-go/clusters/alpha.dev/artifacts/kustomization.yaml" | LC_ALL=C sort | tr '\n' ' ')"
envm_want='after=off.example/app:0 bang=off.example/app:0 inline=in.example/app:3 inlist=il.example/app:4 list=one.example/app:1 nested=two.example/app:2 quoted=lok8s.cache/main/quoted:t1 '
if [[ "${envm_got}" != "${envm_want}" ]]; then
  echo "FAIL: env kustomization (merge keys): the image swaps are ${envm_got}"
  envm_ok=0
fi
parity::record "${envm_ok}" "lo env kustomization --no-build (merge keys as Tilt reads them)"

# The order of yaml.v2 is only for the reads of lo env kustomization: lo env
# services prints each merge list in its order, and Tilt merges that text.
PARITY_DIR_GO="${WORK}/envm-go" PARITY_DIR_BASH="${WORK}/envm-bash" \
  parity::run_pair --domain alpha.dev env services
envm_ok=1
parity::compare "env services (merge keys)" || envm_ok=0
if ! grep -qxF '    <<: [*p1, *p2]' "${WORK}/go.out"; then
  echo "FAIL: env services (merge keys): no merge list [*p1, *p2] in the output"
  envm_ok=0
fi
parity::record "${envm_ok}" "lo env services (the order of a merge list)"

# envm_refused <label> <services.yaml>: both implementations stop with the
# same [error] line, exit 1 and write no overlay: a merge value that yaml.v2
# refuses, a merge cycle (Tilt stops on both), more map reads than the
# limit of the bash twin, and an anchor that a merge list defines (the
# reverse of the bash twin would move it). The last two stops are lo's own.
envm_refused() {
  local label="${1}" impl ok=1
  for impl in go bash; do
    rm -rf "${WORK}/envr-${impl}"
    mkproj "${WORK}/envr-${impl}"
    printf '%s\n' "${2}" > "${WORK}/envr-${impl}/services.yaml"
    printf '# placeholder\n' > "${WORK}/envr-${impl}/clusters/alpha.dev/artifacts.yaml"
  done
  PARITY_DIR_GO="${WORK}/envr-go" PARITY_DIR_BASH="${WORK}/envr-bash" \
    parity::run_pair --domain alpha.dev env kustomization --no-build
  parity::compare "env kustomization (merge keys: ${label})" || ok=0
  # shellcheck disable=SC2154 # go_rc: set by parity::run_pair (hack/lib/parity.sh)
  if (( go_rc != 1 )) || ! grep -qF '[error] cannot read the merged services config: ' "${WORK}/go.err"; then
    echo "FAIL: env kustomization (merge keys: ${label}): rc ${go_rc}, no [error] line of the merge keys"
    ok=0
  fi
  for impl in go bash; do
    if [[ -e "${WORK}/envr-${impl}/clusters/alpha.dev/artifacts/kustomization.yaml" ]]; then
      echo "FAIL: env kustomization (merge keys: ${label}): ${impl} wrote an overlay"
      ok=0
    fi
  done
  parity::record "${ok}" "lo env kustomization --no-build (merge keys: ${label})"
}
envm_refused "a scalar" $'services:\n  app: {<<: 1}'
envm_refused "an alias of a list" $'l: &l [{x: 1}]\nservices:\n  app: {<<: *l}'
envm_refused "a cycle" $'k: &k\n  <<: *k\nservices:\n  app: {}'
envm_chain="a0: &a0 {x: 1}"
for (( envm_i = 1; envm_i <= 13; envm_i++ )); do
  envm_chain+=$'\n'"a${envm_i}: &a${envm_i} {<<: [*a$(( envm_i - 1 )), *a$(( envm_i - 1 ))]}"
done
envm_refused "13 doublings" "${envm_chain}"$'\nservices:\n  app: {<<: *a13}'
envm_refused "an anchor before its alias in a merge list" $'services:\n  web: {<<: [&a {image: a.example/x:1}, {<<: *a, build: false}]}\n  api: {image: api.example/y:2}'
envm_refused "two anchors of one name in a merge list" $'services:\n  web: {<<: [&a {image: one.example/x:1}, &a {image: two.example/x:2}]}\n  api: {<<: *a}'
envm_refused "two anchors of other names in a merge list" $'services:\n  web: {<<: [{image: &i one.example/x:1}, &b {build: false}]}'

# A merge key in the services block adds the services of its map, as Tilt
# reads the block (spec::merge_keys, yqsem.MapKeysYAML11): web comes from
# the merge key, before api, with its image swap and its patch, and no
# service is named <<.
ENVS_SERVICES='metadata:
  s: &s
    web:
      image: w.example/web:1
      patches:
        - target: {kind: Deployment, name: web}
          patch: |
            - op: add
              path: /metadata/annotations
              value: {patched: "yes"}
services:
  <<: *s
  api: {image: a.example/api:2}'
for impl in go bash; do
  mkproj "${WORK}/envs-${impl}"
  printf '%s\n' "${ENVS_SERVICES}" > "${WORK}/envs-${impl}/services.yaml"
  printf '%s\n' 'apiVersion: apps/v1' 'kind: Deployment' 'metadata:' '  name: web' '  labels:' \
    '    lok8s.dev/name: web' > "${WORK}/envs-${impl}/clusters/alpha.dev/artifacts.yaml"
done
PARITY_DIR_GO="${WORK}/envs-go" PARITY_DIR_BASH="${WORK}/envs-bash" \
  parity::run_pair --domain alpha.dev env kustomization --no-build
envs_ok=1
parity::compare "env kustomization (the services of a merge key)" || envs_ok=0
for state in clusters/alpha.dev/artifacts/kustomization.yaml clusters/alpha.dev/artifacts/.cache-queue; do
  parity::state_same "${WORK}/envs-bash/${state}" "${WORK}/envs-go/${state}" "the services of a merge key: ${state}" || envs_ok=0
done
envs_got="$(sed -n 's#^  - name: lok8s\.local/##p' "${WORK}/envs-go/clusters/alpha.dev/artifacts/kustomization.yaml" | tr '\n' ' ')"
if [[ "${envs_got}" != "web api " ]]; then
  echo "FAIL: env kustomization (the services of a merge key): the image swaps are ${envs_got}"
  envs_ok=0
fi
if ! grep -qxF "      labelSelector: 'lok8s.dev/name=web'" "${WORK}/envs-go/clusters/alpha.dev/artifacts/kustomization.yaml"; then
  echo "FAIL: env kustomization (the services of a merge key): no patch of web"
  envs_ok=0
fi
parity::record "${envs_ok}" "lo env kustomization --no-build (the services of a merge key)"

# env_stop <key> <label> <services.yaml> <line>: lo env kustomization
# stops in both implementations with exit 1 and the stderr line <line>
# (check_stop, in the projects ${WORK}/env<key>-go and -bash), and neither
# writes an overlay. Each case needs a key that no other project of this
# file uses: mkproj links .bin/argsh with ln -s, which fails on a project
# that exists, and set -e then ends the harness. A key in use is one
# FAIL line, and the next cases run.
env_stop() {
  local key="${1}" label="${2}" text="${3}" line="${4}" impl ok=1
  for impl in go bash; do
    if [[ -e "${WORK}/env${key}-${impl}" ]]; then
      fail "env kustomization (${label}): the project env${key}-${impl} exists; give the case a key of its own"
      return 0
    fi
  done
  for impl in go bash; do
    mkproj "${WORK}/env${key}-${impl}"
    printf '%s\n' "${text}" > "${WORK}/env${key}-${impl}/services.yaml"
    printf '# placeholder\n' > "${WORK}/env${key}-${impl}/clusters/alpha.dev/artifacts.yaml"
  done
  PARITY_DIR_GO="${WORK}/env${key}-go" PARITY_DIR_BASH="${WORK}/env${key}-bash" PARITY_CASE="${label}" \
    check_stop 1 "${line}" --domain alpha.dev env kustomization --no-build
  for impl in go bash; do
    if [[ -e "${WORK}/env${key}-${impl}/clusters/alpha.dev/artifacts/kustomization.yaml" ]]; then
      echo "FAIL: env kustomization (${label}): ${impl} wrote an overlay"
      ok=0
    fi
  done
  parity::record "${ok}" "lo env kustomization --no-build (${label}): no overlay"
}

# A services block that is a list with entries, a null or a single value:
# Tilt stops on it, and so do lo env and the cache (with the same files,
# in the lo image section), with one [error] line and no overlay.
ENVL_LINE="[error] cannot read the merged services config: the services block is a list, and Tilt reads it as a map. Write each service as a key of the services map."
ENVN_LINE="[error] cannot read the merged services config: the services block is null or a single value, and Tilt reads it as a map. Write each service as a key of the services map."
env_stop l "a services list" $'services:\n  - app' "${ENVL_LINE}"
env_stop n "a null services block" $'registry: {endpoint: r.example}\nservices:' "${ENVN_LINE}"
env_stop v "a services block that is an alias of a text" $'metadata: {s: &s web}\nservices: *s' "${ENVN_LINE}"

# Aliases (*name) at the end of a read path: _alias_fixture of
# tests/unit/env_test.bats (aliasFixture in internal/env/alias_test.go).
# Each alias reads as the value that it names, as Tilt reads it. A map or
# a list in a text field, also an alias of one, and an alias of a null
# give the default. Both implementations must write the same overlay and
# queue, and the pin holds each image swap with its name.
ENVA_SERVICES='metadata:
  pre: &pre px.local
  end: &end r.example
  br: &br b1
  tag: &tag t1
  par: &par 3
  pin: &pin pin.example/web:2
  none: &none ""
  own: &own o.example
  map: &map {a: 1}
  nul: &nul ~
registry: {prefix: *pre, endpoint: *end, branch: *br, tag: *tag, parallel: *par}
defaults: {build: false}
services:
  web: {image: *pin}
  api: {image: *none}
  own: {registry: {endpoint: *own, tag: *br}}
  maps: {registry: {endpoint: *map, branch: *nul, tag: [x]}}'
for impl in go bash; do
  mkproj "${WORK}/enva-${impl}"
  printf '%s\n' "${ENVA_SERVICES}" > "${WORK}/enva-${impl}/services.yaml"
  printf '# placeholder\n' > "${WORK}/enva-${impl}/clusters/alpha.dev/artifacts.yaml"
done
PARITY_DIR_GO="${WORK}/enva-go" PARITY_DIR_BASH="${WORK}/enva-bash" \
  parity::run_pair --domain alpha.dev env kustomization --no-build
enva_ok=1
parity::compare "env kustomization (aliases)" || enva_ok=0
for state in clusters/alpha.dev/artifacts/kustomization.yaml clusters/alpha.dev/artifacts/.cache-queue; do
  parity::state_same "${WORK}/enva-bash/${state}" "${WORK}/enva-go/${state}" "aliases: ${state}" || enva_ok=0
done
enva_got="$(awk '/^  - name: /{n = $3} /^    newName: /{m = $2} /^    newTag: /{gsub(/"/, "", $2); print n "=" m ":" $2}' \
  "${WORK}/enva-go/clusters/alpha.dev/artifacts/kustomization.yaml" | LC_ALL=C sort | tr '\n' ' ')"
enva_want='px.local/api=lok8s.cache/b1/api:t1 px.local/maps=lok8s.cache/b1/maps:t1 px.local/own=lok8s.cache/b1/own:b1 px.local/web=pin.example/web:2 '
if [[ "${enva_got}" != "${enva_want}" ]]; then
  echo "FAIL: env kustomization (aliases): the image swaps are ${enva_got}"
  enva_ok=0
fi
parity::record "${enva_ok}" "lo env kustomization --no-build (aliases as Tilt reads them)"

# Texts as both implementations read them (_text_fixture of
# tests/unit/env_test.bats, textFixture in internal/env/text_test.go): a
# boolean false (False, FALSE, !!bool no) gives the default, and the line
# breaks at the end of a block go. Both must write the same overlay and
# queue, with one queue line per service.
ENVT_SERVICES='registry:
  prefix: False
  endpoint: |
    r.example
  branch: b1
  tag: t1
defaults: {build: false}
services:
  web: {image: False}
  api:
    registry:
      endpoint: |+
        e.example

      branch: FALSE
      tag: !!bool no'
for impl in go bash; do
  mkproj "${WORK}/envt-${impl}"
  printf '%s\n' "${ENVT_SERVICES}" > "${WORK}/envt-${impl}/services.yaml"
  printf '# placeholder\n' > "${WORK}/envt-${impl}/clusters/alpha.dev/artifacts.yaml"
done
PARITY_DIR_GO="${WORK}/envt-go" PARITY_DIR_BASH="${WORK}/envt-bash" \
  parity::run_pair --domain alpha.dev env kustomization --no-build
envt_ok=1
parity::compare "env kustomization (texts)" || envt_ok=0
for state in clusters/alpha.dev/artifacts/kustomization.yaml clusters/alpha.dev/artifacts/.cache-queue; do
  parity::state_same "${WORK}/envt-bash/${state}" "${WORK}/envt-go/${state}" "texts: ${state}" || envt_ok=0
done
envt_got="$(tr '\t\n' ' |' < "${WORK}/envt-go/clusters/alpha.dev/artifacts/.cache-queue")"
if [[ "${envt_got}" != 'web r.example/b1/web:t1 b1 t1|api e.example/b1/api:t1 b1 t1|' ]]; then
  echo "FAIL: env kustomization (texts): the queue is ${envt_got}"
  envt_ok=0
fi
parity::record "${envt_ok}" "lo env kustomization --no-build (texts as the bash reads them)"

# ── lo env kustomization — services.<name>.patches (per-impl clones) ─────────
# Every case gets fresh clones with the same services.yaml (stdin) and the
# same domain artifact (ENVP_ART). A passing case writes the same overlay in
# both; a failing case prints the same [error] line and writes NO overlay and
# NO cache queue in either (the check runs before anything is written).

ENVP_ARTIFACT='apiVersion: apps/v1
kind: Deployment
metadata:
  name: web.app
  namespace: ns1
  labels:
    lok8s.dev/name: web
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: webXapp
  namespace: ns1
  labels:
    lok8s.dev/name: web
---
apiVersion: v1
kind: Service
metadata:
  name: web
  namespace: ns1
  labels:
    lok8s.dev/name: web
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: api
  namespace: ns1
  labels:
    lok8s.dev/name: api
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web.app
  namespace: ns2
  labels:
    lok8s.dev/name: api'

# envp_case <label> <want-rc>: services.yaml on stdin. ENVP_ALLOW: an
# allow-diff regex for lines outside this feature.
envp_case() {
  local label="${1}" want_rc="${2}" services impl ok=1 state
  services="$(cat)"
  for impl in go bash; do
    rm -rf "${WORK}/envp-${impl}"
    mkproj "${WORK}/envp-${impl}"
    printf '%s\n' "${services}" > "${WORK}/envp-${impl}/services.yaml"
    printf '%s\n' "${ENVP_ART:-${ENVP_ARTIFACT}}" > "${WORK}/envp-${impl}/clusters/alpha.dev/artifacts.yaml"
  done
  PARITY_DIR_GO="${WORK}/envp-go" PARITY_DIR_BASH="${WORK}/envp-bash" \
    parity::run_pair --domain alpha.dev env kustomization --no-build
  parity::compare "env kustomization patches (${label})" "${ENVP_ALLOW:--}" || ok=0
  # shellcheck disable=SC2154 # go_rc: set by parity::run_pair (hack/lib/parity.sh)
  if (( go_rc != want_rc )); then
    echo "FAIL: env kustomization patches (${label}) — rc ${go_rc}, want ${want_rc}"
    ok=0
  fi
  for state in kustomization.yaml .cache-queue; do
    local fgo="${WORK}/envp-go/clusters/alpha.dev/artifacts/${state}"
    local fbash="${WORK}/envp-bash/clusters/alpha.dev/artifacts/${state}"
    if (( want_rc != 0 )); then
      if [[ -e "${fgo}" || -e "${fbash}" ]]; then
        echo "FAIL: env kustomization patches (${label}) — ${state} written on a failed run"
        ok=0
      fi
    else
      parity::state_same "${fbash}" "${fgo}" "patches (${label}) ${state}" || ok=0
    fi
  done
  parity::record "${ok}" "lo env kustomization --no-build (patches: ${label})"
}

# The first line of the Service patch starts with two spaces (|2: the
# content indentation is the key's plus two), and the patch holds an empty
# line: the emit must keep both. Without the emit's own indentation
# indicator, that first line would set the block's indentation and the
# lines after it would end the block: the render check below would fail.
envp_case "emit" 0 <<'YAML'
services:
  web:
    patches:
      - target: {kind: Deployment, name: web.app, group: apps}
        patch: |
          - op: add
            path: /metadata/annotations
            value: {patched: "yes"}
      - target: {version: v1, kind: Service, name: web, namespace: ns1}
        patch: |2
            # an indented first line
          - op: add
            path: /metadata/labels/extra
            value: "1"

          # the end
  api:
    enabled: false
    patches:
      - target: {kind: Deployment, name: not-checked}
        patch: x
  worker:
    patches: []
YAML

# The overlay must RENDER, and the patches must land on exactly the named
# objects: web.app in ns1 (not webXapp, which an unescaped dot would match,
# and not api's web.app in ns2, which a target without the label selector
# would match) and the web Service; api stays untouched.
envp_render_ok=1
if envp_render="$("${ROOT}/.bin/kustomize" build --load-restrictor=LoadRestrictionsNone \
    "${WORK}/envp-go/clusters/alpha.dev/artifacts" 2>&1)"; then
  # kustomize sorts its output: compare the sorted lines.
  envp_got="$(printf '%s\n' "${envp_render}" | "${ROOT}/.bin/yq" -r '.metadata.namespace + "/" + .metadata.name + " " + (.metadata.annotations.patched // "-") + " " + (.metadata.labels.extra // "-")' | grep -v '^---$' | LC_ALL=C sort)"
  envp_want="$(printf '%s\n' 'ns1/api - -' 'ns1/web - 1' 'ns1/web.app yes -' 'ns1/webXapp - -' 'ns2/web.app - -')"
  if [[ "${envp_got}" != "${envp_want}" ]]; then
    echo "FAIL: env kustomization patches (render) — got:"
    printf '%s\n' "${envp_got}" | sed 's/^/  /'
    envp_render_ok=0
  fi
else
  echo "FAIL: env kustomization patches (render) — kustomize build failed:"
  printf '%s\n' "${envp_render}" | head -10 | sed 's/^/  /'
  envp_render_ok=0
fi
parity::record "${envp_render_ok}" "lo env kustomization --no-build (patches: the overlay renders, exact targets)"

# A domain artifact document that is not a mapping is skipped, not an error.
ENVP_ART="${ENVP_ARTIFACT}"$'\n---\n- not\n- a mapping' envp_case "non-mapping document" 0 <<'YAML'
services:
  web:
    patches:
      - target: {kind: Deployment, name: web.app}
        patch: x
YAML
# kustomize matches a target namespace against the effective one (an object
# without a namespace is in "default"), and a colon (RBAC names) is a plain
# character. Both must pass the check AND be patched by kustomize.
ENVP_NONS='apiVersion: apps/v1
kind: Deployment
metadata:
  name: nons
  labels:
    lok8s.dev/name: web
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: system:web
  labels:
    lok8s.dev/name: web'
ENVP_ART="${ENVP_ARTIFACT}"$'\n---\n'"${ENVP_NONS}" envp_case "default namespace and a colon" 0 <<'YAML'
services:
  web:
    patches:
      - target: {kind: Deployment, name: nons, namespace: default}
        patch: |
          - op: add
            path: /metadata/annotations
            value: {patched: "yes"}
      - target: {kind: ClusterRole, name: "system:web"}
        patch: |
          - op: add
            path: /metadata/annotations
            value: {patched: "yes"}
YAML
envp_ns_ok=1
if envp_render="$("${ROOT}/.bin/kustomize" build --load-restrictor=LoadRestrictionsNone \
    "${WORK}/envp-go/clusters/alpha.dev/artifacts" 2>&1)"; then
  envp_got="$(printf '%s\n' "${envp_render}" | "${ROOT}/.bin/yq" -r 'select(.metadata.name == "nons" or .metadata.name == "system:web") | .metadata.name + " " + (.metadata.annotations.patched // "-")' | grep -v '^---$' | LC_ALL=C sort)"
  if [[ "${envp_got}" != "$(printf '%s\n' 'nons yes' 'system:web yes')" ]]; then
    echo "FAIL: env kustomization patches (default namespace render) — got:"
    printf '%s\n' "${envp_got}" | sed 's/^/  /'
    envp_ns_ok=0
  fi
else
  echo "FAIL: env kustomization patches (default namespace render) — kustomize build failed:"
  printf '%s\n' "${envp_render}" | head -10 | sed 's/^/  /'
  envp_ns_ok=0
fi
parity::record "${envp_ns_ok}" "lo env kustomization --no-build (patches: kustomize patches the default-namespace and colon targets)"
ENVP_ART="${ENVP_ARTIFACT}"$'\n---\n'"${ENVP_NONS}" envp_case "other namespace on an unset one" 1 <<'YAML'
services:
  web:
    patches:
      - target: {kind: Deployment, name: nons, namespace: ns1}
        patch: x
YAML
# A malformed services config has no patches; the run is not failed here
# (lint and the Tilt extension refuse it). For an entry that is not a map,
# the image-swap half differs: the bash reads `build` of a non-mapping as ""
# (a swallowed yq error) and warns, the binary reads "null" and does not.
# Both stop on a services block that is a list with entries or a text, as
# Tilt stops on it.
ENVP_ALLOW="^warn: service '[^']*' has build:false" envp_case "service not a mapping" 0 <<'YAML'
services:
  web: just-a-string
YAML
envp_case "services a list" 1 <<'YAML'
services:
  - web
YAML
envp_case "services a string" 1 <<'YAML'
services: web
YAML
# Tilt reads a services block that is an alias as the map that it names,
# and it stops on a list with entries. The overlay of the alias block holds the
# patch of web and the image swaps of web and api (defaults.build false).
envp_case "a services block that is an alias" 0 <<'YAML'
registry:
  endpoint: r.example
defaults:
  build: false
metadata:
  s: &s
    web:
      patches:
        - target: {name: web.app, kind: Deployment, group: apps}
          patch: |
            - op: add
              path: /metadata/annotations
              value: {patched: "yes"}
    api: {}
services: *s
YAML
envp_alias_ok=1
for want in "  - name: lok8s.local/web" "  - name: lok8s.local/api" "      labelSelector: 'lok8s.dev/name=web'"; do
  grep -qxF -- "${want}" "${WORK}/envp-go/clusters/alpha.dev/artifacts/kustomization.yaml" \
    || { echo "FAIL: env kustomization patches (the overlay of an alias block): no line ${want}"; envp_alias_ok=0; }
done
parity::record "${envp_alias_ok}" "lo env kustomization --no-build (patches: the overlay of an alias block)"
envp_case "a services list" 1 <<'YAML'
registry:
  endpoint: r.example
defaults:
  build: false
services:
  - web: {}
YAML
envp_case "not a list" 1 <<'YAML'
services:
  web:
    patches: {kind: Deployment}
YAML
envp_case "not a label value" 1 <<'YAML'
services:
  web_:
    patches:
      - target: {kind: Deployment, name: web.app}
        patch: x
YAML
envp_case "entry not a mapping" 1 <<'YAML'
services:
  web:
    patches:
      - just a string
YAML
envp_case "unknown entry key" 1 <<'YAML'
services:
  web:
    patches:
      - target: {kind: Deployment, name: web.app}
        patch: x
        path: ./p.yaml
YAML
envp_case "patch not a string" 1 <<'YAML'
services:
  web:
    patches:
      - target: {kind: Deployment, name: web.app}
        patch: {op: add}
YAML
envp_case "patch empty" 1 <<'YAML'
services:
  web:
    patches:
      - target: {kind: Deployment, name: web.app}
        patch: "\n\n"
YAML
envp_case "patch control character" 1 <<'YAML'
services:
  web:
    patches:
      - target: {kind: Deployment, name: web.app}
        patch: "a\rb"
YAML
# Characters a YAML 1.1 reader breaks a line at, and a NUL: rejected before
# the bash side reads the patch into a variable.
envp_case "patch line separator" 1 <<'YAML'
services:
  web:
    patches:
      - target: {kind: Deployment, name: web.app}
        patch: "- op: add\u2028  path: /x"
YAML
envp_case "patch next line" 1 <<'YAML'
services:
  web:
    patches:
      - target: {kind: Deployment, name: web.app}
        patch: "a\x85b"
YAML
envp_case "patch NUL" 1 <<'YAML'
services:
  web:
    patches:
      - target: {kind: Deployment, name: web.app}
        patch: "a\0b"
YAML
envp_case "patch only whitespace" 1 <<'YAML'
services:
  web:
    patches:
      - target: {kind: Deployment, name: web.app}
        patch: "  \t\n  \n"
YAML
envp_case "target value with a trailing newline" 1 <<'YAML'
services:
  web:
    patches:
      - target: {kind: Deployment, name: "web.app\n"}
        patch: x
YAML
# An integer target value is read as its text ("1"); it fails here because
# no object has version 1, in both implementations alike.
envp_case "integer target value, no match" 1 <<'YAML'
services:
  web:
    patches:
      - target: {kind: Deployment, name: web.app, version: 1}
        patch: x
YAML
envp_case "target missing" 1 <<'YAML'
services:
  web:
    patches:
      - patch: x
YAML
envp_case "unknown target key" 1 <<'YAML'
services:
  web:
    patches:
      - target: {kind: Deployment, name: web.app, labelSelector: a=b}
        patch: x
YAML
envp_case "name required" 1 <<'YAML'
services:
  web:
    patches:
      - target: {kind: Deployment, name: null}
        patch: x
YAML
envp_case "regex in name" 1 <<'YAML'
services:
  web:
    patches:
      - target: {kind: Deployment, name: "web.*"}
        patch: x
YAML
envp_case "null optional field" 1 <<'YAML'
services:
  web:
    patches:
      - target: {kind: Deployment, name: web.app, namespace: ~}
        patch: x
YAML
envp_case "no match" 1 <<'YAML'
services:
  web:
    patches:
      - target: {kind: Deployment, name: webYapp}
        patch: x
YAML
envp_case "other service's object" 1 <<'YAML'
services:
  web:
    patches:
      - target: {kind: Deployment, name: api}
        patch: x
YAML
envp_case "wrong group" 1 <<'YAML'
services:
  web:
    patches:
      - target: {kind: Deployment, name: web.app, group: batch}
        patch: x
YAML
envp_case "wrong namespace" 1 <<'YAML'
services:
  web:
    patches:
      - target: {kind: Deployment, name: web.app, namespace: ns2}
        patch: x
YAML
envp_case "wrong version" 1 <<'YAML'
services:
  web:
    patches:
      - target: {kind: Service, name: web, version: v2}
        patch: x
YAML

# ── lo hooks — validation + no-match paths (cluster-free) ────────────────────

check - hooks recreate                                  # missing --selector
check - hooks apply
check - hooks restart
check - hooks recreate --selector 'a=b;rm -rf /'        # injection guard
check - hooks apply --selector noequalshere             # clause shape
check - hooks recreate --selector 'lok8s.dev/role=ghost'  # no artifact → no match
mkdir -p "${PROJ}/clusters/lok8s.dev"
printf 'kind: Job\nmetadata:\n  name: j1\n  labels: {app: other}\n' \
  > "${PROJ}/clusters/lok8s.dev/artifacts.yaml"
check - hooks restart --selector app=nomatch            # artifact present, no match

# An artifact with a keys-only Secret (lo build --keys-only output), and one
# that does not parse: the three verbs refuse it in both implementations
# (rc 1, the same message), also when the selector matches only another
# object. A kubectl that logs its argv shows that no verb reaches kubectl.
parity::stub "${PROJ}" kubectl <<'SH'
#!/usr/bin/env bash
# Parity stub: log the argv, drain a manifest on stdin, fail (no live
# cluster may be reached).
echo "kubectl $*" >> "${PARITY_KUBECTL_LOG}"
[[ " $* " != *" -f - "* ]] || cat > /dev/null
exit 1
SH
export PARITY_KUBECTL_LOG="${WORK}/kubectl.log"
for hk_case in marker no-yaml; do
  if [[ "${hk_case}" == marker ]]; then
    printf 'kind: Job\nmetadata:\n  name: j1\n  labels: {lok8s.dev/role: seed}\n---\napiVersion: v1\nkind: Secret\nmetadata:\n  name: app\n  annotations: {secrets.lok8s.dev/keys-only: "true"}\ndata:\n  PASSWORD: ""\n' \
      > "${PROJ}/clusters/lok8s.dev/artifacts.yaml"
    hk_want='holds a keys-only Secret (secrets.lok8s.dev/keys-only), which would replace each value with an empty one'
  else
    printf 'kind: Job\nmetadata: [a\n' > "${PROJ}/clusters/lok8s.dev/artifacts.yaml"
    hk_want='does not parse as YAML, so it cannot be checked for a keys-only Secret (secrets.lok8s.dev/keys-only)'
  fi
  for hk_verb in recreate apply restart; do
    hk_label="lo hooks ${hk_verb} refuses an artifact (${hk_case})"
    rm -f "${PARITY_KUBECTL_LOG}"
    parity::run_pair hooks "${hk_verb}" --selector lok8s.dev/role=seed
    hk_ok=1
    parity::compare "${hk_label}" - || hk_ok=0
    # shellcheck disable=SC2154 # go_rc, bash_rc: set by parity::run_pair (hack/lib/parity.sh)
    if (( go_rc != 1 || bash_rc != 1 )) \
        || ! grep -qF "refusing to apply lok8s.dev: PROJ/clusters/lok8s.dev/artifacts.yaml ${hk_want}" "${WORK}/go.err"; then
      echo "FAIL: ${hk_label} — rc go=${go_rc} bash=${bash_rc}, stderr:"
      indent < "${WORK}/go.err"
      hk_ok=0
    fi
    if [[ -s "${PARITY_KUBECTL_LOG}" ]]; then
      echo "FAIL: ${hk_label} — kubectl ran:"
      indent < "${PARITY_KUBECTL_LOG}"
      hk_ok=0
    fi
    parity::record "${hk_ok}" "${hk_label}"
  done
done

# What kubectl got on stdin. lo keeps the kubectl output of an apply off
# its stdout (kapply), so the kubectl stubs of the hooks and deploy cases
# below write a digest of each manifest on stdin to PARITY_STDIN_LOG, and a
# case reads it there. stdin_pre and stdin_post <impl> are the
# PARITY_PRE_EACH and PARITY_POST_EACH hooks (hack/lib/parity.sh): after
# each run the log moves to ${WORK}/kubectl.<impl>.stdin, so each
# implementation has its own.
export PARITY_STDIN_LOG="${WORK}/kubectl.stdin"
stdin_pre() { rm -f "${PARITY_STDIN_LOG}"; }
stdin_post() {
  if [[ -f "${PARITY_STDIN_LOG}" ]]; then
    mv "${PARITY_STDIN_LOG}" "${WORK}/kubectl.${1}.stdin"
  else
    : > "${WORK}/kubectl.${1}.stdin"
  fi
}

# The positive control: a clean artifact, a selector that matches. Each
# verb reaches kubectl in both implementations. The stub keeps, for each
# manifest on stdin, the digest of its canonical form (yq, keys sorted):
# the Go stream is yaml.v3's and the bash stream is yq's, so the bytes can
# differ, and the values cannot. A last |+ block scalar keeps its final
# newlines in both. The stub prints the digest too: that is kubectl output,
# which must not reach the output of lo. recreate and apply check the build
# stamp of the artifact, so the artifact gets one (parity::stamp).
parity::stub "${PROJ}" kubectl <<'SH'
#!/usr/bin/env bash
# Parity stub: log the argv, keep and print the canonical digest of a
# manifest on stdin, answer a get with "not found" (no live cluster may be
# reached).
echo "kubectl $*" >> "${PARITY_KUBECTL_LOG}"
case " $* " in
  *" -f - "*)
    d="$(yq -o=json -I=0 'sort_keys(..)' - | sha256sum | cut -d' ' -f1)"
    printf 'parity-stub -f %s\n' "${d}" >> "${PARITY_STDIN_LOG}"
    printf 'parity-stub -f %s\n' "${d}" ;;
  *" get "*) exit 1 ;;
esac
exit 0
SH
printf 'apiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: web\n  namespace: default\n  labels: {lok8s.dev/role: seed}\n---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: cfg\n  labels: {lok8s.dev/role: seed}\ndata:\n  tail: |+\n    x\n\n\n' \
  > "${PROJ}/clusters/lok8s.dev/artifacts.yaml"
parity::stamp "${PROJ}" lok8s.dev
for hk_verb in recreate apply restart; do
  hk_label="lo hooks ${hk_verb} reaches kubectl with the selected objects"
  rm -f "${PARITY_KUBECTL_LOG}"
  PARITY_PRE_EACH=stdin_pre PARITY_POST_EACH=stdin_post parity::run_pair hooks "${hk_verb}" --selector lok8s.dev/role=seed
  hk_ok=1
  parity::compare "${hk_label}" - || hk_ok=0
  case "${hk_verb}" in
    restart) hk_want=' rollout restart deployment/web' ;;
    *)       hk_want=' apply --server-side --force-conflicts -f -' ;;
  esac
  # The log holds the calls of both runs (Go first): each verb reached kubectl.
  if (( go_rc != 0 )) || [[ "$(grep -cF -- "${hk_want}" "${PARITY_KUBECTL_LOG}" 2>/dev/null)" != 2 ]]; then
    echo "FAIL: ${hk_label} — rc go=${go_rc}, kubectl calls:"
    indent < "${PARITY_KUBECTL_LOG}"
    hk_ok=0
  fi
  # Each implementation applies the objects of the artifact: the digest is
  # in the stdin log of both runs. The kubectl output (the stub prints the
  # digest) stays off the output of both.
  if [[ "${hk_verb}" != restart ]]; then
    hk_digest="$(yq -o=json -I=0 'sort_keys(..)' "${PROJ}/clusters/lok8s.dev/artifacts.yaml" | sha256sum | cut -d' ' -f1)"
    for hk_impl in go bash; do
      if ! grep -qF -- "parity-stub -f ${hk_digest}" "${WORK}/kubectl.${hk_impl}.stdin"; then
        echo "FAIL: ${hk_label} — the objects that ${hk_impl} applied are not the artifact's (digest ${hk_digest}), stdin log:"
        indent < "${WORK}/kubectl.${hk_impl}.stdin"
        hk_ok=0
      fi
      # Only the apply runs through kapply, so only its kubectl output is
      # private. The recreate prints the kubectl output as before (the
      # other apply sites are a follow-up).
      if [[ "${hk_verb}" == apply ]] && grep -qF -- 'parity-stub' "${WORK}/${hk_impl}.out" "${WORK}/${hk_impl}.err"; then
        echo "FAIL: ${hk_label} — ${hk_impl} printed the kubectl output:"
        indent < "${WORK}/${hk_impl}.out"
        hk_ok=0
      fi
    done
  fi
  parity::record "${hk_ok}" "${hk_label}"
done

# recreate and apply check the build stamp as lo deploy does, but they do
# not read the checkout. Each refusal that they keep has a case: no stamp,
# another domain, an artifact that changed after the build, another lo, a
# secret store that changed (a digest in the stamp that is not the one of
# the store now) and a stamp key that is gone. Both implementations refuse
# with rc 1 and the same line, and no verb reaches kubectl.
hk_stamp="${PROJ}/clusters/lok8s.dev/artifacts.yaml.stamp"
hk_art='PROJ/clusters/lok8s.dev/artifacts.yaml'
for hk_case in none domain edited lo store key; do
  printf 'apiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: web\n  namespace: default\n  labels: {lok8s.dev/role: seed}\n' \
    > "${PROJ}/clusters/lok8s.dev/artifacts.yaml"
  parity::stamp "${PROJ}" lok8s.dev
  case "${hk_case}" in
    none)
      rm -f -- "${hk_stamp}"
      hk_want="refusing to apply lok8s.dev: ${hk_art} has no build stamp (${hk_art}.stamp)" ;;
    domain)
      sed -i 's/^domain .*/domain other.dev/' "${hk_stamp}"
      hk_want="refusing to apply lok8s.dev: the build stamp of ${hk_art} is for the domain other.dev." ;;
    edited)
      printf '# an edit after the build\n' >> "${PROJ}/clusters/lok8s.dev/artifacts.yaml"
      hk_want="refusing to apply lok8s.dev: ${hk_art} changed after lo build wrote it" ;;
    lo)
      sed -i 's/^lo .*/lo 0.0.1/' "${hk_stamp}"
      hk_want="refusing to apply lok8s.dev: lo 0.0.1 built ${hk_art}, and this is lo " ;;
    store)
      sed -i -E "s/hmac-sha256:[0-9a-f]{64}\$/hmac-sha256:$(printf '0%.0s' {1..64})/" "${hk_stamp}"
      hk_want="changed after lo build made ${hk_art}." ;;
    key)
      rm -f -- "${PROJ}/clusters/lok8s.dev/.artifacts.stamp.key"
      hk_want='refusing to apply lok8s.dev: lo cannot read the stamp key ' ;;
  esac
  for hk_verb in recreate apply; do
    hk_label="lo hooks ${hk_verb} refuses a stamp that does not agree (${hk_case})"
    rm -f "${PARITY_KUBECTL_LOG}"
    parity::run_pair hooks "${hk_verb}" --selector lok8s.dev/role=seed
    hk_ok=1
    parity::compare "${hk_label}" - || hk_ok=0
    if (( go_rc != 1 || bash_rc != 1 )) || ! grep -qF -- "${hk_want}" "${WORK}/go.err"; then
      echo "FAIL: ${hk_label}: rc go=${go_rc} bash=${bash_rc}, stderr:"
      indent < "${WORK}/go.err"
      hk_ok=0
    fi
    if [[ -s "${PARITY_KUBECTL_LOG}" ]]; then
      echo "FAIL: ${hk_label}: kubectl ran:"
      indent < "${PARITY_KUBECTL_LOG}"
      hk_ok=0
    fi
    parity::record "${hk_ok}" "${hk_label}"
  done
done
unset hk_stamp hk_art

# lo deploy reads artifacts.yaml once, checks that copy and applies that copy
# (the full apply and -l key=value). The kubectl stub logs its argv and
# keeps a digest of each manifest that it gets in the stdin log: for a clean
# artifact both implementations apply the same manifests; a marked artifact
# and one that does not parse are refused (rc 1, the same message) before
# any kubectl call. The stub prints one kubectl line per manifest, which lo
# counts for its summary line ("✓ <label> · 1 resource") and never prints.
parity::stub "${PROJ}" kubectl <<'SH'
#!/usr/bin/env bash
# Parity stub: log the argv, keep the digest of the bytes of an applied
# manifest and print a kubectl line with it, answer a get with no objects
# (no live cluster may be reached).
echo "kubectl $*" >> "${PARITY_KUBECTL_LOG}"
case " $* " in
  *" apply "*)
    d="$(sha256sum | cut -d' ' -f1)"
    printf 'parity-stub applied %s\n' "${d}" >> "${PARITY_STDIN_LOG}"
    printf 'manifest/parity-stub-%s serverside-applied\n' "${d}" ;;
  *" get "*) printf '{"items":[]}' ;;
esac
exit 0
SH
export LOK8S_NONINTERACTIVE=1
for dp_case in clean plus marker no-yaml; do
  case "${dp_case}" in
    clean)
      printf 'apiVersion: apiextensions.k8s.io/v1\nkind: CustomResourceDefinition\nmetadata:\n  name: widgets.test.lok8s.dev\n---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: system\n  labels: {lok8s.dev/type: system}\n---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: platform\n  labels: {lok8s.dev/type: platform}\n' \
        > "${PROJ}/clusters/lok8s.dev/artifacts.yaml"
      dp_want='' ;;
    plus)
      # The last literal scalar (|+) of the CRD subset, of the label subset
      # and of the artifact ends in several newlines: kubectl gets them.
      printf 'apiVersion: apiextensions.k8s.io/v1\nkind: CustomResourceDefinition\nmetadata:\n  name: widgets.test.lok8s.dev\n  annotations:\n    note: |+\n      crd\n\n\n---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: platform\n  labels: {lok8s.dev/type: platform}\ndata:\n  tail: |+\n    x\n\n\n' \
        > "${PROJ}/clusters/lok8s.dev/artifacts.yaml"
      dp_want='' ;;
    marker)
      printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: platform\n  labels: {lok8s.dev/type: platform}\n---\napiVersion: v1\nkind: Secret\nmetadata:\n  name: app\n  labels: {lok8s.dev/type: platform}\n  annotations: {secrets.lok8s.dev/keys-only: "true"}\ndata:\n  PASSWORD: ""\n' \
        > "${PROJ}/clusters/lok8s.dev/artifacts.yaml"
      dp_want='holds a keys-only Secret (secrets.lok8s.dev/keys-only), which would replace each value with an empty one' ;;
    no-yaml)
      printf 'kind: ConfigMap\nmetadata: [a\n' > "${PROJ}/clusters/lok8s.dev/artifacts.yaml"
      dp_want='does not parse as YAML, so it cannot be checked for a keys-only Secret (secrets.lok8s.dev/keys-only)' ;;
  esac
  # lo deploy refuses an artifact without a build stamp: each case gets
  # one, so that it reaches the check that it is about.
  parity::stamp "${PROJ}" lok8s.dev
  for dp_route in full filtered; do
    dp_label="lo deploy (${dp_route}) refuses an artifact (${dp_case})"
    [[ -n "${dp_want}" ]] || dp_label="lo deploy (${dp_route}) applies the checked copy (${dp_case})"
    # The full apply has two phases (the CRDs, then all), the subset one.
    dp_args=(deploy --domain lok8s.dev) dp_n=2
    [[ "${dp_route}" == full ]] || { dp_args+=(-l lok8s.dev/type=platform); dp_n=1; }
    rm -f "${PARITY_KUBECTL_LOG}"
    PARITY_PRE_EACH=stdin_pre PARITY_POST_EACH=stdin_post parity::run_pair "${dp_args[@]}"
    dp_ok=1
    parity::compare "${dp_label}" - || dp_ok=0
    if [[ -z "${dp_want}" ]]; then
      # Each implementation applies dp_n manifests, and the full apply gives
      # kubectl the bytes of the artifact: the digest is in the stdin log of
      # both runs. Each prints one summary line per manifest, and no kubectl
      # output.
      dp_digest="$(sha256sum < "${PROJ}/clusters/lok8s.dev/artifacts.yaml" | cut -d' ' -f1)"
      for dp_impl in go bash; do
        dp_rc="${go_rc}"
        [[ "${dp_impl}" == go ]] || dp_rc="${bash_rc}"
        dp_applied=$(grep -c '^parity-stub applied ' "${WORK}/kubectl.${dp_impl}.stdin" || true)
        dp_summary=$(grep -c '^✓ lok8s\.dev.* · 1 resource$' "${WORK}/${dp_impl}.out" || true)
        if (( dp_rc != 0 || dp_applied != dp_n || dp_summary != dp_n )); then
          echo "FAIL: ${dp_label} — ${dp_impl}: rc=${dp_rc}, ${dp_applied} manifest(s) applied, ${dp_summary} summary line(s), stdout:"
          indent < "${WORK}/${dp_impl}.out"
          dp_ok=0
        fi
        if [[ "${dp_route}" == full ]] && ! grep -qF "parity-stub applied ${dp_digest}" "${WORK}/kubectl.${dp_impl}.stdin"; then
          echo "FAIL: ${dp_label} — ${dp_impl}: kubectl did not get the bytes of the artifact (digest ${dp_digest}), stdin log:"
          indent < "${WORK}/kubectl.${dp_impl}.stdin"
          dp_ok=0
        fi
        if grep -qF -- 'parity-stub' "${WORK}/${dp_impl}.out" "${WORK}/${dp_impl}.err"; then
          echo "FAIL: ${dp_label} — ${dp_impl} printed the kubectl output:"
          indent < "${WORK}/${dp_impl}.out"
          dp_ok=0
        fi
      done
    else
      if (( go_rc != 1 || bash_rc != 1 )) \
          || ! grep -qF "refusing to apply lok8s.dev: PROJ/clusters/lok8s.dev/artifacts.yaml ${dp_want}" "${WORK}/go.err"; then
        echo "FAIL: ${dp_label} — rc go=${go_rc} bash=${bash_rc}, stderr:"
        indent < "${WORK}/go.err"
        dp_ok=0
      fi
      if [[ -s "${PARITY_KUBECTL_LOG}" ]]; then
        echo "FAIL: ${dp_label} — kubectl ran:"
        indent < "${PARITY_KUBECTL_LOG}"
        dp_ok=0
      fi
    fi
    parity::record "${dp_ok}" "${dp_label}"
  done
done

# The kubectl output stays off the output of lo deploy: with the opt-in
# unset, neither implementation prints the stub's lines. With
# LO_SHOW_SENSITIVE_OUTPUT=1 (set for this run only) both print them on
# stdout, one per manifest, after a [warn] line on stderr. The full apply
# of a clean artifact: two manifests.
printf 'apiVersion: apiextensions.k8s.io/v1\nkind: CustomResourceDefinition\nmetadata:\n  name: widgets.test.lok8s.dev\n---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: platform\n  labels: {lok8s.dev/type: platform}\n' \
  > "${PROJ}/clusters/lok8s.dev/artifacts.yaml"
parity::stamp "${PROJ}" lok8s.dev
for dp_show in unset 1; do
  dp_label="lo deploy prints the kubectl output only with LO_SHOW_SENSITIVE_OUTPUT=1 (opt-in ${dp_show})"
  rm -f "${PARITY_KUBECTL_LOG}"
  if [[ "${dp_show}" == 1 ]]; then
    LO_SHOW_SENSITIVE_OUTPUT=1 PARITY_PRE_EACH=stdin_pre PARITY_POST_EACH=stdin_post parity::run_pair deploy --domain lok8s.dev
    dp_n=2
  else
    PARITY_PRE_EACH=stdin_pre PARITY_POST_EACH=stdin_post parity::run_pair deploy --domain lok8s.dev
    dp_n=0
  fi
  dp_ok=1
  parity::compare "${dp_label}" - || dp_ok=0
  for dp_impl in go bash; do
    dp_rc="${go_rc}"
    [[ "${dp_impl}" == go ]] || dp_rc="${bash_rc}"
    dp_applied=$(grep -c '^parity-stub applied ' "${WORK}/kubectl.${dp_impl}.stdin" || true)
    dp_shown=$(grep -c '^manifest/parity-stub-[0-9a-f]* serverside-applied$' "${WORK}/${dp_impl}.out" || true)
    if (( dp_rc != 0 || dp_applied != 2 || dp_shown != dp_n )); then
      echo "FAIL: ${dp_label} — ${dp_impl}: rc=${dp_rc}, ${dp_applied} manifest(s) applied, ${dp_shown} kubectl line(s) on stdout (want ${dp_n}), stdout and stderr:"
      indent < "${WORK}/${dp_impl}.out"
      indent < "${WORK}/${dp_impl}.err"
      dp_ok=0
    fi
    if (( dp_n == 0 )) && grep -qF -- 'parity-stub' "${WORK}/${dp_impl}.err"; then
      echo "FAIL: ${dp_label} — ${dp_impl} printed the kubectl output on stderr:"
      indent < "${WORK}/${dp_impl}.err"
      dp_ok=0
    fi
    if (( dp_n != 0 )) && ! grep -qF '[warn] kapply: LO_SHOW_SENSITIVE_OUTPUT=1: lo shows the kubectl output for lok8s.dev' "${WORK}/${dp_impl}.err"; then
      echo "FAIL: ${dp_label} — ${dp_impl}: no [warn] line before the kubectl output, stderr:"
      indent < "${WORK}/${dp_impl}.err"
      dp_ok=0
    fi
  done
  parity::record "${dp_ok}" "${dp_label}"
done
unset LOK8S_NONINTERACTIVE
unset PARITY_KUBECTL_LOG PARITY_STDIN_LOG
parity::stub_kubectl_fail "${PROJ}"
rm -rf "${PROJ}/clusters/lok8s.dev"

# ── lo tilt — stub-backed lifecycle + preflight gates ────────────────────────

check - tilt status                                     # stub `tilt doctor`
check - tilt ci                                         # stub exit 7 → rc passthrough
check - tilt ci --timeout 90s
rm -f "${PROJ}/.tilt.pid"
check - tilt down                                       # no pid file → silent no-op

# spawn_check <label> <verb>: tilt up / tilt restart: both spawn the STUB
# detached and must write a pid file. (pid VALUES differ by construction;
# existence + stdout are the contract.)
spawn_check() {
  local label="${1}" verb="${2}" impl rc ok=1 d
  for impl in go bash; do
    rm -f "${PROJ}/.tilt.pid" "${PROJ}/.tilt.nohup"
    rc=0
    parity::run "${impl}" "${PROJ}" tilt "${verb}" || rc=$?
    [[ ${rc} -eq 0 && -f "${PROJ}/.tilt.pid" ]] || { echo "FAIL: tilt ${verb} (${impl}): rc=${rc} pidfile=$([[ -f ${PROJ}/.tilt.pid ]] && echo yes || echo no)"; ok=0; }
  done
  d="$(diff "${WORK}/bash.out" "${WORK}/go.out" || true)"
  [[ -z "${d}" ]] || { echo "FAIL: tilt ${verb} stdout differs:"; indent <<<"${d}"; ok=0; }
  parity::record "${ok}" "${label}"
  rm -f "${PROJ}/.tilt.pid" "${PROJ}/.tilt.nohup"
}
spawn_check "lo tilt up (stub spawn + pid file)" up
# tilt restart: down (no pid file → no-op) then up — the same spawn + pid
# contract as tilt up.
spawn_check "lo tilt restart (down no-op + stub spawn + pid file)" restart

# preflight gates (manifest on stdin; kubectl is the failing stub, so the Lo
# path reports "nothing stuck").
check_stdin 'kind: ConfigMap' tilt preflight --domain beta.cloud   # non-kind refusal
export LOK8S_PREFLIGHT=0
check_stdin 'kind: ConfigMap' tilt preflight --domain alpha.dev    # kill switch
unset LOK8S_PREFLIGHT
check_stdin 'kind: ConfigMap' tilt preflight --domain alpha.dev    # sweep, nothing stuck

# A service overlay that adds the keys-only marker to a Secret of the domain
# artifact. The Tiltfile renders the overlay (kustomize build of the
# artifacts dir) and pipes the render to lo tilt preflight on every load;
# both implementations refuse it (rc 1, the same message) on the sweep path,
# with the kill switch that the Tiltfile sets for preflight = False, and on
# a non-kind domain. The refusal fails the load, so no k8s_yaml runs.
ENVP_ART='apiVersion: v1
kind: Secret
metadata:
  name: app
  namespace: ns1
  labels:
    lok8s.dev/name: web
data:
  PASSWORD: cGFzcw==' envp_case "a keys-only marker" 0 <<'YAML'
services:
  web:
    patches:
      - target: {version: v1, kind: Secret, name: app}
        patch: |
          - op: add
            path: /metadata/annotations
            value: {secrets.lok8s.dev/keys-only: "true"}
YAML
if ko_render="$("${ROOT}/.bin/kustomize" build --load-restrictor=LoadRestrictionsNone \
    "${WORK}/envp-go/clusters/alpha.dev/artifacts" 2>&1)" \
    && grep -q 'secrets.lok8s.dev/keys-only' <<<"${ko_render}"; then
  for ko_case in sweep kill-switch non-kind; do
    ko_domain=alpha.dev
    [[ "${ko_case}" != kill-switch ]] || export LOK8S_PREFLIGHT=0
    [[ "${ko_case}" != non-kind ]] || ko_domain=beta.cloud
    ko_label="lo tilt preflight refuses a keys-only service overlay (${ko_case})"
    PARITY_STDIN="${ko_render}" parity::run_pair tilt preflight --domain "${ko_domain}"
    ko_ok=1
    parity::compare "${ko_label}" - || ko_ok=0
    # shellcheck disable=SC2154 # go_rc, bash_rc: set by parity::run_pair (hack/lib/parity.sh)
    if (( go_rc != 1 || bash_rc != 1 )) \
        || ! grep -qF 'preflight: refusing to apply the Tilt manifest: it holds a keys-only Secret (secrets.lok8s.dev/keys-only)' "${WORK}/go.err"; then
      echo "FAIL: ${ko_label} — rc go=${go_rc} bash=${bash_rc}, stderr:"
      indent < "${WORK}/go.err"
      ko_ok=0
    fi
    parity::record "${ko_ok}" "${ko_label}"
    unset LOK8S_PREFLIGHT
  done
else
  fail "lo tilt preflight refuses a keys-only service overlay — the overlay does not render with the marker: ${ko_render}"
fi

# ── lo image — gates, error paths, catalog listing ───────────────────────────

check - image cache svc --domain beta.cloud             # non-lo driver gate
check - image list --domain beta.cloud
check - image cache --all --domain alpha.dev            # empty queue → no-op
check - image cache pinned --domain alpha.dev           # explicit image: pin
check - image cache --domain alpha.dev                  # no service, no --all
rm -f "${PROJ}/services.yaml" "${PROJ}/services.local.yaml"
check - image cache svc --domain alpha.dev              # no endpoint configured
# Merge keys (<<): the cache reads a service entry as lo env reads it, in
# the order of yaml.v2. In the merge list of hidden the first map wins, so
# hidden has no pin, and the cache stops on the missing endpoint. yq alone
# reads the pin of the last map. The next two files stop both
# implementations with the [error] line of lo env, also with --all. Each
# check pins the exit code and the [error] line (check_stop).
printf 'metadata: {e: &e {image: ""}, p: &p {image: pin.example/app:1}}\nservices:\n  hidden: {<<: [*e, *p]}\n' > "${PROJ}/services.yaml"
check_stop 1 "[error] service 'hidden' has no registry.endpoint configured (set spec.registries.endpoint or services.hidden.registry.endpoint)" \
  image cache hidden --domain alpha.dev                 # no pin for Tilt: no endpoint configured
printf 'services:\n  app: {<<: 1}\n' > "${PROJ}/services.yaml"
check_stop 1 '[error] cannot read the merged services config: a merge key (<<) has a value that is not a map, an alias of a map or a list of maps. Correct the merge key.' \
  image cache app --domain alpha.dev                    # a merge value that lo env refuses
printf 'services:\n  app: {<<: [&a {image: a.example/x:1}, {build: false}]}\n' > "${PROJ}/services.yaml"
check_stop 1 '[error] cannot read the merged services config: a merge list (<<: [...]) defines the anchor &a, and lo does not read an anchor in a merge list. Define the anchor outside the merge list.' \
  image cache --all --domain alpha.dev                  # an anchor that a merge list defines
printf 'registry: {<<: [{parallel: many}, {parallel: 2}]}\n' > "${PROJ}/services.yaml"
check_stop 1 '[error] registry.parallel must be a non-negative integer, got: many' \
  image cache --all --domain alpha.dev                  # parallel of the first map: many
# Aliases (*name) at the end of a read path: the cache reads the value that
# each one names, as Tilt and lo env read it. An empty pin through an alias
# is no pin. A global endpoint that is an alias of a map gives the
# default, which is empty here. Both stop on the missing endpoint.
# registry.parallel: *n reads 3, and the queue is empty.
printf 'metadata: {e: &e ""}\nservices:\n  app: {image: *e}\n' > "${PROJ}/services.yaml"
check_stop 1 "[error] service 'app' has no registry.endpoint configured (set spec.registries.endpoint or services.app.registry.endpoint)" \
  image cache app --domain alpha.dev                    # an empty pin through an alias
printf 'metadata: {r: &r {a: 1}}\nregistry: {endpoint: *r}\nservices:\n  app: {build: false}\n' > "${PROJ}/services.yaml"
check_stop 1 "[error] service 'app' has no registry.endpoint configured (set spec.registries.endpoint or services.app.registry.endpoint)" \
  image cache app --domain alpha.dev                    # an endpoint that is an alias of a map
printf 'metadata: {n: &n 3}\nregistry: {parallel: *n}\n' > "${PROJ}/services.yaml"
check - image cache --all --domain alpha.dev            # parallel: *n reads 3
expect_rc 0 image cache --all --domain alpha.dev
printf 'registry: {endpoint: r.example}\nservices:\n  - app\n' > "${PROJ}/services.yaml"
check_stop 1 "${ENVL_LINE}" image cache app --domain alpha.dev  # a services list: Tilt stops on it
printf 'registry: {endpoint: r.example}\nservices:\n' > "${PROJ}/services.yaml"
check_stop 1 "${ENVN_LINE}" image cache app --domain alpha.dev  # a null services block: Tilt stops on it
printf 'metadata: {s: &s web}\nregistry: {endpoint: r.example}\nservices: *s\n' > "${PROJ}/services.yaml"
check_stop 1 "${ENVN_LINE}" image cache --all --domain alpha.dev  # an alias of a text: Tilt stops on it
rm -f "${PROJ}/services.yaml"
# --domain BEFORE the verb (D3): bash main resolves the spec — and with it
# KIND_EXPERIMENTAL_DOCKER_NETWORK, hence the registry name — from the
# domain it parsed before dispatch, so a trailing --domain is invisible to
# that lookup in bash only. Placed first, both name paritynet-registry-cache.
check - --domain alpha.dev image clean                  # stub docker: rm + volume rm fail, both silent
check - image clean --domain beta.cloud                 # non-lo driver gate: both refuse before docker

# Unresolvable IP: a Lo spec without spec.network on a non-slot domain.
mkdir -p "${PROJ}/clusters/bare.dev"
printf 'kind: Lo\nmetadata:\n  name: bare\n' > "${PROJ}/clusters/bare.dev/cluster.lok8s.yaml"
check - image cache --all --domain bare.dev
check - image list --domain bare.dev

# Catalog listing against a local HTTP stub (registry /v2/_catalog). The env
# override doubles as the issue-#89 gate-escape probe (KubeOne domain).
if command -v python3 >/dev/null 2>&1; then
  mkdir -p "${WORK}/registry/v2"
  printf '{"repositories":["parity/one","parity/two"]}' > "${WORK}/registry/v2/_catalog"
  (cd "${WORK}/registry" && exec python3 -u -m http.server 0 --bind 127.0.0.1 >"${WORK}/http.log" 2>&1) &
  STUB_HTTP_PID=$!
  for _ in $(seq 1 50); do
    STUB_PORT="$(sed -nE 's/.*port ([0-9]+).*/\1/p' "${WORK}/http.log" | head -1)"
    [[ -n "${STUB_PORT}" ]] && break
    sleep 0.1
  done
  if [[ -n "${STUB_PORT:-}" ]]; then
    export LOK8S_REGISTRY_IP_CACHE="127.0.0.1:${STUB_PORT}"
    check - image list --domain beta.cloud              # override skips the gate
    check - image list --domain alpha.dev
    unset LOK8S_REGISTRY_IP_CACHE
  else
    echo "skip: image list catalog stub (python http.server did not report a port)"
  fi
else
  echo "skip: image list catalog stub (python3 not available)"
fi
# Dead endpoint: header only, rc 0 (the curl|jq quirk both must preserve).
export LOK8S_REGISTRY_IP_CACHE="127.0.0.1:1"
check - image list --domain alpha.dev
unset LOK8S_REGISTRY_IP_CACHE

report
