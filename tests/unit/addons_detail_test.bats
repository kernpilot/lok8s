#!/usr/bin/env bats
# addons_detail_test.bats — unit tests for `lo addons --detail` (installed
# inventory) and the in-repo config-help catalog (addons::_config_hint).

setup() {
  load "../test_helper"
  setup_tmpdir

  import() { :; }; export -f import
  :usage() { :; };  export -f :usage
  :args()  { shift; }; export -f :args

  source "${_PROJECT_ROOT}/.lok8s/utils/verbose.sh"
  source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap"
  source "${_PROJECT_ROOT}/.lok8s/libs/addons"
}

teardown() { teardown_tmpdir; }

_spec() {
  local d="$1"
  mkdir -p "${PATH_CLUSTERS}/${d}"
  cat > "${PATH_CLUSTERS}/${d}/cluster.lok8s.yaml"
}

# =============================================================================
# addons::detail — installed inventory (spec.bootstrap ∩ .lok8s/addons/)
# =============================================================================

@test "detail inventories framework addons with category + type + version + hint" {
  # Use the REAL addon tree so category/version come from the shipped labels.
  export PATH_LOK8S="${_PROJECT_ROOT}/.lok8s"
  mkdir -p "${PATH_CLUSTERS}/inv/targets/networking"
  _spec inv <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: inv }
spec:
  bootstrap:
    - cilium: { wait: true }
    - cert-manager
    - ./targets/networking: { dependsOn: [cert-manager] }
YAML
  run addons::detail inv
  assert_success
  assert_output --partial "Addons deployed by inv (kind=kubeone)"
  # cilium: framework addon, networking category, khelm, its config hint
  assert_output --partial "cilium"
  assert_output --partial "networking"
  assert_output --partial "policyAuditMode"
  # cert-manager: infrastructure category
  assert_output --partial "cert-manager"
  assert_output --partial "infrastructure"
  # the ./targets entry is listed as a per-cluster target (glue), not an addon
  assert_output --partial "networking"
  assert_output --partial "per-cluster glue in"
}

@test "detail on an empty bootstrap says the cluster deploys no addons" {
  export PATH_LOK8S="${_PROJECT_ROOT}/.lok8s"
  _spec empty <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: e }
spec:
  bootstrap: []
YAML
  run addons::detail empty
  assert_success
  assert_output --partial "deploys no addons"
}

@test "detail warns (not errors) for a missing cluster spec" {
  run addons::detail nonexistent-domain
  assert_success
  assert_output --partial "nothing to inventory"
}

# The written forms of a cilium entry, shared with the Go twin
# (internal/cli/cmd_addons_entryforms_test.go). Each case under
# tests/fixtures/bare-entry/cases has the cluster spec and the CONFIGURE cell
# of its row (hint). The addon dir goes to .lok8s/addons/cilium and to
# clusters/test.lok8s.dev/cilium (the dir of a `./cilium` path entry).
_entry_hint_case() {
  local fx="${_PROJECT_ROOT}/tests/fixtures/bare-entry" d hint
  for d in "${PATH_LOK8S}/addons/cilium" "${PATH_CLUSTERS}/test.lok8s.dev/cilium"; do
    mkdir -p "${d}"
    cp "${fx}/addon/chart.yaml" "${fx}/addon/values.yaml" "${d}/"
  done
  cp "${fx}/cases/${1}/cluster.lok8s.yaml" "${PATH_CLUSTERS}/test.lok8s.dev/cluster.lok8s.yaml"
  hint="$(cat "${fx}/cases/${1}/hint")"
  run addons::detail test.lok8s.dev
  assert_success
  [[ $'\n'"${output}"$'\n' == *"  ${hint}"$'\n'* ]] || {
    echo "no row ends with '${hint}' in:" >&2
    echo "${output}" >&2
    return 1
  }
}

@test "detail: a bare cilium gets the hint of cilium" { _entry_hint_case bare; }
@test "detail: a bare cilium/ gets the hint of cilium" { _entry_hint_case trailing-slash; }
@test "detail: a bare cilium/. gets the hint of cilium" { _entry_hint_case trailing-dot; }
@test "detail: a bare cilium/./ gets the hint of cilium" { _entry_hint_case trailing-dot-slash; }
@test "detail: a bare cilium// gets the hint of cilium" { _entry_hint_case trailing-double-slash; }
@test "detail: a bare a/cilium/. gets the hint of cilium" { _entry_hint_case nested-trailing-dot; }
@test "detail: a bare cilium/.. names addons and gets the default hint" { _entry_hint_case dot-dot; }
@test "detail: a bare . names addons and gets the default hint" { _entry_hint_case dot; }
@test "detail: a path entry ./cilium is a target" { _entry_hint_case path; }
@test "detail: a path entry ./cilium/ is a target" { _entry_hint_case path-trailing-slash; }
@test "detail: a path entry ./cilium/. is a target" { _entry_hint_case path-trailing-dot; }
@test "detail: a path entry ./cilium/./ is a target" { _entry_hint_case path-trailing-dot-slash; }

