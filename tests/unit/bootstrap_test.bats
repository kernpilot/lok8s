#!/usr/bin/env bats
# bootstrap_test.bats — unit tests for .lok8s/libs/bootstrap
#
# Covers the values precedence chain for bootstrap addons:
#   base (values.yaml)
#     < driver  (values.${kind}.yaml)
#       < provider (values.${provider_name}.yaml)
#         < inline  (spec.bootstrap: [name: {overrides}])
#
# Exercises bootstrap::apply with a fake framework addon and stubbed
# kustomize/kubectl/envsubst so we only assert on the merged values file
# that gets staged into the temp build dir.

setup() {
  load "../test_helper"
  setup_tmpdir
  export LOK8S_NONINTERACTIVE=1

  # bootstrap is an argsh script with `import` — stub it out.
  import() { :; }
  export -f import

  # Make template::envsubst_whitelist return something harmless.
  source "${_PROJECT_ROOT}/.lok8s/utils/verbose.sh"
  source "${_PROJECT_ROOT}/.lok8s/utils/template.sh"
  # bootstrap::apply now renders via addons::render (libs/addons); with `import`
  # stubbed we source it directly so the shared render path is available.
  source "${_PROJECT_ROOT}/.lok8s/libs/addons"
  # addons::render runs the no-mint check of libs/build (its import too).
  source "${_PROJECT_ROOT}/.lok8s/libs/build"

  # Fake addon dir: .lok8s/addons/testcni/
  ADDON_DIR="${PATH_LOK8S}/addons/testcni"
  mkdir -p "${ADDON_DIR}"

  # Minimal chart.yaml so the "framework addon with chart.yaml" branch
  # in bootstrap::apply is taken (that's the branch doing values merging).
  cat > "${ADDON_DIR}/chart.yaml" <<'YAML'
apiVersion: khelm.mgoltzsche.github.com/v2
kind: ChartRenderer
metadata:
  name: testcni
valueFiles:
  - values.yaml
YAML

  # Layered values files. Keys are designed so we can tell which layer "won":
  #   - only_base          → only in base
  #   - only_driver        → only in driver
  #   - only_provider      → only in provider
  #   - shared_all         → set in base, driver, provider, and inline
  #   - nested.*           → tests deep merge
  cat > "${ADDON_DIR}/values.yaml" <<'YAML'
only_base: "base"
shared_all: "base"
nested:
  from_base: true
  overridden: "base"
YAML

  cat > "${ADDON_DIR}/values.lo.yaml" <<'YAML'
only_driver: "driver"
shared_all: "driver"
nested:
  from_driver: true
  overridden: "driver"
YAML

  cat > "${ADDON_DIR}/values.hetzner.yaml" <<'YAML'
only_provider: "provider"
shared_all: "provider"
nested:
  from_provider: true
  overridden: "provider"
YAML

  # Cluster spec under PATH_CLUSTERS
  CLUSTER_YAML="${PATH_CLUSTERS}/test.lok8s.dev/cluster.lok8s.yaml"
  mkdir -p "$(dirname "${CLUSTER_YAML}")"

  # Fake kubeconfig so the [[ -f kubeconfig ]] guard passes.
  KUBECONFIG_FILE="${PATH_BASE}/.kubeconfig/e2e-test.yaml"
  mkdir -p "$(dirname "${KUBECONFIG_FILE}")"
  : > "${KUBECONFIG_FILE}"

  # Intercept kustomize & kubectl & envsubst so no real tools run.
  # kustomize captures the build dir it was invoked with so tests can
  # inspect the merged values file after bootstrap::apply returns.
  export CAPTURED_BUILD_DIR_FILE="${BATS_TEST_TMPDIR}/captured_build_dir"
  : > "${CAPTURED_BUILD_DIR_FILE}"

  kustomize() {
    # Walk args to find the build dir (last positional after flags).
    local arg build_dir=""
    for arg in "$@"; do
      case "${arg}" in
        --enable-alpha-plugins|build) ;;
        -*) ;;
        *) build_dir="${arg}" ;;
      esac
    done
    [[ -z "${build_dir}" ]] || echo "${build_dir}" >> "${CAPTURED_BUILD_DIR_FILE}"
    # Copy the merged values file out so the tmp build dir's cleanup
    # doesn't delete it before the test can assert on it.
    if [[ -n "${build_dir}" && -f "${build_dir}/values.merged.yaml" ]]; then
      cp "${build_dir}/values.merged.yaml" "${BATS_TEST_TMPDIR}/last_merged.yaml"
    fi
    echo "---"
    echo "apiVersion: v1"
    echo "kind: ConfigMap"
    echo "metadata:"
    echo "  name: testcni"
  }
  export -f kustomize

  # `envsubst --version` (template::envsubst_flavor's probe) must not drain
  # the manifest the render pipes through.
  envsubst() { [[ "${1:-}" != --version ]] || return 0; cat; }
  export -f envsubst

  kubectl() { return 0; }
  export -f kubectl

  # The dry run's boundary links the project's plugins (none here) and runs
  # the Secret plugin's capability probe only when there is one: never let an
  # inherited plugin home (CI exports one) leak into these tests.
  export KUSTOMIZE_PLUGIN_HOME="${BATS_TEST_TMPDIR}/.kustomize"

  source "${_PROJECT_ROOT}/.lok8s/utils/kapply.sh"
  source "${_PROJECT_ROOT}/.lok8s/utils/keysonly.sh"
  source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap"
}

teardown() {
  teardown_tmpdir
}

# --- Helpers ------------------------------------------------------------------

# Writes a cluster spec with kind=Lo, provider=hetzner, and the given
# bootstrap entries. Usage: write_cluster_spec "testcni" "testcni: {shared_all: inline}"
write_cluster_spec() {
  local entries=""
  local e
  for e in "$@"; do
    entries+="  - ${e}
"
  done
  cat > "${CLUSTER_YAML}" <<YAML
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: e2e-test
spec:
  provider:
    name: hetzner
  bootstrap:
${entries}
YAML
}

# --- Tests --------------------------------------------------------------------

@test "bootstrap::apply merges base < driver < provider (three-layer stack)" {
  write_cluster_spec "testcni"

  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success

  local merged="${BATS_TEST_TMPDIR}/last_merged.yaml"
  [ -f "${merged}" ]

  # Each layer's unique key must survive the merge (no layer dropped).
  [ "$(yq -r '.only_base' "${merged}")" = "base" ]
  [ "$(yq -r '.only_driver' "${merged}")" = "driver" ]
  [ "$(yq -r '.only_provider' "${merged}")" = "provider" ]

  # Precedence: provider wins over driver wins over base.
  [ "$(yq -r '.shared_all' "${merged}")" = "provider" ]

  # Deep merge: all nested keys preserved, overridden key follows precedence.
  [ "$(yq -r '.nested.from_base' "${merged}")" = "true" ]
  [ "$(yq -r '.nested.from_driver' "${merged}")" = "true" ]
  [ "$(yq -r '.nested.from_provider' "${merged}")" = "true" ]
  [ "$(yq -r '.nested.overridden' "${merged}")" = "provider" ]
}

# An entry whose render holds a keys-only Secret (lo build --keys-only
# output saved as an addon resource) is refused before kubectl runs: every
# value in the cluster would become empty. lo up, lo provision and lo
# bootstrap all apply through bootstrap::_apply_one. Go:
# TestApplyOneRefusesAKeysOnlySecret.
@test "bootstrap::_apply_one refuses a render with a keys-only Secret" {
  write_cluster_spec "testcni"
  kustomize() {
    printf 'apiVersion: v1\nkind: List\nitems:\n- apiVersion: v1\n  kind: Secret\n  metadata:\n    name: app\n    annotations:\n      secrets.lok8s.dev/keys-only: "true"\n  data:\n    PASSWORD: ""\n'
  }
  kubectl() { echo "kubectl $*" >> "${BATS_TEST_TMPDIR}/kubectl.log"; }
  export -f kustomize kubectl
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_failure
  assert_output --partial "bootstrap: refusing to apply testcni: it holds a keys-only Secret (secrets.lok8s.dev/keys-only), which would replace each value with an empty one"
  if grep -q ' apply' "${BATS_TEST_TMPDIR}/kubectl.log" 2>/dev/null; then
    echo "kubectl applied:"; cat "${BATS_TEST_TMPDIR}/kubectl.log"; return 1
  fi
}

# Tracing is off where lo holds the render of an entry (the rules at the
# top of utils/keysonly.sh): under bash -x, and with BASH_XTRACEFD on a
# file, no Secret value of the render is in stdout, stderr or the trace.
# The kubectl stub shows that the value was applied.
@test "bootstrap::_apply_one traces no Secret value of the render" {
  write_cluster_spec "testcni"
  kustomize() {
    printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: app\nstringData:\n  PASSWORD: xtrace-canary-apply-one\n'
  }
  export APPLY_LOG="${BATS_TEST_TMPDIR}/kubectl.log"
  kubectl() { [[ "$*" != *" apply "* ]] || cat >> "${APPLY_LOG}"; }
  assert_no_trace_leak xtrace-canary-apply-one bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  grep -qF xtrace-canary-apply-one "${APPLY_LOG}"
}

@test "bootstrap::apply inline overrides beat provider, driver, and base values" {
  # Inline override uses the map form: "- name: {key: value}"
  write_cluster_spec "testcni: {shared_all: inline, nested: {overridden: inline, from_inline: true}}"

  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success

  local merged="${BATS_TEST_TMPDIR}/last_merged.yaml"
  [ -f "${merged}" ]

  # Inline must be highest precedence.
  [ "$(yq -r '.shared_all' "${merged}")" = "inline" ]
  [ "$(yq -r '.nested.overridden' "${merged}")" = "inline" ]

  # Lower layers still contribute their unique keys.
  [ "$(yq -r '.only_base' "${merged}")" = "base" ]
  [ "$(yq -r '.only_driver' "${merged}")" = "driver" ]
  [ "$(yq -r '.only_provider' "${merged}")" = "provider" ]
  [ "$(yq -r '.nested.from_base' "${merged}")" = "true" ]
  [ "$(yq -r '.nested.from_driver' "${merged}")" = "true" ]
  [ "$(yq -r '.nested.from_provider' "${merged}")" = "true" ]
  [ "$(yq -r '.nested.from_inline' "${merged}")" = "true" ]
}

@test "bootstrap::apply falls back to driver precedence when no provider values" {
  # Remove provider-specific values.
  rm -f "${ADDON_DIR}/values.hetzner.yaml"
  write_cluster_spec "testcni"

  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success

  local merged="${BATS_TEST_TMPDIR}/last_merged.yaml"
  [ -f "${merged}" ]

  # Driver wins over base; provider-only keys absent.
  [ "$(yq -r '.shared_all' "${merged}")" = "driver" ]
  [ "$(yq -r '.nested.overridden' "${merged}")" = "driver" ]
  [ "$(yq -r '.only_provider // "missing"' "${merged}")" = "missing" ]
}

@test "bootstrap::apply uses only base values when no driver/provider files exist" {
  rm -f "${ADDON_DIR}/values.lo.yaml" "${ADDON_DIR}/values.hetzner.yaml"
  write_cluster_spec "testcni"

  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success

  local merged="${BATS_TEST_TMPDIR}/last_merged.yaml"
  [ -f "${merged}" ]

  [ "$(yq -r '.shared_all' "${merged}")" = "base" ]
  [ "$(yq -r '.nested.overridden' "${merged}")" = "base" ]
  [ "$(yq -r '.only_driver // "missing"' "${merged}")" = "missing" ]
  [ "$(yq -r '.only_provider // "missing"' "${merged}")" = "missing" ]
}

@test "bootstrap::apply defaults to [cilium] when spec.bootstrap is empty" {
  # Create a minimal cilium addon stub so the default resolves without real helm.
  local cilium_dir="${PATH_LOK8S}/addons/cilium"
  mkdir -p "${cilium_dir}"
  cat > "${cilium_dir}/chart.yaml" <<'YAML'
apiVersion: khelm.mgoltzsche.github.com/v2
kind: ChartRenderer
metadata:
  name: cilium
valueFiles:
  - values.yaml
YAML
  cat > "${cilium_dir}/values.yaml" <<'YAML'
marker: "cilium-default"
YAML

  # Cluster spec with NO spec.bootstrap section.
  cat > "${CLUSTER_YAML}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: e2e-test
spec:
  provider:
    name: hetzner
YAML

  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success

  # kustomize must have been invoked exactly once (for the default cilium addon).
  run wc -l < "${CAPTURED_BUILD_DIR_FILE}"
  assert_success
  assert_output "1"

  # The merged values file must come from the cilium addon (marker key present).
  local merged="${BATS_TEST_TMPDIR}/last_merged.yaml"
  [ -f "${merged}" ]
  [ "$(yq -r '.marker' "${merged}")" = "cilium-default" ]
}

@test "bootstrap::apply skips entirely when spec.bootstrap is an explicit empty list" {
  # `bootstrap: []` is authoritative opt-out — no cilium default.
  cat > "${CLUSTER_YAML}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Kkp
metadata:
  name: e2e-test
spec:
  provider:
    name: hetzner
  bootstrap: []
YAML

  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success

  # kustomize must NOT have been invoked.
  if [ -f "${CAPTURED_BUILD_DIR_FILE}" ]; then
    run wc -l < "${CAPTURED_BUILD_DIR_FILE}"
    assert_output "0"
  fi
}

@test "bootstrap::apply fails when kubeconfig missing" {
  write_cluster_spec "testcni"

  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${PATH_BASE}/.kubeconfig/does-not-exist.yaml"
  assert_failure
  assert_output --partial "kubeconfig not found"
}

@test "bootstrap::apply fails when addon directory missing" {
  write_cluster_spec "doesnotexist"

  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_failure
  assert_output --partial "addon not found"
}

# --- per-driver default policy (bootstrap::_resolve_entries) -----------------
# The default for an ABSENT spec.bootstrap is per-driver, not one-size-fits-all:
# only `lo` (kind) ships without a CNI. KubeOne deploys its own cilium during
# apply; Capi/Kkp bring their CNI from the management cluster. (A blanket
# [cilium] default caused stray cilium applies on managed clusters.)

@test "_resolve_entries: explicit non-empty list returns entries in order" {
  cat > "${CLUSTER_YAML}" <<'YAML'
kind: Lo
spec:
  bootstrap: [cilium, ./targets/foo, /abs/bar]
YAML
  run bootstrap::_resolve_entries "${CLUSTER_YAML}" lo
  assert_success
  # Entries are emitted as compact JSON (one per line) so map entries survive.
  [ "${lines[0]}" = '"cilium"' ]
  [ "${lines[1]}" = '"./targets/foo"' ]
  [ "${lines[2]}" = '"/abs/bar"' ]
}

@test "_resolve_entries: drops comments, keeps inline-override map entries (block form)" {
  # Comments must not become bogus addon names. A map entry written in BLOCK
  # style — what a YAML formatter rewrites flow maps to — must survive as ONE
  # entry; compact JSON keeps it on a single line (mapfile would otherwise
  # shatter a multi-line block map across array elements).
  cat > "${CLUSTER_YAML}" <<'YAML'
kind: Capi
spec:
  # leading comment
  bootstrap:
    - cilium
    # a comment between entries
    - ccm:
        networking:
          enabled: true
YAML
  run bootstrap::_resolve_entries "${CLUSTER_YAML}" capi
  assert_success
  [ "${#lines[@]}" -eq 2 ]
  [ "${lines[0]}" = '"cilium"' ]
  [ "${lines[1]}" = '{"ccm":{"networking":{"enabled":true}}}' ]
}

@test "_resolve_entries: explicit empty list opts out (lo)" {
  cat > "${CLUSTER_YAML}" <<'YAML'
kind: Lo
spec:
  bootstrap: []
YAML
  run bootstrap::_resolve_entries "${CLUSTER_YAML}" lo
  assert_success
  [ -z "$output" ]
}

# A merge key on the path to spec.bootstrap is the error of the form check
# of the apply paths (bootstrap::_spec_form_error), also next to an own
# spec.bootstrap and when spec holds only the merge key: yq follows it to
# spec.bootstrap and the Go twin does not, so lo reads no entry from such
# a spec. A merge key twice in one mapping is a key twice, which the check
# names first, for the whole file. Go twin:
# TestResolveEntriesRefusesAMergeKeyOnThePath (internal/bootstrap).
@test "_resolve_entries: a merge key on the path to spec.bootstrap is the error of the form check" {
  local src problem
  local -a rows=(
    'kind: Lo\nspec:\n  <<: {bootstrap: [a]}\n' "a merge key (<<)"
    'kind: Lo\nspec:\n  bootstrap: []\n  <<: {bootstrap: [a]}\n' "a merge key (<<)"
    'kind: Lo\nspec:\n  <<: {bootstrap: [a]}\n  bootstrap: [cilium]\n' "a merge key (<<)"
    'kind: Lo\n<<: {spec: {bootstrap: [a]}}\n' "a merge key (<<)"
    'kind: Lo\nspec:\n  <<: {x: 1}\n  <<: {y: 2}\n  bootstrap: []\n' "YAML that lo cannot read"
  )
  while (( ${#rows[@]} > 0 )); do
    src="${rows[0]}" problem="${rows[1]}"
    rows=("${rows[@]:2}")
    printf '%b' "${src}" > "${CLUSTER_YAML}"
    run --separate-stderr bootstrap::_resolve_entries "${CLUSTER_YAML}" lo
    [ "${status}" -eq 1 ] || { echo "${src}: rc ${status}: ${output}"; return 1; }
    [ -z "${output}" ] || { echo "entries for ${src}: ${output}"; return 1; }
    [ "${stderr}" = "[error] bootstrap: ${CLUSTER_YAML} holds ${problem}, which lo does not stack" ] \
      || { echo "stderr for ${src}: ${stderr}"; return 1; }
  done
}

# A document or a spec that is a list or a scalar is the error of the form
# check of the apply paths, never the line of a read that yq cannot do:
# such a node holds no spec.bootstrap, and yq cannot index a list. A null
# spec reads as no spec.bootstrap (the default of the driver). Go twin:
# TestResolveEntriesRefusesADocumentOrASpecThatIsNotAMapping
# (internal/bootstrap).
@test "_resolve_entries: a document or a spec that is not a mapping is the error of the form check" {
  local src problem
  local -a rows=(
    '- kind: Lo\n' "a document that is not a mapping"
    'x\n' "a document that is not a mapping"
    'kind: Lo\nspec: [a]\n' "a spec that is not a mapping"
    'kind: Lo\nspec: x\n' "a spec that is not a mapping"
    'kind: Lo\nspec: 5\n' "a spec that is not a mapping"
  )
  while (( ${#rows[@]} > 0 )); do
    src="${rows[0]}" problem="${rows[1]}"
    rows=("${rows[@]:2}")
    printf '%b' "${src}" > "${CLUSTER_YAML}"
    run --separate-stderr bootstrap::_resolve_entries "${CLUSTER_YAML}" lo
    [ "${status}" -eq 1 ] || { echo "${src}: rc ${status}: ${output}"; return 1; }
    [ -z "${output}" ] || { echo "entries for ${src}: ${output}"; return 1; }
    [ "${stderr}" = "[error] bootstrap: ${CLUSTER_YAML} holds ${problem}, which lo does not stack" ] \
      || { echo "stderr for ${src}: ${stderr}"; return 1; }
  done
  printf 'kind: Lo\nspec: ~\n' > "${CLUSTER_YAML}"
  run --separate-stderr bootstrap::_resolve_entries "${CLUSTER_YAML}" lo
  assert_success
  assert_output "cilium"
  [ -z "${stderr}" ]
}

@test "_resolve_entries: absent bootstrap defaults to cilium for lo" {
  cat > "${CLUSTER_YAML}" <<'YAML'
kind: Lo
spec:
  network: {cidr: 10.0.0.0/16}
YAML
  run bootstrap::_resolve_entries "${CLUSTER_YAML}" lo
  assert_output "cilium"
}

@test "_resolve_entries: absent bootstrap is empty for kubeone (driver owns CNI)" {
  cat > "${CLUSTER_YAML}" <<'YAML'
kind: KubeOne
spec:
  network: {cidr: 10.0.0.0/16}
YAML
  run bootstrap::_resolve_entries "${CLUSTER_YAML}" kubeone
  [ -z "$output" ]
}

@test "_resolve_entries: absent bootstrap is empty for capi and kkp" {
  cat > "${CLUSTER_YAML}" <<'YAML'
kind: Capi
spec:
  provider: {name: hetzner}
YAML
  run bootstrap::_resolve_entries "${CLUSTER_YAML}" capi
  [ -z "$output" ]
  run bootstrap::_resolve_entries "${CLUSTER_YAML}" kkp
  [ -z "$output" ]
}

# A read of the entries that fails, that ends before the last entry, or
# whose last entry is not one complete JSON value, and a read of has() that
# gives neither true nor false, are the error of a file that lo cannot read
# (rc 1), never fewer entries or the default. An empty file has no
# spec.bootstrap (the default). The Go twin (ResolveEntries) reads the spec
# in one parse and has no such reads.
@test "_resolve_entries: a read that does not give every entry in full is an error" {
  local mode text want
  printf 'kind: Lo\nspec:\n  bootstrap:\n    - cilium\n    - ccm: {values: {a: 1}}\n' > "${CLUSTER_YAML}"
  run bootstrap::_resolve_entries "${CLUSTER_YAML}" lo
  assert_success
  [ "${#lines[@]}" -eq 2 ]
  for mode in fail cut chop has-fail has-cut; do
    case "${mode}" in
      has-*) text='.spec | has("bootstrap")' ;;
      *) text='([.spec.bootstrap[]?] | length), .spec.bootstrap[]?' ;;
    esac
    case "${mode}" in
      fail|has-fail) want="bootstrap: yq failed to read ${CLUSTER_YAML} with the exit status 1, so lo does not stack. Make sure that yq runs, then run lo again." ;;
      *) want="bootstrap: ${CLUSTER_YAML} holds YAML that lo cannot read, which lo does not stack" ;;
    esac
    _yq_cut "${text}" "${mode#has-}"
    run bootstrap::_resolve_entries "${CLUSTER_YAML}" lo
    unset -f yq
    [ "${status}" -eq 1 ] || { echo "${mode}: rc ${status}: ${output}"; return 1; }
    assert_output --partial "${want}"
    [[ "$(wc -l < "${YQ_CUT_LOG}")" == 1 ]] || { echo "${mode}: the stub ran $(wc -l < "${YQ_CUT_LOG}") times"; return 1; }
  done
  : > "${CLUSTER_YAML}"
  run bootstrap::_resolve_entries "${CLUSTER_YAML}" lo
  assert_success
  assert_output "cilium"
}

# A read of the entries that fails after the form check (a fault of yq
# itself) gives the one error line of the resolve with the exit status of
# yq, and no error line of yq. The line does not say that the spec is
# wrong. _yq_fault is in tests/test_helper.bash.
@test "_resolve_entries: a failed read names the exit status of yq and prints no error line of yq" {
  local text
  printf 'kind: Lo\nspec:\n  bootstrap:\n    - cilium\n' > "${CLUSTER_YAML}"
  for text in '([.spec.bootstrap[]?] | length), .spec.bootstrap[]?' '.spec | has("bootstrap")'; do
    _yq_fault "${text}" 7
    run --separate-stderr bootstrap::_resolve_entries "${CLUSTER_YAML}" lo
    unset -f yq
    [ "${status}" -eq 1 ] || fail "${text}: rc ${status}"
    [ -z "${output}" ] || fail "${text}: stdout [${output}]"
    [ "${stderr}" = "[error] bootstrap: yq failed to read ${CLUSTER_YAML} with the exit status 7, so lo does not stack. Make sure that yq runs, then run lo again." ] \
      || fail "${text}: stderr [${stderr}]"
  done
}

# A plain .nan in an entry: the JSON of the entries cannot hold it. The
# form check refuses it first, so the resolve is its error (rc 1), never
# fewer entries.
@test "_resolve_entries: a plain .nan in an entry is an error, not a shorter list" {
  printf 'kind: Lo\nspec:\n  bootstrap:\n    - cilium\n    - ccm: {values: {a: .nan}}\n' > "${CLUSTER_YAML}"
  run bootstrap::_resolve_entries "${CLUSTER_YAML}" lo
  [ "${status}" -eq 1 ] || { echo "rc ${status}: ${output}"; return 1; }
  assert_output --partial "bootstrap: ${CLUSTER_YAML} holds a plain .nan or .inf value, which lo does not stack"
  refute_output --partial '"cilium"'
}

# The same rows as the Go twin (TestResolveEntriesRefusesAValueThatJSONCannotHold):
# the form check refuses each value that JSON cannot hold first, by its
# form: a plain .nan or .inf in any case (also .Nan, which YAML reads as a
# string), also in a list and in a map, a tag, a plain key .nan and an
# alias. A quoted ".nan" is a string and passes.
@test "bootstrap::_resolve_entries fails on a value that JSON cannot hold" {
  local v problem
  local -a rows=(
    '.nan' "a plain .nan or .inf value"
    '.NaN' "a plain .nan or .inf value"
    '.inf' "a plain .nan or .inf value"
    '-.Inf' "a plain .nan or .inf value"
    '+.INF' "a plain .nan or .inf value"
    '[1, .nan]' "a plain .nan or .inf value"
    '{b: .inf}' "a plain .nan or .inf value"
    '.Nan' "a plain .nan or .inf value"
    '!!float .nan' "a YAML tag"
    '{.nan: 1}' "a plain mapping key that YAML can read as a number, a bool, a null or a date"
  )
  while (( ${#rows[@]} > 0 )); do
    v="${rows[0]}" problem="${rows[1]}"
    rows=("${rows[@]:2}")
    printf 'kind: Lo\nspec:\n  bootstrap:\n    - cilium: {values: {a: %s}}\n' "${v}" > "${CLUSTER_YAML}"
    run bootstrap::_resolve_entries "${CLUSTER_YAML}" lo
    [ "${status}" -eq 1 ] || { echo "${v}: rc ${status}: ${output}"; return 1; }
    assert_output "[error] bootstrap: ${CLUSTER_YAML} holds ${problem}, which lo does not stack"
  done
  printf 'kind: Lo\nx: &n .nan\nspec:\n  bootstrap:\n    - cilium: {values: {a: *n}}\n' > "${CLUSTER_YAML}"
  run bootstrap::_resolve_entries "${CLUSTER_YAML}" lo
  [ "${status}" -eq 1 ] || { echo "alias: rc ${status}: ${output}"; return 1; }
  assert_output "[error] bootstrap: ${CLUSTER_YAML} holds a YAML anchor or alias, which lo does not stack"
  printf 'kind: Lo\nspec:\n  bootstrap:\n    - cilium: {values: {a: ".nan"}}\n' > "${CLUSTER_YAML}"
  run bootstrap::_resolve_entries "${CLUSTER_YAML}" lo
  [ "${status}" -eq 0 ] || { echo "quoted: rc ${status}: ${output}"; return 1; }
}

# --- entry parser (bootstrap::_parse_entry) ----------------------------------
# Entries arrive as the compact JSON that _resolve_entries emits: a scalar
# ("cilium", "./targets/x", "/abs/x") or a map {"<name-or-path>": <value>}.
# The map value is either the NEW schema (reserved keys values/env/wait) or, for
# backward-compat, the LEGACY whole-map-is-helm-values form.

@test "_parse_entry: bare name resolves to a framework addon, no overrides" {
  local p_name p_dir p_inline p_env p_wait p_deps
  bootstrap::_parse_entry "test.lok8s.dev" '"cilium"' p_name p_dir p_inline p_env p_wait p_deps
  [ "${p_name}" = "cilium" ]
  [ "${p_dir}" = "${PATH_LOK8S}/addons/cilium" ]
  [ -z "${p_inline}" ]
  [ -z "${p_env}" ]
  [ "${p_wait}" = "false" ]
  [ -z "${p_deps}" ]
}

@test "_parse_entry: ./path resolves under the cluster dir" {
  local p_name p_dir p_inline p_env p_wait p_deps
  bootstrap::_parse_entry "test.lok8s.dev" '"./targets/foo"' p_name p_dir p_inline p_env p_wait p_deps
  [ "${p_name}" = "foo" ]
  [ "${p_dir}" = "${PATH_CLUSTERS}/test.lok8s.dev/./targets/foo" ]
  [ -z "${p_inline}" ]
  [ "${p_wait}" = "false" ]
}

@test "_parse_entry: /abs path resolves under PATH_BASE" {
  local p_name p_dir p_inline p_env p_wait p_deps
  bootstrap::_parse_entry "test.lok8s.dev" '"/abs/bar"' p_name p_dir p_inline p_env p_wait p_deps
  [ "${p_name}" = "bar" ]
  [ "${p_dir}" = "${PATH_BASE}/abs/bar" ]
}

@test "_parse_entry: map {values} → inline helm values (chart addon)" {
  # testcni has chart.yaml (setup), so `values:` is allowed.
  local p_name p_dir p_inline p_env p_wait p_deps
  bootstrap::_parse_entry "test.lok8s.dev" \
    '{"testcni":{"values":{"shared_all":"inline","nested":{"k":1}}}}' \
    p_name p_dir p_inline p_env p_wait p_deps
  [ "${p_name}" = "testcni" ]
  [ "$(yq -r '.shared_all' <<<"${p_inline}")" = "inline" ]
  [ "$(yq -r '.nested.k' <<<"${p_inline}")" = "1" ]
  [ -z "${p_env}" ]
  [ "${p_wait}" = "false" ]
  [ -z "${p_deps}" ]
}

@test "_parse_entry: map {values, env, wait} → all three parsed" {
  local p_name p_dir p_inline p_env p_wait p_deps
  bootstrap::_parse_entry "test.lok8s.dev" \
    '{"testcni":{"values":{"a":1},"env":{"LOK8S_USER_FOO":"bar","LOK8S_USER_BAZ":"qux"},"wait":true}}' \
    p_name p_dir p_inline p_env p_wait p_deps
  [ "$(yq -r '.a' <<<"${p_inline}")" = "1" ]
  [ "${p_wait}" = "true" ]
  # env flattened to KEY=VALUE lines (order-independent membership check).
  grep -qx 'LOK8S_USER_FOO=bar' <<<"${p_env}"
  grep -qx 'LOK8S_USER_BAZ=qux' <<<"${p_env}"
}

@test "_parse_entry: legacy map (no reserved key) is the whole-map helm values" {
  # Backward-compat: `- cilium: {encryption: {enabled: true}}` — the value map
  # has no reserved key, so the WHOLE map is the inline helm values.
  local p_name p_dir p_inline p_env p_wait p_deps
  bootstrap::_parse_entry "test.lok8s.dev" \
    '{"testcni":{"encryption":{"enabled":true}}}' \
    p_name p_dir p_inline p_env p_wait p_deps
  [ "${p_name}" = "testcni" ]
  [ "$(yq -r '.encryption.enabled' <<<"${p_inline}")" = "true" ]
  [ -z "${p_env}" ]
  [ "${p_wait}" = "false" ]
  [ -z "${p_deps}" ]
}

@test "_parse_entry: 'values:' on a non-chart (kustomize) target is an error" {
  # A ./targets/ dir with only a kustomization.yaml (no chart.yaml) is not a
  # chart addon — `values:` (helm-only) must be rejected.
  local raw_dir="${PATH_CLUSTERS}/test.lok8s.dev/targets/raw"
  mkdir -p "${raw_dir}"
  cat > "${raw_dir}/kustomization.yaml" <<'YAML'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
YAML
  run bootstrap::_parse_entry "test.lok8s.dev" \
    '{"./targets/raw":{"values":{"x":1}}}' n d i e w x
  assert_failure
  assert_output --partial "not a chart addon"
}

# Values need a chart addon in each form: values:, valueFiles: and the legacy
# form (the whole map is the chart values). addons::render stacks values into
# chart.yaml only, so a target that exists and has no chart.yaml (a kustomize
# target, or an addon whose renderer file has another name) would drop them
# without a word. Each error ends with the fix. An empty map gives no values
# and passes. A legacy map on an addon or a target that does not exist parses
# without a line (the plan reports "addon not found"). A project folder
# addons/cilium without chart.yaml is refused with its path. The Go twins:
# TestParseEntryChartValuesOnNonChartTargetRejected,
# TestParseEntryLegacyMapOnAMissingFolderIsSilent and
# TestParseEntryChartValuesOnABuiltinAddon.
@test "_parse_entry: values on a non-chart target are an error, in each form" {
  local raw_dir="${PATH_CLUSTERS}/test.lok8s.dev/targets/raw"
  local fix="lo stacks values only into chart.yaml, so the render would drop them. First check why the folder has no chart.yaml (for example, a git checkout that is not complete). If the addon has no chart.yaml, remove the values from the entry. To apply those settings, configure the renderer of the addon or patch its manifests"
  mkdir -p "${raw_dir}" "${PATH_CLUSTERS}/test.lok8s.dev/vf" "${PATH_LOK8S}/addons/plain"
  printf 'apiVersion: kustomize.config.k8s.io/v1beta1\nkind: Kustomization\n' > "${raw_dir}/kustomization.yaml"
  printf 'x: 1\n' > "${PATH_CLUSTERS}/test.lok8s.dev/vf/x.yaml"
  printf 'apiVersion: khelm.mgoltzsche.github.com/v2\nkind: ChartRenderer\nmetadata:\n  name: plain\n' \
    > "${PATH_LOK8S}/addons/plain/webhook.yaml"
  run bootstrap::_parse_entry "test.lok8s.dev" '{"./targets/raw":{"x":1}}' n d i e w x
  assert_failure
  assert_output --partial "bootstrap: './targets/raw' sets chart values (the map of the entry) but is not a chart addon (no chart.yaml under "
  assert_output --partial "/targets/raw); chart values are helm-only: ${fix}"
  run bootstrap::_parse_entry "test.lok8s.dev" '{"plain":{"image":{"tag":"v1"}}}' n d i e w x
  assert_failure
  assert_output --partial "bootstrap: 'plain' sets chart values (the map of the entry) but is not a chart addon (no chart.yaml under "
  assert_output --partial "/addons/plain); chart values are helm-only: ${fix}"
  run bootstrap::_parse_entry "test.lok8s.dev" '{"./targets/raw":{"values":{"x":1}}}' n d i e w x
  assert_failure
  assert_output --partial "'values:' is helm-only: ${fix}"
  run bootstrap::_parse_entry "test.lok8s.dev" '{"./targets/raw":{"valueFiles":["./vf/x.yaml"]}}' n d i e w x
  assert_failure
  assert_output --partial "'valueFiles:' is helm-only: ${fix}"
  run bootstrap::_parse_entry "test.lok8s.dev" '{"./targets/raw":{}}' n d i e w x
  assert_success
  run bootstrap::_parse_entry "test.lok8s.dev" '{"nope":{"x":1}}' n d i e w x
  assert_success
  assert_output ""
  run bootstrap::_parse_entry "test.lok8s.dev" '{"./targets/absent":{"x":1}}' n d i e w x
  assert_success
  assert_output ""
  mkdir -p "${PATH_LOK8S}/addons/cilium"
  printf 'resources: []\n' > "${PATH_LOK8S}/addons/cilium/kustomization.yaml"
  run bootstrap::_parse_entry "test.lok8s.dev" '{"cilium":{"x":1}}' n d i e w x
  assert_failure
  assert_output --partial "(no chart.yaml under ${PATH_LOK8S}/addons/cilium); chart values are helm-only: ${fix}"
}

@test "_parse_entry: map-valued env entry is rejected (the ccm-break case)" {
  # `env:` takes KEY: scalar only. A map value — e.g. the hcloud CCM chart's own
  # top-level `env:` block accidentally left at the reserved-key level instead of
  # nested under `values:` — would tostring-flatten to a bogus string. Reject it.
  run bootstrap::_parse_entry "test.lok8s.dev" \
    '{"testcni":{"env":{"ROBOT_ENABLED":{"value":"true"}}}}' n d i e w x
  assert_failure
  assert_output --partial "env: values must be scalars"
}

@test "_parse_entry: env as a list (wrong CONTAINER type) is rejected" {
  # The env CONTAINER must be a map of KEY: scalar. A YAML list — e.g. someone
  # writing `env: [LOK8S_USER_FOO=bar]` expecting docker-style entries — would
  # make to_entries[] emit bogus numeric keys (0=…). Reject the container itself.
  run bootstrap::_parse_entry "test.lok8s.dev" \
    '{"testcni":{"env":["LOK8S_USER_FOO=bar"]}}' n d i e w x
  assert_failure
  assert_output --partial "env: must be a map"
}

@test "_parse_entry: env as a scalar (wrong CONTAINER type) is rejected" {
  # A scalar `.env` (e.g. `env: LOK8S_USER_FOO=bar`) would make to_entries[]
  # error — reject the container type up front with a clear message.
  run bootstrap::_parse_entry "test.lok8s.dev" \
    '{"testcni":{"env":"LOK8S_USER_FOO=bar"}}' n d i e w x
  assert_failure
  assert_output --partial "env: must be a map"
}

@test "_parse_entry: multi-key map entry is rejected" {
  # A bootstrap entry must be a SINGLE-key map; two keys is a config mistake.
  run bootstrap::_parse_entry "test.lok8s.dev" \
    '{"testcni":{"wait":true},"other":{"wait":false}}' n d i e w x
  assert_failure
  assert_output --partial "single-key map"
}

@test "_parse_entry: non-boolean wait is rejected" {
  # `wait: yes` (or on/1) must NOT silently become a non-barrier — only a real
  # boolean true/false is accepted.
  run bootstrap::_parse_entry "test.lok8s.dev" \
    '{"testcni":{"wait":"yes"}}' n d i e w x
  assert_failure
  assert_output --partial "non-boolean wait"
}

@test "_parse_entry: map entry with a non-map value is rejected" {
  # A map-form entry's VALUE must itself be a map (the {values,env,wait} schema
  # or legacy chart values) or null. A scalar — `- addon: true` → {"addon":true}
  # — or a sequence — `- addon: []` → {"addon":[]} — would let the reserved-key /
  # legacy-values logic run yq '.values'/'.wait' against a scalar/seq. Reject it.
  run bootstrap::_parse_entry "test.lok8s.dev" '{"testcni":true}' n d i e w x
  assert_failure
  assert_output --partial "entry value must be a map"

  run bootstrap::_parse_entry "test.lok8s.dev" '{"testcni":[]}' n d i e w x
  assert_failure
  assert_output --partial "entry value must be a map"
}

@test "_parse_entry: env: key with an illegal shell name is rejected" {
  # Each env: key is exported VERBATIM by _apply_one, so it must be a valid POSIX
  # shell variable name. A name with a '-' would make `export` fail/misbehave.
  run bootstrap::_parse_entry "test.lok8s.dev" \
    '{"testcni":{"env":{"MY-VAR":"x"}}}' n d i e w x
  assert_failure
  assert_output --partial "not a valid shell variable name"

  # A leading-digit name is equally invalid.
  run bootstrap::_parse_entry "test.lok8s.dev" \
    '{"testcni":{"env":{"1X":"y"}}}' n d i e w x
  assert_failure
  assert_output --partial "not a valid shell variable name"
}

# --- env wiring: env: {…} → exported around addons::render --------------------

# The Secret plugin's keys-only setting is internal to `lo build --keys-only`:
# an addon render pins it to 0 on the kustomize child, after the entry's env
# and whatever the shell exported (Go: render.Build).
@test "addons::render pins the Secret plugin's keys-only setting to 0" {
  export KENV="${BATS_TEST_TMPDIR}/kenv"
  kustomize() {
    printf 'keys-only=%s\n' "${LOK8S_INTERNAL_SECRETS_KEYS_ONLY-<unset>}" > "${KENV}"
    echo "apiVersion: v1"; echo "kind: ConfigMap"; echo "metadata:"; echo "  name: x"
  }
  export -f kustomize
  export LOK8S_INTERNAL_SECRETS_KEYS_ONLY=1 LOK8S_SECRETS_DISABLE=1
  run addons::render "${ADDON_DIR}" "lo" "hetzner" ""
  assert_success
  [ "$(cat "${KENV}")" = "keys-only=0" ]
  # An entry env line that names it is refused: see "addons::render refuses
  # an env line that sets one of lo's own variables".
}

# addons::render refuses an entry env line that sets one of lo's own
# variables itself: the engine refuses such an entry before the render, and
# this is the backstop for any other caller. kustomize does not run. Go:
# TestRenderRefusesProtectedEnv.
@test "addons::render refuses an env line that sets one of lo's own variables" {
  _no_mint_addon
  local name
  for name in LOK8S_SECRETS_NO_MINT LOK8S_SECRETS_DISABLE LOK8S_INTERNAL_SECRETS_KEYS_ONLY \
      KUSTOMIZE_PLUGIN_HOME PATH_SECRETS; do
    rm -f "${KENV}"
    run addons::render "${NO_MINT_ADDON}" "lo" "" "" $'LOK8S_USER_FOO=x\n'"${name}=0"
    assert_failure
    assert_output "[error] addons::render: env: may not set ${name}"
    [ ! -e "${KENV}" ] || { echo "kustomize ran"; return 1; }
  done
  run addons::render "${NO_MINT_ADDON}" "lo" "" "" "LOK8S_USER_FOO=x"
  assert_success
  [ -e "${KENV}" ]
}

# --- no-mint: a real addon render checks the Secret plugin ---------------------

# _no_mint_addon: an addon without chart.yaml (no values to stack), a
# kustomize that records the plugin home it gets, and a yq that passes the
# stream through (the render's last step, not under test here).
_no_mint_addon() {
  NO_MINT_ADDON="${BATS_TEST_TMPDIR}/plain-addon"
  mkdir -p "${NO_MINT_ADDON}"
  printf 'resources: []\n' > "${NO_MINT_ADDON}/kustomization.yaml"
  export KENV="${BATS_TEST_TMPDIR}/kenv"
  kustomize() {
    printf 'home=%s\n' "${KUSTOMIZE_PLUGIN_HOME-<unset>}" > "${KENV}"
    echo "apiVersion: v1"; echo "kind: ConfigMap"; echo "metadata:"; echo "  name: x"
  }
  yq() { cat; }
  export -f kustomize yq
}

# With LOK8S_SECRETS_NO_MINT set, a real render refuses a Secret plugin
# without the no-mint run before kustomize runs: an older plugin ignores the
# switch and generates values into the store. Go:
# TestRenderNoMintRefusesAPluginWithoutTheNoMintRun.
@test "addons::render with no-mint refuses a Secret plugin without the no-mint run" {
  _no_mint_addon
  export LOK8S_SECRETS_NO_MINT=1
  local caps
  for caps in $'dry-run\nkeys-only\n' ""; do
    rm -f "${KENV}" "${BATS_TEST_TMPDIR}/plugin-runs"
    no_mint_plugin "${KUSTOMIZE_PLUGIN_HOME}" "${caps}"
    run addons::render "${NO_MINT_ADDON}" "lo" "" ""
    assert_failure
    assert_output "[error] the Secret plugin .kustomize/secrets.lok8s.dev/v1/secret/Secret does not have the no-mint run (LOK8S_SECRETS_NO_MINT is set, and an older plugin ignores it and generates values): run 'lo toolchain install' to install the plugin of this lo"
    [ "$(no_mint_probes)" = 1 ]
    [ ! -e "${KENV}" ] || { echo "kustomize ran"; return 1; }
  done
}

# A plugin with the no-mint run passes, and kustomize gets the plugin home
# that the check probed. Without the plugin, the line names the render. Go:
# TestRenderNoMintAcceptsAPluginWithTheNoMintRun.
@test "addons::render with no-mint renders with the Secret plugin that it checked" {
  _no_mint_addon
  export LOK8S_SECRETS_NO_MINT=1
  no_mint_plugin "${KUSTOMIZE_PLUGIN_HOME}" $'dry-run\nkeys-only\nno-mint\n'
  run addons::render "${NO_MINT_ADDON}" "lo" "" ""
  assert_success
  [ "$(no_mint_probes)" = 1 ]
  [ "$(cat "${KENV}")" = "home=${KUSTOMIZE_PLUGIN_HOME}" ]

  rm -f "${KENV}" "${KUSTOMIZE_PLUGIN_HOME}/secrets.lok8s.dev/v1/secret/Secret"
  run addons::render "${NO_MINT_ADDON}" "lo" "" ""
  assert_failure
  assert_output "[error] addons::render: LOK8S_SECRETS_NO_MINT is set, but the Secret plugin .kustomize/secrets.lok8s.dev/v1/secret/Secret does not exist, so kustomize could load another form of the plugin (a Go plugin, Secret.so) that lo does not check: run 'lo toolchain install' to install the plugin of this lo"
  [ ! -e "${KENV}" ] || { echo "kustomize ran"; return 1; }
}

# A dry run checks too, with and without --allow-generators: the switch wins
# over a dry run, and a plugin that has the dry run but not the no-mint run
# would report a value that it would generate instead of failing. The check
# probes the plugin of the real home. A plugin with the no-mint run renders:
# kustomize gets the checked home with --allow-generators and the
# boundary's home without it. Go: TestRenderDryRunNoMintChecksThePlugin.
@test "addons::render with no-mint checks the Secret plugin in a dry run" {
  _no_mint_addon
  export LOK8S_SECRETS_NO_MINT=1
  local bootstrap_dry_boundary="${BATS_TEST_TMPDIR}/boundary" bootstrap_dry_run=1 bootstrap_allow_generators want
  mkdir -p "${bootstrap_dry_boundary}/tmp"
  for bootstrap_allow_generators in 0 1; do
    rm -f "${KENV}" "${BATS_TEST_TMPDIR}/plugin-runs"
    no_mint_plugin "${KUSTOMIZE_PLUGIN_HOME}" $'dry-run\nkeys-only\n'
    run addons::render "${NO_MINT_ADDON}" "lo" "" ""
    assert_failure
    assert_output "[error] the Secret plugin .kustomize/secrets.lok8s.dev/v1/secret/Secret does not have the no-mint run (LOK8S_SECRETS_NO_MINT is set, and an older plugin ignores it and generates values): run 'lo toolchain install' to install the plugin of this lo"
    [ "$(no_mint_probes)" = 1 ]
    [ ! -e "${KENV}" ] || { echo "kustomize ran"; return 1; }

    no_mint_plugin "${KUSTOMIZE_PLUGIN_HOME}" $'dry-run\nkeys-only\nno-mint\n'
    run addons::render "${NO_MINT_ADDON}" "lo" "" ""
    assert_success
    want="${bootstrap_dry_boundary}/plugins"
    (( ! bootstrap_allow_generators )) || want="${KUSTOMIZE_PLUGIN_HOME}"
    [ "$(cat "${KENV}")" = "home=${want}" ]
  done
}

# A relative KUSTOMIZE_PLUGIN_HOME resolves from the working directory: the
# check probes the plugin there, and kustomize gets that home as an
# absolute path. kustomize runs an exec plugin from the kustomization
# directory, where a relative home would name another plugin. Go:
# TestPluginChecksResolveARelativeHome (the home that the check returns,
# which addons.Render gives kustomize).
@test "addons::render with no-mint gives kustomize a relative plugin home as an absolute path" {
  _no_mint_addon
  no_mint_plugin "${KUSTOMIZE_PLUGIN_HOME}" $'dry-run\nkeys-only\nno-mint\n'
  local abs="${KUSTOMIZE_PLUGIN_HOME}"
  cd "$(dirname "${abs}")"
  export LOK8S_SECRETS_NO_MINT=1 KUSTOMIZE_PLUGIN_HOME="$(basename "${abs}")"
  run addons::render "${NO_MINT_ADDON}" "lo" "" ""
  assert_success
  [ "$(no_mint_probes)" = 1 ]
  [ "$(cat "${KENV}")" = "home=${abs}" ]
}

# With the switch off, the plugin is not probed. Go:
# TestRenderNoMintOffDoesNotProbe.
@test "addons::render with no-mint off does not probe the Secret plugin" {
  _no_mint_addon
  no_mint_plugin "${KUSTOMIZE_PLUGIN_HOME}" $'dry-run\nkeys-only\n'
  local value
  for value in "" 0 false; do
    rm -f "${KENV}"
    export LOK8S_SECRETS_NO_MINT="${value}"
    run addons::render "${NO_MINT_ADDON}" "lo" "" ""
    assert_success
    [ "$(no_mint_probes)" = 0 ]
    [ -e "${KENV}" ]
  done
}

@test "bootstrap::apply passes env: overrides to the render only, never the orchestration shell" {
  # The entry's `env:` reaches the render's processes (kustomize, envsubst:
  # render's envsubst whitelist picks up LOK8S_USER_*/LOK8S_SPEC_* names) and
  # nothing else: the apply in the orchestration shell never sees it (the Go
  # twin passes it to the render process only).
  export KCAP="${BATS_TEST_TMPDIR}/kustomize_env" ACAP="${BATS_TEST_TMPDIR}/kubectl_env"
  : > "${KCAP}"; : > "${ACAP}"
  kustomize() {
    printf '%s\n' "${LOK8S_USER_TESTVAR:-UNSET}" > "${KCAP}"
    printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: x\n'
  }
  kubectl() {
    printf '%s\n' "${LOK8S_USER_TESTVAR:-UNSET}" >> "${ACAP}"
    [[ " $* " != *" -f - "* ]] || cat >/dev/null
    return 0
  }
  export -f kustomize kubectl

  cat > "${CLUSTER_YAML}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: e2e-test
spec:
  provider:
    name: hetzner
  bootstrap:
    - testcni:
        env:
          LOK8S_USER_TESTVAR: hello
YAML

  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  [ "$(cat "${KCAP}")" = "hello" ]
  [ -s "${ACAP}" ]
  ! grep -qv '^UNSET$' "${ACAP}"

}

# --- scheduler: parallel batches split by wait: true barriers ----------------

@test "bootstrap::apply runs non-barrier entries concurrently; wait:true serializes" {
  # Pin parallelism so the overlap assertions are deterministic regardless of the
  # ambient env (a CI runner exporting LOK8S_BOOTSTRAP_PARALLEL=1 would serialize).
  export LOK8S_BOOTSTRAP_PARALLEL=8
  # Mock the per-entry apply with a timestamped START/END log + a fixed sleep so
  # we can assert real-time interleaving from the line order in the log.
  local log="${BATS_TEST_TMPDIR}/order.log"
  : > "${log}"
  bootstrap::_apply_one() {
    local name="$1"
    printf 'START %s\n' "${name}" >> "${log}"
    sleep 0.4
    printf 'END %s\n' "${name}" >> "${log}"
    return 0
  }

  # Five framework addons must exist (the -d addon_dir guard).
  local n
  for n in a b c d e; do mkdir -p "${PATH_LOK8S}/addons/${n}"; done

  cat > "${CLUSTER_YAML}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: e2e-test
spec:
  provider:
    name: hetzner
  bootstrap:
    - a
    - b
    - c: { wait: true }
    - d
    - e
YAML

  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success

  # 1-based line number of the first exact-match line, or empty.
  ln() { grep -n -- "^$1\$" "${log}" | head -1 | cut -d: -f1; }
  local sa eb_ sb ea_ sc ec_ sd se
  sa=$(ln "START a"); sb=$(ln "START b"); ea_=$(ln "END a"); eb_=$(ln "END b")
  sc=$(ln "START c"); ec_=$(ln "END c"); sd=$(ln "START d"); se=$(ln "START e")

  # a and b overlap: each STARTED before the other ENDED.
  [ "${sa}" -lt "${eb_}" ]
  [ "${sb}" -lt "${ea_}" ]

  # Barrier c: it STARTS only after BOTH a and b have ENDED.
  [ "${sc}" -gt "${ea_}" ]
  [ "${sc}" -gt "${eb_}" ]

  # d and e (after the barrier) START only after c has ENDED.
  [ "${sd}" -gt "${ec_}" ]
  [ "${se}" -gt "${ec_}" ]
}

@test "bootstrap::apply: a failed LEAF skips nothing; all independents still apply (rc=1)" {
  # THE live-run regression pin: a failed LEAF (nothing depends on it) must NOT
  # halt the bootstrap — every unrelated entry still applies. a/b/c are independent
  # leaves; b fails. All three still run, apply reports non-zero (b failed), NO entry
  # is skipped (a leaf failure invalidates no dependents), no orphan job is left, and
  # the scheduler's rc temp dir is removed. (Before the fix, b's failure stopped the
  # world and starved unrelated consumers — networking/cnpg/harbor in the live run.)
  # Pin parallelism so all three launch in one wave regardless of the ambient
  # LOK8S_BOOTSTRAP_PARALLEL.
  export LOK8S_BOOTSTRAP_PARALLEL=8
  local done_log="${BATS_TEST_TMPDIR}/done.log"
  : > "${done_log}"
  bootstrap::_apply_one() {
    local name="$1"
    sleep 0.1
    printf '%s\n' "${name}" >> "${done_log}"
    [ "${name}" = "b" ] && return 1
    return 0
  }
  # Capture the scheduler's rc temp dir (the only `mktemp -d` reached here, since
  # _apply_one is stubbed) so we can assert it is cleaned up afterward.
  local rcdir_marker="${BATS_TEST_TMPDIR}/rcdir_path"
  : > "${rcdir_marker}"
  mktemp() {
    if [ "$1" = "-d" ]; then
      local d; d="$(command mktemp -d "${BATS_TEST_TMPDIR}/rcdir.XXXXXX")"
      printf '%s\n' "${d}" > "${rcdir_marker}"
      printf '%s\n' "${d}"
      return 0
    fi
    command mktemp "$@"
  }
  local n
  for n in a b c; do mkdir -p "${PATH_LOK8S}/addons/${n}"; done
  cat > "${CLUSTER_YAML}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: e2e-test
spec:
  provider:
    name: hetzner
  bootstrap:
    - a
    - b
    - c
YAML
  # Call directly (NOT via `run`, which forks a subshell) so the scheduler's
  # background jobs land in THIS shell's job table — lets us prove no orphan
  # survives. Redirect stderr so we can assert NOTHING was skipped. `|| rc=$?`
  # keeps a non-zero from tripping bats' errexit.
  local err_log="${BATS_TEST_TMPDIR}/err.log"
  local rc=0
  bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" \
    2>"${err_log}" || rc=$?
  [ "${rc}" -ne 0 ]

  # All three ran (a leaf failure skips nothing) — no unrelated entry starved.
  run wc -l < "${done_log}"
  assert_output "3"

  # NOTHING was skipped — a failed leaf has no dependents to invalidate.
  ! grep -q 'skipping' "${err_log}"

  # No surviving background jobs. `jobs -p` must run in the current shell (not a
  # `$()`/`run` subshell, which has its own empty job table) — redirect to a file.
  jobs -p > "${BATS_TEST_TMPDIR}/jobs_after"
  [ ! -s "${BATS_TEST_TMPDIR}/jobs_after" ]

  # The scheduler's rc temp dir was removed.
  local rcdir; rcdir="$(cat "${rcdir_marker}")"
  [ -n "${rcdir}" ]
  [ ! -d "${rcdir}" ]
}

@test "bootstrap::apply PARALLEL=1: an independent entry behind a failure still runs (later wave)" {
  # THE anti-starvation pin. Every other failure test launches the independent
  # sibling in the SAME wave as the failing entry (LOK8S_BOOTSTRAP_PARALLEL=8), so
  # the OLD stop-the-world code — which `break`s the whole run on the first failure
  # — would have passed them too: the sibling was already in flight before the
  # failure surfaced. That proves nothing about work that hasn't launched yet.
  #
  # Here cap=1 forces strictly one entry per wave: `a` (fails) launches and is
  # reaped ALONE, so its failure surfaces BEFORE `b` (independent, no deps, and
  # positioned AFTER `a`) ever gets a slot. With the fix, `b` STILL launches in the
  # next wave (an unrelated leaf is never starved by a prior failure). Under the old
  # stop-the-world behavior it would be starved — a real regression this pins.
  export LOK8S_BOOTSTRAP_PARALLEL=1
  local done_log="${BATS_TEST_TMPDIR}/done.log"
  : > "${done_log}"
  bootstrap::_apply_one() {
    local name="$1"
    sleep 0.1
    printf '%s\n' "${name}" >> "${done_log}"
    [ "${name}" = "a" ] && return 1   # the FIRST entry fails
    return 0
  }
  # Capture the scheduler's rc temp dir (the only `mktemp -d` reached here, since
  # _apply_one is stubbed) so we can assert it is cleaned up afterward.
  local rcdir_marker="${BATS_TEST_TMPDIR}/rcdir_path"
  : > "${rcdir_marker}"
  mktemp() {
    if [ "$1" = "-d" ]; then
      local d; d="$(command mktemp -d "${BATS_TEST_TMPDIR}/rcdir.XXXXXX")"
      printf '%s\n' "${d}" > "${rcdir_marker}"
      printf '%s\n' "${d}"
      return 0
    fi
    command mktemp "$@"
  }
  local n
  for n in a b; do mkdir -p "${PATH_LOK8S}/addons/${n}"; done
  cat > "${CLUSTER_YAML}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: e2e-test
spec:
  provider:
    name: hetzner
  bootstrap:
    - a
    - b
YAML
  # Call directly (NOT via `run`, which forks a subshell) so the scheduler's
  # background jobs land in THIS shell's job table — lets us prove no orphan
  # survives. Redirect stderr so we can assert NOTHING was skipped. `|| rc=$?`
  # keeps a non-zero from tripping bats' errexit.
  local err_log="${BATS_TEST_TMPDIR}/err.log"
  local rc=0
  bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" \
    2>"${err_log}" || rc=$?

  # apply reports failure (a failed).
  [ "${rc}" -ne 0 ]

  # a ran and failed; b — starved behind a's failure at cap=1 — STILL applied in a
  # LATER wave. This exact assertion FAILS under the old stop-the-world `break`.
  grep -qx 'a' "${done_log}"
  grep -qx 'b' "${done_log}"

  # NOTHING was skipped — a failed leaf has no dependents to invalidate.
  ! grep -q 'skipping' "${err_log}"

  # No surviving background jobs. `jobs -p` must run in the current shell (not a
  # `$()`/`run` subshell, which has its own empty job table) — redirect to a file.
  jobs -p > "${BATS_TEST_TMPDIR}/jobs_after"
  [ ! -s "${BATS_TEST_TMPDIR}/jobs_after" ]

  # The scheduler's rc temp dir was removed.
  local rcdir; rcdir="$(cat "${rcdir_marker}")"
  [ -n "${rcdir}" ]
  [ ! -d "${rcdir}" ]
}

@test "bootstrap::apply throttle frees a slot when ANY job finishes (not just the oldest)" {
  # Verify the free-any-slot throttle: with a low cap and one slow leading entry,
  # the faster trailing entries must still complete promptly — they can't be
  # blocked waiting on the oldest (slow) pid.
  (( BASH_VERSINFO[0] > 5 || (BASH_VERSINFO[0] == 5 && BASH_VERSINFO[1] >= 1) )) \
    || skip "wait -n -p needs bash 5.1+ (FIFO fallback is order-sensitive)"
  export LOK8S_BOOTSTRAP_PARALLEL=2
  local log="${BATS_TEST_TMPDIR}/throttle.log"
  : > "${log}"
  bootstrap::_apply_one() {
    local name="$1"
    if [ "${name}" = "a" ]; then sleep 0.8; else sleep 0.1; fi
    printf '%s\n' "${name}" >> "${log}"
    return 0
  }
  local n; for n in a b c d; do mkdir -p "${PATH_LOK8S}/addons/${n}"; done
  cat > "${CLUSTER_YAML}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: e2e-test
spec:
  provider:
    name: hetzner
  bootstrap:
    - a
    - b
    - c
    - d
YAML
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success
  # All four completed.
  run wc -l < "${log}"
  assert_output "4"
  # 'a' started first but is slowest: with free-any throttling b/c/d finish while
  # 'a' is still running, so 'a' is recorded LAST. (FIFO-on-oldest would block on
  # 'a' and let 'd' land last instead.)
  run tail -1 "${log}"
  assert_output "a"
}

@test "bootstrap::apply FIFO reap fallback: rc accounting + completeness hold" {
  # Force the bash<5.1 FIFO fallback in _reap_one (wait on the OLDEST pid) even on
  # a newer bash, by stubbing the feature probe to report unavailable. That path
  # is the only one on bash<5.1 and is otherwise uncovered here — the throttle
  # test above skips when `wait -n -p` is unavailable, which it isn't on this
  # runner. We assert the two invariants that must hold on BOTH reap paths: every
  # entry still runs, and a failing entry still propagates to a non-zero rc.
  bootstrap::_have_wait_n_p() { return 1; }
  export LOK8S_BOOTSTRAP_PARALLEL=2
  local log="${BATS_TEST_TMPDIR}/fifo.log"
  : > "${log}"
  bootstrap::_apply_one() {
    local name="$1"
    sleep 0.1
    printf '%s\n' "${name}" >> "${log}"
    # One entry fails so we prove rc accounting survives the FIFO reap+prune.
    [ "${name}" = "c" ] && return 1
    return 0
  }
  local n; for n in a b c d; do mkdir -p "${PATH_LOK8S}/addons/${n}"; done
  cat > "${CLUSTER_YAML}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: e2e-test
spec:
  provider:
    name: hetzner
  bootstrap:
    - a
    - b
    - c
    - d
YAML
  # Call directly (NOT via `run`) so the scheduler's background jobs land in THIS
  # shell's job table — lets us prove no orphan survives. `|| rc=$?` keeps the
  # non-zero from tripping bats' errexit.
  local rc=0
  bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" || rc=$?

  # rc accounting: the failing entry 'c' propagated through the FIFO reap path.
  [ "${rc}" -ne 0 ]

  # Completeness: all four entries ran (the FIFO reap pruned finished jobs so new
  # ones could launch — no entry was starved or dropped).
  run wc -l < "${log}"
  assert_output "4"

  # No surviving background jobs (no orphan left by the FIFO reap+drain).
  jobs -p > "${BATS_TEST_TMPDIR}/jobs_after"
  [ ! -s "${BATS_TEST_TMPDIR}/jobs_after" ]
}

# --- immutable/terminating conflict: park + batched heal ---------------------

@test "bootstrap: a background immutable conflict PARKS, then fails fast non-interactively (no --force)" {
  # A background kapply runs non-interactive, so on an immutable/terminating conflict
  # it cannot prompt — it errors. _reap_one must PARK the entry (not fail it inline),
  # and at the drain _resolve_parked must fail-fast (no tty, no --force) with a
  # --force hint + skip its dependents. Stub _apply_one to emit kubectl's immutable
  # marker + fail for the gate entry 'b'.
  bootstrap::_apply_one() {
    local name="$1"
    if [ "${name}" = "b" ]; then
      echo "The Deployment \"b\" is invalid: spec.selector: field is immutable" >&2
      return 1
    fi
    return 0
  }
  local n; for n in a b c; do mkdir -p "${PATH_LOK8S}/addons/${n}"; done
  cat > "${CLUSTER_YAML}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: e2e-test
spec:
  provider:
    name: hetzner
  bootstrap:
    - a
    - b:
        wait: true
    - c
YAML
  # Call directly (background jobs → this shell); `|| rc=$?` keeps the non-zero from
  # tripping bats' errexit. Combined output → a file we grep.
  local out="${BATS_TEST_TMPDIR}/park.out" rc=0
  bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" > "${out}" 2>&1 || rc=$?

  # Non-interactive + no --force → the parked heal fails the run.
  [ "${rc}" -ne 0 ]
  # It PARKED (deferred), not plain-failed: the reap park marker appears ...
  grep -q 'will confirm at the end' "${out}"
  # ... the underlying kubectl conflict detail is surfaced (not silently dropped on
  # park) so the user can resolve by hand ...
  grep -q 'field is immutable' "${out}"
  # ... and the batched drain resolve gave the actionable --force hint.
  grep -q 'needs recreate' "${out}"
  grep -q -- '--force' "${out}"
  # 'c' waits on the gate 'b'; a failed heal skips it (dependents BFS).
  grep -q 'skipping' "${out}"
}

# The re-apply of a parked entry gets the memory of the Helm hooks of its
# first run (_BS_HOOK_GONE, a file in the private dir of the scheduler): the
# first run of b keeps a copy in it, and the re-apply of b reads that copy.
# Each entry has its own file, named by the index of the entry. b (index 0)
# waits for a (index 1), so the launch order is not the order of the
# indexes: a file named by the launch order goes to another entry. The Go
# twin: TestParkedReapplyGetsTheHookMemory.
@test "bootstrap: a parked entry re-applies with the memory of the Helm hooks of its first run" {
  local seen="${BATS_TEST_TMPDIR}/seen" n
  : > "${seen}"
  bootstrap::_apply_one() {
    local name="$1" memory="${_BS_HOOK_GONE:-}"
    if [[ -z "${memory}" ]]; then
      echo "${name} no memory" >> "${seen}"
      return 0
    fi
    echo "${name} ${memory##*/} memory=$(paste -sd, "${memory}" 2>/dev/null)" >> "${seen}"
    echo "${name}-copy" >> "${memory}"
    if [[ "${name}" == b && ! -e "${BATS_TEST_TMPDIR}/b.once" ]]; then
      touch "${BATS_TEST_TMPDIR}/b.once"
      echo 'The Deployment "b" is invalid: spec.selector: field is immutable' >&2
      return 1
    fi
    return 0
  }
  for n in a b; do mkdir -p "${PATH_LOK8S}/addons/${n}"; done
  cat > "${CLUSTER_YAML}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: e2e-test
spec:
  provider:
    name: hetzner
  bootstrap:
    - b:
        dependsOn: [a]
    - a
YAML
  local out="${BATS_TEST_TMPDIR}/park.out" rc=0
  LOK8S_FORCE_RECREATE=1 bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" > "${out}" 2>&1 || rc=$?
  [[ "${rc}" == 0 ]] || fail "rc ${rc}: $(cat "${out}")"
  grep -q 'will confirm at the end' "${out}" || fail "b did not park: $(cat "${out}")"
  [[ "$(LC_ALL=C sort "${seen}" | paste -sd'|' -)" == 'a 1.gone memory=|b 0.gone memory=|b 0.gone memory=b-copy' ]] \
    || fail "the runs saw: $(cat "${seen}")"
  [[ "$(head -n 1 "${seen}")" == 'a 1.gone memory=' ]] || fail "a did not run first: $(cat "${seen}")"
}

@test "bootstrap::_resolve_parked: --force auto-recreates a parked entry (no prompt)" {
  # Directly exercise the ACCEPT branch: with LOK8S_FORCE_RECREATE set, _resolve_parked
  # re-applies each parked entry with force, one at a time in a background worker that
  # it waits for (kapply deletes+recreates; the worker is in _BS_INFLIGHT, so a cancel
  # stops it), and marks it completed — no tty prompt, dependents NOT skipped. Relies on dynamic
  # scoping for the launch locals, so we set them in a wrapper that calls it.
  local applied="${BATS_TEST_TMPDIR}/reapplied.log"; : > "${applied}"
  bootstrap::_apply_one() { echo "$1" >> "${applied}"; return 0; }
  bootstrap::_skip_dependents() { echo "skip:$1"; }   # must NOT run on a clean heal

  _run_resolve() {
    local -a _names=(addonA) _dirs=(/x) _inlines=("") _envs=("") _waits=("false")
    local -A _istarget=()
    local kind=lo provider_name=hetzner kubeconfig=/kc
    declare -gA _BS_COMPLETED=(); _BS_DONE=0; _BS_OVERALL_RC=0; _BS_PARKED=(0)
    export LOK8S_FORCE_RECREATE=1
    bootstrap::_resolve_parked
    echo "rc=${_BS_OVERALL_RC} done=${_BS_DONE} done0=${_BS_COMPLETED[0]:-}"
  }
  run _run_resolve
  assert_success
  assert_output --partial "recreated"              # "✓ addonA · recreated"
  assert_output --partial "rc=0 done=1 done0=1"     # completed cleanly, no failure
  refute_output --partial "skip:"                   # dependents NOT skipped on success
  # the re-apply ran exactly once for the parked entry
  run cat "${applied}"
  assert_output "addonA"
}

# --- the batched prompt must name what a `y` destroys -----------------------
#
# Accepting at this prompt re-applies every parked entry under
# LOK8S_FORCE_RECREATE=1, which makes kapply::_confirm_ns_finalize return 0
# WITHOUT asking. So the pointed per-namespace confirm never runs, and whatever
# this prompt does not say is not said at all.
#
# On 2026-07-30 it said only "restarts pods". One `y` force-finalized
# kubehz-system, mla and element on the dev cluster — CNPG volumes, the
# runtime-minted PATs and the minio buckets went with them.

# Drive _resolve_parked through the real dynamic-scope contract, capturing the
# prompt instead of writing it to a tty bats does not have. Answers "n": these
# tests are about the TEXT, and declining keeps the heal out of the picture.
_run_prompt() {   # <prompt-capture-file> [stuck-ns...]
  local capture="${1}"; shift
  bootstrap::_interactive() { return 0; }
  bootstrap::_ask() { printf '%s' "${1}" > "${capture}"; return 1; }
  bootstrap::_skip_dependents() { :; }
  bootstrap::_apply_one() { :; }
  local -a _names=(addonA) _dirs=(/x) _inlines=("") _envs=("") _waits=("false")
  local -A _istarget=()
  local kind=lo provider_name=hetzner kubeconfig=/kc
  declare -gA _BS_COMPLETED=(); _BS_DONE=0; _BS_OVERALL_RC=0
  _BS_PARKED=(0); _BS_PARKED_NS=("${@}")
  unset LOK8S_FORCE_RECREATE
  bootstrap::_resolve_parked
}

@test "bootstrap::_resolve_parked: the prompt NAMES every namespace a 'y' force-finalizes" {
  local p="${BATS_TEST_TMPDIR}/prompt.txt"
  _run_prompt "${p}" kubehz-system mla element

  run cat "${p}"
  # Every namespace named — an operator cannot consent to destroying something
  # the prompt never mentioned.
  assert_output --partial "kubehz-system"
  assert_output --partial "mla"
  assert_output --partial "element"
  # …and named as DESTRUCTION, not as a restart. These three phrases are the
  # difference between the wording that lost three namespaces and one that
  # would not have.
  assert_output --partial "FORCE-FINALIZED"
  assert_output --partial "COMPLETES their deletion"
  assert_output --partial "DESTROYED IRREVERSIBLY"
  # The pre-existing sealed-Secret warning must survive alongside it.
  assert_output --partial "RE-KEYED"
  assert_output --partial "[y/N]"
}

@test "bootstrap::_resolve_parked: no stuck namespace → no namespace warning" {
  # A warning printed on every heal is one nobody reads by the third time. With
  # nothing to force-finalize the destructive block must be absent — that is
  # what keeps it meaningful when it does appear.
  local p="${BATS_TEST_TMPDIR}/prompt.txt"
  _run_prompt "${p}"

  run cat "${p}"
  refute_output --partial "FORCE-FINALIZED"
  refute_output --partial "DESTROYED IRREVERSIBLY"
  # The prompt is otherwise intact.
  assert_output --partial "need recreate to reconcile"
  assert_output --partial "RE-KEYED"
  assert_output --partial "[y/N]"
}

@test "bootstrap: a terminating-namespace 403 reaches the prompt from the real apply output" {
  # The wiring test. The two above would pass even if _BS_PARKED_NS were never
  # populated from anything real, so this one starts where the incident did: a
  # background apply failing with the apiserver's actual 403 text, and asserts
  # the namespace named in THAT text is the one the prompt warns about.
  local p="${BATS_TEST_TMPDIR}/prompt.txt"
  bootstrap::_apply_one() {
    [ "${1}" = "b" ] || return 0
    echo 'Error from server (Forbidden): error when creating "x": secrets "s" is' \
         'forbidden: unable to create new content in namespace kubehz-system' \
         'because it is being terminated' >&2
    return 1
  }
  bootstrap::_interactive() { return 0; }
  bootstrap::_ask() { printf '%s' "${1}" > "${p}"; return 1; }
  unset LOK8S_NONINTERACTIVE LOK8S_FORCE_RECREATE

  local n; for n in a b c; do mkdir -p "${PATH_LOK8S}/addons/${n}"; done
  cat > "${CLUSTER_YAML}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: e2e-test
spec:
  provider:
    name: hetzner
  bootstrap:
    - a
    - b:
        wait: true
    - c
YAML
  local rc=0
  bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" >/dev/null 2>&1 || rc=$?

  [ -s "${p}" ]   # the prompt was actually composed and offered
  run cat "${p}"
  assert_output --partial "kubehz-system"
  assert_output --partial "FORCE-FINALIZED"
}

@test "bootstrap: --force (LOK8S_FORCE_RECREATE) heals inline — the entry never parks" {
  # With --force set, the background kapply auto-recreates in-job, so the entry never
  # reaches the reap park branch. Model that: the stub succeeds when force is set,
  # else emits the conflict marker + fails. Expect a clean run, no park, no prompt —
  # this also proves the force env actually reaches the backgrounded apply.
  bootstrap::_apply_one() {
    local name="$1"
    if [ "${name}" = "b" ] && [ -z "${LOK8S_FORCE_RECREATE:-}" ]; then
      echo "The Deployment \"b\" is invalid: spec.selector: field is immutable" >&2
      return 1
    fi
    return 0
  }
  export LOK8S_FORCE_RECREATE=1
  local n; for n in a b c; do mkdir -p "${PATH_LOK8S}/addons/${n}"; done
  cat > "${CLUSTER_YAML}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: e2e-test
spec:
  provider:
    name: hetzner
  bootstrap:
    - a
    - b:
        wait: true
    - c
YAML
  local out="${BATS_TEST_TMPDIR}/force.out" rc=0
  bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" > "${out}" 2>&1 || rc=$?
  # Force → healed inline → clean run, NO park marker, NO batch prompt.
  [ "${rc}" -eq 0 ]
  ! grep -q 'will confirm at the end' "${out}"
  ! grep -q 'needs recreate' "${out}"
}

# --- dependsOn: parse (bootstrap::_parse_entry) ------------------------------
# dependsOn is the 6th out-param: a newline-separated list of entry names this
# entry waits on. It is a reserved key (like values/env/wait) so an entry with
# ONLY dependsOn is the new schema, not legacy whole-map helm values.

@test "_parse_entry: dependsOn list of names is parsed (6th out-param)" {
  local p_name p_dir p_inline p_env p_wait p_deps
  bootstrap::_parse_entry "test.lok8s.dev" \
    '{"testcni":{"dependsOn":["cert-manager","ccm"]}}' \
    p_name p_dir p_inline p_env p_wait p_deps
  [ "${p_name}" = "testcni" ]
  # Newline-separated names (order-independent membership check).
  grep -qx 'cert-manager' <<<"${p_deps}"
  grep -qx 'ccm' <<<"${p_deps}"
  # dependsOn alone is the NEW schema — no inline helm values leak from it.
  [ -z "${p_inline}" ]
  [ "${p_wait}" = "false" ]
}

@test "_parse_entry: dependsOn that is not a list is rejected" {
  # `dependsOn: cert-manager` (a bare scalar, not a YAML list) is a config
  # mistake — the container must be a sequence of names.
  run bootstrap::_parse_entry "test.lok8s.dev" \
    '{"testcni":{"dependsOn":"cert-manager"}}' n d i e w x
  assert_failure
  assert_output --partial "dependsOn: must be a list"
}

@test "_parse_entry: dependsOn with a non-scalar element is rejected" {
  # Every element must be a scalar entry NAME; a map/list element is rejected.
  run bootstrap::_parse_entry "test.lok8s.dev" \
    '{"testcni":{"dependsOn":[{"name":"x"}]}}' n d i e w x
  assert_failure
  assert_output --partial "must be a scalar entry name"
}

@test "_parse_entry: dependsOn with a null element is rejected" {
  # A null element (`dependsOn: [~]` / a bare `-` list item) is NOT a name: it
  # would coerce to the literal string "null" and later fail as a confusing
  # "unknown entry 'null'". Reject it at the element-type validation instead.
  run bootstrap::_parse_entry "test.lok8s.dev" \
    '{"testcni":{"dependsOn":[null]}}' n d i e w x
  assert_failure
  assert_output --partial "null element"
}

# --- name: override (bootstrap::_parse_entry) --------------------------------
# `name:` is a reserved key (like values/env/wait/dependsOn): it OVERRIDES this
# entry's identifier (basename for paths / map-key for chart entries) for the
# dependsOn registry — but NOT addon_dir. The 9th out-param reports whether it was
# set explicitly. A non-empty [A-Za-z0-9._-]+ scalar is required.

@test "_parse_entry: name: overrides the resolved identity but not addon_dir" {
  local p_name p_dir p_inline p_env p_wait p_deps p_explicit
  bootstrap::_parse_entry "test.lok8s.dev" \
    '{"./x":{"name":"bar"}}' \
    p_name p_dir p_inline p_env p_wait p_deps p_explicit
  # name: REPLACES the basename ("x") as the identity …
  [ "${p_name}" = "bar" ]
  # … but addon_dir still comes from the path (UNCHANGED by name:).
  [ "${p_dir}" = "${PATH_CLUSTERS}/test.lok8s.dev/./x" ]
  [ "${p_explicit}" = "true" ]
}

@test "_parse_entry: name: alone is the new schema (no legacy helm-values leak)" {
  local p_name p_dir p_inline p_env p_wait p_deps p_explicit
  bootstrap::_parse_entry "test.lok8s.dev" \
    '{"testcni":{"name":"renamed"}}' \
    p_name p_dir p_inline p_env p_wait p_deps p_explicit
  [ "${p_name}" = "renamed" ]
  [ -z "${p_inline}" ]
  [ "${p_explicit}" = "true" ]
}

@test "_parse_entry: name: combines with dependsOn (the addon-vs-target case)" {
  local p_name p_dir p_inline p_env p_wait p_deps p_explicit
  bootstrap::_parse_entry "test.lok8s.dev" \
    '{"./targets/rook-ceph":{"name":"rook-ceph-cluster","dependsOn":["rook-ceph"]}}' \
    p_name p_dir p_inline p_env p_wait p_deps p_explicit
  [ "${p_name}" = "rook-ceph-cluster" ]
  [ "${p_dir}" = "${PATH_CLUSTERS}/test.lok8s.dev/./targets/rook-ceph" ]
  grep -qx 'rook-ceph' <<<"${p_deps}"
  [ "${p_explicit}" = "true" ]
}

@test "_parse_entry: a bare entry reports explicit=false (no name:)" {
  local p_name p_dir p_inline p_env p_wait p_deps p_explicit
  bootstrap::_parse_entry "test.lok8s.dev" '"cilium"' \
    p_name p_dir p_inline p_env p_wait p_deps p_explicit
  [ "${p_name}" = "cilium" ]
  [ "${p_explicit}" = "false" ]
}

@test "_parse_entry: empty name: is rejected" {
  run bootstrap::_parse_entry "test.lok8s.dev" \
    '{"testcni":{"name":""}}' n d i e w x
  assert_failure
  assert_output --partial "non-empty string"
}

@test "_parse_entry: name: with an illegal character is rejected" {
  run bootstrap::_parse_entry "test.lok8s.dev" \
    '{"testcni":{"name":"bad/name"}}' n d i e w x
  assert_failure
  assert_output --partial "not a valid entry name"
}

@test "_parse_entry: non-scalar name: is rejected" {
  run bootstrap::_parse_entry "test.lok8s.dev" \
    '{"testcni":{"name":{"k":"v"}}}' n d i e w x
  assert_failure
  assert_output --partial "non-empty scalar"
}

@test "_parse_entry: null name: is rejected" {
  # `name: null` / `name: ~` — a null scalar is NOT a name; rejected by the same
  # non-empty-scalar validation as a map/seq (got !!null), before the empty-string
  # check. Same family as the empty/bad-charset name: tests.
  run bootstrap::_parse_entry "test.lok8s.dev" \
    '{"testcni":{"name":null}}' n d i e w x
  assert_failure
  assert_output --partial "non-empty scalar"
}

@test "_parse_entry: seq name: is rejected" {
  # `name: [a, b]` — a sequence is not a scalar identifier; rejected by the same
  # non-empty-scalar validation (got !!seq) as the map case above.
  run bootstrap::_parse_entry "test.lok8s.dev" \
    '{"testcni":{"name":["a","b"]}}' n d i e w x
  assert_failure
  assert_output --partial "non-empty scalar"
}

@test "_parse_entry: unquoted bool name: is rejected (must be a string)" {
  # `name: true` (an unquoted YAML bool, tag !!bool) coerces to "true" and would
  # slip past the [A-Za-z0-9._-]+ charset check — almost certainly a mistake. The
  # name: identifier must be a STRING scalar, so reject the bare bool.
  run bootstrap::_parse_entry "test.lok8s.dev" \
    '{"testcni":{"name":true}}' n d i e w x
  assert_failure
  assert_output --partial "non-empty scalar"
}

@test "_parse_entry: unquoted int name: is rejected (must be a string)" {
  # `name: 123` (an unquoted YAML int, tag !!int) coerces to "123" and would pass
  # the charset check — reject it the same way (require a string scalar).
  run bootstrap::_parse_entry "test.lok8s.dev" \
    '{"testcni":{"name":123}}' n d i e w x
  assert_failure
  assert_output --partial "non-empty scalar"
}

@test "_parse_entry: a QUOTED string name: that looks like a bool/int is accepted" {
  # The flip side of the two above: name: "true" / "123" are !!str — a deliberate
  # string identity, NOT the unquoted-bool/int mistake — so they pass the charset
  # check and are used verbatim as the entry identifier.
  local p_name p_dir p_inline p_env p_wait p_deps p_explicit
  bootstrap::_parse_entry "test.lok8s.dev" \
    '{"testcni":{"name":"true"}}' \
    p_name p_dir p_inline p_env p_wait p_deps p_explicit
  [ "${p_name}" = "true" ]
  [ "${p_explicit}" = "true" ]
}

# --- valueFiles: helm values files (bootstrap::_parse_entry + apply) ---------
# valueFiles is a reserved key (like values/env/wait/dependsOn/name): a !!seq of
# helm values FILE paths, each resolved relative to the CLUSTER DIR (the same
# base ./targets/... entries resolve from; absolute paths pass through) and
# pre-merged — in list order, inline `values:` on top — into the inline-values
# string handed to addons::render, so the effective stack is:
#   base < driver < provider < valueFiles (in order) < values:

# Write a values file under the cluster dir. Usage: write_value_file <relpath> <<yaml
write_value_file() {
  local f="${PATH_CLUSTERS}/test.lok8s.dev/$1"
  mkdir -p "$(dirname "${f}")"
  cat > "${f}"
}

@test "_parse_entry: valueFiles alone is the new schema (file contents become the inline values)" {
  write_value_file "values/extra.yaml" <<'YAML'
marker: "filevalue"
nested:
  from_file: true
YAML
  local p_name p_dir p_inline p_env p_wait p_deps
  bootstrap::_parse_entry "test.lok8s.dev" \
    '{"testcni":{"valueFiles":["./values/extra.yaml"]}}' \
    p_name p_dir p_inline p_env p_wait p_deps
  [ "${p_name}" = "testcni" ]
  # The file's values ride the inline channel …
  [ "$(yq -r '.marker' <<<"${p_inline}")" = "filevalue" ]
  [ "$(yq -r '.nested.from_file' <<<"${p_inline}")" = "true" ]
  # … and valueFiles is a RESERVED key, not a legacy whole-map helm value.
  [ "$(yq -r 'has("valueFiles")' <<<"${p_inline}")" = "false" ]
  [ -z "${p_env}" ]
  [ "${p_wait}" = "false" ]
}

@test "_parse_entry: two valueFiles merge in list order (later wins, deep-merge preserved)" {
  write_value_file "vf/a.yaml" <<'YAML'
shared: "first"
nested:
  overridden: "first"
  from_first: true
YAML
  write_value_file "vf/b.yaml" <<'YAML'
shared: "second"
nested:
  overridden: "second"
  from_second: true
YAML
  local p_name p_dir p_inline p_env p_wait p_deps
  bootstrap::_parse_entry "test.lok8s.dev" \
    '{"testcni":{"valueFiles":["./vf/a.yaml","./vf/b.yaml"]}}' \
    p_name p_dir p_inline p_env p_wait p_deps
  # Later file wins on the conflicting keys …
  [ "$(yq -r '.shared' <<<"${p_inline}")" = "second" ]
  [ "$(yq -r '.nested.overridden' <<<"${p_inline}")" = "second" ]
  # … while each file's unique nested keys survive (deep merge, not replace).
  [ "$(yq -r '.nested.from_first' <<<"${p_inline}")" = "true" ]
  [ "$(yq -r '.nested.from_second' <<<"${p_inline}")" = "true" ]
}

@test "_parse_entry: inline values: wins over valueFiles (files under, map on top)" {
  write_value_file "vf/base.yaml" <<'YAML'
shared: "file"
nested:
  overridden: "file"
  from_file: true
YAML
  local p_name p_dir p_inline p_env p_wait p_deps
  bootstrap::_parse_entry "test.lok8s.dev" \
    '{"testcni":{"valueFiles":["./vf/base.yaml"],"values":{"shared":"inline","nested":{"overridden":"inline"}}}}' \
    p_name p_dir p_inline p_env p_wait p_deps
  # The inline values: map is the most explicit layer — it wins the conflicts …
  [ "$(yq -r '.shared' <<<"${p_inline}")" = "inline" ]
  [ "$(yq -r '.nested.overridden' <<<"${p_inline}")" = "inline" ]
  # … but the file's non-conflicting key deep-merges through.
  [ "$(yq -r '.nested.from_file' <<<"${p_inline}")" = "true" ]
}

@test "_parse_entry: an absolute valueFiles path passes through unchanged" {
  local abs="${BATS_TEST_TMPDIR}/abs-values.yaml"
  printf 'marker: "absolute"\n' > "${abs}"
  local p_name p_dir p_inline p_env p_wait p_deps
  bootstrap::_parse_entry "test.lok8s.dev" \
    "{\"testcni\":{\"valueFiles\":[\"${abs}\"]}}" \
    p_name p_dir p_inline p_env p_wait p_deps
  [ "$(yq -r '.marker' <<<"${p_inline}")" = "absolute" ]
}

# The control class of a valueFiles element is of code points: the UTF-8 form
# of the euro sign (e2 82 ac) and of an emoji (f0 9f 98 80) holds bytes in
# 0x80 to 0x9f, and each is a plain path. A class of bytes would refuse them.
# Go twin: TestHasControlChar (internal/fsutil).
@test "_parse_entry: a valueFiles path with a euro sign or an emoji passes" {
  local el p_name p_dir p_inline p_env p_wait p_deps
  for el in $'price-\xe2\x82\xac.yaml' $'\xf0\x9f\x98\x80.yaml'; do
    write_value_file "vf/${el}" <<<'marker: utf8'
    p_inline=""
    bootstrap::_parse_entry "test.lok8s.dev" \
      "{\"testcni\":{\"valueFiles\":[\"./vf/${el}\"]}}" \
      p_name p_dir p_inline p_env p_wait p_deps
    [ "$(yq -r '.marker' <<<"${p_inline}")" = "utf8" ] || { echo "${el}: inline values: ${p_inline}"; return 1; }
  done
}

@test "_parse_entry keeps the trailing newlines of a multi-line last value" {
  # The Go twin is TestParseEntryInlineValuesKeepTheTrailingNewlinesOfTheLastValue
  # in internal/bootstrap/parse_test.go. The inline values lose only the line
  # end of their last line, which the render writes again (printf '%s\n'):
  # the newlines before it belong to a keep-chomped last value (`|+`).
  write_value_file "vf/base.yaml" <<<'base: 1'
  local p_name p_dir p_inline p_env p_wait p_deps i merged="${BATS_TEST_TMPDIR}/last_merged.yaml"
  local -a cases=(
    '{"testcni":{"values":{"a":1,"text":"alpha\n\n\n"}}}' $'a: 1\ntext: |+\n  alpha\n\n'
    '{"testcni":{"a":1,"text":"alpha\n\n\n"}}' $'a: 1\ntext: |+\n  alpha\n\n'
    '{"testcni":{"valueFiles":["./vf/base.yaml"],"values":{"text":"alpha\n\n\n"}}}' $'base: 1\ntext: |+\n  alpha\n\n'
  )
  for (( i = 0; i < ${#cases[@]}; i += 2 )); do
    bootstrap::_parse_entry "test.lok8s.dev" "${cases[i]}" p_name p_dir p_inline p_env p_wait p_deps
    [ "${p_inline}" = "${cases[i+1]}" ]
    [ "$(printf '%s\n' "${p_inline}" | yq -o=json '.text')" = '"alpha\n\n\n"' ]
    # The render stacks the value with its three newlines.
    rm -f "${merged}"
    addons::render "${ADDON_DIR}" lo hetzner "${p_inline}" >/dev/null
    [ "$(yq -o=json '.text' "${merged}")" = '"alpha\n\n\n"' ]
  done
  # A space before the line breaks: yq prints a literal block, yaml.v3 a
  # double-quoted string. The value is the same.
  bootstrap::_parse_entry "test.lok8s.dev" '{"testcni":{"values":{"a":1,"text":"alpha \n\n\n"}}}' \
    p_name p_dir p_inline p_env p_wait p_deps
  [ "$(printf '%s\n' "${p_inline}" | yq -o=json -I0 '.')" = '{"a":1,"text":"alpha \n\n\n"}' ]
  rm -f "${merged}"
  addons::render "${ADDON_DIR}" lo hetzner "${p_inline}" >/dev/null
  [ "$(yq -o=json '.text' "${merged}")" = '"alpha \n\n\n"' ]
}

@test "_parse_entry quotes a string that YAML 1.1 reads as a bool" {
  # The Go twin is TestParseEntryInlineValuesQuoteTheStringsThatYAML11ReadsAsBools
  # in internal/bootstrap/parse_test.go. Helm reads values with YAML 1.1,
  # where a plain `on` is true: such a string keeps double quotes, also as a
  # key. Other strings lose their quotes where YAML 1.2 lets them.
  local p_name p_dir p_inline p_env p_wait p_deps entry
  local want=$'"on": "on"\nmode: "off"\nlist:\n  - "yes"\n  - "N"\n  - 2\nplain: onion\nb: true\nt: "true"'
  for entry in \
    '{"testcni":{"values":{"on":"on","mode":"off","list":["yes","N",2],"plain":"onion","b":true,"t":"true"}}}' \
    '{"testcni":{"on":"on","mode":"off","list":["yes","N",2],"plain":"onion","b":true,"t":"true"}}'; do
    bootstrap::_parse_entry "test.lok8s.dev" "${entry}" p_name p_dir p_inline p_env p_wait p_deps
    [ "${p_inline}" = "${want}" ]
  done
}

@test "_parse_entry: valueFiles with a missing file is a hard error naming the resolved path" {
  run bootstrap::_parse_entry "test.lok8s.dev" \
    '{"testcni":{"valueFiles":["./vf/does-not-exist.yaml"]}}' n d i e w x
  assert_failure
  assert_output --partial "valueFiles: file not found"
  # The error names the RESOLVED path (cluster-dir base), not just the raw ref.
  assert_output --partial "${PATH_CLUSTERS}/test.lok8s.dev/./vf/does-not-exist.yaml"
}

@test "_parse_entry: valueFiles that is not a list is rejected" {
  # `valueFiles: ./x.yaml` (a bare scalar) is a config mistake — the container
  # must be a sequence of file paths.
  run bootstrap::_parse_entry "test.lok8s.dev" \
    '{"testcni":{"valueFiles":"./x.yaml"}}' n d i e w x
  assert_failure
  assert_output --partial "valueFiles: must be a list of file paths (got str)"

  # A map container is equally wrong.
  run bootstrap::_parse_entry "test.lok8s.dev" \
    '{"testcni":{"valueFiles":{"f":"./x.yaml"}}}' n d i e w x
  assert_failure
  assert_output --partial "valueFiles: must be a list of file paths (got map)"
}

@test "_parse_entry: valueFiles with a non-string element is rejected" {
  # A null element (`[~]` / a bare `-`) is not a path …
  run bootstrap::_parse_entry "test.lok8s.dev" \
    '{"testcni":{"valueFiles":[null]}}' n d i e w x
  assert_failure
  assert_output --partial "each element must be a file path string (got null)"

  # … and neither is a nested map.
  run bootstrap::_parse_entry "test.lok8s.dev" \
    '{"testcni":{"valueFiles":[{"f":"./x.yaml"}]}}' n d i e w x
  assert_failure
  assert_output --partial "each element must be a file path string (got map)"
}

@test "_parse_entry: an empty valueFiles list is a harmless no-op (like an empty values:)" {
  # `valueFiles: []` is vacuous config, not an error — nothing merges, inline
  # values (when present) pass through untouched. Pinned so the behavior is a
  # decision, not an accident.
  local p_name p_dir p_inline p_env p_wait p_deps
  bootstrap::_parse_entry "test.lok8s.dev" \
    '{"testcni":{"valueFiles":[],"values":{"kept":"yes"}}}' \
    p_name p_dir p_inline p_env p_wait p_deps
  [ "$(yq -r '.kept' <<<"${p_inline}")" = "yes" ]
}

@test "_parse_entry: an empty-string valueFiles element is a hard error (not silently skipped)" {
  # "" is !!str so it passes the element-tag check — but it is not a path.
  # The resolve loop used to `continue` past it,
  # contradicting the fail-fast contract ("never render with half the values").
  run bootstrap::_parse_entry "test.lok8s.dev" \
    '{"testcni":{"valueFiles":[""]}}' n d i e w x
  assert_failure
  assert_output --partial "valueFiles: empty element"
}

@test "_parse_entry: a valueFiles element with a line break or another control character is refused by name" {
  # The read of the list prints one line per element, so a line break in an
  # element would read as two paths. addons::render refuses such an element
  # of the valueFiles of a chart with the same words. The check runs before
  # the files are resolved, so ./ok.yaml does not have to exist. U+0080 is
  # the C1 row. No U+0085 row: the entry passes through yq again, and yq
  # reads a raw U+0085 as a line break of YAML and folds it to a space before
  # the check (the Go twin refuses it: a known difference, named in the PR).
  local el want="[error] bootstrap: 'testcni' valueFiles: an element holds a line break or another control character (lo stacks a file path without them)"
  for el in 'a\nb.yaml' 'a\tb.yaml' 'a\u007fb.yaml' 'a\u0080b.yaml'; do
    run bootstrap::_parse_entry "test.lok8s.dev" \
      "{\"testcni\":{\"valueFiles\":[\"./ok.yaml\",\"${el}\"]}}" n d i e w x
    [[ "${status}" == 1 && "${output}" == "${want}" ]] \
      || { echo "${el}: rc ${status}, want 1; output: ${output}"; return 1; }
  done
}

@test "_parse_entry: 'valueFiles:' on a non-chart (kustomize) target is an error" {
  # Same helm-only rule as values: — a ./targets/ dir with only a
  # kustomization.yaml has no chart to feed the values to.
  local raw_dir="${PATH_CLUSTERS}/test.lok8s.dev/targets/rawvf"
  mkdir -p "${raw_dir}"
  cat > "${raw_dir}/kustomization.yaml" <<'YAML'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
YAML
  write_value_file "vf/x.yaml" <<'YAML'
marker: x
YAML
  run bootstrap::_parse_entry "test.lok8s.dev" \
    '{"./targets/rawvf":{"valueFiles":["./vf/x.yaml"]}}' n d i e w x
  assert_failure
  assert_output --partial "not a chart addon"
}

@test "bootstrap::apply: valueFiles layer beats provider, loses to inline values: (end-to-end stack)" {
  # The full precedence chain through the real render staging:
  #   base < driver < provider < valueFiles < values:
  # The value file overrides shared_all/nested.overridden (beats provider); the
  # inline values: map overrides them again (beats the file); every layer's
  # unique key survives the deep merge.
  write_value_file "values/testcni.dev.yaml" <<'YAML'
shared_all: "valuefile"
only_valuefile: "valuefile"
nested:
  overridden: "valuefile"
  from_valuefile: true
YAML
  write_cluster_spec "testcni: {valueFiles: [./values/testcni.dev.yaml], values: {shared_all: inline, nested: {overridden: inline}}}"

  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success

  local merged="${BATS_TEST_TMPDIR}/last_merged.yaml"
  [ -f "${merged}" ]

  # Inline values: is the top layer — it wins over the value file.
  [ "$(yq -r '.shared_all' "${merged}")" = "inline" ]
  [ "$(yq -r '.nested.overridden' "${merged}")" = "inline" ]

  # The value file's unique keys made it through (it beat provider on the
  # conflicts before inline re-overrode them, and deep merge kept the rest).
  [ "$(yq -r '.only_valuefile' "${merged}")" = "valuefile" ]
  [ "$(yq -r '.nested.from_valuefile' "${merged}")" = "true" ]

  # Lower layers still contribute their unique keys.
  [ "$(yq -r '.only_base' "${merged}")" = "base" ]
  [ "$(yq -r '.only_driver' "${merged}")" = "driver" ]
  [ "$(yq -r '.only_provider' "${merged}")" = "provider" ]
  [ "$(yq -r '.nested.from_base' "${merged}")" = "true" ]
  [ "$(yq -r '.nested.from_driver' "${merged}")" = "true" ]
  [ "$(yq -r '.nested.from_provider' "${merged}")" = "true" ]
}

@test "bootstrap::apply: valueFiles-only entry renders with the file's values applied" {
  # No inline values: — the file alone is the top layer and must win over the
  # provider values in the staged merge.
  write_value_file "values/testcni.dev.yaml" <<'YAML'
shared_all: "valuefile"
nested:
  overridden: "valuefile"
  from_valuefile: true
YAML
  write_cluster_spec "testcni: {valueFiles: [./values/testcni.dev.yaml]}"

  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success

  local merged="${BATS_TEST_TMPDIR}/last_merged.yaml"
  [ -f "${merged}" ]

  # The file wins over provider < driver < base …
  [ "$(yq -r '.shared_all' "${merged}")" = "valuefile" ]
  [ "$(yq -r '.nested.overridden' "${merged}")" = "valuefile" ]
  [ "$(yq -r '.nested.from_valuefile' "${merged}")" = "true" ]
  # … and the lower layers' unique keys survive.
  [ "$(yq -r '.only_base' "${merged}")" = "base" ]
  [ "$(yq -r '.only_driver' "${merged}")" = "driver" ]
  [ "$(yq -r '.only_provider' "${merged}")" = "provider" ]
  # The reserved key itself never leaks into the helm values.
  [ "$(yq -r 'has("valueFiles")' "${merged}")" = "false" ]
}

# --- dependsOn: graph validation (bootstrap::apply) --------------------------

@test "bootstrap::apply errors on dependsOn to an unknown entry" {
  bootstrap::_apply_one() { return 0; }
  local n; for n in a b; do mkdir -p "${PATH_LOK8S}/addons/${n}"; done
  cat > "${CLUSTER_YAML}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: e2e-test
spec:
  provider:
    name: hetzner
  bootstrap:
    - a
    - b:
        dependsOn: [nope]
YAML
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_failure
  assert_output --partial "unknown entry 'nope'"
}

@test "bootstrap::apply errors on a dependsOn cycle (A→B→A)" {
  bootstrap::_apply_one() { return 0; }
  local n; for n in a b; do mkdir -p "${PATH_LOK8S}/addons/${n}"; done
  cat > "${CLUSTER_YAML}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: e2e-test
spec:
  provider:
    name: hetzner
  bootstrap:
    - a:
        dependsOn: [b]
    - b:
        dependsOn: [a]
YAML
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_failure
  assert_output --partial "cycle detected"
}

# --- dependsOn: DAG scheduling (bootstrap::apply) ----------------------------

@test "bootstrap::apply: dependsOn gates the dependent; independents stay parallel" {
  # A (dep-target), B dependsOn:[a], C (independent). B must START only after A
  # ENDS; C must run CONCURRENTLY with A (not gated behind it). Same timestamped
  # START/END + sleep technique as the wait:true barrier test.
  # Pin parallelism so the a/c overlap assertion doesn't depend on the ambient env.
  export LOK8S_BOOTSTRAP_PARALLEL=8
  local log="${BATS_TEST_TMPDIR}/dag.log"
  : > "${log}"
  bootstrap::_apply_one() {
    local name="$1"
    printf 'START %s\n' "${name}" >> "${log}"
    sleep 0.4
    printf 'END %s\n' "${name}" >> "${log}"
    return 0
  }
  local n; for n in a b c; do mkdir -p "${PATH_LOK8S}/addons/${n}"; done
  cat > "${CLUSTER_YAML}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: e2e-test
spec:
  provider:
    name: hetzner
  bootstrap:
    - a
    - b:
        dependsOn: [a]
    - c
YAML
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success

  ln() { grep -n -- "^$1\$" "${log}" | head -1 | cut -d: -f1; }
  local sa ea_ sb sc ec_
  sa=$(ln "START a"); ea_=$(ln "END a")
  sb=$(ln "START b"); sc=$(ln "START c"); ec_=$(ln "END c")

  # a and c overlap (c is NOT gated behind a): each STARTED before the other ENDED.
  [ "${sa}" -lt "${ec_}" ]
  [ "${sc}" -lt "${ea_}" ]

  # b (dependsOn a) STARTS only after a has ENDED.
  [ "${sb}" -gt "${ea_}" ]
}

@test "bootstrap::apply: wait-gate + dependsOn — both wait for the gate, X also waits for Y" {
  # A wait-gate G first; then Y and X (dependsOn:[y]) after it. Both Y and X must
  # wait for G (the gate's drain-all/ready-before-later semantics); X must also
  # wait for Y (its explicit edge).
  local log="${BATS_TEST_TMPDIR}/gatedag.log"
  : > "${log}"
  bootstrap::_apply_one() {
    local name="$1"
    printf 'START %s\n' "${name}" >> "${log}"
    sleep 0.3
    printf 'END %s\n' "${name}" >> "${log}"
    return 0
  }
  local n; for n in g y x; do mkdir -p "${PATH_LOK8S}/addons/${n}"; done
  cat > "${CLUSTER_YAML}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: e2e-test
spec:
  provider:
    name: hetzner
  bootstrap:
    - g:
        wait: true
    - y
    - x:
        dependsOn: [y]
YAML
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success

  ln() { grep -n -- "^$1\$" "${log}" | head -1 | cut -d: -f1; }
  local eg sy sx ey
  eg=$(ln "END g"); sy=$(ln "START y"); sx=$(ln "START x"); ey=$(ln "END y")

  # The gate G gates everything after it: both Y and X start only after G ends.
  [ "${sy}" -gt "${eg}" ]
  [ "${sx}" -gt "${eg}" ]
  # X (dependsOn y) starts only after Y ends.
  [ "${sx}" -gt "${ey}" ]
}

@test "bootstrap::apply: only dep-targets do the readiness wait; pure leaves skip it" {
  # _apply_one receives do_wait (arg 7) — non-empty ⇔ it runs kapply::wait_ready.
  # The scheduler must set it for a dep-target and leave it empty for a pure leaf.
  # a is a dep-target (b dependsOn:[a]); b and c are leaves (nothing depends on
  # them). Record the names called WITH the wait flag set.
  local waitlog="${BATS_TEST_TMPDIR}/wait.log"
  : > "${waitlog}"
  bootstrap::_apply_one() {
    local name="$1" do_wait="$7"
    [[ -n "${do_wait}" ]] && printf '%s\n' "${name}" >> "${waitlog}"
    return 0
  }
  local n; for n in a b c; do mkdir -p "${PATH_LOK8S}/addons/${n}"; done
  cat > "${CLUSTER_YAML}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: e2e-test
spec:
  provider:
    name: hetzner
  bootstrap:
    - a
    - b:
        dependsOn: [a]
    - c
YAML
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success

  # a (dep-target) DID the readiness wait.
  grep -qx 'a' "${waitlog}"
  # the pure leaves b and c did NOT.
  ! grep -qx 'b' "${waitlog}"
  ! grep -qx 'c' "${waitlog}"
}

@test "bootstrap::apply: a failed entry's DEPENDENT is skipped, but siblings still run" {
  # A fails; B dependsOn:[a] must be SKIPPED (you never start work behind a broken
  # dependency) — and logged as such; C is INDEPENDENT and STILL runs (a failure
  # only invalidates the failed entry's own dependents, not unrelated siblings).
  # apply drains the batch, returns non-zero, leaves no orphan job, and removes its
  # rc temp dir. The test completing at all proves the DAG still terminates on the
  # failure path (no hang). Pin parallelism so A and the independent C launch in the
  # SAME wave; else C could be starved at =1.
  export LOK8S_BOOTSTRAP_PARALLEL=8
  local ran_log="${BATS_TEST_TMPDIR}/ran.log"
  : > "${ran_log}"
  bootstrap::_apply_one() {
    local name="$1"
    sleep 0.1
    printf '%s\n' "${name}" >> "${ran_log}"
    [ "${name}" = "a" ] && return 1   # A fails
    return 0
  }
  # Capture the scheduler's rc temp dir (the only `mktemp -d` reached, since
  # _apply_one is stubbed) so we can assert it is cleaned up afterward.
  local rcdir_marker="${BATS_TEST_TMPDIR}/rcdir_path"
  : > "${rcdir_marker}"
  mktemp() {
    if [ "$1" = "-d" ]; then
      local d; d="$(command mktemp -d "${BATS_TEST_TMPDIR}/rcdir.XXXXXX")"
      printf '%s\n' "${d}" > "${rcdir_marker}"
      printf '%s\n' "${d}"
      return 0
    fi
    command mktemp "$@"
  }
  local n; for n in a b c; do mkdir -p "${PATH_LOK8S}/addons/${n}"; done
  cat > "${CLUSTER_YAML}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: e2e-test
spec:
  provider:
    name: hetzner
  bootstrap:
    - a
    - b:
        dependsOn: [a]
    - c
YAML
  # Call directly (NOT via `run`, which forks a subshell) so the scheduler's
  # background jobs land in THIS shell's job table — lets us prove no orphan
  # survives. Redirect stderr to assert on the skip log. `|| rc=$?` keeps the
  # non-zero from tripping bats' errexit.
  local err_log="${BATS_TEST_TMPDIR}/err.log"
  local rc=0
  bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" \
    2>"${err_log}" || rc=$?

  # apply reports failure (A failed).
  [ "${rc}" -ne 0 ]

  # A ran and failed; C (independent of A) STILL ran — not stopped by A's failure.
  grep -qx 'a' "${ran_log}"
  grep -qx 'c' "${ran_log}"

  # B (dependsOn the failed A) was NEVER applied — a failed entry's transitive
  # dependents are skipped, and the skip is logged with its cause.
  ! grep -qx 'b' "${ran_log}"
  grep -q "skipping 'b' — a dependency failed (a)" "${err_log}"

  # No surviving background jobs (no orphan left behind on the failure path).
  jobs -p > "${BATS_TEST_TMPDIR}/jobs_after"
  [ ! -s "${BATS_TEST_TMPDIR}/jobs_after" ]

  # The scheduler's rc temp dir was removed.
  local rcdir; rcdir="$(cat "${rcdir_marker}")"
  [ -n "${rcdir}" ]
  [ ! -d "${rcdir}" ]
}

@test "bootstrap::apply: a failed entry's TRANSITIVE dependents are all skipped" {
  # A fails; B dependsOn:[a]; C dependsOn:[b]. Both B AND C must be skipped (the
  # whole subtree behind the broken dep), each logged, and the run reports non-zero.
  # Proves the skip propagation is transitive (BFS over the dependents graph), and
  # that a chain of skipped entries — whose deps never complete — can't wedge the
  # loop (the test completing proves termination).
  export LOK8S_BOOTSTRAP_PARALLEL=8
  local ran_log="${BATS_TEST_TMPDIR}/ran.log"
  : > "${ran_log}"
  bootstrap::_apply_one() {
    local name="$1"
    sleep 0.1
    printf '%s\n' "${name}" >> "${ran_log}"
    [ "${name}" = "a" ] && return 1   # A fails
    return 0
  }
  local n; for n in a b c; do mkdir -p "${PATH_LOK8S}/addons/${n}"; done
  cat > "${CLUSTER_YAML}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: e2e-test
spec:
  provider:
    name: hetzner
  bootstrap:
    - a
    - b:
        dependsOn: [a]
    - c:
        dependsOn: [b]
YAML
  local err_log="${BATS_TEST_TMPDIR}/err.log"
  local rc=0
  bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" \
    2>"${err_log}" || rc=$?

  # apply reports failure.
  [ "${rc}" -ne 0 ]

  # A ran and failed; neither B nor C (transitively behind A) ever applied.
  grep -qx 'a' "${ran_log}"
  ! grep -qx 'b' "${ran_log}"
  ! grep -qx 'c' "${ran_log}"

  # Both skips are logged (cause = the root failed entry a).
  grep -q "skipping 'b' — a dependency failed (a)" "${err_log}"
  grep -q "skipping 'c' — a dependency failed (a)" "${err_log}"

  # No orphan job survived the transitive-skip path.
  jobs -p > "${BATS_TEST_TMPDIR}/jobs_after"
  [ ! -s "${BATS_TEST_TMPDIR}/jobs_after" ]
}

# --- name: override + ambiguity (bootstrap::apply) ---------------------------

@test "bootstrap::apply: name: override is the dependsOn reference target" {
  # foo (basename) + ./x renamed to bar; c dependsOn:[bar] must wait for the ./x
  # entry — resolved by the OVERRIDE name, not ./x's basename. foo stays parallel.
  # Pin parallelism so the foo/bar overlap assertion doesn't depend on the ambient env.
  export LOK8S_BOOTSTRAP_PARALLEL=8
  local log="${BATS_TEST_TMPDIR}/name.log"
  : > "${log}"
  bootstrap::_apply_one() {
    local name="$1"
    printf 'START %s\n' "${name}" >> "${log}"
    sleep 0.4
    printf 'END %s\n' "${name}" >> "${log}"
    return 0
  }
  mkdir -p "${PATH_LOK8S}/addons/foo" "${PATH_LOK8S}/addons/c" \
           "${PATH_CLUSTERS}/test.lok8s.dev/x"
  cat > "${CLUSTER_YAML}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: e2e-test
spec:
  provider:
    name: hetzner
  bootstrap:
    - foo
    - ./x:
        name: bar
    - c:
        dependsOn: [bar]
YAML
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success

  ln() { grep -n -- "^$1\$" "${log}" | head -1 | cut -d: -f1; }
  local sbar ebar sc_ sfoo efoo
  sbar=$(ln "START bar"); ebar=$(ln "END bar")
  sc_=$(ln "START c"); sfoo=$(ln "START foo"); efoo=$(ln "END foo")

  # The ./x entry is keyed by its OVERRIDE name "bar" (its basename would be "x").
  [ -n "${sbar}" ]
  # c (dependsOn the renamed ./x = "bar") starts only AFTER bar ENDS.
  [ "${sc_}" -gt "${ebar}" ]
  # foo is independent — it overlaps bar (each started before the other ended).
  [ "${sfoo}" -lt "${ebar}" ]
  [ "${sbar}" -lt "${efoo}" ]
}

@test "bootstrap::apply: name: replaces the basename (old basename no longer resolves)" {
  # ./x renamed to bar; a dependsOn on the OLD basename 'x' is now unknown —
  # proving name: REPLACES (not augments) the resolved identity.
  bootstrap::_apply_one() { return 0; }
  mkdir -p "${PATH_LOK8S}/addons/foo" "${PATH_LOK8S}/addons/c" \
           "${PATH_CLUSTERS}/test.lok8s.dev/x"
  cat > "${CLUSTER_YAML}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: e2e-test
spec:
  provider:
    name: hetzner
  bootstrap:
    - foo
    - ./x:
        name: bar
    - c:
        dependsOn: [x]
YAML
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_failure
  assert_output --partial "unknown entry 'x'"
}

@test "bootstrap::apply: dependsOn to an ambiguous (collided) name is an error" {
  # The rook-ceph addon AND ./targets/rook-ceph both resolve to 'rook-ceph'; a
  # dependsOn referencing it can't pick one → hard error (set an explicit name:).
  bootstrap::_apply_one() { return 0; }
  mkdir -p "${PATH_LOK8S}/addons/rook-ceph" "${PATH_LOK8S}/addons/consumer" \
           "${PATH_CLUSTERS}/test.lok8s.dev/targets/rook-ceph"
  cat > "${CLUSTER_YAML}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: e2e-test
spec:
  provider:
    name: hetzner
  bootstrap:
    - rook-ceph
    - ./targets/rook-ceph
    - consumer:
        dependsOn: [rook-ceph]
YAML
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_failure
  assert_output --partial "ambiguous entry 'rook-ceph'"
}

@test "bootstrap::apply: a basename collision with no dependsOn still applies (warn only)" {
  # The SAME rook-ceph addon + ./targets/rook-ceph collision, but NOTHING
  # dependsOn it — the current barrier-only kubehz config — MUST still apply
  # (warn, not error). This is the compatibility guarantee.
  bootstrap::_apply_one() { return 0; }
  mkdir -p "${PATH_LOK8S}/addons/rook-ceph" \
           "${PATH_CLUSTERS}/test.lok8s.dev/targets/rook-ceph"
  cat > "${CLUSTER_YAML}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: e2e-test
spec:
  provider:
    name: hetzner
  bootstrap:
    - rook-ceph
    - ./targets/rook-ceph
YAML
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success
}

@test "bootstrap::apply: two entries with the same explicit name: is an error" {
  bootstrap::_apply_one() { return 0; }
  mkdir -p "${PATH_LOK8S}/addons/a" "${PATH_LOK8S}/addons/b"
  cat > "${CLUSTER_YAML}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: e2e-test
spec:
  provider:
    name: hetzner
  bootstrap:
    - a:
        name: dup
    - b:
        name: dup
YAML
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_failure
  assert_output --partial "name: must be unique"
}

@test "bootstrap::apply: an explicit name: colliding with a resolved name is an error" {
  # name: dup on b collides with the bare 'dup' entry's resolved name → hard error
  # (an explicit name must be unique, whether the other side is explicit or not).
  bootstrap::_apply_one() { return 0; }
  mkdir -p "${PATH_LOK8S}/addons/dup" "${PATH_LOK8S}/addons/b"
  cat > "${CLUSTER_YAML}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: e2e-test
spec:
  provider:
    name: hetzner
  bootstrap:
    - dup
    - b:
        name: dup
YAML
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_failure
  assert_output --partial "name: must be unique"
}

@test "bootstrap::apply: a failed wait-gate skips ALL entries after it; no orphan, temp dir cleaned" {
  # Distinct from the failing-*dependency* test above: this pins the FOREGROUND
  # GATE failure path. G is a wait:true gate; X and Y are positioned AFTER it, so
  # the gate's drain-all/ready-before-later edges make BOTH depend on G. The gate
  # runs synchronously in the foreground and FAILS — its transitive dependents are
  # every entry after it, so X and Y are skipped (and logged), NEVER applied. This
  # is the old stop-all behavior, now expressed via the dependents skip (no special
  # launch guard). apply drains, returns non-zero, leaves no orphan job, and removes
  # its rc temp dir.
  local ran_log="${BATS_TEST_TMPDIR}/ran.log"
  : > "${ran_log}"
  bootstrap::_apply_one() {
    local name="$1"
    printf '%s\n' "${name}" >> "${ran_log}"
    [ "${name}" = "g" ] && return 1   # the gate fails
    return 0
  }
  # Capture the scheduler's rc temp dir (the only `mktemp -d` reached, since
  # _apply_one is stubbed) so we can assert it is cleaned up afterward.
  local rcdir_marker="${BATS_TEST_TMPDIR}/rcdir_path"
  : > "${rcdir_marker}"
  mktemp() {
    if [ "$1" = "-d" ]; then
      local d; d="$(command mktemp -d "${BATS_TEST_TMPDIR}/rcdir.XXXXXX")"
      printf '%s\n' "${d}" > "${rcdir_marker}"
      printf '%s\n' "${d}"
      return 0
    fi
    command mktemp "$@"
  }
  local n; for n in g x y; do mkdir -p "${PATH_LOK8S}/addons/${n}"; done
  cat > "${CLUSTER_YAML}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: e2e-test
spec:
  provider:
    name: hetzner
  bootstrap:
    - g:
        wait: true
    - x
    - y
YAML
  # Call directly (NOT via `run`, which forks a subshell) so the scheduler's
  # background jobs land in THIS shell's job table — lets us prove no orphan
  # survives. Redirect stderr to assert on the skip log. `|| rc=$?` keeps the
  # non-zero from tripping bats' errexit.
  local err_log="${BATS_TEST_TMPDIR}/err.log"
  local rc=0
  bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" \
    2>"${err_log}" || rc=$?

  # apply reports failure (the gate G failed).
  [ "${rc}" -ne 0 ]

  # G ran and failed.
  grep -qx 'g' "${ran_log}"

  # X and Y (both behind the failed gate) were NEVER applied — a failed gate skips
  # every entry after it, each logged with the gate as cause.
  ! grep -qx 'x' "${ran_log}"
  ! grep -qx 'y' "${ran_log}"
  grep -q "skipping 'x' — a dependency failed (g)" "${err_log}"
  grep -q "skipping 'y' — a dependency failed (g)" "${err_log}"

  # No surviving background jobs (no orphan left behind on the gate-failure path).
  jobs -p > "${BATS_TEST_TMPDIR}/jobs_after"
  [ ! -s "${BATS_TEST_TMPDIR}/jobs_after" ]

  # The scheduler's rc temp dir was removed.
  local rcdir; rcdir="$(cat "${rcdir_marker}")"
  [ -n "${rcdir}" ]
  [ ! -d "${rcdir}" ]
}

# --- bootstrap::dispatch (standalone `lo bootstrap` path) ---------------------
# Regression: the standalone `lo bootstrap <domain>` path (main::bootstrap →
# bootstrap::dispatch) must source the driver and run driver::export BEFORE
# bootstrap::apply, so spec.bootstrap addons' ${LOK8S_SPEC_*} refs substitute.
# Before the fix it went straight to bootstrap::apply with driver::export never
# called, leaving LOK8S_SPEC_* unset (the friction log entry).

# Write a fake Lo driver whose driver::export exports LOK8S_SPEC_CLUSTER_DOMAIN —
# the value the friction reports as empty on the standalone path. The driver
# contract calls driver::export "<domain>", so it reads $1 (mirrors the real
# drivers, minus the argsh :args parsing unavailable in the bats harness).
_write_fake_driver_with_export() {
  local driver_dir="${PATH_LOK8S}/drivers/lo"
  mkdir -p "${driver_dir}"
  cat > "${driver_dir}/main" <<'SCRIPT'
driver::export() { export LOK8S_SPEC_CLUSTER_DOMAIN="$1"; }
SCRIPT
}

@test "bootstrap::dispatch runs driver::export before apply → LOK8S_SPEC_* is set" {
  write_cluster_spec "testcni"
  _write_fake_driver_with_export

  # Capture the spec env AS SEEN BY bootstrap::apply — proves driver::export ran
  # first and the value is non-empty by the time apply is reached.
  bootstrap::apply() { echo "apply spec_domain=[${LOK8S_SPEC_CLUSTER_DOMAIN:-EMPTY}]"; }

  run bootstrap::dispatch "test.lok8s.dev"
  assert_success
  assert_output --partial "apply spec_domain=[test.lok8s.dev]"
  # The empty-render regression must NOT recur.
  [[ "${output}" != *"spec_domain=[EMPTY]"* ]]
}

# A failed driver::export stops bootstrap::dispatch before bootstrap::apply
# and the inventory publish, as provision::dispatch stops (the Lo driver
# fails on a rejected spec.network.dnsSearch). Go twin: Dispatch
# (internal/bootstrap/dispatch.go) returns the error of Export.
@test "bootstrap::dispatch stops when driver::export fails, and applies nothing" {
  write_cluster_spec "testcni"
  local driver_dir="${PATH_LOK8S}/drivers/lo"
  mkdir -p "${driver_dir}"
  cat > "${driver_dir}/main" <<'SCRIPT'
driver::export() { echo "export failed: $1" >&2; return 1; }
SCRIPT

  bootstrap::apply() { echo "apply reached: $1"; }
  inventory::publish() { echo "publish reached: $1"; }

  run bootstrap::dispatch "test.lok8s.dev"
  assert_failure
  assert_output --partial "export failed: test.lok8s.dev"
  refute_output --partial "apply reached"
  refute_output --partial "publish reached"
}

@test "bootstrap::dispatch tolerates a driver without driver::export (still applies)" {
  write_cluster_spec "testcni"
  # Driver implements the contract minimally — no optional driver::export.
  local driver_dir="${PATH_LOK8S}/drivers/lo"
  mkdir -p "${driver_dir}"
  cat > "${driver_dir}/main" <<'SCRIPT'
driver::provision() { :; }
SCRIPT

  bootstrap::apply() { echo "apply reached: $1"; }

  run bootstrap::dispatch "test.lok8s.dev"
  assert_success
  assert_output --partial "apply reached: test.lok8s.dev"
}

@test "bootstrap::dispatch fails on an unknown driver kind (missing driver script)" {
  # kind=Bogus → no drivers/bogus/main → hard error, apply never reached.
  cat > "${CLUSTER_YAML}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Bogus
metadata:
  name: e2e-test
spec:
  bootstrap:
    - testcni
YAML

  bootstrap::apply() { echo "apply must not run"; }

  run bootstrap::dispatch "test.lok8s.dev"
  assert_failure
  assert_output --partial "Unknown cluster kind: bogus"
  [[ "${output}" != *"apply must not run"* ]]
}

# The one-document rule (domain::spec_check): a spec file with a second
# document stops `lo bootstrap` before the driver export and the apply, with one
# [error] line that names the lines to remove. Go twin:
# TestDispatchRefusesASecondDocument (internal/bootstrap).
@test "bootstrap::dispatch refuses a spec file with a second document" {
  cat > "${CLUSTER_YAML}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: e2e-test
spec:
  bootstrap:
    - testcni
---
kind: KubeOne
YAML
  _write_fake_driver_with_export
  bootstrap::apply() { echo "apply must not run"; }

  run bootstrap::dispatch "test.lok8s.dev"
  assert_failure
  assert_output "[error] ${CLUSTER_YAML} holds more than one YAML document. Remove lines 8 to 9 (the '---' at line 8 and everything after it)."
}

# A read of the name or of the kind that fails or ends early stops `lo
# bootstrap` before the driver export and the apply. The name gives the
# kubeconfig of the run, and a cut name can be the name of another cluster.
# A read of the kind that fails is not an invalid kind.
@test "bootstrap::dispatch stops on a read of the name or the kind that fails or ends early" {
  write_cluster_spec "testcni"
  _write_fake_driver_with_export
  bootstrap::apply() { echo "apply must not run"; }
  local text mode
  for text in '| .metadata | ' "${KIND_READ_TEXT}"; do
    for mode in fail cut; do
      _yq_cut "${text}" "${mode}"
      run bootstrap::dispatch "test.lok8s.dev"
      unset -f yq
      [[ "${status}" == 1 ]] || { echo "${text} ${mode}: rc ${status}, want 1; output: ${output}"; return 1; }
      assert_output "[error] bootstrap: failed to read ${CLUSTER_YAML}"
      [[ "$(wc -l < "${YQ_CUT_LOG}")" == 1 ]] || { echo "${text} ${mode}: the stub ran $(wc -l < "${YQ_CUT_LOG}") times"; return 1; }
    done
  done
}

# The name gives the kubeconfig of the run (.kubeconfig/<name>.yaml). No name,
# an empty name and the name null stop `lo bootstrap` before the read of the
# kind, the driver export and the apply: the kubeconfig would be
# .kubeconfig/.yaml or .kubeconfig/null.yaml, one file for all specs with no
# name. A name that is not a scalar, a null name, and a top mapping or a
# metadata that is not a mapping give no name. The read of the kind is
# stubbed to fail: a run that reaches it prints another line. Go twin:
# TestDispatchRefusesASpecWithNoName (internal/bootstrap).
@test "bootstrap::dispatch refuses a spec with no metadata.name" {
  _write_fake_driver_with_export
  bootstrap::apply() { echo "apply must not run"; }
  local src calls fails="" tail='spec:\n  bootstrap:\n    - testcni\n'
  local want="[error] bootstrap: cluster spec has no metadata.name (${CLUSTER_YAML})"
  for src in 'kind: Lo\n' 'kind: Lo\nmetadata:\n  name: ~\n' 'kind: Lo\nmetadata:\n  name: ""\n' \
    'kind: Lo\nmetadata:\n  name: "null"\n' 'kind: Lo\nmetadata:\n  name: {a: b}\n' \
    'kind: Lo\nmetadata:\n  name: [a]\n' 'x: &e ~\nkind: Lo\nmetadata:\n  name: *e\n' \
    'kind: Lo\nmetadata: [x]\n'; do
    printf '%b' "${src}${tail}" > "${CLUSTER_YAML}"
    _kind_read_stub fail
    run bootstrap::dispatch "test.lok8s.dev"
    unset -f yq
    calls="$(_kind_stub_calls)"
    # Each form that fails is listed, not only the first one.
    if [[ "${status}" != 1 || "${output}" != "${want}" || -n "${calls}" ]]; then
      fails+="${src}: rc ${status} (want 1), reads of the kind [${calls}], output: ${output}"$'\n'
    fi
  done
  [[ -z "${fails}" ]] || { printf '%s' "${fails}"; return 1; }
}

# A merge key in the top mapping or in metadata gives no name too (yq
# follows a merge key, yaml.v3 does not), also next to a name. So does an
# alias key there, whatever it names (DOMAIN_YQ_IS_MERGE has the reason).
# The line names that key,
# not a missing name, and names the top when both mappings have one. A spec
# with no such key gets the line of a missing name ("refuses a spec with no
# metadata.name" above). The read of the kind is stubbed to fail:
# a run that reaches it prints another line. A read of the merge key that
# fails or ends early stops the run as a read of the name does. Go twin:
# TestDispatchRefusesASpecWithNoName (internal/bootstrap).
@test "bootstrap::dispatch names a merge key on the path of the name" {
  _write_fake_driver_with_export
  bootstrap::apply() { echo "apply must not run"; }
  local row src at calls mode fails="" tail='spec:\n  bootstrap:\n    - testcni\n'
  for row in 'in metadata|b: &b {name: e2e-test}\nkind: Lo\nmetadata: {<<: *b}\n' \
    'in metadata|b: &b {x: 1}\nkind: Lo\nmetadata: {<<: *b, name: e2e-test}\n' \
    'at the top of the file|b: &b {metadata: {name: e2e-test}}\n<<: *b\nkind: Lo\n' \
    'at the top of the file|b: &b {x: 1}\n<<: *b\nkind: Lo\nmetadata: {<<: *b, name: e2e-test}\n' \
    'at the top of the file|b: &b {x: 1}\n<<: *b\nkind: Lo\nmetadata:\n  name: e2e-test\n' \
    'in metadata|k: &k name\nkind: Lo\nmetadata: {*k : e2e-test}\n' \
    'in metadata|x: &name other\nkind: Lo\nmetadata: {*name : e2e-test}\n' \
    'in metadata|x: &k other\nkind: Lo\nmetadata: {*k : a, name: e2e-test}\n' \
    'at the top of the file|x: &metadata {name: other}\nkind: Lo\n*metadata : {name: e2e-test}\n'; do
    at="${row%%|*}" src="${row#*|}"
    printf '%b' "${src}${tail}" > "${CLUSTER_YAML}"
    _kind_read_stub fail
    run bootstrap::dispatch "test.lok8s.dev"
    unset -f yq
    calls="$(_kind_stub_calls)"
    if [[ "${status}" != 1 || -n "${calls}" \
          || "${output}" != "[error] bootstrap: cluster spec has a merge key (<<) or an alias key ${at}, so lo does not read metadata.name (${CLUSTER_YAML}). Remove the merge key or the alias key." ]]; then
      fails+="${src}: rc ${status} (want 1), reads of the kind [${calls}], output: ${output}"$'\n'
    fi
  done
  [[ -z "${fails}" ]] || { printf '%s' "${fails}"; return 1; }
  for mode in fail cut; do
    _yq_cut '= "at the top of the file"' "${mode}"
    run bootstrap::dispatch "test.lok8s.dev"
    unset -f yq
    [[ "${status}" == 1 ]] || { echo "${mode}: rc ${status}, want 1; output: ${output}"; return 1; }
    assert_output "[error] bootstrap: failed to read ${CLUSTER_YAML}"
    [[ "$(wc -l < "${YQ_CUT_LOG}")" == 1 ]] || { echo "${mode}: the stub ran $(wc -l < "${YQ_CUT_LOG}") times"; return 1; }
  done
}

# An alias as metadata or as the name in a file with a key name twice in one
# mapping gives no name (name_hidden): DOMAIN_YQ_DEREF finds the anchor with
# `...`, which skips the earlier entry of o.m, so the read gave the name one
# where the Go twin reads e2e-test. The line names the alias. A merge key at
# the top comes first, and the alias line comes before a merge key in
# metadata, which the read finds through the alias. Go twin:
# TestDispatchRefusesASpecWithNoName (internal/bootstrap).
@test "bootstrap::dispatch refuses an alias on the path of the name in a spec with a key name twice" {
  _write_fake_driver_with_export
  bootstrap::apply() { echo "apply must not run"; }
  local row src at want calls fails="" tail='spec:\n  bootstrap:\n    - testcni\n'
  local hidden="[error] bootstrap: cluster spec has an alias on the path to metadata.name in a file that has a key twice in one mapping, so lo does not read metadata.name (${CLUSTER_YAML}). Write metadata.name without an alias, or write each key once."
  for row in 'hidden|a: &m {name: one}\no: {m: &m {name: e2e-test}, m: 1}\nkind: Lo\nmetadata: *m\n' \
    'hidden|a: &n one\no: {m: &n e2e-test, m: 1}\nkind: Lo\nmetadata:\n  name: *n\n' \
    'hidden|a: &m {<<: {name: one}}\no: {m: &m {name: e2e-test}, m: 1}\nkind: Lo\nmetadata: *m\n' \
    'at the top of the file|b: &b {x: 1}\n<<: *b\no: {k: 1, k: 2}\nkind: Lo\nmetadata: *b\n'; do
    at="${row%%|*}" src="${row#*|}"
    want="${hidden}"
    [[ "${at}" == hidden ]] || want="[error] bootstrap: cluster spec has a merge key (<<) or an alias key ${at}, so lo does not read metadata.name (${CLUSTER_YAML}). Remove the merge key or the alias key."
    printf '%b' "${src}${tail}" > "${CLUSTER_YAML}"
    _kind_read_stub fail
    run bootstrap::dispatch "test.lok8s.dev"
    unset -f yq
    calls="$(_kind_stub_calls)"
    if [[ "${status}" != 1 || -n "${calls}" || "${output}" != "${want}" ]]; then
      fails+="${src}: rc ${status} (want 1), reads of the kind [${calls}], output: ${output}"$'\n'
    fi
  done
  [[ -z "${fails}" ]] || { printf '%s' "${fails}"; return 1; }
}

# A key name twice off the path of the name, and an alias off that path, do
# not stop the read: the kubeconfig is the one of the name. The test is
# about the name read, so bootstrap::preflight is a stub: its forms check
# refuses a spec file with a key name twice (FormUnreadable). Go twin:
# TestSpecMetadataName (internal/bootstrap).
@test "bootstrap::dispatch reads the name in a spec with a key name twice and no alias on the path" {
  _write_fake_driver_with_export
  bootstrap::apply() { echo "apply kubeconfig=[${3}]"; }
  bootstrap::preflight() { :; }
  local src
  for src in 'o: {k: 1, k: 2}\nkind: Lo\nmetadata:\n  name: e2e-test\n' \
    'l: &l {a: b}\no: {k: 1, k: 2}\nkind: Lo\nmetadata:\n  name: e2e-test\n  labels: *l\n'; do
    printf '%bspec:\n  provider:\n    name: hetzner\n  bootstrap:\n    - testcni\n' "${src}" > "${CLUSTER_YAML}"
    run bootstrap::dispatch "test.lok8s.dev"
    assert_success
    assert_output "apply kubeconfig=[${PATH_BASE}/.kubeconfig/e2e-test.yaml]"
  done
}

# An alias as the name counts with the node that it names, as yaml.v3 (the Go
# twin) reads it: the kubeconfig is the one of that name.
@test "bootstrap::dispatch reads an alias as the name as the node that it names" {
  _write_fake_driver_with_export
  bootstrap::apply() { echo "apply kubeconfig=[${3}]"; }
  printf 'x: &n e2e-test\nkind: Lo\nmetadata:\n  name: *n\nspec:\n  provider:\n    name: hetzner\n  bootstrap:\n    - testcni\n' > "${CLUSTER_YAML}"
  run bootstrap::dispatch "test.lok8s.dev"
  assert_success
  assert_output "apply kubeconfig=[${PATH_BASE}/.kubeconfig/e2e-test.yaml]"
}

# bootstrap::preflight stops on a read of the kind that fails or ends early:
# with an empty kind the plan has no default entry of the driver, and the
# check of the submodules would not run before the driver step.
@test "bootstrap::preflight stops on a read of the kind that fails or ends early" {
  write_cluster_spec "testcni"
  local mode
  for mode in fail cut; do
    _yq_cut "${KIND_READ_TEXT}" "${mode}"
    run bootstrap::preflight "test.lok8s.dev" "${CLUSTER_YAML}"
    unset -f yq
    [[ "${status}" == 1 ]] || { echo "${mode}: rc ${status}, want 1; output: ${output}"; return 1; }
    assert_output "[error] bootstrap: failed to read ${CLUSTER_YAML}"
    [[ "$(wc -l < "${YQ_CUT_LOG}")" == 1 ]] || { echo "${mode}: the stub ran $(wc -l < "${YQ_CUT_LOG}") times"; return 1; }
  done
}

@test "bootstrap::dispatch rejects a path-traversal domain (no filesystem access)" {
  run bootstrap::dispatch "../../../etc"
  assert_failure
  assert_output --partial "invalid domain name"
}

@test "bootstrap::dispatch rejects a malicious cluster kind (path traversal in .kind)" {
  # A crafted spec whose kind traverses out of drivers/ must be rejected BEFORE
  # the source — it must never source an arbitrary file.
  cat > "${CLUSTER_YAML}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: ../../../tmp/evil
metadata:
  name: e2e-test
YAML

  bootstrap::apply() { echo "apply must not run"; }

  run bootstrap::dispatch "test.lok8s.dev"
  assert_failure
  assert_output --partial "invalid cluster kind"
  [[ "${output}" != *"apply must not run"* ]]
}

# --- bootstrap::_restore_d (pre-bootstrap DR restore) ---

@test "restore_d: no restore.d dir is a silent no-op" {
  source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap"
  export PATH_CLUSTERS="${BATS_TEST_TMPDIR}/clusters"
  mkdir -p "${PATH_CLUSTERS}/test.lok8s.dev"
  kubectl() { echo "kubectl-called" >> "${BATS_TEST_TMPDIR}/kubectl.log"; }
  run bootstrap::_restore_d "test.lok8s.dev" "${BATS_TEST_TMPDIR}/kubeconfig"
  [ "$status" -eq 0 ]
  [ ! -f "${BATS_TEST_TMPDIR}/kubectl.log" ]
}

@test "restore_d: plaintext store working copy wins (no sops needed)" {
  source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap"
  export PATH_CLUSTERS="${BATS_TEST_TMPDIR}/clusters"
  # Cross-domain-skew regression: a stale PATH_SECRETS (another domain's store,
  # e.g. exported by an earlier build) must be IGNORED — the store resolves
  # from the domain argument.
  export PATH_SECRETS="${BATS_TEST_TMPDIR}/clusters/other.lok8s.dev/secrets"
  mkdir -p "${PATH_SECRETS}/restore.d"
  echo "kind: WrongDomainSecret" > "${PATH_SECRETS}/restore.d/tls-a.yaml"
  local d="${PATH_CLUSTERS}/test.lok8s.dev"
  mkdir -p "${d}/restore.d" "${d}/secrets/restore.d"
  echo "cipher" > "${d}/restore.d/tls-a.sops.yaml"
  echo "kind: Secret" > "${d}/secrets/restore.d/tls-a.yaml"
  kubectl() { echo "$*" >> "${BATS_TEST_TMPDIR}/kubectl.log"; cat >> "${BATS_TEST_TMPDIR}/kubectl.stdin"; }
  sops() { echo "sops-called" >> "${BATS_TEST_TMPDIR}/sops.log"; return 1; }
  run bootstrap::_restore_d "test.lok8s.dev" "${BATS_TEST_TMPDIR}/kubeconfig"
  [ "$status" -eq 0 ]
  [[ "$output" == *"restore.d — 1 applied, 0 skipped"* ]]
  # Pin the args: right kubeconfig, and THIS domain's working copy (not
  # PATH_SECRETS's) on stdin: lo applies the copy that it checked.
  grep -q -- "--kubeconfig ${BATS_TEST_TMPDIR}/kubeconfig" "${BATS_TEST_TMPDIR}/kubectl.log"
  grep -q -- "-f -" "${BATS_TEST_TMPDIR}/kubectl.log"
  [ "$(cat "${BATS_TEST_TMPDIR}/kubectl.stdin")" = "kind: Secret" ]
  [ ! -f "${BATS_TEST_TMPDIR}/sops.log" ]
}

# The Go twin is TestRestoreDRefusesAMarkedWorkingCopyWithoutAFallback.
# The guard refuses a working copy with a keys-only Secret: lo applies
# nothing for that entry and does not decrypt its .sops.yaml. The next
# entry still restores.
@test "restore_d: a store working copy with a keys-only Secret is not applied and does not fall back to sops" {
  source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap"
  export PATH_CLUSTERS="${BATS_TEST_TMPDIR}/clusters"
  unset PATH_SECRETS
  local d="${PATH_CLUSTERS}/test.lok8s.dev"
  mkdir -p "${d}/restore.d" "${d}/secrets/restore.d"
  echo "cipher" > "${d}/restore.d/tls-a.sops.yaml"
  echo "cipher" > "${d}/restore.d/tls-b.sops.yaml"
  printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: tls\n  annotations:\n    secrets.lok8s.dev/keys-only: "true"\ndata:\n  tls.key: ""\n' > "${d}/secrets/restore.d/tls-a.yaml"
  kubectl() { echo "$*" >> "${BATS_TEST_TMPDIR}/kubectl.log"; cat >> "${BATS_TEST_TMPDIR}/kubectl.stdin"; }
  sops() { echo "${2##*/}" >> "${BATS_TEST_TMPDIR}/sops.log"; echo "kind: Secret"; }
  run bootstrap::_restore_d "test.lok8s.dev" "${BATS_TEST_TMPDIR}/kubeconfig"
  [ "$status" -eq 0 ]
  assert_output --partial "bootstrap: restore.d: refusing to apply tls-a (store working copy): it holds a keys-only Secret (secrets.lok8s.dev/keys-only), which would replace each value with an empty one"
  assert_output --partial "bootstrap: restore.d skips tls-a — lo does not fall back to tls-a.sops.yaml after it finds a keys-only Secret in the store working copy"
  assert_output --partial "restore.d — 1 applied, 1 skipped"
  # Only tls-b is decrypted and applied.
  [ "$(cat "${BATS_TEST_TMPDIR}/sops.log")" = "tls-b.sops.yaml" ]
  [ "$(wc -l < "${BATS_TEST_TMPDIR}/kubectl.log")" -eq 1 ]
  [ "$(cat "${BATS_TEST_TMPDIR}/kubectl.stdin")" = "kind: Secret" ]
}

# The Go twin is TestRestoreDFallsBackFromAWorkingCopyThatCannotBeChecked.
# A working copy that does not parse, or that cannot be read, is not
# applied. lo uses the .sops.yaml file, as after a failed apply: the guard
# checks the decrypted manifest too.
@test "restore_d: a store working copy that cannot be checked falls back to sops" {
  source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap"
  export PATH_CLUSTERS="${BATS_TEST_TMPDIR}/clusters"
  unset PATH_SECRETS
  local d="${PATH_CLUSTERS}/test.lok8s.dev" copy want
  local -a cases=(
    'not YAML|kind: [Secret\n|does not parse as YAML'
    'unreadable|kind: Secret\nmetadata:\n  name: from-the-copy\n|cannot be read'
  )
  kubectl() { echo "$*" >> "${BATS_TEST_TMPDIR}/kubectl.log"; cat >> "${BATS_TEST_TMPDIR}/kubectl.stdin"; }
  sops() { echo "${2##*/}" >> "${BATS_TEST_TMPDIR}/sops.log"; printf 'kind: Secret\nmetadata:\n  name: from-%s\n' "${2##*/}"; }
  local c name
  for c in "${cases[@]}"; do
    IFS='|' read -r name copy want <<< "${c}"
    if [[ "${name}" == unreadable && "$(id -u)" -eq 0 ]]; then continue; fi
    rm -rf "${d}" "${BATS_TEST_TMPDIR}/kubectl.log" "${BATS_TEST_TMPDIR}/kubectl.stdin" "${BATS_TEST_TMPDIR}/sops.log"
    mkdir -p "${d}/restore.d" "${d}/secrets/restore.d"
    echo "cipher" > "${d}/restore.d/tls-a.sops.yaml"
    echo "cipher" > "${d}/restore.d/tls-b.sops.yaml"
    printf '%b' "${copy}" > "${d}/secrets/restore.d/tls-a.yaml"
    [[ "${name}" != unreadable ]] || chmod 0 "${d}/secrets/restore.d/tls-a.yaml"
    run bootstrap::_restore_d "test.lok8s.dev" "${BATS_TEST_TMPDIR}/kubeconfig"
    chmod 0644 "${d}/secrets/restore.d/tls-a.yaml"
    [ "$status" -eq 0 ] || { echo "${name}: status ${status}"; return 1; }
    [[ "$output" == *"bootstrap: restore.d: tls-a (store working copy) ${want}; lo uses tls-a.sops.yaml"* ]] || { echo "${name}: ${output}"; return 1; }
    [[ "$output" != *"refusing to apply tls-a"* ]] || { echo "${name}: ${output}"; return 1; }
    [[ "$output" == *"restore.d — 2 applied, 0 skipped"* ]] || { echo "${name}: ${output}"; return 1; }
    # Both entries are decrypted, and kubectl gets the decrypted manifests.
    [ "$(cat "${BATS_TEST_TMPDIR}/sops.log")" = $'tls-a.sops.yaml\ntls-b.sops.yaml' ] || { echo "${name}: sops $(cat "${BATS_TEST_TMPDIR}/sops.log")"; return 1; }
    [ "$(wc -l < "${BATS_TEST_TMPDIR}/kubectl.log")" -eq 2 ] || { echo "${name}: $(cat "${BATS_TEST_TMPDIR}/kubectl.log")"; return 1; }
    [ "$(cat "${BATS_TEST_TMPDIR}/kubectl.stdin")" = $'kind: Secret\nmetadata:\n  name: from-tls-a.sops.yaml\nkind: Secret\nmetadata:\n  name: from-tls-b.sops.yaml' ] || { echo "${name}: stdin $(cat "${BATS_TEST_TMPDIR}/kubectl.stdin")"; return 1; }
  done
}

# No Go twin: the Go check parses without yq. Without yq, lo cannot check
# the store working copy: it says why and uses the .sops.yaml file, and the
# guard refuses the decrypted manifest too, as it cannot check that either.
# Nothing is applied. The PATH keeps the tools of the restore (cat,
# mktemp, basename, head, rm); sops and kubectl are stubs.
@test "restore_d: without yq, neither the working copy nor the decrypted manifest is applied" {
  source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap"
  export PATH_CLUSTERS="${BATS_TEST_TMPDIR}/clusters"
  unset PATH_SECRETS
  local d="${PATH_CLUSTERS}/test.lok8s.dev" tool
  mkdir -p "${d}/restore.d" "${d}/secrets/restore.d" "${BATS_TEST_TMPDIR}/no-yq"
  echo "cipher" > "${d}/restore.d/tls-a.sops.yaml"
  printf 'kind: Secret\nmetadata:\n  name: from-the-copy\n' > "${d}/secrets/restore.d/tls-a.yaml"
  for tool in cat mktemp basename head rm; do ln -s "$(command -v "${tool}")" "${BATS_TEST_TMPDIR}/no-yq/${tool}"; done
  kubectl() { echo "$*" >> "${BATS_TEST_TMPDIR}/kubectl.log"; }
  sops() { echo "${2##*/}" >> "${BATS_TEST_TMPDIR}/sops.log"; printf 'kind: Secret\nmetadata:\n  name: from-sops\n'; }
  _restore_without_yq() { local PATH="${BATS_TEST_TMPDIR}/no-yq"; bootstrap::_restore_d "$@"; }
  run _restore_without_yq "test.lok8s.dev" "${BATS_TEST_TMPDIR}/kubeconfig"
  assert_success
  assert_output --partial "bootstrap: restore.d: tls-a (store working copy) cannot be checked for a keys-only Secret: yq is not installed. Install yq v4.54.3 or later (b install installs the pinned yq). lo uses tls-a.sops.yaml"
  assert_output --partial "bootstrap: restore.d: refusing to apply tls-a (sops): it cannot be checked for a keys-only Secret (secrets.lok8s.dev/keys-only): yq is not installed."
  assert_output --partial "restore.d — 0 applied, 1 skipped"
  [ "$(cat "${BATS_TEST_TMPDIR}/sops.log")" = "tls-a.sops.yaml" ]
  [ ! -e "${BATS_TEST_TMPDIR}/kubectl.log" ]
}

# The Go twin is TestRestoreDAppliesTheExactBytes. The last value of each
# manifest is a `|+` block scalar that ends in newlines: kubectl gets the
# bytes of the working copy, and of the decrypted manifest, byte for byte.
# The decrypted manifest differs from the working copy, so a restore that
# used the decrypted manifest in place of the working copy fails the first
# check.
@test "restore_d: kubectl gets the exact bytes of the working copy and of the decrypted manifest" {
  source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap"
  export PATH_CLUSTERS="${BATS_TEST_TMPDIR}/clusters"
  unset PATH_SECRETS
  local d="${PATH_CLUSTERS}/test.lok8s.dev"
  export DOC="${BATS_TEST_TMPDIR}/doc.yaml" SOPS_DOC="${BATS_TEST_TMPDIR}/sops-doc.yaml"
  printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: tls\nstringData:\n  tls.crt: |+\n    cert\n\n\n' > "${DOC}"
  printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: tls-from-sops\nstringData:\n  tls.crt: |+\n    sops-cert\n\n' > "${SOPS_DOC}"
  mkdir -p "${d}/restore.d" "${d}/secrets/restore.d"
  echo "cipher" > "${d}/restore.d/tls-a.sops.yaml"
  kubectl() { cat > "${BATS_TEST_TMPDIR}/kubectl.stdin"; }
  sops() { cat "${SOPS_DOC}"; }
  cp "${DOC}" "${d}/secrets/restore.d/tls-a.yaml"
  run bootstrap::_restore_d "test.lok8s.dev" "${BATS_TEST_TMPDIR}/kubeconfig"
  [ "$status" -eq 0 ]
  assert_output --partial "restore.d — 1 applied, 0 skipped"
  cmp "${DOC}" "${BATS_TEST_TMPDIR}/kubectl.stdin"
  rm -f "${d}/secrets/restore.d/tls-a.yaml" "${BATS_TEST_TMPDIR}/kubectl.stdin"
  run bootstrap::_restore_d "test.lok8s.dev" "${BATS_TEST_TMPDIR}/kubeconfig"
  [ "$status" -eq 0 ]
  assert_output --partial "restore.d — 1 applied, 0 skipped"
  cmp "${SOPS_DOC}" "${BATS_TEST_TMPDIR}/kubectl.stdin"
}

# Tracing is off where lo holds a restore manifest (the rules at the top of
# utils/keysonly.sh): under bash -x, and with BASH_XTRACEFD on a file, no
# value of the working copy or of the decrypted manifest is in stdout,
# stderr or the trace. The kubectl stub shows that both were applied.
@test "restore_d: the restore traces no Secret value" {
  source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap"
  export PATH_CLUSTERS="${BATS_TEST_TMPDIR}/clusters"
  unset PATH_SECRETS
  local d="${PATH_CLUSTERS}/test.lok8s.dev"
  mkdir -p "${d}/restore.d" "${d}/secrets/restore.d"
  echo "cipher" > "${d}/restore.d/tls-a.sops.yaml"
  echo "cipher" > "${d}/restore.d/tls-b.sops.yaml"
  printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: a\nstringData:\n  tls.key: xtrace-canary-restore-copy\n' > "${d}/secrets/restore.d/tls-a.yaml"
  export RESTORE_LOG="${BATS_TEST_TMPDIR}/kubectl.log"
  kubectl() { cat >> "${RESTORE_LOG}"; }
  sops() { printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: b\nstringData:\n  tls.key: xtrace-canary-restore-sops\n'; }
  assert_no_trace_leak xtrace-canary-restore bootstrap::_restore_d "test.lok8s.dev" "${BATS_TEST_TMPDIR}/kubeconfig"
  grep -qF xtrace-canary-restore-copy "${RESTORE_LOG}"
  grep -qF xtrace-canary-restore-sops "${RESTORE_LOG}"
}

# The Go twin is TestRestoreDRefusesTheDecryptedManifest. Without a working
# copy, the guard checks the decrypted manifest: one with a keys-only
# Secret, or one that does not parse, is skipped.
@test "restore_d: a decrypted manifest with a keys-only Secret is not applied" {
  source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap"
  export PATH_CLUSTERS="${BATS_TEST_TMPDIR}/clusters"
  unset PATH_SECRETS
  local d="${PATH_CLUSTERS}/test.lok8s.dev"
  mkdir -p "${d}/restore.d"
  echo "cipher" > "${d}/restore.d/tls-a.sops.yaml"
  kubectl() { echo "$*" >> "${BATS_TEST_TMPDIR}/kubectl.log"; cat > /dev/null; }
  export DEC_FILE="${BATS_TEST_TMPDIR}/dec.yaml"
  sops() { cat "${DEC_FILE}"; }
  printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: tls\n  annotations:\n    secrets.lok8s.dev/keys-only: "true"\ndata:\n  tls.key: ""\n' > "${DEC_FILE}"
  run bootstrap::_restore_d "test.lok8s.dev" "${BATS_TEST_TMPDIR}/kubeconfig"
  [ "$status" -eq 0 ]
  assert_output --partial "bootstrap: restore.d: refusing to apply tls-a (sops): it holds a keys-only Secret (secrets.lok8s.dev/keys-only), which would replace each value with an empty one"
  assert_output --partial "restore.d — 0 applied, 1 skipped"
  [ ! -f "${BATS_TEST_TMPDIR}/kubectl.log" ]
  printf 'kind: [Secret\n' > "${DEC_FILE}"
  run bootstrap::_restore_d "test.lok8s.dev" "${BATS_TEST_TMPDIR}/kubeconfig"
  [ "$status" -eq 0 ]
  assert_output --partial "bootstrap: restore.d: refusing to apply tls-a (sops): it does not parse as YAML, so it cannot be checked for a keys-only Secret (secrets.lok8s.dev/keys-only)"
  assert_output --partial "restore.d — 0 applied, 1 skipped"
  [ ! -f "${BATS_TEST_TMPDIR}/kubectl.log" ]
}

@test "restore_d: sops fallback when no plaintext working copy" {
  source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap"
  export PATH_CLUSTERS="${BATS_TEST_TMPDIR}/clusters"
  unset PATH_SECRETS
  local d="${PATH_CLUSTERS}/test.lok8s.dev"
  mkdir -p "${d}/restore.d"
  echo "cipher" > "${d}/restore.d/tls-b.sops.yaml"
  kubectl() { [[ " $* " != *" -f - "* ]] || cat > /dev/null; echo "$*" >> "${BATS_TEST_TMPDIR}/kubectl.log"; }
  sops() { echo "$*" >> "${BATS_TEST_TMPDIR}/sops.log"; echo "kind: Secret"; }
  run bootstrap::_restore_d "test.lok8s.dev" "${BATS_TEST_TMPDIR}/kubeconfig"
  [ "$status" -eq 0 ]
  # Pin the args: sops decrypts THE file; kubectl applies stdin to the right kubeconfig
  grep -q -- "-d ${d}/restore.d/tls-b.sops.yaml" "${BATS_TEST_TMPDIR}/sops.log"
  grep -q -- "--kubeconfig ${BATS_TEST_TMPDIR}/kubeconfig" "${BATS_TEST_TMPDIR}/kubectl.log"
  grep -q -- "-f -" "${BATS_TEST_TMPDIR}/kubectl.log"
  [[ "$output" == *"restore.d — 1 applied, 0 skipped"* ]]
}

@test "restore_d: sops stderr is separated — never piped into kubectl stdin" {
  source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap"
  export PATH_CLUSTERS="${BATS_TEST_TMPDIR}/clusters"
  unset PATH_SECRETS
  local d="${PATH_CLUSTERS}/test.lok8s.dev"
  mkdir -p "${d}/restore.d"
  echo "cipher" > "${d}/restore.d/tls-w.sops.yaml"
  # sops succeeds but emits a WARNING on stderr; kubectl must receive ONLY the
  # payload (an earlier regression: `sops 2>&1 | kubectl` mixed the warning into
  # the YAML stream).
  kubectl() { cat > "${BATS_TEST_TMPDIR}/kubectl.stdin"; }
  sops() { echo "WARN: deprecated keygroup" >&2; echo "kind: Secret"; }
  run bootstrap::_restore_d "test.lok8s.dev" "${BATS_TEST_TMPDIR}/kubeconfig"
  [ "$status" -eq 0 ]
  [[ "$output" == *"restore.d — 1 applied, 0 skipped"* ]]
  [ "$(cat "${BATS_TEST_TMPDIR}/kubectl.stdin")" = "kind: Secret" ]
}

@test "restore_d: decrypt failure warns and continues (never fatal)" {
  source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap"
  export PATH_CLUSTERS="${BATS_TEST_TMPDIR}/clusters"
  unset PATH_SECRETS
  local d="${PATH_CLUSTERS}/test.lok8s.dev"
  mkdir -p "${d}/restore.d"
  echo "cipher" > "${d}/restore.d/tls-c.sops.yaml"
  kubectl() { return 1; }
  sops() { return 1; }
  run bootstrap::_restore_d "test.lok8s.dev" "${BATS_TEST_TMPDIR}/kubeconfig"
  [ "$status" -eq 0 ]
  [[ "$output" == *"could not decrypt/apply tls-c"* ]]
  [[ "$output" == *"restore.d — 0 applied, 1 skipped"* ]]
}

# Issue #304: a failed decrypt prints fixed text that names the file, also at
# debug, and never the sops stderr: on a MAC mismatch it holds two unkeyed
# SHA-512 digests of the plaintext. The stub prints obvious fakes (128 zeros,
# 128 ones). The Go twin is TestRestoreDDecryptFailurePrintsNoSopsText.
@test "restore_d: a failed decrypt prints no sops text, also at debug" {
  source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap"
  export PATH_CLUSTERS="${BATS_TEST_TMPDIR}/clusters" DEBUG=1
  unset PATH_SECRETS
  local d="${PATH_CLUSTERS}/test.lok8s.dev"
  mkdir -p "${d}/restore.d"
  echo "cipher" > "${d}/restore.d/tls-c.sops.yaml"
  kubectl() { echo "kubectl-called" >> "${BATS_TEST_TMPDIR}/kubectl.log"; return 1; }
  sops() {
    local a b
    a="$(printf '0%.0s' {1..128})"; b="${a//0/1}"
    printf 'MAC mismatch. File has %s, computed %s\nsecond line\n' "${a}" "${b}" >&2
    return 1
  }
  run bootstrap::_restore_d "test.lok8s.dev" "${BATS_TEST_TMPDIR}/kubeconfig"
  assert_success
  assert_line "[debug] bootstrap: restore.d tls-c.sops.yaml decrypt failed"
  assert_line "[warn] bootstrap: restore.d could not decrypt/apply tls-c — skipping (its owner will re-create/re-issue)"
  assert_output --partial "restore.d — 0 applied, 1 skipped"
  refute_output --partial "0000000000000000"
  refute_output --partial "1111111111111111"
  refute_output --partial "MAC mismatch"
  refute_output --partial "second line"
  [ ! -f "${BATS_TEST_TMPDIR}/kubectl.log" ]
}

# A failed apply prints fixed text, also at debug, and never the kubectl
# stderr: it can quote a value of the manifest. Both applies of the entry
# fail: the store working copy, then the decrypted .sops.yaml. The Go twin is
# TestRestoreDApplyFailurePrintsNoKubectlText.
@test "restore_d: a failed apply prints no kubectl text, also at debug" {
  source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap"
  export PATH_CLUSTERS="${BATS_TEST_TMPDIR}/clusters" DEBUG=1
  unset PATH_SECRETS
  local d="${PATH_CLUSTERS}/test.lok8s.dev"
  mkdir -p "${d}/restore.d" "${d}/secrets/restore.d"
  echo "cipher" > "${d}/restore.d/tls-d.sops.yaml"
  echo "kind: Secret" > "${d}/secrets/restore.d/tls-d.yaml"
  kubectl() {
    cat > /dev/null
    echo "kubectl-called" >> "${BATS_TEST_TMPDIR}/kubectl.log"
    echo "Error from server: failed to create typed patch object (/v1, Kind=Secret) default/tls: .stringData.tls.crt: expected string, got &value.valueUnstructured{Value:apply-value-canary}" >&2
    return 1
  }
  sops() { echo "kind: Secret"; }
  run bootstrap::_restore_d "test.lok8s.dev" "${BATS_TEST_TMPDIR}/kubeconfig"
  assert_success
  [ "$(wc -l < "${BATS_TEST_TMPDIR}/kubectl.log")" -eq 2 ]
  assert_line "[debug] bootstrap: restore.d tls-d store-copy apply failed"
  assert_line "[debug] bootstrap: restore.d tls-d apply failed"
  assert_line "[warn] bootstrap: restore.d could not decrypt/apply tls-d — skipping (its owner will re-create/re-issue)"
  assert_output --partial "restore.d — 0 applied, 1 skipped"
  refute_output --partial "apply-value-canary"
  refute_output --partial "typed patch"
}

# ── Buffered parallel output → de-interleaved collapsed blocks ────────────────

@test "bootstrap::apply flushes each parallel entry as one collapsed block (no raw interleaving)" {
  export LOK8S_BOOTSTRAP_PARALLEL=8
  # Stub the per-entry apply to emit kubectl-style lines on stdout — the launch
  # site buffers them per job; the reap must render collapsed blocks instead.
  bootstrap::_apply_one() {
    local name="$1"
    printf 'configmap/%s-one serverside-applied\n' "${name}"
    printf 'deployment.apps/%s-two serverside-applied\n' "${name}"
    sleep 0.1
    return 0
  }
  local n
  for n in a b; do mkdir -p "${PATH_LOK8S}/addons/${n}"; done
  write_cluster_spec "a" "b"

  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  [ "$status" -eq 0 ]
  # each entry is one collapsed block…
  [[ "$output" == *"a "*"· 2 resources"* ]]
  [[ "$output" == *"b "*"· 2 resources"* ]]
  # …and the raw per-object lines never reach the terminal
  [[ "$output" != *"serverside-applied"* ]]
}

@test "bootstrap::apply: a failed entry's block is ✗-marked with its errors surfaced" {
  export LOK8S_BOOTSTRAP_PARALLEL=8
  bootstrap::_apply_one() {
    local name="$1"
    printf 'secret/%s serverside-applied\n' "${name}"
    if [[ "${name}" == "b" ]]; then
      echo 'Error from server: admission webhook denied'
      echo 'Error from server: admission webhook denied'
      return 1
    fi
    return 0
  }
  local n
  for n in a b; do mkdir -p "${PATH_LOK8S}/addons/${n}"; done
  write_cluster_spec "a" "b"

  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"✗"*"b"*"· 1 resource"* ]]
  [[ "$output" == *"admission webhook denied"* ]]
  [[ "$output" == *"×2"* ]]        # duplicate error lines deduped with a count
  [[ "$output" == *"✓"*"a"* ]]     # the unrelated entry still applied + rendered
}

@test "ticker: inert off-tty (never leaves a background pid behind)" {
  # Under bats stdout is not a terminal, so the animation must not start — the
  # safety property that keeps CI/piped logs free of spinner frames.
  _BS_TICKER_PID=""
  _BS_RUNIDX=(); _BS_DONE=0
  local n=0 _names=()
  run bootstrap::_ticker_start
  [ "$status" -eq 0 ]
  bootstrap::_ticker_start
  [ -z "${_BS_TICKER_PID}" ]
  # stop is a no-op when nothing started
  bootstrap::_ticker_stop
}

@test "bootstrap::apply: DEBUG flushes verbatim (de-interleaved, never collapsed)" {
  # kapply's contract: verbose (lo -v) prints everything, no aggregation — the
  # buffered-block flush must honor it too.
  export LOK8S_BOOTSTRAP_PARALLEL=8 DEBUG=1
  bootstrap::_apply_one() {
    printf 'configmap/%s-one serverside-applied\n' "$1"
    return 0
  }
  mkdir -p "${PATH_LOK8S}/addons/a"
  write_cluster_spec "a"
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  [ "$status" -eq 0 ]
  [[ "$output" == *"configmap/a-one serverside-applied"* ]]
  [[ "$output" != *"· 1 resource"* ]]
}

# ── the kubectl output of an entry stays private ─────────────────────────────
# CANARY_VALUE stands for a value of the manifest that kubectl quotes in its
# output (a field error prints "Invalid value: <value>"). It is a made-up
# string. A background entry's kapply appends the kubectl output to
# KAPPLY_PRIVATE_LOG; the reap parks and counts from that file and prints
# fixed lines. The Go twins are in internal/bootstrap/private_test.go.

CANARY_VALUE=zq7Canary9xLm2
# STDERR_CANARY stands for a value that kubectl quotes on its stderr (an
# error or a warning), apart from CANARY_VALUE on its stdout.
STDERR_CANARY=zq7StderrCanary4kWp

# _private_kubectl_stub <apply-output> <apply-rc> [<apply-stderr>] — kubectl
# answers `apply` with <apply-output> on stdout, <apply-stderr> on stderr
# and <apply-rc>, every other verb with 0 and no output. KENV gets the verb
# and the KUBERC of each call.
_private_kubectl_stub() {
  export KENV="${BATS_TEST_TMPDIR}/kubectl.env"; : > "${KENV}"
  export APPLY_OUT="${1}" APPLY_RC="${2}" APPLY_ERR="${3-}"
  kubectl() {
    local verb="$1"; [[ "$1" == "--kubeconfig" ]] && verb="$3"
    echo "${verb} KUBERC=${KUBERC-<unset>}" >> "${KENV}"
    [[ " $* " != *" -f - "* ]] || cat >/dev/null
    if [[ "${verb}" == apply ]]; then
      printf '%s\n' "${APPLY_OUT}"
      [[ -z "${APPLY_ERR}" ]] || printf '%s\n' "${APPLY_ERR}" >&2
      return "${APPLY_RC}"
    fi
    return 0
  }
  export -f kubectl
}

@test "bootstrap::apply: the kubectl output of an entry stays private (each level, success and failure)" {
  write_cluster_spec "testcni"
  unset LO_SHOW_SENSITIVE_OUTPUT
  local lvl
  for lvl in "" 1; do
    # A clean apply: the count comes from the private output.
    _private_kubectl_stub "configmap/testcni serverside-applied
Warning: unknown field \"data.${CANARY_VALUE}\"" 0 "Warning: unknown field \"spec.${STDERR_CANARY}\""
    DEBUG="${lvl}" run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
    assert_success
    refute_output --partial "${CANARY_VALUE}"
    refute_output --partial "${STDERR_CANARY}"
    if [[ -n "${lvl}" ]]; then
      assert_line '[debug] kapply: kubectl apply for testcni exited 0 (1 resources)'
    else
      assert_line '✓ testcni · 1 resource'
    fi
    [ "$(grep -c '^apply ' "${KENV}")" -eq 1 ]
    [ "$(grep -c '^apply KUBERC=off$' "${KENV}")" -eq 1 ]
    # A failed apply: the fixed lines, never the kubectl output.
    _private_kubectl_stub "The ConfigMap \"testcni\" is invalid: data.v: Invalid value: \"${CANARY_VALUE}\"" 1 "Error from server: ${STDERR_CANARY}"
    DEBUG="${lvl}" run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
    assert_failure
    refute_output --partial "${CANARY_VALUE}"
    refute_output --partial "${STDERR_CANARY}"
    refute_output --partial "Invalid value"
    assert_output --partial '[error] kapply: kubectl apply failed for testcni (rc=1). lo does not show the kubectl output: it can quote a value of the manifest. To see it, run again with LO_SHOW_SENSITIVE_OUTPUT=1'
    assert_output --partial '[error] bootstrap: testcni apply failed (rc=1)'
    [ "$(grep -c '^apply KUBERC=off$' "${KENV}")" -eq 1 ]
  done
}

# The kubectl of PATH (kubectl_path_stub) is a child process: its log holds
# the KUBERC that lo gave it, with a KUBERC of the user set. The restore.d
# apply and the entry's apply (a real run), the diffs of the entry and of
# restore.d (a dry run), and the read of the field managers of the entry
# before its apply and before its diff read stdin and run with KUBERC=off.
@test "kuberc: a kubectl on PATH runs the restore.d apply, the entry apply and the dry-run diffs with KUBERC=off" {
  write_cluster_spec "testcni"
  local d="${PATH_CLUSTERS}/test.lok8s.dev" log
  mkdir -p "${d}/restore.d" "${d}/secrets/restore.d"
  echo "cipher" > "${d}/restore.d/tls-a.sops.yaml"
  printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: tls\n  namespace: default\n' > "${d}/secrets/restore.d/tls-a.yaml"
  sops() { echo "sops-called" >> "${BATS_TEST_TMPDIR}/sops.log"; return 1; }
  export -f sops
  kubectl_path_stub
  log="${KUBECTL_PATH_LOG}"
  export KUBERC=/user/kuberc
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  assert_output --partial "restore.d — 1 applied, 0 skipped"
  [ "$(grep -c $'^KUBERC=off\t--kubeconfig .* apply --server-side --force-conflicts -f -$' "${log}")" -eq 2 ] || { cat "${log}"; return 1; }
  local bootstrap_dry_run=1
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  [ "$(grep -c $'^KUBERC=off\t--kubeconfig .* diff --server-side --force-conflicts -f -$' "${log}")" -eq 2 ] || { cat "${log}"; return 1; }
  [ "$(grep -c $'^KUBERC=off\t--kubeconfig .* get -f - --ignore-not-found --show-managed-fields -o jsonpath=' "${log}")" -eq 2 ] || { cat "${log}"; return 1; }
  [ "$(kubectl_path_file_calls | grep -c .)" -eq 6 ] || { cat "${log}"; return 1; }
  [ -z "$(kubectl_path_file_calls | grep -v $'^KUBERC=off\t')" ] || { cat "${log}"; return 1; }
  [ ! -f "${BATS_TEST_TMPDIR}/sops.log" ]
}

@test "bootstrap::apply: LO_SHOW_SENSITIVE_OUTPUT=1 shows the kubectl output of a failed entry" {
  write_cluster_spec "testcni"
  _private_kubectl_stub "The ConfigMap \"testcni\" is invalid: data.v: Invalid value: \"${CANARY_VALUE}\"" 1
  LO_SHOW_SENSITIVE_OUTPUT=1 run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_failure
  assert_output --partial "${CANARY_VALUE}"
  assert_output --partial '[warn] kapply: LO_SHOW_SENSITIVE_OUTPUT=1: lo shows the kubectl output for testcni, which can quote a value of the manifest'
}

@test "bootstrap::apply: an immutable conflict in the private output PARKS the entry, and no kubectl text prints" {
  write_cluster_spec "testcni"
  unset LO_SHOW_SENSITIVE_OUTPUT LOK8S_FORCE_RECREATE
  local lvl
  for lvl in "" 1; do
    _private_kubectl_stub "Error from server (Invalid): ConfigMap \"testcni\" is invalid: data.v: Invalid value: \"${CANARY_VALUE}\": field is immutable" 1
    DEBUG="${lvl}" run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
    assert_failure
    assert_output --partial 'will confirm at the end'
    assert_output --partial 'needs recreate'
    refute_output --partial "${CANARY_VALUE}"
    refute_output --partial 'field is immutable'
  done
}

# PRIVATE_REFUSED: the fixed [warn] line of kapply when it refuses the
# private file of the scheduler (kapply_test.bats pins it too).
PRIVATE_REFUSED='[warn] kapply: the private output file is not safe to write (lo did not set it, or it is a link, a file that was there before, a file open to others or a file in a directory that another user can rename). lo does not write the kubectl output to it. If this apply hits an immutable or terminating conflict without --force-recreate, the entry fails and does not wait for the recreate confirmation at the end. LO_SHOW_SENSITIVE_OUTPUT=1 shows the output, and the entry then waits for that confirmation.'

# A TMPDIR that the group of this user can write into, with no sticky bit:
# kapply refuses the private file of the scheduler. The kubectl output then
# reaches no file, so the reap cannot see an immutable conflict: the entry
# fails, and the [warn] line says so. Under LO_SHOW_SENSITIVE_OUTPUT=1 the
# printed buffer holds the output, and the entry parks.
@test "bootstrap::apply: a refused private file names the effect, and an immutable conflict fails the entry with no park" {
  write_cluster_spec "testcni"
  unset LO_SHOW_SENSITIVE_OUTPUT LOK8S_FORCE_RECREATE
  export TMPDIR="${BATS_TEST_TMPDIR}/open"
  mkdir -m 0770 "${TMPDIR}"
  _private_kubectl_stub "Error from server (Invalid): ConfigMap \"testcni\" is invalid: data.v: Invalid value: \"${CANARY_VALUE}\": field is immutable" 1
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_failure
  assert_output --partial "${PRIVATE_REFUSED}"
  assert_line '✗ testcni'
  assert_output --partial '[error] bootstrap: testcni has objects blocked by an immutable/terminating conflict'
  refute_output --partial 'will confirm at the end'
  refute_output --partial 'needs recreate'
  refute_output --partial "${CANARY_VALUE}"
  LO_SHOW_SENSITIVE_OUTPUT=1 run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_failure
  assert_output --partial "${PRIVATE_REFUSED}"
  assert_output --partial 'will confirm at the end'
}

# The same refusal on a clean apply: the [warn] line prints, the entry is
# ok, and nothing parks. The line names the conflict only as a condition,
# so it says nothing false here.
@test "bootstrap::apply: a refused private file on a clean apply prints the warn line, and the entry is ok" {
  write_cluster_spec "testcni"
  unset LO_SHOW_SENSITIVE_OUTPUT LOK8S_FORCE_RECREATE
  export TMPDIR="${BATS_TEST_TMPDIR}/open"
  mkdir -m 0770 "${TMPDIR}"
  _private_kubectl_stub "configmap/testcni serverside-applied" 0
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  assert_output --partial "${PRIVATE_REFUSED}"
  assert_line '✓ testcni'
  refute_output --partial '[error]'
  refute_output --partial 'will confirm at the end'
  refute_output --partial 'needs recreate'
}

@test "bootstrap::apply: a terminating-namespace 403 in the private output reaches the prompt" {
  local p="${BATS_TEST_TMPDIR}/prompt.txt"
  write_cluster_spec "testcni"
  _private_kubectl_stub "Error from server (Forbidden): error when creating \"x\": secrets \"${CANARY_VALUE}\" is forbidden: unable to create new content in namespace app-system because it is being terminated" 1
  bootstrap::_interactive() { return 0; }
  bootstrap::_ask() { printf '%s' "${1}" > "${p}"; return 1; }
  unset LOK8S_FORCE_RECREATE LO_SHOW_SENSITIVE_OUTPUT
  local out="${BATS_TEST_TMPDIR}/ns.out" rc=0
  bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" > "${out}" 2>&1 </dev/null || rc=$?
  [ "${rc}" -ne 0 ]
  grep -q "app-system" "${p}"
  grep -q 'will confirm at the end' "${out}"
  [ "$(cat "${out}" "${p}" | grep -c "${CANARY_VALUE}" || true)" -eq 0 ]
}

# The twin of TestHookDryRunOptInKeepsThePark: LO_SHOW_SENSITIVE_OUTPUT=1
# does not change the verdict of the dry run of the other objects of an
# entry with Helm hooks, or the park decision of the scheduler. One fixed
# input goes through the real classifier (bootstrap::_hooks_dry_other: the
# dry run of the Secret fails) and the real scheduler, with the opt-in on
# and off. The kubectl message goes to the stderr of the run (_BS_LIVE_FD),
# and the scheduler parks an entry on its own output. A terminating object
# and a failed dry run whose message names an immutable field do not park;
# the [error] line of a field that is immutable (no force) parks, as the
# prompt of the line says.
@test "Helm hooks: LO_SHOW_SENSITIVE_OUTPUT=1 does not change the verdict or the park" {
  local head='[error] bootstrap: a: Secret mon/c: ' end='lo deletes no live copy of a Helm hook and does not apply the entry'
  local c opt out rc park got shown line
  write_cluster_spec "a"
  mkdir -p "${PATH_LOK8S}/addons/a"
  unset LOK8S_FORCE_RECREATE
  export DRY_OTHER=$'apiVersion: v1\nkind: Secret\nmetadata:\n  name: c\n  namespace: mon\ntype: kubernetes.io/tls\ndata:\n  tls.crt: eA==\n  tls.key: eA==\n'
  bootstrap::_apply_one() {
    local -a _dry_replace_objs=() _dry_replace_docs=()
    bootstrap::_hooks_dry_other "${1}" "${5}" "${DRY_OTHER}" "${DRY_OTHER}"
  }
  kubectl() {
    [[ " $* " == *" apply --server-side --force-conflicts --dry-run=server -f - " ]] || return 9
    cat >/dev/null
    printf '%s\n' "${DRY_MSG}" >&2
    return 1
  }
  export -f kubectl
  for c in terminating failed immutable; do
    case "${c}" in
      terminating)
        line="${head}the object or its namespace is terminating (the server dry run): wait until it is gone, then run the entry again; ${end}"
        export DRY_MSG='Error from server (Forbidden): unable to create new content in namespace mon because it is being terminated' park=0 ;;
      failed)
        line="${head}the server dry run failed (kubectl apply exited 1), so ${end}"
        export DRY_MSG=$'The Secret "c" is invalid: \n* type: Invalid value: "kubernetes.io/tls": field is immutable\n* data[tls.crt]: Required value' park=0 ;;
      immutable)
        line="${head}a field is immutable (the server dry run), so only a recreate can change the object: run again with --force-recreate, or answer yes at the prompt; ${end}"
        export DRY_MSG='The Secret "c" is invalid: type: Invalid value: "kubernetes.io/tls": field is immutable' park=1 ;;
    esac
    for opt in 0 1; do
      if (( opt )); then export LO_SHOW_SENSITIVE_OUTPUT=1; else unset LO_SHOW_SENSITIVE_OUTPUT; fi
      out="${BATS_TEST_TMPDIR}/park-${c}-${opt}.out" rc=0
      bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" > "${out}" 2>&1 </dev/null || rc=$?
      [[ "${rc}" != 0 ]] || fail "${c} (opt-in ${opt}): the entry did not fail: $(cat "${out}")"
      grep -qF -- "${line}" "${out}" || fail "${c} (opt-in ${opt}): no verdict line: $(cat "${out}")"
      got=0; grep -q 'will confirm at the end' "${out}" && got=1
      [[ "${got}" == "${park}" ]] || fail "${c} (opt-in ${opt}): parked ${got}, not ${park}: $(cat "${out}")"
      shown=0; grep -qF -- "${DRY_MSG%%$'\n'*}" "${out}" && shown=1
      [[ "${shown}" == "${opt}" ]] || fail "${c} (opt-in ${opt}): the message shown ${shown}: $(cat "${out}")"
    done
  done
  unset LO_SHOW_SENSITIVE_OUTPUT DRY_MSG DRY_OTHER
}

@test "bootstrap::apply: a background job's private file sits in the 0700 scheduler dir and is removed at the reap" {
  export LOK8S_BOOTSTRAP_PARALLEL=8
  export SEEN="${BATS_TEST_TMPDIR}/seen"; : > "${SEEN}"
  bootstrap::_apply_one() {
    printf 'configmap/%s-one serverside-applied\n' "${1}" >> "${KAPPLY_PRIVATE_LOG}"
    printf '%s %s\n' "${KAPPLY_PRIVATE_LOG}" "$(stat -c %a "${KAPPLY_PRIVATE_LOG%/*}")" >> "${SEEN}"
    return 0
  }
  local n
  for n in a b; do mkdir -p "${PATH_LOK8S}/addons/${n}"; done
  write_cluster_spec "a" "b"
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  [ "$status" -eq 0 ]
  [[ "$output" == *"a "*"· 1 resource"* ]]
  [[ "$output" == *"b "*"· 1 resource"* ]]
  [[ "$output" != *"serverside-applied"* ]]
  [ "$(wc -l < "${SEEN}")" -eq 2 ]
  local path mode
  while read -r path mode; do
    [[ "${path}" == *.priv ]]
    [ "${mode}" = "700" ]
    [ ! -e "${path}" ]
  done < "${SEEN}"
}

# The private dir of the scheduler holds the kubectl output of the entries.
# A TERM in the middle of a run removes it, and the caller's traps stay
# (chained while the run lasts, put back afterwards).
@test "bootstrap::apply: a TERM removes the scheduler's private dir and keeps the caller's EXIT trap" {
  write_cluster_spec "testcni"
  export SCHED_SEEN="${BATS_TEST_TMPDIR}/sched-dir" SCHED_GO="${BATS_TEST_TMPDIR}/sched-go"
  export CALLER_TRAP="${BATS_TEST_TMPDIR}/caller-trap"
  # kubectl records the private dir of the entry in its apply, then blocks
  # until SCHED_GO exists (at most 10 s). Every other call returns 0.
  kubectl() {
    [[ " $* " != *" -f - "* ]] || cat >/dev/null
    [[ " $* " == *" apply "* && -n "${KAPPLY_PRIVATE_DIR-}" ]] || return 0
    printf '%s\n' "${KAPPLY_PRIVATE_DIR}" > "${SCHED_SEEN}"
    local i
    for (( i = 0; i < 100; i++ )); do
      [[ ! -e "${SCHED_GO}" ]] || break
      sleep 0.1
    done
    return 0
  }
  export -f kubectl
  export _PROJECT_ROOT
  local script="${BATS_TEST_TMPDIR}/sched-term.sh"
  cat > "${script}" <<'SH'
source "${_PROJECT_ROOT}/.lok8s/utils/verbose.sh"
source "${_PROJECT_ROOT}/.lok8s/utils/domain.sh"
source "${_PROJECT_ROOT}/.lok8s/utils/template.sh"
source "${_PROJECT_ROOT}/.lok8s/libs/addons"
source "${_PROJECT_ROOT}/.lok8s/libs/build"
source "${_PROJECT_ROOT}/.lok8s/utils/kapply.sh"
source "${_PROJECT_ROOT}/.lok8s/utils/keysonly.sh"
source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap"
trap 'echo ran > "${CALLER_TRAP}"' EXIT
bootstrap::apply test.lok8s.dev "$1" "$2"
SH
  local log="${BATS_TEST_TMPDIR}/sched-term.log"
  ( exec bash "${script}" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null >"${log}" 2>&1 ) &
  local pid=$! rc=0 i dir
  for (( i = 0; i < 100; i++ )); do
    [[ ! -s "${SCHED_SEEN}" ]] || break
    sleep 0.1
  done
  dir="$(cat "${SCHED_SEEN}" 2>/dev/null || true)"
  [[ -n "${dir}" && -d "${dir}" ]] || { : > "${SCHED_GO}"; echo "no private dir seen"; cat "${log}"; return 1; }
  kill -TERM "${pid}"
  wait "${pid}" || rc=$?
  : > "${SCHED_GO}"   # release the entry, which outlives its scheduler
  [ "${rc}" -eq 143 ] || { echo "rc ${rc}"; return 1; }
  [ ! -e "${dir}" ] || { ls -la "${dir}"; return 1; }
  [ "$(cat "${CALLER_TRAP}")" = ran ]

  # The main-shell path: chained while the run lasts, put back afterwards.
  bash -c '
    source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap" 2>/dev/null
    trap "echo caller" EXIT
    trap "echo term" TERM
    bootstrap::_sched_trap /nonexistent/x
    trap -p EXIT TERM
    bootstrap::_sched_untrap
    trap -p EXIT TERM' > "${BATS_TEST_TMPDIR}/traps" 2>&1 || true
  run cat "${BATS_TEST_TMPDIR}/traps"
  assert_line --index 0 "trap -- 'bootstrap::_keep_status bootstrap::_sched_rm && :; echo caller' EXIT"
  assert_line --index 1 "trap -- 'bootstrap::_sched_signal TERM' SIGTERM"
  assert_line --index 2 "trap -- 'echo caller' EXIT"
  assert_line --index 3 "trap -- 'echo term' SIGTERM"
  assert_line --index 4 "caller"
}

# The EXIT trap of the scheduler runs the earlier EXIT trap with the exit
# status of the shell, also under set -e. A subshell chains the traps that
# it set itself and gets them back afterwards. A trap of its parent never
# chains: it does not run in the subshell.
@test "bootstrap::_sched_trap: the earlier EXIT trap reads the exit status, and a subshell chains its own traps only" {
  export _PROJECT_ROOT
  local d="${BATS_TEST_TMPDIR}/sched-rc" out="${BATS_TEST_TMPDIR}/sched-rc.out" rc=0
  mkdir -p "${d}"
  bash -c '
    import() { :; }
    source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap" 2>/dev/null
    trap "exit \$?" EXIT
    bootstrap::_sched_trap "$1"
    exit 7' _ "${d}" || rc=$?
  [ "${rc}" -eq 7 ] || { echo "rc ${rc}"; return 1; }
  [ ! -e "${d}" ]

  mkdir -p "${d}"; rc=0
  bash -c '
    import() { :; }
    source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap" 2>/dev/null
    set -e
    trap "echo caller-rc=\$?" EXIT
    bootstrap::_sched_trap "$1"
    exit 7' _ "${d}" > "${out}" 2>&1 || rc=$?
  [ "${rc}" -eq 7 ] || { echo "rc ${rc}"; cat "${out}"; return 1; }
  [ "$(cat "${out}")" = "caller-rc=7" ] || { cat "${out}"; return 1; }
  [ ! -e "${d}" ]

  bash -c '
    import() { :; }
    source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap" 2>/dev/null
    trap "echo parent" EXIT
    ( trap "echo sub-own" EXIT
      trap "echo sub-term" TERM
      bootstrap::_sched_trap /nonexistent/x
      trap -p EXIT
      bootstrap::_sched_untrap
      trap -p EXIT TERM
      bootstrap::_sched_trap /nonexistent/x
      exit 0 )
    ( bootstrap::_sched_trap /nonexistent/x
      trap -p EXIT
      exit 0 )
    trap - EXIT' > "${out}" 2>&1 || true
  run cat "${out}"
  assert_line --index 0 "trap -- 'bootstrap::_keep_status bootstrap::_sched_rm && :; echo sub-own' EXIT"
  assert_line --index 1 "trap -- 'echo sub-own' EXIT"
  assert_line --index 2 "trap -- 'echo sub-term' SIGTERM"
  assert_line --index 3 "sub-own"
  assert_line --index 4 "trap -- 'bootstrap::_keep_status bootstrap::_sched_rm && :' EXIT"
  [ "${#lines[@]}" -eq 5 ]
  refute_line "parent"
}

# ── hosted platform-owned skip (cilium/ccm never bootstrap onto hosted) ──────

@test "hosted: _apply_one skips cilium unconditionally when LOK8S_BOOTSTRAP_HOSTED=true" {
  source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap"
  export LOK8S_BOOTSTRAP_HOSTED=true
  run bootstrap::_apply_one "cilium" "/nonexistent/addons/cilium" "kubeone" "hetzner" "/kc" "" "" ""
  assert_success
  assert_output --partial "platform-owned on a hosted cluster"
}

@test "hosted: _apply_one skips ccm unconditionally when LOK8S_BOOTSTRAP_HOSTED=true" {
  source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap"
  export LOK8S_BOOTSTRAP_HOSTED=true
  run bootstrap::_apply_one "ccm" "/nonexistent/addons/ccm" "capi" "hetzner" "/kc" "" "" ""
  assert_success
  assert_output --partial "platform-owned on a hosted cluster"
}

@test "hosted: a NAME-renamed cilium entry still skips (anchored on the addon dir)" {
  source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap"
  export LOK8S_BOOTSTRAP_HOSTED=true
  run bootstrap::_apply_one "my-cni" "/nonexistent/addons/cilium" "kubeone" "hetzner" "/kc" "" "" ""
  assert_success
  assert_output --partial "platform-owned on a hosted cluster"
}

@test "self-hosted: LOK8S_BOOTSTRAP_HOSTED=false does not trigger the hosted skip" {
  source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap"
  export LOK8S_BOOTSTRAP_HOSTED=false
  # Non-kubeone kind so the driver skip does not fire either; prove the call
  # REACHES the render step (the guard did not swallow it) by stubbing the
  # render to fail loudly.
  addons::render() { echo "RENDER_CALLED" >&2; return 1; }
  run bootstrap::_apply_one "cilium" "/nonexistent/addons/cilium" "capi" "hetzner" "/kc" "" "" ""
  assert_failure
  assert_output --partial "RENDER_CALLED"
  refute_output --partial "platform-owned"
}

# ── hosted gates in bootstrap::apply (reachability vs no-workers) ────────────

_hosted_apply_harness() {
  source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap"
  export PATH_CLUSTERS="${BATS_TEST_TMPDIR}/clusters"
  mkdir -p "${PATH_CLUSTERS}/h.test"
  cat > "${PATH_CLUSTERS}/h.test/cluster.lok8s.yaml" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: h }
spec:
  kubehz: { hosting: hosted }
  bootstrap: [cert-manager]
YAML
  echo "kc" > "${BATS_TEST_TMPDIR}/kc.yaml"
}

@test "hosted apply: unreachable cluster warns about the OIDC kubeconfig and skips (rc 0)" {
  _hosted_apply_harness
  kubectl() { echo "error: You must be logged in" >&2; return 1; }
  run bootstrap::apply "h.test" "${PATH_CLUSTERS}/h.test/cluster.lok8s.yaml" "${BATS_TEST_TMPDIR}/kc.yaml"
  assert_success
  assert_output --partial "cannot reach the cluster"
  assert_output --partial "kubelogin"
  refute_output --partial "no Ready workers"
}

#  A hosted cluster a dry run cannot reach (or that has no Ready workers
# yet) is an INCONCLUSIVE assessment, never "nothing would change" — that
# must exit 2, not the clean 0 a real run gets for the identical miss.
@test "hosted apply --dry-run: unreachable cluster is exit 2, not 0" {
  _hosted_apply_harness
  kubectl() { echo "error: You must be logged in" >&2; return 1; }
  local bootstrap_dry_run=1 rc=0
  run bootstrap::apply "h.test" "${PATH_CLUSTERS}/h.test/cluster.lok8s.yaml" "${BATS_TEST_TMPDIR}/kc.yaml"
  assert_failure 2
  assert_output --partial "assessment not done"
}

@test "hosted apply --dry-run: zero Ready workers is exit 2, not 0" {
  _hosted_apply_harness
  kubectl() { printf 'cp1 NotReady control-plane 1d v1.33\n'; }
  local bootstrap_dry_run=1
  run bootstrap::apply "h.test" "${PATH_CLUSTERS}/h.test/cluster.lok8s.yaml" "${BATS_TEST_TMPDIR}/kc.yaml"
  assert_failure 2
}

@test "hosted apply: zero Ready workers skips with the workers notice (rc 0)" {
  _hosted_apply_harness
  kubectl() { printf 'cp1 NotReady control-plane 1d v1.33\n'; }
  run bootstrap::apply "h.test" "${PATH_CLUSTERS}/h.test/cluster.lok8s.yaml" "${BATS_TEST_TMPDIR}/kc.yaml"
  assert_success
  assert_output --partial "no Ready workers yet"
  refute_output --partial "kubelogin"
}

@test "hosted apply: Ready,SchedulingDisabled COUNTS as a worker (prefix match)" {
  _hosted_apply_harness
  kubectl() { printf 'w1 Ready,SchedulingDisabled worker 1d v1.33\n'; }
  # The gate now runs AFTER the entries-resolve (real spec: 1 entry), so it
  # must PRINT the pass-through line; stop the run right after it by failing
  # the entry parse — the assertion pair (worker line printed + rc!=0 from
  # the stub) proves the gate passed and only the stub aborted.
  bootstrap::_parse_entry() { return 1; }
  run bootstrap::apply "h.test" "${PATH_CLUSTERS}/h.test/cluster.lok8s.yaml" "${BATS_TEST_TMPDIR}/kc.yaml"
  assert_failure
  assert_output --partial "1 Ready worker(s)"
  refute_output --partial "no Ready workers"
}

@test "hosted apply: Ready CONTROL-PLANE nodes do not count as workers" {
  _hosted_apply_harness
  kubectl() { printf 'cp1 Ready control-plane 1d v1.33\ncp2 Ready master 1d v1.33\n'; }
  run bootstrap::apply "h.test" "${PATH_CLUSTERS}/h.test/cluster.lok8s.yaml" "${BATS_TEST_TMPDIR}/kc.yaml"
  assert_success
  assert_output --partial "no Ready workers yet"
}

@test "hosted apply: an EMPTY bootstrap never probes the cluster" {
  _hosted_apply_harness
  # Overwrite the spec with no bootstrap entries; a kubectl call would fail loudly.
  cat > "${PATH_CLUSTERS}/h.test/cluster.lok8s.yaml" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: h }
spec:
  kubehz: { hosting: hosted }
YAML
  kubectl() { echo "PROBE_MUST_NOT_RUN" >&2; return 1; }
  run bootstrap::apply "h.test" "${PATH_CLUSTERS}/h.test/cluster.lok8s.yaml" "${BATS_TEST_TMPDIR}/kc.yaml"
  assert_success
  refute_output --partial "PROBE_MUST_NOT_RUN"
}

# --- KubeOne cilium/ccm reconcile gate: path-based, NOT "does the DaemonSet exist" --
# A full provision (LOK8S_BOOTSTRAP_ONLY=0, set by provision::dispatch) defers
# cilium/ccm to the driver — `kubeone apply` just applied them, so re-applying here
# would race for SSA field ownership. `lo provision --bootstrap` AND standalone
# `lo bootstrap` (both =1) are the sole applier and MUST reconcile from spec.

# Stub an addon named $1 + a kind=KubeOne spec that explicitly lists it, so
# _apply_one resolves the entry and reaches the gate.
_setup_kubeone_addon() {
  local name="${1}" dir="${PATH_LOK8S}/addons/${1}"
  mkdir -p "${dir}"
  cat > "${dir}/chart.yaml" <<YAML
apiVersion: khelm.mgoltzsche.github.com/v2
kind: ChartRenderer
metadata:
  name: ${name}
valueFiles:
  - values.yaml
YAML
  echo "marker: ${name}" > "${dir}/values.yaml"
  cat > "${CLUSTER_YAML}" <<YAML
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata:
  name: e2e-test
spec:
  provider:
    name: hetzner
  bootstrap:
    - ${name}
YAML
}

@test "bootstrap: KubeOne defers cilium to the driver on a full provision (=0)" {
  _setup_kubeone_addon cilium
  export LOK8S_BOOTSTRAP_ONLY=0   # provision::dispatch sets this on a full provision

  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success
  assert_output --partial "applied by the KubeOne driver on a full provision"
  # Skip fires BEFORE render → kustomize never ran → no merged values produced.
  [ ! -f "${BATS_TEST_TMPDIR}/last_merged.yaml" ]
}

@test "bootstrap: KubeOne defers ccm to the driver on a full provision (=0)" {
  _setup_kubeone_addon ccm
  export LOK8S_BOOTSTRAP_ONLY=0

  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success
  assert_output --partial "applied by the KubeOne driver on a full provision"
  [ ! -f "${BATS_TEST_TMPDIR}/last_merged.yaml" ]
}

@test "bootstrap: KubeOne reconciles cilium on --bootstrap (LOK8S_BOOTSTRAP_ONLY=1)" {
  _setup_kubeone_addon cilium
  export LOK8S_BOOTSTRAP_ONLY=1

  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success
  refute_output --partial "applied by the KubeOne driver on a full provision"
  # No skip → the render path runs → merged values file is produced (cilium/ccm now
  # reconcile through the same background path as every other addon → normal ✓ · N).
  [ -f "${BATS_TEST_TMPDIR}/last_merged.yaml" ]
}

@test "bootstrap: unset gate defaults to defer (safe fallback, never a spurious re-apply)" {
  _setup_kubeone_addon cilium
  unset LOK8S_BOOTSTRAP_ONLY   # no dispatch set it → bootstrap::apply defaults to 0

  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success
  assert_output --partial "applied by the KubeOne driver on a full provision"
  [ ! -f "${BATS_TEST_TMPDIR}/last_merged.yaml" ]
}

@test "bootstrap: standalone lo bootstrap (dispatch) runs in reconcile mode (=1) on KubeOne" {
  # Regression guard: the gate flag must be set on the bootstrap::dispatch path
  # too, not only provision::dispatch — else `lo bootstrap` silently skips cilium.
  local dom="kotest"
  # The addon folder: the preflight plans the entries before the driver step.
  mkdir -p "${PATH_CLUSTERS}/${dom}" "${PATH_LOK8S}/drivers/kubeone" "${PATH_LOK8S}/addons/cilium"
  : > "${PATH_LOK8S}/drivers/kubeone/main"   # sourceable no-op driver
  cat > "${PATH_CLUSTERS}/${dom}/cluster.lok8s.yaml" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata:
  name: kotest
spec:
  provider:
    name: hetzner
  bootstrap:
    - cilium
YAML
  # Capture the gate value dispatch hands to apply (stub replaces the real apply).
  bootstrap::apply() { echo "GATE=${LOK8S_BOOTSTRAP_ONLY:-unset}"; }
  unset LOK8S_BOOTSTRAP_ONLY

  run bootstrap::dispatch "${dom}"
  assert_success
  assert_output --partial "GATE=1"
}

# --- --dry-run / --render-dir / --no-diff / --only -----------------------------
# The run modes reach bootstrap::apply through dynamic scoping
# (bootstrap_dry_run, bootstrap_render_dir, bootstrap_no_diff,
# bootstrap_select — set by main::bootstrap / main::provision). A dry run
# renders every entry like the real run and applies NOTHING: the kubectl stub
# logs every argv (KLOG) and answers `diff` from a script; `apply` must never
# appear in the log. The Go twin is internal/bootstrap/dryrun_test.go and the
# piped lines are diffed across both by hack/parity-orchestrate.sh.

# The two-object `kubectl diff` fixture (GNU diff -u -N over LIVE/MERGED):
# one object modified, two the live side lacks (asymmetric on purpose: a
# swapped changed/new count must be visible).
_dry_canned_diff() {
  cat <<'DIFF'
diff -u -N /tmp/LIVE-1/v1.ConfigMap.default.testcni /tmp/MERGED-1/v1.ConfigMap.default.testcni
--- /tmp/LIVE-1/v1.ConfigMap.default.testcni	2026-10-12 10:00:00.000000000 +0000
+++ /tmp/MERGED-1/v1.ConfigMap.default.testcni	2026-10-12 10:00:00.000000000 +0000
@@ -3,3 +3,4 @@
 kind: ConfigMap
 metadata:
   name: testcni
+  foo: bar
diff -u -N /tmp/LIVE-1/v1.ConfigMap.default.extra /tmp/MERGED-1/v1.ConfigMap.default.extra
--- /tmp/LIVE-1/v1.ConfigMap.default.extra	1970-01-01 00:00:00.000000000 +0000
+++ /tmp/MERGED-1/v1.ConfigMap.default.extra	2026-10-12 10:00:00.000000000 +0000
@@ -0,0 +1,4 @@
+apiVersion: v1
+kind: ConfigMap
+metadata:
+  name: extra
diff -u -N /tmp/LIVE-1/v1.ConfigMap.default.other /tmp/MERGED-1/v1.ConfigMap.default.other
--- /tmp/LIVE-1/v1.ConfigMap.default.other	1970-01-01 00:00:00.000000000 +0000
+++ /tmp/MERGED-1/v1.ConfigMap.default.other	2026-10-12 10:00:00.000000000 +0000
@@ -0,0 +1,4 @@
+apiVersion: v1
+kind: ConfigMap
+metadata:
+  name: other
DIFF
}

# _dry_kubectl_stub <rc>... — a kubectl that logs its argv to KLOG and answers
# the N-th `diff` with the N-th rc (1 → the canned diff on stdout, >1 → an
# error on stderr). A dry run may ONLY ever diff — any other verb (apply,
# replace, patch, …) is a hard test failure, not a silent no-op: a stub that
# accepts everything can't catch a dry run that actually writes.
_dry_kubectl_stub() {
  export KLOG="${BATS_TEST_TMPDIR}/kubectl.log"; : > "${KLOG}"
  export DRY_RCS="$*" DRY_CALLS="${BATS_TEST_TMPDIR}/diff.calls"; : > "${DRY_CALLS}"
  kubectl() {
    echo "kubectl $*" >> "${KLOG}"
    # Drain the manifest — only a `-f -` call has one: a stub that reads
    # stdin unconditionally hangs on a terminal (or an open pipe).
    [[ " $* " != *" -f - "* ]] || cat >/dev/null
    # The read of the field managers finds no live object.
    [[ " $* " != *" get -f - "*" --show-managed-fields "* ]] || return 0
    if [[ " $* " != *" diff "* ]]; then
      echo "parity stub: kubectl $* must not be reached by a dry run" >&2
      return 9
    fi
    echo x >> "${DRY_CALLS}"
    local n rc=0; n="$(wc -l < "${DRY_CALLS}")"
    set -- ${DRY_RCS}
    (( n <= $# )) && rc="${!n}"
    case "${rc}" in
      0) return 0 ;;
      1) _dry_canned_diff; return 1 ;;
      *) echo "error: the server could not be reached" >&2; return "${rc}" ;;
    esac
  }
  export -f kubectl _dry_canned_diff
}

@test "bootstrap::apply --dry-run diffs every entry server-side and applies nothing" {
  mkdir -p "${PATH_LOK8S}/addons/second"
  write_cluster_spec "testcni" "second: {dependsOn: [testcni]}"
  _dry_kubectl_stub 0 1
  local bootstrap_dry_run=1 rc=0
  local out="${BATS_TEST_TMPDIR}/dry.out" err="${BATS_TEST_TMPDIR}/dry.err"
  bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" > "${out}" 2> "${err}" || rc=$?
  [ "${rc}" -eq 1 ]   # something would change
  run cat "${out}"
  assert_line --index 0 "bootstrap dry-run: testcni: unchanged"
  assert_line --index 1 "bootstrap dry-run: second: differs changed=1 new=2"
  assert_line --index 2 "bootstrap dry-run: entries=2 unchanged=1 differs=1 rendered=0 skipped=0 inconclusive=0 errors=0 nondeterministic=0"
  [ "${#lines[@]}" -eq 3 ]
  # Nothing applied, nothing healed: only the two read-only diffs.
  ! grep -qE ' (apply|replace|patch|delete) ' "${KLOG}"
  [ "$(grep -c -- "kubectl --kubeconfig ${KUBECONFIG_FILE} diff --server-side --force-conflicts -f -" "${KLOG}")" -eq 2 ]
}

@test "bootstrap::apply --dry-run --render-dir writes NN-<entry>.yaml and .diff" {
  mkdir -p "${PATH_LOK8S}/addons/second"
  write_cluster_spec "testcni" "second"
  _dry_kubectl_stub 0 1
  local bootstrap_dry_run=1 bootstrap_render_dir="${BATS_TEST_TMPDIR}/out/nested" rc=0
  local err="${BATS_TEST_TMPDIR}/dry.err"
  bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" > /dev/null 2> "${err}" || rc=$?
  [ "${rc}" -eq 1 ]
  run ls "${bootstrap_render_dir}"
  assert_output "01-testcni.diff
01-testcni.yaml
02-second.diff
02-second.yaml"
  grep -q 'kind: ConfigMap' "${bootstrap_render_dir}/01-testcni.yaml"
  [ "$(tail -c 1 "${bootstrap_render_dir}/01-testcni.yaml" | od -An -c | tr -d ' ')" = '\n' ]
  [ ! -s "${bootstrap_render_dir}/01-testcni.diff" ]          # unchanged → empty
  diff <(_dry_canned_diff) "${bootstrap_render_dir}/02-second.diff"
  grep -q "bootstrap dry-run: files under ${bootstrap_render_dir}" "${err}"
}

@test "bootstrap::apply --dry-run exit codes: 0 unchanged, 1 differs, 2 error" {
  write_cluster_spec "testcni"
  local bootstrap_dry_run=1 want rc
  for want in 0 1 2; do
    _dry_kubectl_stub "${want}"
    rc=0
    bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" \
      > "${BATS_TEST_TMPDIR}/rc${want}.out" 2> "${BATS_TEST_TMPDIR}/rc${want}.err" || rc=$?
    [ "${rc}" -eq "${want}" ]
  done
  grep -q 'testcni: unchanged$' "${BATS_TEST_TMPDIR}/rc0.out"
  grep -q 'testcni: differs changed=1 new=2$' "${BATS_TEST_TMPDIR}/rc1.out"
  grep -q 'testcni: error$' "${BATS_TEST_TMPDIR}/rc2.out"
  grep -qF 'bootstrap: kubectl diff failed for testcni (rc=2). ' "${BATS_TEST_TMPDIR}/rc2.err"
  # lo never prints the kubectl stderr of a diff.
  run grep -c 'the server could not be reached' "${BATS_TEST_TMPDIR}/rc2.err"
  assert_output 0
}

# _dry_text_stub <out> <err> <rc>... — a kubectl that answers the N-th `diff`
# with the N-th rc (0 past the end) and prints <out> on stdout and <err> on
# stderr at every exit code (each with one trailing newline, when not
# empty). Any other verb is a test failure. The kubectl of these tests is a
# function, so `command -v kubectl` names it "kubectl".
_dry_text_stub() {
  export KLOG="${BATS_TEST_TMPDIR}/kubectl.log"; : > "${KLOG}"
  export DRY_OUT="${1}" DRY_ERR="${2}"; shift 2
  export DRY_RCS="$*" DRY_CALLS="${BATS_TEST_TMPDIR}/diff.calls"; : > "${DRY_CALLS}"; : > "${DRY_CALLS}.env"
  kubectl() {
    echo "kubectl $*" >> "${KLOG}"
    [[ " $* " != *" -f - "* ]] || cat >/dev/null
    # The read of the field managers finds no live object.
    [[ " $* " != *" get -f - "*" --show-managed-fields "* ]] || return 0
    if [[ " $* " != *" diff "* ]]; then
      echo "parity stub: kubectl $* must not be reached by a dry run" >&2
      return 9
    fi
    echo x >> "${DRY_CALLS}"
    # The KUBERC each diff ran with (the kubectl user defaults are off).
    echo "diff KUBERC=${KUBERC-<unset>}" >> "${DRY_CALLS}.env"
    local n rc=0; n="$(wc -l < "${DRY_CALLS}")"
    set -- ${DRY_RCS}
    (( n <= $# )) && rc="${!n}"
    [[ -z "${DRY_OUT}" ]] || printf '%s\n' "${DRY_OUT}"
    [[ -z "${DRY_ERR}" ]] || printf '%s\n' "${DRY_ERR}" >&2
    return "${rc}"
  }
  export -f kubectl
}

# The kubectl output of the next tests is synthetic. Its stderr has the
# shapes of a field error and of a typed-patch error of a server-side diff,
# which quote a value of the manifest; its stdout is diff text. The two
# streams carry different canaries, obvious fakes, so a test can tell which
# stream leaked: canary-value-0000 on stderr, diff-text-canary-1111 on
# stdout.
_dry_value_text() {
  printf '%s\n%s' \
    'The Secret "tls" is invalid: data[tls.crt]: Invalid value: "canary-value-0000": a value in the manifest' \
    'Error from server: failed to create typed patch object (/v1, Kind=Secret) default/tls: .stringData.tls.crt: expected string, got &value.valueUnstructured{Value:canary-value-0000}'
}
# The stdout of a failed diff.
_dry_partial_text() { printf 'partial diff text: diff-text-canary-1111'; }
# The canned diff with the stdout canary in its last hunk (the counts stay
# changed=1 new=2).
_dry_diff_with_canary() { _dry_canned_diff; printf '+  note: diff-text-canary-1111'; }

# _dry_assert_diff_file <file> <out> — the .diff file holds the stdout of the
# diff (<out> with one trailing newline, or nothing) and not its stderr.
_dry_assert_diff_file() {
  if [[ -n "${2}" ]]; then diff <(printf '%s\n' "${2}") "${1}"; else [ -f "${1}" ] && [ ! -s "${1}" ]; fi
  ! grep -q canary-value-0000 "${1}" || { echo "${1} holds the stderr of the diff" >&2; return 1; }
}

# The line of a failed diff, byte for byte, for paths that hold a space,
# `$(...)`, a `;` and a single quote: each argument that lo puts into the
# command is in single quotes (bootstrap::_sh_quote has the rule). The Go
# twin TestDiffFailedTextGolden holds the same three lines. The shell reads
# the command back as eight words with the paths unchanged, and runs
# nothing.
@test "bootstrap::_diff_failed_text prints the bytes of the Go twin" {
  local -r odd="/p/a b \$(touch x); c'd"
  local want
  want="$(cat <<'TEXT'
bootstrap: kubectl diff failed for testcni (rc=2). lo does not show the kubectl message: it can quote a value of the manifest. To see it, run: '/p/a b $(touch x); c'\''d/.bin/kubectl' --kubeconfig '/p/a b $(touch x); c'\''d/kc.yaml' diff --server-side --force-conflicts -f '/p/a b $(touch x); c'\''d/out/01-testcni.yaml'
TEXT
)"
  run bootstrap::_diff_failed_text testcni 2 "${odd}/.bin/kubectl" "${odd}/kc.yaml" "${odd}/out" 01-testcni ""
  assert_success
  assert_output "${want}"
  cd "${BATS_TEST_TMPDIR}"
  eval "set -- ${output#*To see it, run: }"
  [ "$#" -eq 8 ]
  [ "${1}" = "${odd}/.bin/kubectl" ]
  [ "${3}" = "${odd}/kc.yaml" ]
  [ "${8}" = "${odd}/out/01-testcni.yaml" ]
  [ ! -e x ]

  want="$(cat <<'TEXT'
bootstrap: kubectl diff failed for testcni (rc=2). lo does not show the kubectl message: it can quote a value of the manifest. To see it, do the dry run again with --render-dir <dir> (<dir> is a directory that you choose), then run: '/p/a b $(touch x); c'\''d/.bin/kubectl' --kubeconfig '/p/a b $(touch x); c'\''d/kc.yaml' diff --server-side --force-conflicts -f '<dir>/01-testcni.yaml'
TEXT
)"
  run bootstrap::_diff_failed_text testcni 2 "${odd}/.bin/kubectl" "${odd}/kc.yaml" "" 01-testcni ""
  assert_success
  assert_output "${want}"

  want="$(cat <<'TEXT'
bootstrap: kubectl diff failed for testcni (rc=2). lo does not show the kubectl message: it can quote a value of the manifest. To see it, run (this diff can show more: the dry run diffed the render without its non-deterministic objects): '/p/a b $(touch x); c'\''d/.bin/kubectl' --kubeconfig '/p/a b $(touch x); c'\''d/kc.yaml' diff --server-side --force-conflicts -f '/p/a b $(touch x); c'\''d/out/01-testcni.yaml'
TEXT
)"
  run bootstrap::_diff_failed_text testcni 2 "${odd}/.bin/kubectl" "${odd}/kc.yaml" "${odd}/out" 01-testcni "its non-deterministic objects"
  assert_success
  assert_output "${want}"

  want="$(cat <<'TEXT'
bootstrap: kubectl diff failed for testcni (rc=2). lo does not show the kubectl message: it can quote a value of the manifest. To see it, run (this diff can show more: the dry run diffed the render without its non-deterministic objects and the objects of a client-side writer): '/p/a b $(touch x); c'\''d/.bin/kubectl' --kubeconfig '/p/a b $(touch x); c'\''d/kc.yaml' diff --server-side --force-conflicts -f '/p/a b $(touch x); c'\''d/out/01-testcni.yaml'
TEXT
)"
  run bootstrap::_diff_failed_text testcni 2 "${odd}/.bin/kubectl" "${odd}/kc.yaml" "${odd}/out" 01-testcni "its non-deterministic objects and the objects of a client-side writer"
  assert_success
  assert_output "${want}"
}

# A failed server-side diff (rc 2) prints fixed text that names the entry,
# also at debug, and never the kubectl message: it can quote a value of the
# manifest. The line names the kubectl that ran and the rendered file to
# diff by hand: under --render-dir, or the file a dry run with --render-dir
# writes. The .diff file holds the stdout of the diff and never its stderr.
# The Go twin is TestDryRunFailedDiffPrintsNoKubectlText.
@test "bootstrap::apply --dry-run: a failed diff prints no kubectl text, also at debug" {
  write_cluster_spec "testcni"
  local bootstrap_dry_run=1 lvl rd want
  local -r head="[error] bootstrap: kubectl diff failed for testcni (rc=2). lo does not show the kubectl message: it can quote a value of the manifest. To see it, "
  for lvl in "" 1; do
    for rd in "" "${BATS_TEST_TMPDIR}/out-${lvl:-0}"; do
      _dry_text_stub "$(_dry_partial_text)" "$(_dry_value_text)" 2
      local bootstrap_render_dir="${rd}"
      DEBUG="${lvl}" run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
      [ "${status}" -eq 2 ]
      assert_line "bootstrap dry-run: testcni: error"
      if [[ -z "${rd}" ]]; then
        want="${head}do the dry run again with --render-dir <dir> (<dir> is a directory that you choose), then run: 'kubectl' --kubeconfig '${KUBECONFIG_FILE}' diff --server-side --force-conflicts -f '<dir>/01-testcni.yaml'"
      else
        want="${head}run: 'kubectl' --kubeconfig '${KUBECONFIG_FILE}' diff --server-side --force-conflicts -f '${rd}/01-testcni.yaml'"
      fi
      assert_line "${want}"
      if [[ -n "${lvl}" ]]; then assert_output --partial "[debug] "; else refute_output --partial "[debug] "; fi
      # A failed diff prints no diff text, also at debug.
      refute_output --partial "canary-value-0000"
      refute_output --partial "Invalid value"
      refute_output --partial "typed patch"
      refute_output --partial "diff-text-canary-1111"
      if [[ -n "${rd}" ]]; then
        [ -s "${rd}/01-testcni.yaml" ]
        _dry_assert_diff_file "${rd}/01-testcni.diff" "$(_dry_partial_text)"
      fi
    done
  done
}

# The line names the kubectl that runs (the project's .bin is first on
# PATH) and quotes each path: a .bin, a kubeconfig and a render dir under a
# directory with a space, `$(...)`, a `;` and a single quote. The shell
# reads the command back as eight words with the paths unchanged, and runs
# nothing. The Go twins are TestDryRunFailedDiffQuotesThePaths and
# TestDryRunFailedDiffNamesTheKubectlThatRuns.
@test "bootstrap::apply --dry-run: the line of a failed diff names the kubectl that runs and quotes the paths" {
  write_cluster_spec "testcni"
  local -r odd="${BATS_TEST_TMPDIR}/a b \$(touch pwned); c'd"
  local -r qodd="${BATS_TEST_TMPDIR}/a b \$(touch pwned); c'\\''d"
  mkdir -p "${odd}/.bin"
  # A stand-in kubectl in the project's .bin: it logs its argv, drains the
  # manifest, prints both canaries and fails like the diff of a bad
  # manifest (rc 2).
  cat > "${odd}/.bin/kubectl" <<'STANDIN'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${KLOG}"
cat > /dev/null
printf 'partial diff text: diff-text-canary-1111\n'
printf 'Invalid value: "canary-value-0000"\n' >&2
exit 2
STANDIN
  chmod +x "${odd}/.bin/kubectl"
  unset -f kubectl
  export KLOG="${BATS_TEST_TMPDIR}/kubectl.log"; : > "${KLOG}"
  local -r kc="${odd}/kc.yaml"
  : > "${kc}"
  local bootstrap_dry_run=1 bootstrap_render_dir="${odd}/out"
  cd "${BATS_TEST_TMPDIR}"
  PATH="${odd}/.bin:${PATH}" run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${kc}" </dev/null
  [ "${status}" -eq 2 ]
  grep -qxF -- "--kubeconfig ${kc} diff --server-side --force-conflicts -f -" "${KLOG}"
  assert_line "bootstrap dry-run: testcni: error"
  assert_line "[error] bootstrap: kubectl diff failed for testcni (rc=2). lo does not show the kubectl message: it can quote a value of the manifest. To see it, run: '${qodd}/.bin/kubectl' --kubeconfig '${qodd}/kc.yaml' diff --server-side --force-conflicts -f '${qodd}/out/01-testcni.yaml'"
  refute_output --partial "canary-value-0000"
  refute_output --partial "diff-text-canary-1111"
  _dry_assert_diff_file "${odd}/out/01-testcni.diff" "$(_dry_partial_text)"
  local cmd
  cmd="$(printf '%s\n' "${output}" | grep -F 'To see it, run: ')"
  eval "set -- ${cmd#*To see it, run: }"
  [ "$#" -eq 8 ]
  [ "${1}" = "${odd}/.bin/kubectl" ]
  [ "${3}" = "${kc}" ]
  [ "${8}" = "${odd}/out/01-testcni.yaml" ]
  [ -s "${8}" ]
  [ ! -e pwned ]
}

# With --ignore-nondeterministic, the dry run diffed the render without its
# non-deterministic objects, but the file under --render-dir holds the full
# render: the line says that the diff by hand can show more. Without the
# option, the line does not say it. The Go twin is
# TestDryRunFailedDiffUnderIgnoreNondeterministic.
@test "bootstrap::apply --dry-run: a failed diff under --ignore-nondeterministic says the diff by hand can show more" {
  write_cluster_spec "testcni"
  export RENDERS="${BATS_TEST_TMPDIR}/renders"
  kustomize() {
    echo x >> "${RENDERS}"
    printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: stable\n  namespace: kube-system\n---\napiVersion: v1\nkind: Secret\nmetadata:\n  name: cilium-ca\n  namespace: kube-system\ndata:\n  ca.crt: Q0Et%d\n' "$(wc -l < "${RENDERS}")"
  }
  export -f kustomize
  local dir="${BATS_TEST_TMPDIR}/out" bootstrap_dry_run=1 nd
  local bootstrap_render_dir="${dir}"
  local -r head="[error] bootstrap: kubectl diff failed for testcni (rc=2). lo does not show the kubectl message: it can quote a value of the manifest. To see it, "
  local -r tail=": 'kubectl' --kubeconfig '${KUBECONFIG_FILE}' diff --server-side --force-conflicts -f '${dir}/01-testcni.yaml'"
  for nd in 0 1; do
    : > "${RENDERS}"
    _dry_text_stub "" "$(_dry_value_text)" 2
    local bootstrap_ignore_nondet="${nd}"
    run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
    [ "${status}" -eq 2 ]
    [ "$(wc -l < "${RENDERS}")" -eq 2 ]
    if (( nd )); then
      assert_line "${head}run (this diff can show more: the dry run diffed the render without its non-deterministic objects)${tail}"
    else
      assert_line "${head}run${tail}"
      refute_output --partial "can show more"
    fi
    grep -q cilium-ca "${dir}/01-testcni.yaml"
  done
}

# _dry_debug_lines <label> <diff-path> — what a dry run prints at debug for
# the canned diff of <label>: one line for each object of the manifest that
# differs (the render holds testcni only: extra and other are in the diff,
# not in the manifest), then the line that names the .diff file at
# <diff-path> ("" without --render-dir). The Go twin is wantDebugDiffLines.
_dry_debug_lines() {
  # The testcni ConfigMap sets no namespace: the line has none (the
  # namespace of the diff header comes from the diff text).
  printf '[debug] bootstrap dry-run: %s: differs: v1 ConfigMap %s\n' "${1}" testcni
  if [[ -z "${2}" ]]; then
    printf '[debug] bootstrap dry-run: %s: lo does not print the diff text: it can quote a value of the manifest. To keep it in a file, do the dry run again with --render-dir <dir> (LO_SHOW_SENSITIVE_OUTPUT=1 prints it)\n' "${1}"
  else
    printf '[debug] bootstrap dry-run: %s: the diff text is in %s. lo does not print it: it can quote a value of the manifest (LO_SHOW_SENSITIVE_OUTPUT=1 prints it)\n' "${1}" "${2}"
  fi
}

# A diff with differences (rc 1) still reports as before, also when kubectl
# prints a message on stderr: "differs" with the counts, rc 1. The diff text
# is not printed, also at debug (it can quote a value of the manifest):
# debug prints one line for each object that differs and the path of the
# .diff file. The kubectl stderr is not printed, the .diff file holds the
# diff text only (0600, in the 0700 render dir), and kubectl runs with the
# user defaults off (KUBERC=off). The Go twins are
# TestDryRunDiffersWithKubectlTextStillDiffers and
# TestDryRunDiffFileIsPrivate.
@test "bootstrap::apply --dry-run: a diff with differences and a kubectl message still differs (rc 1)" {
  write_cluster_spec "testcni"
  unset LO_SHOW_SENSITIVE_OUTPUT
  local bootstrap_dry_run=1 lvl rd line
  for lvl in "" 1; do
    rd="${BATS_TEST_TMPDIR}/out-${lvl:-0}"
    _dry_text_stub "$(_dry_diff_with_canary)" "$(_dry_value_text)" 1
    local bootstrap_render_dir="${rd}"
    DEBUG="${lvl}" run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
    [ "${status}" -eq 1 ]
    assert_line "bootstrap dry-run: testcni: differs changed=1 new=2"
    assert_line "bootstrap dry-run: entries=1 unchanged=0 differs=1 rendered=0 skipped=0 inconclusive=0 errors=0 nondeterministic=0"
    while IFS= read -r line; do
      if [[ -n "${lvl}" ]]; then assert_line "${line}"; else refute_line "${line}"; fi
    done < <(_dry_debug_lines testcni "${rd}/01-testcni.diff")
    refute_output --partial "diff-text-canary-1111"
    refute_output --partial "+  foo: bar"
    refute_output --partial "canary-value-0000"
    refute_output --partial "Invalid value"
    refute_output --partial "typed patch"
    refute_output --partial "kubectl diff failed"
    _dry_assert_diff_file "${rd}/01-testcni.diff" "$(_dry_diff_with_canary)"
    [ "$(stat -c %a "${rd}/01-testcni.diff")" = "600" ]
    [ "$(stat -c %a "${rd}")" = "700" ]
    [ "$(grep -cx 'diff KUBERC=off' "${DRY_CALLS}.env")" -eq 1 ]
    [ "$(wc -l < "${DRY_CALLS}.env")" -eq 1 ]
  done
}

# At debug without --render-dir the dry run prints the object lines and says
# how to keep the diff text in a file; it prints no diff text. The Go twin is
# TestDryRunDebugDiffWithoutRenderDir.
@test "bootstrap::apply --dry-run at debug without --render-dir names the objects, not the diff text" {
  write_cluster_spec "testcni"
  unset LO_SHOW_SENSITIVE_OUTPUT
  local bootstrap_dry_run=1 line
  _dry_text_stub "$(_dry_diff_with_canary)" "" 1
  DEBUG=1 run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  [ "${status}" -eq 1 ]
  while IFS= read -r line; do
    assert_line "${line}"
  done < <(_dry_debug_lines testcni "")
  refute_output --partial "diff-text-canary-1111"
  refute_output --partial "+  foo: bar"
  refute_output --partial "@@ "
  refute_output --partial "differs: v1 ConfigMap default/extra"
  refute_output --partial "differs: v1 ConfigMap default/other"
  refute_output --partial "ConfigMap default/testcni"
}

# LO_SHOW_SENSITIVE_OUTPUT=1 at debug prints the diff text after a [warn]
# line, as lo printed it before; without debug it prints nothing more. The
# kubectl stderr stays private. The Go twin is
# TestDryRunDiffTextUnderShowSensitive.
@test "bootstrap::apply --dry-run: LO_SHOW_SENSITIVE_OUTPUT=1 prints the diff text at debug" {
  write_cluster_spec "testcni"
  local bootstrap_dry_run=1 lvl
  local -r warn_line='[warn] bootstrap dry-run: testcni: LO_SHOW_SENSITIVE_OUTPUT=1: lo shows the diff text, which can quote a value of the manifest'
  for lvl in "" 1; do
    _dry_text_stub "$(_dry_diff_with_canary)" "$(_dry_value_text)" 1
    LO_SHOW_SENSITIVE_OUTPUT=1 DEBUG="${lvl}" run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
    [ "${status}" -eq 1 ]
    if [[ -n "${lvl}" ]]; then
      assert_line "${warn_line}"
      assert_line "+  note: diff-text-canary-1111"
      assert_line "+  foo: bar"
    else
      refute_line "${warn_line}"
      refute_output --partial "diff-text-canary-1111"
    fi
    refute_output --partial "canary-value-0000"
    refute_output --partial "Invalid value"
  done
}

# bootstrap::_diff_objects names the objects of the --- file headers of the
# LIVE tree that the unified-diff framing allows and that are objects of the
# manifest, escaped; any other line names nothing. The Go twin is
# TestDiffObjects (the same cases, and the same manifest: each object that
# the cases name, and "anyns", a ConfigMap with no namespace).
@test "bootstrap::_diff_objects names the objects of the LIVE headers only" {
  local -r ts=$'\t2026-10-12 10:00:00.000000000 +0000'
  local m
  m="$(cat <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata: {name: cfg, namespace: default}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: front, namespace: web}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: r, namespace: ns}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: admin}
---
apiVersion: v1beta1
kind: Ingress
metadata: {name: a.example.com, namespace: default}
---
apiVersion: v1
kind: Secret
metadata: {name: s, namespace: default}
---
apiVersion: v1
kind: ConfigMap
metadata: {name: anyns}
---
apiVersion: v1
kind: ConfigMap
metadata: {name: "we\x1bb", namespace: default}
YAML
)"
  # _objs <case> <want>: the diff comes on stdin.
  _objs() {
    local d
    d="$(cat)"
    run bootstrap::_diff_objects "${d}" "${m}"
    assert_success || { echo "case: ${1}" >&2; return 1; }
    assert_output "${2}" || { echo "case: ${1}" >&2; return 1; }
  }
  # _dfile <name>: the diff, --- and +++ lines of the file of one object.
  _dfile() {
    printf 'diff -u -N /tmp/LIVE-1/%s /tmp/MERGED-1/%s\n' "${1}" "${1}"
    printf -- '--- /tmp/LIVE-1/%s%s\n+++ /tmp/MERGED-1/%s%s\n' "${1}" "${ts}" "${1}" "${ts}"
  }
  _hunk() { printf '@@ -1 +1 @@\n-a: x\n+a: y\n'; }
  _objs "core" "v1 ConfigMap default/cfg" < <(_dfile v1.ConfigMap.default.cfg && _hunk)
  _objs "group" "apps/v1 Deployment web/front" < <(_dfile apps.v1.Deployment.web.front && _hunk)
  _objs "dotted group" "rbac.authorization.k8s.io/v1 Role ns/r" < <(_dfile rbac.authorization.k8s.io.v1.Role.ns.r && _hunk)
  _objs "cluster-scoped" "rbac.authorization.k8s.io/v1 ClusterRole admin" < <(_dfile rbac.authorization.k8s.io.v1.ClusterRole..admin && _hunk)
  _objs "dotted name" "v1beta1 Ingress default/a.example.com" < <(_dfile v1beta1.Ingress.default.a.example.com && _hunk)
  _objs "a header at the start, no diff line" "v1 ConfigMap default/cfg" \
    < <(printf -- '--- /tmp/LIVE-1/v1.ConfigMap.default.cfg%s\n+++ /tmp/MERGED-1/v1.ConfigMap.default.cfg%s\n' "${ts}" "${ts}")
  _objs "external diff tool, no header" "" < <(printf 'the files differ\n')
  _objs "not the LIVE tree" "" < <(printf -- '--- /tmp/MERGED-1/v1.ConfigMap.default.cfg%s\n+++ a/v1.ConfigMap.default.cfg\n' "${ts}")
  _objs "no directory" "" < <(printf -- '--- v1.ConfigMap.default.cfg\n+++ v1.ConfigMap.default.cfg\n')
  _objs "not the kubectl shape" "" < <(_dfile configmap-cfg.yaml && _hunk && _dfile V1.ConfigMap.default.cfg && _hunk)
  _objs "no +++ line after the header" "" < <(printf -- '--- /tmp/LIVE-1/v1.ConfigMap.default.cfg%s\n@@ -1 +1 @@\n' "${ts}")
  _objs "a header in no manifest object" "" < <(_dfile v1.ConfigMap.default.unknown && _hunk)
  _objs "another namespace" "" < <(_dfile v1.ConfigMap.other.cfg && _hunk)
  _objs "another version" "" < <(_dfile apps.v2.Deployment.web.front && _hunk)
  _objs "no manifest namespace: any namespace, printed with no namespace" "v1 ConfigMap anyns" < <(_dfile v1.ConfigMap.kube-system.anyns && _hunk)
  _objs "no manifest namespace: the namespace of the diff text never prints" "v1 ConfigMap anyns" < <(_dfile v1.ConfigMap.canary9.anyns && _hunk)
  _objs "cluster-scoped: a namespace in the diff text never prints" "rbac.authorization.k8s.io/v1 ClusterRole admin" < <(_dfile rbac.authorization.k8s.io.v1.ClusterRole.canary9.admin && _hunk)
  _objs "a name with an ESC byte, escaped" 'v1 ConfigMap default/we\x1bb' < <(_dfile $'v1.ConfigMap.default.we\x1bb' && _hunk)
  _objs "a forged header inside a hunk" "v1 Secret default/s" \
    < <(_dfile v1.Secret.default.s && printf -- '@@ -1,2 +1,2 @@\n--- /tmp/LIVE-1/v1.ConfigMap.default.cfg%s\n+++ /tmp/MERGED-1/v1.ConfigMap.default.cfg%s\n a: x\n' "${ts}" "${ts}")
  _objs "two files" $'v1 Secret default/s\nv1 ConfigMap default/cfg' \
    < <(_dfile v1.Secret.default.s && _hunk && _dfile v1.ConfigMap.default.cfg && _hunk)
  _objs "two hunks and a no-newline line" $'v1 Secret default/s\nv1 ConfigMap default/cfg' \
    < <(_dfile v1.Secret.default.s && _hunk && printf '@@ -5,2 +5 @@\n c\n-d\n\\ No newline at end of file\n' && _dfile v1.ConfigMap.default.cfg && _hunk)
  _objs "a line that breaks the framing stops the parse" "v1 Secret default/s" \
    < <(_dfile v1.Secret.default.s && printf '@@ -1 +1 @@\n-a: x\n+a: y\ngarbage\n' && _dfile v1.ConfigMap.default.cfg && _hunk)
  _objs "a removed line past the count stops the parse" "v1 Secret default/s" \
    < <(_dfile v1.Secret.default.s && printf '@@ -1 +1 @@\n-a: x\n-b: z\n+a: y\n' && _dfile v1.ConfigMap.default.cfg && _hunk)
}

# A clean diff (rc 0) with a kubectl warning on stderr is unchanged, rc 0,
# and the warning is not printed, also at debug, nor written to the .diff
# file. The Go twin is TestDryRunUnchangedWithKubectlWarning.
@test "bootstrap::apply --dry-run: a clean diff with a kubectl warning is unchanged (rc 0)" {
  write_cluster_spec "testcni"
  local bootstrap_dry_run=1 bootstrap_render_dir="${BATS_TEST_TMPDIR}/out"
  _dry_text_stub "" 'Warning: the value "canary-value-0000" is deprecated' 0
  DEBUG=1 run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  assert_line "bootstrap dry-run: testcni: unchanged"
  refute_output --partial "canary-value-0000"
  refute_output --partial "is deprecated"
  _dry_assert_diff_file "${bootstrap_render_dir}/01-testcni.diff" ""
}

# _dry_race_case <alternative> <message> — the race-class pattern stays
# inconclusive (needs-crd), and the rest of the kubectl stderr is not
# printed either. <message> holds one alternative of the pattern: a test
# per alternative fails when the pattern loses it. The Go twin is
# TestDryRunInconclusiveDiffPrintsNoKubectlText (a subtest per
# alternative).
_dry_race_case() {
  write_cluster_spec "testcni"
  local bootstrap_dry_run=1
  _dry_text_stub "" "$(_dry_value_text)"$'\n'"${2}" 2
  DEBUG=1 run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  [ "${status}" -eq 2 ]
  assert_line "bootstrap dry-run: testcni: inconclusive (needs-crd)"
  refute_output --partial "canary-value-0000"
  refute_output --partial "Invalid value"
  refute_output --partial "typed patch"
  refute_output --partial "${1}"
  refute_output --partial "kubectl diff failed"
}

@test "bootstrap::apply --dry-run: an inconclusive diff (ensure CRDs are installed first) prints no kubectl text" {
  _dry_race_case "ensure CRDs are installed first" 'error: unable to recognize "STDIN": ensure CRDs are installed first'
}

@test "bootstrap::apply --dry-run: an inconclusive diff (failed calling webhook) prints no kubectl text" {
  _dry_race_case "failed calling webhook" 'Error from server (InternalError): Internal error occurred: failed calling webhook "x.example.com": connection refused'
}

@test "bootstrap::apply --dry-run: an inconclusive diff (no matches for kind) prints no kubectl text" {
  _dry_race_case "no matches for kind" 'error: unable to recognize "STDIN": no matches for kind "X" in version "example.com/v1"'
}

@test "bootstrap::apply --dry-run: an inconclusive diff (resource mapping not found) prints no kubectl text" {
  _dry_race_case "resource mapping not found" 'error: resource mapping not found for name: "x" namespace: ""'
}

# restore.d goes through the same diff: its failed diff prints the fixed line
# with restore.d.yaml, also at debug, and never the kubectl message;
# restore.d.diff holds the stdout of the diff only. The Go twin is
# TestDryRunRestoreDFailedDiffPrintsNoKubectlText.
@test "bootstrap::apply --dry-run: a failed restore.d diff prints no kubectl text, also at debug" {
  write_cluster_spec "testcni"
  local d="${PATH_CLUSTERS}/test.lok8s.dev"
  mkdir -p "${d}/restore.d" "${d}/secrets/restore.d"
  echo "cipher" > "${d}/restore.d/tls-e.sops.yaml"
  printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: tls-e\n' > "${d}/secrets/restore.d/tls-e.yaml"
  sops() { echo "sops must not run: the working copy exists" >&2; return 1; }
  export -f sops
  local bootstrap_dry_run=1 rd
  local -r head="[error] bootstrap: kubectl diff failed for restore.d (rc=2). lo does not show the kubectl message: it can quote a value of the manifest. To see it, "
  for rd in "" "${BATS_TEST_TMPDIR}/out"; do
    _dry_text_stub "$(_dry_partial_text)" "$(_dry_value_text)" 2 0
    local bootstrap_render_dir="${rd}"
    DEBUG=1 run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
    [ "${status}" -eq 2 ]
    assert_line "bootstrap dry-run: restore.d: error"
    if [[ -z "${rd}" ]]; then
      assert_line "${head}do the dry run again with --render-dir <dir> (<dir> is a directory that you choose), then run: 'kubectl' --kubeconfig '${KUBECONFIG_FILE}' diff --server-side --force-conflicts -f '<dir>/restore.d.yaml'"
    else
      assert_line "${head}run: 'kubectl' --kubeconfig '${KUBECONFIG_FILE}' diff --server-side --force-conflicts -f '${rd}/restore.d.yaml'"
    fi
    refute_output --partial "canary-value-0000"
    refute_output --partial "Invalid value"
    refute_output --partial "typed patch"
    refute_output --partial "sops must not run"
    if [[ -n "${rd}" ]]; then
      _dry_assert_diff_file "${rd}/restore.d.diff" "$(_dry_partial_text)"
    fi
  done
}

# An interrupt or a SIGTERM that ends kubectl (rc 130, 143) prints a fixed
# "interrupted" line, not the hint to diff by hand, and never the kubectl
# message. The Go twin is TestDryRunInterruptedDiffPrintsNoHint.
@test "bootstrap::apply --dry-run: an interrupted diff prints the interrupted line" {
  write_cluster_spec "testcni"
  local bootstrap_dry_run=1 rc
  for rc in 130 143; do
    _dry_text_stub "" "$(_dry_value_text)" "${rc}"
    run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
    [ "${status}" -eq 2 ]
    assert_line "bootstrap dry-run: testcni: error"
    assert_line "[error] bootstrap: kubectl diff was interrupted for testcni (rc=${rc})"
    refute_output --partial "To see it"
    refute_output --partial "kubectl diff failed for"
    refute_output --partial "canary-value-0000"
  done
}

# kubectl that is not found prints the fixed "failed to start" line, not the
# hint (bash: rc 127). PATH is a directory of links to every program on the
# test's PATH but kubectl, and no kubectl function is set: bash does not
# find kubectl. The Go twin is TestDryRunDiffLaunchFailure.
@test "bootstrap::apply --dry-run: kubectl that is not found prints the failed to start line" {
  write_cluster_spec "testcni"
  local -r farm="${BATS_TEST_TMPDIR}/path-without-kubectl"
  local dir dirs
  mkdir -p "${farm}"
  IFS=: read -r -a dirs <<< "${PATH}"
  for dir in "${dirs[@]}"; do
    [[ -d "${dir}" ]] || continue
    ln -s "${dir}"/* "${farm}/" 2>/dev/null || true
  done
  rm -f "${farm}/kubectl"
  [ -e "${farm}/bash" ]
  unset -f kubectl
  PATH="${farm}" run command -v kubectl
  [ "${status}" -ne 0 ]
  local bootstrap_dry_run=1
  PATH="${farm}" run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  [ "${status}" -eq 2 ]
  assert_line "bootstrap dry-run: testcni: error"
  assert_line "[error] bootstrap: kubectl diff failed to start for testcni: kubectl: executable not found"
  refute_output --partial "To see it"
  refute_output --partial "kubectl diff failed for"
  refute_output --partial "command not found"
}

# --- the check of the submodules (bootstrap::_check_submodules) ---------------

# _apply_at_the_boundary: bootstrap::apply, then the exit code of the command
# boundary (main::bootstrap: bootstrap::_dry_run_exit).
_apply_at_the_boundary() {
  _BOOTSTRAP_DRY_DIFFERS=0 _BOOTSTRAP_DRY_INTERRUPTED=0
  local _rc=0
  bootstrap::apply "$@" || _rc=$?
  bootstrap::_dry_run_exit "${_rc}"
}

# _submodules_project <kind> <entry>...: the project in a git checkout with
# two initialised submodules: lib (at another commit) and apps/lib2 (a
# changed and an untracked file). A git first on PATH answers the calls of
# the check (the HEAD of each submodule is its pin) and logs each call to
# GIT_CALLS. The command of a rev-parse --show-superproject-working-tree
# call is "superproject": with no answer file, no checkout holds the
# directory. The cluster spec has the driver kind <kind> and the entries.
_submodules_project() {
  local kind="${1}" h d e entries=""
  shift
  h="$(printf 'a%.0s' {1..40})"
  export GITOUT="${BATS_TEST_TMPDIR}/gitout" GIT_CALLS="${BATS_TEST_TMPDIR}/git.calls"
  mkdir -p "${PATH_BASE}/.git" "${BATS_TEST_TMPDIR}/stubbin" "${GITOUT}"
  : > "${GIT_CALLS}"
  printf '[submodule "lib"]\n\tpath = lib\n\turl = ../lib\n' > "${PATH_BASE}/.gitmodules"
  for d in lib apps/lib2; do
    mkdir -p "${PATH_BASE}/${d}"
    printf 'gitdir: x\n' > "${PATH_BASE}/${d}/.git"
    printf '%s\n' "${h}" > "${GITOUT}/${d##*/}.rev-parse"
  done
  printf '%s\0' "1 .M SC.. 160000 160000 160000 ${h} ${h} lib" > "${GITOUT}/project.status"
  printf '%s\0' "H 160000 ${h} 0"$'\t'"apps/lib2" "H 160000 ${h} 0"$'\t'"lib" > "${GITOUT}/project.ls-files"
  printf '%s\0' "1 .M N... 100644 100644 100644 ${h} ${h} values.yaml" > "${GITOUT}/lib2.status"
  printf '%s\0' "new.yaml" > "${GITOUT}/lib2.others"
  # The argv: -c core.fsmonitor=false -C <dir> --git-dir=<x> --work-tree=<y> <command> ...
  # The checkout other and its submodule vendor/lib are for the tests of
  # another checkout; the checkouts q, and clusters/app with its submodule
  # vendor/lib, for the test of a linked domain folder; q with its
  # submodule vendor/lib for the tests of a checkout in a folder of an entry.
  printf '%s\n' '#!/usr/bin/env bash' \
    'printf "%s\n" "$*" >> "${GIT_CALLS}"' \
    'case "${4}" in */other/vendor/lib) f=otherlib ;; */other) f=other ;; */clusters/app/vendor/lib) f=applib ;; */clusters/app) f=app ;; */q/vendor/lib) f=qlib ;; */q) f=q ;; */apps/lib2) f=lib2 ;; */lib) f=lib ;; *) f=project ;; esac' \
    'c="${7}"; [[ "${7} ${8:-}" != "ls-files --others" ]] || c=others' \
    '[[ "${7} ${8:-}" != "rev-parse --show-superproject-working-tree" ]] || c=superproject' \
    '[[ ! -f "${GITOUT}/${f}.${c}" ]] || cat "${GITOUT}/${f}.${c}"' > "${BATS_TEST_TMPDIR}/stubbin/git"
  chmod +x "${BATS_TEST_TMPDIR}/stubbin/git"
  export PATH="${BATS_TEST_TMPDIR}/stubbin:${PATH}"
  for e in "$@"; do entries+="  - ${e}"$'\n'; done
  printf 'apiVersion: cluster.lok8s.dev/v1beta1\nkind: %s\nmetadata:\n  name: e2e-test\nspec:\n  provider:\n    name: hetzner\n  bootstrap:\n%s' \
    "${kind}" "${entries}" > "${CLUSTER_YAML}"
}

# _submodules_pinned: the stub of _submodules_project answers as if each
# submodule were at its pin and had no change.
_submodules_pinned() {
  : > "${GITOUT}/project.status"
  : > "${GITOUT}/lib2.status"
  : > "${GITOUT}/lib2.others"
}

# _git_calls: the number of git calls that the stub logged.
_git_calls() { awk 'END { print NR }' "${GIT_CALLS}"; }

# FULL_CHECK: the git calls of one check of _submodules_project: two in the
# project and five in each of the two submodules.
FULL_CHECK=12

# A refusal of a real run is rc 1, and nothing renders. The Go twin is
# TestSubmodulesOffStopARealRunBeforeTheRender.
@test "bootstrap::apply: submodules that are off stop a real run before the render with rc 1" {
  _submodules_project KubeOne testcni
  run _apply_at_the_boundary "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_failure 1
  assert_line "[error] bootstrap: submodule apps/lib2: uncommitted changes, untracked files"
  assert_line "[error] bootstrap: submodule lib: not at the pinned commit"
  assert_line "[error] bootstrap: to check out the pinned commits, run: git -C '$(cd -P "${PATH_BASE}" && pwd -P)' submodule update --init --recursive"
  assert_line "[error] bootstrap: 2 submodule(s) of the project are not at the commit that the project pins, or have changes, so lo stops before the render. To render them as they are on disk, pass --allow-unpinned-submodules"
  [ ! -s "${CAPTURED_BUILD_DIR_FILE}" ]
  run _git_calls
  assert_output "${FULL_CHECK}"
}

# The folder of the domain can be in another checkout (PATH_CLUSTERS points
# there; here a repository in the project directory that is not a
# submodule). A ./ or ../ entry resolves there, so the preflight and the
# apply read that checkout too, and the command to check out the pinned
# commits names its top. The check first asks git once for the checkout
# that holds the other checkout (none). The Go twin is
# TestTheCheckReadsTheCheckoutOfTheFolderOfTheDomain.
@test "bootstrap::preflight and bootstrap::apply: the check reads the checkout of the folder of the domain" {
  _submodules_project KubeOne testcni
  _submodules_pinned
  local other="${PATH_BASE}/other" top step want
  mkdir -p "${other}/.git" "${other}/vendor/lib" "${other}/clusters"
  printf 'gitdir: x\n' > "${other}/vendor/lib/.git"
  printf '%s\0' "H 160000 $(printf 'a%.0s' {1..40}) 0"$'\t'"vendor/lib" > "${GITOUT}/other.ls-files"
  printf '%s\n' "$(printf 'b%.0s' {1..40})" > "${GITOUT}/otherlib.rev-parse"
  cp -R "${PATH_CLUSTERS}/test.lok8s.dev" "${other}/clusters/"
  top="$(cd -P "${other}" && pwd -P)"
  PATH_CLUSTERS="${other}/clusters" CLUSTER_YAML="${other}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  want="[error] bootstrap: submodule other/vendor/lib: not at the pinned commit
[error] bootstrap: to check out the pinned commits, run: git -C '${top}' submodule update --init --recursive
[error] bootstrap: this command also resets each submodule that you moved on purpose. To keep such a move, run lo from a new worktree of the project instead: git worktree add <dir>, then git -C <dir> submodule update --init --recursive
[error] bootstrap: for a staged gitlink, first run git restore --staged <path> in the repository that holds the gitlink
[error] bootstrap: 1 submodule(s) of the project are not at the commit that the project pins, or have changes, so lo stops before the render. To render them as they are on disk, pass --allow-unpinned-submodules"
  for step in preflight apply; do
    : > "${GIT_CALLS}"
    if [[ "${step}" == preflight ]]; then
      run bootstrap::preflight "test.lok8s.dev" "${CLUSTER_YAML}"
    else
      run _apply_at_the_boundary "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
    fi
    assert_failure 1
    assert_output "${want}"
    [ ! -s "${CAPTURED_BUILD_DIR_FILE}" ]
    run _git_calls
    assert_output "$(( FULL_CHECK + 1 + 2 + 5 ))"
  done
}

# A ../ entry can name a folder in another checkout (here a repository in
# the project directory that is not a submodule). The render reads that
# folder, so the preflight and the apply read that checkout too. The Go
# twin is TestTheCheckReadsTheCheckoutOfTheFolderOfAnEntry.
@test "bootstrap::preflight and bootstrap::apply: the check reads the checkout of the folder of an entry" {
  local other="${PATH_BASE}/other" step
  _submodules_project KubeOne ../../other/app
  _submodules_pinned
  mkdir -p "${other}/.git" "${other}/vendor/lib" "${other}/app"
  printf 'resources: []\n' > "${other}/app/kustomization.yaml"
  printf 'gitdir: x\n' > "${other}/vendor/lib/.git"
  printf '%s\0' "H 160000 $(printf 'a%.0s' {1..40}) 0"$'\t'"vendor/lib" > "${GITOUT}/other.ls-files"
  printf '%s\n' "$(printf 'b%.0s' {1..40})" > "${GITOUT}/otherlib.rev-parse"
  for step in preflight apply; do
    : > "${GIT_CALLS}"
    if [[ "${step}" == preflight ]]; then
      run bootstrap::preflight "test.lok8s.dev" "${CLUSTER_YAML}"
    else
      run _apply_at_the_boundary "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
    fi
    assert_failure 1
    assert_line --index 0 "[error] bootstrap: submodule other/vendor/lib: not at the pinned commit"
    assert_line --index 1 "[error] bootstrap: to check out the pinned commits, run: git -C '$(cd -P "${other}" && pwd -P)' submodule update --init --recursive"
    [ ! -s "${CAPTURED_BUILD_DIR_FILE}" ]
    run _git_calls
    assert_output "$(( FULL_CHECK + 1 + 2 + 5 ))"
  done
}

# _other_checkout: the checkout other in the project directory (a repository
# that is not a submodule) with an initialised submodule vendor/lib at
# another commit than the pin. The stub answers that other holds
# vendor/lib, and that no checkout holds other.
_other_checkout() {
  OTHER="${PATH_BASE}/other"
  mkdir -p "${OTHER}/.git" "${OTHER}/vendor/lib"
  OTHER="$(cd -P "${OTHER}" && pwd -P)"
  printf 'gitdir: x\n' > "${OTHER}/vendor/lib/.git"
  printf '%s\0' "H 160000 $(printf 'a%.0s' {1..40}) 0"$'\t'"vendor/lib" > "${GITOUT}/other.ls-files"
  printf '%s\n' "$(printf 'b%.0s' {1..40})" > "${GITOUT}/otherlib.rev-parse"
  printf '%s\n' "${OTHER}" > "${GITOUT}/otherlib.superproject"
}

# _refuses_other_lib <calls>: the preflight stops on vendor/lib of other,
# names the top of other, and runs <calls> git calls.
_refuses_other_lib() {
  : > "${GIT_CALLS}"
  run bootstrap::preflight "test.lok8s.dev" "${CLUSTER_YAML}"
  assert_failure 1
  assert_line --index 0 "[error] bootstrap: submodule other/vendor/lib: not at the pinned commit"
  assert_line --index 1 "[error] bootstrap: to check out the pinned commits, run: git -C '${OTHER}' submodule update --init --recursive"
  run _git_calls
  assert_output "${1}"
}

# The render reads more than the folder of an entry: kustomize opens a new
# root at each folder in resources (anywhere, also in a submodule of
# another checkout), and helm reads valueFiles with no load restrictor. The
# check reads the outermost checkout that holds each such path: the way up
# from vendor/lib (a checkout of its own) gives other. The same references
# into the checkout of the project add no read. The Go twin is
# TestTheCheckReadsTheCheckoutOfEachPathThatAnEntryReads.
@test "bootstrap::preflight: the check reads the checkout of each path that an entry reads" {
  _submodules_project KubeOne ./app
  _submodules_pinned
  _other_checkout
  mkdir -p "${PATH_CLUSTERS}/test.lok8s.dev/app"
  printf 'resources:\n- ../../../other/vendor/lib\n' > "${PATH_CLUSTERS}/test.lok8s.dev/app/kustomization.yaml"
  _refuses_other_lib "$(( FULL_CHECK + 2 + 2 + 5 ))"
  printf 'a: 1\n' > "${OTHER}/vendor/lib/values.yaml"
  _submodules_project KubeOne "testcni: {valueFiles: [\"${OTHER}/vendor/lib/values.yaml\"]}"
  _submodules_pinned
  _refuses_other_lib "$(( FULL_CHECK + 2 + 2 + 5 ))"
  : > "${GIT_CALLS}"
  run _apply_at_the_boundary "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_failure 1
  assert_line --index 0 "[error] bootstrap: submodule other/vendor/lib: not at the pinned commit"
  [ ! -s "${CAPTURED_BUILD_DIR_FILE}" ]
  # The submodule lib of the project is a checkout of its own: the way up
  # from it stops at the checkout of the project (one call), which the
  # check reads once.
  mkdir -p "${PATH_BASE}/values"
  printf 'a: 1\n' > "${PATH_BASE}/values/x.yaml"
  printf 'resources:\n- ../../../lib\n' > "${PATH_CLUSTERS}/test.lok8s.dev/app/kustomization.yaml"
  _submodules_project KubeOne ./app "testcni: {valueFiles: [\"${PATH_BASE}/values/x.yaml\"]}"
  _submodules_pinned
  printf '%s\n' "$(cd -P "${PATH_BASE}" && pwd -P)" > "${GITOUT}/lib.superproject"
  run bootstrap::preflight "test.lok8s.dev" "${CLUSTER_YAML}"
  assert_success
  assert_output ""
  run _git_calls
  assert_output "$(( FULL_CHECK + 1 ))"
}

# A framework addon under PATH_LOK8S is a folder that the render reads: a
# local addon that is a link into a submodule of another checkout counts.
# The bash render has no temporary copy of an addon of the binary, so the
# check reads each addon. The Go twin is
# TestTheCheckSkipsOnlyTheTemporaryCopyOfAFrameworkAddon.
@test "bootstrap::preflight: the check reads the checkout of a local addon that is a link" {
  _submodules_project KubeOne myaddon
  _submodules_pinned
  _other_checkout
  mkdir -p "${OTHER}/vendor/lib/addon"
  printf 'apiVersion: khelm.mgoltzsche.github.com/v2\nkind: ChartRenderer\nmetadata:\n  name: myaddon\n' \
    > "${OTHER}/vendor/lib/addon/chart.yaml"
  ln -s "${OTHER}/vendor/lib/addon" "${PATH_LOK8S}/addons/myaddon"
  _refuses_other_lib "$(( FULL_CHECK + 2 + 2 + 5 ))"
}

# The folder of the domain is a link (clusters/test.lok8s.dev to
# q/domains/test.lok8s.dev). A ../ entry has two readers. kustomize cleans
# a path lexically before it resolves links, so for it the entry ../app is
# clusters/app, the folder next to the link. The bash render opens the
# folder as the system does: q/domains/app, next to the target of the link.
# The check reads the checkout of both. The walk of clusters/app also finds
# its submodule vendor/lib: the way up from it gives clusters/app (two
# calls). The Go twin is
# TestAnEntryUpFromALinkedDomainFolderIsTheFolderNextToTheLink.
@test "bootstrap::preflight: an entry up from a linked domain folder is the folder next to the link" {
  local q="${PATH_BASE}/q" app="${PATH_CLUSTERS}/app" top
  rm -rf "${PATH_CLUSTERS}/test.lok8s.dev"
  mkdir -p "${q}/.git" "${q}/domains/test.lok8s.dev" "${q}/domains/app" "${app}/.git" "${app}/vendor/lib"
  ln -s "${q}/domains/test.lok8s.dev" "${PATH_CLUSTERS}/test.lok8s.dev"
  printf 'resources: []\n' > "${q}/domains/app/kustomization.yaml"
  printf 'resources: []\n' > "${app}/kustomization.yaml"
  printf 'gitdir: x\n' > "${app}/vendor/lib/.git"
  _submodules_project KubeOne ../app
  _submodules_pinned
  printf '%s\0' "H 160000 $(printf 'a%.0s' {1..40}) 0"$'\t'"vendor/lib" > "${GITOUT}/app.ls-files"
  printf '%s\n' "$(printf 'b%.0s' {1..40})" > "${GITOUT}/applib.rev-parse"
  top="$(cd -P "${app}" && pwd -P)"
  printf '%s\n' "${top}" > "${GITOUT}/applib.superproject"
  run bootstrap::preflight "test.lok8s.dev" "${CLUSTER_YAML}"
  assert_failure 1
  assert_line --index 0 "[error] bootstrap: submodule clusters/app/vendor/lib: not at the pinned commit"
  assert_line --index 1 "[error] bootstrap: to check out the pinned commits, run: git -C '${top}' submodule update --init --recursive"
  run _git_calls
  assert_output "$(( FULL_CHECK + 1 + 1 + 2 + 2 + 2 + 5 ))"
}

# lo opens a value file as the system does: a ".." after a link goes up
# from the target of the link. So the check takes the checkout of the file
# that lo reads, not of the path cleaned first. Here the folder vals of the
# project (no root folder: no walk reaches it) holds link, a link to the
# folder child of a submodule of another checkout, and the entry reads
# ../../vals/link/../values.yaml: the values.yaml of that submodule. The
# same entry passes when link leads to a folder of the project. The Go twin
# is TestTheCheckTakesAValueFileAsTheSystemOpensIt.
@test "bootstrap::preflight: the check takes a value file as the system opens it" {
  local vals="${PATH_BASE}/vals"
  _submodules_project KubeOne 'testcni: {valueFiles: ["../../vals/link/../values.yaml"]}'
  _submodules_pinned
  _other_checkout
  printf 'a: 1\n' > "${OTHER}/vendor/lib/values.yaml"
  mkdir -p "${OTHER}/vendor/lib/child" "${vals}"
  ln -s "${OTHER}/vendor/lib/child" "${vals}/link"
  _refuses_other_lib "$(( FULL_CHECK + 2 + 2 + 5 ))"
  rm -f "${vals}/link"
  mkdir -p "${vals}/sub"
  printf 'a: 1\n' > "${vals}/values.yaml"
  ln -s "${vals}/sub" "${vals}/link"
  : > "${GIT_CALLS}"
  run bootstrap::preflight "test.lok8s.dev" "${CLUSTER_YAML}"
  assert_success
  assert_output ""
  run _git_calls
  assert_output "${FULL_CHECK}"
}

# _chart_lists <path>...: chart.yaml of testcni with values.yaml and then
# each <path> in its valueFiles.
_chart_lists() {
  local f
  printf 'apiVersion: khelm.mgoltzsche.github.com/v2\nkind: ChartRenderer\nmetadata:\n  name: testcni\nvalueFiles:\n  - values.yaml\n' > "${ADDON_DIR}/chart.yaml"
  for f in "$@"; do
    printf '  - %s\n' "${f}" >> "${ADDON_DIR}/chart.yaml"
  done
}

# lo stacks the values of a chart entry itself: it opens each valueFiles
# element of chart.yaml, a relative path after the entry folder as text,
# an absolute path as it is, then as the system opens it. Such a file can
# be outside the entry folder, where the walk of the folder does not reach
# it. Here chart.yaml of the chart entry testcni lists the values.yaml of a
# submodule of another checkout: with a ../ path, with an absolute path,
# and through link/../ where link (in the folder vals of the project, in no
# root folder) leads to the folder child of that submodule. The last case
# also has a kustomization with chart.yaml as its generator: khelm cleans
# the path first (vals/values.yaml, not on disk), so only the read of lo
# reaches the submodule. The same list passes when the file is in the
# project. The Go twin is TestTheCheckTakesTheValueFilesThatChartYAMLLists.
@test "bootstrap::preflight: the check takes the valueFiles that chart.yaml lists" {
  local vals="${PATH_BASE}/vals"
  _submodules_project KubeOne testcni
  _submodules_pinned
  _other_checkout
  printf 'a: 1\n' > "${OTHER}/vendor/lib/values.yaml"
  mkdir -p "${OTHER}/vendor/lib/child" "${vals}"
  ln -s "${OTHER}/vendor/lib/child" "${vals}/link"
  _chart_lists ../../../other/vendor/lib/values.yaml
  _refuses_other_lib "$(( FULL_CHECK + 2 + 2 + 5 ))"
  _chart_lists "${OTHER}/vendor/lib/values.yaml"
  _refuses_other_lib "$(( FULL_CHECK + 2 + 2 + 5 ))"
  _chart_lists ../../../vals/link/../values.yaml
  printf 'generators:\n  - chart.yaml\n' > "${ADDON_DIR}/kustomization.yaml"
  _refuses_other_lib "$(( FULL_CHECK + 2 + 2 + 5 ))"
  rm -f "${vals}/link"
  mkdir -p "${vals}/sub"
  printf 'a: 1\n' > "${vals}/values.yaml"
  ln -s "${vals}/sub" "${vals}/link"
  _chart_lists ../../../vals/values.yaml "${vals}/values.yaml" ../../../vals/link/../values.yaml
  : > "${GIT_CALLS}"
  run bootstrap::preflight "test.lok8s.dev" "${CLUSTER_YAML}"
  assert_success
  assert_output ""
  run _git_calls
  assert_output "${FULL_CHECK}"
}

# _app_folder <dir> [<path>]: a folder of the entry ./dirlink/../app, with
# a kustomization that does not name chart.yaml, a values.yaml, and a
# chart.yaml whose valueFiles are values.yaml and <path>.
_app_folder() {
  mkdir -p "${1}"
  printf 'resources: []\n' > "${1}/kustomization.yaml"
  printf 'a: 1\n' > "${1}/values.yaml"
  printf 'apiVersion: khelm.mgoltzsche.github.com/v2\nkind: ChartRenderer\nmetadata:\n  name: app\nvalueFiles:\n  - values.yaml\n' > "${1}/chart.yaml"
  if [[ -n "${2:-}" ]]; then
    printf '  - %s\n' "${2}" >> "${1}/chart.yaml"
  fi
}

# The folder of an entry has two paths: the path cleaned first, and the
# path as the system opens it. The check reads chart.yaml in both folders.
# Here the entry ./dirlink/../app has a link before "..": dirlink, in the
# folder of the domain, leads to the folder vals/deep of the project.
# Cleaned first, the entry folder is app in the folder of the domain; as
# the system opens it, the entry folder is vals/app. In each case the
# chart.yaml of one of the two folders lists the values.yaml of a
# submodule of another checkout, and the chart.yaml of the other folder
# does not. The kustomization of each folder does not name chart.yaml, so
# only the read of chart.yaml by lo reaches the submodule. The Go twin is
# TestTheCheckReadsChartYAMLInBothPathsOfTheEntryFolder.
@test "bootstrap::preflight: the check reads chart.yaml in both paths of the entry folder" {
  local dom="${PATH_CLUSTERS}/test.lok8s.dev" vals="${PATH_BASE}/vals" off
  _submodules_project KubeOne ./dirlink/../app
  _submodules_pinned
  _other_checkout
  off="${OTHER}/vendor/lib/values.yaml"
  printf 'a: 1\n' > "${off}"
  mkdir -p "${vals}/deep"
  printf 'b: 2\n' > "${vals}/deep/keep.yaml"
  ln -s "${vals}/deep" "${dom}/dirlink"
  echo "case: the entry folder cleaned first"
  _app_folder "${dom}/app" "${off}"
  _app_folder "${vals}/app"
  _refuses_other_lib "$(( FULL_CHECK + 2 + 2 + 5 ))"
  echo "case: the entry folder as the system opens it"
  _app_folder "${dom}/app"
  _app_folder "${vals}/app" "${off}"
  _refuses_other_lib "$(( FULL_CHECK + 2 + 2 + 5 ))"
}

# _app_entry <kustomization>: a spec (KubeOne, every submodule of the
# project at its pin) with the one entry ./targets/app, whose folder APP
# holds this kustomization. A folder targets of an earlier call is removed.
_app_entry() {
  APP="${PATH_CLUSTERS}/test.lok8s.dev/targets/app"
  rm -rf "${PATH_CLUSTERS}/test.lok8s.dev/targets"
  _submodules_project KubeOne ./targets/app
  _submodules_pinned
  mkdir -p "${APP}"
  printf '%s' "${1}" > "${APP}/kustomization.yaml"
}

# _nested_q: Q, an independent checkout in the folder APP (not a submodule
# of the project) with an initialised submodule vendor/lib at another commit
# than the pin. The stub answers that Q holds vendor/lib, and that no
# checkout holds Q.
_nested_q() {
  Q="${APP}/q"
  mkdir -p "${Q}/.git" "${Q}/vendor/lib"
  Q="$(cd -P "${Q}" && pwd -P)"
  printf 'gitdir: x\n' > "${Q}/vendor/lib/.git"
  printf '%s\0' "H 160000 $(printf 'a%.0s' {1..40}) 0"$'\t'"vendor/lib" > "${GITOUT}/q.ls-files"
  printf '%s\n' "$(printf 'b%.0s' {1..40})" > "${GITOUT}/qlib.rev-parse"
  printf '%s\n' "${Q}" > "${GITOUT}/qlib.superproject"
}

# kustomize loads a file only from inside the root of the kustomization
# that names it, but that root can hold another checkout: here Q, an
# independent repository in the folder of the entry (not a submodule of the
# project), whose submodule vendor/lib is not at its pinned commit. The
# walk of the root finds Q and vendor/lib (so the way up also starts at Q:
# one more call), and the check also takes the checkout of each file that
# kustomize loads. The same files in a folder of the project pass. Each case is a
# kustomization (FILE stands for the path of the file) and the name of the
# file. The Go twin is
# TestTheCheckTakesTheCheckoutOfEachFileThatKustomizeLoads.
@test "bootstrap::preflight: the check takes the checkout of each file that kustomize loads" {
  local tc k file
  local -a cases=(
    $'configMapGenerator:\n  - name: cfg\n    files:\n      - cfg.txt=FILE\n|config.txt'
    $'secretGenerator:\n  - name: s\n    envs:\n      - FILE\n|app.env'
    $'patches:\n  - path: FILE\n|patch.yaml'
    $'resources:\n  - FILE\n|cm.yaml'
    $'openapi:\n  path: FILE\n|schema.json'
    $'replacements:\n  - path: FILE\n|replacement.yaml'
    $'transformers:\n  - |\n    apiVersion: builtin\n    kind: PatchTransformer\n    metadata:\n      name: p\n    path: FILE\n|patch.yaml'
  )
  for tc in "${cases[@]}"; do
    k="${tc%|*}" file="${tc##*|}"
    echo "case: ${k} (in a nested checkout)"
    _app_entry "${k//FILE/q/vendor/lib/${file}}"
    _nested_q
    printf 'a: 1\n' > "${Q}/vendor/lib/${file}"
    : > "${GIT_CALLS}"
    run bootstrap::preflight "test.lok8s.dev" "${CLUSTER_YAML}"
    assert_failure 1
    assert_line --index 0 "[error] bootstrap: submodule clusters/test.lok8s.dev/targets/app/q/vendor/lib: not at the pinned commit"
    assert_line --index 1 "[error] bootstrap: to check out the pinned commits, run: git -C '${Q}' submodule update --init --recursive"
    run _git_calls
    assert_output "$(( FULL_CHECK + 3 + 2 + 5 ))"
    echo "case: ${k} (in a folder of the project)"
    _app_entry "${k//FILE/local/${file}}"
    mkdir -p "${APP}/local"
    printf 'a: 1\n' > "${APP}/local/${file}"
    : > "${GIT_CALLS}"
    run bootstrap::preflight "test.lok8s.dev" "${CLUSTER_YAML}"
    assert_success
    assert_output ""
    run _git_calls
    assert_output "${FULL_CHECK}"
  done
}

# A path field with the wrong type stops the walk: lo does not pass what it
# could not read. The line names the entry, the kustomization file and the
# field. Each case is a kustomization and the field. The Go twin is
# TestAPathFieldWithTheWrongTypeStopsTheCheck.
@test "bootstrap::preflight: a path field with the wrong type stops the check" {
  local tc file
  local -a cases=(
    $'patches:\n  - path: 1\n|patches[].path'
    $'patches:\n  - patch.yaml\n|patches'
    $'configMapGenerator:\n  - name: cfg\n    files: a.txt\n|configMapGenerator[].files'
    $'openapi: schema.json\n|openapi'
    $'helmCharts:\n  - name: [app]\n|helmCharts[].name'
    $'openapi:\n  path: [a]\n|openapi.path'
    $'secretGenerator:\n  - name: s\n    envs: [[a]]\n|secretGenerator[].envs'
    $'helmGlobals:\n  chartHome: true\n|helmGlobals.chartHome'
    $'helmChartInflationGenerator:\n  - chartName: app\n    chartHome: 1\n|helmChartInflationGenerator[].chartHome'
    $'replacements:\n  - path: {a: b}\n|replacements[].path'
    $'transformers:\n  - |\n    kind: PatchTransformer\n    path: [a]\n|transformers[].path'
    $'resources: a\nopenapi: b\n|resources'
  )
  for tc in "${cases[@]}"; do
    echo "case: ${tc}"
    _app_entry "${tc%|*}"
    file="$(cd -P "${APP}" && pwd -P)/kustomization.yaml"
    : > "${GIT_CALLS}"
    run bootstrap::preflight "test.lok8s.dev" "${CLUSTER_YAML}"
    assert_failure 1
    assert_output "[error] bootstrap: lo cannot check the submodules (the entry './targets/app' reads '${file}', and lo cannot parse its field ${tc##*|}), so it stops before the render. To render them as they are on disk, pass --allow-unpinned-submodules"
    run _git_calls
    assert_output 0
  done
}

# A chart.yaml with a form that the form check refuses stops the walk
# before it reads its valueFiles: the readers can read such a file in other
# ways. Here the flow mapping of chart.yaml has a byte order mark before
# the key valueFiles: yaml.v3 reads the key valueFiles (and the path in
# another folder), yq reads another key. The line names the entry,
# chart.yaml and the form, and the check makes no git call. The walk reads
# chart.yaml as a generator of the kustomization (the path as the system
# opens it), and as the chart.yaml of the entry folder (the path cleaned
# first). An explicit key (?valueFiles) in the flow mapping stops the walk
# too: the readers do not agree on that key (YAML that lo cannot read). The
# line is the same when khelm renders the chart in place (no own values
# file) and when lo stacks its values (a values.yaml in the entry folder):
# it says that lo cannot list the files that the chart reads, not that lo
# does not stack the file. The Go twin is
# TestAChartYAMLWithAFormThatTheWalkCannotReadStopsTheCheck.
@test "bootstrap::preflight: a chart.yaml with a form that the walk cannot read stops the check" {
  local tc file form want stack
  local -a cases=($'generators:\n  - chart.yaml\n' $'resources: []\n')
  for form in bom explicit; do
  for tc in "${cases[@]}"; do
  for stack in "in place" stacked; do
    echo "case: ${form} ${stack} ${tc}"
    _app_entry "${tc}"
    [[ "${stack}" != stacked ]] || printf 'a: 1\n' > "${APP}/values.yaml"
    printf '{apiVersion: khelm.mgoltzsche.github.com/v2, kind: ChartRenderer,\n\xef\xbb\xbfvalueFiles: [/outside/vendor/lib/values.yaml]}\n' > "${APP}/chart.yaml"
    want="a byte order mark (U+FEFF)"
    if [[ "${form}" == explicit ]]; then
      printf '{apiVersion: khelm.mgoltzsche.github.com/v2, kind: ChartRenderer,\n?valueFiles: [/outside/vendor/lib/values.yaml]}\n' > "${APP}/chart.yaml"
      want="YAML that lo cannot read"
    fi
    if [[ "${tc}" == generators* ]]; then
      file="$(cd -P "${APP}" && pwd -P)/chart.yaml"
    else
      file="${PATH_CLUSTERS}/test.lok8s.dev/targets/app/chart.yaml"
    fi
    : > "${GIT_CALLS}"
    run bootstrap::preflight "test.lok8s.dev" "${CLUSTER_YAML}"
    assert_failure 1
    assert_output "[error] bootstrap: lo cannot check the submodules (the entry './targets/app' reads '${file}', and it holds ${want}, so lo cannot list the files that the chart reads), so it stops before the render. To render them as they are on disk, pass --allow-unpinned-submodules"
    run _git_calls
    assert_output 0
  done
  done
  done
}

# The helm generator of kustomize reads the folder of each chart under the
# chart home (charts/<name>, or charts/<name>-<version>/<name> when the
# chart sets a version and a repo), and the loader of helm follows each
# link in a chart folder. The check takes the checkout of the chart folder
# and of the target of each link. Each chart here is outside the folder of
# the entry and of the domain (the chart home is ../../../../charts, the
# folder charts of the project), so only the walk of the chart reaches it.
# A link inside the checkout of the project passes, and a link to a folder
# above it does not make the walk loop. The bash render passes
# --enable-alpha-plugins, which turns the helm generator on; this test runs
# the gate only. The Go twin is
# TestTheCheckFollowsTheChartsOfHelmChartsAndTheLinksInThem.
@test "bootstrap::preflight: the check follows the charts of helmCharts and the links in them" {
  local tc lib home=$'helmGlobals:\n  chartHome: ../../../../charts\n' chart=$'apiVersion: v2\nname: app\nversion: 1.0.0\n'
  for tc in link version config template renderer; do
    echo "case: ${tc}"
    rm -rf "${PATH_BASE}/other" "${PATH_BASE}/charts" "${PATH_BASE}/vendored" "${PATH_BASE}/local"
    case "${tc}" in
      link|template) _app_entry "${home}"$'helmCharts:\n  - name: app\n' ;;
      version) _app_entry "${home}"$'helmCharts:\n  - name: app\n    version: 1.0.0\n    repo: https://charts.example.com\n' ;;
      config) _app_entry $'generators:\n  - |\n    apiVersion: builtin\n    kind: HelmChartInflationGenerator\n    metadata:\n      name: app\n    chartHome: ../../../../vendored\n    name: app\n' ;;
      renderer) _app_entry $'generators:\n  - |\n    apiVersion: khelm.mgoltzsche.github.com/v2\n    kind: ChartRenderer\n    metadata:\n      name: app\n    chart: ../../../../local\n' ;;
    esac
    _other_checkout
    lib="${OTHER}/vendor/lib"
    mkdir -p "${lib}/chart" "${PATH_BASE}/charts/app-1.0.0" "${PATH_BASE}/vendored" "${PATH_BASE}/charts/app/templates" "${PATH_BASE}/local/templates"
    printf '%s' "${chart}" > "${lib}/chart/Chart.yaml"
    printf 'kind: Deployment\n' > "${lib}/deployment.yaml"
    case "${tc}" in
      link)
        rm -rf "${PATH_BASE}/charts/app"
        ln -s "${lib}/chart" "${PATH_BASE}/charts/app"
        ;;
      version) ln -s "${lib}/chart" "${PATH_BASE}/charts/app-1.0.0/app" ;;
      config) ln -s "${lib}/chart" "${PATH_BASE}/vendored/app" ;;
      template)
        printf '%s' "${chart}" > "${PATH_BASE}/charts/app/Chart.yaml"
        ln -s "${lib}/deployment.yaml" "${PATH_BASE}/charts/app/templates/deployment.yaml"
        ;;
      renderer)
        printf '%s' "${chart}" > "${PATH_BASE}/local/Chart.yaml"
        ln -s "${lib}/deployment.yaml" "${PATH_BASE}/local/templates/deployment.yaml"
        ;;
    esac
    _refuses_other_lib "$(( FULL_CHECK + 2 + 2 + 5 ))"
  done
  echo "case: a link in a chart folder into the project"
  rm -rf "${PATH_BASE}/other" "${PATH_BASE}/charts"
  _app_entry "${home}"$'helmCharts:\n  - name: app\n'
  mkdir -p "${PATH_BASE}/charts/app/templates" "${PATH_BASE}/shared"
  printf '%s' "${chart}" > "${PATH_BASE}/charts/app/Chart.yaml"
  printf 'kind: Deployment\n' > "${PATH_BASE}/shared/deployment.yaml"
  ln -s "${PATH_BASE}/shared/deployment.yaml" "${PATH_BASE}/charts/app/templates/deployment.yaml"
  ln -s "${PATH_BASE}/charts" "${PATH_BASE}/charts/app/loop"
  : > "${GIT_CALLS}"
  run bootstrap::preflight "test.lok8s.dev" "${CLUSTER_YAML}"
  assert_success
  assert_output ""
  run _git_calls
  assert_output "${FULL_CHECK}"
}

# The state that the apply compares with the state of the preflight holds
# everything that its decision depends on, and the decision always runs. A
# preflight on a kind cluster only warns; an apply on a domain that is not a
# kind cluster, with the same submodules off, stops. A preflight with
# --allow-unpinned-submodules, then an apply of the same domain without it,
# stops too. (The same domain twice prints its lines once: the test
# "bootstrap::apply checks again after a bootstrap::preflight and prints no
# line twice".) The Go twin is
# TestTheApplyDecidesAgainWhenTheDomainTheKindOrTheFlagChanged.
@test "bootstrap::apply decides again when the domain, the kind of cluster or the flag changed after the bootstrap::preflight" {
  _submodules_project KubeOne testcni
  local out="${BATS_TEST_TMPDIR}/check.out" kind_spec="${PATH_CLUSTERS}/kind.lok8s.dev/cluster.lok8s.yaml"
  mkdir -p "${PATH_CLUSTERS}/kind.lok8s.dev"
  sed 's/^kind: KubeOne$/kind: Lo/' "${CLUSTER_YAML}" > "${kind_spec}"
  bootstrap::preflight "kind.lok8s.dev" "${kind_spec}" > "${out}" 2>&1
  grep -qxF "[warn] bootstrap: lo renders these submodules as they are on disk (a kind cluster)" "${out}"
  : > "${GIT_CALLS}"
  run _apply_at_the_boundary "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_failure 1
  assert_line "[error] bootstrap: submodule lib: not at the pinned commit"
  assert_line --partial "[error] bootstrap: 2 submodule(s) of the project are not at the commit"
  [ ! -s "${CAPTURED_BUILD_DIR_FILE}" ]
  run _git_calls
  assert_output "${FULL_CHECK}"
  local bootstrap_allow_unpinned=1
  bootstrap::preflight "test.lok8s.dev" "${CLUSTER_YAML}" > "${out}" 2>&1
  grep -qxF "[warn] bootstrap: submodule lib: not at the pinned commit" "${out}"
  bootstrap_allow_unpinned=0
  run _apply_at_the_boundary "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_failure 1
  assert_line "[error] bootstrap: submodule lib: not at the pinned commit"
  [ ! -s "${CAPTURED_BUILD_DIR_FILE}" ]
  # The flag in both, the same submodules off and the same inputs (the
  # folder of other.lok8s.dev is a link to the folder of test.lok8s.dev),
  # but another domain: the apply prints its [warn] lines again.
  ln -s "${PATH_CLUSTERS}/test.lok8s.dev" "${PATH_CLUSTERS}/other.lok8s.dev"
  bootstrap_allow_unpinned=1
  bootstrap::preflight "other.lok8s.dev" "${PATH_CLUSTERS}/other.lok8s.dev/cluster.lok8s.yaml" > "${out}" 2>&1
  grep -qxF "[warn] bootstrap: submodule lib: not at the pinned commit" "${out}"
  _apply_at_the_boundary "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" > "${out}" 2>&1
  run grep -c -xF "[warn] bootstrap: submodule lib: not at the pinned commit" "${out}"
  assert_output 1
}

# _real_git: the real git with no user or system configuration, a fixed
# author, and none of the variables that point git at another repository.
# The project directory becomes a git checkout with no commit (its own
# files never count).
_real_git() {
  command -v git > /dev/null || skip "git is not installed"
  _skip_in_checkout "${PATH_BASE}"
  export HOME="${BATS_TEST_TMPDIR}/home" XDG_CONFIG_HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}"
  export GIT_CONFIG_GLOBAL="${HOME}/gitconfig" GIT_CONFIG_NOSYSTEM=1
  : > "${GIT_CONFIG_GLOBAL}"
  export GIT_AUTHOR_NAME="lo test" GIT_AUTHOR_EMAIL=test@example.com
  export GIT_COMMITTER_NAME="lo test" GIT_COMMITTER_EMAIL=test@example.com
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY \
    GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT \
    GIT_LITERAL_PATHSPECS GIT_GLOB_PATHSPECS GIT_NOGLOB_PATHSPECS GIT_ICASE_PATHSPECS \
    GIT_CEILING_DIRECTORIES "${!GIT_CONFIG_KEY_@}" "${!GIT_CONFIG_VALUE_@}"
  GIT_LOG="${BATS_TEST_TMPDIR}/git-setup.log"
  git -C "${PATH_BASE}" init -q -b main 2>> "${GIT_LOG}"
}

# _spec_file <file> <entry>: a cluster spec of the driver kind KubeOne with
# the one entry.
_spec_file() {
  mkdir -p "$(dirname "${1}")"
  printf 'apiVersion: cluster.lok8s.dev/v1beta1\nkind: KubeOne\nmetadata:\n  name: e2e-test\nspec:\n  provider:\n    name: hetzner\n  bootstrap:\n  - %s\n' \
    "${2}" > "${1}"
}

# _other_with_a_submodule: OTHER, a git checkout in the project directory
# (not a submodule of the project) with one initialised submodule, lib, at
# its pin. The source of lib holds the folder of an entry (app), a
# PATH_LOK8S with the addon myaddon (lok8s), and the folder of a domain with
# its spec (domains/test.lok8s.dev, the entry testcni).
_other_with_a_submodule() {
  local src
  src="$(cd -P "${PATH_BASE}" && pwd -P)/w/src" OTHER="$(cd -P "${PATH_BASE}" && pwd -P)/w/other"
  mkdir -p "${src}/app" "${src}/lok8s/addons/myaddon" "${OTHER}"
  printf 'resources: []\n' > "${src}/app/kustomization.yaml"
  printf 'resources: []\n' > "${src}/lok8s/addons/myaddon/kustomization.yaml"
  _spec_file "${src}/domains/test.lok8s.dev/cluster.lok8s.yaml" testcni
  git -C "${src}" init -q -b main 2>> "${GIT_LOG}"
  git -C "${src}" add . 2>> "${GIT_LOG}"
  git -C "${src}" commit -q -m src 2>> "${GIT_LOG}"
  git -C "${OTHER}" init -q -b main 2>> "${GIT_LOG}"
  git -C "${OTHER}" -c protocol.file.allow=always submodule add -q "${src}" lib 2>> "${GIT_LOG}"
  git -C "${OTHER}" commit -q -m other 2>> "${GIT_LOG}"
}

# _preflight_refuses_lib_of_other: the preflight passes while lib is at
# its pin, and stops after a new commit in lib, with the command for the
# top of OTHER: the pin of lib is in the index of OTHER, so the check goes
# up from the checkout of lib to OTHER.
_preflight_refuses_lib_of_other() {
  run bootstrap::preflight "test.lok8s.dev" "${CLUSTER_YAML}"
  assert_success
  assert_output ""
  printf 'new\n' > "${OTHER}/lib/next.yaml"
  git -C "${OTHER}/lib" add next.yaml
  git -C "${OTHER}/lib" commit -q -m next
  run bootstrap::preflight "test.lok8s.dev" "${CLUSTER_YAML}"
  assert_failure 1
  assert_line --index 0 "[error] bootstrap: submodule w/other/lib: not at the pinned commit"
  assert_line --index 1 "[error] bootstrap: to check out the pinned commits, run: git -C '${OTHER}' submodule update --init --recursive"
}

# A path in an initialised submodule of another checkout: the folder of an
# entry, an addon under PATH_LOK8S, and the folder of the domain (a link).
# The Go twin is
# TestThePreflightReadsTheCheckoutThatHoldsASubmoduleWithTheRealGit.
# bats test_tags=real-git
@test "bootstrap::preflight reads the checkout that holds the folder of an entry in a submodule, with the real git" {
  _real_git
  _other_with_a_submodule
  _spec_file "${CLUSTER_YAML}" ../../w/other/lib/app
  _preflight_refuses_lib_of_other
}

# bats test_tags=real-git
@test "bootstrap::preflight reads the checkout that holds an addon under PATH_LOK8S in a submodule, with the real git" {
  _real_git
  _other_with_a_submodule
  PATH_LOK8S="${OTHER}/lib/lok8s"
  _spec_file "${CLUSTER_YAML}" myaddon
  _preflight_refuses_lib_of_other
}

# bats test_tags=real-git
@test "bootstrap::preflight reads the checkout that holds a linked domain folder in a submodule, with the real git" {
  _real_git
  _other_with_a_submodule
  rm -rf "${PATH_CLUSTERS}/test.lok8s.dev"
  ln -s "${OTHER}/lib/domains/test.lok8s.dev" "${PATH_CLUSTERS}/test.lok8s.dev"
  _preflight_refuses_lib_of_other
}

# _real_app_entry <kustomization>: the spec (KubeOne) with the one entry
# ../../apps/app, whose folder APP (outside the folder of the domain) holds
# this kustomization. BASE is the physical path of the project.
_real_app_entry() {
  APP="${PATH_BASE}/apps/app"
  mkdir -p "${APP}"
  printf '%s' "${1}" > "${APP}/kustomization.yaml"
  _spec_file "${CLUSTER_YAML}" ../../apps/app
  BASE="$(cd -P "${PATH_BASE}" && pwd -P)"
}

# _pinned_checkout <dir> [<file> <text>]...: Q, a git checkout at <dir>
# (not a submodule of the project) with the submodule vendor/lib at its
# pin. The files go in the source of vendor/lib, a repository in the
# project directory that no root folder holds.
_pinned_checkout() {
  local dir="${1}" src
  shift
  src="$(mktemp -d "${PATH_BASE}/w.src.XXXXXX")"
  printf 'lib\n' > "${src}/README.md"
  while (( $# >= 2 )); do
    mkdir -p "$(dirname "${src}/${1}")"
    printf '%s' "${2}" > "${src}/${1}"
    shift 2
  done
  git -C "${src}" init -q -b main 2>> "${GIT_LOG}"
  git -C "${src}" add . 2>> "${GIT_LOG}"
  git -C "${src}" commit -q -m src 2>> "${GIT_LOG}"
  mkdir -p "${dir}"
  printf 'q\n' > "${dir}/README.md"
  git -C "${dir}" init -q -b main 2>> "${GIT_LOG}"
  git -C "${dir}" add . 2>> "${GIT_LOG}"
  git -C "${dir}" commit -q -m q 2>> "${GIT_LOG}"
  git -C "${dir}" -c protocol.file.allow=always submodule add -q "${src}" vendor/lib 2>> "${GIT_LOG}"
  git -C "${dir}" commit -q -m lib 2>> "${GIT_LOG}"
  Q="$(cd -P "${dir}" && pwd -P)"
}

# _move_lib: a new commit in vendor/lib of Q, which is then not at the
# commit that Q pins.
_move_lib() {
  printf 'next\n' > "${Q}/vendor/lib/next.yaml"
  git -C "${Q}/vendor/lib" add next.yaml 2>> "${GIT_LOG}"
  git -C "${Q}/vendor/lib" commit -q -m next 2>> "${GIT_LOG}"
}

# _preflight_refuses_q <path>: the preflight stops on vendor/lib of Q,
# whose path from the project directory is <path>, and names the top of Q.
_preflight_refuses_q() {
  run bootstrap::preflight "test.lok8s.dev" "${CLUSTER_YAML}"
  assert_failure 1
  assert_line --index 0 "[error] bootstrap: submodule ${1}/vendor/lib: not at the pinned commit"
  assert_line --index 1 "[error] bootstrap: to check out the pinned commits, run: git -C '${Q}' submodule update --init --recursive"
}

# _preflight_passes: the preflight goes on with no line.
_preflight_passes() {
  run bootstrap::preflight "test.lok8s.dev" "${CLUSTER_YAML}"
  assert_success
  assert_output ""
}

# _BS_TEST_RENDERER: the start of an inline ChartRenderer config in a list.
_BS_TEST_RENDERER=$'  - |\n    apiVersion: khelm.mgoltzsche.github.com/v2\n    kind: ChartRenderer\n    metadata:\n      name: app\n'

# Each root folder (the folder of the domain or of an entry, a local chart,
# a file:// dependency of a chart) is walked for nested checkouts: a
# checkout in such a folder counts, also when no reader names a file of it.
# Only a path that leaves its root is resolved as its reader opens it. The
# folder of the entry is outside the folder of the domain, and each other
# folder (charts, shared, x, vals, w) is in no root folder, so only the walk
# under test reaches it. The Go twin of these tests is
# TestTheWalkOfTheRootFoldersFindsNestedCheckoutsWithTheRealGit.
# bats test_tags=real-git
@test "bootstrap::preflight: the walk finds a checkout in the folder of an entry that no file names, with the real git" {
  _real_git
  _real_app_entry $'resources: []\n'
  _pinned_checkout "${APP}/q"
  _move_lib
  _preflight_refuses_q apps/app/q
}

# bats test_tags=real-git
@test "bootstrap::preflight: the walk finds a checkout in the folder of the domain that no entry reads, with the real git" {
  _real_git
  _real_app_entry $'resources: []\n'
  _pinned_checkout "${PATH_CLUSTERS}/test.lok8s.dev/q"
  _move_lib
  _preflight_refuses_q clusters/test.lok8s.dev/q
}

# bats test_tags=real-git
@test "bootstrap::preflight: the walk finds a checkout in the templates of a chart, with the real git" {
  _real_git
  _real_app_entry $'helmGlobals:\n  chartHome: ../../charts\nhelmCharts:\n  - name: app\n'
  mkdir -p "${PATH_BASE}/charts/app/templates"
  printf 'apiVersion: v2\nname: app\nversion: 1.0.0\n' > "${PATH_BASE}/charts/app/Chart.yaml"
  _pinned_checkout "${PATH_BASE}/charts/app/templates/q"
  _move_lib
  _preflight_refuses_q charts/app/templates/q
}

# khelm resolves a file:// dependency against the path that the chart was
# reached by: x/a/chart and x/b/chart are links to one chart, and only
# x/b/dep is in vendor/lib.
# bats test_tags=real-git
@test "bootstrap::preflight: the walk follows two links to one chart, each with its own file:// dependency, with the real git" {
  local dep=$'apiVersion: v2\nname: dep\nversion: 1.0.0\n'
  _real_git
  _real_app_entry "generators:"$'\n'"${_BS_TEST_RENDERER}    chart: ../../x/a/chart"$'\n'"${_BS_TEST_RENDERER}    chart: ../../x/b/chart"$'\n'
  mkdir -p "${PATH_BASE}/shared/chart" "${PATH_BASE}/x/a/dep" "${PATH_BASE}/x/b"
  printf 'apiVersion: v2\nname: app\nversion: 1.0.0\ndependencies:\n  - name: dep\n    version: 1.0.0\n    repository: file://../dep\n' \
    > "${PATH_BASE}/shared/chart/Chart.yaml"
  ln -s "${PATH_BASE}/shared/chart" "${PATH_BASE}/x/a/chart"
  ln -s "${PATH_BASE}/shared/chart" "${PATH_BASE}/x/b/chart"
  printf '%s' "${dep}" > "${PATH_BASE}/x/a/dep/Chart.yaml"
  _pinned_checkout "${PATH_BASE}/w/q" dep/Chart.yaml "${dep}"
  ln -s "${Q}/vendor/lib/dep" "${PATH_BASE}/x/b/dep"
  _move_lib
  _preflight_refuses_q w/q
}

# The Secret plugin of lok8s reads its files from inside its root: the walk
# of the root covers them.
# bats test_tags=real-git
@test "bootstrap::preflight: the walk finds a file of the Secret generator of lok8s in a nested checkout, with the real git" {
  _real_git
  _real_app_entry $'generators:\n  - secret.yaml\n'
  printf 'apiVersion: secrets.lok8s.dev/v1\nkind: Secret\nmetadata: {name: s, namespace: default}\nfile:\n  KEY: {path: q/vendor/lib/key.txt}\n' \
    > "${APP}/secret.yaml"
  _pinned_checkout "${APP}/q" key.txt $'key\n'
  _move_lib
  _preflight_refuses_q apps/app/q
}

# khelm gives helm an absolute value file as it is, and helm opens it as the
# system does: vals/link/.. is the folder above the target of link
# (vendor/lib), not vals.
# bats test_tags=real-git
@test "bootstrap::preflight: the check takes an absolute value file of a ChartRenderer as the system opens it, with the real git" {
  _real_git
  _real_app_entry $'resources: []\n'
  _pinned_checkout "${PATH_BASE}/w/q" values.yaml $'a: 1\n' child/keep.yaml $'b: 2\n'
  mkdir -p "${PATH_BASE}/vals"
  ln -s "${Q}/vendor/lib/child" "${PATH_BASE}/vals/link"
  printf '%s' "generators:"$'\n'"${_BS_TEST_RENDERER}    repository: https://charts.example.com"$'\n'"    chart: app"$'\n'"    valueFiles:"$'\n'"      - ${BASE}/vals/link/../values.yaml"$'\n' \
    > "${APP}/kustomization.yaml"
  _move_lib
  _preflight_refuses_q w/q
}

# A folder that the walk cannot list stops the check: lo does not pass what
# it could not read.
# bats test_tags=real-git
@test "bootstrap::preflight: a folder that lo cannot list stops the check, with the real git" {
  local locked
  [[ "$(id -u)" -ne 0 ]] || skip "root can list every folder"
  _real_git
  _real_app_entry $'resources: []\n'
  mkdir -p "${APP}/locked"
  locked="$(cd -P "${APP}/locked" && pwd -P)"
  chmod 000 "${locked}"
  run bootstrap::preflight "test.lok8s.dev" "${CLUSTER_YAML}"
  chmod 755 "${locked}"
  assert_failure 1
  assert_output "[error] bootstrap: lo cannot check the submodules (lo cannot list the folder '${locked}'), so it stops before the render. To render them as they are on disk, pass --allow-unpinned-submodules"
}

# The walk refuses nothing that is at its pin: a link loop in a chart, a
# nested checkout at its pins, and one with changes of its own (the own
# files of a checkout that the run reads never count).
# bats test_tags=real-git
@test "bootstrap::preflight: a link loop in a chart and a nested checkout at its pins pass, also with changes of its own, with the real git" {
  _real_git
  _real_app_entry $'helmGlobals:\n  chartHome: ../../charts\nhelmCharts:\n  - name: app\n'
  mkdir -p "${PATH_BASE}/charts/app/templates"
  printf 'apiVersion: v2\nname: app\nversion: 1.0.0\n' > "${PATH_BASE}/charts/app/Chart.yaml"
  ln -s "${PATH_BASE}/charts" "${PATH_BASE}/charts/app/templates/loop"
  _preflight_passes
  _pinned_checkout "${APP}/q"
  _preflight_passes
  printf 'changed\n' > "${Q}/README.md"
  printf 'new\n' > "${Q}/new.txt"
  _preflight_passes
}

# A project with no .git entry: the check reads the nested checkout that
# the walk finds, and only it.
# bats test_tags=real-git
@test "bootstrap::preflight: a project outside a git checkout reads the nested checkout that the walk finds, with the real git" {
  _real_git
  rm -rf "${PATH_BASE}/.git"
  _real_app_entry $'resources: []\n'
  _pinned_checkout "${APP}/q"
  _preflight_passes
}

# A refusal of a dry run is the dry run's error rc 2: never 0 ("unchanged")
# and never the 1 of "differs". The Go twin is
# TestSubmodulesOffStopADryRunWithItsErrorCode.
@test "bootstrap::apply --dry-run: submodules that are off stop the dry run with rc 2, never 0 or the rc 1 of differs" {
  _submodules_project KubeOne testcni
  local bootstrap_dry_run=1 nd
  for nd in 0 1; do
    local bootstrap_no_diff="${nd}"
    run _apply_at_the_boundary "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
    assert_failure 2
    assert_line --partial "[error] bootstrap: 2 submodule(s) of the project are not at the commit that the project pins"
    refute_output --partial "bootstrap dry-run:"
    [ ! -s "${CAPTURED_BUILD_DIR_FILE}" ]
  done
}

# --allow-unpinned-submodules and a kind cluster warn, and the run renders.
# The Go twin is TestSubmodulesOffOnlyWarnWithTheFlagOrOnAKindCluster.
@test "bootstrap::apply: submodules that are off only warn with --allow-unpinned-submodules or on a kind cluster" {
  _submodules_project KubeOne testcni
  local bootstrap_allow_unpinned=1
  run _apply_at_the_boundary "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success
  assert_line "[warn] bootstrap: submodule lib: not at the pinned commit"
  assert_line "[warn] bootstrap: lo renders these submodules as they are on disk (--allow-unpinned-submodules)"
  refute_output --partial "[error]"
  [ -s "${CAPTURED_BUILD_DIR_FILE}" ]
  : > "${CAPTURED_BUILD_DIR_FILE}"
  _submodules_project Lo testcni
  bootstrap_allow_unpinned=0
  run _apply_at_the_boundary "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success
  assert_line "[warn] bootstrap: submodule apps/lib2: uncommitted changes, untracked files"
  assert_line "[warn] bootstrap: lo renders these submodules as they are on disk (a kind cluster)"
  refute_output --partial "[error]"
  [ -s "${CAPTURED_BUILD_DIR_FILE}" ]
}

# Every submodule of the project counts: the entry testcni names neither
# lib nor apps/lib2. The Go twin is
# TestEverySubmoduleCountsAlsoOneThatNoEntryNames.
@test "bootstrap::apply: every submodule counts, also one that no entry names" {
  _submodules_project KubeOne testcni
  run _apply_at_the_boundary "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_failure 1
  assert_line "[error] bootstrap: submodule lib: not at the pinned commit"
  assert_line "[error] bootstrap: submodule apps/lib2: uncommitted changes, untracked files"
  _submodules_pinned
  run _apply_at_the_boundary "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success
  refute_output --partial "submodule"
  [ -s "${CAPTURED_BUILD_DIR_FILE}" ]
}

# _skip_in_checkout <dir>: skip a test that needs no .git entry at or above
# <dir>. Each test that calls it has the tag real-git: CI runs it again on
# the runner, where a skip fails the step.
_skip_in_checkout() {
  local _d="${1}"
  while :; do
    [[ ! -e "${_d}/.git" ]] || skip "the temp directory is inside a git checkout (${_d})"
    [[ "${_d}" != / && -n "${_d}" ]] || return 0
    _d="$(dirname "${_d}")"
  done
}

# A project with no .git entry has no pins: no git runs, a cluster that is
# not a kind cluster gets one [warn] line for the preflight and the apply
# together, and the run goes on. The Go twin is
# TestAProjectOutsideAGitCheckoutRunsNoGitAndWarnsOnce.
# bats test_tags=real-git
@test "bootstrap::preflight and bootstrap::apply: a project outside a git checkout runs no git and warns once" {
  local kind want out="${BATS_TEST_TMPDIR}/outside.out"
  for kind in KubeOne Lo; do
    _submodules_project "${kind}" testcni
    rm -rf "${PATH_BASE}/.git"
    _skip_in_checkout "${PATH_BASE}"
    : > "${CAPTURED_BUILD_DIR_FILE}"
    want=1
    [[ "${kind}" != Lo ]] || want=0
    bootstrap::preflight "test.lok8s.dev" "${CLUSTER_YAML}" > "${out}" 2>&1
    _apply_at_the_boundary "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" >> "${out}" 2>&1
    run grep -c -F "[warn] bootstrap: the project is not in a git checkout, so lo has no submodule pins to check" "${out}"
    assert_output "${want}"
    [ -s "${CAPTURED_BUILD_DIR_FILE}" ]
    run _git_calls
    assert_output 0
  done
}

# --only does not narrow the check: the preflight checks every submodule
# whatever --only selects. A value that names no entry is a planning error:
# the preflight prints it and stops, and runs no git. The Go twin is
# TestPreflightChecksEverySubmoduleWhateverOnlySelects.
@test "bootstrap::preflight checks every submodule whatever --only selects" {
  mkdir -p "${PATH_LOK8S}/addons/other"
  printf 'apiVersion: khelm.mgoltzsche.github.com/v2\nkind: ChartRenderer\nmetadata:\n  name: other\n' \
    > "${PATH_LOK8S}/addons/other/chart.yaml"
  _submodules_project KubeOne testcni other
  local bootstrap_select=other
  run bootstrap::preflight "test.lok8s.dev" "${CLUSTER_YAML}"
  assert_failure 1
  assert_line "[error] bootstrap: submodule lib: not at the pinned commit"
  assert_line "[error] bootstrap: submodule apps/lib2: uncommitted changes, untracked files"
  : > "${GIT_CALLS}"
  bootstrap_select=nosuch
  _BS_SUBMODULES_SEEN=x
  local rc=0 out="${BATS_TEST_TMPDIR}/preflight.out"
  bootstrap::preflight "test.lok8s.dev" "${CLUSTER_YAML}" > "${out}" 2>&1 || rc=$?
  [ "${rc}" -eq 1 ]
  [ -z "${_BS_SUBMODULES_SEEN}" ]
  run cat "${out}"
  assert_output "[error] bootstrap: --only: unknown entry 'nosuch' (valid: testcni, other)"
  run _git_calls
  assert_output 0
}

# The apply checks again after the preflight (the driver step between the
# two can take long), and prints no line again for the state that the
# preflight found. That state covers the next apply only: the apply after
# it prints the lines again. The Go twin is
# TestTheApplyAfterAPreflightChecksAgainAndPrintsNoLineTwice.
@test "bootstrap::apply checks again after a bootstrap::preflight and prints no line twice" {
  _submodules_project KubeOne testcni
  local bootstrap_allow_unpinned=1 out="${BATS_TEST_TMPDIR}/apply.out"
  bootstrap::preflight "test.lok8s.dev" "${CLUSTER_YAML}" > "${out}" 2>&1
  grep -qxF "[warn] bootstrap: submodule lib: not at the pinned commit" "${out}"
  run _git_calls
  assert_output "${FULL_CHECK}"
  bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" > "${out}" 2>&1
  run grep -F submodule "${out}"
  assert_failure 1
  run _git_calls
  assert_output "$(( 2 * FULL_CHECK ))"
  bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" > "${out}" 2>&1
  grep -qxF "[warn] bootstrap: submodule lib: not at the pinned commit" "${out}"
  run _git_calls
  assert_output "$(( 3 * FULL_CHECK ))"
}

# A submodule that moves between the preflight and the apply stops the
# apply before the render. The Go twin is
# TestTheApplyStopsWhenASubmoduleMovedAfterThePreflight.
@test "bootstrap::apply stops when a submodule moved after the bootstrap::preflight" {
  _submodules_project KubeOne testcni
  _submodules_pinned
  local out="${BATS_TEST_TMPDIR}/apply.out"
  bootstrap::preflight "test.lok8s.dev" "${CLUSTER_YAML}" > "${out}" 2>&1
  run cat "${out}"
  assert_output ""
  _submodules_project KubeOne testcni
  run _apply_at_the_boundary "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_failure 1
  assert_line "[error] bootstrap: submodule lib: not at the pinned commit"
  assert_line --partial "[error] bootstrap: 2 submodule(s) of the project are not at the commit"
  [ ! -s "${CAPTURED_BUILD_DIR_FILE}" ]
}

# The check of the submodules runs before driver::export, which can write
# project state of its own, and a refusal stops there. The Go twin is
# TestDispatchChecksTheSubmodulesBeforeTheDriverExport.
@test "bootstrap::dispatch runs bootstrap::preflight before driver::export" {
  write_cluster_spec "testcni"
  _write_fake_driver_with_export
  bootstrap::preflight() { echo "preflight ${1} spec_domain=[${LOK8S_SPEC_CLUSTER_DOMAIN:-EMPTY}]"; return 1; }
  bootstrap::apply() { echo "apply"; }
  run bootstrap::dispatch "test.lok8s.dev"
  assert_failure 1
  assert_line "preflight test.lok8s.dev spec_domain=[EMPTY]"
  refute_line "apply"
  bootstrap::preflight() { echo "preflight"; }
  run bootstrap::dispatch "test.lok8s.dev"
  assert_success
  assert_line --index 0 "preflight"
  assert_line "apply"
}

# _count_kind_reads: from here on, each call of domain::spec_driver adds a
# line to ${BATS_TEST_TMPDIR}/kind.reads and then reads as before. Call it
# once per test; empty the file to count again.
_count_kind_reads() {
  : > "${BATS_TEST_TMPDIR}/kind.reads"
  eval "_kind_read_real() $(declare -f domain::spec_driver | tail -n +2)"
  domain::spec_driver() {
    echo read >> "${BATS_TEST_TMPDIR}/kind.reads"
    _kind_read_real "$@"
  }
}

# _kind_to_kubeone: changes the kind of the spec file from Lo to KubeOne.
_kind_to_kubeone() {
  local spec
  spec="$(< "${CLUSTER_YAML}")"
  printf '%s\n' "${spec/kind: Lo/kind: KubeOne}" > "${CLUSTER_YAML}"
}

# A run of bootstrap::dispatch reads the kind once: bootstrap::preflight
# and bootstrap::apply get the kind of that read. When driver::export
# changes the kind of the spec file, the apply keeps the kind that selected
# the driver, so the values of the driver lo apply. driver::export also
# sets the local kind of bootstrap::dispatch here: the apply gets the
# read-only copy, not that local. The Go twin is
# TestDispatchKeepsTheKindWhenTheExportChangesTheSpec.
@test "bootstrap::dispatch reads the kind once and keeps it when driver::export changes the spec" {
  write_cluster_spec "testcni"
  mkdir -p "${PATH_LOK8S}/drivers/lo"
  printf '%s\n' 'driver::export() { _kind_to_kubeone; kind=kubeone; }' > "${PATH_LOK8S}/drivers/lo/main"
  _count_kind_reads
  run bootstrap::dispatch "test.lok8s.dev"
  assert_success
  run grep -c '^kind: KubeOne$' "${CLUSTER_YAML}"
  assert_output 1
  run cat "${BATS_TEST_TMPDIR}/kind.reads"
  assert_output "read"
  run yq -r '.only_driver' "${BATS_TEST_TMPDIR}/last_merged.yaml"
  assert_output "driver"
}

# A direct call of bootstrap::preflight or bootstrap::apply with no kind
# reads the kind of the spec file, once each. With a kind, neither reads
# it, and the kind of the caller wins over the kind of the spec file: the
# values of the driver lo apply to a spec of kind KubeOne. The Go twins
# are TestThePreflightAndTheApplyUseTheKindOfTheCaller and
# TestNoKindOrAMalformedKindGivesTheEmptyKind.
@test "bootstrap::preflight and bootstrap::apply read the kind only when the caller gives none" {
  write_cluster_spec "testcni"
  _count_kind_reads
  run bootstrap::preflight "test.lok8s.dev" "${CLUSTER_YAML}"
  assert_success
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success
  run cat "${BATS_TEST_TMPDIR}/kind.reads"
  assert_output $'read\nread'
  _kind_to_kubeone
  : > "${BATS_TEST_TMPDIR}/kind.reads"
  : > "${BATS_TEST_TMPDIR}/last_merged.yaml"
  run bootstrap::preflight "test.lok8s.dev" "${CLUSTER_YAML}" lo
  assert_success
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" lo
  assert_success
  run cat "${BATS_TEST_TMPDIR}/kind.reads"
  assert_output ""
  run yq -r '.only_driver' "${BATS_TEST_TMPDIR}/last_merged.yaml"
  assert_output "driver"
}

# _dispatch_at_the_boundary: bootstrap::dispatch, then the exit code of the
# command boundary (main::bootstrap: bootstrap::_dry_run_exit).
_dispatch_at_the_boundary() {
  _BOOTSTRAP_DRY_DIFFERS=0 _BOOTSTRAP_DRY_INTERRUPTED=0
  local _rc=0
  bootstrap::dispatch "$@" || _rc=$?
  bootstrap::_dry_run_exit "${_rc}"
}

# A planning error (an entry that does not parse, an addon that is not
# there, a legacy map on an addon that is not there or on the folder of a
# submodule with no chart.yaml, a form in spec.bootstrap that lo does not
# stack) stops the run in
# the preflight, before the driver step: rc 1, rc 2 in a dry run, and
# --allow-unpinned-submodules does not change that. Submodules are off,
# but no git runs. The entry with the anchor parses, so only the check of
# the forms (bootstrap::_spec_form_error) stops the plan. The Go twin is
# TestAPlanningErrorStopsThePreflightBeforeTheDriver.
@test "bootstrap::dispatch: a planning error stops the preflight before the driver step" {
  local driver="${PATH_LOK8S}/drivers/kubeone" log="${BATS_TEST_TMPDIR}/driver.log" second line mode
  mkdir -p "${driver}"
  printf '%s\n' 'echo SOURCED >> "${BATS_TEST_TMPDIR}/driver.log"' \
    'driver::export() { echo EXPORT >> "${BATS_TEST_TMPDIR}/driver.log"; }' > "${driver}/main"
  bootstrap::apply() { echo APPLY >> "${BATS_TEST_TMPDIR}/driver.log"; }
  for second in "other: {wait: maybe}" nosuchaddon "nosuchaddon: {x: 1}" "/lib: {x: 1}" "testcni: {values: &v {a: 1}}"; do
    line="[error] bootstrap: 'other' has a non-boolean wait: 'maybe' (use true or false)"
    [[ "${second}" != nosuchaddon ]] || line='[error] bootstrap: addon not found: "nosuchaddon" (resolved to '
    [[ "${second}" != "nosuchaddon: {x: 1}" ]] || line='[error] bootstrap: addon not found: {"nosuchaddon":{"x":1}} (resolved to '
    [[ "${second}" != "/lib: {x: 1}" ]] || line="[error] bootstrap: '/lib' sets chart values (the map of the entry) but is not a chart addon (no chart.yaml under "
    [[ "${second}" != testcni:* ]] || line="[error] bootstrap: ${CLUSTER_YAML} holds a YAML anchor or alias, which lo does not stack"
    for mode in real dry flag; do
      _submodules_project KubeOne testcni "${second}"
      : > "${log}"
      local bootstrap_dry_run=0 bootstrap_allow_unpinned=0 want=1
      [[ "${mode}" != dry ]] || bootstrap_dry_run=1 want=2
      [[ "${mode}" != flag ]] || bootstrap_allow_unpinned=1
      run _dispatch_at_the_boundary "test.lok8s.dev"
      assert_failure "${want}"
      assert_line --index 0 --partial "${line}"
      refute_output --partial "submodule"
      run cat "${log}"
      assert_output ""
      run _git_calls
      assert_output 0
    done
  done
}

# A project folder whose name holds a line feed keeps its paths whole.
@test "bootstrap::preflight checks a project whose folder holds a line feed" {
  local base="${BATS_TEST_TMPDIR}/pro"$'\n'"ject"
  mkdir -p "${base}/.lok8s/addons" "${base}/clusters/test.lok8s.dev"
  cp -R "${ADDON_DIR}" "${base}/.lok8s/addons/testcni"
  export PATH_BASE="${base}" PATH_LOK8S="${base}/.lok8s" PATH_SCRIPTS="${base}/.lok8s" PATH_CLUSTERS="${base}/clusters"
  CLUSTER_YAML="${base}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _submodules_project KubeOne testcni
  run bootstrap::preflight "test.lok8s.dev" "${CLUSTER_YAML}"
  assert_failure 1
  assert_line "[error] bootstrap: submodule apps/lib2: uncommitted changes, untracked files"
  assert_line "[error] bootstrap: submodule lib: not at the pinned commit"
  assert_line --partial "[error] bootstrap: 2 submodule(s) of the project"
}

# kubectl diff's rc 1 means "differences found" by convention, but a
# generic failure can land on the same rc — the race-class pattern (the
# same regex bootstrap::_apply_one's CRD/webhook retry uses), at ANY exit
# code, classifies as inconclusive (needs-crd) — an earlier entry's CRD
# hasn't landed in THIS read-only probe yet — never a false "differs",
# and inconclusive is NOT counted as differs, and
# forces the run's exit to 2 (an assessment that could not be completed),
# not 1.
@test "bootstrap::apply --dry-run: a CRD-not-installed rc 1 is inconclusive, not differs" {
  write_cluster_spec "testcni"
  local bootstrap_dry_run=1 rc=0
  export KLOG="${BATS_TEST_TMPDIR}/kubectl.log"; : > "${KLOG}"
  kubectl() {
    echo "kubectl $*" >> "${KLOG}"
    [[ " $* " != *" -f - "* ]] || cat >/dev/null
    echo 'error: ensure CRDs are installed first' >&2
    return 1
  }
  export -f kubectl
  local out="${BATS_TEST_TMPDIR}/dry.out"
  bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" > "${out}" 2>/dev/null || rc=$?
  [ "${rc}" -eq 2 ]
  grep -q '^bootstrap dry-run: testcni: inconclusive (needs-crd)$' "${out}"
  grep -q '^bootstrap dry-run: entries=1 unchanged=0 differs=0 rendered=0 skipped=0 inconclusive=1 errors=0 nondeterministic=0$' "${out}"
}

# The SAME race pattern at a HIGHER exit code (kubectl's own ">1 = genuine
# failure" convention) still classifies as inconclusive, not error. A
# mutation run found this exact case untested.
@test "bootstrap::apply --dry-run: the race pattern at rc>1 is inconclusive too" {
  write_cluster_spec "testcni"
  local bootstrap_dry_run=1 rc=0
  kubectl() {
    [[ " $* " != *" -f - "* ]] || cat >/dev/null
    echo 'error: failed calling webhook "x.example.com"' >&2
    return 2
  }
  export -f kubectl
  local out="${BATS_TEST_TMPDIR}/dry2.out"
  bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" > "${out}" 2>/dev/null || rc=$?
  [ "${rc}" -eq 2 ]
  grep -q '^bootstrap dry-run: testcni: inconclusive (needs-crd)$' "${out}"
}

# KUBECTL_EXTERNAL_DIFF (e.g. `diff -q`) exits 1 on a real difference with
# NO "--- " header at all — the old heuristic misclassified this as an
# error; it must still be "differs".
@test "bootstrap::apply --dry-run: an external diff tool with no header still differs" {
  write_cluster_spec "testcni"
  local bootstrap_dry_run=1 rc=0
  kubectl() {
    [[ " $* " != *" -f - "* ]] || cat >/dev/null
    echo 'Files LIVE and MERGED differ'
    return 1
  }
  export -f kubectl
  local out="${BATS_TEST_TMPDIR}/dry3.out"
  bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" > "${out}" 2>/dev/null || rc=$?
  [ "${rc}" -eq 1 ]
  grep -q '^bootstrap dry-run: testcni: differs$' "${out}"
}

@test "bootstrap::apply --dry-run --no-diff renders only and never calls kubectl" {
  write_cluster_spec "testcni"
  _dry_kubectl_stub
  local bootstrap_dry_run=1 bootstrap_no_diff=1 bootstrap_render_dir="${BATS_TEST_TMPDIR}/out"
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  assert_line --index 0 "bootstrap dry-run: ${bootstrap_render_dir} holds the rendered manifests in plaintext, Secrets included"
  assert_line --index 1 "bootstrap dry-run: testcni: rendered"
  assert_line --index 2 "bootstrap dry-run: entries=1 unchanged=0 differs=0 rendered=1 skipped=0 inconclusive=0 errors=0 nondeterministic=0"
  [ ! -s "${KLOG}" ]
  [ -f "${bootstrap_render_dir}/01-testcni.yaml" ]
  [ ! -e "${bootstrap_render_dir}/01-testcni.diff" ]
}

@test "bootstrap::apply --dry-run ignores LOK8S_FORCE_RECREATE (diff only, no heal)" {
  write_cluster_spec "testcni"
  _dry_kubectl_stub 1
  export LOK8S_FORCE_RECREATE=1
  local bootstrap_dry_run=1 rc=0
  bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" > /dev/null 2>&1 || rc=$?
  [ "${rc}" -eq 1 ]
  ! grep -qE ' (apply|replace|patch|delete) ' "${KLOG}"
  grep -q ' diff ' "${KLOG}"
}

@test "bootstrap::apply --dry-run reports the real run's skips (KubeOne full provision defers cilium)" {
  mkdir -p "${PATH_LOK8S}/addons/cilium"
  cat > "${CLUSTER_YAML}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata:
  name: e2e-test
spec:
  provider:
    name: hetzner
  bootstrap:
    - cilium
YAML
  export LOK8S_BOOTSTRAP_ONLY=0
  _dry_kubectl_stub
  local bootstrap_dry_run=1 rc=0
  local out="${BATS_TEST_TMPDIR}/dry.out" err="${BATS_TEST_TMPDIR}/dry.err"
  bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" > "${out}" 2> "${err}" || rc=$?
  [ "${rc}" -eq 0 ]
  grep -q '^bootstrap dry-run: cilium: skipped$' "${out}"
  grep -q 'skipped=1' "${out}"
  grep -q 'cilium is applied by the KubeOne driver on a full provision' "${err}"
  [ ! -s "${KLOG}" ]
}

# A dry run NEVER applies restore.d — but it DOES decrypt it in memory
# (read-only, same as any other sops decrypt in this codebase) so it can
# report what a real run would restore, as its own entry ahead of the
# addons (lok8s #268).
@test "bootstrap::apply --dry-run diffs restore.d as its own entry (never applies it)" {
  write_cluster_spec "testcni"
  mkdir -p "${PATH_CLUSTERS}/test.lok8s.dev/restore.d"
  echo 'sops: {}' > "${PATH_CLUSTERS}/test.lok8s.dev/restore.d/tls.sops.yaml"
  local decrypted="${BATS_TEST_TMPDIR}/decrypted"
  sops() {
    : > "${decrypted}"
    printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: tls\n'
  }
  export -f sops
  _dry_kubectl_stub 1 0   # restore.d differs, testcni unchanged
  local bootstrap_dry_run=1 rc=0
  local out="${BATS_TEST_TMPDIR}/dry.out"
  bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" > "${out}" 2>/dev/null || rc=$?
  [ "${rc}" -eq 1 ]
  [ -f "${decrypted}" ]
  grep -q '^bootstrap dry-run: restore.d: differs' "${out}"
  grep -q '^bootstrap dry-run: testcni: unchanged$' "${out}"
  grep -q '^bootstrap dry-run: entries=2 unchanged=1 differs=1 rendered=0 skipped=0 inconclusive=0 errors=0 nondeterministic=0$' "${out}"
  ! grep -qE ' (apply|replace|patch) ' "${KLOG}"
}

# The dry run holds the renders and the decrypted restore.d manifests with
# tracing off (the rules at the top of utils/keysonly.sh): under bash -x,
# and with BASH_XTRACEFD on a file, no Secret value is in stdout, stderr or
# the trace. The kubectl stub shows that both reached the diff.
@test "bootstrap::apply --dry-run traces no Secret value" {
  write_cluster_spec "testcni"
  mkdir -p "${PATH_CLUSTERS}/test.lok8s.dev/restore.d"
  echo 'sops: {}' > "${PATH_CLUSTERS}/test.lok8s.dev/restore.d/tls.sops.yaml"
  sops() { printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: tls\nstringData:\n  tls.key: xtrace-canary-dry-sops\n'; }
  kustomize() { printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: app\nstringData:\n  PASSWORD: xtrace-canary-dry-render\n'; }
  _dry_kubectl_stub 0 0
  export DRY_STDIN="${BATS_TEST_TMPDIR}/diff.stdin"
  kubectl() {
    echo "kubectl $*" >> "${KLOG}"
    [[ " $* " == *" diff "* ]] || return 9
    cat >> "${DRY_STDIN}"
  }
  local bootstrap_dry_run=1
  assert_no_trace_leak xtrace-canary-dry bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  grep -qF xtrace-canary-dry-sops "${DRY_STDIN}"
  grep -qF xtrace-canary-dry-render "${DRY_STDIN}"
}

# --only takes restore.d out of scope entirely — never applied, never
# diffed — and says so.
@test "bootstrap::apply --dry-run --only skips restore.d (not applied, not diffed)" {
  write_cluster_spec "testcni"
  mkdir -p "${PATH_CLUSTERS}/test.lok8s.dev/restore.d"
  echo 'sops: {}' > "${PATH_CLUSTERS}/test.lok8s.dev/restore.d/tls.sops.yaml"
  sops() { echo "sops must not run with --only" >&2; return 1; }
  export -f sops
  _dry_kubectl_stub 0
  local bootstrap_dry_run=1 bootstrap_select="testcni" rc=0
  local out="${BATS_TEST_TMPDIR}/dry.out" err="${BATS_TEST_TMPDIR}/dry.err"
  bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" > "${out}" 2> "${err}" || rc=$?
  [ "${rc}" -eq 0 ]
  ! grep -q 'restore.d' "${out}"
  grep -q '^\[bootstrap\] --only: restore.d skipped (not applied) — 1 file(s) under clusters/test.lok8s.dev/restore.d$' "${err}"
  ! grep -q 'sops must not run' "${err}"
}

# An unknown --only name is validated BEFORE any writer runs — restore.d
# included. A typo must never apply (or decrypt) restore.d and only THEN
# fail.
@test "bootstrap::apply --only typo never touches restore.d" {
  local n; for n in a b c; do mkdir -p "${PATH_LOK8S}/addons/${n}"; done
  write_cluster_spec "a" "b" "c"
  mkdir -p "${PATH_CLUSTERS}/test.lok8s.dev/restore.d"
  echo 'sops: {}' > "${PATH_CLUSTERS}/test.lok8s.dev/restore.d/tls.sops.yaml"
  sops() { echo "sops must not run before --only is validated" >&2; return 1; }
  export -f sops
  bootstrap::_apply_one() { echo "$1" >> "${BATS_TEST_TMPDIR}/applied"; return 0; }
  kubectl() { echo "kubectl $*" >> "${KLOG:-${BATS_TEST_TMPDIR}/kubectl.log}"; return 0; }
  export -f kubectl
  local bootstrap_select="a,nope"
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_failure
  assert_output --partial "bootstrap: --only: unknown entry 'nope'"
  [ ! -f "${BATS_TEST_TMPDIR}/applied" ]
  ! grep -q 'sops must not run' <<<"${output}"
}

@test "bootstrap::apply --only applies the named entries; dependsOn is not expanded" {
  local log="${BATS_TEST_TMPDIR}/only.log"; : > "${log}"
  bootstrap::_apply_one() { printf '%s wait=%s\n' "$1" "$7" >> "${log}"; return 0; }
  local n; for n in a b c; do mkdir -p "${PATH_LOK8S}/addons/${n}"; done
  write_cluster_spec "a" "b: {dependsOn: [a]}" "c"
  local bootstrap_select="b"
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success
  run cat "${log}"
  assert_output "b wait="
}

@test "bootstrap::apply --only keeps the edges among the selected entries" {
  local log="${BATS_TEST_TMPDIR}/only.log"; : > "${log}"
  bootstrap::_apply_one() { printf '%s wait=%s\n' "$1" "$7" >> "${log}"; return 0; }
  local n; for n in a b c; do mkdir -p "${PATH_LOK8S}/addons/${n}"; done
  write_cluster_spec "a" "b: {dependsOn: [a]}" "c"
  local bootstrap_select="b, a"
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success
  run cat "${log}"
  assert_output "a wait=wait
b wait="
}

@test "bootstrap::apply --only matches the addon name of a renamed entry" {
  local log="${BATS_TEST_TMPDIR}/only.log"; : > "${log}"
  bootstrap::_apply_one() { echo "$1" >> "${log}"; return 0; }
  local n; for n in cilium c; do mkdir -p "${PATH_LOK8S}/addons/${n}"; done
  write_cluster_spec "cilium: {name: my-cni}" "c"
  local bootstrap_select="cilium"
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success
  run cat "${log}"
  assert_output "my-cni"
}

@test "bootstrap::apply --only with an unknown name lists the valid names and applies nothing" {
  local log="${BATS_TEST_TMPDIR}/only.log"; : > "${log}"
  bootstrap::_apply_one() { echo "$1" >> "${log}"; return 0; }
  local n; for n in a b c; do mkdir -p "${PATH_LOK8S}/addons/${n}"; done
  write_cluster_spec "a" "b: {name: bee}" "c"
  local bootstrap_select="a,nope"
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_failure
  assert_output --partial "bootstrap: --only: unknown entry 'nope' (valid: a, bee, c)"
  [ ! -s "${log}" ]
}

@test "bootstrap::apply --only --dry-run numbers the selection's files from 01" {
  mkdir -p "${PATH_LOK8S}/addons/second"
  write_cluster_spec "testcni" "second"
  _dry_kubectl_stub 0
  local dir="${BATS_TEST_TMPDIR}/render"
  local bootstrap_dry_run=1 bootstrap_select="second" bootstrap_render_dir="${dir}"
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success
  assert_line "bootstrap dry-run: second: unchanged"
  assert_line "bootstrap dry-run: entries=1 unchanged=1 differs=0 rendered=0 skipped=0 inconclusive=0 errors=0 nondeterministic=0"
  [ -s "${dir}/01-second.yaml" ]
}

# A project spec can write `- ./targets/flux: { dependsOn: [fluxcd] }`.
# `--only ./targets/flux` (the key as written) selects that entry, the same
# as its name `flux`.
@test "bootstrap::apply --only accepts the key as written in spec.bootstrap" {
  local log="${BATS_TEST_TMPDIR}/only.log"; : > "${log}"
  bootstrap::_apply_one() { echo "$1" >> "${log}"; return 0; }
  mkdir -p "${PATH_LOK8S}/addons/fluxcd" "${PATH_CLUSTERS}/test.lok8s.dev/targets/flux"
  write_cluster_spec "fluxcd" "./targets/flux: {dependsOn: [fluxcd]}"
  local bootstrap_select="./targets/flux"
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success
  assert_output --partial "bootstrap: --only: flux depends on fluxcd, which is not selected"
  run cat "${log}"
  assert_output "flux"
}

# The key tells apart a framework addon and a cluster target with the same
# last path element; the name and the directory name match both.
@test "bootstrap::apply --only: the key selects the target, not the addon of the same name" {
  local log="${BATS_TEST_TMPDIR}/only.log"; : > "${log}"
  bootstrap::_apply_one() { echo "$1 $2" >> "${log}"; return 0; }
  mkdir -p "${PATH_LOK8S}/addons/rook-ceph" "${PATH_CLUSTERS}/test.lok8s.dev/targets/rook-ceph"
  write_cluster_spec "rook-ceph" "./targets/rook-ceph"
  local bootstrap_select="./targets/rook-ceph"
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success
  run cat "${log}"
  assert_output "rook-ceph ${PATH_CLUSTERS}/test.lok8s.dev/./targets/rook-ceph"
}

# A bare value also matches the directory name of an addon or a target, so
# --only rook-ceph selects ./targets/rook-ceph named rook-ceph-cluster too
# (the --help text says so).
@test "bootstrap::apply --only: a bare name also matches a target directory" {
  local log="${BATS_TEST_TMPDIR}/only.log"; : > "${log}"
  bootstrap::_apply_one() { echo "$1" >> "${log}"; return 0; }
  mkdir -p "${PATH_LOK8S}/addons/rook-ceph" "${PATH_CLUSTERS}/test.lok8s.dev/targets/rook-ceph"
  write_cluster_spec "rook-ceph" "./targets/rook-ceph: {name: rook-ceph-cluster}"
  local bootstrap_select="rook-ceph"
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success
  run sort "${log}"
  assert_output "rook-ceph
rook-ceph-cluster"
}

# --- the written forms of a cilium entry -------------------------------------
# Shared with the Go twin (internal/bootstrap/entryforms_test.go). Each of the
# 12 cases under tests/fixtures/bare-entry/cases holds the cluster spec
# (cluster.lok8s.yaml), the audit status (audit) and the hint of
# `lo addons --detail` (hint). Nine cases also hold the result of a KubeOne
# full provision (skip: skip or apply) and of --only cilium (only: kept or the
# error line). The three cases without skip and only are forms that the two
# bootstraps resolve differently before they read the dir name: for
# `a/cilium/.` (nested-trailing-dot) Go applies the addon cilium and bash finds
# no addon; for `cilium/..` (dot-dot) and `.` (dot) bash goes on with the dir
# as written and Go finds no addon. The addon dir goes to .lok8s/addons/cilium
# and to clusters/test.lok8s.dev/cilium (the dir of a `./cilium` path entry).
_entry_setup() {
  local fx="${_PROJECT_ROOT}/tests/fixtures/bare-entry" d
  for d in "${PATH_LOK8S}/addons/cilium" "${PATH_CLUSTERS}/test.lok8s.dev/cilium"; do
    mkdir -p "${d}"
    cp "${fx}/addon/chart.yaml" "${fx}/addon/values.yaml" "${d}/"
  done
  cp "${fx}/cases/${1}/cluster.lok8s.yaml" "${CLUSTER_YAML}"
  ENTRY_WANT="$(cat "${fx}/cases/${1}/${2}")"
}

_entry_skip_case() {
  _entry_setup "${1}" skip
  export LOK8S_BOOTSTRAP_ONLY=0
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success
  case "${ENTRY_WANT}" in
    skip)
      assert_output --partial "[bootstrap] cilium is applied by the KubeOne driver on a full provision — skipping"
      [ ! -f "${BATS_TEST_TMPDIR}/last_merged.yaml" ]
      ;;
    apply)
      refute_output --partial "is applied by the KubeOne driver on a full provision"
      [ -f "${BATS_TEST_TMPDIR}/last_merged.yaml" ]
      ;;
    *)
      echo "bad want: ${ENTRY_WANT}" >&2
      return 1
      ;;
  esac
}

_entry_only_case() {
  _entry_setup "${1}" only
  : > "${BATS_TEST_TMPDIR}/only.log"
  bootstrap::_apply_one() { echo "$1" >> "${BATS_TEST_TMPDIR}/only.log"; return 0; }
  local bootstrap_select="cilium"
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  if [[ "${ENTRY_WANT}" == kept ]]; then
    assert_success
    [ "$(wc -l < "${BATS_TEST_TMPDIR}/only.log")" -eq 1 ]
  else
    assert_failure
    assert_output --partial "${ENTRY_WANT}"
    [ ! -s "${BATS_TEST_TMPDIR}/only.log" ]
  fi
}

# The case dirs, by name: a lost or an extra case dir fails here (the tests
# above and their Go twins read only the cases that are there).
@test "the shared cases of a cilium entry are the 12 expected dirs" {
  local fx="${_PROJECT_ROOT}/tests/fixtures/bare-entry/cases" d
  local -a got=() want=(bare dot dot-dot nested-trailing-dot path
    path-trailing-dot path-trailing-dot-slash path-trailing-slash trailing-dot
    trailing-dot-slash trailing-double-slash trailing-slash)
  for d in "${fx}"/*; do
    if [[ -d "${d}" ]]; then
      got+=("${d##*/}")
    fi
  done
  mapfile -t got < <(printf '%s\n' "${got[@]}" | LC_ALL=C sort)
  if [[ "${got[*]}" != "${want[*]}" ]]; then
    printf 'case dirs: %s\nwant:      %s\n' "${got[*]}" "${want[*]}" >&2
    return 1
  fi
}

@test "KubeOne full provision: a bare cilium is left to the driver" { _entry_skip_case bare; }
@test "KubeOne full provision: a bare cilium/ is left to the driver" { _entry_skip_case trailing-slash; }
@test "KubeOne full provision: a bare cilium/. is left to the driver" { _entry_skip_case trailing-dot; }
@test "KubeOne full provision: a bare cilium/./ is left to the driver" { _entry_skip_case trailing-dot-slash; }
@test "KubeOne full provision: a bare cilium// is left to the driver" { _entry_skip_case trailing-double-slash; }
@test "KubeOne full provision: a path entry ./cilium is left to the driver" { _entry_skip_case path; }
@test "KubeOne full provision: a path entry ./cilium/ is left to the driver" { _entry_skip_case path-trailing-slash; }
@test "KubeOne full provision: a path entry ./cilium/. is not cilium and renders" { _entry_skip_case path-trailing-dot; }
@test "KubeOne full provision: a path entry ./cilium/./ is not cilium and renders" { _entry_skip_case path-trailing-dot-slash; }

@test "bootstrap::apply --only cilium selects a bare cilium" { _entry_only_case bare; }
@test "bootstrap::apply --only cilium selects a bare cilium/" { _entry_only_case trailing-slash; }
@test "bootstrap::apply --only cilium selects a bare cilium/." { _entry_only_case trailing-dot; }
@test "bootstrap::apply --only cilium selects a bare cilium/./" { _entry_only_case trailing-dot-slash; }
@test "bootstrap::apply --only cilium selects a bare cilium//" { _entry_only_case trailing-double-slash; }
@test "bootstrap::apply --only cilium selects a path entry ./cilium" { _entry_only_case path; }
@test "bootstrap::apply --only cilium selects a path entry ./cilium/" { _entry_only_case path-trailing-slash; }
@test "bootstrap::apply --only cilium does not select a path entry ./cilium/." { _entry_only_case path-trailing-dot; }
@test "bootstrap::apply --only cilium does not select a path entry ./cilium/./" { _entry_only_case path-trailing-dot-slash; }

# The dry run passes the key to the skip too.
@test "bootstrap::apply --dry-run: a bare cilium/. is skipped on a KubeOne full provision" {
  _entry_setup trailing-dot skip
  export LOK8S_BOOTSTRAP_ONLY=0
  _dry_kubectl_stub 0
  local bootstrap_dry_run=1
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success
  assert_line "bootstrap dry-run: cilium/.: skipped"
}

# Without the key (a direct call, as before the key existed), the skip reads
# the dir name as written. With the key of a bare entry it reads it as Go
# does (spec::entry_base); with the key of a path entry it reads the dir as
# written.
@test "bootstrap::_skip_reason reads the dir name with the key, and as written without it" {
  source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap"
  export LOK8S_BOOTSTRAP_ONLY=0
  run bootstrap::_skip_reason "/x/addons/cilium/." kubeone
  assert_failure
  assert_output ""
  run bootstrap::_skip_reason "/x/addons/cilium/." kubeone "cilium/."
  assert_success
  assert_output --partial "[bootstrap] cilium is applied by the KubeOne driver on a full provision"
  run bootstrap::_skip_reason "/x/clusters/d/./cilium/." kubeone "./cilium/."
  assert_failure
  assert_output ""
}

@test "bootstrap::_apply_one without the key reads the dir name as written" {
  source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap"
  export LOK8S_BOOTSTRAP_HOSTED=true
  addons::render() { echo "RENDER_CALLED" >&2; return 1; }
  run bootstrap::_apply_one "cilium" "/nonexistent/addons/cilium/." "capi" "hetzner" "/kc" "" "" ""
  assert_failure
  assert_output --partial "RENDER_CALLED"
  refute_output --partial "platform-owned"
  run bootstrap::_apply_one "cilium" "/nonexistent/addons/cilium/." "capi" "hetzner" "/kc" "" "" "" "cilium/."
  assert_success
  assert_output --partial "platform-owned on a hosted cluster"
}

# Two entries may share a name (a basename collision nothing depends on).
# Their report lines add the key as written, so the two lines differ and each
# names the --only value that selects that one entry.
@test "bootstrap::apply --dry-run adds the key when two entries share a name" {
  mkdir -p "${PATH_LOK8S}/addons/second" "${PATH_CLUSTERS}/test.lok8s.dev/targets/second"
  printf 'resources: []\n' > "${PATH_CLUSTERS}/test.lok8s.dev/targets/second/kustomization.yaml"
  write_cluster_spec "second" "./targets/second"
  _dry_kubectl_stub 0 1
  local bootstrap_dry_run=1
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  [ "${status}" -eq 1 ]
  assert_line "bootstrap dry-run: second (second): unchanged"
  assert_line "bootstrap dry-run: second (./targets/second): differs changed=1 new=2"
  _dry_kubectl_stub 0
  local bootstrap_select="./targets/second"
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success
  assert_line "bootstrap dry-run: second: unchanged"
}

# #281: a dry-run report line names the entry by a name --only accepts (the
# entry name, here a name: override), never by the NN- file stem.
@test "bootstrap::apply --dry-run names each entry the way --only takes it" {
  mkdir -p "${PATH_LOK8S}/addons/second"
  write_cluster_spec "testcni" "second: {name: zweite}"
  _dry_kubectl_stub 0 0
  local bootstrap_dry_run=1
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success
  assert_line --index 1 "bootstrap dry-run: zweite: unchanged"
  local name="${lines[1]#bootstrap dry-run: }"
  name="${name%%:*}"
  _dry_kubectl_stub 0
  local bootstrap_select="${name}"
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success
  assert_line --index 0 "bootstrap dry-run: zweite: unchanged"
  assert_line --index 1 --partial "bootstrap dry-run: entries=1 "
}

# ── Render dir, restore.d with --only, repeatable entries ───────────────

@test "bootstrap::apply --render-dir refuses a foreign non-empty dir without the marker" {
  write_cluster_spec "testcni"
  _dry_kubectl_stub 0
  local dir="${BATS_TEST_TMPDIR}/foreign"
  mkdir -p "${dir}"
  echo "not mine" > "${dir}/README.md"
  local bootstrap_dry_run=1 bootstrap_render_dir="${dir}" rc=0
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_failure
  assert_output --partial ".lo-dry-run"
  [ ! -e "${dir}/01-testcni.yaml" ]
}

@test "bootstrap::apply --render-dir reuses a marked dir and clears only owned files" {
  write_cluster_spec "testcni"
  _dry_kubectl_stub 0
  local dir="${BATS_TEST_TMPDIR}/out"
  local bootstrap_dry_run=1 bootstrap_render_dir="${dir}"
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success
  [ -f "${dir}/.lo-dry-run" ]
  echo stale > "${dir}/01-stale.yaml"
  echo stale > "${dir}/01-stale.diff"
  _dry_kubectl_stub 0
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success
  [ ! -e "${dir}/01-stale.yaml" ]
  [ ! -e "${dir}/01-stale.diff" ]
  [ -f "${dir}/01-testcni.yaml" ]
}

# --only applies WITHOUT restoring restore.d on a
# REAL (non-dry) run too, with a LOUD warning naming the file(s) — not
# just the dry-run's plain one-liner, since this is a DR/renewal-posture
# decision on a live cluster.
@test "bootstrap::apply --only (real run) skips restore.d and warns loudly" {
  write_cluster_spec "testcni"
  mkdir -p "${PATH_CLUSTERS}/test.lok8s.dev/restore.d"
  echo 'sops: {}' > "${PATH_CLUSTERS}/test.lok8s.dev/restore.d/tls-a.sops.yaml"
  sops() { echo "sops must not run with --only" >&2; return 1; }
  export -f sops
  kubectl() { echo "kubectl $*" >> "${KLOG:-${BATS_TEST_TMPDIR}/kubectl.log}"; return 0; }
  export -f kubectl
  local bootstrap_select="testcni"
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success
  assert_output --partial "WITHOUT restoring restore.d"
  assert_output --partial "tls-a.sops.yaml"
  assert_output --partial "--with-restore"
  ! grep -q 'sops must not run' <<<"${output}"
}

@test "bootstrap::apply --only --with-restore applies restore.d before the selected entry" {
  write_cluster_spec "testcni"
  mkdir -p "${PATH_CLUSTERS}/test.lok8s.dev/restore.d"
  echo 'sops: {}' > "${PATH_CLUSTERS}/test.lok8s.dev/restore.d/tls-a.sops.yaml"
  mkdir -p "${PATH_CLUSTERS}/test.lok8s.dev/secrets/restore.d"
  printf 'kind: Secret\nmetadata:\n  name: restore-tls-a\n' > "${PATH_CLUSTERS}/test.lok8s.dev/secrets/restore.d/tls-a.yaml"
  export KLOG="${BATS_TEST_TMPDIR}/kubectl.log"; : > "${KLOG}"
  # The working copy reaches kubectl on stdin: the log keeps each stdin.
  kubectl() { echo "kubectl $*" >> "${KLOG}"; [[ " $* " != *" -f - "* ]] || cat >> "${KLOG}"; return 0; }
  export -f kubectl
  local bootstrap_select="testcni" bootstrap_with_restore=1
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
  assert_success
  refute_output --partial "WITHOUT restoring restore.d"
  grep -q "name: restore-tls-a" "${KLOG}"
}

# --- The in-place dry run -----------------------------------------------------
# A dry run renders in place, exactly as a real run does. lo's own writes are
# suppressed at their source (the secrets plugin reports what it generated in
# memory to the boundary's report file), and executable addon code is refused
# at the boundary (the plugin home, no --enable-exec, the refusing docker and
# git). The Go twin is internal/bootstrap/dryrun_inplace_test.go and
# internal/addons/dryrun_*_test.go.

# The secrets plugin reports a value it generated in memory: the entry is
# marked non-repeatable, and the next entry starts from an empty report.
@test "bootstrap::apply --dry-run marks an entry non-repeatable from the plugin's report" {
  mkdir -p "${PATH_LOK8S}/addons/second"
  write_cluster_spec "testcni" "second"
  _dry_kubectl_stub 0 0
  export REPORTED="${BATS_TEST_TMPDIR}/reported"
  kustomize() {
    if [[ ! -e "${REPORTED}" ]]; then
      : > "${REPORTED}"
      echo "secret Secret.app.ns.PASSWORD" >> "${LOK8S_BOOTSTRAP_DRYRUN_REPORT}"
    fi
    echo "apiVersion: v1"; echo "kind: ConfigMap"; echo "metadata:"; echo "  name: testcni"
  }
  export -f kustomize
  local bootstrap_dry_run=1
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  assert_line --index 0 "bootstrap dry-run: testcni: unchanged (non-repeatable)"
  assert_line --index 1 "bootstrap dry-run: second: unchanged"
}

# An entry's env: may not set lo's own variables — checked BEFORE anything
# of the entry is exported, an entry error on a dry run and a real run. The
# earlier escapes: LOK8S_BOOTSTRAP_DRYRUN=0, BOOTSTRAP_PROTECTED_ENV_NAMES="",
# bootstrap_render_dir=… (the old check ran after the export).
@test "an entry's env: may not set lo's own variables (dry run and real run)" {
  local name
  for name in LOK8S_BOOTSTRAP_DRYRUN LOK8S_BOOTSTRAP_ALLOW_GENERATORS LOK8S_BOOTSTRAP_DRYRUN_REPORT \
              BOOTSTRAP_PROTECTED_ENV_NAMES bootstrap_render_dir bootstrap_dry_run \
              PATH_SECRETS KUBECONFIG KUSTOMIZE_PLUGIN_HOME HELM_PLUGINS \
              LOK8S_INTERNAL_SECRETS_KEYS_ONLY LOK8S_INTERNAL_X \
              LOK8S_SECRETS_DISABLE LOK8S_SECRETS_NO_MINT; do
    write_cluster_spec "testcni:
      env:
        LOK8S_USER_OK: fine
        ${name}: \"0\""
    export KCALLED="${BATS_TEST_TMPDIR}/kustomize.${name}"
    kustomize() { : > "${KCALLED}"; echo "apiVersion: v1"; echo "kind: ConfigMap"; echo "metadata:"; echo "  name: x"; }
    export -f kustomize

    _dry_kubectl_stub 0
    local bootstrap_dry_run=1
    run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
    [ "${status}" -eq 2 ] || { echo "dry ${name}: rc=${status}"; return 1; }
    assert_output --partial "bootstrap: testcni: env: may not set ${name} (reserved for lo)"
    assert_output --partial "testcni: error"
    [ ! -e "${KCALLED}" ] || { echo "dry ${name}: the render ran"; return 1; }
    ! grep -q ' apply ' "${KLOG}"

    bootstrap_dry_run=0
    kubectl() { echo "kubectl $*" >> "${KLOG}"; [[ " $* " != *" -f - "* ]] || cat >/dev/null; return 0; }
    export -f kubectl
    run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
    [ "${status}" -eq 1 ] || { echo "real ${name}: rc=${status}"; return 1; }
    assert_output --partial "bootstrap: testcni: env: may not set ${name} (reserved for lo)"
    [ ! -e "${KCALLED}" ] || { echo "real ${name}: the render ran"; return 1; }
  done
}

# The dry run's render reaches kustomize with the boundary: the plugin home
# that links only the built-ins, no --enable-exec, the refusing docker and
# git first on PATH, the sentinel and the report file. --allow-generators
# keeps the real run's plugin home, flags and PATH.
@test "addons::render --dry-run renders with the boundary; --allow-generators with the real run's" {
  export KARGS="${BATS_TEST_TMPDIR}/kargs" KENV="${BATS_TEST_TMPDIR}/kenv"
  kustomize() {
    echo "$*" > "${KARGS}"
    printf 'home=%s\npath=%s\ndry=%s\nreport=%s\nallow=%s\nhelm=%s\ntmp=%s\nstore=%s\n' "${KUSTOMIZE_PLUGIN_HOME:-}" "${PATH%%:*}" \
      "${LOK8S_BOOTSTRAP_DRYRUN:-}" "${LOK8S_BOOTSTRAP_DRYRUN_REPORT:-}" "${LOK8S_BOOTSTRAP_ALLOW_GENERATORS:-}" \
      "${HELM_PLUGINS:-}" "${TMPDIR:-}" "${LOK8S_BOOTSTRAP_DRYRUN_STORE:-}" > "${KENV}"
    echo "apiVersion: v1"; echo "kind: ConfigMap"; echo "metadata:"; echo "  name: x"
  }
  export -f kustomize
  local bootstrap_dry_boundary="${BATS_TEST_TMPDIR}/boundary"
  mkdir -p "${bootstrap_dry_boundary}"
  run addons::dry_run_boundary "${bootstrap_dry_boundary}"
  assert_success
  local bootstrap_dry_run=1
  run addons::render "${ADDON_DIR}" "lo" "hetzner" ""
  assert_success
  run cat "${KARGS}"
  refute_output --partial "--enable-exec"
  assert_output --partial "--enable-alpha-plugins"
  run cat "${KENV}"
  assert_line "home=${bootstrap_dry_boundary}/plugins"
  assert_line "path=${bootstrap_dry_boundary}/bin"
  assert_line "dry=1"
  assert_line "report=${bootstrap_dry_boundary}/report"
  assert_line "allow="
  assert_line "helm=${bootstrap_dry_boundary}/helm-plugins"
  assert_line "tmp=${bootstrap_dry_boundary}/tmp"
  assert_line "store=${bootstrap_dry_boundary}/store"
  local d
  for d in plugins bin helm-plugins store tmp; do
    [ "$(stat -c %a "${bootstrap_dry_boundary}/${d}")" = "700" ] || { echo "${d} is not 0700"; return 1; }
  done
  [ -z "$(ls -A "${bootstrap_dry_boundary}/helm-plugins")" ]
  run "${bootstrap_dry_boundary}/bin/docker" run x
  assert_failure
  assert_output "lok8s dry-run: a KRM container function is not run in a dry run (pass --allow-generators to run it)"
  run "${bootstrap_dry_boundary}/bin/git" clone x
  assert_failure
  assert_output "lok8s dry-run: a remote base is not fetched in a dry run (pass --allow-generators to fetch it)"

  local bootstrap_allow_generators=1
  run addons::render "${ADDON_DIR}" "lo" "hetzner" ""
  assert_success
  run cat "${KARGS}"
  assert_output --partial "--enable-exec"
  run cat "${KENV}"
  assert_line "home=${KUSTOMIZE_PLUGIN_HOME}"
  assert_line "allow=1"
  assert_line "helm=${HELM_PLUGINS:-}"
  # The run store and TMPDIR stay the boundary's with --allow-generators too.
  assert_line "tmp=${bootstrap_dry_boundary}/tmp"
  assert_line "store=${bootstrap_dry_boundary}/store"
}

# kustomize's helmCharts pulls a chart that
# chartHome lacks into the project with `helm pull`. The dry run's helm
# refuses the pull; anything else (helm version, helm template of a vendored
# chart) runs the next helm on PATH with the same argv.
@test "the dry run's helm refuses a pull and runs the real helm otherwise" {
  local b="${BATS_TEST_TMPDIR}/boundary" real="${BATS_TEST_TMPDIR}/realbin"
  mkdir -p "${b}" "${real}"
  addons::dry_run_boundary "${b}"
  printf '#!/bin/sh\necho "real-helm $*"\n' > "${real}/helm"; chmod +x "${real}/helm"
  PATH="${b}/bin:${real}:${PATH}" run "${b}/bin/helm" pull oci://charts.example/app --untar --untardir charts
  assert_failure
  assert_output "lok8s dry-run: helmCharts needs --allow-generators in a dry run (helm pull writes the chart into the project)"
  PATH="${b}/bin:${real}:${PATH}" run "${b}/bin/helm" version --short
  assert_success
  assert_output "real-helm version --short"
  PATH="${b}/bin:${real}:${PATH}" run "${b}/bin/helm" template app charts/app-1.0.0/app --values v.yaml
  assert_success
  assert_output "real-helm template app charts/app-1.0.0/app --values v.yaml"
}

# A Secret plugin that predates the dry run (no `--capabilities`) would write
# the secrets store: the dry run refuses it before anything renders (rc 2).
@test "bootstrap::apply --dry-run refuses a Secret plugin without the dry-run capability" {
  write_cluster_spec "testcni"
  _dry_kubectl_stub 0
  local plugin="${KUSTOMIZE_PLUGIN_HOME}/secrets.lok8s.dev/v1/secret/Secret"
  mkdir -p "$(dirname "${plugin}")"
  printf '#!/bin/sh\nexit 1\n' > "${plugin}"; chmod +x "${plugin}"
  local bootstrap_dry_run=1
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  [ "${status}" -eq 2 ]
  assert_output --partial "does not support a dry run (it would write the secrets store)"
  refute_output --partial "01-testcni"
  printf '#!/bin/sh\necho dry-run\n' > "${plugin}"
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  assert_output --partial "testcni: unchanged"
}

# The check of the Secret plugin runs the plugin that the render runs (the
# boundary's plugins/), with the environment of a dry-run render, and so that
# no plugin version can do anything with it: in an empty directory of the
# boundary that is removed after, with an empty stdin, PATH_SECRETS at a path
# that does not exist, the store-free switch on and the keys-only setting off
# (Go: TestDryRunBoundaryChecksThePluginAsTheRenderRunsIt). The caller's
# directory, stdin, store and settings do not reach it.
@test "the dry run checks the Secret plugin as the render runs it, not in the caller's directory" {
  local b="${BATS_TEST_TMPDIR}/boundary" caller="${BATS_TEST_TMPDIR}/caller"
  local plugin="${KUSTOMIZE_PLUGIN_HOME}/secrets.lok8s.dev/v1/secret/Secret" probe
  export PROBE_LOG="${BATS_TEST_TMPDIR}/probe.log"
  mkdir -p "${b}" "${caller}" "$(dirname "${plugin}")"
  : > "${caller}/spec.yaml"
  cat > "${plugin}" <<'SH'
#!/bin/sh
{
  echo "self=$0"
  echo "pwd=$(pwd -P)"
  echo "entries=$(ls -A | wc -l | tr -d ' ')"
  echo "stdin=$(wc -c | tr -d ' ')"
  echo "PATH_SECRETS=${PATH_SECRETS-<unset>}"
  if [ -e "${PATH_SECRETS:-/nonexistent-store}" ]; then echo store=exists; else echo store=absent; fi
  echo "DISABLE=${LOK8S_SECRETS_DISABLE-<unset>}"
  echo "KEYS_ONLY=${LOK8S_INTERNAL_SECRETS_KEYS_ONLY-<unset>}"
  echo "DRYRUN=${LOK8S_BOOTSTRAP_DRYRUN-<unset>}"
  echo "HOME=${KUSTOMIZE_PLUGIN_HOME-<unset>}"
  echo "PATH0=${PATH%%:*}"
  echo "TMPDIR=${TMPDIR-<unset>}"
  echo "STORE=${LOK8S_BOOTSTRAP_DRYRUN_STORE-<unset>}"
  echo "HELMP=${HELM_PLUGINS-<unset>}"
  echo "REPORT=${LOK8S_BOOTSTRAP_DRYRUN_REPORT-<unset>}"
} > "${PROBE_LOG}"
echo dry-run
SH
  chmod +x "${plugin}"
  mkdir -p "${BATS_TEST_TMPDIR}/caller-store"
  cd "${caller}"
  PATH_SECRETS="${BATS_TEST_TMPDIR}/caller-store" LOK8S_SECRETS_DISABLE= LOK8S_INTERNAL_SECRETS_KEYS_ONLY=1 \
    run addons::dry_run_boundary "${b}" <<<"caller input"
  assert_success
  probe="$(sed -n 's/^pwd=//p' "${PROBE_LOG}")"
  [[ "$(dirname "${probe}")" == "$(cd "${b}" && pwd -P)" && "$(basename "${probe}")" == probe-* ]]
  [ ! -e "${probe}" ]
  run cat "${PROBE_LOG}"
  assert_line "self=${b}/plugins/secrets.lok8s.dev/v1/secret/Secret"
  assert_line "entries=0"
  assert_line "stdin=0"
  assert_line "PATH_SECRETS=${b}/$(basename "${probe}")/store"
  assert_line "store=absent"
  assert_line "DISABLE=1"
  assert_line "KEYS_ONLY=0"
  assert_line "DRYRUN=1"
  assert_line "HOME=${b}/plugins"
  assert_line "PATH0=${b}/bin"
  assert_line "TMPDIR=${b}/tmp"
  assert_line "STORE=${b}/store"
  assert_line "HELMP=${b}/helm-plugins"
  assert_line "REPORT=${b}/report"
}

# The check passes only on a plugin that exits 0 and prints the line
# "dry-run" exactly, as the keys-only probe reads its line (Go:
# TestDryRunBoundaryReadsTheCapabilityLineExactly, the same cases).
@test "the dry run's plugin check reads the dry-run line exactly and needs exit 0" {
  local plugin="${KUSTOMIZE_PLUGIN_HOME}/secrets.lok8s.dev/v1/secret/Secret" n=0 out rc want
  mkdir -p "$(dirname "${plugin}")"
  while IFS='|' read -r out rc want; do
    n=$(( n + 1 ))
    printf '#!/bin/sh\nprintf '"'"'%s'"'"'\nexit %s\n' "${out}" "${rc}" > "${plugin}"
    chmod +x "${plugin}"
    mkdir -p "${BATS_TEST_TMPDIR}/b${n}"
    run addons::dry_run_boundary "${BATS_TEST_TMPDIR}/b${n}"
    case "${want}" in
      ok) [ "${status}" -eq 0 ] || { echo "case [${out}] exit ${rc}: refused: ${output}"; return 1; } ;;
      *) [[ "${status}" -eq 1 && "${output}" == *"does not support a dry run"* ]] || {
           echo "case [${out}] exit ${rc}: status ${status}, want the refusal: ${output}"; return 1; } ;;
    esac
  done <<'CASES'
dry-run\n|0|ok
keys-only\ndry-run\nother\n|0|ok
dry-run\n|1|refused
dry-run \n|0|refused
 dry-run\n|0|refused
dry-run\r\n|0|refused
dry-runs\n|0|refused
no dry-run\n|0|refused
|0|refused
CASES
  [ "${n}" -eq 9 ]
}

# A relative plugin home would make the boundary's links not resolve, and
# the check would not run: the dry run refuses the home first, before the
# plugin runs (Go: TestDryRunBoundaryRefusesARelativePluginHome).
@test "the dry run refuses a relative plugin home before it runs the plugin" {
  local b="${BATS_TEST_TMPDIR}/boundary" home="${BATS_TEST_TMPDIR}/rel/.kustomize"
  mkdir -p "${b}" "${home}/secrets.lok8s.dev/v1/secret"
  printf '#!/bin/sh\ntouch "%s"\necho dry-run\n' "${BATS_TEST_TMPDIR}/ran" > "${home}/secrets.lok8s.dev/v1/secret/Secret"
  chmod +x "${home}/secrets.lok8s.dev/v1/secret/Secret"
  cd "${BATS_TEST_TMPDIR}"
  KUSTOMIZE_PLUGIN_HOME="rel/.kustomize" run addons::dry_run_boundary "${b}"
  assert_failure
  assert_output --partial "bootstrap dry-run: the kustomize plugin home rel/.kustomize is a relative path, so the dry run's links to its plugins would not resolve — set KUSTOMIZE_PLUGIN_HOME to an absolute path"
  [ ! -e "${BATS_TEST_TMPDIR}/ran" ]
}

# A ".." after a symlinked directory in the plugin home: the boundary links
# and checks the plugin of the clean home, the home that the no-mint check
# probes, not the plugin next to the target of the link (Go: filepath.Join
# in DryRunBoundary.build cleans the path).
@test "the dry run links the plugin of the clean home when a .. follows a symlink" {
  local b="${BATS_TEST_TMPDIR}/boundary" t="${BATS_TEST_TMPDIR}/h" rel="secrets.lok8s.dev/v1/secret/Secret"
  mkdir -p "${b}" "${t}/real/sub" "${t}/home/${rel%/*}" "${t}/real/home/${rel%/*}"
  ln -s "${t}/real/sub" "${t}/link"
  printf '#!/bin/sh\ntouch "%s"\necho dry-run\n' "${t}/ran-clean" > "${t}/home/${rel}"
  printf '#!/bin/sh\ntouch "%s"\necho dry-run\n' "${t}/ran-other" > "${t}/real/home/${rel}"
  chmod +x "${t}/home/${rel}" "${t}/real/home/${rel}"
  KUSTOMIZE_PLUGIN_HOME="${t}/link/../home" run addons::dry_run_boundary "${b}"
  assert_success
  [ "$(readlink "${b}/plugins/${rel}")" = "${t}/home/${rel}" ]
  [ -e "${t}/ran-clean" ]
  [ ! -e "${t}/ran-other" ]
}

# With a Secret plugin in the project, a link of the boundary that does not
# resolve is refused, not skipped (Go:
# TestDryRunBoundaryRefusesAPluginLinkThatDoesNotResolve).
@test "the dry run refuses a link to the Secret plugin that does not resolve" {
  local b="${BATS_TEST_TMPDIR}/boundary" plugin="${KUSTOMIZE_PLUGIN_HOME}/secrets.lok8s.dev/v1/secret/Secret"
  mkdir -p "${b}" "$(dirname "${plugin}")"
  printf '#!/bin/sh\necho dry-run\n' > "${plugin}"
  chmod +x "${plugin}"
  ln() { command ln -s "${BATS_TEST_TMPDIR}/gone" "${@: -1}"; }
  run addons::dry_run_boundary "${b}"
  unset -f ln
  assert_failure
  assert_output --partial "bootstrap dry-run: the dry run's link to the Secret plugin "
  assert_output --partial "/secrets.lok8s.dev/v1/secret/Secret does not resolve, so the dry run cannot check the plugin"
  refute_output --partial "does not support a dry run"
}

# A probe directory that cannot be made has its own message, the same as in
# Go (TestDryRunBoundaryNamesAProbeDirectoryItCannotMake).
@test "the dry run names a probe directory that it cannot make" {
  local b="${BATS_TEST_TMPDIR}/boundary" plugin="${KUSTOMIZE_PLUGIN_HOME}/secrets.lok8s.dev/v1/secret/Secret"
  mkdir -p "${b}" "$(dirname "${plugin}")"
  printf '#!/bin/sh\necho dry-run\n' > "${plugin}"
  chmod +x "${plugin}"
  mktemp() {
    if [[ "${*: -1}" == */probe-XXXXXX ]]; then echo "mktemp: no room for it" >&2; return 1; fi
    command mktemp "$@"
  }
  run addons::dry_run_boundary "${b}"
  unset -f mktemp
  assert_failure
  assert_output --partial "bootstrap dry-run: cannot make a directory for the check of the Secret plugin "
  assert_output --partial "/secrets.lok8s.dev/v1/secret/Secret: mktemp: no room for it"
  refute_output --partial "does not support a dry run"
}

# _dry_slow_plugin <plugin> <dir> <on-signal>: a Secret plugin that records
# its pid and its parent's pid in <dir>/pid and <dir>/ppid, then runs for
# about 4 s and touches <dir>/ended (a plugin that the check stopped never
# does). <on-signal> is its INT and TERM trap ("" ignores them). It closes
# fd 3: bats waits for every process that holds it.
_dry_slow_plugin() {
  mkdir -p "$(dirname "${1}")"
  printf '#!/bin/sh\nexec 3>&-\ntrap '"'"'%s'"'"' INT TERM\necho $$ > "%s/pid"\necho $PPID > "%s/ppid"\ni=0\nwhile [ "$i" -lt 40 ]; do sleep 0.1; i=$((i + 1)); done\ntouch "%s/ended"\necho dry-run\n' \
    "${3}" "${2}" "${2}" "${2}" > "${1}"
  chmod +x "${1}"
}

# _dry_now_ms: the time in ms, from EPOCHREALTIME (bash 5: seconds and
# microseconds), else from date +%s%N (GNU date). BSD date (macOS) has no
# %N: a test that reads the time starts with _dry_need_clock, which skips
# it where neither gives the time.
_dry_now_ms() {
  if [[ -n "${EPOCHREALTIME:-}" ]]; then
    local _t="${EPOCHREALTIME//[!0-9]/}"
    echo $(( _t / 1000 ))
  else
    echo $(( $(date +%s%N) / 1000000 ))
  fi
}
_dry_need_clock() {
  [[ -n "${EPOCHREALTIME:-}" || "$(date +%N)" =~ ^[0-9]+$ ]] \
    || skip "no clock in ms: this test needs bash 5 (EPOCHREALTIME) or a date with %N"
}

# _dry_plugin_stopped <dir> <start-ms>: fails if the plugin of
# _dry_slow_plugin still runs, or if it ran to its end. It waits until the
# plugin would have ended (4.5 s after <start-ms>).
_dry_plugin_stopped() {
  local _pid _left
  _pid=$(<"${1}/pid") || { echo "the plugin did not start"; return 1; }
  if kill -0 "${_pid}" 2>/dev/null; then
    echo "the plugin (pid ${_pid}) still runs after the check returned"
    return 1
  fi
  _left=$(( ${2} + 4500 - $(_dry_now_ms) ))
  (( _left <= 0 )) || sleep "$(( _left / 1000 )).$(printf '%03d' $(( _left % 1000 )))"
  [[ ! -e "${1}/ended" ]] || { echo "the plugin ran to its end: the check did not stop it"; return 1; }
}

# The check has a time limit (Go: TestDryRunBoundaryBoundsTheCheck). At
# _ADDONS_DRYRUN_CHECK_TIMEOUT the plugin gets TERM and has
# _ADDONS_DRYRUN_CHECK_GRACE to end: a plugin that cleans up in that time
# finishes its cleanup, and is still refused (it did not end in time). A
# plugin that ignores TERM gets KILL at the end of the grace, not before.
# In both cases the plugin does not run on after the check.
@test "the dry run's plugin check has a time limit: TERM, the grace, then KILL" {
  _dry_need_clock
  local plugin="${KUSTOMIZE_PLUGIN_HOME}/secrets.lok8s.dev/v1/secret/Secret" m="${BATS_TEST_TMPDIR}/m1" start took
  _ADDONS_DRYRUN_CHECK_TIMEOUT=1
  _ADDONS_DRYRUN_CHECK_GRACE=1
  mkdir -p "${m}" "${BATS_TEST_TMPDIR}/b1"
  _dry_slow_plugin "${plugin}" "${m}" ""
  start=$(_dry_now_ms)
  run addons::dry_run_boundary "${BATS_TEST_TMPDIR}/b1"
  took=$(( $(_dry_now_ms) - start ))
  assert_failure
  assert_output --partial "/secrets.lok8s.dev/v1/secret/Secret did not end in 1 s"
  (( took >= 1800 && took <= 3500 )) || { echo "the check took ${took} ms, want about 2000 (the limit, then the whole grace)"; return 1; }
  _dry_plugin_stopped "${m}" "${start}"
  [ -z "$(ls -A "${BATS_TEST_TMPDIR}/b1" | grep -E '^(probe|check)-')" ] || { echo "files of the check are left: $(ls -A "${BATS_TEST_TMPDIR}/b1")"; return 1; }

  m="${BATS_TEST_TMPDIR}/m2"
  mkdir -p "${m}" "${BATS_TEST_TMPDIR}/b2"
  _dry_slow_plugin "${plugin}" "${m}" "sleep 0.2; touch \"${m}/cleaned\"; echo dry-run; exit 0"
  start=$(_dry_now_ms)
  run addons::dry_run_boundary "${BATS_TEST_TMPDIR}/b2"
  assert_failure
  assert_output --partial "/secrets.lok8s.dev/v1/secret/Secret did not end in 1 s"
  [ -e "${m}/cleaned" ] || { echo "the plugin did not finish its cleanup: it got no grace"; return 1; }
  _dry_plugin_stopped "${m}" "${start}"
}

# On INT (Ctrl-C) or TERM to lo the check stops the plugin as at the time
# limit: TERM, then KILL after the grace (addons::_check_stop; Go: a cancel
# of the caller, TestDryRunBoundaryStopsThePluginOnACancel). The INT goes
# to the process group of lo's shell, as a terminal sends Ctrl-C; the TERM
# goes to lo's shell only (kill <pid of lo>), which sends TERM to the check.
@test "the dry run's plugin check stops a plugin that ignores TERM when lo gets INT or TERM" {
  _dry_need_clock
  local plugin="${KUSTOMIZE_PLUGIN_HOME}/secrets.lok8s.dev/v1/secret/Secret" sig m b start sent took job to i
  _ADDONS_DRYRUN_CHECK_GRACE=1
  for sig in INT TERM; do
    m="${BATS_TEST_TMPDIR}/m-${sig}" b="${BATS_TEST_TMPDIR}/b-${sig}"
    mkdir -p "${m}" "${b}"
    _dry_slow_plugin "${plugin}" "${m}" ""
    start=$(_dry_now_ms)
    # Job control on: without it, a background job of a script ignores INT.
    # The job is lo's shell, in a process group of its own.
    set -m
    addons::dry_run_boundary "${b}" >"${b}.out" 2>&1 3>&- &
    job=$!
    set +m
    for (( i = 0; i < 100; i++ )); do [[ -s "${m}/ppid" ]] && break; sleep 0.05; done
    [[ -s "${m}/ppid" ]] || { echo "${sig}: the plugin did not start"; return 1; }
    to="${job}"
    [[ "${sig}" != INT ]] || to="-${job}"
    kill -"${sig}" -- "${to}"
    sent=$(_dry_now_ms)
    wait "${job}" || true
    took=$(( $(_dry_now_ms) - sent ))
    (( took >= 800 && took <= 2500 )) || { echo "${sig}: the check took ${took} ms after the signal, want about 1000 (the grace)"; return 1; }
    _dry_plugin_stopped "${m}" "${start}" || { echo "(after ${sig})"; return 1; }
  done
}

# A signal that comes before the check keeps the pid of the plugin, or of
# the watchdog, is only noted until it keeps both. Then it stops the check
# as at any other time, so neither runs on. A forced delay holds each
# window open (_ADDONS_DRYRUN_CHECK_TEST_DELAY_PLUGIN, _WATCHDOG; empty in
# a normal run). A watchdog that ran on would send USR1 at
# _ADDONS_DRYRUN_CHECK_TIMEOUT (3 s), and the test looks after 4.5 s: the
# stop ends the watchdog with its lines, and the watchdog sends at most the
# USR2 of the grace. Go has no such window: exec.Cmd.Start returns with the
# process.
@test "the dry run's plugin check stops the plugin and the watchdog on a TERM before it keeps their pids" {
  _dry_need_clock
  local plugin="${KUSTOMIZE_PLUGIN_HOME}/secrets.lok8s.dev/v1/secret/Secret" window m b log start sent took job rc i
  _ADDONS_DRYRUN_CHECK_TIMEOUT=3
  _ADDONS_DRYRUN_CHECK_GRACE=1
  kill() { printf '%s\n' "$*" >> "${log}"; builtin kill "$@"; }
  for window in plugin watchdog; do
    m="${BATS_TEST_TMPDIR}/m-${window}" b="${BATS_TEST_TMPDIR}/b-${window}" log="${BATS_TEST_TMPDIR}/kills-${window}"
    mkdir -p "${m}" "${b}"
    : > "${log}"
    if [[ "${window}" == plugin ]]; then
      _ADDONS_DRYRUN_CHECK_TEST_DELAY_PLUGIN=1.5 _ADDONS_DRYRUN_CHECK_TEST_DELAY_WATCHDOG=""
    else
      _ADDONS_DRYRUN_CHECK_TEST_DELAY_PLUGIN="" _ADDONS_DRYRUN_CHECK_TEST_DELAY_WATCHDOG=1.5
    fi
    _dry_slow_plugin "${plugin}" "${m}" ""
    start=$(_dry_now_ms)
    addons::dry_run_boundary "${b}" >"${b}.out" 2>&1 3>&- &
    job=$!
    for (( i = 0; i < 100; i++ )); do [[ -s "${m}/ppid" ]] && break; sleep 0.05; done
    [[ -s "${m}/ppid" ]] || { echo "${window}: the plugin did not start"; return 1; }
    # 0.3 s into the delay of 1.5 s: the window is open.
    sleep 0.3
    builtin kill -TERM "$(<"${m}/ppid")"
    sent=$(_dry_now_ms)
    rc=0
    wait "${job}" 2>/dev/null || rc=$?
    took=$(( $(_dry_now_ms) - sent ))
    (( rc != 0 )) || { unset -f kill; echo "${window}: the check passed after TERM: $(<"${b}.out")"; return 1; }
    # The rest of the delay, then the grace (the plugin ignores TERM). The
    # floor is above the grace alone (about 1000 ms): a stop that does not
    # wait for the end of the window takes only the grace.
    (( took >= 1600 && took <= 3500 )) || { echo "${window}: the check took ${took} ms after TERM, want the rest of the delay and then the grace (about 2200)"; return 1; }
    _dry_plugin_stopped "${m}" "${start}" || { unset -f kill; echo "(TERM in the ${window} window)"; return 1; }
    [ -z "$(ls -A "${b}" | grep -E '^(probe|check)-')" ] || { unset -f kill; echo "${window}: a file of the check is in the boundary: $(ls -A "${b}")"; return 1; }
    ! grep -q -- "^-USR1 " "${log}" || { unset -f kill; echo "${window}: a watchdog ran on to the time limit: $(tr '\n' ' ' < "${log}")"; return 1; }
  done
  unset -f kill
}

# After the check's wait the plugin is reaped, and its pid can be another
# process's: a stop sends no signal to a job of the check that has ended,
# waited for or not (addons::_running_job). A plugin that runs gets TERM,
# and the watchdog gets no signal: the stop writes "stop", then "end", on
# the FIFO. After the time limit sent TERM already (<past> 1), the stop
# sends none. The stops run with set -e on, as in a trap of the check. They
# run in a job of their own (set -m) with a time limit: a stop that does not
# return fails the test, and a KILL to the job's group leaves no process
# behind.
@test "the dry run's plugin check sends no signal to a job of its own that has ended" {
  local log="${BATS_TEST_TMPDIR}/kills" fifo="${BATS_TEST_TMPDIR}/tick" got="${BATS_TEST_TMPDIR}/lines" sub i
  : > "${log}"
  mkfifo "${fifo}"
  set -m
  (
    kill() { printf '%s\n' "$*" >> "${log}"; builtin kill "$@"; }
    exec {tick}<>"${fifo}"
    sleep 0.1 3>&- &
    waited=$!
    sleep 0.1 3>&- &
    ended=$!
    wait "${waited}"
    # The shell reaps the other one when it ends, with no wait.
    sleep 0.5
    addons::_check_stop "${waited}" "${ended}" "${tick}" 0
    [[ ! -s "${log}" ]] || { echo "a stop sent a signal to a job that had ended: $(<"${log}")"; exit 1; }
    read -r -t 1 -u "${tick}" l1 && read -r -t 1 -u "${tick}" l2 || { echo "the stop wrote no two lines on the FIFO"; exit 1; }
    [[ "${l1} ${l2}" == "stop end" ]] || { echo "the stop wrote '${l1} ${l2}' on the FIFO, want 'stop end'"; exit 1; }
    sleep 5 3>&- &
    running=$!
    ( read -r -u "${tick}" l1; read -r -u "${tick}" l2; printf '%s %s\n' "${l1}" "${l2}" > "${got}" ) 3>&- &
    watchdog=$!
    addons::_check_stop "${running}" "${watchdog}" "${tick}" 0
    [[ "$(<"${log}")" == "-TERM ${running}" ]] || { echo "a stop sent '$(<"${log}")', want only TERM to the running plugin ${running}"; exit 1; }
    [[ "$(<"${got}")" == "stop end" ]] || { echo "the watchdog read '$(<"${got}")', want 'stop end'"; exit 1; }
    : > "${log}"
    sleep 0.5 3>&- &
    running=$!
    ( read -r -u "${tick}" l1; read -r -u "${tick}" l2 ) 3>&- &
    watchdog=$!
    addons::_check_stop "${running}" "${watchdog}" "${tick}" 1
    [[ ! -s "${log}" ]] || { echo "a stop after the time limit's TERM sent '$(<"${log}")', want no signal"; exit 1; }
  ) 3>&- &
  sub=$!
  set +m
  for (( i = 0; i < 100; i++ )); do kill -0 "${sub}" 2>/dev/null || break; sleep 0.1; done
  if kill -0 "${sub}" 2>/dev/null; then
    kill -KILL -- -"${sub}" 2>/dev/null || true
    wait "${sub}" 2>/dev/null || true
    echo "a stop did not return in 10 s; signals from the stops: $(tr '\n' ' ' < "${log}")"
    return 1
  fi
  wait "${sub}" || return 1
}

# The stop runs in a trap, where set -e applies (as in lo: set -euo
# pipefail). A plugin that fails after TERM (here: exit 1, 0.3 s later)
# makes the stop's wait fail. The stop must still stop its grace timer, or
# the timer sends KILL to the plugin's pid after the grace, when the pid is
# no longer the plugin's. A plugin that TERM ends at once ("-": the default
# action) gets no KILL either. The stop ends the watchdog with the line
# "end" when the plugin ends, so the check does not wait out the grace (2 s),
# and the watchdog sends no signal to the check after it (no USR1, no USR2).
@test "the dry run's plugin check stops its grace timer when the plugin ends on TERM" {
  _dry_need_clock
  local plugin="${KUSTOMIZE_PLUGIN_HOME}/secrets.lok8s.dev/v1/secret/Secret" on m b log job rc i p sent took n=0
  _ADDONS_DRYRUN_CHECK_GRACE=2
  for on in "-" "sleep 0.3; exit 1"; do
    n=$(( n + 1 )) m="${BATS_TEST_TMPDIR}/m${n}" b="${BATS_TEST_TMPDIR}/b${n}" log="${BATS_TEST_TMPDIR}/kills${n}"
    mkdir -p "${m}" "${b}"
    : > "${log}"
    _dry_slow_plugin "${plugin}" "${m}" "${on}"
    kill() { printf '%s\n' "$*" >> "${log}"; builtin kill "$@"; }
    addons::dry_run_boundary "${b}" >"${b}.out" 2>&1 3>&- &
    job=$!
    for (( i = 0; i < 100; i++ )); do [[ -s "${m}/ppid" ]] && break; sleep 0.05; done
    [[ -s "${m}/ppid" ]] || { unset -f kill; echo "the plugin did not start (on TERM: ${on})"; return 1; }
    builtin kill -TERM "$(<"${m}/ppid")"
    sent=$(_dry_now_ms)
    rc=0
    wait "${job}" 2>/dev/null || rc=$?
    took=$(( $(_dry_now_ms) - sent ))
    # Past the grace: a timer that ran on has sent its KILL by now.
    sleep 2.5
    unset -f kill
    (( rc != 0 )) || { echo "the check passed after TERM (on TERM: ${on})"; return 1; }
    (( took <= 1500 )) || { echo "the check ended ${took} ms after TERM (on TERM: ${on}): it waited out the grace"; return 1; }
    p=$(<"${m}/pid")
    grep -qx -- "-TERM ${p}" "${log}" || { echo "the plugin got no TERM (on TERM: ${on}): $(tr '\n' ' ' < "${log}")"; return 1; }
    ! grep -qx -- "-KILL ${p}" "${log}" || { echo "the grace timer sent KILL to ${p} after the plugin ended (on TERM: ${on}): $(tr '\n' ' ' < "${log}")"; return 1; }
    ! grep -qE -- "^-USR[12] " "${log}" || { echo "the watchdog signalled the check after the plugin ended (on TERM: ${on}): $(tr '\n' ' ' < "${log}")"; return 1; }
  done
}

# A second signal during a stop does nothing: the stop that runs ends the
# check within the grace. Without that, bash runs a second stop inside the
# first (between its commands), and the plugin gets TERM twice.
@test "the dry run's plugin check runs one stop when a second signal comes during it" {
  _dry_need_clock
  local plugin="${KUSTOMIZE_PLUGIN_HOME}/secrets.lok8s.dev/v1/secret/Secret" m="${BATS_TEST_TMPDIR}/m" b="${BATS_TEST_TMPDIR}/b" log="${BATS_TEST_TMPDIR}/kills" start job rc sub n i
  _ADDONS_DRYRUN_CHECK_GRACE=1
  mkdir -p "${m}" "${b}"
  : > "${log}"
  _dry_slow_plugin "${plugin}" "${m}" ""
  kill() { printf '%s\n' "$*" >> "${log}"; builtin kill "$@"; }
  start=$(_dry_now_ms)
  addons::dry_run_boundary "${b}" >"${b}.out" 2>&1 3>&- &
  job=$!
  for (( i = 0; i < 100; i++ )); do [[ -s "${m}/ppid" ]] && break; sleep 0.05; done
  [[ -s "${m}/ppid" ]] || { unset -f kill; echo "the plugin did not start"; return 1; }
  sub=$(<"${m}/ppid")
  builtin kill -TERM "${sub}"
  sleep 0.3
  builtin kill -TERM "${sub}"
  rc=0
  wait "${job}" 2>/dev/null || rc=$?
  unset -f kill
  (( rc != 0 )) || { echo "the check passed after TERM"; return 1; }
  n=$(grep -cx -- "-TERM $(<"${m}/pid")" "${log}" || true)
  [[ "${n}" == 1 ]] || { echo "the plugin got TERM ${n} times from the check, want once: $(tr '\n' ' ' < "${log}")"; return 1; }
  _dry_plugin_stopped "${m}" "${start}" || { echo "check rc ${rc}; the plugin is $(<"${m}/pid"); signals from the check: $(tr '\n' ' ' < "${log}")"; return 1; }
}

# A plugin that ends in time gets no signal, and neither does anything else:
# the check ends its watchdog with the line "end" on the FIFO, not with a
# TERM (on bash 5.2 a TERM to the watchdog could be lost, and the watchdog
# then sent TERM to the plugin's pid at the time limit). The check runs 5
# times; the last run is in the test's own shell (not in `run`), so that the
# test can read the shell's descriptors after it. Where /proc gives the
# descriptors (Linux), neither the plugin nor lo's shell after the check
# holds the FIFO. No file of the check is left in the boundary.
@test "the dry run's plugin check sends no signal when the plugin ends in time" {
  local plugin="${KUSTOMIZE_PLUGIN_HOME}/secrets.lok8s.dev/v1/secret/Secret" log="${BATS_TEST_TMPDIR}/kills" fds="${BATS_TEST_TMPDIR}/fds" n fd
  _ADDONS_DRYRUN_CHECK_TIMEOUT=5
  _ADDONS_DRYRUN_CHECK_GRACE=1
  mkdir -p "$(dirname "${plugin}")"
  printf '#!/bin/sh\nexec 3>&-\nif [ -d /proc/$$/fd ]; then for f in /proc/$$/fd/*; do readlink "$f"; done >> "%s"; fi\necho dry-run\n' "${fds}" > "${plugin}"
  chmod +x "${plugin}"
  : > "${log}"
  kill() { printf '%s %s\n' "${BASHPID}" "$*" >> "${log}"; builtin kill "$@"; }
  for n in 1 2 3 4; do
    mkdir -p "${BATS_TEST_TMPDIR}/b${n}"
    run addons::dry_run_boundary "${BATS_TEST_TMPDIR}/b${n}"
    [ "${status}" -eq 0 ] || { unset -f kill; echo "run ${n}: the check failed: ${output}"; return 1; }
  done
  mkdir -p "${BATS_TEST_TMPDIR}/b5"
  addons::dry_run_boundary "${BATS_TEST_TMPDIR}/b5" >"${BATS_TEST_TMPDIR}/b5.out" 2>&1 \
    || { unset -f kill; echo "run 5: the check failed: $(<"${BATS_TEST_TMPDIR}/b5.out")"; return 1; }
  unset -f kill
  [[ ! -s "${log}" ]] || { echo "the check sent signals: $(tr '\n' ' ' < "${log}")"; return 1; }
  for n in 1 2 3 4 5; do
    [ -z "$(ls -A "${BATS_TEST_TMPDIR}/b${n}" | grep -E '^(probe|check)-')" ] \
      || { echo "run ${n}: a file of the check is left in the boundary: $(ls -A "${BATS_TEST_TMPDIR}/b${n}")"; return 1; }
  done
  if [[ -d "/proc/${BASHPID}/fd" ]]; then
    [[ -s "${fds}" ]] || { echo "the plugin did not list its descriptors"; return 1; }
    ! grep -q -- "check-tick-" "${fds}" || { echo "the plugin got the FIFO: $(grep -- check-tick- "${fds}" | tr '\n' ' ')"; return 1; }
    for fd in "/proc/${BASHPID}/fd/"*; do
      [[ "$(readlink "${fd}" 2>/dev/null || true)" != *check-tick-* ]] || { echo "lo's shell holds the FIFO after the check: ${fd}"; return 1; }
    done
  fi
}

# Only the check sends a signal to the plugin: at the time limit the
# watchdog sends USR1 and, at the end of the grace, USR2 to the check, and
# the check sends TERM and KILL to a plugin that is still its running job.
# A plugin that ignores TERM stands for a TERM that bash lost.
@test "the dry run's plugin check sends the time limit's TERM and KILL from the check" {
  _dry_need_clock
  local plugin="${KUSTOMIZE_PLUGIN_HOME}/secrets.lok8s.dev/v1/secret/Secret" m="${BATS_TEST_TMPDIR}/m" b="${BATS_TEST_TMPDIR}/b" log="${BATS_TEST_TMPDIR}/kills" start pid sub
  _ADDONS_DRYRUN_CHECK_TIMEOUT=1
  _ADDONS_DRYRUN_CHECK_GRACE=1
  mkdir -p "${m}" "${b}"
  : > "${log}"
  _dry_slow_plugin "${plugin}" "${m}" ""
  kill() { printf '%s %s\n' "${BASHPID}" "$*" >> "${log}"; builtin kill "$@"; }
  start=$(_dry_now_ms)
  run addons::dry_run_boundary "${b}"
  unset -f kill
  assert_failure
  assert_output --partial "/secrets.lok8s.dev/v1/secret/Secret did not end in 1 s"
  pid=$(<"${m}/pid") sub=$(<"${m}/ppid")
  grep -qx -- "${sub} -TERM ${pid}" "${log}" && grep -qx -- "${sub} -KILL ${pid}" "${log}" \
    || { echo "the check (${sub}) did not send TERM and KILL to the plugin (${pid}): $(tr '\n' ' ' < "${log}")"; return 1; }
  ! grep -E -- " -[A-Z0-9]+ ${pid}\$" "${log}" | grep -qv -- "^${sub} " \
    || { echo "another process sent a signal to the plugin: $(tr '\n' ' ' < "${log}")"; return 1; }
  _dry_plugin_stopped "${m}" "${start}"
}

# A stop sends TERM to the plugin first, and no signal to the watchdog: it
# writes "stop" on the FIFO, and the watchdog's USR2 at the end of the
# grace makes the check send KILL to a plugin that ignores TERM. Every
# signal goes to the plugin or to the check, and the watchdog sends no USR1
# (the stop came before the time limit).
# The test reads the first signal that goes to the plugin, not the first
# line of the log. The test waits only until the plugin runs, so its TERM
# can come before the check sets its stop traps. The check then only notes
# the TERM, and when the traps are set, it sends the TERM again to itself
# (addons::dry_run_boundary). That TERM runs the stop, which sends TERM to
# the plugin. So one TERM of the check to itself can come before the TERM
# to the plugin, and no other signal can.
@test "the dry run's plugin check stop sends TERM to the plugin first and no signal to the watchdog" {
  _dry_need_clock
  local plugin="${KUSTOMIZE_PLUGIN_HOME}/secrets.lok8s.dev/v1/secret/Secret" m="${BATS_TEST_TMPDIR}/m" b="${BATS_TEST_TMPDIR}/b" log="${BATS_TEST_TMPDIR}/kills" start job rc pid sub i first
  _ADDONS_DRYRUN_CHECK_GRACE=1
  mkdir -p "${m}" "${b}"
  : > "${log}"
  _dry_slow_plugin "${plugin}" "${m}" ""
  kill() { printf '%s %s\n' "${BASHPID}" "$*" >> "${log}"; builtin kill "$@"; }
  start=$(_dry_now_ms)
  addons::dry_run_boundary "${b}" >"${b}.out" 2>&1 3>&- &
  job=$!
  for (( i = 0; i < 100; i++ )); do [[ -s "${m}/ppid" ]] && break; sleep 0.05; done
  [[ -s "${m}/ppid" ]] || { unset -f kill; echo "the plugin did not start"; return 1; }
  pid=$(<"${m}/pid") sub=$(<"${m}/ppid")
  builtin kill -TERM "${sub}"
  rc=0
  wait "${job}" 2>/dev/null || rc=$?
  unset -f kill
  (( rc == 143 )) || { echo "the check returned ${rc}, want 143: $(<"${b}.out")"; return 1; }
  first=$(awk -v p="${pid}" '$3 == p { print; exit }' "${log}")
  [[ "${first}" == "${sub} -TERM ${pid}" ]] || { echo "the stop's first signal to the plugin is not TERM from the check: $(tr '\n' ' ' < "${log}")"; return 1; }
  ! awk -v p="${pid}" -v s="${sub}" '$3 == p { exit } { n++; if ($0 != s " -TERM " s) bad = 1 } END { exit !(bad || n > 1) }' "${log}" \
    || { echo "a signal other than one TERM of the check to itself came before the TERM to the plugin: $(tr '\n' ' ' < "${log}")"; return 1; }
  grep -qx -- "${sub} -KILL ${pid}" "${log}" || { echo "the check sent no KILL after the grace: $(tr '\n' ' ' < "${log}")"; return 1; }
  ! awk -v p="${pid}" -v s="${sub}" '$3 != p && $3 != s { bad = 1 } END { exit !bad }' "${log}" \
    || { echo "a signal went to a process that is neither the plugin nor the check (the watchdog): $(tr '\n' ' ' < "${log}")"; return 1; }
  ! grep -q -- " -USR1 " "${log}" || { echo "the watchdog sent USR1 before the time limit (30 s): $(tr '\n' ' ' < "${log}")"; return 1; }
  _dry_plugin_stopped "${m}" "${start}"
}

# A plugin that ends after the time limit, but before the watchdog's signal
# comes, gets no signal: the watchdog signals the check, and the check
# sends nothing to a job that has ended (its pid can be another process's
# then). The test's kill holds each signal of another process than the
# check for 2 s (with TERM ignored, so the hold is not cut short). The time
# limit and the grace are 1 s each, and the plugin ignores TERM:
#   - a plugin that ends at 2 s ends before the USR1 of the time limit
#     (sent at 1 s, held until 3 s): it gets no signal;
#   - a plugin that ends at 5 s gets the time limit's TERM at 3 s, while it
#     runs. It ends after the end of the grace (the grace runs from 3 s to
#     4 s), before the USR2 (sent at 4 s, held until 6 s): it gets no KILL.
@test "the dry run's plugin check sends no signal to a plugin that ends between the time limit and the signal" {
  local plugin="${KUSTOMIZE_PLUGIN_HOME}/secrets.lok8s.dev/v1/secret/Secret" m b log pid ends sig
  _ADDONS_DRYRUN_CHECK_TIMEOUT=1
  _ADDONS_DRYRUN_CHECK_GRACE=1
  mkdir -p "$(dirname "${plugin}")"
  kill() {
    if [[ "${BASHPID}" != "$(<"${m}/ppid")" ]]; then trap '' TERM; sleep 2; fi
    printf '%s %s\n' "${BASHPID}" "$*" >> "${log}"
    builtin kill "$@"
  }
  for ends in 2 5; do
    sig='[A-Z0-9]+'
    [[ "${ends}" != 5 ]] || sig=KILL
    m="${BATS_TEST_TMPDIR}/m${ends}" b="${BATS_TEST_TMPDIR}/b${ends}" log="${BATS_TEST_TMPDIR}/kills${ends}"
    mkdir -p "${m}" "${b}"
    : > "${log}"
    printf '#!/bin/sh\nexec 3>&-\ntrap "" TERM\necho $$ > "%s/pid"\necho $PPID > "%s/ppid"\nsleep %s\necho dry-run\n' "${m}" "${m}" "${ends}" > "${plugin}"
    chmod +x "${plugin}"
    run addons::dry_run_boundary "${b}"
    assert_failure
    assert_output --partial "/secrets.lok8s.dev/v1/secret/Secret did not end in 1 s"
    pid=$(<"${m}/pid")
    ! grep -qE -- " -${sig} ${pid}\$" "${log}" \
      || { unset -f kill; echo "plugin end at ${ends} s: a signal went to the plugin's pid after it ended: $(tr '\n' ' ' < "${log}")"; return 1; }
  done
  unset -f kill
  # The second case reached the USR2: else it tests nothing of the KILL.
  grep -qE -- "^[0-9]+ -USR2 " "${BATS_TEST_TMPDIR}/kills5" \
    || { echo "plugin end at 5 s: the watchdog sent no USR2: $(tr '\n' ' ' < "${BATS_TEST_TMPDIR}/kills5")"; return 1; }
}

# A stop waits for its watchdog, so a USR2 that the watchdog sends late
# still finds the check, and the check sends nothing to a plugin that has
# ended. The test's kill holds each signal of another process than the
# check for 2 s (with TERM ignored). The plugin ignores TERM and ends at
# 2 s; the stop comes at about 0.1 s, so the grace (1 s) ends at about
# 1.1 s, and the watchdog's USR2 comes at about 3.1 s, after the plugin's
# end. A check that did not wait for its watchdog would be gone by then:
# the USR2 would fail, and the watchdog would send KILL to the plugin's pid.
@test "the dry run's plugin check stop waits for its watchdog, so a late USR2 finds the check" {
  _dry_need_clock
  local plugin="${KUSTOMIZE_PLUGIN_HOME}/secrets.lok8s.dev/v1/secret/Secret" m="${BATS_TEST_TMPDIR}/m" b="${BATS_TEST_TMPDIR}/b" log="${BATS_TEST_TMPDIR}/kills" start job rc pid sub i left
  _ADDONS_DRYRUN_CHECK_GRACE=1
  mkdir -p "$(dirname "${plugin}")" "${m}" "${b}"
  : > "${log}"
  printf '#!/bin/sh\nexec 3>&-\ntrap "" TERM\necho $$ > "%s/pid"\necho $PPID > "%s/ppid"\nsleep 2\necho dry-run\n' "${m}" "${m}" > "${plugin}"
  chmod +x "${plugin}"
  kill() {
    if [[ "${BASHPID}" != "$(<"${m}/ppid")" ]]; then trap '' TERM; sleep 2; fi
    printf '%s %s\n' "${BASHPID}" "$*" >> "${log}"
    builtin kill "$@"
  }
  start=$(_dry_now_ms)
  addons::dry_run_boundary "${b}" >"${b}.out" 2>&1 3>&- &
  job=$!
  for (( i = 0; i < 100; i++ )); do [[ -s "${m}/ppid" ]] && break; sleep 0.05; done
  [[ -s "${m}/ppid" ]] || { unset -f kill; echo "the plugin did not start"; return 1; }
  pid=$(<"${m}/pid") sub=$(<"${m}/ppid")
  builtin kill -TERM "${sub}"
  rc=0
  wait "${job}" 2>/dev/null || rc=$?
  # A watchdog that ran on sends its KILL at about 5.1 s (two holds).
  left=$(( start + 6000 - $(_dry_now_ms) ))
  (( left <= 0 )) || sleep "$(( left / 1000 )).$(printf '%03d' $(( left % 1000 )))"
  unset -f kill
  (( rc == 143 )) || { echo "the check returned ${rc}, want 143: $(<"${b}.out")"; return 1; }
  grep -qE -- "^[0-9]+ -USR2 ${sub}\$" "${log}" || { echo "the watchdog sent no USR2 (the test reached no race): $(tr '\n' ' ' < "${log}")"; return 1; }
  ! grep -qE -- " -KILL ${pid}\$" "${log}" || { echo "a KILL went to the plugin's pid after it ended: $(tr '\n' ' ' < "${log}")"; return 1; }
}

# A TERM to the whole process group (a CI runner that stops a job) reaches
# the watchdog too. It inherits TERM as ignored, so it still ends the grace:
# a plugin that ignores TERM gets KILL after the grace, and the check does
# not wait until the plugin ends by itself (about 4 s).
@test "the dry run's plugin check keeps the grace when TERM comes to the whole process group" {
  _dry_need_clock
  local plugin="${KUSTOMIZE_PLUGIN_HOME}/secrets.lok8s.dev/v1/secret/Secret" m="${BATS_TEST_TMPDIR}/m" b="${BATS_TEST_TMPDIR}/b" start sent took job rc i
  _ADDONS_DRYRUN_CHECK_GRACE=1
  mkdir -p "${m}" "${b}"
  _dry_slow_plugin "${plugin}" "${m}" ""
  start=$(_dry_now_ms)
  # Job control on: the job is lo's shell, in a process group of its own.
  set -m
  addons::dry_run_boundary "${b}" >"${b}.out" 2>&1 3>&- &
  job=$!
  set +m
  for (( i = 0; i < 100; i++ )); do [[ -s "${m}/ppid" ]] && break; sleep 0.05; done
  [[ -s "${m}/ppid" ]] || { echo "the plugin did not start"; return 1; }
  kill -TERM -- "-${job}"
  sent=$(_dry_now_ms)
  rc=0
  wait "${job}" 2>/dev/null || rc=$?
  took=$(( $(_dry_now_ms) - sent ))
  (( rc == 143 )) || { echo "the check returned ${rc}, want 143: $(<"${b}.out")"; return 1; }
  (( took >= 800 && took <= 2500 )) || { echo "the check took ${took} ms after the group TERM, want about 1000 (the grace)"; return 1; }
  _dry_plugin_stopped "${m}" "${start}"
}

# A stop in the grace of the time limit sends no second TERM (the time
# limit sent one), and it starts the grace again, once: the KILL comes a
# whole grace (2 s) after the stop, not at the end of the time limit's
# grace (0.5 s after the stop).
@test "the dry run's plugin check stop in the time limit's grace sends no second TERM and starts the grace again" {
  _dry_need_clock
  local plugin="${KUSTOMIZE_PLUGIN_HOME}/secrets.lok8s.dev/v1/secret/Secret" m="${BATS_TEST_TMPDIR}/m" b="${BATS_TEST_TMPDIR}/b" log="${BATS_TEST_TMPDIR}/kills" start sent took job rc pid sub i n left
  _ADDONS_DRYRUN_CHECK_TIMEOUT=1
  _ADDONS_DRYRUN_CHECK_GRACE=2
  mkdir -p "${m}" "${b}"
  : > "${log}"
  mkdir -p "$(dirname "${plugin}")"
  printf '#!/bin/sh\nexec 3>&-\ntrap "" INT TERM\necho $$ > "%s/pid"\necho $PPID > "%s/ppid"\ni=0\nwhile [ "$i" -lt 60 ]; do sleep 0.1; i=$((i + 1)); done\ntouch "%s/ended"\necho dry-run\n' "${m}" "${m}" "${m}" > "${plugin}"
  chmod +x "${plugin}"
  kill() { printf '%s %s\n' "${BASHPID}" "$*" >> "${log}"; builtin kill "$@"; }
  start=$(_dry_now_ms)
  addons::dry_run_boundary "${b}" >"${b}.out" 2>&1 3>&- &
  job=$!
  for (( i = 0; i < 100; i++ )); do [[ -s "${m}/ppid" ]] && break; sleep 0.05; done
  [[ -s "${m}/ppid" ]] || { unset -f kill; echo "the plugin did not start"; return 1; }
  pid=$(<"${m}/pid") sub=$(<"${m}/ppid")
  # 1.5 s after the start: in the time limit's grace (1 s to 3 s).
  left=$(( start + 1500 - $(_dry_now_ms) ))
  (( left <= 0 )) || sleep "$(( left / 1000 )).$(printf '%03d' $(( left % 1000 )))"
  builtin kill -TERM "${sub}"
  sent=$(_dry_now_ms)
  rc=0
  wait "${job}" 2>/dev/null || rc=$?
  took=$(( $(_dry_now_ms) - sent ))
  unset -f kill
  (( rc == 143 )) || { echo "the check returned ${rc}, want 143: $(<"${b}.out")"; return 1; }
  n=$(grep -cE -- "^[0-9]+ -TERM ${pid}\$" "${log}" || true)
  [[ "${n}" == 1 ]] || { echo "the plugin got TERM ${n} times, want once (the time limit's): $(tr '\n' ' ' < "${log}")"; return 1; }
  (( took >= 1700 && took <= 3000 )) || { echo "the check ended ${took} ms after the stop, want about 2000 (a whole grace)"; return 1; }
  [[ ! -e "${m}/ended" ]] || { echo "the plugin ran to its end"; return 1; }
}

# When the check is gone (a KILL ends it, and lo's shell goes on), the
# watchdog's USR1 to it fails: the watchdog then sends TERM to the plugin
# itself, and KILL after the grace, by its pid. The plugin ignores TERM and
# would run for about 4 s.
@test "the dry run's plugin check watchdog stops the plugin itself when the check is gone" {
  _dry_need_clock
  local plugin="${KUSTOMIZE_PLUGIN_HOME}/secrets.lok8s.dev/v1/secret/Secret" m="${BATS_TEST_TMPDIR}/m" b="${BATS_TEST_TMPDIR}/b" log="${BATS_TEST_TMPDIR}/kills" start job pid sub i left
  _ADDONS_DRYRUN_CHECK_TIMEOUT=1
  _ADDONS_DRYRUN_CHECK_GRACE=1
  mkdir -p "${m}" "${b}"
  : > "${log}"
  _dry_slow_plugin "${plugin}" "${m}" ""
  kill() { printf '%s %s\n' "${BASHPID}" "$*" >> "${log}"; builtin kill "$@"; }
  start=$(_dry_now_ms)
  addons::dry_run_boundary "${b}" >"${b}.out" 2>&1 3>&- &
  job=$!
  for (( i = 0; i < 100; i++ )); do [[ -s "${m}/ppid" ]] && break; sleep 0.05; done
  [[ -s "${m}/ppid" ]] || { unset -f kill; echo "the plugin did not start"; return 1; }
  pid=$(<"${m}/pid") sub=$(<"${m}/ppid")
  builtin kill -KILL "${sub}"
  wait "${job}" 2>/dev/null || true
  # The time limit (1 s) and the grace (1 s), then some room.
  left=$(( start + 3000 - $(_dry_now_ms) ))
  (( left <= 0 )) || sleep "$(( left / 1000 )).$(printf '%03d' $(( left % 1000 )))"
  unset -f kill
  if builtin kill -0 "${pid}" 2>/dev/null; then
    builtin kill -KILL "${pid}" 2>/dev/null || true
    echo "the plugin still runs 3 s after the start: the watchdog did not stop it: $(tr '\n' ' ' < "${log}")"
    return 1
  fi
  [[ ! -e "${m}/ended" ]] || { echo "the plugin ran to its end"; return 1; }
  grep -qE -- "^[0-9]+ -TERM ${pid}\$" "${log}" && grep -qE -- "^[0-9]+ -KILL ${pid}\$" "${log}" \
    || { echo "the watchdog did not send TERM, then KILL, to the plugin: $(tr '\n' ' ' < "${log}")"; return 1; }
  ! grep -qE -- "^${sub} " "${log}" || { echo "the check sent a signal after its KILL: $(tr '\n' ' ' < "${log}")"; return 1; }
}

# _dry_window_open <pid> <seconds>: true while <pid> runs the test-only
# delay of a window of the check (a child `sleep <seconds>`). It uses the
# process helpers of test_helper (_pgrep_f and _ppid: /proc, else pgrep and
# ps), in a shell of its own: bats runs a DEBUG trap before each command of
# the test's shell, and with it a scan of every process can take longer
# than the window.
_dry_window_open() {
  bash -c "$(declare -f _pgrep_f _ppid)"'
    for pid in $(_pgrep_f "${2}"); do
      [[ "$(_ppid "${pid}")" != "${1}" ]] || exit 0
    done
    exit 1
  ' _ "${1}" "^sleep ${2//./[.]}\$"
}

# An INT or TERM that stops the check is the interrupt, not a plugin
# without the dry run: the check names the signal and returns 128+n, the
# code that lo ends with (Go: TestDryRunBoundaryNamesTheInterrupt). An INT
# goes to the process group of lo's shell, as a terminal sends Ctrl-C, or
# to lo's shell only. A TERM goes to lo's shell only (kill <pid of lo>), or
# to the check's subshell only. A signal to lo's shell only reaches the
# check as a TERM from lo's shell, and the line still names lo's own
# signal. The signal comes in the check's wait, and in each window before
# lo's shell keeps the pid of the check, or before the check keeps the pid
# of the plugin or of the watchdog (the test-only delays): there it is
# noted, and sent again once the pids are kept. The plugin ends on TERM.
#
# Each case proves where the signal came. In a window, the window's delay
# (a `sleep 1.2` of the shell that owns the window) still runs just before
# the signal, and the log of the check's kills then has the owner's kill
# of itself: a shell sends a signal to itself again only when it noted the
# signal in a window. In the wait, no shell does. The ceiling: the check
# ends at most 2.5 s after the signal, at the end of the window, and does
# not wait until the plugin ends by itself (about 4 s).
@test "the dry run's plugin check names an INT or TERM that stops it and returns 128+n" {
  _dry_need_clock
  local plugin="${KUSTOMIZE_PLUGIN_HOME}/secrets.lok8s.dev/v1/secret/Secret" how sig to window m b log job sub rc want sent took i
  _ADDONS_DRYRUN_CHECK_GRACE=1
  for how in "INT group" "INT lo" "TERM lo" "TERM check"; do
    sig="${how% *}" to="${how#* }"
    want=$(( 128 + $(kill -l "${sig}") ))
    for window in wait check plugin watchdog; do
      # The window of lo's shell: a signal to the check's subshell never
      # meets it.
      [[ "${to} ${window}" != "check check" ]] || continue
      m="${BATS_TEST_TMPDIR}/m-${sig}-${to}-${window}" b="${BATS_TEST_TMPDIR}/b-${sig}-${to}-${window}"
      log="${BATS_TEST_TMPDIR}/kills-${sig}-${to}-${window}"
      mkdir -p "${m}" "${b}"
      : > "${log}"
      _ADDONS_DRYRUN_CHECK_TEST_DELAY_CHECK="" _ADDONS_DRYRUN_CHECK_TEST_DELAY_PLUGIN="" _ADDONS_DRYRUN_CHECK_TEST_DELAY_WATCHDOG=""
      [[ "${window}" != check ]] || _ADDONS_DRYRUN_CHECK_TEST_DELAY_CHECK=1.2
      [[ "${window}" != plugin ]] || _ADDONS_DRYRUN_CHECK_TEST_DELAY_PLUGIN=1.2
      [[ "${window}" != watchdog ]] || _ADDONS_DRYRUN_CHECK_TEST_DELAY_WATCHDOG=1.2
      _dry_slow_plugin "${plugin}" "${m}" "exit 1"
      # Job control on: without it, a background job of a script ignores INT.
      # The job is lo's shell, in a process group of its own. Its kill logs
      # each signal of the check with the pid of the shell that sends it.
      # The INT of the group reaches the check and lo's shell at once, and
      # lo's shell then sends TERM to the check. In a window of the check,
      # that TERM can come after the check sets its last traps and before it
      # sends itself the INT it noted: the TERM then stops the check (which
      # is correct), and the log has no proof of the window. So in those
      # windows lo's shell holds its TERM to the check for 1 s.
      set -m
      {
        _dry_lo_pid=${BASHPID}
        kill() {
          if [[ "${BASHPID}" == "${_dry_lo_pid}" && "${to}" == group && "${!#}" != "${_dry_lo_pid}" ]] \
            && [[ "${window}" == plugin || "${window}" == watchdog ]]; then
            sleep 1
          fi
          printf '%s %s\n' "${BASHPID}" "$*" >> "${log}"
          builtin kill "$@"
        }
        addons::dry_run_boundary "${b}"
      } >"${b}.out" 2>&1 3>&- &
      job=$!
      set +m
      for (( i = 0; i < 100; i++ )); do [[ -s "${m}/ppid" ]] && break; sleep 0.05; done
      [[ -s "${m}/ppid" ]] || { echo "${how} (${window}): the plugin did not start"; return 1; }
      # The plugin's parent is the check's subshell.
      sub=$(<"${m}/ppid")
      # In a window: 0.3 s into its delay of 1.2 s, while the delay runs.
      if [[ "${window}" != wait ]]; then
        sleep 0.3
        if [[ "${window}" == check ]]; then
          _dry_window_open "${job}" 1.2 || { echo "${how} (${window}): the window of lo's shell closed before the signal"; return 1; }
        else
          _dry_window_open "${sub}" 1.2 || { echo "${how} (${window}): the ${window} window of the check closed before the signal"; return 1; }
        fi
      fi
      case "${to}" in
        group) kill -"${sig}" -- "-${job}" ;;
        lo) kill -"${sig}" "${job}" ;;
        check) kill -"${sig}" "${sub}" ;;
      esac
      sent=$(_dry_now_ms)
      rc=0
      wait "${job}" 2>/dev/null || rc=$?
      took=$(( $(_dry_now_ms) - sent ))
      (( rc == want )) || { echo "${how} (${window}): the check returned ${rc}, want ${want}: $(<"${b}.out")"; return 1; }
      grep -qF "bootstrap dry-run: the check of the Secret plugin " "${b}.out" \
        && grep -qF "/secrets.lok8s.dev/v1/secret/Secret was interrupted (SIG${sig})" "${b}.out" \
        || { echo "${how} (${window}): the check does not name the interrupt: $(<"${b}.out")"; return 1; }
      ! grep -qF "does not support a dry run" "${b}.out" || { echo "${how} (${window}): the check blames the plugin: $(<"${b}.out")"; return 1; }
      [ -z "$(ls -A "${b}" | grep -E '^(probe|check)-')" ] || { echo "${how} (${window}): files of the check are left: $(ls -A "${b}")"; return 1; }
      (( took <= 2500 )) || { echo "${how} (${window}): the check ended ${took} ms after the signal, want at most 2500 (the rest of the window)"; return 1; }
      case "${window}" in
        wait)
          ! grep -qE "^(${job} -[A-Z]+ ${job}|${sub} -[A-Z]+ ${sub})\$" "${log}" \
            || { echo "${how} (${window}): a shell sent the signal to itself again, so it came in a window: $(tr '\n' ' ' < "${log}")"; return 1; } ;;
        check)
          grep -qx -- "${job} -${sig} ${job}" "${log}" \
            || { echo "${how} (${window}): lo's shell did not note the signal in its window: $(tr '\n' ' ' < "${log}")"; return 1; } ;;
        *)
          # The check notes the signal it gets first: the INT of the group
          # (bash 5.3 traps INT in a background job), else the TERM of lo's
          # shell.
          grep -qE "^${sub} -(INT|TERM) ${sub}\$" "${log}" \
            || { echo "${how} (${window}): the check did not note the signal in its ${window} window: $(tr '\n' ' ' < "${log}")"; return 1; } ;;
      esac
    done
  done
}

# The caller keeps that code: bootstrap::apply returns 128+n, not the 2 of
# a refused plugin, renders nothing, and sets the mark that
# bootstrap::_dry_run_exit reads (lo then ends with 128+n, as the Go binary
# does). The INT goes to the process group of lo's shell (Ctrl-C), the TERM
# to lo's shell only.
@test "bootstrap::apply --dry-run returns 128+n when an INT or TERM stops the check of the Secret plugin" {
  write_cluster_spec "testcni"
  _dry_kubectl_stub 0
  local plugin="${KUSTOMIZE_PLUGIN_HOME}/secrets.lok8s.dev/v1/secret/Secret" sig m job to rc want i
  local bootstrap_dry_run=1
  _ADDONS_DRYRUN_CHECK_GRACE=1
  for sig in INT TERM; do
    want=$(( 128 + $(kill -l "${sig}") ))
    m="${BATS_TEST_TMPDIR}/m-${sig}"
    mkdir -p "${m}"
    _dry_slow_plugin "${plugin}" "${m}" "exit 1"
    _BOOTSTRAP_DRY_INTERRUPTED=0
    set -m
    {
      _apply_rc=0
      bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null >"${m}.out" 2>&1 3>&- || _apply_rc=$?
      echo "${_BOOTSTRAP_DRY_INTERRUPTED}" > "${m}.mark"
      exit "${_apply_rc}"
    } &
    job=$!
    set +m
    for (( i = 0; i < 100; i++ )); do [[ -s "${m}/ppid" ]] && break; sleep 0.05; done
    [[ -s "${m}/ppid" ]] || { echo "${sig}: the plugin did not start: $(<"${m}.out")"; return 1; }
    to="${job}"
    [[ "${sig}" != INT ]] || to="-${job}"
    kill -"${sig}" -- "${to}"
    rc=0
    wait "${job}" 2>/dev/null || rc=$?
    (( rc == want )) || { echo "${sig}: bootstrap::apply returned ${rc}, want ${want}: $(<"${m}.out")"; return 1; }
    grep -qF "was interrupted (SIG${sig})" "${m}.out" || { echo "${sig}: no interrupt line: $(<"${m}.out")"; return 1; }
    ! grep -qF "does not support a dry run" "${m}.out" || { echo "${sig}: the plugin is blamed: $(<"${m}.out")"; return 1; }
    ! grep -qF "testcni" "${m}.out" || { echo "${sig}: an entry was rendered after the interrupt: $(<"${m}.out")"; return 1; }
    [[ "$(<"${m}.mark")" == 1 ]] || { echo "${sig}: bootstrap::apply did not set the mark of the interrupt"; return 1; }
  done
}

# A signal that lo's shell traps but that does not stop the check (here a
# caller's USR1 trap) ends the shell's wait for the check early, with
# 128+n. The shell waits again, and the check's own code counts: a plugin
# that supports the dry run still passes, and is not blamed. The trap takes
# 1.5 s, so the check (1 s) ends while it runs: the last wait of the loop
# then gave 128+n, and only one more wait reads the check's code. The trap
# keeps the command that the signal stopped: the wait for the check.
@test "the dry run's plugin check takes its code from its last wait, not from one that a signal ended" {
  local plugin="${KUSTOMIZE_PLUGIN_HOME}/secrets.lok8s.dev/v1/secret/Secret" m="${BATS_TEST_TMPDIR}/m" b="${BATS_TEST_TMPDIR}/b" job rc i
  mkdir -p "$(dirname "${plugin}")" "${m}" "${b}"
  printf '#!/bin/sh\nexec 3>&-\necho $$ > "%s/pid"\nsleep 1\necho dry-run\n' "${m}" > "${plugin}"
  chmod +x "${plugin}"
  {
    trap 'printf "%s\n" "${BASH_COMMAND}" > "${m}/usr1"; sleep 1.5' USR1
    addons::dry_run_boundary "${b}"
  } >"${b}.out" 2>&1 3>&- &
  job=$!
  for (( i = 0; i < 100; i++ )); do [[ -s "${m}/pid" ]] && break; sleep 0.05; done
  [[ -s "${m}/pid" ]] || { echo "the plugin did not start"; return 1; }
  # lo's shell is in its wait for the check by now.
  sleep 0.2
  kill -USR1 "${job}"
  rc=0
  wait "${job}" 2>/dev/null || rc=$?
  [[ "$(<"${m}/usr1")" == 'wait "${_check}"'* ]] || { echo "the USR1 did not come in the wait for the check: $(<"${m}/usr1")"; return 1; }
  (( rc == 0 )) || { echo "the check returned ${rc}, want 0: $(<"${b}.out")"; return 1; }
  ! grep -qF "does not support a dry run" "${b}.out" || { echo "the check blames the plugin: $(<"${b}.out")"; return 1; }
}

# After the check, lo's shell has its own INT and TERM traps back, and no
# trap of the check: those name its local _check, which is gone when the
# check returns, and a TERM trap of the check that stays would only note a
# later TERM to lo. lo runs the check at the top level of its shell, where
# the check keeps the shell's traps (in a subshell, as bats runs a test, it
# keeps none), so a shell of its own runs it here: once with a TERM trap of
# its own and no INT trap, and once with no trap, as lo runs it.
@test "the dry run's plugin check gives lo's shell its own INT and TERM traps back" {
  local plugin="${KUSTOMIZE_PLUGIN_HOME}/secrets.lok8s.dev/v1/secret/Secret" top="${BATS_TEST_TMPDIR}/top.sh" before n=0
  mkdir -p "$(dirname "${plugin}")"
  printf '#!/bin/sh\necho dry-run\n' > "${plugin}"
  chmod +x "${plugin}"
  for before in "trap 'echo earlier' TERM" ""; do
    n=$(( n + 1 ))
    cat > "${top}" <<EOF
import() { :; }
source "${_PROJECT_ROOT}/.lok8s/utils/verbose.sh"
source "${_PROJECT_ROOT}/.lok8s/libs/addons"
source "${_PROJECT_ROOT}/.lok8s/libs/build"
${before}
addons::dry_run_boundary "${BATS_TEST_TMPDIR}/b-${n}" || exit 1
trap -p INT TERM
EOF
    run bash "${top}"
    assert_success
    if [[ -n "${before}" ]]; then
      assert_output "trap -- 'echo earlier' SIGTERM"
    else
      [ -z "${output}" ] || { echo "a shell with no trap has traps after the check: ${output}"; return 1; }
    fi
  done
}

# The command boundary keeps the 128+n of that interrupt, and only of that:
# any other failure of a dry run is still 2, also a code above 128 (a child
# that a signal ended, without an interrupt of lo). A real run's code passes
# through.
@test "bootstrap::_dry_run_exit keeps the 128+n of an interrupt of the plugin check, and only that" {
  local bootstrap_dry_run=1 rc want
  _BOOTSTRAP_DRY_DIFFERS=0
  _BOOTSTRAP_DRY_INTERRUPTED=1
  for rc in 130 143; do
    run bootstrap::_dry_run_exit "${rc}"
    [ "${status}" -eq "${rc}" ] || { echo "interrupted, rc ${rc}: got ${status}"; return 1; }
  done
  for rc in 1 2 3; do
    run bootstrap::_dry_run_exit "${rc}"
    [ "${status}" -eq 2 ] || { echo "interrupted, rc ${rc}: got ${status}, want 2"; return 1; }
  done
  _BOOTSTRAP_DRY_INTERRUPTED=0
  for rc in 130 137 143; do
    run bootstrap::_dry_run_exit "${rc}"
    [ "${status}" -eq 2 ] || { echo "no interrupt, rc ${rc}: got ${status}, want 2"; return 1; }
  done
  bootstrap_dry_run=0
  _BOOTSTRAP_DRY_INTERRUPTED=1
  for rc in 1 2 137; do
    run bootstrap::_dry_run_exit "${rc}"
    [ "${status}" -eq "${rc}" ] || { echo "real run, rc ${rc}: got ${status}"; return 1; }
  done
}

# Each run of lo bootstrap and of lo provision starts without a mark of an
# interrupt (main::bootstrap and main::provision reset it). A mark that an
# earlier run in the same shell left (bootstrap::apply sets it when an INT
# or TERM stops the check of the Secret plugin) must not keep the code of a
# later failure that is not an interrupt: here 137, a child that a signal
# ended. With the mark the dry run would end with 137; without it, with 2.
# A mark that the run itself sets still keeps its 128+n. The run is
# stubbed at the command boundary: argsh's :args only sets --dry-run, the
# mode check passes, and the dispatch returns the code of the case.
@test "lo bootstrap and lo provision reset the mark of an interrupt at the start of a run" {
  source "${_PROJECT_ROOT}/.lok8s/libs/provision"
  :args() { dry_run=1; }
  bootstrap::mode_check() { return 0; }
  local cmd
  for cmd in bootstrap provision; do
    bootstrap::dispatch() { return 137; }
    provision::dispatch() { return 137; }
    _BOOTSTRAP_DRY_INTERRUPTED=1
    run "main::${cmd}"
    [ "${status}" -eq 2 ] || { echo "lo ${cmd}: the mark of an earlier run kept rc ${status}, want 2: ${output}"; return 1; }
    bootstrap::dispatch() { _BOOTSTRAP_DRY_INTERRUPTED=1; return 143; }
    provision::dispatch() { _BOOTSTRAP_DRY_INTERRUPTED=1; return 143; }
    _BOOTSTRAP_DRY_INTERRUPTED=0
    run "main::${cmd}"
    [ "${status}" -eq 143 ] || { echo "lo ${cmd}: an interrupt in the run ended with rc ${status}, want 143: ${output}"; return 1; }
  done
}

# The plugin's stdout is a file: a plugin that prints the line, exits 0 and
# leaves a child that keeps its stdout open passes at once (Go:
# TestDryRunBoundaryDoesNotWaitForAChildOfThePlugin).
@test "the dry run's plugin check does not wait for a child of the plugin" {
  _dry_need_clock
  local plugin="${KUSTOMIZE_PLUGIN_HOME}/secrets.lok8s.dev/v1/secret/Secret" start took
  mkdir -p "$(dirname "${plugin}")" "${BATS_TEST_TMPDIR}/b"
  printf '#!/bin/sh\necho dry-run\nsleep 6 3>&- &\nexit 0\n' > "${plugin}"
  chmod +x "${plugin}"
  start=$(_dry_now_ms)
  run addons::dry_run_boundary "${BATS_TEST_TMPDIR}/b"
  took=$(( $(_dry_now_ms) - start ))
  assert_success
  (( took <= 2000 )) || { echo "the check took ${took} ms: it waited for the plugin's child"; return 1; }
}

# A file for the check that it cannot make stops the check with its own
# message, which names the file, and leaves no file of the check behind.
# The output file is the same as in Go
# (TestDryRunBoundaryNamesAnOutputFileItCannotMake); the binary has no
# file for the time-limit mark or for the interrupt mark.
@test "the dry run names a file of the check that it cannot make" {
  local plugin="${KUSTOMIZE_PLUGIN_HOME}/secrets.lok8s.dev/v1/secret/Secret" b which name _dry_fail
  mkdir -p "$(dirname "${plugin}")"
  printf '#!/bin/sh\necho dry-run\n' > "${plugin}"
  chmod +x "${plugin}"
  mktemp() {
    if [[ "${*: -1}" == ${_dry_fail} ]]; then echo "mktemp: no room for it" >&2; return 1; fi
    command mktemp "$@"
  }
  for which in "out:output" "late:time-limit mark" "stop:interrupt mark"; do
    name="${which#*:}" which="${which%%:*}"
    b="${BATS_TEST_TMPDIR}/boundary-${which}"
    mkdir -p "${b}"
    _dry_fail="*/check-${which}-XXXXXX"
    run addons::dry_run_boundary "${b}"
    assert_failure
    assert_output --partial "bootstrap dry-run: cannot make a file for the ${name} of the check of the Secret plugin "
    assert_output --partial "/secrets.lok8s.dev/v1/secret/Secret: mktemp: no room for it"
    refute_output --partial "does not support a dry run"
    [ -z "$(ls -A "${b}" | grep -E '^(probe|check)-')" ] || { echo "${which}: files of the check are left: $(ls -A "${b}")"; return 1; }
  done
  unset -f mktemp
}

# The FIFO of the check has its own messages: its directory, the FIFO, and
# its open (here a directory stands where the FIFO is). Each leaves no file
# of the check behind and does not blame the plugin.
@test "the dry run names a FIFO of the check that it cannot make or open" {
  local plugin="${KUSTOMIZE_PLUGIN_HOME}/secrets.lok8s.dev/v1/secret/Secret" b want how
  mkdir -p "$(dirname "${plugin}")"
  printf '#!/bin/sh\necho dry-run\n' > "${plugin}"
  chmod +x "${plugin}"
  for how in dir fifo open; do
    b="${BATS_TEST_TMPDIR}/boundary-${how}"
    mkdir -p "${b}"
    case "${how}" in
      dir)
        mktemp() {
          if [[ "${*: -1}" == */check-tick-XXXXXX ]]; then echo "mktemp: no room for it" >&2; return 1; fi
          command mktemp "$@"
        }
        want="cannot make a directory for the FIFO of the check of the Secret plugin " ;;
      fifo) mkfifo() { echo "mkfifo: no room for it" >&2; return 1; }; want="cannot make the FIFO of the check of the Secret plugin " ;;
      open) mkfifo() { mkdir "${1}"; }; want="cannot open the FIFO " ;;
    esac
    run addons::dry_run_boundary "${b}"
    unset -f mktemp mkfifo
    assert_failure
    assert_output --partial "bootstrap dry-run: ${want}"
    case "${how}" in
      dir) assert_output --partial "/secrets.lok8s.dev/v1/secret/Secret: mktemp: no room for it" ;;
      fifo) assert_output --partial "/secrets.lok8s.dev/v1/secret/Secret: mkfifo: no room for it" ;;
      open) assert_output --partial "/tick of the check of the Secret plugin " ;;
    esac
    refute_output --partial "does not support a dry run"
    [ -z "$(ls -A "${b}" | grep -E '^(probe|check)-')" ] || { echo "${how}: files of the check are left: $(ls -A "${b}")"; return 1; }
  done
}

# The check never opens a name that is already in the boundary: a link to a
# file (written through), a link to /dev/null (the output lost) and a FIFO
# (an open that waits for a reader) all leave it as it is. Each case has its
# own time limit, so a check that hangs fails the test and does not block it
# (Go: TestDryRunBoundaryOpensNoNameThatIsThere).
@test "the dry run's plugin check opens no name that is already there" {
  local plugin="${KUSTOMIZE_PLUGIN_HOME}/secrets.lok8s.dev/v1/secret/Secret" target="${BATS_TEST_TMPDIR}/elsewhere" kind b name job i rc
  mkdir -p "$(dirname "${plugin}")"
  printf '#!/bin/sh\necho dry-run\n' > "${plugin}"
  chmod +x "${plugin}"
  printf 'keep\n' > "${target}"
  for kind in fifo null file; do
    b="${BATS_TEST_TMPDIR}/b-${kind}"
    mkdir -p "${b}"
    for name in check.out check.timeout; do
      case "${kind}" in
        file) ln -s "${target}" "${b}/${name}" ;;
        null) ln -s /dev/null "${b}/${name}" ;;
        fifo) mkfifo "${b}/${name}" ;;
      esac
    done
    # Job control on: the job gets a process group of its own, so a check
    # that hangs can be killed as a whole.
    set -m
    addons::dry_run_boundary "${b}" >"${b}.out" 2>&1 3>&- &
    job=$!
    set +m
    for (( i = 0; i < 100; i++ )); do kill -0 "${job}" 2>/dev/null || break; sleep 0.1; done
    if kill -0 "${job}" 2>/dev/null; then
      kill -KILL -- "-${job}" 2>/dev/null
      wait "${job}" 2>/dev/null || true
      echo "${kind}: the check did not end in 10 s"
      return 1
    fi
    rc=0
    wait "${job}" || rc=$?
    (( rc == 0 )) || { echo "${kind}: the check failed (rc ${rc}): $(<"${b}.out")"; return 1; }
  done
  [ "$(<"${target}")" = keep ] || { echo "the check wrote through the link"; return 1; }
}

# _fake_helm: a helm v3 stand-in first on PATH (the boundary's helm stub
# execs it). Its answers come from files under ${FAKE_HELM}: version,
# deplist (the rows of `helm dependency list`), deplist.rc, lint (a line
# `helm lint` prints). It never reads stdin.
_fake_helm() {
  export FAKE_HELM="${BATS_TEST_TMPDIR}/fakehelm"
  mkdir -p "${FAKE_HELM}/bin"
  printf 'v3.22.1+g0000000\n' > "${FAKE_HELM}/version"
  printf 'common\t0.1.0  \thttps://charts.example\tok      \n' > "${FAKE_HELM}/deplist"
  : > "${FAKE_HELM}/lint"
  cat > "${FAKE_HELM}/bin/helm" <<'SH'
#!/usr/bin/env bash
# The fake answers like helm v3: `dependency list` logs to stderr (the
# loader's lines about a symlinked subchart and a v2 requirements.yaml) and
# prints its table, then the warnings about extra charts, on stdout.
# ${FAKE_HELM}/table, when it exists, replaces the table.
case "${1:-}" in
  version) cat "${FAKE_HELM}/version" ;;
  dependency)
    echo "walk.go:75: found symbolic link in path: ${3:-}/charts/common resolves to /src/common. Contents of linked file included and used" >&2
    echo 'load.go:120: Warning: Dependencies are handled in Chart.yaml since apiVersion "v2". We recommend migrating dependencies to Chart.yaml.' >&2
    if [[ -s "${FAKE_HELM}/deplist.rc" ]]; then echo "Error: the chart does not load" >&2; exit 1; fi
    if [[ -e "${FAKE_HELM}/table" ]]; then cat "${FAKE_HELM}/table"; exit 0; fi
    printf 'NAME  \tVERSION\tREPOSITORY            \tSTATUS\n'; cat "${FAKE_HELM}/deplist"; echo
    echo "WARNING: \"${3:-}/charts/extra\" is not in Chart.yaml." ;;
  lint)
    echo "==> Linting ${2:-}"
    [[ ! -s "${FAKE_HELM}/lint" ]] || cat "${FAKE_HELM}/lint"
    echo "1 chart(s) linted, 0 chart(s) failed" ;;
  *) echo "fake helm: unexpected $*" >&2; exit 9 ;;
esac
SH
  chmod +x "${FAKE_HELM}/bin/helm"
  export PATH="${FAKE_HELM}/bin:${PATH}"
}

# khelm builds a LOCAL chart's dependencies into the
# chart directory (Chart.lock, charts/, tmpcharts/) when Helm's dependency
# check fails on the chart as Helm's loader loads it, or one is a file://
# chart. The boundary's ChartRenderer is a gate in place of the project's:
# it asks helm (`helm dependency list`: every row ok or unpacked; `helm
# lint`: no dependency the loaded chart lacks), refuses that render and
# reports the chart; a vendored chart, or a remote one, runs the project's
# ChartRenderer with the same argv. What it cannot check is refused.
@test "the dry run's ChartRenderer gate asks helm and refuses what it cannot clear" {
  _fake_helm
  local chart_plugin="khelm.mgoltzsche.github.com/v2/chartrenderer/ChartRenderer"
  mkdir -p "$(dirname "${KUSTOMIZE_PLUGIN_HOME}/${chart_plugin}")"
  printf '#!/bin/sh\necho "real-chartrenderer $*"\n' > "${KUSTOMIZE_PLUGIN_HOME}/${chart_plugin}"
  chmod +x "${KUSTOMIZE_PLUGIN_HOME}/${chart_plugin}"
  local b="${BATS_TEST_TMPDIR}/boundary"
  mkdir -p "${b}"
  addons::dry_run_boundary "${b}"
  local gate="${b}/plugins/${chart_plugin}"
  [ -x "${gate}" ]
  [ ! -L "${gate}" ]
  local root="${BATS_TEST_TMPDIR}/root"
  mkdir -p "${root}/charts/app/charts"
  printf 'apiVersion: v2\nname: app\nversion: 0.1.0\ndependencies:\n  - name: common\n    version: 0.1.0\n    repository: https://charts.example\n' > "${root}/charts/app/Chart.yaml"
  _gate() { ( cd "${root}" && PATH="${b}/bin:${PATH}" KUSTOMIZE_PLUGIN_CONFIG_STRING="${1}" LOK8S_BOOTSTRAP_DRYRUN_REPORT="${b}/report" "${gate}" cfg </dev/null ); }
  # Each refusal names its cause and the next action; only a dependency
  # that helm does not report as vendored gets the vendor advice.
  local p="lok8s dry-run: chart charts/app:"
  local advice="khelm may build the dependencies into the chart directory. Vendor them into charts/, or pass --allow-generators."
  local needs="helm v3 (3.3 or a later 3.x) is required for the dependency check."
  local use_go="Install helm v3, or use the Go implementation (lok8s.yaml: spec.implementation)."

  # helm says ok (an archive), or unpacked (a directory): the chart renders.
  # Its log lines on stderr and the warning about an extra chart on stdout
  # are not rows of the table.
  : > "${b}/report"
  run _gate "chart: charts/app"
  assert_success
  assert_output "real-chartrenderer cfg"
  [ ! -s "${b}/report" ]
  printf 'common\t0.1.0\thttps://charts.example\tunpacked\n' > "${FAKE_HELM}/deplist"
  run _gate "chart: ${root}/charts/app"
  assert_success

  # Every other status of `helm dependency list` is refused and reported.
  local st
  for st in missing misnamed "wrong version" "invalid version" "too many matches" corrupt; do
    printf 'common\t0.1.0\thttps://charts.example\t%s   \n' "${st}" > "${FAKE_HELM}/deplist"
    : > "${b}/report"
    run _gate "chart: charts/app"
    assert_failure
    assert_output "${p} dependency common: ${st} (helm dependency list). ${advice}"
    [ "$(cat "${b}/report")" = "chart-deps charts/app" ] || { echo "status ${st}: report $(cat "${b}/report")"; return 1; }
  done

  # ok to `helm dependency list`, but the loaded chart lacks it (an archive
  # that .helmignore hides): `helm lint` names it — refused.
  printf 'common\t0.1.0\thttps://charts.example\tok\n' > "${FAKE_HELM}/deplist"
  printf '[WARNING] %s: chart directory is missing these dependencies: common,extra\n' "${root}/charts/app" > "${FAKE_HELM}/lint"
  run _gate "chart: charts/app"
  assert_failure
  assert_output "${p} dependency common,extra: not in the chart that helm loads (helm lint). ${advice}"
  : > "${FAKE_HELM}/lint"

  # What the gate cannot check is refused, each with its own message and
  # next action, never the vendor advice: a chart helm cannot load (the
  # last line of helm's stderr says why), no table, no temp file, a helm
  # that is not v3.3+, no helm at all. helm's own "no dependencies" answer
  # has no table and renders: the loaded chart has nothing to build.
  echo 1 > "${FAKE_HELM}/deplist.rc"
  : > "${b}/report"
  run _gate "chart: charts/app"
  assert_failure
  assert_output "${p} helm cannot load the chart: the chart does not load. Fix the chart so that helm can load it."
  [ "$(cat "${b}/report")" = "chart-deps charts/app" ]
  : > "${FAKE_HELM}/deplist.rc"
  : > "${FAKE_HELM}/table"
  : > "${b}/report"
  run _gate "chart: charts/app"
  assert_failure
  assert_output "${p} helm dependency list printed no dependency table (helm v3.22.1+g0000000). Use helm v3.22.2, or use the Go implementation (lok8s.yaml: spec.implementation)."
  [ "$(cat "${b}/report")" = "chart-deps charts/app" ]
  rm "${FAKE_HELM}/table"
  : > "${b}/report"
  run env TMPDIR="${BATS_TEST_TMPDIR}/no-such-dir" bash -c 'cd "$1" && PATH="$2/bin:${PATH}" KUSTOMIZE_PLUGIN_CONFIG_STRING="chart: charts/app" LOK8S_BOOTSTRAP_DRYRUN_REPORT="$2/report" "$3" cfg </dev/null' _ "${root}" "${b}" "${gate}"
  assert_failure
  assert_output "${p} cannot make a temporary file for the dependency check in ${BATS_TEST_TMPDIR}/no-such-dir. Make sure that this directory exists and is writable."
  [ "$(cat "${b}/report")" = "chart-deps charts/app" ]
  : > "${FAKE_HELM}/table"
  printf 'WARNING: no dependencies at %s/charts/app/charts\n' "${root}" > "${FAKE_HELM}/table"
  run _gate "chart: charts/app"
  assert_success
  assert_output "real-chartrenderer cfg"
  rm "${FAKE_HELM}/table"
  printf 'v4.0.0+g0000000\n' > "${FAKE_HELM}/version"
  run _gate "chart: charts/app"
  assert_failure
  assert_output "${p} ${needs} Found: v4.0.0+g0000000. ${use_go}"
  # helm lint checks the dependencies since helm v3.3.0 (an older one would
  # pass an archive that .helmignore hides).
  printf 'v3.2.4+g0000000\n' > "${FAKE_HELM}/version"
  run _gate "chart: charts/app"
  assert_failure
  assert_output "${p} ${needs} Found: v3.2.4+g0000000. ${use_go}"
  printf 'v3.22.1+g0000000\n' > "${FAKE_HELM}/version"
  # No helm at all: a PATH with yq and the system tools only.
  mkdir -p "${FAKE_HELM}/nohelm"
  ln -s "$(command -v yq)" "${FAKE_HELM}/nohelm/yq"
  run env PATH="${b}/bin:${FAKE_HELM}/nohelm:/usr/bin:/bin" bash -c '[[ -z "$(command -v helm)" || "$(command -v helm)" == "'"${b}"'/bin/helm" ]]'
  assert_success
  run env -C "${root}" PATH="${b}/bin:${FAKE_HELM}/nohelm:/usr/bin:/bin" KUSTOMIZE_PLUGIN_CONFIG_STRING="chart: charts/app" \
    LOK8S_BOOTSTRAP_DRYRUN_REPORT="${b}/report" "${gate}" cfg </dev/null
  assert_failure
  assert_output "${p} ${needs} Found: no helm on PATH. ${use_go}"

  # A file:// dependency is always built: refused, vendored or not, without
  # asking helm (requirements.yaml counts too).
  printf 'dependencies:\n  - name: common\n    version: 0.1.0\n    repository: file://../common\n' > "${root}/charts/app/requirements.yaml"
  printf 'v0.0.0-not-asked\n' > "${FAKE_HELM}/version"
  run _gate "chart: charts/app"
  assert_failure
  assert_output "${p} dependency common is a file:// chart. khelm builds it into the chart directory on each render. Pass --allow-generators to render it."
  printf 'v3.22.1+g0000000\n' > "${FAKE_HELM}/version"

  # A chart without dependencies, and a remote chart (a repository: khelm
  # pulls it into its cache), run. The config file argument stands in when
  # the environment has none.
  run _gate $'repository: https://charts.example\nchart: app'
  assert_success
  printf 'chart: charts/app\n' > "${root}/cfg"
  run _gate ""
  assert_failure
  rm "${root}/charts/app/requirements.yaml"
  printf 'apiVersion: v2\nname: app\nversion: 0.1.0\n' > "${root}/charts/app/Chart.yaml"
  run _gate "chart: charts/app"
  assert_success
  [ ! -e "${root}/charts/app/Chart.lock" ]
}

# The same gate against the real helm v3 on real charts (Helm's loader:
# .helmignore honoured, a subchart named by its metadata). Skips without
# helm v3.3+ locally. CI runs it natively with a pinned helm v3 (ci.yml, Bats
# Unit Tests: "Real-helm bats tests"), where CI=true makes a missing helm v3
# a failure: the argsh container that runs the rest of the suite has no
# helm. The fixtures and their verdicts are the ONE table both suites read
# (internal/render/testdata/chartgate-fixtures.txt; the Go twin is
# TestChartRefusal), so the two cannot drift: a row this test cannot build
# fails it. The cause column pins each refusal's own message.
# bats test_tags=real-helm
@test "the dry run's ChartRenderer gate decides with the real helm on real charts" {
  local version minor
  version="$(helm version --short 2>/dev/null)" || version=""
  minor="${version#v3.}"
  minor="${minor%%.*}"
  # The gate's own requirement: helm v3.3 or a later 3.x.
  if [[ "${version}" != v3.* || ! "${minor}" =~ ^[0-9]+$ ]] || (( 10#${minor} < 3 )); then
    [[ -z "${CI:-}" ]] || { echo "CI has no helm v3.3+ (found: ${version:-none})"; return 1; }
    skip "helm v3.3+ not installed (found: ${version:-none})"
  fi
  export HELM_CACHE_HOME="${BATS_TEST_TMPDIR}/helm/cache" HELM_CONFIG_HOME="${BATS_TEST_TMPDIR}/helm/config" HELM_DATA_HOME="${BATS_TEST_TMPDIR}/helm/data"
  local chart_plugin="khelm.mgoltzsche.github.com/v2/chartrenderer/ChartRenderer"
  mkdir -p "$(dirname "${KUSTOMIZE_PLUGIN_HOME}/${chart_plugin}")"
  printf '#!/bin/sh\necho real-chartrenderer\n' > "${KUSTOMIZE_PLUGIN_HOME}/${chart_plugin}"
  chmod +x "${KUSTOMIZE_PLUGIN_HOME}/${chart_plugin}"
  local b="${BATS_TEST_TMPDIR}/boundary"
  mkdir -p "${b}"
  addons::dry_run_boundary "${b}"
  local gate="${b}/plugins/${chart_plugin}" root="${BATS_TEST_TMPDIR}/root" src="${BATS_TEST_TMPDIR}/src"
  local table="${_PROJECT_ROOT}/internal/render/testdata/chartgate-fixtures.txt"
  [ -f "${table}" ]
  _chart() {  # <dir> <name> [version]: a chart (no version line when empty)
    mkdir -p "${1}/templates"
    printf 'apiVersion: v2\nname: %s\n' "${2}" > "${1}/Chart.yaml"
    [[ -z "${3:-}" ]] || printf 'version: %s\n' "${3}" >> "${1}/Chart.yaml"
    printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: %s\n' "${2}" > "${1}/templates/cm.yaml"
  }
  _dep() {  # <file> [version]: append a redis dependency (no version line when empty)
    printf 'dependencies:\n  - name: redis\n' >> "${1}"
    [[ -z "${2:-}" ]] || printf '    version: "%s"\n' "${2}" >> "${1}"
    printf '    repository: https://charts.example.test\n' >> "${1}"
  }
  _parent() {  # <name> [dependency version|-none]: a chart that needs redis
    _chart "${root}/${1}" "${1}" 0.1.0
    mkdir -p "${root}/${1}/charts"
    case "${2:-}" in
      "") ;;
      -none) _dep "${root}/${1}/Chart.yaml" ;;
      *) _dep "${root}/${1}/Chart.yaml" "${2}" ;;
    esac
  }
  _tgz() { tar -C "$(dirname "${1}")" -czf "${root}/${2}/charts/${3}" "$(basename "${1}")"; }  # <chart dir> <fixture> <archive>
  _sub() { _chart "${root}/${1}/charts/${2}" redis "${3:-}"; }                                  # <fixture> <dir> [version]
  _v1() {
    mkdir -p "${root}/${1}/charts"
    printf 'apiVersion: v1\nname: %s\nversion: 0.1.0\n' "${1}" > "${root}/${1}/Chart.yaml"
    _dep "${root}/${1}/requirements.yaml" 1.0.0
  }
  _filedep() {
    _parent "${1}"
    printf 'dependencies:\n  - name: common\n    version: 0.1.0\n    repository: file://../common\n' >> "${root}/${1}/Chart.yaml"
  }
  _build() {  # <fixture>: build one row of the table; an unknown name fails
    case "${1}" in
      plain) _parent plain ;;
      vendored-tgz) _parent "${1}" 1.0.0; _tgz "${src}/redis/redis" "${1}" redis-1.0.0.tgz ;;
      vendored-dir) _parent "${1}" 1.0.0; _sub "${1}" redis 1.0.0 ;;
      range) _parent "${1}" "~1.0.0"; _tgz "${src}/redis/redis" "${1}" redis-1.0.0.tgz ;;
      v1-vendored) _v1 "${1}"; _sub "${1}" redis 1.0.0 ;;
      missing) _parent "${1}" 1.0.0 ;;
      missing-no-version) _parent "${1}" -none ;;
      helmignored) _parent "${1}" 1.0.0; _tgz "${src}/redis/redis" "${1}" redis-1.0.0.tgz; echo '*.tgz' > "${root}/${1}/.helmignore" ;;
      misnamed) _parent "${1}" 1.0.0; _tgz "${src}/other/redis" "${1}" redis-1.0.0.tgz ;;
      wrong-version) _parent "${1}" 2.0.0; _tgz "${src}/redis/redis" "${1}" redis-1.0.0.tgz ;;
      two-archives) _parent "${1}" ">=1.0.0"; _tgz "${src}/redis/redis" "${1}" redis-1.0.0.tgz; _tgz "${src}/v11/redis" "${1}" redis-1.1.0.tgz ;;
      corrupt) _parent "${1}" 1.0.0; echo x > "${root}/${1}/charts/redis-1.0.0.tgz" ;;
      filedep) _filedep "${1}" ;;
      filedep-vendored) _filedep "${1}"; _chart "${root}/${1}/charts/common" common 0.1.0 ;;
      v1) _v1 "${1}" ;;
      symlinked) _parent "${1}" 1.0.0; ln -s "${src}/redis/redis" "${root}/${1}/charts/redis" ;;
      v2-req) _parent "${1}"; _dep "${root}/${1}/requirements.yaml" 1.0.0; _sub "${1}" redis 1.0.0 ;;
      v2-req-missing) _parent "${1}"; _dep "${root}/${1}/requirements.yaml" 1.0.0 ;;
      dir-and-foo-bar) _parent "${1}" 1.0.0; _sub "${1}" redis 1.0.0; _tgz "${src}/rb/redis-bar" "${1}" redis-bar-2.0.0.tgz ;;
      tgz-and-dir) _parent "${1}" 1.0.0; _tgz "${src}/redis/redis" "${1}" redis-1.0.0.tgz; _sub "${1}" redis 1.0.0 ;;
      two-dirs) _parent "${1}" 1.0.0; _sub "${1}" redis 1.0.0; _sub "${1}" redis2 1.0.0 ;;
      parent-no-version) _chart "${root}/${1}" "${1}"; _dep "${root}/${1}/Chart.yaml" 1.0.0; _sub "${1}" redis 1.0.0 ;;
      sub-no-version) _parent "${1}" 1.0.0; _sub "${1}" redis ;;
      dep-no-version) _parent "${1}" -none; _sub "${1}" redis 1.0.0 ;;
      *) echo "chartgate-fixtures.txt: no bats builder for fixture ${1}"; return 1 ;;
    esac
  }
  _chart "${src}/redis/redis" redis 1.0.0
  _chart "${src}/other/redis" other 1.0.0
  _chart "${src}/v11/redis" redis 1.1.0
  _chart "${src}/rb/redis-bar" redis-bar 2.0.0
  _chart "${root}/common" common 0.1.0   # the file:// target
  _gate() { ( cd "${root}" && PATH="${b}/bin:${PATH}" KUSTOMIZE_PLUGIN_CONFIG_STRING="chart: ./${1}" LOK8S_BOOTSTRAP_DRYRUN_REPORT="${b}/report" "${gate}" cfg </dev/null ); }
  local -A cause_text=(
    [deps]="Vendor them into charts/, or pass --allow-generators."
    [file]="is a file:// chart. khelm builds it into the chart directory on each render. Pass --allow-generators to render it."
    [load]="Fix the chart so that helm can load it."
  )
  local name verdict cause rc n=0 out="${BATS_TEST_TMPDIR}/gate.out" err="${BATS_TEST_TMPDIR}/gate.err"
  while read -r name verdict cause; do
    [[ -n "${name}" && "${name}" != \#* ]] || continue
    n=$((n + 1))
    _build "${name}" || return 1
    : > "${b}/report"
    rc=0
    _gate "${name}" >"${out}" 2>"${err}" || rc=$?
    if [[ "${verdict}" == render ]]; then
      [ "${rc}" -eq 0 ] || { echo "${name}: rc=${rc}: $(cat "${out}" "${err}")"; return 1; }
      [ "$(cat "${out}")" = "real-chartrenderer" ] || { echo "${name}: stdout $(cat "${out}")"; return 1; }
      # helm's log lines (the symlink, the v2 requirements.yaml) are not shown.
      [ ! -s "${err}" ] || { echo "${name}: stderr $(cat "${err}")"; return 1; }
      [ ! -s "${b}/report" ] || { echo "${name}: report $(cat "${b}/report")"; return 1; }
    else
      [ "${rc}" -eq 1 ] || { echo "${name}: rc=${rc}: $(cat "${out}" "${err}")"; return 1; }
      [ "$(cat "${b}/report")" = "chart-deps ./${name}" ] || { echo "${name}: report $(cat "${b}/report")"; return 1; }
      grep -qF -- "${cause_text[${cause}]}" "${err}" || { echo "${name}: want the ${cause} message, stderr: $(cat "${err}")"; return 1; }
      if [[ "${cause}" != deps ]] && grep -qF -- "${cause_text[deps]}" "${err}"; then
        echo "${name}: the vendor advice for a ${cause} refusal: $(cat "${err}")"; return 1
      fi
    fi
    [ ! -e "${root}/${name}/Chart.lock" ] || { echo "${name}: the gate wrote Chart.lock"; return 1; }
  done < "${table}"
  [ "${n}" -ge 20 ] || { echo "only ${n} fixtures read from ${table}"; return 1; }
}

# The gate's refusal through a whole dry run: the entry is inconclusive (not
# an error), the run exits 2, nothing is written into the chart; vendored,
# the same entry renders through the project's ChartRenderer.
@test "bootstrap::apply --dry-run: unvendored chart dependencies are inconclusive" {
  _fake_helm
  local chart_plugin="khelm.mgoltzsche.github.com/v2/chartrenderer/ChartRenderer"
  mkdir -p "$(dirname "${KUSTOMIZE_PLUGIN_HOME}/${chart_plugin}")"
  export REAL_RAN="${BATS_TEST_TMPDIR}/real-ran"
  printf '#!/bin/sh\n: > "%s"\n' "${REAL_RAN}" > "${KUSTOMIZE_PLUGIN_HOME}/${chart_plugin}"
  chmod +x "${KUSTOMIZE_PLUGIN_HOME}/${chart_plugin}"
  mkdir -p "${PATH_BASE}/charts/app/charts"
  printf 'apiVersion: v2\nname: app\nversion: 0.1.0\ndependencies:\n  - name: common\n    version: 0.1.0\n    repository: https://charts.example\n' > "${PATH_BASE}/charts/app/Chart.yaml"
  printf 'common\t0.1.0\thttps://charts.example\tmissing\n' > "${FAKE_HELM}/deplist"
  local dir="${PATH_LOK8S}/addons/app"
  mkdir -p "${dir}"
  printf 'apiVersion: khelm.mgoltzsche.github.com/v2\nkind: ChartRenderer\nmetadata:\n  name: app\nchart: %s\n' "${PATH_BASE}/charts/app" > "${dir}/chart.yaml"
  # kustomize starts the ChartRenderer of its plugin home in the
  # kustomization root, with the generator config.
  kustomize() {
    local d="${@: -1}"
    ( cd "${d}" && KUSTOMIZE_PLUGIN_CONFIG_STRING="$(cat chart.yaml)" \
        "${KUSTOMIZE_PLUGIN_HOME}/khelm.mgoltzsche.github.com/v2/chartrenderer/ChartRenderer" cfg </dev/null ) || return 1
    echo "apiVersion: v1"; echo "kind: ConfigMap"; echo "metadata:"; echo "  name: app"
  }
  export -f kustomize
  write_cluster_spec "app"
  _dry_kubectl_stub 0
  local bootstrap_dry_run=1
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  [ "${status}" -eq 2 ] || { echo "rc=${status}: ${output}"; return 1; }
  assert_line "bootstrap dry-run: app: inconclusive (chart dependencies not vendored)"
  assert_line "bootstrap dry-run: entries=1 unchanged=0 differs=0 rendered=0 skipped=0 inconclusive=1 errors=0 nondeterministic=0"
  [ ! -e "${REAL_RAN}" ]
  [ -z "$(ls -A "${PATH_BASE}/charts/app/charts")" ]

  printf 'common\t0.1.0\thttps://charts.example\tunpacked\n' > "${FAKE_HELM}/deplist"
  _dry_kubectl_stub 0
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  assert_line "bootstrap dry-run: app: unchanged"
  [ -e "${REAL_RAN}" ]
}

# The dry run stacks values in a copy in the boundary
# that keeps symlinks the way the real run's copy does (`cp -r`), a dangling
# one included; the copy is gone after the render.
@test "addons::render --dry-run stacks values in a boundary copy that keeps symlinks like the real run" {
  echo "linked: true" > "${BATS_TEST_TMPDIR}/outside.yaml"
  ln -s "${BATS_TEST_TMPDIR}/outside.yaml" "${ADDON_DIR}/linked.yaml"
  ln -s /nonexistent/lok8s-dangling "${ADDON_DIR}/dangling.yaml"
  export SEEN="${BATS_TEST_TMPDIR}/seen"
  kustomize() {
    local d="${@: -1}"
    { [[ -L "${d}/linked.yaml" ]] && echo linked; [[ -L "${d}/dangling.yaml" ]] && echo dangling; echo "dir=${d}"; } > "${SEEN}"
    echo "apiVersion: v1"; echo "kind: ConfigMap"; echo "metadata:"; echo "  name: x"
  }
  export -f kustomize
  local b="${BATS_TEST_TMPDIR}/boundary"
  mkdir -p "${b}"
  addons::dry_run_boundary "${b}"
  local bootstrap_dry_boundary="${b}" bootstrap_dry_run=1
  run addons::render "${ADDON_DIR}" "lo" "hetzner" ""
  assert_success
  run cat "${SEEN}"
  assert_line linked
  assert_line dangling
  assert_line --regexp "^dir=${b}/tmp/lok8s-addon-"
  [ -z "$(ls -A "${b}/tmp")" ]
  bootstrap_dry_run=0
  run addons::render "${ADDON_DIR}" "lo" "hetzner" ""
  assert_success
  run cat "${SEEN}"
  assert_line linked
  assert_line dangling
}

# A restore.d file that does not decrypt is an error (rc 2), never a warning
# and exit 0: the preview of restore.d would be incomplete.
@test "bootstrap::apply --dry-run: a restore.d decrypt failure is an error (rc 2)" {
  write_cluster_spec "testcni"
  mkdir -p "${PATH_CLUSTERS}/test.lok8s.dev/restore.d"
  echo 'sops: {}' > "${PATH_CLUSTERS}/test.lok8s.dev/restore.d/wildcard-tls.sops.yaml"
  sops() { echo "Failed to get the data key required to decrypt the SOPS file." >&2; return 128; }
  export -f sops
  _dry_kubectl_stub 0
  local bootstrap_dry_run=1
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  [ "${status}" -eq 2 ]
  assert_line "bootstrap dry-run: restore.d: error"
  assert_output --partial "[error] bootstrap: dry-run: restore.d: cannot decrypt wildcard-tls.sops.yaml"
}

# Issue #304: the dry run names the file that does not decrypt, also at
# debug, and never prints the sops stderr (on a MAC mismatch, two unkeyed
# SHA-512 digests of the plaintext). The stub prints obvious fakes. The Go
# twin is TestDryRunRestoreDDecryptFailurePrintsNoSopsText.
@test "bootstrap::apply --dry-run: a restore.d decrypt failure prints no sops text, also at debug" {
  write_cluster_spec "testcni"
  mkdir -p "${PATH_CLUSTERS}/test.lok8s.dev/restore.d"
  echo 'sops: {}' > "${PATH_CLUSTERS}/test.lok8s.dev/restore.d/wildcard-tls.sops.yaml"
  sops() {
    local a b
    a="$(printf '0%.0s' {1..128})"; b="${a//0/1}"
    printf 'MAC mismatch. File has %s, computed %s\n' "${a}" "${b}" >&2
    return 1
  }
  export -f sops
  _dry_kubectl_stub 0
  local bootstrap_dry_run=1
  DEBUG=1 run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  [ "${status}" -eq 2 ]
  assert_line "bootstrap dry-run: restore.d: error"
  assert_line "[error] bootstrap: dry-run: restore.d: cannot decrypt wildcard-tls.sops.yaml"
  assert_output --partial "[debug] "
  refute_output --partial "0000000000000000"
  refute_output --partial "1111111111111111"
  refute_output --partial "MAC mismatch"
  refute_output --partial "[debug] bootstrap: dry-run: restore.d: wildcard-tls.sops.yaml"
}

# The same with REAL sops material when the toolchain has sops, ssh-keygen
# and ssh-to-age: the normal key discovery (SOPS_AGE_KEY) decrypts and the
# file is diffed; another key fails and the run exits 2.
# bats test_tags=real-sops
@test "bootstrap::apply --dry-run: restore.d with real sops (right key diffs, wrong key rc 2)" {
  local t
  for t in sops ssh-keygen ssh-to-age; do
    command -v "${t}" >/dev/null || skip "${t} not installed"
  done
  # The real sops also reads the identities under HOME (the age keys file
  # and the SSH keys of ~/.ssh): HOME goes under the temp dir, then the
  # setup's LOK8S_NONINTERACTIVE comes back.
  isolate_secrets_home
  export LOK8S_NONINTERACTIVE=1
  unset -f sops
  write_cluster_spec "testcni"
  local k="${BATS_TEST_TMPDIR}/k1" k2="${BATS_TEST_TMPDIR}/k2"
  ssh-keygen -q -t ed25519 -N '' -f "${k}" </dev/null
  ssh-keygen -q -t ed25519 -N '' -f "${k2}" </dev/null
  local recipient identity other
  recipient="$(ssh-to-age < "${k}.pub")"
  identity="$(ssh-to-age -private-key -i "${k}")"
  other="$(ssh-to-age -private-key -i "${k2}")"
  mkdir -p "${PATH_CLUSTERS}/test.lok8s.dev/restore.d"
  printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: wildcard-tls\nstringData:\n  tls.key: restored\n' > "${BATS_TEST_TMPDIR}/tls.yaml"
  ( cd "${BATS_TEST_TMPDIR}" && sops --encrypt --age "${recipient}" --input-type yaml --output-type yaml tls.yaml ) \
    > "${PATH_CLUSTERS}/test.lok8s.dev/restore.d/wildcard-tls.sops.yaml" </dev/null
  _dry_kubectl_stub 0 0
  local bootstrap_dry_run=1
  SOPS_AGE_KEY="${identity}" run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  assert_line "bootstrap dry-run: restore.d: unchanged"
  _dry_kubectl_stub 0 0
  SOPS_AGE_KEY="${other}" run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  [ "${status}" -eq 2 ]
  assert_line "bootstrap dry-run: restore.d: error"
}

# --render-dir: a symlinked dir or path component is refused, a fresh dir is
# 0700, the marker must be a regular file, and the run says once that the
# directory holds plaintext Secrets (no ANSI on piped stderr).
@test "bootstrap::apply --dry-run --render-dir hardening" {
  write_cluster_spec "testcni"
  _dry_kubectl_stub 0
  local bootstrap_dry_run=1 target="${BATS_TEST_TMPDIR}/target"
  mkdir -p "${target}"
  ln -s "${target}" "${BATS_TEST_TMPDIR}/link"
  local bootstrap_render_dir="${BATS_TEST_TMPDIR}/link"
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  [ "${status}" -eq 2 ]; assert_output --partial "${BATS_TEST_TMPDIR}/link is a symlink"
  bootstrap_render_dir="${BATS_TEST_TMPDIR}/link/out"
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  [ "${status}" -eq 2 ]; [ ! -e "${target}/out" ]
  [ -z "$(ls -A "${target}")" ]

  bootstrap_render_dir="${BATS_TEST_TMPDIR}/fresh/out"
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  [ "$(stat -c %a "${bootstrap_render_dir}")" = "700" ]
  [ "$(grep -c "bootstrap dry-run: ${bootstrap_render_dir} holds the rendered manifests in plaintext, Secrets included" <<< "${output}")" -eq 1 ]
  ! grep -q $'\033\[' <<< "${output}"

  local d="${BATS_TEST_TMPDIR}/marked"
  mkdir -p "${d}/.lo-dry-run"; echo x > "${d}/01-old.yaml"
  bootstrap_render_dir="${d}"
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  [ "${status}" -eq 2 ]; assert_output --partial "as a regular file"
  [ -f "${d}/01-old.yaml" ]
}

# A dry run leaves no temp file behind: not when it finishes, not when it
# is killed (SIGTERM) in the middle of a render. And it CHAINS the caller's
# EXIT trap instead of replacing it, also a trap that a subshell set.
@test "bootstrap::apply --dry-run leaves no temp files (finished or SIGTERM) and chains the EXIT trap" {
  write_cluster_spec "testcni"
  _dry_kubectl_stub 0
  local tmp="${BATS_TEST_TMPDIR}/tmp"
  mkdir -p "${tmp}"
  ( export TMPDIR="${tmp}"; bootstrap_dry_run=1
    trap 'echo caller-trap-ran > "${BATS_TEST_TMPDIR}/caller-trap"' EXIT
    bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null >/dev/null 2>&1 ) || true
  [ -z "$(ls -A "${tmp}")" ] || { ls -la "${tmp}"; return 1; }
  [ "$(cat "${BATS_TEST_TMPDIR}/caller-trap" 2>/dev/null)" = caller-trap-ran ] \
    || { echo "the EXIT trap of the subshell did not run"; return 1; }

  # The main-shell path: the caller's EXIT trap is still there afterwards.
  export _PROJECT_ROOT
  bash -c '
    source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap" 2>/dev/null
    trap "echo caller" EXIT
    bootstrap::_dry_run_trap /nonexistent/x
    trap -p EXIT
    bootstrap::_dry_run_untrap /nonexistent/x
    trap -p EXIT' > "${BATS_TEST_TMPDIR}/traps" 2>&1 || true
  # The chained trap while the run lasts, the caller's own trap afterwards,
  # and the caller's trap running at exit.
  run cat "${BATS_TEST_TMPDIR}/traps"
  assert_line --index 0 "trap -- 'bootstrap::_keep_status rm -rf -- /nonexistent/x && :; echo caller' EXIT"
  assert_line --index 1 "trap -- 'echo caller' EXIT"
  assert_line --index 2 "caller"

  export SLEPT="${BATS_TEST_TMPDIR}/slept"
  kustomize() { sleep 2; : > "${SLEPT}"; echo "apiVersion: v1"; echo "kind: ConfigMap"; echo "metadata:"; echo "  name: x"; }
  export -f kustomize
  ( export TMPDIR="${tmp}"; bootstrap_dry_run=1
    exec bash -c 'source "${_PROJECT_ROOT}/.lok8s/utils/verbose.sh"; source "${_PROJECT_ROOT}/.lok8s/utils/domain.sh"; source "${_PROJECT_ROOT}/.lok8s/utils/template.sh"; source "${_PROJECT_ROOT}/.lok8s/libs/addons"; source "${_PROJECT_ROOT}/.lok8s/libs/build"; source "${_PROJECT_ROOT}/.lok8s/utils/kapply.sh"; source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap"; bootstrap_dry_run=1 bootstrap::apply test.lok8s.dev "'"${CLUSTER_YAML}"'" "'"${KUBECONFIG_FILE}"'"' \
      </dev/null >/dev/null 2>&1 ) &
  local pid=$!
  local i
  for (( i = 0; i < 50; i++ )); do
    [[ -n "$(ls -A "${tmp}")" ]] && break
    sleep 0.1
  done
  [ -n "$(ls -A "${tmp}")" ]          # the boundary exists mid-run
  kill -TERM "${pid}"
  wait "${pid}" || true
  for (( i = 0; i < 40 && ! -e "${SLEPT}"; i++ )); do sleep 0.1; done
  sleep 0.5
  [ -z "$(ls -A "${tmp}")" ] || { ls -laR "${tmp}"; return 1; }
}

# The EXIT trap of a dry run runs the earlier EXIT trap with the exit status
# of the shell, also under set -e. A subshell chains the EXIT trap that it
# set itself and gets it back afterwards. The EXIT trap of its parent never
# chains: it does not run in the subshell.
@test "bootstrap::_dry_run_trap: the earlier EXIT trap reads the exit status, and a subshell chains its own EXIT trap only" {
  export _PROJECT_ROOT
  local d="${BATS_TEST_TMPDIR}/dry-rc" out="${BATS_TEST_TMPDIR}/dry-rc.out" rc=0
  mkdir -p "${d}"
  bash -c '
    import() { :; }
    source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap" 2>/dev/null
    set -e
    trap "r=\$?; echo caller-rc=\$r; exit \$r" EXIT
    bootstrap::_dry_run_trap "$1"
    exit 7' _ "${d}" > "${out}" 2>&1 || rc=$?
  [ "${rc}" -eq 7 ] || { echo "rc ${rc}"; cat "${out}"; return 1; }
  [ "$(cat "${out}")" = "caller-rc=7" ] || { cat "${out}"; return 1; }
  [ ! -e "${d}" ]

  bash -c '
    import() { :; }
    source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap" 2>/dev/null
    trap "echo parent" EXIT
    ( trap "echo sub-own" EXIT
      bootstrap::_dry_run_trap /nonexistent/x
      trap -p EXIT
      bootstrap::_dry_run_untrap /nonexistent/x
      trap -p EXIT
      exit 0 )
    ( bootstrap::_dry_run_trap /nonexistent/x
      trap -p EXIT
      exit 0 )
    trap - EXIT' > "${out}" 2>&1 || true
  run cat "${out}"
  assert_line --index 0 "trap -- 'bootstrap::_keep_status rm -rf -- /nonexistent/x && :; echo sub-own' EXIT"
  assert_line --index 1 "trap -- 'echo sub-own' EXIT"
  assert_line --index 2 "sub-own"
  assert_line --index 3 "trap -- 'bootstrap::_keep_status rm -rf -- /nonexistent/x && :' EXIT"
  [ "${#lines[@]}" -eq 4 ]
  refute_line "parent"
}

@test "bootstrap::mode_check: the flag dependencies (the lines the Go cli prints)" {
  local dry_run=0 render_dir="" no_diff=0 only="" allow_generators=0 with_restore=0 ignore_nondeterministic=0
  run bootstrap::mode_check 1 0
  assert_success
  dry_run=1; run bootstrap::mode_check 0 0
  assert_failure; assert_output --partial "--dry-run requires --bootstrap"
  dry_run=0 only="cilium"; run bootstrap::mode_check 0 1
  assert_failure; assert_output --partial "--only requires --bootstrap"
  only="" render_dir="x"; run bootstrap::mode_check 1 0
  assert_failure; assert_output --partial "--render-dir requires --dry-run"
  render_dir="" no_diff=1; run bootstrap::mode_check 1 0
  assert_failure; assert_output --partial "--no-diff requires --dry-run"
  no_diff=0 allow_generators=1; run bootstrap::mode_check 0 0
  assert_failure; assert_output --partial "--allow-generators requires --bootstrap"
  run bootstrap::mode_check 1 0
  assert_failure; assert_output --partial "--allow-generators requires --dry-run"
  allow_generators=0 dry_run=1; run bootstrap::mode_check 1 0
  assert_success
  # --with-restore needs --bootstrap AND --only.
  dry_run=0 with_restore=1; run bootstrap::mode_check 0 0
  assert_failure; assert_output --partial "--with-restore requires --bootstrap"
  run bootstrap::mode_check 1 0
  assert_failure; assert_output --partial "--with-restore requires --only"
  with_restore=0 only="cilium"; run bootstrap::mode_check 1 1
  assert_success
  # --ignore-nondeterministic needs --bootstrap AND --dry-run.
  only="" dry_run=0 ignore_nondeterministic=1; run bootstrap::mode_check 0 0
  assert_failure; assert_output --partial "--ignore-nondeterministic requires --bootstrap"
  run bootstrap::mode_check 1 0
  assert_failure; assert_output --partial "--ignore-nondeterministic requires --dry-run"
  dry_run=1; run bootstrap::mode_check 1 0
  assert_success
  # --skip-client-side-owned needs --bootstrap, in a real run and a dry run.
  ignore_nondeterministic=0 dry_run=0 skip_client_side_owned=1; run bootstrap::mode_check 0 0
  assert_failure; assert_output --partial "--skip-client-side-owned requires --bootstrap"
  run bootstrap::mode_check 1 0
  assert_success
  dry_run=1; run bootstrap::mode_check 1 0
  assert_success
  # --no-diff reads no cluster: --skip-client-side-owned is refused with it.
  no_diff=1; run bootstrap::mode_check 1 0
  assert_failure; assert_output --partial "--skip-client-side-owned does not work with --no-diff: --no-diff does not read the cluster"
  skip_client_side_owned=0; run bootstrap::mode_check 1 0
  assert_success
}

# --only GIVEN but blank (every comma-separated value whitespace/empty, OR
# literally "") is an error, never "no filter" — the latter is what an
# ABSENT --only means, and the two must not silently collapse into the
# same full, unfiltered apply (lok8s #268). only_given (the 2nd arg) is
# what main::bootstrap/main::provision derive from the RAW argv
# (bootstrap::_flag_given): a bare `only=""`
# alone can no longer be told apart from "never given" by mode_check, on
# purpose, matching the Go cli's cmd.Flags().Changed("only") fix.
@test "bootstrap::mode_check: --only blank is an error, not 'no filter'" {
  local dry_run=0 render_dir="" no_diff=0 allow_generators=0 with_restore=0
  local only=""
  run bootstrap::mode_check 1 1
  assert_failure; assert_output --partial "--only: no entry names given"
  only=" "
  run bootstrap::mode_check 1 1
  assert_failure; assert_output --partial "--only: no entry names given"
  only=","
  run bootstrap::mode_check 1 1
  assert_failure; assert_output --partial "--only: no entry names given"
  only="cilium"
  run bootstrap::mode_check 1 1
  assert_success
  # only_given=0 (the flag was never on the argv at all) skips the blank
  # check entirely, whatever only happens to hold — that is the ABSENT case.
  only=""
  run bootstrap::mode_check 1 0
  assert_success
}

@test "bootstrap::dispatch --dry-run skips inventory::publish" {
  mkdir -p "${PATH_LOK8S}/drivers/lo"
  printf 'driver::export() { :; }\n' > "${PATH_LOK8S}/drivers/lo/main"
  write_cluster_spec "testcni"
  _dry_kubectl_stub 0
  inventory::publish() { echo "inventory_published"; }
  local bootstrap_dry_run=1
  run bootstrap::dispatch "test.lok8s.dev"
  assert_success
  refute_output --partial "inventory_published"
  assert_output --partial "testcni: unchanged"
}

# --- Accidental side effects, not a security boundary ------------------------
# The Go twin is internal/bootstrap/dryrun_sideeffects_test.go and
# internal/addons/dryrun_*_test.go.

# An entry's env: reaches only the render's processes.
# Exported into the orchestration shell, `env: {stem: ../outside}` redirected
# the render dir's files; addon_dir and kubeconfig were shadowable the same
# way (a dry run and a real run).
@test "bootstrap::apply: an entry's env: cannot shadow the orchestration's variables" {
  write_cluster_spec "testcni:
      env:
        stem: ../outside
        addon_dir: /nonexistent/addon
        kubeconfig: /nonexistent/kubeconfig
        rendered: shadowed"
  _dry_kubectl_stub 0
  local dir="${BATS_TEST_TMPDIR}/out" bootstrap_dry_run=1
  local bootstrap_render_dir="${dir}"
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  assert_line "bootstrap dry-run: testcni: unchanged"
  [ ! -e "${BATS_TEST_TMPDIR}/outside.yaml" ]
  [ ! -e "${BATS_TEST_TMPDIR}/outside.diff" ]
  grep -q 'name: testcni' "${dir}/01-testcni.yaml"
  [ -f "${dir}/01-testcni.diff" ]
  grep -qF -- "kubectl --kubeconfig ${KUBECONFIG_FILE} diff " "${KLOG}"
  ! grep -q nonexistent "${KLOG}"

  # The real run applies with the cluster's kubeconfig.
  bootstrap_dry_run=0 bootstrap_render_dir=""
  export KLOG="${BATS_TEST_TMPDIR}/kubectl.real.log"; : > "${KLOG}"
  kubectl() { echo "kubectl $*" >> "${KLOG}"; [[ " $* " != *" -f - "* ]] || cat >/dev/null; return 0; }
  export -f kubectl
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  grep -qF -- "--kubeconfig ${KUBECONFIG_FILE}" "${KLOG}"
  ! grep -q nonexistent "${KLOG}"
}

# The entry renders twice; an object whose content differs between
# the renders (a chart that mints TLS material per render, as Cilium does) is
# listed as regenerated on every apply. The verdict stays honest (it differs
# on the cluster: exit 1); --ignore-nondeterministic judges the entry
# without it (exit 0 when only it differs), and still lists it. The render
# dir keeps the full render either way.
@test "bootstrap::apply --dry-run lists the objects a chart regenerates on every apply" {
  write_cluster_spec "testcni"
  export RENDERS="${BATS_TEST_TMPDIR}/renders" DIFFIN="${BATS_TEST_TMPDIR}/diff.in"
  : > "${RENDERS}"
  kustomize() {
    echo x >> "${RENDERS}"
    printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: stable\n  namespace: kube-system\n---\napiVersion: v1\nkind: Secret\nmetadata:\n  name: cilium-ca\n  namespace: kube-system\ndata:\n  ca.crt: Q0Et%d\n' "$(wc -l < "${RENDERS}")"
  }
  export KLOG="${BATS_TEST_TMPDIR}/kubectl.log"; : > "${KLOG}"
  kubectl() {
    echo "kubectl $*" >> "${KLOG}"
    local in=""
    [[ " $* " != *" -f - "* ]] || in="$(cat)"
    printf '%s\n' "${in}" > "${DIFFIN}"
    if [[ "${in}" == *cilium-ca* ]]; then _dry_canned_diff; return 1; fi
    return 0
  }
  export -f kustomize kubectl _dry_canned_diff
  local dir="${BATS_TEST_TMPDIR}/out" bootstrap_dry_run=1
  local bootstrap_render_dir="${dir}"
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  [ "${status}" -eq 1 ] || { echo "rc=${status}: ${output}"; return 1; }
  [ "$(wc -l < "${RENDERS}")" -eq 2 ]
  assert_line "bootstrap dry-run: testcni: differs changed=1 new=2 (non-deterministic: 1)"
  assert_line "bootstrap dry-run: testcni: non-deterministic (regenerated on every apply): v1 Secret kube-system/cilium-ca"
  assert_line "bootstrap dry-run: entries=1 unchanged=0 differs=1 rendered=0 skipped=0 inconclusive=0 errors=0 nondeterministic=1"
  grep -q cilium-ca "${dir}/01-testcni.yaml"

  : > "${RENDERS}"
  local bootstrap_ignore_nondet=1
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  assert_line "bootstrap dry-run: testcni: unchanged (non-deterministic: 1)"
  assert_line "bootstrap dry-run: testcni: non-deterministic (regenerated on every apply): v1 Secret kube-system/cilium-ca"
  assert_line "bootstrap dry-run: entries=1 unchanged=1 differs=0 rendered=0 skipped=0 inconclusive=0 errors=0 nondeterministic=1"
  ! grep -q cilium-ca "${DIFFIN}"
  grep -q 'name: stable' "${DIFFIN}"
  grep -q cilium-ca "${dir}/01-testcni.yaml"
}

# The twin of TestDryRunNonDeterministicKeepsTheLastBlock: the diff input
# keeps the final line breaks of its last object. The ConfigMap stable ends
# with a block with the indicator |+ and three line breaks, and the CA
# Secret after it is left out: kubectl diff gets the bytes of stable.
@test "bootstrap::apply --dry-run --ignore-nondeterministic: the diff input keeps the final line breaks of its last object" {
  write_cluster_spec "testcni"
  export RENDERS="${BATS_TEST_TMPDIR}/renders" DIFFIN="${BATS_TEST_TMPDIR}/diff.in"
  export STABLE=$'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: stable\n  namespace: kube-system\ndata:\n  k: |+\n    a\n\n\n'
  : > "${RENDERS}"
  kustomize() {
    echo x >> "${RENDERS}"
    printf '%s---\napiVersion: v1\nkind: Secret\nmetadata:\n  name: cilium-ca\n  namespace: kube-system\ndata:\n  ca.crt: Q0Et%d\n' "${STABLE}" "$(wc -l < "${RENDERS}")"
  }
  kubectl() {
    [[ " $* " == *" diff "* ]] || { [[ " $* " != *" -f - "* ]] || cat >/dev/null; return 0; }
    cat > "${DIFFIN}"
  }
  export -f kustomize kubectl
  local bootstrap_dry_run=1 bootstrap_ignore_nondet=1
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  assert_line "bootstrap dry-run: testcni: unchanged (non-deterministic: 1)"
  printf '%s' "${STABLE}" | cmp -s - "${DIFFIN}" || fail "kubectl diff got: $(cat -A "${DIFFIN}")"
}

# The twin of TestDryRunKeepsTheBytesAtTheEndOfTheRender: the diff input
# keeps the exact bytes at the end of the render, as the apply sends them.
# The ConfigMap stable is the last document of the render and ends with a
# block with the indicator |+ and three line breaks. kubectl diff gets the
# whole render, or with --ignore-nondeterministic the bytes of stable.
@test "bootstrap::apply --dry-run: the diff input keeps the exact bytes at the end of the render" {
  write_cluster_spec "testcni"
  export RENDERS="${BATS_TEST_TMPDIR}/renders" DIFFIN="${BATS_TEST_TMPDIR}/diff.in"
  export STABLE=$'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: stable\n  namespace: kube-system\ndata:\n  k: |+\n    a\n\n\n'
  local secret=$'apiVersion: v1\nkind: Secret\nmetadata:\n  name: cilium-ca\n  namespace: kube-system\ndata:\n  ca.crt: Q0Et1\n' ignore want
  kustomize() {
    echo x >> "${RENDERS}"
    printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: cilium-ca\n  namespace: kube-system\ndata:\n  ca.crt: Q0Et%d\n---\n%s' "$(wc -l < "${RENDERS}")" "${STABLE}"
  }
  kubectl() {
    [[ " $* " == *" diff "* ]] || { [[ " $* " != *" -f - "* ]] || cat >/dev/null; return 0; }
    cat > "${DIFFIN}"
  }
  export -f kustomize kubectl
  local bootstrap_dry_run=1 bootstrap_ignore_nondet
  for ignore in 0 1; do
    : > "${RENDERS}"; rm -f "${DIFFIN}"
    bootstrap_ignore_nondet="${ignore}" want="${STABLE}"
    (( ignore )) || want="${secret}---"$'\n'"${STABLE}"
    run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
    assert_success
    printf '%s' "${want}" | cmp -s - "${DIFFIN}" || fail "ignore=${ignore}: kubectl diff got: $(cat -A "${DIFFIN}")"
  done
}

# The twin of TestApplyAndDryRunSendTheBytesAtTheEndOfTheRender: the real
# apply sends the exact bytes of the render, with the block with the
# indicator |+ at its end, and the dry run diffs the same bytes.
@test "bootstrap::apply: the apply and the dry run send the exact bytes at the end of the render" {
  write_cluster_spec "testcni"
  export RENDERS="${BATS_TEST_TMPDIR}/renders" DIFFIN="${BATS_TEST_TMPDIR}/diff.in" APPLYIN="${BATS_TEST_TMPDIR}/apply.in"
  export STABLE=$'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: stable\n  namespace: kube-system\ndata:\n  k: |+\n    a\n\n\n'
  local render=$'apiVersion: v1\nkind: Secret\nmetadata:\n  name: cilium-ca\n  namespace: kube-system\ndata:\n  ca.crt: Q0Et1\n---\n'"${STABLE}"
  kustomize() {
    echo x >> "${RENDERS}"
    printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: cilium-ca\n  namespace: kube-system\ndata:\n  ca.crt: Q0Et%d\n---\n%s' "$(wc -l < "${RENDERS}")" "${STABLE}"
  }
  # The stdin of the real apply goes to APPLYIN (one apply: a second one
  # appends), the stdin of the diff to DIFFIN.
  kubectl() {
    if [[ " $* " == *" apply "* && " $* " == *" --server-side "* && " $* " != *" --dry-run"* ]]; then cat >> "${APPLYIN}"; return 0; fi
    [[ " $* " == *" diff "* ]] || { [[ " $* " != *" -f - "* ]] || cat >/dev/null; return 0; }
    cat > "${DIFFIN}"
  }
  export -f kustomize kubectl
  : > "${RENDERS}"; : > "${APPLYIN}"
  local bootstrap_dry_run=0 bootstrap_render_dir=""
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  printf '%s' "${render}" | cmp -s - "${APPLYIN}" || fail "kubectl apply got: $(cat -A "${APPLYIN}")"
  : > "${RENDERS}"
  bootstrap_dry_run=1
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  cmp -s "${APPLYIN}" "${DIFFIN}" || fail "kubectl diff got: $(cat -A "${DIFFIN}")"
}

# A deterministic render lists nothing; when --ignore-nondeterministic leaves
# nothing to diff, the entry is unchanged and kubectl is never asked.
@test "bootstrap::apply --dry-run --ignore-nondeterministic: nothing left to diff is unchanged" {
  write_cluster_spec "testcni"
  export RENDERS="${BATS_TEST_TMPDIR}/renders"; : > "${RENDERS}"
  kustomize() {
    echo x >> "${RENDERS}"
    printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: only\ndata:\n  k: %d\n' "$(wc -l < "${RENDERS}")"
  }
  export -f kustomize
  _dry_kubectl_stub 1
  local dir="${BATS_TEST_TMPDIR}/out" bootstrap_dry_run=1 bootstrap_ignore_nondet=1
  local bootstrap_render_dir="${dir}"
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  assert_line "bootstrap dry-run: testcni: unchanged (non-deterministic: 1)"
  assert_line "bootstrap dry-run: testcni: non-deterministic (regenerated on every apply): v1 Secret only"
  [ ! -s "${KLOG}" ]
  [ -f "${dir}/01-testcni.diff" ]
  [ ! -s "${dir}/01-testcni.diff" ]
}

# The pass that removes the non-deterministic objects from the diff input
# can fail. Here a yq function fails for that pass only (the only yq call
# with --header-preprocess=false); each other yq call of the dry run runs
# the real yq. The entry is then an error, not unchanged, and kubectl diff
# does not run. The Go twin returns an error there too.
@test "bootstrap::apply --dry-run --ignore-nondeterministic: a failed pass without the non-deterministic objects is an error" {
  write_cluster_spec "testcni"
  export RENDERS="${BATS_TEST_TMPDIR}/renders" YQ_FAILED="${BATS_TEST_TMPDIR}/yq.failed"
  : > "${RENDERS}"; : > "${YQ_FAILED}"
  kustomize() {
    echo x >> "${RENDERS}"
    printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: stable\n  namespace: kube-system\n---\napiVersion: v1\nkind: Secret\nmetadata:\n  name: cilium-ca\n  namespace: kube-system\ndata:\n  ca.crt: Q0Et%d\n' "$(wc -l < "${RENDERS}")"
  }
  yq() {
    if [[ " $* " == *" --header-preprocess=false "* ]]; then
      cat > /dev/null
      echo x >> "${YQ_FAILED}"
      return 5
    fi
    command yq "$@"
  }
  export -f kustomize yq
  _dry_kubectl_stub 0
  local bootstrap_dry_run=1 bootstrap_ignore_nondet=1
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  [ "${status}" -eq 2 ] || { echo "rc=${status}: ${output}"; return 1; }
  [ "$(wc -l < "${YQ_FAILED}")" -eq 1 ]
  assert_line "[error] bootstrap: testcni: cannot remove the non-deterministic objects from the diff input"
  assert_line "bootstrap dry-run: testcni: error"
  refute_output --partial "testcni: unchanged"
  assert_output --partial " errors=1 "
  [ ! -s "${KLOG}" ]
}

# An entry whose YAML declares a KRM function is marked partial
# (without --enable-exec kustomize skips an exec function silently);
# --allow-generators runs it, so there is no mark then.
@test "bootstrap::apply --dry-run marks an entry that declares a KRM function partial" {
  write_cluster_spec "testcni"
  printf 'metadata:\n  annotations:\n    config.kubernetes.io/function: |\n      exec:\n        path: ./fn\n' > "${ADDON_DIR}/fn.yaml"
  _dry_kubectl_stub 0
  local bootstrap_dry_run=1
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  assert_line "bootstrap dry-run: testcni: unchanged (partial: KRM function skipped)"
  _dry_kubectl_stub 0
  local bootstrap_allow_generators=1
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  assert_line "bootstrap dry-run: testcni: unchanged"
}

# Every render of a run shares ONE run store (0700, in the
# boundary) and the boundary's TMPDIR; a value the plugin updated in the
# store marks the entry non-repeatable like a generated one.
@test "bootstrap::apply --dry-run: the renders share one run store and the boundary's TMPDIR" {
  mkdir -p "${PATH_LOK8S}/addons/second"
  write_cluster_spec "testcni" "second"
  _dry_kubectl_stub 0 0
  export STORES="${BATS_TEST_TMPDIR}/stores"; : > "${STORES}"
  kustomize() {
    printf '%s %s %s\n' "${LOK8S_BOOTSTRAP_DRYRUN_STORE:-}" \
      "$(stat -c %a "${LOK8S_BOOTSTRAP_DRYRUN_STORE:-/nonexistent}" 2>/dev/null)" "${TMPDIR:-}" >> "${STORES}"
    [[ "${@: -1}" != */second ]] || echo "update Secret.app.ns.PASSWORD" >> "${LOK8S_BOOTSTRAP_DRYRUN_REPORT}"
    echo "apiVersion: v1"; echo "kind: ConfigMap"; echo "metadata:"; echo "  name: x"
  }
  export -f kustomize
  local bootstrap_dry_run=1
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  assert_line "bootstrap dry-run: testcni: unchanged"
  assert_line "bootstrap dry-run: second: unchanged (non-repeatable)"
  [ "$(wc -l < "${STORES}")" -eq 4 ]
  [ "$(sort -u "${STORES}" | wc -l)" -eq 1 ]
  run cat "${STORES}"
  assert_line --index 0 --regexp "^/.*/lok8s-dryrun-[A-Za-z0-9]+/store 700 /.*/lok8s-dryrun-[A-Za-z0-9]+/tmp$"
}

# An existing --render-dir that group or others may read is
# tightened to 0700 (stderr says so); the directory is created only after
# the boundary is built, so a refusal there leaves nothing behind.
@test "bootstrap::apply --dry-run tightens an open --render-dir and creates none after a boundary refusal" {
  write_cluster_spec "testcni"
  _dry_kubectl_stub 0
  local dir="${BATS_TEST_TMPDIR}/open" bootstrap_dry_run=1
  mkdir -m 755 "${dir}"
  local bootstrap_render_dir="${dir}"
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  [ "$(stat -c %a "${dir}")" = "700" ]
  assert_line "bootstrap dry-run: ${dir} was 0755: tightened to 0700"

  local plugin="${KUSTOMIZE_PLUGIN_HOME}/secrets.lok8s.dev/v1/secret/Secret"
  mkdir -p "$(dirname "${plugin}")"
  printf '#!/bin/sh\nexit 1\n' > "${plugin}"; chmod +x "${plugin}"
  bootstrap_render_dir="${BATS_TEST_TMPDIR}/fresh"
  _dry_kubectl_stub 0
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  [ "${status}" -eq 2 ]
  assert_output --partial "does not support a dry run"
  [ ! -e "${bootstrap_render_dir}" ]
}

# The real run's skips come first, then the reserved-env check: an
# entry the run skips (a platform-owned addon on a hosted cluster) is
# skipped, not an env error, dry or real.
@test "an entry's env: is checked after the real run's skips (dry run and real run)" {
  export LOK8S_BOOTSTRAP_HOSTED=true
  run bootstrap::_apply_one "cilium" "/nonexistent/addons/cilium" "kubeone" "hetzner" "/kc" "" "" "KUBECONFIG=/tmp/evil"
  assert_success
  assert_output --partial "platform-owned on a hosted cluster"
  refute_output --partial "may not set"
  local bootstrap_dry_run=1 bootstrap_dry_boundary="${BATS_TEST_TMPDIR}/boundary"
  mkdir -p "${bootstrap_dry_boundary}"
  run bootstrap::_dry_run_one "cilium" "/nonexistent/addons/cilium" "kubeone" "hetzner" "/kc" "" "KUBECONFIG=/tmp/evil" "01-cilium"
  assert_success
  assert_line "skipped"
  refute_output --partial "may not set"
}

# --- Non-determinism and the KRM hint -----------------------------------------
# The Go twin is internal/bootstrap/dryrun_union_and_krm_test.go,
# internal/addons/render_test.go and internal/render/chartgate_test.go.

# The staging copy keeps symlinks, and chart.yaml, which the staging
# rewrites, may be a link in the addon: a shared ChartRenderer config. It is
# written as a new private regular file in the copy, and the linked original
# stays byte-identical, in a dry run and in a real run (the same staging
# path). The two values files that the staging writes are new private
# regular files too. The addon cannot hold a file with one of their names
# (the test "addons::render refuses an addon folder that holds a name of its
# copy").
@test "addons::render: the staging never writes through a symlink (dry run and real run)" {
  local shared="${BATS_TEST_TMPDIR}/shared"
  mkdir -p "${shared}"
  printf 'apiVersion: khelm.mgoltzsche.github.com/v2\nkind: ChartRenderer\nmetadata:\n  name: shared\nvalueFiles:\n  - values.yaml\n' > "${shared}/chart.yaml"
  rm -f "${ADDON_DIR}/chart.yaml"
  ln -s "${shared}/chart.yaml" "${ADDON_DIR}/chart.yaml"
  ( cd "${shared}" && sha256sum chart.yaml ) > "${BATS_TEST_TMPDIR}/before"
  export SEEN="${BATS_TEST_TMPDIR}/seen"
  kustomize() {
    local d="${@: -1}" g
    : > "${SEEN}"
    for g in chart.yaml values.inline.yaml values.merged.yaml; do
      if [[ -f "${d}/${g}" && ! -L "${d}/${g}" ]]; then
        echo "${g} $(stat -c %a "${d}/${g}")" >> "${SEEN}"
      else
        echo "${g} not-a-regular-file" >> "${SEEN}"
      fi
    done
    grep -q 'values.merged.yaml' "${d}/chart.yaml" && grep -q 'name: shared' "${d}/chart.yaml" && echo "chart.yaml staged" >> "${SEEN}"
    echo "apiVersion: v1"; echo "kind: ConfigMap"; echo "metadata:"; echo "  name: x"
  }
  export -f kustomize
  local b="${BATS_TEST_TMPDIR}/boundary" dry
  mkdir -p "${b}"
  addons::dry_run_boundary "${b}"
  for dry in 1 0; do
    local bootstrap_dry_boundary="${b}" bootstrap_dry_run="${dry}"
    run addons::render "${ADDON_DIR}" "lo" "hetzner" "inline_marker: inline"
    assert_success
    run cat "${SEEN}"
    assert_line "chart.yaml 600"
    assert_line "values.inline.yaml 600"
    assert_line "values.merged.yaml 600"
    assert_line "chart.yaml staged"
    ( cd "${shared}" && sha256sum -c --quiet "${BATS_TEST_TMPDIR}/before" ) || { echo "dry=${dry}: the shared chart.yaml changed"; return 1; }
    [ -L "${ADDON_DIR}/chart.yaml" ] || { echo "dry=${dry}: chart.yaml is no longer a symlink"; return 1; }
  done
}

# A keep-chomped block scalar (`|+`) keeps its
# trailing newlines as part of the value. As the last value of the merged
# values or of chart.yaml, the staged files keep every one of them (a
# command substitution drops them) — dry run and real run. The bytes are the
# pinned yq's, and the Go twin pins the same ones
# (internal/addons/render_test.go, TestRenderStagingKeepsKeepChompedTrailingNewlines).
@test "addons::render: the staging keeps the trailing newlines of a keep-chomped last value" {
  local dir="${PATH_LOK8S}/addons/kept" want="${BATS_TEST_TMPDIR}/want" dry
  mkdir -p "${dir}" "${want}"
  printf 'apiVersion: khelm.mgoltzsche.github.com/v2\nkind: ChartRenderer\nmetadata:\n  name: kept\nvalueFiles:\n  - values.yaml\nnote: |+\n  beta\n\n' > "${dir}/chart.yaml"
  printf 'base: 1\n' > "${dir}/values.yaml"
  printf 'driver: 2\nkeep: |+\n  alpha\n\n\n' > "${dir}/values.lo.yaml"
  printf 'apiVersion: khelm.mgoltzsche.github.com/v2\nkind: ChartRenderer\nmetadata:\n  name: kept\nvalueFiles:\n  - values.merged.yaml\nnote: |+\n  beta\n\n' > "${want}/chart.yaml"
  printf 'base: 1\ndriver: 2\nkeep: |+\n  alpha\n\n\n' > "${want}/values.merged.yaml"
  export STAGED="${BATS_TEST_TMPDIR}/staged"
  kustomize() {
    local d="${@: -1}"
    rm -rf "${STAGED}"; mkdir -p "${STAGED}"
    cp "${d}/chart.yaml" "${d}/values.merged.yaml" "${STAGED}/"
    echo "apiVersion: v1"; echo "kind: ConfigMap"; echo "metadata:"; echo "  name: x"
  }
  export -f kustomize
  local b="${BATS_TEST_TMPDIR}/boundary"
  mkdir -p "${b}"
  addons::dry_run_boundary "${b}"
  for dry in 1 0; do
    local bootstrap_dry_boundary="${b}" bootstrap_dry_run="${dry}"
    run addons::render "${dir}" "lo" "" ""
    assert_success
    cmp "${want}/values.merged.yaml" "${STAGED}/values.merged.yaml" || { echo "dry=${dry}: $(od -c "${STAGED}/values.merged.yaml")"; return 1; }
    cmp "${want}/chart.yaml" "${STAGED}/chart.yaml" || { echo "dry=${dry}: $(od -c "${STAGED}/chart.yaml")"; return 1; }
  done
}

# An object that only one of the two renders has is
# non-deterministic too (the union of both renders' objects).
@test "bootstrap::apply --dry-run lists an object only the second render has" {
  write_cluster_spec "testcni"
  export RENDERS="${BATS_TEST_TMPDIR}/renders" DIFFIN="${BATS_TEST_TMPDIR}/diff.in"
  : > "${RENDERS}"
  kustomize() {
    echo x >> "${RENDERS}"
    printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: stable\n  namespace: kube-system\n'
    if [[ "$(wc -l < "${RENDERS}")" -eq 2 ]]; then
      printf -- '---\napiVersion: v1\nkind: Secret\nmetadata:\n  name: late\n  namespace: kube-system\n'
    fi
  }
  export KLOG="${BATS_TEST_TMPDIR}/kubectl.log"; : > "${KLOG}"
  kubectl() {
    echo "kubectl $*" >> "${KLOG}"
    local in=""
    [[ " $* " != *" -f - "* ]] || in="$(cat)"
    printf '%s\n' "${in}" > "${DIFFIN}"
    return 0
  }
  export -f kustomize kubectl
  local bootstrap_dry_run=1
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  assert_line "bootstrap dry-run: testcni: unchanged (non-deterministic: 1)"
  assert_line "bootstrap dry-run: testcni: non-deterministic (regenerated on every apply): v1 Secret kube-system/late"
  assert_line --regexp " nondeterministic=1$"
  ! grep -q late "${DIFFIN}"
}

# The KRM hint follows the kustomization graph within the project:
# a function in a base the entry references (../base), in a component, or
# in a transformer file outside the entry's directory marks the entry
# partial; a reference outside the project, or a remote one, is not read
# and marks the entry partial too: the hint cannot
# rule a function out there.
@test "bootstrap::apply --dry-run: the KRM hint follows the kustomization graph" {
  local fn=$'apiVersion: example.test/v1\nkind: Fn\nmetadata:\n  name: fn\n  annotations:\n    config.kubernetes.io/function: |\n      exec:\n        path: ./fn\n'
  local entry="${PATH_LOK8S}/addons/testcni" out
  out="$(mktemp -d)"   # outside the project (PATH_BASE is BATS_TEST_TMPDIR)
  _krm_case() {  # <want: function|unread|none> <kustomization of the entry>
    printf '%s' "${2}" > "${entry}/kustomization.yaml"
    _dry_kubectl_stub 0
    local bootstrap_dry_run=1
    run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
    assert_success
    case "${1}" in
      function) assert_line "bootstrap dry-run: testcni: unchanged (partial: KRM function skipped)" ;;
      unread) assert_line "bootstrap dry-run: testcni: unchanged (partial: a reference outside the project was not inspected)" ;;
      none) assert_line "bootstrap dry-run: testcni: unchanged" ;;
    esac
  }
  write_cluster_spec "testcni"
  mkdir -p "${PATH_BASE}/shared/base" "${PATH_BASE}/shared/comp" "${PATH_BASE}/fns" "${PATH_BASE}/plain" "${out}/base"
  printf 'transformers:\n- fn.yaml\n' > "${PATH_BASE}/shared/base/kustomization.yaml"
  printf '%s' "${fn}" > "${PATH_BASE}/shared/base/fn.yaml"
  printf 'kind: Component\ntransformers:\n- fn.yaml\n' > "${PATH_BASE}/shared/comp/kustomization.yaml"
  printf '%s' "${fn}" > "${PATH_BASE}/shared/comp/fn.yaml"
  printf '%s' "${fn}" > "${PATH_BASE}/fns/fn.yaml"
  printf 'resources:\n- cm.yaml\n' > "${PATH_BASE}/plain/kustomization.yaml"
  printf 'transformers:\n- fn.yaml\n' > "${out}/base/kustomization.yaml"
  printf '%s' "${fn}" > "${out}/base/fn.yaml"
  _krm_case function "resources:"$'\n'"- ${PATH_BASE}/shared/base"$'\n'
  _krm_case function "resources:"$'\n'"- ../../../shared/base"$'\n'
  _krm_case function "components:"$'\n'"- ../../../shared/comp"$'\n'
  _krm_case function "transformers:"$'\n'"- ../../../fns/fn.yaml"$'\n'
  _krm_case none "resources:"$'\n'"- ../../../plain"$'\n'
  # What the hint did not read has its own label.
  _krm_case unread "resources:"$'\n'"- ../../../plain"$'\n'"- https://github.com/example/repo//base?ref=v1"$'\n'
  _krm_case unread "resources:"$'\n'"- ${out}/base"$'\n'
  rm -rf "${out}"
}

# The same cases as the Go twin
# (internal/addons/krm_test.go): the hint reads the kustomization file
# itself (an inline function in an extensionless Kustomization, in the
# entry or in a base), reads no file outside the project (grep -r follows
# no link below the entry), reads regular files only (a FIFO does not block
# it), and a reference or a kustomization file outside the project, or a
# remote reference, marks the entry. An entry outside the project (a peeked
# framework addon) reads its own tree.
#
# An unread reference is its own kind (`unread`, its own
# label), a function anywhere wins over it; a referenced DIRECTORY
# link is followed into the project and marks the entry by what the target
# holds, or as unread when it leaves the project; a reference is
# cleaned lexically before its links resolve, as kustomize does.
@test "bootstrap::_krm_declared: inline functions, links and references outside the project" {
  local fn=$'apiVersion: example.test/v1\nkind: Fn\nmetadata:\n  name: fn\n  annotations:\n    config.kubernetes.io/function: |\n      exec:\n        path: ./fn\n'
  local inline=$'transformers:\n- |-\n  apiVersion: example.test/v1\n  kind: Fn\n  metadata:\n    name: fn\n    annotations:\n      config.kubernetes.io/function: |\n        exec:\n          path: ./fn\n'
  local cm=$'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: x\n'
  local out n=0 c=""
  out="$(mktemp -d)"   # outside the project (PATH_BASE is BATS_TEST_TMPDIR)
  printf '%s' "${fn}" > "${out}/fn.yaml"
  printf 'resources:\n- cm.yaml\n' > "${out}/kustomization.yaml"
  mkdir -p "${out}/base"
  printf 'resources:\n- cm.yaml\n' > "${out}/base/kustomization.yaml"
  _case() {  # a fresh case directory c (in the project) with an entry/
    n=$((n + 1)); c="${PATH_BASE}/krm${n}"
    mkdir -p "${c}/entry"
    printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: entry\n' > "${c}/entry/cm.yaml"
  }
  _base() {  # <dir> <fn|plain>: a base with a KRM function, or a plain one
    mkdir -p "${1}"
    if [[ "${2}" == fn ]]; then
      printf 'transformers:\n- fn.yaml\n' > "${1}/kustomization.yaml"; printf '%s' "${fn}" > "${1}/fn.yaml"
    else
      printf 'resources:\n- cm.yaml\n' > "${1}/kustomization.yaml"; printf '%s' "${cm}" > "${1}/cm.yaml"
    fi
  }
  _want() {  # <function|unread|none> <label>
    local rc=0 got
    got="$(bootstrap::_krm_declared "${c}/entry")" || rc=$?
    if [[ "${1}" == none ]]; then
      [ "${rc}" -ne 0 ] && [ -z "${got}" ] || { echo "${2}: marked ${got}"; return 1; }
    else
      [ "${rc}" -eq 0 ] && [ "${got}" = "${1}" ] || { echo "${2}: got '${got}' (rc ${rc}), want ${1}"; return 1; }
    fi
  }
  _case; printf '%s' "${inline}" > "${c}/entry/Kustomization"
  _want function "inline function in an extensionless Kustomization"
  _case; mkdir -p "${c}/shared/base"; printf '%s' "${inline}" > "${c}/shared/base/Kustomization"
  printf 'resources:\n- ../shared/base\n' > "${c}/entry/kustomization.yaml"
  _want function "inline function in a base's extensionless Kustomization"
  _case; printf 'resources:\n- %s/base\n' "${out}" > "${c}/entry/kustomization.yaml"
  _want unread "a base outside the project"
  _case; printf 'resources:\n- https://example.test/raw/cm.yaml\n' > "${c}/entry/kustomization.yaml"
  _want unread "a remote URL"
  _case; printf 'resources:\n- github.com/example/repo/base?ref=v1\n' > "${c}/entry/kustomization.yaml"
  _want unread "a remote GitHub base"
  _case; printf 'resources:\n- git@github.com:example/repo.git//base\n' > "${c}/entry/kustomization.yaml"
  _want unread "a remote git base"
  _case; mkdir -p "${c}/shared/base"; printf '%s' "${inline}" > "${c}/shared/base/Kustomization"
  printf 'resources:\n- https://example.test/raw/cm.yaml\n- ../shared/base\n' > "${c}/entry/kustomization.yaml"
  _want function "a remote base and a function: the function wins"
  _case; printf 'resources:\n- cm.yaml\n' > "${c}/entry/kustomization.yaml"; ln -s "${out}/fn.yaml" "${c}/entry/fn.yaml"
  _want none "an unreferenced .yaml link to a file outside"
  _case; printf 'transformers:\n- fn.yaml\n' > "${c}/entry/kustomization.yaml"; ln -s "${out}/fn.yaml" "${c}/entry/fn.yaml"
  _want unread "a referenced .yaml link to a file outside"
  _case; mkdir -p "${c}/fns"; printf '%s' "${fn}" > "${c}/fns/fn.yaml"
  printf 'transformers:\n- fn.yaml\n' > "${c}/entry/kustomization.yaml"; ln -s "${c}/fns/fn.yaml" "${c}/entry/fn.yaml"
  _want function "a referenced .yaml link to a file inside"
  _case; mkdir -p "${c}/fns"; printf '%s' "${fn}" > "${c}/fns/fn.yaml"
  printf 'resources:\n- cm.yaml\n' > "${c}/entry/kustomization.yaml"; ln -s "${c}/fns/fn.yaml" "${c}/entry/fn.yaml"
  _want none "an unreferenced .yaml link to a file inside"
  _case; ln -s "${out}/kustomization.yaml" "${c}/entry/kustomization.yaml"
  _want unread "a Kustomization that links outside"
  # Referenced directory links.
  _case; _base "${c}/shared/fnbase" fn; ln -s "${c}/shared/fnbase" "${c}/entry/linked"
  printf 'resources:\n- linked\n' > "${c}/entry/kustomization.yaml"
  _want function "a referenced directory link to a base with a function"
  _case; _base "${c}/shared/plain" plain; ln -s "${c}/shared/plain" "${c}/entry/linked"
  printf 'resources:\n- linked\n' > "${c}/entry/kustomization.yaml"
  _want none "a referenced directory link to a plain base"
  _case; ln -s "${out}/base" "${c}/entry/linked"
  printf 'resources:\n- linked\n' > "${c}/entry/kustomization.yaml"
  _want unread "a referenced directory link out of the project"
  # `l/../fns` is the fns next to the link l, not next to its target.
  _case; mkdir -p "${c}/deep/a"; printf '%s' "${cm}" > "${c}/deep/a/cm.yaml"; ln -s "${c}/deep/a" "${c}/l"
  _base "${c}/fns" fn; _base "${c}/deep/fns" plain
  printf 'resources:\n- ../l/../fns\n' > "${c}/entry/kustomization.yaml"
  _want function "link/../x is cleaned before the link resolves (relative)"
  printf 'resources:\n- %s/l/../fns\n' "${c}" > "${c}/entry/kustomization.yaml"
  _want function "link/../x is cleaned before the link resolves (absolute)"
  _case; mkdir -p "${c}/deep/a"; printf '%s' "${cm}" > "${c}/deep/a/cm.yaml"; ln -s "${c}/deep/a" "${c}/l"
  _base "${c}/fns" plain; _base "${c}/deep/fns" fn
  printf 'resources:\n- ../l/../fns\n' > "${c}/entry/kustomization.yaml"
  _want none "link/../x does not reach the target's sibling"
  _case; printf 'resources:\n- ../nowhere\n' > "${c}/entry/kustomization.yaml"
  _want none "a missing reference"
  _case; _base "${c}/shared/base" plain
  printf 'resources:\n- ../shared/base\n' > "${c}/entry/kustomization.yaml"
  _want none "plain"

  # An entry outside the project reads its own tree.
  local own
  own="$(mktemp -d)"
  mkdir -p "${own}/sub"
  printf 'resources:\n- sub\n' > "${own}/kustomization.yaml"
  printf 'resources:\n- cm.yaml\n' > "${own}/sub/kustomization.yaml"
  printf '%s' "${cm}" > "${own}/sub/cm.yaml"
  ! bootstrap::_krm_declared "${own}" >/dev/null || { echo "a reference into the entry's own directory counted as outside"; return 1; }

  # A FIFO named like YAML, below the entry and referenced: never read.
  _case; printf 'resources:\n- cm.yaml\ntransformers:\n- pipe.yaml\n' > "${c}/entry/kustomization.yaml"
  mkfifo "${c}/entry/pipe.yaml"
  ( rc=0; bootstrap::_krm_declared "${c}/entry" >/dev/null || rc=$?; echo "${rc}" > "${BATS_TEST_TMPDIR}/fifo.rc" ) &
  local pid=$! i
  for (( i = 0; i < 100; i++ )); do [[ ! -s "${BATS_TEST_TMPDIR}/fifo.rc" ]] || break; sleep 0.1; done
  if [[ ! -s "${BATS_TEST_TMPDIR}/fifo.rc" ]]; then
    timeout 2 bash -c ': > "${1}"' _ "${c}/entry/pipe.yaml" || true   # unblock the reader
    wait "${pid}" || true
    echo "the hint blocked on a FIFO"; return 1
  fi
  wait "${pid}"
  [ "$(cat "${BATS_TEST_TMPDIR}/fifo.rc")" -ne 0 ] || { echo "a FIFO marked the entry partial"; return 1; }
  rm -rf "${out}" "${own}"
}

# The `reuse <name>` case (an entry that reads a value another entry of the
# run generated is non-repeatable too) has no bats test here. The `reuse`
# line comes from the Secret plugin, which both implementations run as the
# same binary; a bats stub that writes the line would only repeat the
# report parsing that "the renders share one run store" already covers (an
# `update` line), and passes without the plugin change. The
# plugin's real path is covered in Go:
# kustomize/pkg/cache/dryrun_test.go (TestRunStoreCarriesValuesAcrossPluginProcesses)
# and internal/addons/dryrun_exec_test.go
# (TestDryRunReadingAnotherEntrysValueIsReported: the real kustomize and
# plugin, a producer entry and a consumer entry of one run).

# --- --render-dir with restore.d ----------------------------------------------
# The Go twin is internal/bootstrap/dryrun_renderdir_restore_test.go.

# --render-dir together with restore.d: the render dir is prepared (created,
# or a reused dry-run dir cleared of its owned files) BEFORE the restore.d
# preview, which writes restore.d.{yaml,diff} into it. (a) A dir that does
# not exist yet: restore.d's files land in it and its status is the diff's,
# not an error. (b) A reused dry-run dir with an old restore.d.yaml/.diff
# and a stale entry file: restore.d's files are this run's, the stale entry
# file is gone.
@test "bootstrap::apply --dry-run --render-dir with restore.d (new and reused dir)" {
  write_cluster_spec "testcni"
  mkdir -p "${PATH_CLUSTERS}/test.lok8s.dev/restore.d"
  echo 'sops: {}' > "${PATH_CLUSTERS}/test.lok8s.dev/restore.d/tls.sops.yaml"
  sops() { printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: tls\n'; }
  export -f sops
  local bootstrap_dry_run=1 bootstrap_render_dir="${BATS_TEST_TMPDIR}/fresh/out"

  # (a) a new dir
  _dry_kubectl_stub 1 0   # restore.d differs, testcni unchanged
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  [ "${status}" -eq 1 ] || { echo "rc=${status}: ${output}"; return 1; }
  assert_line "bootstrap dry-run: restore.d: differs changed=1 new=2"
  grep -q 'name: tls' "${bootstrap_render_dir}/restore.d.yaml"
  grep -q '^--- /tmp/LIVE-1/' "${bootstrap_render_dir}/restore.d.diff"

  # (b) a reused dry-run dir with the files of an earlier run
  local d="${BATS_TEST_TMPDIR}/reused"
  mkdir -m 700 "${d}"
  printf 'lok8s dry-run output directory — safe to delete\n' > "${d}/.lo-dry-run"
  echo 'old restore.d manifest' > "${d}/restore.d.yaml"
  echo 'old restore.d diff' > "${d}/restore.d.diff"
  echo 'old entry' > "${d}/05-stale.yaml"
  echo 'old entry diff' > "${d}/05-stale.diff"
  bootstrap_render_dir="${d}"
  _dry_kubectl_stub 0 0   # both unchanged
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  assert_line "bootstrap dry-run: restore.d: unchanged"
  grep -q 'name: tls' "${d}/restore.d.yaml"
  ! grep -q 'old' "${d}/restore.d.yaml"
  [ -f "${d}/restore.d.diff" ] && [ ! -s "${d}/restore.d.diff" ]
  [ ! -e "${d}/05-stale.yaml" ] && [ ! -e "${d}/05-stale.diff" ]
  [ -f "${d}/01-testcni.yaml" ]
}

# --- The check of the field managers (the Go twin: clientside_test.go) ------

# The read of the field managers of a live Namespace demo (the Go twin:
# nsLines; the uid u-ns, the resourceVersion 11): a client-side apply (kubectl-client-side-apply, an Update entry
# that owns the last-applied annotation) created it with the labels app and
# team and the annotation note. That entry owns the label
# kubernetes.io/metadata.name too: the API server set it in the same write.
_csa_ns_read() {
  printf 'O\tv1\tNamespace\t\tdemo\tu-ns\t11\n'
  printf 'M\tkubectl-client-side-apply\tUpdate\t\tv1\t{".":{},"f:app":{},"f:kubernetes.io/metadata.name":{},"f:team":{}}\t{".":{},"f:kubectl.kubernetes.io/last-applied-configuration":{},"f:note":{}}\n'
}

# The render of the entry (the Go twin: csaManifest): the Namespace of the
# read, and a ConfigMap with no client-side writer.
_csa_render() {
  export CSA_RENDER="${1:-both}"
  kustomize() {
    printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: demo\n  labels:\n    app: y\n'
    [[ "${CSA_RENDER}" != both ]] || printf -- '---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: cm\n  namespace: demo\n'
  }
  export -f kustomize
}

# _csa_kubectl_stub [read-1] [read-2]: a kubectl for the check. Read n (a
# get -f - with --show-managed-fields) prints read-n (nothing past the last);
# with CSA_READ_ERR set, it prints that on stderr and exits 1. A diff exits
# ${CSA_DIFF_RC:-0}, an apply 0. KCALLS gets each verb (and the KUBERC of a
# read); stdin.<verb>.<n> keeps the stdin of each diff and apply.
_csa_kubectl_stub() {
  export KCALLS="${BATS_TEST_TMPDIR}/kubectl.calls"; : > "${KCALLS}"
  export CSA_READ_1="${1-}" CSA_READ_2="${2-}"
  kubectl() {
    local in="" n v verb=other
    [[ " $* " != *" -f - "* ]] || in="$(cat)"
    if [[ " $* " == *" get -f - "*" --show-managed-fields "* ]]; then
      echo "read KUBERC=${KUBERC-}" >> "${KCALLS}"
      n="$(grep -c '^read ' "${KCALLS}")"
      v="CSA_READ_${n}"
      printf '%s' "${!v-}"
      if [[ -n "${CSA_READ_ERR:-}" ]]; then echo "${CSA_READ_ERR}" >&2; return 1; fi
      return 0
    fi
    case " $* " in *" diff "*) verb=diff ;; *" apply "*) verb=apply ;; esac
    echo "${verb}" >> "${KCALLS}"
    n="$(grep -c "^${verb}\$" "${KCALLS}")"
    printf '%s\n' "${in}" > "${BATS_TEST_TMPDIR}/stdin.${verb}.${n}"
    if [[ "${verb}" == diff && "${CSA_DIFF_RC:-0}" != 0 ]]; then
      echo "error: the server could not be reached" >&2
      return "${CSA_DIFF_RC}"
    fi
    return 0
  }
  export -f kubectl
}
_csa_calls() { sed 's/ .*//' "${KCALLS}" | paste -sd' ' -; }

# Which objects the check names, and the keys it names: the ones that a
# client-side writer owns and the target does not set, without the keys of
# another manager and without the last-applied annotation. Each name that lo
# prints is escaped. Go: TestClientSideObjectsNamesTheDroppedKeys.
@test "bootstrap::_csa_objects names the writers and the keys that the apply drops" {
  local -r la='"f:kubectl.kubernetes.io/last-applied-configuration":{}'
  local -r w=$'M\tkubectl-client-side-apply\tUpdate\t\tv1\t'
  local -r o=$'O\tv1\tNamespace\t\tdemo\tu-ns\t11\n'
  local -r ns=$'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: demo\n  labels:\n    app: y\n'
  local -r head='Namespace demo: a client-side writer (kubectl-client-side-apply) owns fields; the apply moves them to lo and drops what the target does not set'
  # The status of bootstrap::_csa_objects counts: a pipe into cut would
  # hide it.
  csa() { local out; out="$(bootstrap::_csa_objects "${2}" "${1}")" || return; printf '%s\n' "${out}" | cut -f1; }

  run csa "$(_csa_ns_read)" "${ns}"
  assert_success; assert_output "${head}: label team; annotation note"
  run bootstrap::_csa_objects "${ns}" "$(_csa_ns_read)"
  assert_output "${head}: label team; annotation note"$'\tNamespace demo: left out of the apply (--skip-client-side-owned): a client-side writer (kubectl-client-side-apply) owns fields\t{"g":"","k":"Namespace","s":"","n":"demo","obj":"Namespace demo","ul":["team"],"ua":["note"]}\t["v1 Namespace demo"]'
  # No live object.
  run csa "" "${ns}"
  assert_success; assert_output ""
  # An Apply entry that owns the annotation is no client-side writer.
  run csa "${o}"$'M\tkubectl-last-applied\tApply\t\tv1\t\t{'"${la}"$'}\n' "${ns}"
  assert_output ""
  # The target sets every key: no key named, and no check after the apply.
  run bootstrap::_csa_objects "${ns}" "${o}${w}"'{"f:app":{}}'$'\t{'"${la}"$'}\n'
  assert_output "${head}"$'\tNamespace demo: left out of the apply (--skip-client-side-owned): a client-side writer (kubectl-client-side-apply) owns fields\t-\t["v1 Namespace demo"]'
  # A key that another manager owns too stays.
  run csa "${o}${w}"'{"f:team":{},"f:tier":{}}'$'\t{'"${la}"$'}\nM\tkubectl-label\tUpdate\t\tv1\t{"f:team":{}}\t\n' "${ns}"
  assert_output "${head}: label tier"
  # lo's own Apply entry keeps no key.
  run csa "${o}${w}"'{"f:team":{}}'$'\t{'"${la}"$'}\nM\tkubectl\tApply\t\tv1\t{"f:team":{}}\t\n' "${ns}"
  assert_output "${head}: label team"
  # An entry of the writer with a subresource keeps its keys.
  run csa "${o}${w}"'{"f:team":{}}'$'\t{'"${la}"$'}\nM\tkubectl-client-side-apply\tUpdate\tstatus\tv1\t{"f:team":{}}\t\n' "${ns}"
  assert_output "${head}"
  # Two writers, in order.
  run csa "${o}"$'M\ttilt\tUpdate\t\tv1\t{"f:b":{},"f:a":{}}\t{'"${la}"$'}\n'"${w}"$'\t{'"${la}"$'}\n' "${ns}"
  assert_output "Namespace demo: client-side writers (kubectl-client-side-apply, tilt) own fields; the apply moves them to lo and drops what the target does not set: labels a, b"
  # A namespaced object matches a manifest object with no namespace.
  run bootstrap::_csa_objects $'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: cm\n' $'O\tv1\tConfigMap\tdemo\tcm\tu-cm\t3\n'"${w}"'{"f:team":{}}'$'\t{'"${la}"$'}\n'
  assert_output $'ConfigMap demo/cm: a client-side writer (kubectl-client-side-apply) owns fields; the apply moves them to lo and drops what the target does not set: label team\tConfigMap demo/cm: left out of the apply (--skip-client-side-owned): a client-side writer (kubectl-client-side-apply) owns fields\t{"g":"","k":"ConfigMap","s":"demo","n":"cm","obj":"ConfigMap demo/cm","ul":["team"],"ua":[]}\t["v1 ConfigMap cm"]'
  # An object of another group is not the manifest object: lo cannot find
  # its document. Its label is ?, and its skip text is the [error] line.
  run bootstrap::_csa_objects "${ns}" $'O\tapps/v1\tNamespace\t\tdemo\tu-ns\t11\n'"${w}"'{"f:team":{}}'$'\t{'"${la}"$'}\n'
  assert_success
  assert_output "Namespace demo: a client-side writer (kubectl-client-side-apply) owns fields, and lo cannot find its document in the manifest, so it cannot name the fields that the apply drops"$'\tNamespace demo: a client-side writer (kubectl-client-side-apply) owns fields, and lo cannot find its document in the manifest, so --skip-client-side-owned cannot leave it out\t-\t?'
  # The name label of a Namespace is set by the API server; the same label
  # of another kind is named.
  run csa "${o}${w}"'{"f:kubernetes.io/metadata.name":{},"f:team":{}}'$'\t{'"${la}"$'}\n' "${ns}"
  assert_output "${head}: label team"
  run csa $'O\tv1\tConfigMap\tdemo\tcm\tu-cm\t3\n'"${w}"'{"f:kubernetes.io/metadata.name":{}}'$'\t{'"${la}"$'}\n' $'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: cm\n'
  assert_output "ConfigMap demo/cm: a client-side writer (kubectl-client-side-apply) owns fields; the apply moves them to lo and drops what the target does not set: label kubernetes.io/metadata.name"
  # Only the entry of the writer with the apiVersion of the target moves to
  # lo, and the apply drops its keys. kubectl drops each other Update entry
  # of the writer: its fields stay on the object, so its keys are not
  # named, and it keeps no key of the moved entry. A writer with no entry
  # of that apiVersion moves nothing.
  local -r dep=$'apiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: web\n'
  local -r wa=$'M\tkubectl-client-side-apply\tUpdate\t\tapps/v1\t'
  local -r dh='Deployment demo/web: a client-side writer (kubectl-client-side-apply) owns fields; the apply moves them to lo and drops what the target does not set'
  run csa $'O\tapps/v1\tDeployment\tdemo\tweb\tu-web\t5\n'"${wa}"'{"f:team":{}}'$'\t{'"${la}"$'}\nM\tkubectl-client-side-apply\tUpdate\t\tapps/v1beta2\t{"f:tier":{}}\t\n' "${dep}"
  assert_output "${dh}: label team"
  run csa $'O\tapps/v1\tDeployment\tdemo\tweb\tu-web\t5\n'"${wa}"'{"f:team":{}}'$'\t{'"${la}"$'}\nM\tkubectl-client-side-apply\tUpdate\t\tapps/v1beta2\t{"f:team":{}}\t\n' "${dep}"
  assert_output "${dh}: label team"
  run csa $'O\tapps/v1\tDeployment\tdemo\tweb\tu-web\t5\nM\tkubectl-client-side-apply\tUpdate\t\tapps/v1beta2\t{"f:team":{}}\t{'"${la}"$'}\n' "${dep}"
  assert_output ""
  # Control bytes and backslashes are escaped.
  run csa "${o}"$'M\tevil\e[31m\\\tUpdate\t\tv1\t{"f:k\\u0007x":{}}\t{'"${la}"$'}\n' "${ns}"
  assert_output 'Namespace demo: a client-side writer (evil\x1b[31m\\) owns fields; the apply moves them to lo and drops what the target does not set: label k\x07x'
  # A line of another shape is ignored.
  run csa $'O\tv1\tNamespace\tdemo\nM\tx\tUpdate\t\tv1\t\t{'"${la}"$'}\n'"${o}"$'M\tshort\tUpdate\n'"${w}"$'not json\t{'"${la}"$'}\n' "${ns}"
  assert_output "${head}"
}

# A dry run names each object of a client-side writer, and the entry counts
# as "differs" although kubectl diff finds no change: the diff does not
# show what the apply drops. The read runs with KUBERC=off. Go:
# TestDryRunNamesTheObjectsOfAClientSideWriter, TestDryRunClientSideExitCode.
@test "bootstrap::apply --dry-run: a client-side writer makes the entry differ" {
  write_cluster_spec "testcni"
  _csa_render
  _csa_kubectl_stub "$(_csa_ns_read)"
  local bootstrap_dry_run=1
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  [ "${status}" -eq 1 ] || { echo "rc=${status}: ${output}"; return 1; }
  assert_line "bootstrap dry-run: testcni: differs (client-side owned: 1)"
  assert_output --partial " differs=1 "
  assert_line "[warn] bootstrap: testcni: Namespace demo: a client-side writer (kubectl-client-side-apply) owns fields; the apply moves them to lo and drops what the target does not set: label team; annotation note"
  [ "$(_csa_calls)" = "read diff" ] || { cat "${KCALLS}"; return 1; }
  grep -qx 'read KUBERC=off' "${KCALLS}"
}

# --skip-client-side-owned: the dry run diffs without the objects of a
# client-side writer, as the real run applies without them, and names each
# object. An entry with no other change is unchanged. Go:
# TestDryRunSkipClientSideOwnedDiffsWithoutThem.
@test "bootstrap::apply --dry-run --skip-client-side-owned diffs without them" {
  write_cluster_spec "testcni"
  _csa_render
  _csa_kubectl_stub "$(_csa_ns_read)"
  local bootstrap_dry_run=1 bootstrap_skip_csa=1
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  assert_line "bootstrap dry-run: testcni: unchanged (client-side owned, left out: 1)"
  assert_line "[warn] bootstrap: testcni: Namespace demo: left out of the apply (--skip-client-side-owned): a client-side writer (kubectl-client-side-apply) owns fields"
  run grep -q Namespace "${BATS_TEST_TMPDIR}/stdin.diff.1"
  assert_failure
  grep -q 'name: cm' "${BATS_TEST_TMPDIR}/stdin.diff.1"
}

# A read that fails: a dry run names it only when its diff worked (a diff
# that failed reports the cluster error itself); a missing CRD is no
# failure. Under --skip-client-side-owned the entry is an error. lo never
# prints the kubectl message of the read. Go: TestDryRunReadFailure.
@test "bootstrap::apply --dry-run: a read of the field managers that fails" {
  write_cluster_spec "testcni"
  local -r failed="[warn] bootstrap: testcni: lo cannot read the field managers of the live objects (kubectl get exited 1), so it cannot name the fields that the apply drops"
  local bootstrap_dry_run=1
  _csa_kubectl_stub
  export CSA_READ_ERR="Error from server (Forbidden): namespaces is forbidden"
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  assert_line "bootstrap dry-run: testcni: unchanged"
  assert_line "${failed}"
  refute_output --partial "Forbidden"

  CSA_READ_ERR="error: resource mapping not found for name: x: no matches for kind"
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  assert_line "bootstrap dry-run: testcni: unchanged"
  refute_output --partial "lo cannot read the field managers"

  # A missing CRD next to another error is a read that failed.
  CSA_READ_ERR=$'error: resource mapping not found for name: x: no matches for kind\nError from server (Forbidden): namespaces is forbidden'
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  assert_line "bootstrap dry-run: testcni: unchanged"
  assert_line "${failed}"
  refute_output --partial "Forbidden"

  local bootstrap_skip_csa=1
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  [ "${status}" -eq 2 ] || { echo "rc=${status}: ${output}"; return 1; }
  assert_line "bootstrap dry-run: testcni: error"
  assert_line "[error] bootstrap: testcni: lo cannot read the field managers of the live objects (kubectl get exited 1), so --skip-client-side-owned cannot find the objects to leave out"

  CSA_READ_ERR="Error from server (Forbidden): namespaces is forbidden"
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  [ "${status}" -eq 2 ] || { echo "rc=${status}: ${output}"; return 1; }
  assert_line "bootstrap dry-run: testcni: error"
  assert_line "[error] bootstrap: testcni: lo cannot read the field managers of the live objects (kubectl get exited 1), so --skip-client-side-owned cannot find the objects to leave out"
  refute_output --partial "Forbidden"

  # A diff that fails too: the read ran and failed, the entry is an
  # error, and the read failure is not named.
  bootstrap_skip_csa=0
  export CSA_DIFF_RC=2
  _csa_kubectl_stub
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  [ "${status}" -eq 2 ] || { echo "rc=${status}: ${output}"; return 1; }
  [ "$(_csa_calls)" = "read diff" ] || { cat "${KCALLS}"; return 1; }
  assert_line "bootstrap dry-run: testcni: error"
  refute_output --partial "lo cannot read the field managers"
}

# A read that failed counts as the error of a missing CRD only when each
# line of its stderr is one, empty, or a warning of the API server. Go:
# TestCSARaceOnly.
@test "bootstrap::_csa_race_only: only the lines of a missing CRD and warnings" {
  local -r re='ensure CRDs are installed first|failed calling webhook|no matches for kind|resource mapping not found'
  run bootstrap::_csa_race_only "${re}" $'error: resource mapping not found for name: "x" namespace: "" from "STDIN": no matches for kind "X" in version "example.com/v1"\nensure CRDs are installed first'
  assert_success
  run bootstrap::_csa_race_only "${re}" $'Warning: v1 ComponentStatus is deprecated in v1.19+\n\nerror: resource mapping not found for name: x: no matches for kind'
  assert_success
  run bootstrap::_csa_race_only "${re}" $'error: resource mapping not found for name: x: no matches for kind\nError from server (Forbidden): namespaces is forbidden'
  assert_failure
  run bootstrap::_csa_race_only "${re}" $'Error from server (Forbidden): namespaces is forbidden\nerror: resource mapping not found for name: x: no matches for kind'
  assert_failure
  run bootstrap::_csa_race_only "${re}" ''
  assert_failure
  run bootstrap::_csa_race_only "${re}" 'Warning: v1 ComponentStatus is deprecated in v1.19+'
  assert_failure
  # A line that is not valid UTF-8 is the line of another error, also under
  # a UTF-8 locale: lo reads bytes. Without the locale, bash stays in C and
  # this part proves nothing: skip it with a reason, after the C part ran.
  if ! locale -a 2>/dev/null | grep -qi -E '^c\.utf-?8$'; then
    skip "no C.UTF-8 locale on this host: only the C part ran"
  fi
  export LC_ALL=C.UTF-8
  run bootstrap::_csa_race_only "${re}" $'error: resource mapping not found for name: x: no matches for kind\n\xff Forbidden'
  assert_failure
}

# A manifest that lo cannot read: under --skip-client-side-owned the entry
# fails, else a [warn] line. No object is named or left out, and lo prints
# no message of yq or jq. Go: TestClientSideBeforeManifestThatDoesNotParse.
@test "bootstrap::_csa_before: a manifest that does not parse" {
  local -r bad=$'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: demo\n  labels: [\n'
  _csa_kubectl_stub "$(_csa_ns_read)"
  local bootstrap_skip_csa=1
  run bootstrap::_csa_before testcni "${BATS_TEST_TMPDIR}/kc" "${bad}"
  assert_failure
  assert_output "[error] bootstrap: testcni: lo cannot read the objects of the manifest, so --skip-client-side-owned cannot find the objects to leave out"
  [ "$(_csa_calls)" = "read" ] || { cat "${KCALLS}"; return 1; }
  bootstrap_skip_csa=0
  _csa_kubectl_stub "$(_csa_ns_read)"
  run bootstrap::_csa_before testcni "${BATS_TEST_TMPDIR}/kc" "${bad}"
  assert_success
  assert_output "[warn] bootstrap: testcni: lo cannot read the objects of the manifest, so it cannot name the fields that the apply drops"
  [ "$(_csa_calls)" = "read" ] || { cat "${KCALLS}"; return 1; }
}

# A key twice in a map: the last value counts, as kubectl reads it (the Go
# twin decodes so too). The object is named, and --skip-client-side-owned
# leaves it out: the rest keeps its documents as the render wrote them. lo
# cannot read a map with a tag of its own: kubectl reads it as an object.
# Go: TestClientSideBeforeAKeyTwice.
@test "bootstrap::_csa_before: a key twice in a map" {
  local -r twice=$'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: other\n  name: demo\n  labels:\n    app: y\n'
  local -r cm=$'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: cm\n  name: cm\n  namespace: demo\n'
  run bootstrap::_csa_docs "${twice}---"$'\n'"${cm}"
  assert_success
  assert_output '{"l":"v1 Namespace demo","v":"v1","g":"","k":"Namespace","n":"demo","s":"","lk":["app"],"ak":[]}
{"l":"v1 ConfigMap demo/cm","v":"v1","g":"","k":"ConfigMap","n":"cm","s":"demo","lk":[],"ak":[]}'
  run bootstrap::_csa_docs $'!thing\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: cm\n'
  assert_failure; assert_output ""
  _csa_kubectl_stub "$(_csa_ns_read)"
  local bootstrap_skip_csa=1 _csa_manifest="" _csa_named=0 _csa_left_out=0 _csa_failed=0
  local -a _csa_checks=()
  bootstrap::_csa_before testcni "${BATS_TEST_TMPDIR}/kc" "${twice}---"$'\n'"${cm}" > "${BATS_TEST_TMPDIR}/out" 2>&1
  [ "${_csa_left_out}" -eq 1 ] || { cat "${BATS_TEST_TMPDIR}/out"; return 1; }
  [[ "${_csa_manifest}" != *Namespace* && "${_csa_manifest}" == *$'  name: cm\n  name: cm\n'* ]] || { echo "${_csa_manifest}"; return 1; }
  [ "$(cat "${BATS_TEST_TMPDIR}/out")" = "[warn] bootstrap: testcni: Namespace demo: left out of the apply (--skip-client-side-owned): a client-side writer (kubectl-client-side-apply) owns fields" ] || { cat "${BATS_TEST_TMPDIR}/out"; return 1; }
}

# bootstrap::_csa_after prints no message of jq: it can quote a name. The
# Go twin runs no jq (clientSideAfter).
@test "bootstrap::_csa_after prints no message of jq" {
  _csa_kubectl_stub "$(_csa_ns_read)"
  jq() { cat > /dev/null; echo "jq: error: CANARY-MANIFEST-VALUE" >&2; return 5; }
  run bootstrap::_csa_after testcni "${BATS_TEST_TMPDIR}/kc" $'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: demo\n' \
    '{"g":"","k":"Namespace","s":"","n":"demo","obj":"Namespace demo","ul":["team"],"ua":[]}'
  assert_success
  assert_output ""
  [ "$(_csa_calls)" = "read" ] || { cat "${KCALLS}"; return 1; }
}

# A Namespace of the manifest with a namespace that holds a line break:
# kubectl reads it (a Namespace has no namespace), and the label of its
# manifest object holds the line break. --skip-client-side-owned leaves it
# out, and lo prints no value of the manifest. Go:
# TestClientSideBeforeAStrayNamespaceWithALineBreak.
@test "bootstrap::_csa_before: a stray namespace with a line break" {
  local -r m=$'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: demo\n  namespace: "x\\nevil"\n  labels:\n    app: y\n---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: cm\n  namespace: demo\n'
  _csa_kubectl_stub "$(_csa_ns_read)"
  local bootstrap_skip_csa=1 _csa_manifest="" _csa_named=0 _csa_left_out=0 _csa_failed=0
  local -a _csa_checks=()
  bootstrap::_csa_before testcni "${BATS_TEST_TMPDIR}/kc" "${m}" > "${BATS_TEST_TMPDIR}/out" 2>&1
  [ "${_csa_left_out}" -eq 1 ] || { cat "${BATS_TEST_TMPDIR}/out"; return 1; }
  [[ "${_csa_manifest}" != *Namespace* && "${_csa_manifest}" == *"name: cm"* ]] || { echo "${_csa_manifest}"; return 1; }
  [ "$(cat "${BATS_TEST_TMPDIR}/out")" = "[warn] bootstrap: testcni: Namespace demo: left out of the apply (--skip-client-side-owned): a client-side writer (kubectl-client-side-apply) owns fields" ] || { cat "${BATS_TEST_TMPDIR}/out"; return 1; }
  bootstrap_skip_csa=0
  _csa_kubectl_stub "$(_csa_ns_read)"
  bootstrap::_csa_before testcni "${BATS_TEST_TMPDIR}/kc" "${m}" > "${BATS_TEST_TMPDIR}/out" 2>&1
  [ "$(cat "${BATS_TEST_TMPDIR}/out")" = "[warn] bootstrap: testcni: Namespace demo: a client-side writer (kubectl-client-side-apply) owns fields; the apply moves them to lo and drops what the target does not set: label team; annotation note" ] || { cat "${BATS_TEST_TMPDIR}/out"; return 1; }
}

# A stray namespace that holds a NUL byte: the label of the object stays
# JSON up to yq, so --skip-client-side-owned leaves the Namespace out. Go:
# TestClientSideBeforeAStrayNamespaceWithANUL.
@test "bootstrap::_csa_before: a stray namespace with a NUL byte" {
  local -r m=$'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: demo\n  namespace: "x\\0evil"\n---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: cm\n  namespace: demo\n'
  _csa_kubectl_stub "$(_csa_ns_read)"
  local bootstrap_skip_csa=1 _csa_manifest="" _csa_named=0 _csa_left_out=0 _csa_failed=0
  local -a _csa_checks=()
  bootstrap::_csa_before testcni "${BATS_TEST_TMPDIR}/kc" "${m}" > "${BATS_TEST_TMPDIR}/out" 2>&1
  [ "${_csa_left_out}" -eq 1 ] || { cat "${BATS_TEST_TMPDIR}/out"; return 1; }
  [[ "${_csa_manifest}" != *Namespace* && "${_csa_manifest}" == *"name: cm"* ]] || { echo "${_csa_manifest}"; return 1; }
  [ "$(cat "${BATS_TEST_TMPDIR}/out")" = "[warn] bootstrap: testcni: Namespace demo: left out of the apply (--skip-client-side-owned): a client-side writer (kubectl-client-side-apply) owns fields" ] || { cat "${BATS_TEST_TMPDIR}/out"; return 1; }
}

# An object of a client-side writer whose document lo cannot find in the
# manifest: kubectl reads the items of a List, lo does not. Under
# --skip-client-side-owned the entry fails (lo cannot leave the object
# out), else a [warn] line names it and counts it. A map with a tag of its
# own: kubectl reads it as an object, so lo cannot read the manifest, and
# it names no object. Go: TestClientSideBeforeNoDocument.
@test "bootstrap::_csa_before: an object with no document, and a map with a tag of its own" {
  local -r list=$'apiVersion: v1\nkind: List\nitems:\n- apiVersion: v1\n  kind: Namespace\n  metadata:\n    name: demo\n'
  local -r tagged=$'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: cm\n  namespace: demo\n--- !thing\napiVersion: v1\nkind: Namespace\nmetadata:\n  name: demo\n'
  local -r head="bootstrap: testcni: Namespace demo: a client-side writer (kubectl-client-side-apply) owns fields, and lo cannot find its document in the manifest, so "
  local -r unread="bootstrap: testcni: lo cannot read the objects of the manifest, so "
  local -a manifests=("${list}" "${list}" "${tagged}" "${tagged}") skips=(1 0 1 0) rcs=(1 0 1 0) named=(0 1 0 0)
  local -a want=("[error] ${head}--skip-client-side-owned cannot leave it out" "[warn] ${head}it cannot name the fields that the apply drops"
    "[error] ${unread}--skip-client-side-owned cannot find the objects to leave out" "[warn] ${unread}it cannot name the fields that the apply drops")
  local bootstrap_skip_csa _csa_manifest _csa_named _csa_left_out _csa_failed i rc
  local -a _csa_checks
  for i in "${!manifests[@]}"; do
    _csa_kubectl_stub "$(_csa_ns_read)"
    bootstrap_skip_csa="${skips[i]}" _csa_manifest="" _csa_named=0 _csa_left_out=0 _csa_failed=0 rc=0
    _csa_checks=()
    bootstrap::_csa_before testcni "${BATS_TEST_TMPDIR}/kc" "${manifests[i]}" > "${BATS_TEST_TMPDIR}/out" 2>&1 || rc=$?
    [ "${rc}" -eq "${rcs[i]}" ] && [ "$(cat "${BATS_TEST_TMPDIR}/out")" = "${want[i]}" ] \
      && [ "${_csa_named}" -eq "${named[i]}" ] && [ "${_csa_left_out}" -eq 0 ] && [ "${#_csa_checks[@]}" -eq 0 ] \
      || { echo "row ${i}: rc ${rc}, named ${_csa_named}: $(cat "${BATS_TEST_TMPDIR}/out")" >&2; return 1; }
    (( rc != 0 )) || [ "${_csa_manifest}" = "${manifests[i]}" ] || { echo "row ${i}: the manifest changed" >&2; return 1; }
  done
}

# A real run names each object of a client-side writer before the apply,
# and after the apply reads again and names the keys that the apply
# dropped. No object of a client-side writer: one read, no line. Go:
# TestApplyOneNamesTheDroppedKeys, TestApplyOneWithoutAClientSideWriterReadsOnce.
@test "bootstrap::_apply_one: a client-side writer is named before the apply and the dropped keys after it" {
  write_cluster_spec "testcni"
  _csa_render
  _csa_kubectl_stub "$(_csa_ns_read)" $'O\tv1\tNamespace\t\tdemo\tu-ns\t11\nM\tkubectl\tApply\t\tv1\t{"f:app":{}}\t\nM\tkubectl-last-applied\tApply\t\tv1\t\t{"f:kubectl.kubernetes.io/last-applied-configuration":{}}\n'
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  assert_output --partial "[warn] bootstrap: testcni: Namespace demo: a client-side writer (kubectl-client-side-apply) owns fields; the apply moves them to lo and drops what the target does not set: label team; annotation note"
  assert_output --partial "[warn] bootstrap: testcni: Namespace demo: the apply dropped label team; annotation note"
  [ "$(_csa_calls)" = "read apply read" ] || { cat "${KCALLS}"; return 1; }
  [ "$(grep -c '^read KUBERC=off$' "${KCALLS}")" -eq 2 ]
  grep -q 'kind: Namespace' "${BATS_TEST_TMPDIR}/stdin.apply.1"

  _csa_kubectl_stub $'O\tv1\tConfigMap\tdemo\tcm\tu-cm\t3\nM\tkubectl\tApply\t\tv1\t\t\n'
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  refute_output --partial "client-side"
  [ "$(_csa_calls)" = "read apply" ] || { cat "${KCALLS}"; return 1; }
}

# --skip-client-side-owned: the apply gets the render without the objects
# of a client-side writer, each named. With no object left there is no
# apply. A read that fails only for a missing CRD leaves out the objects
# that it read. A read that fails stops the entry before the apply.
# Without the flag, a read that fails is a [warn] line, and the apply
# runs. Go: TestApplyOneSkipClientSideOwned.
@test "bootstrap::_apply_one --skip-client-side-owned leaves them out of the apply" {
  write_cluster_spec "testcni"
  _csa_render
  _csa_kubectl_stub "$(_csa_ns_read)"
  local bootstrap_skip_csa=1
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  assert_output --partial "[warn] bootstrap: testcni: Namespace demo: left out of the apply (--skip-client-side-owned): a client-side writer (kubectl-client-side-apply) owns fields"
  [ "$(_csa_calls)" = "read apply" ] || { cat "${KCALLS}"; return 1; }
  run grep -q Namespace "${BATS_TEST_TMPDIR}/stdin.apply.1"
  assert_failure
  grep -q 'name: cm' "${BATS_TEST_TMPDIR}/stdin.apply.1"

  # Nothing is left.
  _csa_render ns
  _csa_kubectl_stub "$(_csa_ns_read)"
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  [ "$(_csa_calls)" = "read" ] || { cat "${KCALLS}"; return 1; }

  # The read fails only for a missing CRD: the object that it read is left
  # out.
  _csa_render
  _csa_kubectl_stub "$(_csa_ns_read)"
  export CSA_READ_ERR="error: resource mapping not found for name: x: no matches for kind"
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  assert_output --partial "[warn] bootstrap: testcni: Namespace demo: left out of the apply (--skip-client-side-owned): a client-side writer (kubectl-client-side-apply) owns fields"
  [ "$(_csa_calls)" = "read apply" ] || { cat "${KCALLS}"; return 1; }
  run grep -q Namespace "${BATS_TEST_TMPDIR}/stdin.apply.1"
  assert_failure

  # The read fails.
  _csa_render
  _csa_kubectl_stub
  export CSA_READ_ERR="Error from server (Forbidden)"
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_failure
  assert_output --partial "[error] bootstrap: testcni: lo cannot read the field managers of the live objects (kubectl get exited 1), so --skip-client-side-owned cannot find the objects to leave out"
  refute_output --partial "Forbidden"
  [ "$(_csa_calls)" = "read" ] || { cat "${KCALLS}"; return 1; }

  # The read fails without the flag.
  bootstrap_skip_csa=0
  _csa_kubectl_stub
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  assert_output --partial "[warn] bootstrap: testcni: lo cannot read the field managers of the live objects (kubectl get exited 1), so it cannot name the fields that the apply drops"
  [ "$(_csa_calls)" = "read apply" ] || { cat "${KCALLS}"; return 1; }
}

# --- The chart's own values ---------------------------------------------------
# When lo stacks, the valueFiles and the values: map of chart.yaml go under
# lo's own files: the listed files < the values: map < values.yaml <
# values.<kind>.yaml < values.<provider>.yaml < inline. An own file that
# chart.yaml lists is merged once, at its listed place. The Go twin is
# internal/addons/stack_test.go.

# _stage_capture: a kustomize stub that copies the staged chart.yaml and
# values.merged.yaml of the copy to ${STAGED}, and writes the folder that it
# built to ${STAGED}/dir. TMPDIR goes to a folder of the test, so that a
# test can check that the render leaves no temp file.
_stage_capture() {
  export STAGED="${BATS_TEST_TMPDIR}/staged" TMPDIR="${BATS_TEST_TMPDIR}/tmp"
  mkdir -p "${TMPDIR}"
  kustomize() {
    local d="${@: -1}"
    rm -rf "${STAGED}"; mkdir -p "${STAGED}"
    cp "${d}/chart.yaml" "${d}/values.merged.yaml" "${STAGED}/"
    printf '%s\n' "${d}" > "${STAGED}/dir"
    echo "apiVersion: v1"; echo "kind: ConfigMap"; echo "metadata:"; echo "  name: x"
  }
  export -f kustomize
}

# _merged_is <key> <value>: the staged values.merged.yaml holds value at key.
_merged_is() {
  local got
  got="$(yq -r ".${1} // \"missing\"" "${STAGED}/values.merged.yaml")"
  [[ "${got}" == "${2}" ]] || { echo "merged .${1} = ${got}, want ${2}"; cat "${STAGED}/values.merged.yaml"; return 1; }
}

# _no_temp_left: the render left no lok8s-* file or folder in TMPDIR.
_no_temp_left() {
  local left
  left="$(compgen -G "${TMPDIR}/lok8s-*")" || left=""
  [[ -z "${left}" ]] || { echo "left in TMPDIR: ${left}"; return 1; }
}

@test "addons::render stacks the listed files of chart.yaml under the own files" {
  local dir="${PATH_LOK8S}/addons/app"
  mkdir -p "${dir}" "${PATH_LOK8S}/addons/shared"
  printf 'only_listed_base: base\nlisted_order: base\nshared_all: listed\n' > "${PATH_LOK8S}/addons/shared/base.yaml"
  printf 'only_extra: extra\nlisted_order: extra\n' > "${dir}/extra.yaml"
  printf 'kind: ChartRenderer\nmetadata:\n  name: app\nvalueFiles:\n  - ../shared/base.yaml\n  - extra.yaml\n' > "${dir}/chart.yaml"
  printf 'shared_all: own\n' > "${dir}/values.yaml"
  printf 'only_driver: driver\n' > "${dir}/values.lo.yaml"
  _stage_capture
  run addons::render "${dir}" "lo" "" "inline_marker: inline"
  assert_success
  [ "$(cat "${STAGED}/dir")" != "${dir}" ]
  _merged_is only_listed_base base
  _merged_is only_extra extra
  _merged_is listed_order extra
  _merged_is shared_all own
  _merged_is only_driver driver
  _merged_is inline_marker inline
  [ "$(yq -o=json -I=0 '.valueFiles' "${STAGED}/chart.yaml")" = '["values.merged.yaml"]' ]
  [ "$(yq -r '.metadata.name' "${STAGED}/chart.yaml")" = "app" ]
  _no_temp_left
}

@test "addons::render merges a listed own file once, at its listed place (plain name, other spelling, link)" {
  local dir="${PATH_LOK8S}/addons/app" shared="${PATH_LOK8S}/addons/shared" listed
  _stage_capture
  for listed in values.yaml ./values.yaml ../shared/app.yaml; do
    rm -rf "${dir}" "${shared}"
    mkdir -p "${dir}" "${shared}"
    printf 'kind: ChartRenderer\nvalueFiles:\n  - %s\n  - override.yaml\n' "${listed}" > "${dir}/chart.yaml"
    printf 'key: override\n' > "${dir}/override.yaml"
    if [[ "${listed}" == ../* ]]; then
      printf 'key: own\nonly_own: own\n' > "${shared}/app.yaml"
      ln -s "${shared}/app.yaml" "${dir}/values.yaml"
    else
      printf 'key: own\nonly_own: own\n' > "${dir}/values.yaml"
    fi
    run addons::render "${dir}" "lo" "" ""
    assert_success
    _merged_is key override || { echo "listed: ${listed}"; return 1; }
    _merged_is only_own own
    # The layers themselves: the own file is not in the stack a second
    # time, also not where it would merge to the same result.
    addons::_own_value_files "${dir}" lo ""
    addons::_value_stack "${dir}" "${BATS_TEST_TMPDIR}/chart-values" "${_ADDONS_OWN[@]}"
    [[ "${#_ADDONS_STACK[@]}" == 2 && "${_ADDONS_STACK[0]}" == "${dir}/${listed}" && "${_ADDONS_STACK[1]}" == "${dir}/override.yaml" ]] \
      || { echo "listed: ${listed}"; declare -p _ADDONS_STACK; return 1; }
  done
}

# A path with a character above the control characters (an accented letter,
# a no-break space) is a plain path. chart.yaml writes each character as it
# is: lo stacks no \u escape (_ADDONS_DQ_ESCAPES). The Go twin is
# TestValueStackTakesAPlainNonASCIIPath.
@test "addons::_value_stack takes a plain non-ASCII path" {
  local dir="${PATH_LOK8S}/addons/app" listed
  mkdir -p "${dir}"
  listed="${dir}/caf"$'\xc3\xa9\xc2\xa0'"listed.yaml"
  printf 'kind: ChartRenderer\nvalueFiles:\n  - "%s"\n' "caf"$'\xc3\xa9\xc2\xa0'"listed.yaml" > "${dir}/chart.yaml"
  printf 'only_listed: listed\n' > "${listed}"
  addons::_value_stack "${dir}" "${BATS_TEST_TMPDIR}/chart-values"
  [[ "${#_ADDONS_STACK[@]}" == 1 && "${_ADDONS_STACK[0]}" == "${listed}" ]] || { declare -p _ADDONS_STACK; return 1; }
}

# A read of the valueFiles list of chart.yaml that fails, or that ends
# before the last element or before the end line (also with a cut path:
# b.yam is on disk too), is an error ("failed to read"), never a stack with
# fewer files or another file. The Go twin (addons.ValueStack) reads
# chart.yaml in one parse and has no such read.
@test "addons::_value_stack refuses a valueFiles list that yq does not read in full" {
  local dir="${PATH_LOK8S}/addons/app" mode
  mkdir -p "${dir}"
  printf 'kind: ChartRenderer\nvalueFiles:\n  - a.yaml\n  - b.yaml\n' > "${dir}/chart.yaml"
  printf 'a: 1\n' > "${dir}/a.yaml"
  printf 'b: 1\n' > "${dir}/b.yaml"
  printf 'b: 2\n' > "${dir}/b.yam"
  addons::_value_stack "${dir}" "${BATS_TEST_TMPDIR}/chart-values"
  [[ "${#_ADDONS_STACK[@]}" == 2 && "${_ADDONS_STACK[1]}" == "${dir}/b.yaml" ]] || { declare -p _ADDONS_STACK; return 1; }
  for mode in fail cut chop; do
    _yq_cut '(.valueFiles | length), .valueFiles[]' "${mode}"
    run addons::_value_stack "${dir}" "${BATS_TEST_TMPDIR}/chart-values"
    unset -f yq
    assert_failure
    assert_output --partial "addons::render: failed to read ${dir}/chart.yaml"
    [[ "$(wc -l < "${YQ_CUT_LOG}")" == 1 ]] || { echo "${mode}: the stub ran $(wc -l < "${YQ_CUT_LOG}") times"; return 1; }
  done
}

# A read of the valueFiles list of chart.yaml that fails, or that ends
# before the last path or before the end line (also with a cut path: b.yam
# is on disk too), fails the walk of the inputs of the entry, with the file
# and the field named: never fewer inputs or another input. The Go twin
# (inputWalk.chartValueFiles) reads chart.yaml in one parse and has no such
# read.
@test "bootstrap::_in_chart_values fails the walk on a valueFiles list that yq does not read in full" {
  local dir="${BATS_TEST_TMPDIR}/entry" mode _BS_IN_KEY=app _BS_INPUTS_ERR=""
  local -a _BS_INPUTS=()
  mkdir -p "${dir}"
  printf 'kind: ChartRenderer\nvalueFiles:\n  - a.yaml\n  - b.yaml\n' > "${dir}/chart.yaml"
  printf 'a: 1\n' > "${dir}/a.yaml"
  printf 'b: 1\n' > "${dir}/b.yaml"
  printf 'b: 2\n' > "${dir}/b.yam"
  bootstrap::_in_chart_values "${dir}"
  [[ "${#_BS_INPUTS[@]}" == 2 && "${_BS_INPUTS[0]}" == */a.yaml && "${_BS_INPUTS[1]}" == */b.yaml ]] \
    || { declare -p _BS_INPUTS; return 1; }
  for mode in fail cut chop; do
    _BS_INPUTS=() _BS_INPUTS_ERR=""
    _yq_cut '] | (length, .[])' "${mode}"
    if bootstrap::_in_chart_values "${dir}"; then
      unset -f yq
      echo "${mode}: the walk passed: $(declare -p _BS_INPUTS)"
      return 1
    fi
    unset -f yq
    [[ "${_BS_INPUTS_ERR}" == *"/chart.yaml"*", and lo cannot parse its field valueFiles" ]] \
      || { echo "${mode}: ${_BS_INPUTS_ERR}"; return 1; }
    [[ "$(wc -l < "${YQ_CUT_LOG}")" == 1 ]] || { echo "${mode}: the stub ran $(wc -l < "${YQ_CUT_LOG}") times"; return 1; }
  done
}

@test "addons::render stacks an absolute listed file and a listed file with a colon in its name" {
  local dir="${PATH_LOK8S}/addons/app" abs="${BATS_TEST_TMPDIR}/abs.yaml"
  mkdir -p "${dir}"
  printf 'only_abs: abs\n' > "${abs}"
  printf 'only_colon: colon\n' > "${dir}/a:b.yaml"
  printf 'kind: ChartRenderer\nvalueFiles:\n  - "%s"\n  - a:b.yaml\n' "${abs}" > "${dir}/chart.yaml"
  printf 'only_own: own\n' > "${dir}/values.yaml"
  _stage_capture
  run addons::render "${dir}" "lo" "" ""
  assert_success
  _merged_is only_abs abs
  _merged_is only_colon colon
  _merged_is only_own own
}

@test "addons::render stacks the values: map of chart.yaml and removes it from the copy" {
  local dir="${PATH_LOK8S}/addons/app"
  mkdir -p "${dir}"
  printf 'only_listed: listed\nmap_vs_listed: listed\n' > "${dir}/listed.yaml"
  printf 'kind: ChartRenderer\nmetadata:\n  name: app\nvalueFiles:\n  - listed.yaml\nvalues:\n  only_map: map\n  map_vs_listed: map\n  map_vs_own: map\n  map_vs_inline: map\n' > "${dir}/chart.yaml"
  printf 'map_vs_own: own\n' > "${dir}/values.yaml"
  _stage_capture
  run addons::render "${dir}" "lo" "" "map_vs_inline: inline"
  assert_success
  _merged_is only_listed listed
  _merged_is only_map map
  _merged_is map_vs_listed map
  _merged_is map_vs_own own
  _merged_is map_vs_inline inline
  [ "$(yq -r 'has("values")' "${STAGED}/chart.yaml")" = "false" ]
  [ "$(yq -o=json -I=0 '.valueFiles' "${STAGED}/chart.yaml")" = '["values.merged.yaml"]' ]
  [ "$(yq -r '.metadata.name' "${STAGED}/chart.yaml")" = "app" ]
  _no_temp_left
}

# With no own value file and no inline values, nothing stacks: khelm renders
# chart.yaml in place and reads its valueFiles itself. lo does not check
# them (the listed file here is not there).
@test "addons::render renders in place and reads no listed file when nothing stacks" {
  local dir="${PATH_LOK8S}/addons/app"
  mkdir -p "${dir}"
  printf 'kind: ChartRenderer\nvalueFiles:\n  - missing.yaml\nvalues:\n  a: 1\n' > "${dir}/chart.yaml"
  export SEEN="${BATS_TEST_TMPDIR}/seen"
  kustomize() {
    printf '%s\n' "${@: -1}" > "${SEEN}"
    echo "apiVersion: v1"; echo "kind: ConfigMap"; echo "metadata:"; echo "  name: x"
  }
  export -f kustomize
  run addons::render "${dir}" "lo" "" ""
  assert_success
  [ "$(cat "${SEEN}")" = "${dir}" ]
}

# What lo cannot stack stops the render before any mktemp and any write,
# and before kustomize, with an error that names chart.yaml and the cause.
# The test watches the staging parent folder (TMPDIR) with its stamp
# (_stamp): a file that the render makes and removes again changes the
# stamp. The _copy_spy spies are a second check. The Go twin is
# TestValueStackRefusesWhatLoCannotStack, with the same rows.
@test "addons::render refuses what it cannot stack in chart.yaml before any mktemp or write" {
  local dir="${PATH_LOK8S}/addons/app" i before after
  local chart="${dir}/chart.yaml"
  mkdir -p "${dir}/sub"
  printf 'a: 1\n' > "${dir}/values.yaml"
  ln -s "${dir}/gone.yaml" "${dir}/dangling.yaml"
  local -a charts=(
    'valueFiles: listed.yaml\n'
    'valueFiles:\n  a: b\n'
    'valueFiles:\n  - 1\n'
    'valueFiles:\n  - [a]\n'
    'valueFiles:\n  - ~\n'
    'valueFiles:\n  - ""\n'
    'valueFiles:\n  - https://example.com/values.yaml\n'
    'valueFiles:\n  - oci://example.com/charts/values\n'
    'valueFiles:\n  - missing.yaml\n'
    'valueFiles:\n  - sub\n'
    'valueFiles:\n  - dangling.yaml\n'
    'values:\n  - a\n'
    'values: text\n'
    'valueFiles: [broken\n'
    'kind: ChartRenderer\n---\nkind: Other\n'
    'valueFiles:\n  - listed.yaml\n---\n'
    '<<: {valueFiles: [listed.yaml]}\n'
    'values:\n  <<: {a: 1}\n'
    'kind: ChartRenderer\n"<<": a string key\n'
    'valueFiles: &v [listed.yaml]\nother: *v\n'
    'metadata: &m {name: app}\n'
    # An anchor name that only yq reads is YAML that lo cannot read.
    'metadata: &m.x {name: app}\n'
    'valueFiles:\n  - "a\\nb"\n'
    'valueFiles:\n  - ""\n  - "a\\tb"\n'
    # A C1 control character can come only as an escape that lo does not
    # stack (a raw one is not YAML, and a raw NEL is a line break), so the
    # form check refuses chart.yaml before the check of the element.
    'valueFiles:\n  - "a\\u0085b"\n'
    '!!binary dmFsdWVz: {policyAuditMode: true}\n'
    '!!str values: {a: 1}\n'
    '! values: {a: 1}\n'
    'values: !custom {x: 1}\n'
    'values: ! {x: 1}\n'
    'metadata:\n  name: !!binary YXBw\n'
    'values: {a: !<tag:yaml.org,2002:str> x}\n'
    'values: !!str {x: 1}\n'
    'valueFiles: !!map [listed.yaml]\n'
    '[! a]: 1\n'
    '[values]: {a: 1}\n'
    'values: {{a: 1}: 1}\n'
    'a: &k values\n*k : {a: 1}\n'
    # An explicit key (? at the start of a line), also of a key in a block
    # style or of a key that is not a scalar, is YAML that lo cannot read.
    '? values\n: {a: 1}\n'
    '? |\n  values\n: {a: 1}\n'
    '? [values]\n: {a: 1}\n'
    'values:\n  on: 1\n'
    '- values\n'
    # A key twice is YAML that lo cannot read, before each other form.
    'values: {a: 1}\nvalues: {a: 2}\n'
    'metadata:\n  name: a\n  name: b\n'
    'values: {a: ! 1}\nvalues: {a: 2}\n'
    'values: {a: 1}\nvalues: {a: ! 2}\n'
  )
  local -a wants=(
    "${chart} valueFiles: must be a list of file paths (got str)"
    "${chart} valueFiles: must be a list of file paths (got map)"
    "${chart} valueFiles: each element must be a file path string (got int)"
    "${chart} valueFiles: each element must be a file path string (got seq)"
    "${chart} valueFiles: each element must be a file path string (got null)"
    "${chart} valueFiles: empty element, each element must be a file path"
    "${chart} valueFiles: not a local file: https://example.com/values.yaml (lo stacks local files only)"
    "${chart} valueFiles: not a local file: oci://example.com/charts/values (lo stacks local files only)"
    "${chart} valueFiles: file not found: ${dir}/missing.yaml"
    "${chart} valueFiles: not a regular file: ${dir}/sub"
    "${chart} valueFiles: file not found: ${dir}/dangling.yaml"
    "${chart} values: must be a map (got seq)"
    "${chart} values: must be a map (got str)"
    "${chart} holds YAML that lo cannot read, which lo does not stack"
    "${chart} holds more than one YAML document, which lo does not stack"
    "${chart} holds more than one YAML document, which lo does not stack"
    "${chart} holds a merge key (<<), which lo does not stack"
    "${chart} holds a merge key (<<), which lo does not stack"
    "${chart} holds a merge key (<<), which lo does not stack"
    "${chart} holds a YAML anchor or alias, which lo does not stack"
    "${chart} holds a YAML anchor or alias, which lo does not stack"
    "${chart} holds YAML that lo cannot read, which lo does not stack"
    "${chart} valueFiles: an element holds a line break or another control character (lo stacks a file path without them)"
    "${chart} valueFiles: an element holds a line break or another control character (lo stacks a file path without them)"
    "${chart} holds YAML that lo cannot read, which lo does not stack"
    "${chart} holds a YAML tag, which lo does not stack"
    "${chart} holds a YAML tag, which lo does not stack"
    "${chart} holds a YAML tag, which lo does not stack"
    "${chart} holds a YAML tag, which lo does not stack"
    "${chart} holds a YAML tag, which lo does not stack"
    "${chart} holds a YAML tag, which lo does not stack"
    "${chart} holds a YAML tag, which lo does not stack"
    "${chart} holds a YAML tag, which lo does not stack"
    "${chart} holds a YAML tag, which lo does not stack"
    "${chart} holds a YAML tag, which lo does not stack"
    "${chart} holds a mapping key that is not a scalar, which lo does not stack"
    "${chart} holds a mapping key that is not a scalar, which lo does not stack"
    "${chart} holds a YAML anchor or alias, which lo does not stack"
    "${chart} holds YAML that lo cannot read, which lo does not stack"
    "${chart} holds YAML that lo cannot read, which lo does not stack"
    "${chart} holds YAML that lo cannot read, which lo does not stack"
    "${chart} holds a plain mapping key that YAML can read as a number, a bool, a null or a date, which lo does not stack"
    "${chart} holds a document that is not a mapping, which lo does not stack"
    "${chart} holds YAML that lo cannot read, which lo does not stack"
    "${chart} holds YAML that lo cannot read, which lo does not stack"
    "${chart} holds YAML that lo cannot read, which lo does not stack"
    "${chart} holds YAML that lo cannot read, which lo does not stack"
  )
  [[ "${#charts[@]}" == "${#wants[@]}" ]] || { echo "${#charts[@]} charts, ${#wants[@]} wants"; return 1; }
  export KCALLS="${BATS_TEST_TMPDIR}/kustomize.calls" TMPDIR="${BATS_TEST_TMPDIR}/tmp"
  mkdir -p "${TMPDIR}"
  : > "${KCALLS}"
  kustomize() { echo "kustomize $*" >> "${KCALLS}"; }
  export -f kustomize
  _copy_spy
  for i in "${!charts[@]}"; do
    printf '%b' "${charts[i]}" > "${chart}"
    _aged "${TMPDIR}"
    before="$(_stamp "${TMPDIR}")"
    run addons::render "${dir}" "lo" "" "inline_marker: inline"
    after="$(_stamp "${TMPDIR}")"
    assert_failure
    assert_output --partial "addons::render: ${wants[i]}"
    [[ "${before}" == "${after}" ]] || { echo "the render wrote in TMPDIR before the refusal of chart ${i}:"; echo "${before}"; echo "${after}"; return 1; }
    [ ! -s "${COPYLOG}" ] || { echo "a mktemp or a write came before the refusal of chart ${i}:"; cat "${COPYLOG}"; return 1; }
  done
  unset -f mktemp cp
  [ ! -s "${KCALLS}" ] || { cat "${KCALLS}"; return 1; }
  _no_temp_left
}

# _copy_spy: each mktemp (a temp file or a temp folder), each cp and each
# addons::_write_staged fails and writes a line to ${COPYLOG}. A render that
# makes a temp file or folder, or writes a staged file, before a refusal
# then fails with another error, and the line shows it. The spies are the
# second check of the refusal tests: the first one is the stamp of the
# staging parent folder (_stamp), which also sees a write that the render
# removes before it returns. The Go twin is the stagingTemp seam in
# internal/addons/stack_test.go.
_copy_spy() {
  export COPYLOG="${BATS_TEST_TMPDIR}/copy.log"
  : > "${COPYLOG}"
  mktemp() { echo "mktemp $*" >> "${COPYLOG}"; return 1; }
  cp() { echo "cp $*" >> "${COPYLOG}"; return 1; }
  addons::_write_staged() { echo "write $*" >> "${COPYLOG}"; return 1; }
  export -f mktemp cp
}

# _aged <folder>: sets the modification time of the folder to 2000-01-01. A
# write in the folder then moves it to now, also when the clock has not
# ticked since the stamp. The Go twin is agedFolder in
# internal/addons/stack_test.go.
_aged() {
  touch -d @946684800 -- "${1}"
}

# _stamp <folder>: prints the modification time and the ctime of the folder
# (in nanoseconds, GNU stat) and the inode and the name of each entry. A
# file that is made in the folder and removed again changes the stamp. The
# Go twin is folderStamp in internal/addons/folderstamp_linux_test.go.
_stamp() {
  stat -c '%y|%z' -- "${1}"
  find "${1}" -mindepth 1 -maxdepth 1 -printf '%i %P\n' | LC_ALL=C sort
}

# The Go twin is TestFolderStampSeesAWriteThatIsRemovedAgain.
@test "_stamp sees a file that is made and removed again" {
  local d="${BATS_TEST_TMPDIR}/stamp" before
  mkdir -p "${d}"
  _aged "${d}"
  before="$(_stamp "${d}")"
  [[ "$(_stamp "${d}")" == "${before}" ]]
  printf 'a: 1\n' > "${d}/lok8s-addon-x"
  rm -f -- "${d}/lok8s-addon-x"
  [[ "$(_stamp "${d}")" != "${before}" ]] || { echo "the stamp did not change: ${before}"; return 1; }
}

# When lo stacks, a values file of the stack (a listed file or an own file)
# or the inline values with a form that is not on the allow-list
# (addons::_form_problem) stop the render, and so do the chart.yaml forms
# that lo refuses. Each refusal comes before the first mktemp and the first
# write. The test watches the staging parent folder (TMPDIR of a real run,
# the tmp folder of the boundary of a dry run) with its stamp (_stamp): a
# file that the render makes and removes again changes the stamp. The
# _copy_spy spies are a second check. The Go twin is
# TestRenderRefusesAFormThatLoDoesNotStackBeforeAnyWrite, with the same rows.
@test "addons::render refuses a form that lo does not stack, before any mktemp or write" {
  local dir i w staging before after b="${BATS_TEST_TMPDIR}/boundary"
  # Each case: the chart.yaml lines after kind, the files as name=content
  # (the content goes through printf %b, a | comes between two files), the
  # inline values, a dry run (1) or not (0), and the error. CHART is the
  # chart.yaml of the case, DIR its addon folder.
  local -a charts=(
    ''
    ''
    ''
    ''
    'valueFiles:\n  - listed.yaml\n'
    ''
    ''
    'valueFiles:\n  - listed.yaml\n'
    ''
    ''
    ''
    ''
    ''
    ''
    'valueFiles:\n  - listed.yaml\n'
    ''
    'valueFiles:\n  - listed.yaml\n'
    ''
    ''
    'valueFiles:\n  - listed.yaml\n'
    ''
    ''
    ''
    ''
    ''
    ''
    ''
    ''
    ''
    '!!binary dmFsdWVz: {a: 1}\n'
    'values: {a: 1}\nvalues: {a: 2}\n'
    'metadata: &m {name: app}\n'
    'values:\n  <<: {a: 1}\n'
    'valueFiles:\n  - missing.yaml\n'
    ''
    ''
    ''
    ''
    ''
    ''
  )
  local -a files=(
    'values.yaml=a: !!binary eA==\n'
    'values.yaml=a: !!binary eA==\n'
    'values.yaml=a: ! 12\n'
    'values.yaml=a: !!str 12\n'
    'listed.yaml=!!int 1: a\n|values.yaml=b: 1\n'
    'values.yaml=a: 1\n|values.lo.yaml=a: !x 1\n'
    'values.yaml=!!binary eA==: base\n|values.lo.yaml=eA==: layer\n'
    'listed.yaml=x-labels: &labels\n  tier: base\npool:\n  <<: *labels\n|values.yaml=b: 1\n'
    'values.yaml=a: &a.b 1\n'
    'values.yaml=a: &x {k: 1}\n|values.lo.yaml=a: 2\nb: *x\n'
    'values.yaml=a: *b\n'
    'values.yaml=<<: {a: 1}\n'
    'values.yaml="<<": {a: 1}\n'
    'values.yaml=a:\n  1: x\n'
    'listed.yaml=yes: 1\n|values.yaml=b: 1\n'
    'values.yaml=a: {x: 1}\na: {z: 2}\n'
    'listed.yaml="a": 1\na: 2\n|values.yaml=b: 1\n'
    'values.yaml=[a]: 1\n'
    'values.yaml=? a\n: 1\n'
    'listed.yaml=first: 1\n---\nsecond: 2\n|values.yaml=b: 1\n'
    'values.yaml=a: 1\n---\n'
    'values.yaml=a: 1\n--- []\n'
    'values.yaml=a: [\n'
    'values.yaml=- a\n'
    ''
    ''
    ''
    ''
    ''
    'values.yaml=a: 1\n'
    'values.yaml=a: 1\n'
    'values.yaml=a: 1\n'
    'values.yaml=a: 1\n'
    'values.yaml=a: 1\n'
    'values.yaml=a: 1\n|values.merged.yaml=b: 1\n'
    'values.yaml=a: [:x]\n'
    'values.yaml=k: {a: :x}\n'
    'values.yaml=a:\n\tb: 1\n'
    'values.yaml=k:\n  - \tx\n'
    'values.yaml=a: [?a]\n'
  )
  local -a inlines=(
    ''
    ''
    ''
    ''
    ''
    ''
    ''
    ''
    ''
    ''
    ''
    ''
    ''
    ''
    ''
    ''
    ''
    ''
    ''
    ''
    ''
    ''
    ''
    ''
    'a: !!binary eA=='
    $'a: 1\na: 2'
    $'a: &x 1\nb: *x'
    'a: ['
    'off: 1'
    ''
    ''
    ''
    ''
    ''
    ''
    ''
    ''
    ''
    ''
    ''
  )
  local -a dry=(0 1 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0)
  local -a wants=(
    "DIR/values.yaml holds a YAML tag, which lo does not stack"
    "DIR/values.yaml holds a YAML tag, which lo does not stack"
    "DIR/values.yaml holds a YAML tag, which lo does not stack"
    "DIR/values.yaml holds a YAML tag, which lo does not stack"
    "DIR/listed.yaml holds a YAML tag, which lo does not stack"
    "DIR/values.lo.yaml holds a YAML tag, which lo does not stack"
    "DIR/values.yaml holds a YAML tag, which lo does not stack"
    "DIR/listed.yaml holds a YAML anchor or alias, which lo does not stack"
    "DIR/values.yaml holds YAML that lo cannot read, which lo does not stack"
    "DIR/values.yaml holds a YAML anchor or alias, which lo does not stack"
    "DIR/values.yaml holds YAML that lo cannot read, which lo does not stack"
    "DIR/values.yaml holds a merge key (<<), which lo does not stack"
    "DIR/values.yaml holds a merge key (<<), which lo does not stack"
    "DIR/values.yaml holds a plain mapping key that YAML can read as a number, a bool, a null or a date, which lo does not stack"
    "DIR/listed.yaml holds a plain mapping key that YAML can read as a number, a bool, a null or a date, which lo does not stack"
    "DIR/values.yaml holds YAML that lo cannot read, which lo does not stack"
    "DIR/listed.yaml holds YAML that lo cannot read, which lo does not stack"
    "DIR/values.yaml holds a mapping key that is not a scalar, which lo does not stack"
    "DIR/values.yaml holds YAML that lo cannot read, which lo does not stack"
    "DIR/listed.yaml holds more than one YAML document, which lo does not stack"
    "DIR/values.yaml holds more than one YAML document, which lo does not stack"
    "DIR/values.yaml holds more than one YAML document, which lo does not stack"
    "DIR/values.yaml holds YAML that lo cannot read, which lo does not stack"
    "DIR/values.yaml holds a document that is not a mapping, which lo does not stack"
    "the inline values for DIR hold a YAML tag, which lo does not stack"
    "the inline values for DIR hold YAML that lo cannot read, which lo does not stack"
    "the inline values for DIR hold a YAML anchor or alias, which lo does not stack"
    "the inline values for DIR hold YAML that lo cannot read, which lo does not stack"
    "the inline values for DIR hold a plain mapping key that YAML can read as a number, a bool, a null or a date, which lo does not stack"
    "CHART holds a YAML tag, which lo does not stack"
    "CHART holds YAML that lo cannot read, which lo does not stack"
    "CHART holds a YAML anchor or alias, which lo does not stack"
    "CHART holds a merge key (<<), which lo does not stack"
    "CHART valueFiles: file not found: DIR/missing.yaml"
    "DIR holds values.merged.yaml, and lo writes a file with this name in its copy of the folder. Rename the file"
    "DIR/values.yaml holds YAML that lo cannot read, which lo does not stack"
    "DIR/values.yaml holds YAML that lo cannot read, which lo does not stack"
    "DIR/values.yaml holds YAML that lo cannot read, which lo does not stack"
    "DIR/values.yaml holds YAML that lo cannot read, which lo does not stack"
    "DIR/values.yaml holds YAML that lo cannot read, which lo does not stack"
  )
  [[ "${#charts[@]}" == "${#wants[@]}" && "${#files[@]}" == "${#wants[@]}" \
     && "${#inlines[@]}" == "${#wants[@]}" && "${#dry[@]}" == "${#wants[@]}" ]] \
    || { echo "the arrays differ in length"; return 1; }
  export KCALLS="${BATS_TEST_TMPDIR}/kustomize.calls" TMPDIR="${BATS_TEST_TMPDIR}/tmp"
  mkdir -p "${TMPDIR}" "${b}/tmp"
  : > "${KCALLS}"
  kustomize() { echo "kustomize $*" >> "${KCALLS}"; }
  export -f kustomize
  _copy_spy
  local kv bootstrap_dry_boundary="" bootstrap_dry_run=0
  local -a pairs=()
  for i in "${!wants[@]}"; do
    dir="${PATH_LOK8S}/addons/app${i}"
    mkdir -p "${dir}"
    printf 'kind: ChartRenderer\n%b' "${charts[i]}" > "${dir}/chart.yaml"
    pairs=()
    [[ -z "${files[i]}" ]] || IFS='|' read -r -a pairs <<< "${files[i]}"
    for kv in "${pairs[@]+"${pairs[@]}"}"; do
      printf '%b' "${kv#*=}" > "${dir}/${kv%%=*}"
    done
    bootstrap_dry_run="${dry[i]}" bootstrap_dry_boundary="" staging="${TMPDIR}"
    (( ! dry[i] )) || { bootstrap_dry_boundary="${b}"; staging="${b}/tmp"; }
    _aged "${staging}"
    before="$(_stamp "${staging}")"
    run addons::render "${dir}" "lo" "" "${inlines[i]}"
    after="$(_stamp "${staging}")"
    assert_failure 1
    w="${wants[i]//CHART/${dir}/chart.yaml}"
    assert_output --partial "addons::render: ${w//DIR/${dir}}"
    [[ "${before}" == "${after}" ]] || { echo "the render wrote in ${staging} before the refusal of case ${i}:"; echo "${before}"; echo "${after}"; return 1; }
    [ ! -s "${COPYLOG}" ] || { echo "a mktemp or a write came before the refusal of case ${i}:"; cat "${COPYLOG}"; return 1; }
  done
  unset -f mktemp cp
  [ ! -s "${KCALLS}" ] || { cat "${KCALLS}"; return 1; }
  _no_temp_left
  [ -z "$(ls -A "${b}/tmp")" ] || { ls -A "${b}/tmp"; return 1; }
}

# The texts of addons::_form_problem (the Go twins: the Form constants of
# internal/yqsem/forms.go). The caller declares the names local.
_form_texts() {
  anchor="a YAML anchor or alias" unread="YAML that lo cannot read" docs="more than one YAML document"
  tag="a YAML tag" merge="a merge key (<<)" complex="a mapping key that is not a scalar"
  style="a mapping key that is not plain or quoted"
  plain="a plain mapping key that YAML can read as a number, a bool, a null or a date"
  root="a document that is not a mapping"
  bom="a byte order mark (U+FEFF)" directive="a YAML directive (a line that starts with %)"
  nonfinite="a plain .nan or .inf value"
}

# _form_rows <root> <want> <content> [<want> <content>]...: runs
# addons::_form_problem on each content (through printf %b), with the root
# when it is not empty. A want is the text that comes with rc 0, or empty
# for rc 1 and no output.
_form_rows() {
  local yq_root="${1}" f="${BATS_TEST_TMPDIR}/values.yaml" n=0
  shift
  (( $# % 2 == 0 )) || { echo "an odd number of arguments"; return 1; }
  while (( $# > 0 )); do
    printf '%b' "${2}" > "${f}"
    run addons::_form_problem "${f}" ${yq_root:+"${yq_root}"}
    if [[ -z "${1}" ]]; then
      [[ "${status}" == 1 && -z "${output}" ]] \
        || { echo "row ${n} (${2}): rc ${status}, output '${output}', want rc 1 and no output"; return 1; }
    else
      [[ "${status}" == 0 && "${output}" == "${1}" ]] \
        || { echo "row ${n} (${2}): rc ${status}, output '${output}', want rc 0 and '${1}'"; return 1; }
    fi
    shift 2
    n=$((n + 1))
  done
}

# _yq_cut is in tests/test_helper.bash.

# addons::_form_problem finds the first form of a values file that is not
# on the allow-list as yq's ... walks the file: each explicit tag, the core
# tags and ! included, each anchor and alias, each merge key, a second
# document, a file that does not parse, a walk into a key but not into an
# alias, a key that a mapping holds twice and an explicit key (both YAML
# that lo cannot read, before each other form). The Go twin is
# TestStackFormErrorNamesTheFormOfAValuesFile, with the same rows.
@test "addons::_form_problem finds each form as yq's ... walks a values file" {
  local anchor unread docs tag merge complex style plain root bom directive nonfinite
  _form_texts
  local -a rows=(
    '' 'a: 1\nb: [x, {c: d}]\n'
    '' ''
    "${tag}" 'a: !!str 1\nb: !!int "2"\n'
    "${tag}" 'a: !!str x\n'
    "${tag}" 'a: !!int 1\n'
    "${tag}" 'a: !!bool true\n'
    "${tag}" 'a: !!float 1.5\n'
    "${tag}" 'a: !!null ~\n'
    "${tag}" 'a: !!map {b: 1}\n'
    "${tag}" 'a: !!seq [1]\n'
    "${tag}" 'a: !!map\n  b: 1\n'
    "${tag}" 'a: !!seq\n  - 1\n'
    "${tag}" '!!map\na: 1\n'
    "${tag}" 'a: !<tag:yaml.org,2002:int> 1\n'
    "${anchor}" 'a: &x !!str y\n'
    '' 'a: 2001-12-14\n'
    "${tag}" 'a: ! z\n'
    "${tag}" 'a: !!binary eA==\n'
    "${tag}" 'a: !!timestamp 2001-12-14\n'
    "${tag}" 'values: !custom {x: 1}\n'
    "${tag}" 'a: !<tag:example.com,2000:x> y\n'
    "${tag}" '!custom\na: 1\n'
    "${tag}" '- !!binary eA==\n'
    "${tag}" 'a:\n  - b: !x c\n'
    "${tag}" '!!binary dmFsdWVz: {policyAuditMode: true}\n'
    "${tag}" '!!merge <<: {a: 1}\n'
    "${tag}" '!!str "a": 1\n'
    "${unread}" '!!str a: 1\na: 2\n'
    "${unread}" 'a: !!binary eA==\na: 1\n'
    "${unread}" '"a": !!binary eA==\na: 1\n'
    "${unread}" 'a: {b: !!binary eA==}\na: 1\n'
    "${unread}" 'a: 1\na: !!binary eA==\n'
    "${tag}" '[!!binary eA==]: x\n'
    "${unread}" '? [!!binary eA==]\n: x\n'
    "${unread}" 'a: 1\na: 2\n'
    "${unread}" '"a": 1\na: 2\n'
    "${unread}" '"\\x41": 1\nA: 2\n'
    "${anchor}" 'x-l: &l {k: v}\np:\n  <<: *l\n  o: 1\n'
    "${anchor}" 'a: &x 1\n'
    "${anchor}" 'a:\n  - b: &x 1\n'
    "${anchor}" '&r\na: 1\n'
    "${unread}" 'a: &a.b 1\n'
    "${unread}" 'a: *b\n'
    "${anchor}" 'a: &x !!binary eA==\nb: *x\n'
    "${anchor}" 'x: &x {a: 1}\nz: {<<: *x, a: 2}\n'
    "${anchor}" 'a: &k b\n*k : 1\n'
    "${anchor}" '&a k: 1\n'
    "${merge}" '<<: {a: 1}\n'
    "${merge}" '"<<": {a: 1}\n'
    "${merge}" ''\''<<'\'': {a: 1}\n'
    "${unread}" '<<: {a: 1}\n<<: {b: 2}\n'
    "${docs}" 'a: 1\n---\nb: 2\n'
    "${docs}" 'a: 1\n---\n'
    "${docs}" 'a: 1\n--- []\n'
    "${docs}" 'a: 1\n---\nb: !!str c\n'
    "${unread}" 'a: [\n'
    "${complex}" '[a]: 1\n'
    "${complex}" '{a: 1}: 1\n'
    "${unread}" '? [a]\n: 1\n'
    "${unread}" '? {a: 1}\n: 1\n'
    "${unread}" '? >\n  k\n: v\n'
    "${plain}" 'replicas:\n  1: a\n'
    "${plain}" 'on: a\n'
    "${plain}" '~: a\n'
    "${plain}" '2001-12-14: a\n'
    '' '"1": a\n'\''on'\'': b\n"~": c\n'
    "${root}" '- a\n'
    "${root}" 'text\n'
    '' '~\n'
  )
  _form_rows "" "${rows[@]}"
}

# A # directly after the header of a block scalar with a tag, outside the
# root. The pinned yq cannot read such a file, and a yq of another version
# can. The yq below reads it on each version: for a read of stdin, it puts a
# blank between the header and the #, which keeps the line and the column
# of each node. So the check of addons::_form_problem itself must find the
# header. yq gives a block scalar with a tag the style <unknown>, and a tag
# outside the root is not a form of the root.
@test "addons::_form_problem refuses a # after the header of a block scalar with a tag outside the root" {
  local anchor unread docs tag merge complex style plain root bom directive nonfinite
  _form_texts
  yq() {
    if [[ "${*: -1}" == - ]]; then
      sed -E 's/([|>][1-9+-]{0,2})#/\1 #/g' | command yq "$@"
    else
      command yq "$@"
    fi
  }
  local -a rows=(
    "${unread}" 'spec:\n  bootstrap:\n    - a\nother: !!str |# c\n  x\n'
    "${unread}" 'spec:\n  bootstrap:\n    - a\nother: !local |# c\n  x\n'
    "${unread}" 'spec:\n  bootstrap:\n    - a\nother: !!str >-2# c\n  x\n'
    '' 'spec:\n  bootstrap:\n    - a\nother: !!str | # c\n  x\n'
    '' 'spec:\n  bootstrap:\n    - a\nother: !local >-2 # c\n  x\n'
    '' 'spec:\n  bootstrap:\n    - a\nother: !!str |\n  x# c\n'
  )
  _form_rows .spec.bootstrap "${rows[@]}"
  unset -f yq
}

# The allow-list: one document of mappings, sequences and scalars, with keys
# that are plain or quoted strings for YAML 1.1 and YAML 1.2. The Go twin is
# TestCheckIsTheAllowList, with the same rows.
@test "addons::_form_problem refuses each form that is not on the allow-list" {
  local anchor unread docs tag merge complex style plain root bom directive nonfinite
  _form_texts
  local -a rows=(
    '' 'a: 1\nb: [x, {c: d}]\n"q": '\''v'\''\n'
    '' ''
    '' '# only a comment\n'
    '' '---\na: 1\n'
    '' '~\n'
    '' '"1": a\n'\''yes'\'': b\n'
    '' '1.2.3: a\n10.0.0.0/8: b\n3d: c\na_b: d\n_1: e\n'
    "${anchor}" 'a: &x 1\n'
    "${anchor}" 'a: &x 1\nb: *x\n'
    "${unread}" 'a: &a.b 1\n'
    "${unread}" 'a: &a.b x\n'
    "${unread}" 'a: & 1\n'
    "${unread}" 'a: *b\n'
    "${unread}" 'x: &y 1\nk: {a:}\n'
    "${anchor}" 'a:\n  b:\n    c: &d [1]\n'
    "${anchor}" '&r\na: 1\n'
    "${anchor}" 'b: &x {a: 1}\nc:\n  <<: *x\n'
    "${unread}" 'a: [\n'
    "${unread}" 'a: b: c\n'
    "${docs}" 'a: 1\n---\n'
    "${docs}" 'a: 1\n---\nb: 2\n'
    "${docs}" 'a: 1\n--- []\n'
    "${tag}" '!!int 1: a\n'
    "${tag}" '!!str k: v\n'
    "${tag}" 'a: !!str 1\n'
    "${tag}" 'a: ! 1\n'
    "${tag}" 'a: !foo x\n'
    "${merge}" '<<: {a: 1}\n'
    "${merge}" '"<<": {a: 1}\n'
    "${merge}" ''\''<<'\'': {a: 1}\n'
    "${complex}" '[a]: 1\n'
    "${complex}" 'k: {[a]: 1}\n'
    "${unread}" '? [a]\n: 1\n'
    "${unread}" '? |\n  k\n: v\n'
    "${unread}" '? a\n: 1\n'
    "${unread}" 'x:\n  - ? a\n    : 1\n'
    "${unread}" 'a: 1\r? b\r: 2\r'
    "${unread}" '?\n  a\n: 1\n'
    "${unread}" 'k: {?a: b}\n'
    "${unread}" 'k: [?a]\n'
    "${unread}" 'k: {?\n  a: b}\n'
    "${unread}" 'k: {? # c\n  a: b}\n'
    "${unread}" "k: {? # c\n  $(printf 'a%.0s' {1..1025}): b}\n"
    "${unread}" 'k: [:x]\n'
    "${unread}" 'k: {a: :x}\n'
    '' 'a: ?x\nb: x?\nc: ["y?", '\''z?'\'']\n'
    "${unread}" 'k: [a?, b]\n'
    "${unread}" 'k: [y?]\n'
    "${unread}" 'k: {a: b?c}\n'
    "${unread}" 'k: {a?: b}\n'
    "${unread}" 'k: {"x # y": 1, ? # c\n a: b}\n'
    "${unread}" "k: {\"x # y\": 1, ? # c\n $(printf 'a%.0s' {1..1025}): b}\n"
    "${unread}" 'k: ["? # stuff",\n x]\n'
    "${unread}" 'k: [a#b]\n'
    "${unread}" 'k: ["]", # c\n  b]\n'
    "${unread}" 'k: ["a\\"]", # c\n  b]\n'
    "${unread}" 'k: ['\''a'\'''\'']'\'', # c\n  b]\n'
    "${unread}" 'k: {a: [b, c], # c\n  e: f}\n'
    '' 'k: [it'\''s]\nx: '\''a # b'\''\n'
    '' 'k: {a: 1} # c\nx: "a # b"\n'
    "${unread}" 'k: "x"# c\n'
    "${unread}" 'k: '\''x'\''# c\n'
    "${unread}" 'k: [a]# c\n'
    "${unread}" 'k: {a: b}# c\n'
    "${unread}" 'k: "x\n  y"# c\n'
    '' 'k: "x" # c\nl: '\''y'\'' # c\nm: [a] # c\np: a"#b\nq: "a#b"\n'
    "${unread}" 'k: |# c\n  a\n'
    "${unread}" 'k: >-# c\n  a\n'
    "${unread}" 'k: |2+# c\n  a\n'
    "${unread}" 'k: >+2# c\n  a\n'
    "${unread}" 'k: &x |# c\n  a\n'
    '' 'k: | # c\n  a\nl: >- # c\n  b\nm: |\n  x# c\n'
    "${unread}" 'a:\n\tb: 1\n'
    "${unread}" 'a: [1,\n\t2]\n'
    "${unread}" 'a: |\n\tx\n'
    "${unread}" 'k:\n-\tx\n'
    "${unread}" 'k:\n  - \tx\n'
    "${unread}" 'k:\n  - - \tx\n'
    "${unread}" '? \tx\n'
    "${unread}" 'k:\n  ? a\n  :\tx\n'
    '' 'a: 1\t# c\nb: "x\ty"\n'
    '' 'k:\n  - x\ty\n'
    "${plain}" '1: a\n'
    "${plain}" '01: a\n'
    "${plain}" '0x1: a\n'
    "${plain}" '0o1: a\n'
    "${plain}" '1_000: a\n'
    "${plain}" '1_: a\n'
    "${plain}" '.5: a\n'
    "${plain}" '1e3: a\n'
    "${plain}" '.inf: a\n'
    "${plain}" '-.Inf: a\n'
    "${plain}" '.nan: a\n'
    "${plain}" 'yes: a\n'
    "${plain}" 'No: a\n'
    "${plain}" 'on: a\n'
    "${plain}" 'OFF: a\n'
    "${plain}" 'y: a\n'
    "${plain}" 'n: a\n'
    "${plain}" 'True: a\n'
    "${plain}" '~: a\n'
    "${plain}" 'null: a\n'
    "${unread}" '? \n: a\n'
    '' '"": a\n'
    "${plain}" '2001-12-14: a\n'
    "${plain}" '2001-12-14t21:59:43.10-05:00: a\n'
    "${plain}" '2001-1-1 1:1:1: a\n'
    "${unread}" 'a: 1\na: 2\n'
    "${unread}" '"a": 1\na: 2\n'
    "${unread}" 'a: &x 1\na: 2\n'
    "${unread}" 'a: ! 1\na: 2\n'
    "${unread}" 'k: {a: 1, a: 2}\n'
    "${unread}" '"\\x41": 1\nA: 2\n'
    "${unread}" 'k: {"\\x41": 1, A: 2}\n'
    "${root}" '[1, 2]\n'
    "${root}" 'just text\n'
    "${unread}" 'a: 1\n\0'
    "${bom}" '{\n\xef\xbb\xbfpolicyAuditMode: true\n}\n'
    "${bom}" '{\n\xef\xbb\xbfa: 1,\na: 2}\n'
    "${bom}" 'a: 1\n\xef\xbb\xbfb: 2\n'
    "${bom}" '\xef\xbb\xbfa: 1\n'
    "${bom}" '\xef\xbb\xbfa: &x 1\n'
    "${bom}" '\xff\xfe'
    "${bom}" '\xfe\xff'
    "${directive}" '%YAML 1.2\n---\na: 1\n'
    "${directive}" '%TAG ! tag:example.com,2000:\n---\na: 1\n'
    "${directive}" 'a: 1\r%YAML 1.1\n'
    "${unread}" 'a: 1\xc2\x85b: 2\n'
    "${unread}" 'a: "x\xe2\x80\xa8y"\n'
    "${unread}" 'a: 1\xe2\x80\xa9'
    "${unread}" 'a: 1\xc2\x85%YAML 1.1\n'
    "${bom}" '\xef\xbb\xbfa: 1\xc2\x85'
    "${unread}" 'k: {a:}\n'
    "${unread}" 'k: [a:]\n'
    "${unread}" 'k: [x, a:]\n'
    "${unread}" 'k: {a: ~}\n'
    "${unread}" 'k: {a: }\n'
    "${unread}" 'k: {a}\n'
    "${unread}" 'k: {a:[b]}\n'
    "${unread}" 'k: {a:{b: 1}}\n'
    "${unread}" 'k: {a: 1, c:[d]}\n'
    "${unread}" 'k: {a:b}\n'
    "${unread}" 'k: {a:"b"}\n'
    '' 'k: {"a":1}\n'
    '' 'k: [1, ~, {a: b}]\n'
    "${unread}" 'k: "\\/"\n'
    "${unread}" 'k: "\\'\''"\n'
    "${unread}" 'k: "\\x41"\n'
    "${unread}" 'k: "a\\\nb"\n'
    "${unread}" '"k\\/": 1\n'
    "${unread}" 'k: !!str "\\/"\n'
    '' 'k: "\\\\ \\" \\n \\t"\n'
    "${nonfinite}" 'a: .nan\n'
    "${nonfinite}" 'a: .NaN\n'
    "${nonfinite}" 'a: .NAN\n'
    "${nonfinite}" 'a: .inf\n'
    "${nonfinite}" 'a: +.inf\n'
    "${nonfinite}" 'a: -.Inf\n'
    "${nonfinite}" 'a: .INF\n'
    "${nonfinite}" 'a: [1, .inf]\n'
    "${nonfinite}" 'a: .Nan\n'
    "${nonfinite}" 'a: -.iNf\n'
    '' 'a: ".nan"\nb: .nan1\nc: inf\n'
    '' "$(printf 'a%.0s' {1..1024}): 1\n"
    "${unread}" "$(printf 'a%.0s' {1..1025}): 1\n"
    "${unread}" "k: {$(printf 'a%.0s' {1..1025}): x}\n"
    "${unread}" "\"$(printf 'a%.0s' {1..1023})\": 1\n"
    '' "$(printf '\xc3\xa9%.0s' {1..1024}): 1\n"
    "${unread}" "$(printf '\xc3\xa9%.0s' {1..1025}): 1\n"
  )
  _form_rows "" "${rows[@]}"
}

# With a root (.spec.bootstrap), addons::_form_problem checks that node of
# each document for the most forms. A file that yq cannot read, the forms
# of YAML that lo cannot read (a key twice, an explicit key, an escape) and
# more than one document count in the whole file: they can change the
# entries that each implementation reads. An anchor, an alias and a merge
# key count on the path to the root and under it (the next test). The Go
# twin is TestBootstrapProblem, with the same rows.
@test "addons::_form_problem with a root checks spec.bootstrap only" {
  local anchor unread docs tag merge complex style plain root bom directive nonfinite
  _form_texts
  local -a rows=(
    '' 'spec:\n  bootstrap:\n    - cilium\n'
    '' 'kind: Lo\n'
    '' ''
    "${unread}" 'spec: [\n'
    '' 'spec:\n  x: &k 1\n  bootstrap:\n    - cilium: {values: {q: 1}, wait: true}\n'
    "${anchor}" 'spec:\n  bootstrap:\n    - cilium: {values: {a: &v 1}}\n'
    "${anchor}" 'x: &b [cilium]\nspec:\n  bootstrap: *b\n'
    "${plain}" 'spec:\n  bootstrap:\n    - cilium: {values: {on: 1}}\n'
    "${merge}" 'spec:\n  bootstrap:\n    - cilium: {values: {<<: {z: 3}}}\n'
    "${tag}" 'spec:\n  bootstrap:\n    - cilium: {values: !!map {a: 1}}\n'
    '' 'spec:\n  x: !!str y\n  bootstrap:\n    - cilium\n'
    "${docs}" 'spec:\n  bootstrap:\n    - cilium\n---\nspec:\n  bootstrap:\n    - x: {values: {a: ! 1}}\n'
    "${docs}" 'spec:\n  bootstrap:\n    - cilium: {values: [1]}\n---\n'
    "${nonfinite}" 'spec:\n  bootstrap:\n    - cilium: {values: {a: .nan}}\n'
    '' 'x: .inf\nspec:\n  bootstrap:\n    - cilium\n'
    '' 'on: 1\nspec:\n  bootstrap:\n    - cilium\n'
    "${unread}" 'spec:\n  bootstrap:\n    - cilium: {values: {a: }}\n'
    "${unread}" 'spec:\n  bootstrap:\n    - cilium: {values: {a: "\\x41"}}\n'
    "${unread}" 'spec:\n  bootstrap:\n    - cilium: {values: {a: 1, a: 2}}\n'
    "${unread}" 'x: "\\x41"\nspec:\n  bootstrap:\n    - cilium\n'
    "${unread}" 'spec:\n  bootstrap:\n    - cilium\nspec:\n  bootstrap: []\n'
    "${unread}" '? spec\n: {bootstrap: [cilium]}\n'
    "${unread}" 'spec:\n  bootstrap:\n\t- cilium\n'
    "${bom}" 'x: \xef\xbb\xbf1\nspec:\n  bootstrap:\n    - cilium\n'
    "${directive}" 'spec:\n  bootstrap:\n    - cilium\n%x\n'
    "${unread}" 'spec:\n  bootstrap:\n    - cilium\n\0'
  )
  _form_rows .spec.bootstrap "${rows[@]}"
}

# With a root (.spec.bootstrap), a document that is not a mapping and not
# null is "a document that is not a mapping", and a spec that is not a
# mapping and not null is "a spec that is not a mapping": such a node holds
# no spec.bootstrap, and yq cannot index a list, so the check names the
# form and is never "YAML that lo cannot read". An alias of a list as the
# spec is an anchor first. A null spec, a missing spec and an empty file
# pass. The Go twin is TestBootstrapProblem, with the same rows.
@test "addons::_form_problem with a root refuses a document or a spec that is not a mapping" {
  local anchor unread docs tag merge complex style plain root bom directive nonfinite
  local spec="a spec that is not a mapping"
  _form_texts
  local -a rows=(
    "${root}" '- kind: Lo\n'
    "${root}" '[]\n'
    "${root}" 'x\n'
    "${root}" '5\n'
    "${anchor}" '&a x\n'
    "${spec}" 'kind: Lo\nspec: [a]\n'
    "${spec}" 'kind: Lo\nspec: x\n'
    "${spec}" 'kind: Lo\nspec: 5\n'
    "${spec}" 'kind: Lo\nspec: false\n'
    "${spec}" 'kind: Lo\nspec: ""\n'
    "${spec}" 'kind: Lo\nspec: [&a x, *a]\n'
    "${anchor}" 'x: &s [a]\nspec: *s\n'
    "${docs}" 'kind: Lo\nspec: [a]\n---\nkind: Lo\n'
    '' 'kind: Lo\nspec: ~\n'
    '' 'kind: Lo\nspec:\n'
    '' 'kind: Lo\nspec: {}\n'
    '' ''
  )
  _form_rows .spec.bootstrap "${rows[@]}"
}

# A run of the yq query of addons::_form_problem that ends early (rc 0, the
# output cut before the end line) is YAML that lo cannot read: an output
# with the thirteen counts only (the position line of the escape \/ is
# lost), and a clean file whose output lost its last line. The Go twin
# reads the file in memory and has no such read.
@test "addons::_form_problem refuses a query output that ends early" {
  local f="${BATS_TEST_TMPDIR}/values.yaml"
  printf 'k: "\\/"\n' > "${f}"
  _yq_cut '"d " + (line' head 13
  run addons::_form_problem "${f}"
  unset -f yq
  assert_success
  assert_output "YAML that lo cannot read"
  [[ "$(wc -l < "${YQ_CUT_LOG}")" == 1 ]] || { echo "the stub ran $(wc -l < "${YQ_CUT_LOG}") times"; return 1; }
  printf 'k: 1\n' > "${f}"
  run addons::_form_problem "${f}"
  assert_failure
  assert_output ""
  _yq_cut '"d " + (line' cut
  run addons::_form_problem "${f}"
  unset -f yq
  assert_success
  assert_output "YAML that lo cannot read"
}

# addons::_reads_back compares one canonical line of each read. Two reads
# that end early (rc 0, the output cut before the end line) cannot pass as
# the same text, also when both are empty. The Go twin (readsBack) reads
# in memory and has no such read.
@test "addons::_reads_back refuses two reads that end early" {
  local a="${BATS_TEST_TMPDIR}/a.yaml" s="${BATS_TEST_TMPDIR}/staged.yaml"
  printf 'a: 1\nb: [x]\n' > "${a}"
  printf 'a: 1\nb: [x]\n' > "${s}"
  addons::_reads_back "${s}" "${a}" || { echo "the same tree does not read back"; return 1; }
  _yq_cut 'tag + " " + tostring' cut
  run addons::_reads_back "${s}" "${a}"
  unset -f yq
  assert_failure
  [[ "$(wc -l < "${YQ_CUT_LOG}")" == 2 ]] || { echo "the stub ran $(wc -l < "${YQ_CUT_LOG}") times"; return 1; }
}

# The two patterns of the text of a file (_ADDONS_QLINE_RE and
# _ADDONS_TABIND_RE) find the line of an explicit key and a tab at the start
# of a line (in the indentation or after a block indicator), and nothing
# else. A tab after the first character of a value is text. Each row runs
# through printf %b, then gets each CR as LF and one LF before and after it,
# as in addons::_form_problem. The test does not run yq, so a change of a
# pattern fails here with any yq. The Go twin is TestTextProblem, with the
# same rows.
@test "the text patterns of addons::_form_problem find an explicit key line and a tab at the start of a line" {
  local LC_ALL=C i l got
  # Rows of two: the want (0 = a pattern finds the text), the text.
  local -a rows=(
    0 '? a\n: 1\n'
    0 '?\n: 1\n'
    0 'a: 1\n? b\n: 2\n'
    0 'a: 1\r? b\r: 2\r'
    0 'a: 1\r\n? b\r\n: 2\r\n'
    0 '- ? a\n  : 1\n'
    0 '-\t? a\n'
    0 'x:\n  ?\tb\n  : 1\n'
    0 'a:\n\tb: 1\n'
    0 'a:\n  \tb: 1\n'
    0 '\ta: 1\n'
    0 'a: [1,\n\t2]\n'
    0 'k:\n-\tx\n'
    0 'k:\n  - \tx\n'
    0 'k:\n  - - \tx\n'
    0 'k:\n  -\t- x\n'
    0 '? \tx\n'
    0 'k:\n  ? a\n  :\tx\n'
    0 'k: [a,\n  :\tx]\n'
    0 'k: [a,\n  : ?\tx]\n'
    0 'a: |\n  ? x\n'
    1 'k:\n  - x\ty\n'
    1 'k:\n  -x\ty\n'
    1 'a: ?x\n'
    1 '?a: 1\n'
    1 'a: 1 ?\n'
    1 '-? a\n'
    1 'a: 1\t# c\n'
    1 'a: "x\ty"\n'
    1 'a: 1\n'
    1 ''
  )
  for (( i = 0; i < ${#rows[@]}; i += 2 )); do
    l="$(printf '%b.' "${rows[i+1]}")"
    l="${l%.}"
    l=$'\n'"${l//$'\r'/$'\n'}"$'\n'
    if [[ "${l}" =~ ${_ADDONS_QLINE_RE} || "${l}" =~ ${_ADDONS_TABIND_RE} ]]; then
      got=0
    else
      got=1
    fi
    if [[ "${got}" != "${rows[i]}" ]]; then
      echo "row $(( i / 2 )) (${rows[i+1]}): rc ${got}, want ${rows[i]}"
      return 1
    fi
  done
}

# addons::_position_problem k finds a key of a block mapping after the
# explicit key indicator ? on its line. _ADDONS_QLINE_RE finds each such key
# in a file that yq reads, so no file gets to this check alone, and the test
# sets the line and the position as yq gives them. The Go twin is
# TestIndicatorProblemBeforeABlockKey.
@test "addons::_position_problem k finds a key after the explicit key indicator" {
  local LC_ALL=C _ADDONS_OFF=0 _ADDONS_TL=0 _ADDONS_TO=0 _ADDONS_CB=''
  local i got want
  local -a _lines=()
  # Rows of three: the want (0 = a problem), the line, the column of the
  # key (from 1, in characters).
  local -a rows=(
    0 '? a' 3
    0 '- ? a' 5
    1 'a: 1' 1
    1 'b: a' 4
  )
  for (( i = 0; i < ${#rows[@]}; i += 3 )); do
    _lines=("${rows[i+1]}")
    want="${rows[i]}"
    if addons::_position_problem k 1 "${rows[i+2]}"; then
      got=0
    else
      got=1
    fi
    if [[ "${got}" != "${want}" ]]; then
      echo "row $(( i / 3 )) (${rows[i+1]}, column ${rows[i+2]}): rc ${got}, want ${want}"
      return 1
    fi
  done
}

# addons::_token_end finds the end of a quoted scalar or a flow collection,
# and fails on a # in a flow collection, also in a quoted scalar, and on a
# token with no end. The test does not run yq. The Go twin is TestTokenEnd,
# with the same rows.
@test "addons::_token_end finds the end of a quoted scalar or a flow collection" {
  local LC_ALL=C _ADDONS_EL=0 _ADDONS_EO=0
  local i got
  local -a _lines=()
  # Rows of two: the want (the line and the byte offset after the end, both
  # from 0, or "no"), the text through printf %b. The token starts at line
  # 0, offset 0.
  local -a rows=(
    '0 3' '"x"# c'
    '0 6' "'a''b' x"
    '0 6' '"a\\"b"'
    '0 11' '[a, "]", b]'
    'no' '[a, # c\n b]'
    'no' '["# x"]'
    '0 7' '"a # b"'
    '0 6' "[it's]"
    '0 14' '{a: [b], c: d}'
    '1 4' '"x\n  y" z'
    'no' '[a'
  )
  for (( i = 0; i < ${#rows[@]}; i += 2 )); do
    mapfile -t _lines < <(printf '%b\n' "${rows[i+1]}")
    if addons::_token_end 0 0; then
      got="${_ADDONS_EL} ${_ADDONS_EO}"
    else
      got=no
    fi
    if [[ "${got}" != "${rows[i]}" ]]; then
      echo "row $(( i / 2 )) (${rows[i+1]}): ${got}, want ${rows[i]}"
      return 1
    fi
  done
}

# A print of the inline values of an entry as block YAML that fails is an
# error, never an entry without its inline values. The Go twin
# (yamlString) prints the values in memory and has no such read.
@test "bootstrap::_parse_entry refuses an entry whose inline values yq does not print" {
  local p_name p_dir p_inline p_env p_wait p_deps p_ex p_key p_vf
  local entry='{"app":{"values":{"a":1}}}'
  mkdir -p "${PATH_LOK8S}/addons/app"
  printf 'kind: ChartRenderer\n' > "${PATH_LOK8S}/addons/app/chart.yaml"
  bootstrap::_parse_entry "test.lok8s.dev" "${entry}" p_name p_dir p_inline p_env p_wait p_deps p_ex p_key p_vf
  [[ "${p_inline}" == 'a: 1' ]] || { echo "inline '${p_inline}'"; return 1; }
  _yq_cut '.values | ... style' fail
  run bootstrap::_parse_entry "test.lok8s.dev" "${entry}" p_name p_dir p_inline p_env p_wait p_deps p_ex p_key p_vf
  unset -f yq
  assert_failure
  assert_output --partial "bootstrap: failed to parse entry value from ${entry}"
  [[ "$(wc -l < "${YQ_CUT_LOG}")" == 1 ]] || { echo "the stub ran $(wc -l < "${YQ_CUT_LOG}") times"; return 1; }
}

# A print of the inline values that ends early (rc 0, the output cut before
# the end line) is an error too: three fields of which the print keeps the
# first line only, or loses its last line or its last character. The legacy
# entry (the whole value map is the inline values) fails as the new schema
# does, also when the print fails. The Go twin prints the values in memory
# and has no such read.
@test "bootstrap::_parse_entry refuses an entry whose print of the inline values ends early" {
  local p_name p_dir p_inline p_env p_wait p_deps p_ex p_key p_vf mode
  local entry='{"app":{"values":{"a":1,"b":2,"c":3}}}' legacy='{"cilium":{"policyAuditMode":true}}'
  mkdir -p "${PATH_LOK8S}/addons/app"
  printf 'kind: ChartRenderer\n' > "${PATH_LOK8S}/addons/app/chart.yaml"
  bootstrap::_parse_entry "test.lok8s.dev" "${entry}" p_name p_dir p_inline p_env p_wait p_deps p_ex p_key p_vf
  [[ "${p_inline}" == $'a: 1\nb: 2\nc: 3' ]] || { echo "inline '${p_inline}'"; return 1; }
  for mode in head cut chop; do
    _yq_cut '.values | ... style' "${mode}" 1
    run bootstrap::_parse_entry "test.lok8s.dev" "${entry}" p_name p_dir p_inline p_env p_wait p_deps p_ex p_key p_vf
    unset -f yq
    assert_failure
    assert_output --partial "bootstrap: failed to parse entry value from ${entry}"
    [[ "$(wc -l < "${YQ_CUT_LOG}")" == 1 ]] || { echo "${mode}: the stub ran $(wc -l < "${YQ_CUT_LOG}") times"; return 1; }
  done
  bootstrap::_parse_entry "test.lok8s.dev" "${legacy}" p_name p_dir p_inline p_env p_wait p_deps p_ex p_key p_vf
  [[ "${p_inline}" == 'policyAuditMode: true' ]] || { echo "legacy inline '${p_inline}'"; return 1; }
  for mode in fail head; do
    _yq_cut '. | ... style' "${mode}" 1
    run bootstrap::_parse_entry "test.lok8s.dev" "${legacy}" p_name p_dir p_inline p_env p_wait p_deps p_ex p_key p_vf
    unset -f yq
    assert_failure
    assert_output --partial "bootstrap: failed to parse entry value from ${legacy}"
    [[ "$(wc -l < "${YQ_CUT_LOG}")" == 1 ]] || { echo "legacy ${mode}: the stub ran $(wc -l < "${YQ_CUT_LOG}") times"; return 1; }
  done
}

# Each read of an entry that gives a name, a flag or a list fails the entry
# when yq fails (rc 1, no output) or when the output ends early (rc 0, the
# last line cut), never an entry without its name, its schema, its values,
# its valueFiles, its env or its dependsOn. A list read that ends early
# also never hides an element that the check refuses (an int path, a map
# env value, a key that is not a shell name, a null dependsOn). The Go twin
# reads the entry in memory and has no such read.
@test "bootstrap::_parse_entry refuses an entry when a read of yq fails or ends early" {
  local p_name p_dir p_inline p_env p_wait p_deps p_ex p_key p_vf i mode want
  local dom="${PATH_CLUSTERS}/test.lok8s.dev"
  mkdir -p "${PATH_LOK8S}/addons/app" "${dom}"
  printf 'kind: ChartRenderer\n' > "${PATH_LOK8S}/addons/app/chart.yaml"
  printf 'a: 1\n' > "${dom}/a.yaml"
  printf 'b: 1\n' > "${dom}/b.yaml"
  printf 'c: 1\n' > "${dom}/123"
  # Each row: the entry, the text of the read (_yq_cut), the start of the
  # error (name: the name of a map entry, scalar: a scalar entry, value:
  # the value of a map entry), and the parse without the stub (ok, or
  # refused for an entry that the check refuses).
  local -a rows=(
    '{"app":{"wait":true}}' 'keys | .[0]' name ok
    '{"app":{"wait":true}}' '^\(?\.\[\]\)?(, |$)' value ok
    '"app"' '^\(?\.\)?(, |$)' scalar ok
    '{"app":{"wait":true}}' 'has("wait")' value ok
    '{"app":{"name":"x"}}' 'has("name")' value ok
    '{"app":{"values":{"a":1}}}' 'has("values")' value ok
    '{"app":{"valueFiles":["a.yaml"]}}' 'has("valueFiles")' value ok
    '{"app":{"env":{"A":"1"}}}' 'has("env")' value ok
    '{"app":{"dependsOn":["x"]}}' 'has("dependsOn")' value ok
    '{"app":{"valueFiles":[123]}}' 'select(. != "!!str")' value refused
    '{"app":{"valueFiles":["a.yaml","b.yaml"]}}' '^\(\[\.valueFiles\[\] [|] select\(test' value ok
    '{"app":{"valueFiles":["a.yaml","b.yaml"]}}' '^(\.valueFiles\[\]$|\(\(\.valueFiles \| length\))' value ok
    '{"app":{"env":{"A":{"x":1}}}}' 'select((.value | tag == "!!map")' value refused
    '{"app":{"env":{"A":"1","b-c":"2"}}}' '| keys | .[]' value refused
    '{"app":{"env":{"A":"1","B":"2"}}}' '.key + "="' value ok
    '{"app":{"dependsOn":["x",null]}}' '.dependsOn[] | tag' value refused
    '{"app":{"dependsOn":["x","y"]}}' '.dependsOn[] | tostring' value ok
  )
  (( ${#rows[@]} % 4 == 0 )) || { echo "${#rows[@]} fields"; return 1; }
  for (( i = 0; i < ${#rows[@]}; i += 4 )); do
    run bootstrap::_parse_entry "test.lok8s.dev" "${rows[i]}" p_name p_dir p_inline p_env p_wait p_deps p_ex p_key p_vf
    if [[ "${rows[i + 3]}" == ok ]]; then
      [[ "${status}" == 0 ]] || { echo "row $((i / 4)): the parse without the stub failed: ${output}"; return 1; }
    else
      [[ "${status}" == 1 ]] || { echo "row $((i / 4)): the parse without the stub passed"; return 1; }
    fi
    case "${rows[i + 2]}" in
      name) want="bootstrap: failed to parse addon name from ${rows[i]}" ;;
      scalar) want="bootstrap: failed to parse entry ${rows[i]}" ;;
      value) want="bootstrap: failed to parse entry value from ${rows[i]}" ;;
    esac
    for mode in fail cut; do
      _yq_cut "${rows[i + 1]}" "${mode}"
      run bootstrap::_parse_entry "test.lok8s.dev" "${rows[i]}" p_name p_dir p_inline p_env p_wait p_deps p_ex p_key p_vf
      unset -f yq
      [[ "${status}" == 1 && "${output}" == *"${want}"* ]] \
        || { echo "row $((i / 4)) ${mode} (${rows[i + 1]}): rc ${status}, output '${output}', want rc 1 and '${want}'"; return 1; }
      [[ "$(wc -l < "${YQ_CUT_LOG}")" == 1 ]] || { echo "row $((i / 4)) ${mode}: the stub ran $(wc -l < "${YQ_CUT_LOG}") times"; return 1; }
    done
  done
}

# A read of spec.provider.name or spec.kubehz.hosting in bootstrap::apply
# that fails or ends early stops the run before any render: an empty
# provider drops the values of the provider, and an empty hosting would
# bootstrap the CNI-class addons of a hosted cluster. The Go twin reads the
# spec in memory and has no such read.
@test "bootstrap::apply stops on a read of the provider or the hosting that fails or ends early" {
  local text mode
  write_cluster_spec "testcni"
  for text in '.spec.provider.name' '.spec.kubehz.hosting'; do
    for mode in fail cut; do
      : > "${CAPTURED_BUILD_DIR_FILE}"
      _yq_cut "${text}" "${mode}"
      run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
      unset -f yq
      [[ "${status}" == 1 && "${output}" == *"bootstrap: failed to read ${CLUSTER_YAML}"* ]] \
        || { echo "${text} ${mode}: rc ${status}, output '${output}'"; return 1; }
      [[ ! -s "${CAPTURED_BUILD_DIR_FILE}" ]] || { echo "${text} ${mode}: the entry was rendered"; return 1; }
      [[ -s "${YQ_CUT_LOG}" ]] || { echo "${text} ${mode}: the stub did not run"; return 1; }
    done
  done
}

# A read of the kind that fails on a spec that yq can parse, or that ends
# early (domain::spec_driver rc 3), stops bootstrap::apply before any
# render, as a failed read of the provider does: an empty kind drops the
# values and the default entries of the driver. The Go twin reads the spec
# in memory and has no such read.
@test "bootstrap::apply stops on a read of the kind that fails or ends early" {
  local mode
  write_cluster_spec "testcni"
  for mode in fail cut; do
    : > "${CAPTURED_BUILD_DIR_FILE}"
    _yq_cut "${KIND_READ_TEXT}" "${mode}"
    run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}"
    unset -f yq
    [[ "${status}" == 1 && "${output}" == *"bootstrap: failed to read ${CLUSTER_YAML}"* ]] \
      || { echo "${mode}: rc ${status}, output '${output}'"; return 1; }
    [[ ! -s "${CAPTURED_BUILD_DIR_FILE}" ]] || { echo "${mode}: the entry was rendered"; return 1; }
    [[ "$(wc -l < "${YQ_CUT_LOG}")" == 1 ]] || { echo "${mode}: the stub ran $(wc -l < "${YQ_CUT_LOG}") times"; return 1; }
  done
}

# A valueFiles file of an entry with a form that is not on the allow-list,
# also a file that yq cannot read, fails the entry before the merge, with
# the text of the render. The failed entry keeps its dir and its valueFiles
# (the 11th out-param): lo audit reads them. Files on the allow-list go to
# the merge. The Go twin is
# TestParseRefusesAFormInAValueFilesFileBeforeTheMerge, with the same rows.
@test "bootstrap::_parse_entry refuses a valueFiles file with a form that lo does not stack" {
  local p_name p_dir p_inline p_env p_wait p_deps p_ex p_key p_vf i
  local anchor unread docs tag merge complex style plain root bom directive nonfinite
  _form_texts
  local entry='{"app":{"valueFiles":["./vf.yaml","./bad.yaml"]}}'
  local vf="${PATH_CLUSTERS}/test.lok8s.dev/./vf.yaml" bad="${PATH_CLUSTERS}/test.lok8s.dev/./bad.yaml"
  mkdir -p "${PATH_LOK8S}/addons/app"
  printf 'kind: ChartRenderer\n' > "${PATH_LOK8S}/addons/app/chart.yaml"
  printf 'x: 1\n' | write_value_file "vf.yaml"
  local -a rows=(
    "${tag}" 'a: ! 12\n'
    "${tag}" 'a: !!str 12\n'
    "${tag}" '!!int 1: a\n'
    "${unread}" 'a: 1\na: 2\n'
    "${anchor}" 'a: &k b\n*k : 1\n'
    "${anchor}" 'x: &x {a: 1}\nz:\n  <<: *x\n'
    "${unread}" 'a: &a.b 1\n'
    "${merge}" '"<<": {a: 1}\n'
    "${complex}" '[a]: 1\n'
    "${unread}" '? a\n: 1\n'
    "${unread}" 'a:\n\tb: 1\n'
    "${unread}" 'a: 1\xe2\x80\xa8b: 2\n'
    "${plain}" '1: a\n'
    "${docs}" 'a: 1\n---\n'
    "${unread}" 'a: [\n'
    "${root}" '- a\n'
    "${bom}" '{\n\xef\xbb\xbfa: 1}\n'
    "${directive}" '%YAML 1.1\n---\na: 1\n'
    "${unread}" 'k: {a:}\n'
    "${unread}" 'k: "\\/"\n'
    "${nonfinite}" 'a: .inf\n'
  )
  export MERGELOG="${BATS_TEST_TMPDIR}/merge.log"
  : > "${MERGELOG}"
  addons::_merge_values() { echo "merge $*" >> "${MERGELOG}"; return 1; }
  for (( i = 0; i < ${#rows[@]}; i += 2 )); do
    printf '%b' "${rows[i + 1]}" | write_value_file "bad.yaml"
    run bootstrap::_parse_entry "test.lok8s.dev" "${entry}" p_name p_dir p_inline p_env p_wait p_deps p_ex p_key p_vf
    assert_failure
    assert_output --partial "bootstrap: 'app' valueFiles: ${bad} holds ${rows[i]}, which lo does not stack"
    [ ! -s "${MERGELOG}" ] || { echo "the merge ran before the refusal of row $((i / 2)):"; cat "${MERGELOG}"; return 1; }
    p_dir="" p_vf=""
    ! bootstrap::_parse_entry "test.lok8s.dev" "${entry}" p_name p_dir p_inline p_env p_wait p_deps p_ex p_key p_vf 2>/dev/null
    [[ "${p_dir}" == "${PATH_LOK8S}/addons/app" && "${p_vf}" == "${vf}"$'\n'"${bad}" ]] \
      || { echo "row $((i / 2)): dir '${p_dir}', valueFiles '${p_vf}'"; return 1; }
  done
  # Files on the allow-list go to the merge. A merge that fails gives the
  # text of the Go twin TestParseMergeFailureMessage.
  printf 'a: 1\n' | write_value_file "bad.yaml"
  run bootstrap::_parse_entry "test.lok8s.dev" "${entry}" p_name p_dir p_inline p_env p_wait p_deps p_ex p_key p_vf
  assert_failure
  assert_output --partial "bootstrap: 'app' valueFiles: failed to merge (${vf} ${bad})"
  [ -s "${MERGELOG}" ] || { echo "the merge did not run"; return 1; }
  unset -f addons::_merge_values
  source "${_PROJECT_ROOT}/.lok8s/libs/addons"
  printf 'x: {a: 1}\n"1": one\n' | write_value_file "vf.yaml"
  printf 'z: [1, {b: c}]\n' | write_value_file "bad.yaml"
  bootstrap::_parse_entry "test.lok8s.dev" "${entry}" p_name p_dir p_inline p_env p_wait p_deps p_ex p_key p_vf
  [ "$(yq -r '.x.a' <<<"${p_inline}")" = "1" ]
  [ "$(yq -r '.z[1].b' <<<"${p_inline}")" = "c" ]
}

# After the write of values.merged.yaml, lo reads the file again and
# compares it with the merged tree (addons::_reads_back). Values that YAML
# can write in more than one way (a date, a quoted "on", a quoted number, a
# block scalar that keeps its line ends, a null in a flow list) read back,
# so the render goes on. A staged file that is not the same stops the
# render, names the addon folder, and the copy is removed: kustomize does
# not run. The cases (a sed expression on the staged file each): the quotes
# of the string "1" are gone (the value is the number 1), the quotes of the
# string "on" are gone (YAML 1.2 reads the same string, Helm with YAML 1.1
# reads true), another value of another key, and one more key. A plain `on`
# of a values file stays plain and reads back. The Go twin is
# TestRenderReadsBackTheStagedValues.
@test "addons::render reads the staged values.merged.yaml back" {
  local dir="${PATH_LOK8S}/addons/app" sedexp
  local -a seds=('s/^q: "1"$/q: 1/' 's/^s: "on"$/s: on/' 's/^i: 3$/i: 4/' 's/^i: 3$/i: 3\nz: 1/')
  mkdir -p "${dir}"
  printf 'kind: ChartRenderer\n' > "${dir}/chart.yaml"
  printf 'd: 2001-12-14\ns: "on"\np: on\nq: "1"\nb: |+\n  x\n\nl: [1, "2", ~, {c: d}]\n' > "${dir}/values.yaml"
  _stage_capture
  run addons::render "${dir}" "lo" "" "i: 3"
  assert_success
  _merged_is s on
  _merged_is p on
  _merged_is q 1
  _merged_is i 3
  [ "$(yq -r '.q | tag' "${STAGED}/values.merged.yaml")" = "!!str" ]
  grep -qx 'p: on' "${STAGED}/values.merged.yaml"
  grep -qx 's: "on"' "${STAGED}/values.merged.yaml"
  eval "_orig_$(declare -f addons::_write_staged)"
  addons::_write_staged() {
    if [[ "${1}" == */values.merged.yaml ]]; then
      sed "${sedexp}" | _orig_addons::_write_staged "${1}"
    else
      _orig_addons::_write_staged "${1}"
    fi
  }
  for sedexp in "${seds[@]}"; do
    echo "case: ${sedexp}"
    rm -rf -- "${STAGED}"
    run addons::render "${dir}" "lo" "" "i: 3"
    assert_failure
    assert_output --partial "addons::render: the staged values.merged.yaml for ${dir} is not the same as the merged values (lo read it again after the write)"
    [ ! -e "${STAGED}" ] || { echo "kustomize ran after the refusal"; return 1; }
    _no_temp_left
  done
}

# spec.bootstrap gives the inline values of each entry: a form that is not
# on the allow-list in it, in any entry, stops bootstrap::inline_values (and
# bootstrap::apply) before the first write, with an error that names the
# spec file. A spec file that yq cannot read, and a key twice or an explicit
# key in the whole file, stop them too (also an explicit key in the values
# of an entry, and in the entry itself). An anchor, an alias or a merge key
# stops them on the path to spec.bootstrap (spec: *x, a merge key in spec)
# and under it (an alias there to an anchor outside). A tag and a plain bool
# key outside spec.bootstrap, a quoted key, and an anchor and its aliases
# off the path (under spec.kubeone), pass. The Go twin is
# TestSpecFormErrorRefusesAFormInSpecBootstrap, with the same rows.
@test "bootstrap::_spec_form_error refuses a form in spec.bootstrap" {
  local i
  local anchor unread docs tag merge complex style plain root bom directive nonfinite
  _form_texts
  local -a rows=(
    "${anchor}" 'kind: KubeOne\nspec:\n  bootstrap:\n    - cilium:\n        values: &v {kubeProxyReplacement: true}\n'
    "${merge}" 'kind: KubeOne\nspec:\n  bootstrap:\n    - cilium:\n        values: {<<: {kubeProxyReplacement: true}}\n'
    "${plain}" 'kind: KubeOne\nspec:\n  bootstrap:\n    - cilium:\n        values: {hubble: {on: true}}\n'
    "${tag}" 'kind: KubeOne\nspec:\n  bootstrap:\n    - x: {values: {a: !!str 1}}\n    - cilium\n'
    "${anchor}" 'kind: KubeOne\nb: &b [cilium]\nspec:\n  bootstrap: *b\n'
    "${anchor}" 'kind: KubeOne\nx: &v {a: 1}\nspec:\n  bootstrap:\n    - cilium: {values: *v}\n'
    "${anchor}" 'kind: KubeOne\nspec:\n  bootstrap:\n    - &c cilium\n'
    "${anchor}" 'kind: KubeOne\nx: &x {bootstrap: [cilium]}\nspec: *x\n'
    "${merge}" 'kind: KubeOne\nspec:\n  <<: {kubeone: {a: 1}}\n  bootstrap:\n    - cilium\n'
    "${unread}" 'kind: KubeOne\nx: 1\nx: 2\nspec:\n  bootstrap:\n    - cilium\n'
    "${unread}" 'kind: KubeOne\nspec:\n  bootstrap:\n    - cilium:\n        values: {a: 1, a: 2}\n'
    "${unread}" 'kind: KubeOne\n? spec\n: {bootstrap: [cilium]}\n'
    "${unread}" 'kind: KubeOne\nspec: [\n'
    "${unread}" 'kind: KubeOne\nspec:\n  bootstrap:\n    - cilium:\n        values: {?policyAuditMode: true}\n'
    "${unread}" 'kind: KubeOne\nspec:\n  bootstrap:\n    - cilium: {?valueFiles: [./vf.yaml]}\n'
  )
  for (( i = 0; i < ${#rows[@]}; i += 2 )); do
    printf '%b' "${rows[i + 1]}" > "${CLUSTER_YAML}"
    run bootstrap::_spec_form_error "${CLUSTER_YAML}"
    assert_failure
    assert_output --partial "bootstrap: ${CLUSTER_YAML} holds ${rows[i]}, which lo does not stack"
    run bootstrap::inline_values "test.lok8s.dev" "${CLUSTER_YAML}" cilium
    assert_failure
    assert_output --partial "bootstrap: ${CLUSTER_YAML} holds ${rows[i]}, which lo does not stack"
  done
  mkdir -p "${PATH_LOK8S}/addons/cilium"
  printf 'kind: ChartRenderer\n' > "${PATH_LOK8S}/addons/cilium/chart.yaml"
  printf 'kind: KubeOne\nx: !!str y\non: 1\nk: &k 1\nspec:\n  kubeone: {a: &v 1, b: *v, c: *k}\n  bootstrap:\n    - cilium:\n        values: {kubeProxyReplacement: true, "on": 1}\n' > "${CLUSTER_YAML}"
  run bootstrap::_spec_form_error "${CLUSTER_YAML}"
  assert_success
  run bootstrap::inline_values "test.lok8s.dev" "${CLUSTER_YAML}" cilium
  assert_success
  assert_output --partial "kubeProxyReplacement: true"
}

# With a root, an anchor, an alias and a merge key count on the path to the
# root (the document, the value of spec, the keys of both) and under it. One
# elsewhere passes: the three spec files of the parity harness of lo up and
# lo provision (a merge key under spec.kubernetes, an aliased list under
# spec.network, alias cycles and a merge of a map into itself in fields of
# the document) pass. A merge key on the path comes first, also before an
# anchor under the root. A mapping on the path with an anchor (or an alias
# of it) is an anchor, also when it holds a merge key. An alias as a key
# has its own name in yq: *a is not the key spec, also when a names the
# text spec, and it is an anchor on the path. The Go twin is
# TestBootstrapProblem in internal/yqsem/forms_test.go, with the same rows.
@test "addons::_form_problem with a root reads an anchor, an alias and a merge key on the path to it" {
  local i f="${BATS_TEST_TMPDIR}/spec.yaml"
  local anchor unread docs tag merge complex style plain root bom directive nonfinite
  _form_texts
  local -a rows=(
    '' 'spec:\n  x: &k 1\n  bootstrap:\n    - cilium: {values: {q: 1}, wait: true}\n'
    '' 'x: &k 1\nspec:\n  kubeone: {a: &v 1, b: *v, c: *k}\n  bootstrap:\n    - cilium\n'
    "${anchor}" 'spec:\n  bootstrap:\n    - cilium: {values: {a: &v 1}}\n'
    "${anchor}" 'spec:\n  bootstrap:\n    - &c cilium\n'
    "${anchor}" 'x: &v {a: 1}\nspec:\n  bootstrap:\n    - cilium: {values: *v}\n'
    "${anchor}" 'x: &b [cilium]\nspec:\n  bootstrap: *b\n'
    "${anchor}" 'x: &x {bootstrap: [cilium]}\nspec: *x\n'
    "${anchor}" 'x: &x {<<: {a: 1}, bootstrap: [cilium]}\nspec: *x\n'
    "${anchor}" 'spec: &s\n  bootstrap:\n    - cilium\n'
    "${anchor}" '&k spec:\n  bootstrap:\n    - cilium\n'
    "${anchor}" 'spec:\n  &k bootstrap:\n    - cilium\n'
    "${merge}" 'spec:\n  <<: {kubeone: {a: 1}}\n  bootstrap:\n    - cilium\n'
    "${merge}" 'x: &x {kubeone: {a: 1}}\nspec:\n  <<: *x\n  bootstrap:\n    - cilium\n'
    "${merge}" '<<: {x: 1}\nspec:\n  bootstrap:\n    - cilium\n'
    "${merge}" 'spec:\n  <<: {kubeone: {a: 1}}\n  bootstrap:\n    - &c cilium\n'
    "${anchor}" 'spec: &s\n  <<: {a: 1}\n  bootstrap:\n    - cilium\n'
    "${anchor}" 'x: &a spec\n*a :\n  <<: {kubeone: {a: 1}}\n  bootstrap:\n    - cilium\n'
    "${anchor}" 'x: &a spec\n*a : {<<: {a: 1}}\nspec:\n  bootstrap:\n    - cilium\n'
    '' 'pinned: &pinned\n  version: v1.31.4\nspec:\n  kubernetes:\n    <<: *pinned\n'
    '' 'anchors:\n  one: &one corp.example.com\n  list: &list [*one, Example.TS.net., *one]\nspec:\n  network:\n    dnsSearch: *list\n'
    '' 'base: &base {x: 1}\nother: {<<: *base, y: 2}\ncyc: &cyc [x.example, *cyc]\nmore: *cyc\nselfm: &selfm {<<: *selfm}\nspec:\n  runtime: kind\n'
  )
  for (( i = 0; i < ${#rows[@]}; i += 2 )); do
    echo "case: ${rows[i + 1]}"
    printf '%b' "${rows[i + 1]}" > "${f}"
    run addons::_form_problem "${f}" .spec.bootstrap
    if [[ -z "${rows[i]}" ]]; then
      assert_failure
      assert_output ''
    else
      assert_success
      assert_output "${rows[i]}"
    fi
  done
  # Without a root, an anchor anywhere in the file counts.
  printf 'x: &k 1\ny: *k\n' > "${f}"
  run addons::_form_problem "${f}"
  assert_success
  assert_output "${anchor}"
}

# The walk to the root reads the entries as the Go twin reads them
# (yqsem.MapValue, addons::_raw_step): the entries of a mapping itself, the
# last entry of a name, an alias as a key by its own name (*spec is the key
# spec when its anchor has the name spec), and no merge key. The walk
# stops at an alias on the path, and MapValue reads through it: the first
# form is the same there ("a YAML anchor or alias"), not the node. So a merge
# cycle on the path ends at once, and a key with the tag !!merge is a merge
# key there. A merge key on the path comes first, also before an anchor of
# a mapping under it and before a tag under the root. The data limit stops
# a walk that follows a cycle: such a walk fails here and does not use the
# memory of the machine. The Go twin is TestBootstrapProblem in
# internal/yqsem/forms_test.go, with the same rows but the last three.
# These three are tagged nulls on the path, which the two parsers read in
# two ways (a known difference, which this check does not fix): the pinned
# yq reads `! null` with the tag ! (a spec that is not a mapping), and
# !!null [a] and !!null {<<: ...} as a null (no form). yaml.v3 reads
# `! null` as a null, and keeps the list (a spec that is not a mapping) and
# the mapping with its merge key (a merge key).
@test "addons::_form_problem with a root reads no node through a merge key on the path" {
  local anchor unread docs tag merge complex style plain root bom directive nonfinite
  local spec="a spec that is not a mapping"
  _form_texts
  ulimit -d 1048576
  _form_rows .spec.bootstrap \
    "${merge}" 'base: &b {<<: *b}\nspec: {<<: *b}\n' \
    "${merge}" 'b: &b {<<: *b}\nspec:\n  <<: *b\n  bootstrap:\n    - cilium: {values: {x: !!str 1}}\n' \
    "${merge}" 'b: &b {x: 1}\n<<: *b\nspec: &s\n  bootstrap:\n    - cilium\n' \
    '' 'n: &n {<<: *n}\nspec:\n  network: {<<: *n}\n  bootstrap:\n    - cilium\n' \
    "${merge}" 'spec:\n  !!merge defaults: {kubeone: {a: 1}}\n  bootstrap:\n    - cilium\n' \
    "${merge}" 'spec:\n  !!merge defaults: {bootstrap: [cilium]}\n' \
    "${merge}" '!!merge defaults: {x: 1}\nspec:\n  bootstrap:\n    - cilium\n' \
    "${merge}" 'k: &spec z\n*spec : {<<: {a: 1}}\n' \
    "${merge}" 'k: &spec z\nspec:\n  bootstrap:\n    - cilium\n*spec : {<<: {a: 1}}\n' \
    "${anchor}" 'k: &spec z\n*spec : {<<: {a: 1}}\nspec:\n  bootstrap:\n    - cilium\n' \
    "${spec}" 'spec: ! null\n' \
    '' 'spec: !!null [a]\n' \
    '' 'spec: !!null {<<: {a: 1}}\n'
}

# A read of the entries of bootstrap::inline_values that ends early (rc 0,
# the output cut before the end line) is the error of a file that lo cannot
# read, never "no entry": here the cut loses the cilium entry, or the last
# character of the end line. The Go twin reads the spec in one parse and
# has no such read.
@test "bootstrap::inline_values refuses a read of the entries that ends early" {
  local mode
  printf 'kind: KubeOne\nspec:\n  bootstrap:\n    - ccm: {values: {a: 1}}\n    - cilium: {values: {kubeProxyReplacement: true}}\n' > "${CLUSTER_YAML}"
  run bootstrap::inline_values "test.lok8s.dev" "${CLUSTER_YAML}" cilium
  assert_success
  assert_output "kubeProxyReplacement: true"
  for mode in cut chop; do
    _yq_cut '.spec.bootstrap[]?' "${mode}"
    run bootstrap::inline_values "test.lok8s.dev" "${CLUSTER_YAML}" cilium
    unset -f yq
    assert_failure
    assert_output --partial "bootstrap: ${CLUSTER_YAML} holds YAML that lo cannot read, which lo does not stack"
    [[ "$(wc -l < "${YQ_CUT_LOG}")" == 1 ]] || { echo "${mode}: the stub ran $(wc -l < "${YQ_CUT_LOG}") times"; return 1; }
  done
}

# The end line of a read holds a nonce of the run, so a record of the file
# is never the end line. Here the first entry of spec.bootstrap is the text
# of an end line without the nonce, and the read keeps its first line only
# (rc 0): the error of a file that lo cannot read, never "no entry", which
# would drop the cilium values.
@test "bootstrap::inline_values refuses a read that ends after an entry with the text of an end line" {
  printf 'kind: KubeOne\nspec:\n  bootstrap:\n    - lo-end-of-read\n    - cilium:\n        values:\n          policyAuditMode: true\n' > "${CLUSTER_YAML}"
  run bootstrap::inline_values "test.lok8s.dev" "${CLUSTER_YAML}" cilium
  assert_success
  assert_output "policyAuditMode: true"
  _yq_cut '.spec.bootstrap[]?' head 1
  run bootstrap::inline_values "test.lok8s.dev" "${CLUSTER_YAML}" cilium
  unset -f yq
  assert_failure
  assert_output --partial "bootstrap: ${CLUSTER_YAML} holds YAML that lo cannot read, which lo does not stack"
  [[ "$(wc -l < "${YQ_CUT_LOG}")" == 1 ]] || { echo "the stub ran $(wc -l < "${YQ_CUT_LOG}") times"; return 1; }
}

# The same for values whose only record is the text of an end line without
# the nonce: the print of the inline values keeps its first line only (rc
# 0), and the entry fails, never an entry without its inline values.
@test "bootstrap::_parse_entry refuses a print that ends after inline values with the text of an end line" {
  local p_name p_dir p_inline p_env p_wait p_deps p_ex p_key p_vf
  local entry='{"app":{"values":"lo-end-of-read"}}'
  mkdir -p "${PATH_LOK8S}/addons/app"
  printf 'kind: ChartRenderer\n' > "${PATH_LOK8S}/addons/app/chart.yaml"
  bootstrap::_parse_entry "test.lok8s.dev" "${entry}" p_name p_dir p_inline p_env p_wait p_deps p_ex p_key p_vf
  [[ "${p_inline}" == 'lo-end-of-read' ]] || { echo "inline '${p_inline}'"; return 1; }
  _yq_cut '.values | ... style' head 1
  run bootstrap::_parse_entry "test.lok8s.dev" "${entry}" p_name p_dir p_inline p_env p_wait p_deps p_ex p_key p_vf
  unset -f yq
  assert_failure
  assert_output --partial "bootstrap: failed to parse entry value from ${entry}"
  [[ "$(wc -l < "${YQ_CUT_LOG}")" == 1 ]] || { echo "the stub ran $(wc -l < "${YQ_CUT_LOG}") times"; return 1; }
}

# The end line is lo-end-of-read- and 32 hex characters of /dev/urandom,
# new each time the lib is sourced. When the nonce cannot be read, or is not
# 32 hex characters, the end line is empty and addons::_read_end refuses
# each read, also one whose output is complete.
@test "addons: the end line holds a nonce of the run, and with no nonce each read fails" {
  local first out
  [[ "${_ADDONS_END_LINE}" =~ ^lo-end-of-read-[0-9a-f]{32}$ ]] || { echo "end line '${_ADDONS_END_LINE}'"; return 1; }
  first="${_ADDONS_END_LINE}"
  source "${_PROJECT_ROOT}/.lok8s/libs/addons"
  [[ "${_ADDONS_END_LINE}" =~ ^lo-end-of-read-[0-9a-f]{32}$ && "${_ADDONS_END_LINE}" != "${first}" ]] \
    || { echo "second end line '${_ADDONS_END_LINE}'"; return 1; }
  out="$(yq -r "(.a), ${_ADDONS_END_EXPR}" <<<'a: 1')"
  addons::_read_end out
  [[ "${out}" == 1 ]] || { echo "out '${out}'"; return 1; }
  od() { return 1; }
  source "${_PROJECT_ROOT}/.lok8s/libs/addons"
  [[ -z "${_ADDONS_END_LINE}" ]] || { echo "od fails: end line '${_ADDONS_END_LINE}'"; return 1; }
  out="$(yq -r "(.a), ${_ADDONS_END_EXPR}" <<<'a: 1')"
  run addons::_read_end out
  assert_failure
  # With no end line, a JSON read ends with the empty JSON string, and an
  # output can be empty: each one fails too.
  out="$(yq -o=json -I=0 "(.a), ${_ADDONS_END_EXPR}" <<<'a: 1')"
  [[ "${out}" == $'1\n""' ]] || { echo "json out '${out}'"; return 1; }
  run addons::_read_end out json
  assert_failure
  out=''
  run addons::_read_end out
  assert_failure
  od() { printf ' 0a 1b\n'; }
  source "${_PROJECT_ROOT}/.lok8s/libs/addons"
  unset -f od
  [[ -z "${_ADDONS_END_LINE}" ]] || { echo "short nonce: end line '${_ADDONS_END_LINE}'"; return 1; }
  out="$(yq -r "(.a), ${_ADDONS_END_EXPR}" <<<'a: 1')"
  run addons::_read_end out
  assert_failure
}

# A child process gets neither the end line nor its expression in its
# environment: the lib removes the export attribute of both names, also
# when the caller exported them before, and when the caller sources the lib
# with set -a. The awk line at the end shows that env ran, and that set -a
# exported the other names of the lib.
@test "addons: a child process gets neither the end line nor its expression" {
  local names
  export _ADDONS_END_LINE=old _ADDONS_END_EXPR=old _ADDONS_END_NONCE=old
  source "${_PROJECT_ROOT}/.lok8s/libs/addons"
  [[ "${_ADDONS_END_LINE}" =~ ^lo-end-of-read-[0-9a-f]{32}$ ]] || { echo "end line '${_ADDONS_END_LINE}'"; return 1; }
  names="$(env | awk -F= '/^_ADDONS_END_/ { print $1 } /^_ADDONS_MERGE=/ { m = 1 } END { print (m ? "merge exported" : "merge not exported") }')"
  [[ "${names}" == "merge not exported" ]] || { echo "export: ${names}"; return 1; }
  names="$(set -a && source "${_PROJECT_ROOT}/.lok8s/libs/addons" && env | awk -F= '/^_ADDONS_END_/ { print $1 } /^_ADDONS_MERGE=/ { m = 1 } END { print (m ? "merge exported" : "merge not exported") }')"
  [[ "${names}" == "merge exported" ]] || { echo "set -a: ${names}"; return 1; }
}

# A read of the values: map of chart.yaml for the stack that ends early (rc
# 0, the output cut before the end line) stops the render ("failed to
# read"), never a layer with fewer or other values, and the render removes
# its copy and its temp file. The Go twin reads chart.yaml in one parse and
# has no such read.
@test "addons::render refuses a read of the values: map of chart.yaml that ends early" {
  local dir="${PATH_LOK8S}/addons/app" b="${BATS_TEST_TMPDIR}/boundary" mode
  mkdir -p "${dir}" "${b}"
  printf 'kind: ChartRenderer\nvalues:\n  only_map: map\n  last: map\n' > "${dir}/chart.yaml"
  printf 'key: own\n' > "${dir}/values.yaml"
  _stage_capture
  addons::dry_run_boundary "${b}"
  local bootstrap_dry_boundary="${b}" bootstrap_dry_run=1
  run addons::render "${dir}" "lo" "" ""
  assert_success
  _merged_is last map
  for mode in cut chop; do
    _yq_cut '^\(?\.values\)?(, |$)' "${mode}"
    run addons::render "${dir}" "lo" "" ""
    unset -f yq
    assert_failure
    assert_output --partial "addons::render: failed to read ${dir}/chart.yaml"
    [[ "$(wc -l < "${YQ_CUT_LOG}")" == 1 ]] || { echo "${mode}: the stub ran $(wc -l < "${YQ_CUT_LOG}") times"; return 1; }
    [ -z "$(ls -A "${b}/tmp")" ] || { echo "${mode}:"; ls -A "${b}/tmp"; return 1; }
  done
}

# A dry run stacks the same values as a real run, in a copy in its boundary,
# and leaves nothing there after the render.
@test "addons::render --dry-run stacks the listed files of chart.yaml in the boundary copy" {
  local dir="${PATH_LOK8S}/addons/app" b="${BATS_TEST_TMPDIR}/boundary"
  mkdir -p "${dir}" "${PATH_LOK8S}/addons/shared" "${b}"
  printf 'only_listed: listed\nkey: listed\n' > "${PATH_LOK8S}/addons/shared/base.yaml"
  printf 'kind: ChartRenderer\nvalueFiles:\n  - ../shared/base.yaml\nvalues:\n  only_map: map\n' > "${dir}/chart.yaml"
  printf 'key: own\n' > "${dir}/values.yaml"
  _stage_capture
  addons::dry_run_boundary "${b}"
  local bootstrap_dry_boundary="${b}" bootstrap_dry_run=1
  run addons::render "${dir}" "lo" "" "only_inline: inline"
  assert_success
  [[ "$(cat "${STAGED}/dir")" == "${b}/tmp/lok8s-addon-"* ]] || { cat "${STAGED}/dir"; return 1; }
  _merged_is only_listed listed
  _merged_is only_map map
  _merged_is key own
  _merged_is only_inline inline
  [ "$(yq -r 'has("values")' "${STAGED}/chart.yaml")" = "false" ]
  [ -z "$(ls -A "${b}/tmp")" ]
}

# The copy of the addon folder and the file of the values: map are in one
# temp folder of the render (lok8s-addon-*): a render that stops after both
# writes (here in the read-back, before any removal) leaves that one folder,
# and one rm -rf removes both. The Go twin keeps the values: map in memory.
@test "addons::render keeps its copy and the file of the values: map in one temp folder" {
  local dir="${PATH_LOK8S}/addons/app" b="${BATS_TEST_TMPDIR}/boundary"
  local -a left=()
  mkdir -p "${dir}" "${b}"
  printf 'kind: ChartRenderer\nvalues:\n  only_map: map\n' > "${dir}/chart.yaml"
  printf 'key: own\n' > "${dir}/values.yaml"
  addons::dry_run_boundary "${b}"
  local bootstrap_dry_boundary="${b}" bootstrap_dry_run=1
  addons::_reads_back() { exit 143; }
  run addons::render "${dir}" "lo" "" ""
  assert_failure 143
  mapfile -t left < <(ls -A "${b}/tmp")
  [[ "${#left[@]}" -eq 1 && "${left[0]}" == lok8s-addon-* ]] || { ls -A "${b}/tmp"; return 1; }
  [[ -d "${b}/tmp/${left[0]}/addon" && -f "${b}/tmp/${left[0]}/chart-values.yaml" ]] || { ls -AR "${b}/tmp"; return 1; }
  [[ "$(stat -c %a "${b}/tmp/${left[0]}/addon")" == 700 ]]
  rm -rf -- "${b}/tmp/${left[0]:?}"
}

# An empty kind or provider adds no own values file: a file named
# values..yaml is not a layer (the Go twin: addons.OwnValueFiles).
@test "addons::_own_value_files skips an empty kind and an empty provider" {
  local d="${BATS_TEST_TMPDIR}/own"
  mkdir -p "${d}"
  printf 'a: 1\n' > "${d}/values.yaml"
  printf 'a: 2\n' > "${d}/values..yaml"
  printf 'a: 3\n' > "${d}/values.lo.yaml"
  printf 'a: 4\n' > "${d}/values.hetzner.yaml"
  addons::_own_value_files "${d}" "" ""
  assert_equal "${_ADDONS_OWN[*]}" "${d}/values.yaml"
  addons::_own_value_files "${d}" lo ""
  assert_equal "${_ADDONS_OWN[*]}" "${d}/values.yaml ${d}/values.lo.yaml"
  addons::_own_value_files "${d}" "" hetzner
  assert_equal "${_ADDONS_OWN[*]}" "${d}/values.yaml ${d}/values.hetzner.yaml"
}

# The entry arrives as compact JSON. _parse_entry gives its values as block
# YAML that quotes a string only where YAML needs it, in both schemas, so
# the merged file is block YAML too: the bytes of the Go twin (yamlString in
# internal/bootstrap/parse.go, then MergeLayers). A map that only the inline
# values hold stays in block style, and a string that YAML reads as a bool
# keeps its double quotes.
@test "_parse_entry gives the inline values as block YAML, and addons::render merges them in block style" {
  local dir="${PATH_LOK8S}/addons/app" p_name p_dir p_inline p_env p_wait p_deps want
  mkdir -p "${dir}"
  printf 'kind: ChartRenderer\nmetadata:\n  name: app\n' > "${dir}/chart.yaml"
  printf 'all: own\nnested:\n  a: own\n' > "${dir}/values.yaml"
  want="$(printf 'all: inline\nnested:\n  b: inline\nonly_inline:\n  deep:\n    k: v\nquoted: "true"\nnum: 3')"
  bootstrap::_parse_entry "test.lok8s.dev" \
    '{"app":{"values":{"all":"inline","nested":{"b":"inline"},"only_inline":{"deep":{"k":"v"}},"quoted":"true","num":3}}}' \
    p_name p_dir p_inline p_env p_wait p_deps
  [ "${p_inline}" = "${want}" ] || { printf '%s\n' "${p_inline}"; return 1; }
  bootstrap::_parse_entry "test.lok8s.dev" \
    '{"app":{"all":"inline","nested":{"b":"inline"},"only_inline":{"deep":{"k":"v"}},"quoted":"true","num":3}}' \
    p_name p_dir p_inline p_env p_wait p_deps
  [ "${p_inline}" = "${want}" ] || { printf '%s\n' "${p_inline}"; return 1; }
  _stage_capture
  run addons::render "${dir}" "lo" "" "${p_inline}"
  assert_success
  printf 'all: inline\nnested:\n  a: own\n  b: inline\nonly_inline:\n  deep:\n    k: v\nquoted: "true"\nnum: 3\n' > "${BATS_TEST_TMPDIR}/want.yaml"
  cmp "${BATS_TEST_TMPDIR}/want.yaml" "${STAGED}/values.merged.yaml" || { cat "${STAGED}/values.merged.yaml"; return 1; }
}

# A scalar that a later layer sets keeps the style of that layer: Helm
# reads the merged file with YAML 1.1, where the plain `on` of the later
# layer is true, and a quoted "on" left from the earlier layer would be a
# string. yq's `*` alone keeps the earlier style. The Go twin is
# TestMergeNodesGivesAReplacedScalarTheStyleOfTheRightSide in
# internal/addons/merge_test.go.
@test "addons::render gives a scalar of a later layer its own style" {
  local dir="${PATH_LOK8S}/addons/app" p_name p_dir p_inline p_env p_wait p_deps
  mkdir -p "${dir}"
  printf 'kind: ChartRenderer\nmetadata:\n  name: app\n' > "${dir}/chart.yaml"
  # A quoted, a plain, a literal block, a single-quoted and a double-quoted
  # scalar of the base, each set again by the driver layer; keep is not.
  printf 'a: "off"\nb: on\nc: |\n  yes\nd: '"'"'x'"'"'\ne: "x"\nkeep: "on"\n' > "${dir}/values.yaml"
  printf 'a: on\nb: "off"\nc: yes\nd: "y"\ne: '"'"'on'"'"'\n' > "${dir}/values.lo.yaml"
  printf 'a: on\nb: "off"\nc: yes\nd: "y"\ne: '"'"'on'"'"'\nkeep: "on"\n' > "${BATS_TEST_TMPDIR}/want.yaml"
  _stage_capture
  run addons::render "${dir}" "lo" "" ""
  assert_success
  cmp "${BATS_TEST_TMPDIR}/want.yaml" "${STAGED}/values.merged.yaml" || { cat "${STAGED}/values.merged.yaml"; return 1; }
  # The valueFiles pre-merge of a bootstrap entry merges the same way.
  write_value_file "vf/base.yaml" < "${dir}/values.yaml"
  write_value_file "vf/layer.yaml" < "${dir}/values.lo.yaml"
  bootstrap::_parse_entry "test.lok8s.dev" '{"app":{"valueFiles":["./vf/base.yaml","./vf/layer.yaml"]}}' \
    p_name p_dir p_inline p_env p_wait p_deps
  [ "${p_inline}" = "$(cat "${BATS_TEST_TMPDIR}/want.yaml")" ] || { printf '%s\n' "${p_inline}"; return 1; }
}

# _name_case <file> <own 0|1> <link 0|1> <inline>: an addon folder with a
# chart.yaml that holds file (a link to nothing when link is 1), and a
# values.yaml when own is 1, rendered with the inline values.
_name_case() {
  local dir="${PATH_LOK8S}/addons/app"
  rm -rf "${dir}"
  mkdir -p "${dir}"
  : > "${KCALLS}"
  printf 'kind: ChartRenderer\n' > "${dir}/chart.yaml"
  (( ! ${2} )) || printf 'a: 1\n' > "${dir}/values.yaml"
  if (( ${3} )); then
    ln -s "${dir}/gone.yaml" "${dir}/${1}"
  else
    printf 'from_the_folder: true\n' > "${dir}/${1}"
  fi
  run addons::render "${dir}" "lo" "" "${4}"
}

# lo writes values.merged.yaml into its copy, and values.inline.yaml when
# there are inline values. When lo stacks and the addon folder holds a file
# (or a link) of such a name, the render stops before kustomize. A name that
# lo does not write in that render, and a render that does not stack, pass.
@test "addons::render refuses an addon folder that holds a name of its copy" {
  local dir="${PATH_LOK8S}/addons/app"
  local msg_tail=", and lo writes a file with this name in its copy of the folder. Rename the file"
  export KCALLS="${BATS_TEST_TMPDIR}/kustomize.calls"
  kustomize() {
    echo "kustomize $*" >> "${KCALLS}"
    echo "apiVersion: v1"; echo "kind: ConfigMap"; echo "metadata:"; echo "  name: x"
  }
  export -f kustomize
  _name_case values.merged.yaml 1 0 ""
  assert_failure
  assert_output --partial "addons::render: ${dir} holds values.merged.yaml${msg_tail}"
  [ ! -s "${KCALLS}" ]
  _name_case values.merged.yaml 1 1 ""
  assert_failure
  assert_output --partial "addons::render: ${dir} holds values.merged.yaml${msg_tail}"
  [ ! -s "${KCALLS}" ]
  _name_case values.inline.yaml 0 0 "a: 2"
  assert_failure
  assert_output --partial "addons::render: ${dir} holds values.inline.yaml${msg_tail}"
  [ ! -s "${KCALLS}" ]
  _name_case values.inline.yaml 1 0 ""
  assert_success
  _name_case values.merged.yaml 0 0 ""
  assert_success
}

# --skip-client-side-owned and one ClusterRoleBinding of a client-side
# writer that the manifest names in the namespaces a and b (an entry with
# no hook: kubectl drops the namespace and applies both to the one live
# object). lo leaves both documents out of the apply, and names the object
# once. Go: TestApplyOneSkipClientSideOwnedEachDocument.
@test "bootstrap::_apply_one: --skip-client-side-owned leaves out each document of one cluster-scoped object" {
  write_cluster_spec "testcni"
  kustomize() {
    local crb='apiVersion: rbac.authorization.k8s.io/v1\nkind: ClusterRoleBinding\nmetadata:\n  name: operator\n  namespace: %s\nroleRef:\n  apiGroup: rbac.authorization.k8s.io\n  kind: ClusterRole\n  name: operator\n'
    printf "${crb}---\n${crb}---\n" a b
    printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: keep\n'
  }
  export -f kustomize
  _csa_kubectl_stub $'O\trbac.authorization.k8s.io/v1\tClusterRoleBinding\t\toperator\tu-4\t5\nM\tkubectl-client-side-apply\tUpdate\t\trbac.authorization.k8s.io/v1\t\t{"f:kubectl.kubernetes.io/last-applied-configuration":{}}\n'
  local bootstrap_skip_csa=1
  run bootstrap::apply "test.lok8s.dev" "${CLUSTER_YAML}" "${KUBECONFIG_FILE}" </dev/null
  assert_success
  [ "$(grep -c 'left out of the apply' <<< "${output}")" -eq 1 ] || { echo "${output}"; return 1; }
  assert_output --partial "[warn] bootstrap: testcni: ClusterRoleBinding operator: left out of the apply (--skip-client-side-owned): a client-side writer (kubectl-client-side-apply) owns fields"
  [ "$(_csa_calls)" = "read apply" ] || { cat "${KCALLS}"; return 1; }
  [ "$(yq -r '.metadata.name' "${BATS_TEST_TMPDIR}/stdin.apply.1" | grep -v '^---$' | paste -sd,)" = keep ] || { cat "${BATS_TEST_TMPDIR}/stdin.apply.1"; return 1; }
}