# PATH-TRAVERSAL GUARD: addons::detail builds a
# filesystem path from the caller-provided domain, so it must reject a
# traversal/injected name (same guard as bootstrap::dispatch) BEFORE touching
# the path — never inventory (or stat) an escaped location.
@test "detail rejects a path-traversal / absolute / injected domain" {
  local d
  for d in '../etc' '/abs' 'foo/../bar' '../../root' 'a/b' '.hidden'; do
    run addons::detail "${d}"
    assert_success
    assert_output --partial "Invalid domain"
    refute_output --partial "Addons deployed by"
  done
}

@test "detail accepts a valid (dotted) domain name" {
  export PATH_LOK8S="${_PROJECT_ROOT}/.lok8s"
  _spec good.example <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: g }
spec:
  bootstrap: []
YAML
  run addons::detail good.example
  assert_success
  assert_output --partial "Addons deployed by good.example"
}

@test "detail resolves a map-form entry as ONE addon (no shattering)" {
  export PATH_LOK8S="${_PROJECT_ROOT}/.lok8s"
  _spec mapform <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: m }
spec:
  bootstrap:
    - ccm:
        values:
          env:
            ROBOT_ENABLED: { value: "true" }
        wait: true
YAML
  run addons::detail mapform
  assert_success
  # ccm shows with its hint …
  assert_output --partial "ccm"
  assert_output --partial "hcloud CCM"
  # … and the map is NOT shattered into bogus rows named after the reserved keys.
  refute_line --regexp '^(values|env|wait|dependsOn)[[:space:]]'
}

# =============================================================================
# addons::_category — reads the lok8s.dev/category label
# =============================================================================

@test "_category reads the lok8s.dev/category label" {
  local dir="${PATH_LOK8S}/addons/fake"
  mkdir -p "${dir}"
  cat > "${dir}/kustomization.yaml" <<'YAML'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
labels:
  - pairs:
      lok8s.dev/name: fake
      lok8s.dev/category: storage
YAML
  assert_equal "$(addons::_category "${dir}")" "storage"
}

@test "_category returns - for an addon with no category label" {
  local dir="${PATH_LOK8S}/addons/bare"
  mkdir -p "${dir}"
  cat > "${dir}/kustomization.yaml" <<'YAML'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
YAML
  assert_equal "$(addons::_category "${dir}")" "-"
}

# =============================================================================
# config-help catalog PARITY — every shipped addon must have a config hint
# =============================================================================

@test "every .lok8s/addons/ dir has a config-help entry (parity, fails on drift)" {
  local missing="" d n hint
  for d in "${_PROJECT_ROOT}/.lok8s/addons/"*/; do
    [[ -d "${d}" ]] || continue
    n="$(basename "${d}")"
    hint="$(addons::_config_hint "${n}")"
    [[ -n "${hint}" ]] || missing="${missing} ${n}"
  done
  assert_equal "${missing}" ""
}

@test "config hints are one-liners (no embedded newline)" {
  local d n hint
  for d in "${_PROJECT_ROOT}/.lok8s/addons/"*/; do
    [[ -d "${d}" ]] || continue
    n="$(basename "${d}")"
    hint="$(addons::_config_hint "${n}")"
    run bash -c "printf '%s' \"${hint}\" | wc -l | tr -d ' '"
    assert_output "0"
  done
}

@test "an unknown addon name has no curated hint (empty)" {
  assert_equal "$(addons::_config_hint definitely-not-an-addon)" ""
}

# =============================================================================
# the rc 2 contract — a malformed kind is never defaulted to "lo"
# =============================================================================
#
# domain::spec_driver separates "nothing to read" (rc 1, or the fallback) from
# "present but not a bare driver name" (rc 2, never defaulted) precisely so a
# crafted kind cannot be laundered into a valid one. Both addons call sites
# used to write `|| kind="lo"`, which defaults on BOTH — the contract said one
# thing and the callers did another.

@test "addons::_driver refuses a malformed kind instead of assuming lo" {
  _spec bad <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: ../../evil
metadata: { name: bad }
YAML
  run addons::_driver bad
  assert_failure
  # refute_LINE, not --partial: the refusal message names 'lo' in its own text.
  # What must not happen is _driver EMITTING lo as the answer.
  refute_line "lo"
}

@test "addons::_driver still falls back to lo when there is no spec at all" {
  mkdir -p "${PATH_CLUSTERS}/nospec"
  run addons::_driver nospec
  assert_success
  assert_output "lo"
}

@test "addons::detail refuses a malformed kind instead of assuming lo" {
  export PATH_LOK8S="${_PROJECT_ROOT}/.lok8s"
  _spec bad2 <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: "a b"
metadata: { name: bad2 }
spec:
  bootstrap:
    - cilium
YAML
  run addons::detail bad2
  assert_failure
  refute_output --partial "kind=lo"
}

# addons::detail lists only the entries that the apply reads: a spec with a
# form that the apply paths refuse (a merge key on the path to
# spec.bootstrap, also when spec holds only the merge key, or a plain .nan
# value) is the error line of bootstrap::_resolve_entries, rc 1, and no
# table. Go twin: TestAddonsDetailRefusesAFormThatTheApplyRefuses
# (internal/cli).
@test "addons::detail refuses a spec form that the apply paths refuse" {
  export PATH_LOK8S="${_PROJECT_ROOT}/.lok8s"
  local d spec
  printf 'kind: Lo\nmetadata: { name: m }\nspec:\n  <<: {bootstrap: [cert-manager]}\n' | _spec mergeonly
  printf 'kind: KubeOne\nmetadata: { name: m }\nspec:\n  <<: {x: 1}\n  bootstrap: [cert-manager]\n' | _spec mergeown
  printf 'kind: KubeOne\nmetadata: { name: n }\nspec:\n  bootstrap:\n    - cilium: {values: {a: .nan}}\n' | _spec nan
  for d in mergeonly:"a merge key (<<)" mergeown:"a merge key (<<)" nan:"a plain .nan or .inf value"; do
    spec="${PATH_CLUSTERS}/${d%%:*}/cluster.lok8s.yaml"
    run --separate-stderr addons::detail "${d%%:*}"
    assert_failure 1
    [ -z "${output}" ] || { echo "${d%%:*}: stdout ${output}"; return 1; }
    [ "${stderr}" = "[error] bootstrap: ${spec} holds ${d#*:}, which lo does not stack" ] \
      || { echo "${d%%:*}: stderr ${stderr}"; return 1; }
  done
}

@test "addons::_driver and addons::detail refuse a spec file with a second document" {
  # The layout message, not the malformed-kind one: the kind is correct, the
  # layout is not. Go twin: TestDriverAndDetailRefuseASecondDocument.
  export PATH_LOK8S="${_PROJECT_ROOT}/.lok8s"
  printf 'kind: Lo\nspec:\n  bootstrap: []\n---\nkind: KubeOne\n' | _spec two
  local want="[error] ${PATH_CLUSTERS}/two/cluster.lok8s.yaml holds more than one YAML document. Remove lines 4 to 5 (the '---' at line 4 and everything after it)."
  run addons::_driver two
  assert_failure
  assert_output "${want}"
  run addons::detail two
  assert_failure
  assert_output "${want}"
}

@test "addons::_driver and addons::detail stop on a read of the kind that fails or ends early" {
  # domain::spec_driver rc 3: the spec has a kind that lo did not read. The
  # fallback 'lo' would pick the values file and the default entries of
  # another driver.
  command -v yq &>/dev/null || skip "yq not available"
  export PATH_LOK8S="${_PROJECT_ROOT}/.lok8s"
  printf 'kind: KubeOne\nspec:\n  bootstrap:\n    - cilium\n' | _spec cut
  local spec="${PATH_CLUSTERS}/cut/cluster.lok8s.yaml" mode want
  for mode in fail cut; do
    want=kind
    [[ "${mode}" != fail ]] || want="kind parse"
    _kind_read_stub "${mode}"
    run addons::_driver cut
    unset -f yq
    [[ "${status}" == 1 ]] || { echo "_driver ${mode}: rc ${status}, want 1; output: ${output}"; return 1; }
    assert_output "[error] failed to read the kind of the cluster spec for 'cut' (${spec}), so lo does not assume 'lo'"
    [[ "$(_kind_stub_calls)" == "${want}" ]] || { echo "_driver ${mode}: the stub answered '$(_kind_stub_calls)', want '${want}'"; return 1; }
    _kind_read_stub "${mode}"
    run addons::detail cut
    unset -f yq
    [[ "${status}" == 1 ]] || { echo "detail ${mode}: rc ${status}, want 1; output: ${output}"; return 1; }
    assert_output "[error] failed to read the kind of the cluster spec for 'cut' (${spec})"
    [[ "$(_kind_stub_calls)" == "${want}" ]] || { echo "detail ${mode}: the stub answered '$(_kind_stub_calls)', want '${want}'"; return 1; }
  done
}
