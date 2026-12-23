#!/usr/bin/env bats
# audit_test.bats — unit tests for libs/audit (lo audit — static security posture)
#
# Each security check is exercised with a fixture spec that SHOULD fail and one
# that passes, plus the scoring/exit contract and the stable --json schema.

setup() {
  load "../test_helper"
  setup_tmpdir

  import() { :; }; export -f import
  :usage() { :; };  export -f :usage
  :args()  { shift; }; export -f :args

  source "${_PROJECT_ROOT}/.lok8s/utils/verbose.sh"
  # The cilium check reads the value stack of libs/addons, which
  # libs/bootstrap imports in a real run.
  source "${_PROJECT_ROOT}/.lok8s/libs/addons"
  # audit delegates spec.bootstrap resolution to the shared bootstrap parser
  # (same functions the apply path uses) — the `lo` entrypoint loads it first.
  source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap"
  source "${_PROJECT_ROOT}/.lok8s/libs/audit"
  # The Kubernetes support table is dated: pin the audit's day so a fixture
  # version keeps its verdict after its minor reaches EOL.
  _AUDIT_TODAY=2026-10-06
}

teardown() { teardown_tmpdir; }

# --- fixture helpers ---------------------------------------------------------

# _spec <domain>  — write a cluster.lok8s.yaml from stdin.
_spec() {
  local d="$1"
  mkdir -p "${PATH_CLUSTERS}/${d}"
  cat > "${PATH_CLUSTERS}/${d}/cluster.lok8s.yaml"
}

# _cilium_values <driver> — write addons/cilium/values.<driver>.yaml from stdin.
_cilium_values() {
  mkdir -p "${PATH_LOK8S}/addons/cilium"
  # A chart addon, as the real cilium: the bootstrap parser refuses inline
  # values on an addon without chart.yaml (the Go twin: ciliumAddon). A test
  # that writes its own chart.yaml keeps it.
  [[ -f "${PATH_LOK8S}/addons/cilium/chart.yaml" ]] || printf 'name: cilium\n' > "${PATH_LOK8S}/addons/cilium/chart.yaml"
  cat > "${PATH_LOK8S}/addons/cilium/values.${1}.yaml"
}

# _kubeone_encryption <true|false> — write the KubeOne driver core config.
_kubeone_encryption() {
  mkdir -p "${PATH_LOK8S}/drivers/kubeone/cluster/core"
  cat > "${PATH_LOK8S}/drivers/kubeone/cluster/core/kubeone.yaml" <<YAML
apiVersion: kubeone.k8c.io/v1beta2
kind: KubeOneCluster
features:
  encryptionProviders:
    enable: ${1}
YAML
}

# _target <domain> <name> — write a target manifest from stdin.
_target() {
  local d="$1" f="$2"
  mkdir -p "${PATH_CLUSTERS}/${d}/targets/${f%/*}"
  cat > "${PATH_CLUSTERS}/${d}/targets/${f}"
}

# _status_of <id> / _sev_of <id> — read the current findings accumulator.
_status_of() {
  local want="$1" line id t s st d r
  for line in "${_AUDIT_FINDINGS[@]}"; do
    IFS=$'\t' read -r id t s st d r <<< "${line}"
    [[ "${id}" == "${want}" ]] && { echo "${st}"; return 0; }
  done
  echo "MISSING"
}
_sev_of() {
  local want="$1" line id t s st d r
  for line in "${_AUDIT_FINDINGS[@]}"; do
    IFS=$'\t' read -r id t s st d r <<< "${line}"
    [[ "${id}" == "${want}" ]] && { echo "${s}"; return 0; }
  done
  echo "MISSING"
}
# _detail_of <id> — the finding's detail text.
# _count_of <id>  — how many findings carry that id. One check emits ONE
# finding: _status_of/_sev_of stop at the first match, so a second finding
# under the same id would hide behind the first and double-count in the score.
_detail_of() {
  local want="$1" line id t s st d r
  for line in "${_AUDIT_FINDINGS[@]}"; do
    IFS=$'\t' read -r id t s st d r <<< "${line}"
    [[ "${id}" == "${want}" ]] && { echo "${d}"; return 0; }
  done
  echo "MISSING"
}
_count_of() {
  local want="$1" line id rest n=0
  for line in "${_AUDIT_FINDINGS[@]}"; do
    IFS=$'\t' read -r id rest <<< "${line}"
    [[ "${id}" == "${want}" ]] && n=$(( n + 1 ))
  done
  echo "${n}"
}

# =============================================================================
# Cilium policy enforcement — the headline: audit mode = insecure
# =============================================================================

@test "cilium policyAuditMode: true is a HIGH fail" {
  _cilium_values kubeone <<'YAML'
policyAuditMode: true
YAML
  _spec audit-cilium <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: [ cilium ]
YAML
  audit::run_domain audit-cilium
  assert_equal "$(_status_of cilium-policy-enforcement)" "fail"
  assert_equal "$(_sev_of cilium-policy-enforcement)" "high"
}

@test "cilium enforcing (no audit mode) passes" {
  _cilium_values kubeone <<'YAML'
policyAuditMode: false
policyEnforcementMode: default
YAML
  _spec enforce-cilium <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: [ cilium ]
YAML
  audit::run_domain enforce-cilium
  assert_equal "$(_status_of cilium-policy-enforcement)" "pass"
}

@test "cilium policyEnforcementMode: never is a fail" {
  _cilium_values kubeone <<'YAML'
policyEnforcementMode: never
YAML
  _spec never-cilium <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: [ cilium ]
YAML
  audit::run_domain never-cilium
  assert_equal "$(_status_of cilium-policy-enforcement)" "fail"
}

@test "an inline policyAuditMode: false overrides the driver default (pass)" {
  _cilium_values kubeone <<'YAML'
policyAuditMode: true
YAML
  _spec override-cilium <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap:
    - cilium: { policyAuditMode: false }
YAML
  audit::run_domain override-cilium
  assert_equal "$(_status_of cilium-policy-enforcement)" "pass"
}

# REGRESSION GUARD: the SHIPPED addons/cilium/values.kubeone.yaml default must
# trip the enforcement rule — so we notice if the insecure default is ever
# flipped. Reads the REAL file (copied in), not a fixture.
@test "the stock cilium values.kubeone.yaml trips the enforcement rule" {
  mkdir -p "${PATH_LOK8S}/addons/cilium"
  cp "${_PROJECT_ROOT}/.lok8s/addons/cilium/"values*.yaml \
    "${PATH_LOK8S}/addons/cilium/" 2>/dev/null || true
  _spec pilot <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: pilot }
spec:
  kubernetes: { version: "v1.35.5" }
  provider: { name: hetzner }
  bootstrap:
    - cilium: { wait: true }
YAML
  audit::run_domain pilot
  assert_equal "$(_status_of cilium-policy-enforcement)" "fail"
}

# SECURITY REGRESSION (audit::check_cilium): a merge/parse
# failure of the effective cilium values — e.g. an unparseable `values:` string
# in the spec.bootstrap inline override — made `merged` empty and fell through
# to the enforcing-PASS branch. Unreadable values can prove nothing: → unknown.
@test "an unparseable cilium values override → unknown, never a fall-through pass" {
  _cilium_values kubeone <<'YAML'
policyAuditMode: true
YAML
  # chart.yaml so the bootstrap parser accepts the `values:` reserved key
  # (values: is helm-only); the override itself is a broken YAML string.
  touch "${PATH_LOK8S}/addons/cilium/chart.yaml"
  _spec badinline <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap:
    - cilium:
        values: "policyAuditMode: [unclosed"
YAML
  audit::run_domain badinline
  assert_equal "$(_status_of cilium-policy-enforcement)" "unknown"
}

# The valueFiles and the values: map of the cilium chart.yaml go under the
# own files, in the stack that the render uses (addons::_value_stack). The
# Go twins are in internal/audit/checks_test.go.
_chart_cilium_spec() {
  _spec chart-cilium <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: [ cilium ]
YAML
}

@test "cilium: values.kubeone.yaml and the values: map of chart.yaml beat its listed file" {
  _cilium_values kubeone <<'YAML'
policyAuditMode: false
YAML
  printf 'policyAuditMode: true\npolicyEnforcementMode: never\n' > "${PATH_LOK8S}/addons/cilium-base.yaml"
  printf 'name: cilium\nvalueFiles:\n  - ../cilium-base.yaml\nvalues:\n  policyEnforcementMode: always\n' \
    > "${PATH_LOK8S}/addons/cilium/chart.yaml"
  _chart_cilium_spec
  audit::run_domain chart-cilium
  assert_equal "$(_status_of cilium-policy-enforcement)" "pass"
  assert_equal "$(_detail_of cilium-policy-enforcement)" \
    "Cilium enforces NetworkPolicies (policyAuditMode: false, policyEnforcementMode: always)."
}

# A read of the values: map of the cilium chart.yaml that ends early (rc 0,
# the output cut before the end line) is unknown, never a layer with fewer
# values (here the cut drops policyEnforcementMode: never, and the check
# would pass). The Go twin reads chart.yaml in one parse and has no such
# read.
@test "cilium: a read of the values: map of chart.yaml that ends early is unknown" {
  local log="${BATS_TEST_TMPDIR}/yq-values.log"
  _cilium_values kubeone <<'YAML'
policyAuditMode: false
YAML
  printf 'name: cilium\nvalues:\n  a: 1\n  policyEnforcementMode: never\n' > "${PATH_LOK8S}/addons/cilium/chart.yaml"
  _chart_cilium_spec
  audit::run_domain chart-cilium
  assert_equal "$(_status_of cilium-policy-enforcement)" "fail"
  # The stub drops the last line of each read of the values: map.
  : > "${log}"
  yq() {
    local out
    if [[ "${1-}" =~ ^\(?\.values\)?(,\ |$) ]]; then
      printf '%s\n' "${1}" >> "${log}"
      out="$(command yq "$@")" || return 1
      [[ "${out}" != *$'\n'* ]] || printf '%s\n' "${out%$'\n'*}"
      return 0
    fi
    command yq "$@"
  }
  audit::run_domain chart-cilium
  unset -f yq
  assert_equal "$(_status_of cilium-policy-enforcement)" "unknown"
  [[ "$(_detail_of cilium-policy-enforcement)" == "Could not parse/merge"* ]]
  [[ "$(wc -l < "${log}")" == 1 ]] || { echo "the stub ran $(wc -l < "${log}") times"; return 1; }
}

# _yq_cut is in tests/test_helper.bash.

# A read of the enforcement mode of the merged values that fails or ends
# early is unknown, never the pass of the default mode (the values here set
# never). The Go twin reads the values in memory and has no such read.
@test "cilium: a read of the enforcement mode that fails or ends early is unknown" {
  local mode
  _cilium_values kubeone <<'YAML'
policyAuditMode: false
policyEnforcementMode: never
YAML
  _chart_cilium_spec
  audit::run_domain chart-cilium
  assert_equal "$(_status_of cilium-policy-enforcement)" "fail"
  for mode in fail cut; do
    _yq_cut '.policyEnforcementMode' "${mode}"
    audit::run_domain chart-cilium
    unset -f yq
    [[ "$(_status_of cilium-policy-enforcement)" == unknown && "$(_detail_of cilium-policy-enforcement)" == "Could not parse/merge"* ]] \
      || { echo "${mode}: $(_status_of cilium-policy-enforcement): $(_detail_of cilium-policy-enforcement)"; return 1; }
    [[ -s "${YQ_CUT_LOG}" ]] || { echo "${mode}: the stub did not run"; return 1; }
  done
}

# The same for a values file whose enforcement mode is the text of an end
# line without the nonce: the read of the merged values keeps its first
# line only (rc 0), so its output is that value of the file on disk. The
# check is unknown, never the pass of the default mode.
@test "cilium: a read of the enforcement mode that ends after a value with the text of an end line is unknown" {
  _cilium_values kubeone <<'YAML'
policyAuditMode: false
policyEnforcementMode: lo-end-of-read
YAML
  _chart_cilium_spec
  audit::run_domain chart-cilium
  [[ "$(_detail_of cilium-policy-enforcement)" == *"policyEnforcementMode: lo-end-of-read)"* ]] \
    || { echo "full read: $(_status_of cilium-policy-enforcement): $(_detail_of cilium-policy-enforcement)"; return 1; }
  _yq_cut '.policyEnforcementMode' cut
  audit::run_domain chart-cilium
  unset -f yq
  [[ "$(_status_of cilium-policy-enforcement)" == unknown && "$(_detail_of cilium-policy-enforcement)" == "Could not parse/merge"* ]] \
    || { echo "cut: $(_status_of cilium-policy-enforcement): $(_detail_of cilium-policy-enforcement)"; return 1; }
  [[ "$(wc -l < "${YQ_CUT_LOG}")" == 1 ]] || { echo "the stub ran $(wc -l < "${YQ_CUT_LOG}") times"; return 1; }
}

# A read of spec.provider.name that fails or ends early is not an empty
# provider. Only the cilium check reads the provider (the values file of
# the provider; here policyAuditMode: true of values.hetzner.yaml, so the
# check would pass without it): the cilium check is unknown, and the other
# checks run. The cilium check gives that unknown after its checks of the
# files that it reads, so a form of the spec file that the read of yq cannot
# read (here a byte order mark in a flow mapping, which the pinned yq
# refuses) is named, not hidden by the failed read. The Go twin reads the
# spec in memory and has no such read.
@test "a read of the provider that fails or ends early makes the cilium check unknown" {
  local mode n spec_file="${PATH_CLUSTERS}/prov/cluster.lok8s.yaml"
  local unread="Could not read the effective Cilium values: the read of spec.provider.name in ${spec_file} failed or ended early, so the values file of the provider and the enforcement state cannot be proven."
  _cilium_values kubeone <<'YAML'
policyAuditMode: false
YAML
  printf 'policyAuditMode: true\n' > "${PATH_LOK8S}/addons/cilium/values.hetzner.yaml"
  _spec prov <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  provider: { name: hetzner }
  bootstrap: [ cilium ]
YAML
  audit::run_domain prov
  assert_equal "$(_status_of cilium-policy-enforcement)" "fail"
  n="${#_AUDIT_FINDINGS[@]}"
  for mode in fail cut; do
    _yq_cut '.spec.provider.name' "${mode}"
    audit::run_domain prov
    unset -f yq
    [[ "${#_AUDIT_FINDINGS[@]}" == "${n}" && "$(_status_of cilium-policy-enforcement)" == unknown ]] \
      || { echo "${mode}: ${#_AUDIT_FINDINGS[@]} findings (want ${n}), cilium $(_status_of cilium-policy-enforcement)"; return 1; }
    assert_equal "$(_detail_of cilium-policy-enforcement)" "${unread}"
    [[ -s "${YQ_CUT_LOG}" ]] || { echo "${mode}: the stub did not run"; return 1; }
  done
  # The form of the spec file wins over the failed read of the provider.
  printf 'apiVersion: cluster.lok8s.dev/v1beta1\nkind: KubeOne\nmetadata: { name: c }\nspec:\n  provider: { name: hetzner }\n  bootstrap:\n    - cilium: {values: {policyAuditMode: false,\n\357\273\277x: 1}}\n' | _spec prov
  _yq_cut '.spec.provider.name' fail
  audit::run_domain prov
  unset -f yq
  assert_equal "$(_status_of cilium-policy-enforcement)" "unknown"
  assert_equal "$(_detail_of cilium-policy-enforcement)" \
    "Could not read the effective Cilium values: ${spec_file} holds a byte order mark (U+FEFF), which the audit does not model, so the enforcement state cannot be proven."
  [[ -s "${YQ_CUT_LOG}" ]] || { echo "the stub did not run"; return 1; }
}

# A read of the kind that fails on a spec that yq can parse, or that ends
# early (domain::spec_driver rc 3), is not an empty kind. The cilium check
# reads the kind (the default entries and the values file of the driver;
# here policyAuditMode: true of values.kubeone.yaml over false of
# values.yaml, so the check would pass without it): it is unknown, and the
# other checks run. The Go twin reads the spec in memory and has no such
# read.
@test "a read of the kind that fails or ends early makes the cilium check unknown" {
  local mode n spec_file="${PATH_CLUSTERS}/knd/cluster.lok8s.yaml"
  local unread="Could not read the effective Cilium values: the read of .kind in ${spec_file} failed or ended early, so the default entries and the values file of the driver and the enforcement state cannot be proven."
  _cilium_values kubeone <<'YAML'
policyAuditMode: true
YAML
  printf 'policyAuditMode: false\n' > "${PATH_LOK8S}/addons/cilium/values.yaml"
  _spec knd <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: [ cilium ]
YAML
  audit::run_domain knd
  assert_equal "$(_status_of cilium-policy-enforcement)" "fail"
  n="${#_AUDIT_FINDINGS[@]}"
  # The verdict of each other check, to compare after the failed read.
  local line id t s st rest others now
  others=""
  for line in "${_AUDIT_FINDINGS[@]}"; do
    IFS=$'\t' read -r id t s st rest <<< "${line}"
    [[ "${id}" == cilium-policy-enforcement ]] || others+="${id} ${st}"$'\n'
  done
  for mode in fail cut; do
    _yq_cut "${KIND_READ_TEXT}" "${mode}"
    audit::run_domain knd
    unset -f yq
    [[ "${#_AUDIT_FINDINGS[@]}" == "${n}" && "$(_status_of cilium-policy-enforcement)" == unknown ]] \
      || { echo "${mode}: ${#_AUDIT_FINDINGS[@]} findings (want ${n}), cilium $(_status_of cilium-policy-enforcement): $(_detail_of cilium-policy-enforcement)"; return 1; }
    now=""
    for line in "${_AUDIT_FINDINGS[@]}"; do
      IFS=$'\t' read -r id t s st rest <<< "${line}"
      [[ "${id}" == cilium-policy-enforcement ]] || now+="${id} ${st}"$'\n'
    done
    [[ "${now}" == "${others}" ]] || { echo "${mode}: the verdicts of the other checks changed:"; echo "before: ${others}"; echo "after: ${now}"; return 1; }
    assert_equal "$(_detail_of cilium-policy-enforcement)" "${unread}"
    [[ "$(wc -l < "${YQ_CUT_LOG}")" == 1 ]] || { echo "${mode}: the stub ran $(wc -l < "${YQ_CUT_LOG}") times"; return 1; }
  done
}

@test "cilium: with no own value file, the listed file of chart.yaml is the stack" {
  mkdir -p "${PATH_LOK8S}/addons/cilium"
  printf 'policyAuditMode: true\n' > "${PATH_LOK8S}/addons/cilium-base.yaml"
  printf 'name: cilium\nvalueFiles:\n  - ../cilium-base.yaml\n' > "${PATH_LOK8S}/addons/cilium/chart.yaml"
  _chart_cilium_spec
  audit::run_domain chart-cilium
  assert_equal "$(_status_of cilium-policy-enforcement)" "fail"
}

@test "cilium: a value that only the listed file of chart.yaml sets survives the own files" {
  # The Go twin is TestCheckCiliumChartListedValueSurvivesTheOwnFiles.
  _cilium_values kubeone <<'YAML'
policyAuditMode: false
YAML
  printf 'policyEnforcementMode: never\n' > "${PATH_LOK8S}/addons/cilium-base.yaml"
  printf 'name: cilium\nvalueFiles:\n  - ../cilium-base.yaml\n' > "${PATH_LOK8S}/addons/cilium/chart.yaml"
  _chart_cilium_spec
  audit::run_domain chart-cilium
  assert_equal "$(_status_of cilium-policy-enforcement)" "fail"
  assert_equal "$(_detail_of cilium-policy-enforcement)" \
    "Cilium policyEnforcementMode: never — NetworkPolicy enforcement is disabled cluster-wide."
}

# _branch_case <inline 0|1> <status> <detail-prefix> [name=content...]: a
# cilium chart addon whose chart.yaml lists listed.yaml, with the files next
# to it (content goes through printf %b), audited with a spec whose cilium
# entry has inline values when inline is 1. Checks the status and the start
# of the detail.
_branch_case() {
  local dir="${PATH_LOK8S}/addons/cilium" kv
  rm -rf "${dir}"
  mkdir -p "${dir}"
  printf 'name: cilium\nvalueFiles:\n  - listed.yaml\n' > "${dir}/chart.yaml"
  if (( ${1} )); then
    _spec chart-cilium <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap:
    - cilium:
        values:
          other: 1
YAML
  else
    _chart_cilium_spec
  fi
  local status="${2}" detail="${3}"
  shift 3
  for kv in "$@"; do
    printf '%b' "${kv#*=}" > "${dir}/${kv%%=*}"
  done
  audit::run_domain chart-cilium
  [[ "$(_status_of cilium-policy-enforcement)" == "${status}" && "$(_detail_of cilium-policy-enforcement)" == "${detail}"* ]] \
    || { echo "files: $*"; echo "got: $(_status_of cilium-policy-enforcement) $(_detail_of cilium-policy-enforcement)"; return 1; }
}

@test "cilium: the audit follows the branch of the render" {
  # The Go twin is TestCheckCiliumFollowsTheBranchOfTheRender. A listed
  # file with more than one document is a form that the allow-list refuses
  # on both branches (in place, Helm reads the first document only;
  # stacked, the render refuses it): unknown, with the file named. When lo
  # stacks, the render refuses a folder that holds a name of its copy.
  local two='policyAuditMode: true\n---\npolicyAuditMode: false\n' off='policyAuditMode: false\n'
  local pass="Cilium enforces NetworkPolicies (policyAuditMode: false" unknown="Could not parse/merge"
  local docs="Could not read the effective Cilium values: ${PATH_LOK8S}/addons/cilium/listed.yaml holds more than one YAML document,"
  _branch_case 0 unknown "${docs}" "listed.yaml=${two}"
  _branch_case 0 unknown "${docs}" 'listed.yaml=policyAuditMode: true\n---\nother: 1\n---\npolicyAuditMode: false\n'
  _branch_case 0 unknown "${docs}" "listed.yaml=${two}" 'values.yaml=other: 1\n'
  _branch_case 0 unknown "${unknown}" "listed.yaml=${off}" 'values.yaml=other: 1\n' 'values.merged.yaml=other: 2\n'
  _branch_case 1 unknown "${unknown}" "listed.yaml=${off}" 'values.inline.yaml=other: 2\n'
  _branch_case 0 pass "${pass}" "listed.yaml=${off}" 'values.yaml=other: 1\n' 'values.inline.yaml=other: 2\n'
  _branch_case 0 pass "${pass}" "listed.yaml=${off}" 'values.merged.yaml=other: 2\n'
  # A link of such a name counts, also when its target is gone.
  _branch_case 0 pass "${pass}" "listed.yaml=${off}" 'values.yaml=other: 1\n'
  ln -s gone.yaml "${PATH_LOK8S}/addons/cilium/values.merged.yaml"
  audit::run_domain chart-cilium
  assert_equal "$(_status_of cilium-policy-enforcement)" "unknown"
}

# _read_problem_is <file> <cause>: the cilium finding is the unknown for
# file, which holds cause, with its detail and its remediation.
_read_problem_is() {
  local line id t s st d r=""
  assert_equal "$(_status_of cilium-policy-enforcement)" "unknown"
  assert_equal "$(_detail_of cilium-policy-enforcement)" \
    "Could not read the effective Cilium values: ${1} holds ${2}, which the audit does not model, so the enforcement state cannot be proven."
  for line in "${_AUDIT_FINDINGS[@]}"; do
    IFS=$'\t' read -r id t s st d r <<< "${line}"
    [[ "${id}" != cilium-policy-enforcement ]] || break
  done
  assert_equal "${r}" "Remove this form from ${1}, then re-run 'lo audit'."
}

# A values file of the stack that the allow-list refuses is unknown, with
# the file named, in place (no own file) and stacked (an own values.yaml).
# Helm decodes a !!binary value (bmV2ZXI= is never), Helm reads ! false as
# a string, Helm applies a merge key (<<), Helm reads the plain key on as
# true, and lo's merge and Helm can keep other entries of a key twice (YAML
# that lo cannot read, as an explicit key). Each anchor and alias, a second
# document and a file that does not parse are unknown too. Plain values
# pass. The cilium entry is a path
# (./targets/cilium), so the files are named with the ./ of the entry. The
# Go twin is TestCheckCiliumAFormThatTheAuditDoesNotModelIsUnknown, with the
# same rows.
@test "cilium: a form that the audit does not model is unknown, with the file named" {
  local dir="${PATH_CLUSTERS}/d.dev/./targets/cilium" i
  local anchor="a YAML anchor or alias" unread="YAML that lo cannot read" docs="more than one YAML document"
  local tag="a YAML tag" merge="a merge key (<<)" complex="a mapping key that is not a scalar"
  local plain="a plain mapping key that YAML can read as a number, a bool, a null or a date"
  local root="a document that is not a mapping"
  local bom="a byte order mark (U+FEFF)" directive="a YAML directive (a line that starts with %)"
  local nonfinite="a plain .nan or .inf value"
  # Each row: listed.yaml, values.yaml (empty: no file), the file named, the
  # form (empty: the check passes).
  local -a rows=(
    'policyAuditMode: false\npolicyEnforcementMode: !!binary bmV2ZXI=\n' '' listed.yaml "${tag}"
    'policyAuditMode: false\npolicyEnforcementMode: !!binary bmV2ZXI=\n' 'other: 1\n' listed.yaml "${tag}"
    'policyAuditMode: ! false\n' '' listed.yaml "${tag}"
    'policyAuditMode: !!bool false\n' '' listed.yaml "${tag}"
    'policyAuditMode: false\n<<: {policyAuditMode: true}\n' '' listed.yaml "${merge}"
    'policyAuditMode: false\n<<: {policyAuditMode: true}\n' 'other: 1\n' listed.yaml "${merge}"
    'policyAuditMode: false\n"<<": {policyAuditMode: true}\n' '' listed.yaml "${merge}"
    'policyAuditMode: false\n---\n<<: {policyAuditMode: true}\n' 'other: 1\n' listed.yaml "${docs}"
    'policyAuditMode: false\n!!binary cG9saWN5QXVkaXRNb2Rl: true\n' '' listed.yaml "${tag}"
    'policyAuditMode: false\n' 'policyEnforcementMode: !!binary bmV2ZXI=\n' values.yaml "${tag}"
    'policyAuditMode: true\npolicyAuditMode: false\n' '' listed.yaml "${unread}"
    'policyAuditMode: false\n' 'policyAuditMode: true\npolicyAuditMode: false\n' values.yaml "${unread}"
    'a: &k policyAuditMode\n*k : true\n' '' listed.yaml "${anchor}"
    '&k policyAuditMode: false\n' '' listed.yaml "${anchor}"
    'policyAuditMode: false\n[a]: 1\n' '' listed.yaml "${complex}"
    '? policyAuditMode\n: true\n' '' listed.yaml "${unread}"
    'x: &f true\npolicyAuditMode: *f\n' '' listed.yaml "${anchor}"
    'policyAuditMode: false\n' 'x: &e never\npolicyEnforcementMode: *e\n' values.yaml "${anchor}"
    'policyAuditMode: &f false\nz: *f\n' '' listed.yaml "${anchor}"
    '&r {policyAuditMode: false}\n' 'other: 1\n' listed.yaml "${anchor}"
    'policyAuditMode: false\nx: &x {a: 1}\nw:\n  <<: *x\nz: *x\n' '' listed.yaml "${anchor}"
    'policyAuditMode: false\nhubble:\n  on: true\n' '' listed.yaml "${plain}"
    'policyAuditMode: false\n' 'a: [\n' values.yaml "${unread}"
    '- policyAuditMode\n' '' listed.yaml "${root}"
    '{\n\xef\xbb\xbfpolicyAuditMode: true\n}\n' '' listed.yaml "${bom}"
    'policyAuditMode: false\n' '%YAML 1.1\n---\nother: 1\n' values.yaml "${directive}"
    'policyAuditMode: false\nx: .nan\n' '' listed.yaml "${nonfinite}"
    'policyAuditMode: false\nx: {a:}\n' '' listed.yaml "${unread}"
    'policyAuditMode: false\nx: "\\/"\n' '' listed.yaml "${unread}"
    'policyAuditMode: false\nx: {a: 1}\n"on": quoted\n' '' '' ''
  )
  (( ${#rows[@]} % 4 == 0 )) || { echo "${#rows[@]} fields"; return 1; }
  _spec d.dev <<'YAML'
kind: Lo
spec:
  bootstrap:
    - ./targets/cilium
YAML
  mkdir -p "${dir}"
  printf 'name: cilium\nvalueFiles:\n  - listed.yaml\n' > "${dir}/chart.yaml"
  for (( i = 0; i < ${#rows[@]}; i += 4 )); do
    printf '%b' "${rows[i]}" > "${dir}/listed.yaml"
    rm -f "${dir}/values.yaml"
    [[ -z "${rows[i + 1]}" ]] || printf '%b' "${rows[i + 1]}" > "${dir}/values.yaml"
    audit::run_domain d.dev
    if [[ -z "${rows[i + 3]}" ]]; then
      assert_equal "$(_status_of cilium-policy-enforcement)" "pass"
      assert_equal "$(_detail_of cilium-policy-enforcement)" \
        "Cilium enforces NetworkPolicies (policyAuditMode: false, policyEnforcementMode: default)."
      continue
    fi
    _read_problem_is "${dir}/${rows[i + 2]}" "${rows[i + 3]}" || { echo "row $((i / 4))"; return 1; }
  done
}

# The audit reads each file that it merges for the cilium entry, before the
# merge: spec.bootstrap as the spec file writes it, the valueFiles of the
# entry, and chart.yaml. The render gets the inline values as compact JSON,
# which keeps no tag and no anchor (yq's JSON gives `! false` as true), so
# the audit reads spec.bootstrap as YAML and gives unknown for each form
# that the allow-list refuses, with the spec file named; lo bootstrap
# refuses such a spec. A key twice and an explicit key count in the whole
# spec file, outside spec.bootstrap too: they can change the entries that
# each implementation reads. An anchor, an alias and a merge key count on
# the path to spec.bootstrap (the root mapping, the value of spec, their
# keys) and under it; one elsewhere passes. A valueFiles file that the
# allow-list refuses, or that does not parse, fails the parse of the entry:
# the audit gives unknown for it, with the file named, not "not in
# spec.bootstrap". A merge
# of the valueFiles that fails is unknown too. A plain .nan or .inf in
# spec.bootstrap, also in another entry, does not hide the cilium entry
# (JSON has no such number). A form in a spec with no spec.bootstrap is
# unknown for the per-driver default entry (lo: cilium). The Go twin is
# TestCheckCiliumReadsTheEntryItsValueFilesAndChartYAML, with the same rows.
@test "cilium: the spec entry, its valueFiles and chart.yaml are read before the merge" {
  local dom="${PATH_CLUSTERS}/d.dev" i f spec_file
  local dir="${dom}/targets/cilium"
  local anchor="a YAML anchor or alias" unread="YAML that lo cannot read" docs="more than one YAML document"
  local tag="a YAML tag" merge="a merge key (<<)"
  local plain="a plain mapping key that YAML can read as a number, a bool, a null or a date"
  local bom="a byte order mark (U+FEFF)" nonfinite="a plain .nan or .inf value"
  spec_file="${dom}/cluster.lok8s.yaml"
  # Each row: the spec file, vf.yaml (empty: no file), chart.yaml (empty:
  # name: cilium), the file named (SPEC, VF or CHART), the form (empty: the
  # check passes).
  local -a rows=(
    'kind: Lo\nspec:\n  bootstrap:\n    - ./targets/cilium: {values: {policyEnforcementMode: !!binary bmV2ZXI=}}\n' '' '' SPEC "${tag}"
    'kind: Lo\nspec:\n  bootstrap:\n    - ./targets/cilium: {values: {policyAuditMode: ! false}}\n' '' '' SPEC "${tag}"
    'kind: Lo\nspec:\n  bootstrap:\n    - ./targets/cilium: {values: &v {policyAuditMode: false}}\n' '' '' SPEC "${anchor}"
    'kind: Lo\nspec:\n  bootstrap:\n    - ./targets/cilium: {values: {<<: {policyAuditMode: true}, other: 1}}\n' '' '' SPEC "${merge}"
    'kind: Lo\nspec:\n  bootstrap:\n    - ./targets/cilium: {values: {policyAuditMode: true, policyAuditMode: false}}\n' '' '' SPEC "${unread}"
    'kind: Lo\nspec:\n  bootstrap:\n    - ./targets/cilium: {values: {hubble: {on: true}}}\n' '' '' SPEC "${plain}"
    'kind: Lo\nspec:\n  bootstrap:\n    - x: {values: &v {a: 1}}\n    - ./targets/cilium: {}\n' '' '' SPEC "${anchor}"
    'kind: Lo\nx: 1\nx: 2\nspec:\n  bootstrap:\n    - ./targets/cilium: {}\n' '' '' SPEC "${unread}"
    'kind: Lo\nx: &a 1\nspec:\n  bootstrap:\n    - ./targets/cilium: {values: {policyAuditMode: false}}\n' '' '' '' ''
    'kind: Lo\nspec: &s\n  bootstrap:\n    - ./targets/cilium: {values: {policyAuditMode: false}}\n' '' '' SPEC "${anchor}"
    'kind: Lo\nspec:\n  <<: {kubeone: {a: 1}}\n  bootstrap:\n    - ./targets/cilium: {values: {policyAuditMode: false}}\n' '' '' SPEC "${merge}"
    'kind: Lo\n? spec\n: {bootstrap: [./targets/cilium]}\n' '' '' SPEC "${unread}"
    'kind: Lo\nx: !!str y\nspec:\n  bootstrap:\n    - ./targets/cilium: {values: {policyAuditMode: false}}\n' '' '' '' ''
    'kind: Lo\nspec:\n  bootstrap:\n    - ./targets/cilium: {valueFiles: [./vf.yaml]}\n' 'policyAuditMode: ! false\n' '' VF "${tag}"
    'kind: Lo\nspec:\n  bootstrap:\n    - ./targets/cilium: {valueFiles: [./vf.yaml]}\n' 'policyAuditMode: true\npolicyAuditMode: false\n' '' VF "${unread}"
    'kind: Lo\nspec:\n  bootstrap:\n    - ./targets/cilium: {valueFiles: [./vf.yaml]}\n' '<<: {policyAuditMode: true}\n' '' VF "${merge}"
    'kind: Lo\nspec:\n  bootstrap:\n    - ./targets/cilium: {valueFiles: [./vf.yaml]}\n' 'x: &f true\npolicyAuditMode: *f\n' '' VF "${anchor}"
    'kind: Lo\nspec:\n  bootstrap:\n    - ./targets/cilium: {valueFiles: [./vf.yaml]}\n' 'policyAuditMode: true\n---\npolicyAuditMode: false\n' '' VF "${docs}"
    'kind: Lo\nspec:\n  bootstrap:\n    - ./targets/cilium: {valueFiles: [./vf.yaml]}\n' 'policyAuditMode: [\n' '' VF "${unread}"
    'kind: Lo\nspec:\n  bootstrap:\n    - ./targets/cilium: {}\n' '' 'name: cilium\nmetadata: &m {a: 1}\n' CHART "${anchor}"
    'kind: Lo\nspec:\n  bootstrap:\n    - ./targets/cilium: {}\n' '' 'name: ! cilium\n' CHART "${tag}"
    'kind: Lo\nspec:\n  bootstrap:\n    - ./targets/cilium: {values: {policyAuditMode: false, x: .nan}}\n' '' '' SPEC "${nonfinite}"
    'kind: Lo\nspec:\n  bootstrap:\n    - ./targets/cilium: {values: {policyAuditMode: false,\n\xef\xbb\xbfx: 1}}\n' '' '' SPEC "${bom}"
    'kind: Lo\nspec:\n  bootstrap:\n    - ./targets/cilium: {}\n' '' '{name: cilium,\n\xef\xbb\xbfvalueFiles: []}\n' CHART "${bom}"
    'kind: Lo\nspec:\n  bootstrap:\n    - ./targets/x: {values: {a: .inf}}\n    - ./targets/cilium: {}\n' '' '' SPEC "${nonfinite}"
    '\xef\xbb\xbfkind: Lo\nspec: {}\n' '' '' SPEC "${bom}"
    'kind: Lo\nspec:\n  bootstrap:\n    - ./targets/cilium: {values: {?policyAuditMode: true}}\n' '' '' SPEC "${unread}"
    'kind: Lo\nspec:\n  bootstrap:\n    - ./targets/cilium: {?valueFiles: [./vf.yaml]}\n' 'policyAuditMode: true\n' '' SPEC "${unread}"
    'kind: Lo\nspec:\n  bootstrap:\n    - ./targets/cilium: {valueFiles: [./vf.yaml]}\n' '? policyAuditMode\n: true\n' '' VF "${unread}"
    'kind: Lo\nspec:\n  bootstrap:\n    - ./targets/cilium: {}\n' '' '{name: cilium, ?valueFiles: [x.yaml]}\n' CHART "${unread}"
    'kind: Lo\nspec:\n  bootstrap:\n    - ./targets/cilium: {values: {.nan: 1, .nan: 2}}\n' '' '' SPEC "${unread}"
    'kind: Lo\nx: &n .nan\nspec:\n  bootstrap:\n    - ./targets/cilium: {values: {policyAuditMode: false, a: *n}}\n' '' '' SPEC "${anchor}"
    'kind: Lo\nspec:\n  bootstrap:\n    - ./targets/cilium: {values: {policyAuditMode: false, a: "\\'\''"}}\n' '' '' SPEC "${unread}"
    'kind: Lo\nspec:\n  bootstrap:\n    - ./targets/cilium: {values: {policyAuditMode: false}, valueFiles: [./vf.yaml]}\n' 'x: 1\nz: [1, {"on": 2}]\n' '' '' ''
  )
  (( ${#rows[@]} % 5 == 0 )) || { echo "${#rows[@]} fields"; return 1; }
  mkdir -p "${dir}"
  printf 'policyAuditMode: false\n' > "${dir}/values.yaml"
  for (( i = 0; i < ${#rows[@]}; i += 5 )); do
    printf '%b' "${rows[i]}" | _spec d.dev
    rm -f "${dom}/vf.yaml"
    [[ -z "${rows[i + 1]}" ]] || printf '%b' "${rows[i + 1]}" > "${dom}/vf.yaml"
    printf '%b' "${rows[i + 2]:-name: cilium\n}" > "${dir}/chart.yaml"
    audit::run_domain d.dev
    if [[ -z "${rows[i + 4]}" ]]; then
      assert_equal "$(_status_of cilium-policy-enforcement)" "pass"
      continue
    fi
    f="${rows[i + 3]/#SPEC/${spec_file}}"
    f="${f/#VF/${dom}/./vf.yaml}"
    f="${f/#CHART/${dom}/./targets/cilium/chart.yaml}"
    _read_problem_is "${f}" "${rows[i + 4]}" || { echo "row $((i / 5))"; return 1; }
  done
  # A merge of the valueFiles of the cilium entry that fails (a list of
  # inline values on a map) fails the parse of the entry: unknown, never
  # "not in spec.bootstrap".
  printf 'kind: Lo\nspec:\n  bootstrap:\n    - ./targets/cilium: {valueFiles: [./vf.yaml], values: [1]}\n' | _spec d.dev
  printf 'name: cilium\n' > "${dir}/chart.yaml"
  printf 'policyAuditMode: false\n' > "${dom}/vf.yaml"
  audit::run_domain d.dev
  assert_equal "$(_status_of cilium-policy-enforcement)" "unknown"
  assert_equal "$(_detail_of cilium-policy-enforcement)" \
    "Could not read the effective Cilium values: lo cannot parse the cilium entry of spec.bootstrap in ${spec_file} (lo bootstrap refuses it), so the enforcement state cannot be proven."
  # A cilium entry that fails the parse before its valueFiles is found all
  # the same: unknown, never "not in spec.bootstrap".
  printf 'kind: Lo\nspec:\n  bootstrap:\n    - ./targets/cilium: {valueFiles: [./missing.yaml]}\n' | _spec d.dev
  audit::run_domain d.dev
  assert_equal "$(_status_of cilium-policy-enforcement)" "unknown"
  assert_equal "$(_detail_of cilium-policy-enforcement)" \
    "Could not read the effective Cilium values: lo cannot parse the cilium entry of spec.bootstrap in ${spec_file} (lo bootstrap refuses it), so the enforcement state cannot be proven."
}

# An entry that the parse refuses before it finds the folder of the entry
# (a map with more than one key, a value that is not a map, a read of yq
# that fails) can be the cilium entry: with no other cilium entry, the check
# is unknown, never "not in spec.bootstrap". With a cilium entry that
# parses, the audit reads that entry. A failed entry that is not cilium is
# skipped. The Go twin is TestCheckCiliumMalformedEntry, with the same rows
# (a read of yq that fails is bash only).
@test "cilium: an entry that the parse cannot place is unknown" {
  local dom="${PATH_CLUSTERS}/d.dev" i spec_file
  local unplaced="Could not read the effective Cilium values: lo cannot parse an entry of spec.bootstrap in %s (lo bootstrap refuses it), so the audit cannot tell whether it is the cilium entry."
  spec_file="${dom}/cluster.lok8s.yaml"
  mkdir -p "${PATH_LOK8S}/addons/cilium"
  printf 'name: cilium\n' > "${PATH_LOK8S}/addons/cilium/chart.yaml"
  printf 'policyAuditMode: true\n' > "${PATH_LOK8S}/addons/cilium/values.yaml"
  # Each row: the spec file, the status, the detail (empty: not checked;
  # "not in" for the pass of no cilium entry).
  local -a rows=(
    'kind: Lo\nspec:\n  bootstrap:\n    - cilium: {}\n      other: {}\n' unknown "${unplaced}"
    'kind: Lo\nspec:\n  bootstrap:\n    - cilium: [1]\n' unknown "${unplaced}"
    'kind: Lo\nspec:\n  bootstrap:\n    - a: {}\n      b: {}\n    - cilium\n' fail ''
    'kind: Lo\nspec:\n  bootstrap:\n    - ./targets/x: {wait: maybe}\n' pass 'not in'
  )
  for (( i = 0; i < ${#rows[@]}; i += 3 )); do
    printf '%b' "${rows[i]}" | _spec d.dev
    audit::run_domain d.dev
    [[ "$(_status_of cilium-policy-enforcement)" == "${rows[i + 1]}" ]] \
      || { echo "row $((i / 3)): $(_status_of cilium-policy-enforcement): $(_detail_of cilium-policy-enforcement)"; return 1; }
    case "${rows[i + 2]}" in
      '') ;;
      'not in') [[ "$(_detail_of cilium-policy-enforcement)" == *"not in spec.bootstrap"* ]] || { echo "row $((i / 3))"; return 1; } ;;
      *) assert_equal "$(_detail_of cilium-policy-enforcement)" "$(printf "${rows[i + 2]}" "${spec_file}")" ;;
    esac
  done
  # A read of yq in the parse that fails (here the read of the name of a map
  # entry) leaves the entry without a folder: unknown, not "not in
  # spec.bootstrap".
  printf 'kind: Lo\nspec:\n  bootstrap:\n    - cilium: {values: {policyAuditMode: false}}\n' | _spec d.dev
  yq() {
    if [[ "$*" == *'keys | .[0]'* ]]; then
      return 1
    fi
    command yq "$@"
  }
  audit::run_domain d.dev
  unset -f yq
  assert_equal "$(_status_of cilium-policy-enforcement)" "unknown"
  assert_equal "$(_detail_of cilium-policy-enforcement)" "$(printf "${unplaced}" "${spec_file}")"
}

@test "cilium: a listed file of chart.yaml that is not there is unknown, never a pass" {
  _cilium_values kubeone <<'YAML'
policyAuditMode: false
YAML
  printf 'name: cilium\nvalueFiles:\n  - missing.yaml\n' > "${PATH_LOK8S}/addons/cilium/chart.yaml"
  _chart_cilium_spec
  audit::run_domain chart-cilium
  assert_equal "$(_status_of cilium-policy-enforcement)" "unknown"
  [[ "$(_detail_of cilium-policy-enforcement)" == "Could not parse/merge"* ]]
}

@test "cilium not in spec.bootstrap → not-applicable pass" {
  _spec no-cilium <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: [ metallb ]
YAML
  audit::run_domain no-cilium
  assert_equal "$(_status_of cilium-policy-enforcement)" "pass"
}

# The written forms of a cilium entry, shared with the Go twin
# (internal/audit/entryforms_test.go). Each case under
# tests/fixtures/bare-entry/cases has the cluster spec and the status of the
# check (audit). The addon dir goes to .lok8s/addons/cilium and to
# clusters/test.lok8s.dev/cilium (the dir of a `./cilium` path entry).
_entry_case() {
  local fx="${_PROJECT_ROOT}/tests/fixtures/bare-entry" d
  for d in "${PATH_LOK8S}/addons/cilium" "${PATH_CLUSTERS}/test.lok8s.dev/cilium"; do
    mkdir -p "${d}"
    cp "${fx}/addon/chart.yaml" "${fx}/addon/values.yaml" "${d}/"
  done
  cp "${fx}/cases/${1}/cluster.lok8s.yaml" "${PATH_CLUSTERS}/test.lok8s.dev/cluster.lok8s.yaml"
  audit::run_domain test.lok8s.dev
  assert_equal "$(_status_of cilium-policy-enforcement)" "$(cat "${fx}/cases/${1}/audit")"
}

@test "cilium entry: a bare name counts" { _entry_case bare; }
@test "cilium entry: a bare name with a trailing slash counts" { _entry_case trailing-slash; }
@test "cilium entry: a bare name with a trailing /. counts" { _entry_case trailing-dot; }
@test "cilium entry: a bare name with a trailing /./ counts" { _entry_case trailing-dot-slash; }
@test "cilium entry: a bare name with a trailing // counts" { _entry_case trailing-double-slash; }
@test "cilium entry: a/cilium/. counts, and its values are absent" { _entry_case nested-trailing-dot; }
@test "cilium entry: cilium/.. names addons and does not count" { _entry_case dot-dot; }
@test "cilium entry: . names addons and does not count" { _entry_case dot; }
@test "cilium entry: a path entry counts" { _entry_case path; }
@test "cilium entry: a path entry with a trailing slash counts" { _entry_case path-trailing-slash; }
@test "cilium entry: a path entry with a trailing /. does not count" { _entry_case path-trailing-dot; }
@test "cilium entry: a path entry with a trailing /./ does not count" { _entry_case path-trailing-dot-slash; }

# =============================================================================
# Encryption at rest
# =============================================================================

@test "kubeone with driver encryption enabled passes" {
  _kubeone_encryption true
  _spec enc-on <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: []
YAML
  audit::run_domain enc-on
  assert_equal "$(_status_of encryption-at-rest)" "pass"
}

@test "kubeone with encryption explicitly disabled is a fail" {
  _kubeone_encryption true   # driver default on …
  _spec enc-off <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  features: { encryptionProviders: { enable: false } }
  bootstrap: []
YAML
  audit::run_domain enc-off        # … but the spec override wins
  assert_equal "$(_status_of encryption-at-rest)" "fail"
  assert_equal "$(_sev_of encryption-at-rest)" "high"
}

@test "kind=lo dev cluster: encryption is not-applicable (pass)" {
  _spec dev <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata: { name: dev }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: [ cilium ]
YAML
  audit::run_domain dev
  assert_equal "$(_status_of encryption-at-rest)" "pass"
}

# SECURITY REGRESSION: an EncryptionConfiguration that encrypts NOTHING (empty
# resources, or identity as the write provider for `secrets`) must NOT be
# green-lit — the mere presence of `kind: EncryptionConfiguration` is not proof.
@test "an empty EncryptionConfiguration artifact (resources: []) is a fail, not a pass" {
  _spec art <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Capi
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: []
YAML
  cat > "${PATH_CLUSTERS}/art/artifacts.yaml" <<'YAML'
apiVersion: apiserver.config.k8s.io/v1
kind: EncryptionConfiguration
resources: []
YAML
  audit::run_domain art
  assert_equal "$(_status_of encryption-at-rest)" "fail"
  assert_equal "$(_sev_of encryption-at-rest)" "high"
}

@test "an identity-only EncryptionConfiguration for secrets is a fail (encrypts nothing)" {
  _spec artid <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: []
YAML
  cat > "${PATH_CLUSTERS}/artid/artifacts.yaml" <<'YAML'
apiVersion: apiserver.config.k8s.io/v1
kind: EncryptionConfiguration
resources:
  - resources: [secrets]
    providers:
      - identity: {}
YAML
  audit::run_domain artid
  assert_equal "$(_status_of encryption-at-rest)" "fail"
}

@test "identity listed as the WRITE (first) provider for secrets is a fail" {
  _spec artwrite <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: []
YAML
  cat > "${PATH_CLUSTERS}/artwrite/artifacts.yaml" <<'YAML'
apiVersion: apiserver.config.k8s.io/v1
kind: EncryptionConfiguration
resources:
  - resources: [secrets]
    providers:
      - identity: {}
      - secretbox: { keys: [{ name: k1, secret: c2VjcmV0 }] }
YAML
  audit::run_domain artwrite
  assert_equal "$(_status_of encryption-at-rest)" "fail"
}

@test "a rendered EncryptionConfiguration with a real provider for secrets passes" {
  _spec artok <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Capi
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: []
YAML
  cat > "${PATH_CLUSTERS}/artok/artifacts.yaml" <<'YAML'
apiVersion: apiserver.config.k8s.io/v1
kind: EncryptionConfiguration
resources:
  - resources: [secrets]
    providers:
      - secretbox:
          keys:
            - name: key1
              secret: c2VjcmV0
      - identity: {}
YAML
  audit::run_domain artok
  assert_equal "$(_status_of encryption-at-rest)" "pass"
}

# SECURITY REGRESSION: k8s EncryptionConfiguration precedence —
# the FIRST resources entry matching a resource wins. A `secrets → identity`
# group listed BEFORE a wildcard aescbc group writes Secrets PLAINTEXT; the
# later covering group must never rescue the verdict (the old scan passed if
# ANY covering group had a real write provider).
@test "identity-first covering group is a fail — a later wildcard aescbc group must not rescue it" {
  _spec artprec <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: []
YAML
  cat > "${PATH_CLUSTERS}/artprec/artifacts.yaml" <<'YAML'
apiVersion: apiserver.config.k8s.io/v1
kind: EncryptionConfiguration
resources:
  - resources: [secrets]
    providers:
      - identity: {}
  - resources: ["*.*"]
    providers:
      - aescbc: { keys: [{ name: k1, secret: c2VjcmV0 }] }
YAML
  audit::run_domain artprec
  assert_equal "$(_status_of encryption-at-rest)" "fail"
  assert_equal "$(_sev_of encryption-at-rest)" "high"
}

@test "aescbc secrets group first + identity wildcard later passes (first covering group wins)" {
  _spec artprec2 <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: []
YAML
  cat > "${PATH_CLUSTERS}/artprec2/artifacts.yaml" <<'YAML'
apiVersion: apiserver.config.k8s.io/v1
kind: EncryptionConfiguration
resources:
  - resources: [secrets]
    providers:
      - aescbc: { keys: [{ name: k1, secret: c2VjcmV0 }] }
  - resources: ["*.*"]
    providers:
      - identity: {}
YAML
  audit::run_domain artprec2
  assert_equal "$(_status_of encryption-at-rest)" "pass"
}

# audit::check_encryption: kind=lo is documented n/a for
# encryption-at-rest — the short-circuit must beat EVERY other path. An
# explicit enable: false plus a rendered identity-only EncryptionConfiguration
# used to reach the disabled branch and emit a WARN on a dev cluster.
@test "kind=lo with encryption disabled AND an identity-only artifact is still n/a (pass), never warn" {
  _spec lona <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata: { name: dev }
spec:
  kubernetes: { version: "v1.35.5" }
  features: { encryptionProviders: { enable: false } }
  bootstrap: [ cilium ]
YAML
  cat > "${PATH_CLUSTERS}/lona/artifacts.yaml" <<'YAML'
apiVersion: apiserver.config.k8s.io/v1
kind: EncryptionConfiguration
resources:
  - resources: [secrets]
    providers:
      - identity: {}
YAML
  audit::run_domain lona
  assert_equal "$(_status_of encryption-at-rest)" "pass"
}

# =============================================================================
# Publicly-exposed endpoints
# =============================================================================

@test "a NodePort service is a fail" {
  _spec np <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: []
YAML
  _target np net/svc.yaml <<'YAML'
apiVersion: v1
kind: Service
metadata: { name: np }
spec:
  type: NodePort
YAML
  audit::run_domain np
  assert_equal "$(_status_of exposed-endpoints)" "fail"
}

@test "a LoadBalancer behind a default-Deny SecurityPolicy passes" {
  _spec lb <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: []
YAML
  _target lb net/gw.yaml <<'YAML'
apiVersion: v1
kind: Service
metadata: { name: envoy }
spec:
  type: LoadBalancer
---
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: SecurityPolicy
metadata: { name: ip-allowlist }
spec:
  authorization:
    defaultAction: Deny
YAML
  audit::run_domain lb
  assert_equal "$(_status_of exposed-endpoints)" "pass"
}

@test "HTTPRoutes with no allowlist carve-out are a warn" {
  _spec routes <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: []
YAML
  _target routes net/route.yaml <<'YAML'
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: { name: app }
YAML
  audit::run_domain routes
  assert_equal "$(_status_of exposed-endpoints)" "warn"
}

# PORTABLE-BOUNDARY REGRESSION: the exposure patterns
# use a POSIX word-boundary `([^[:alnum:]_]|$)` instead of the GNU-only `\b`.
# These two tests lock BOTH edges of that boundary so a future regex regression
# is caught: it must still MATCH the real value even with trailing content, and
# must NOT over-match a word that merely starts with the value.
@test "exposed-endpoints still fires for NodePort with a trailing comment (boundary matches)" {
  _spec npc <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: []
YAML
  _target npc net/svc.yaml <<'YAML'
apiVersion: v1
kind: Service
metadata: { name: np }
spec:
  type: NodePort  # exposed on every node's IP
YAML
  audit::run_domain npc
  assert_equal "$(_status_of exposed-endpoints)" "fail"
}

@test "exposed-endpoints does NOT treat a NodePort-prefixed word as NodePort (boundary rejects)" {
  _spec npn <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: []
YAML
  # 'NodePortless' is not a Service type; dropping the word-boundary would make
  # the NodePort pattern match it (a false FAIL), so this asserts a clean pass.
  _target npn net/cm.yaml <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata: { name: cm }
data:
  type: NodePortless
YAML
  audit::run_domain npn
  assert_equal "$(_status_of exposed-endpoints)" "pass"
}

# SECURITYPOLICY MERGE REGRESSION (PR #140): the
# carve-out used to be one `grep 'defaultAction: Deny'` over every rendered
# file. That boolean could not see WHICH object carried the deny, nor that a
# route-level policy without `mergeType` REPLACES it wholesale for the routes
# it selects — so the exact footgun the sso-gate fix is about scored a clean
# pass. The tests below lock both halves — object scoping, and the override —
# plus that the override does not swallow a NodePort found with
# it.
@test "a route-level SecurityPolicy without mergeType cancels the gateway's deny" {
  _spec ovr <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: []
YAML
  _target ovr net/gw.yaml <<'YAML'
apiVersion: v1
kind: Service
metadata: { name: envoy }
spec:
  type: LoadBalancer
---
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: SecurityPolicy
metadata: { name: ip-allowlist }
spec:
  targetRefs:
    - group: gateway.networking.k8s.io
      kind: Gateway
      name: gw
  authorization:
    defaultAction: Deny
---
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: SecurityPolicy
metadata: { name: sso-gate }
spec:
  targetSelectors:
    - group: gateway.networking.k8s.io
      kind: HTTPRoute
      matchLabels: { "sso.lok8s.dev/protect": "true" }
  oidc: { clientID: x }
YAML
  audit::run_domain ovr
  assert_equal "$(_status_of exposed-endpoints)" "fail"
  assert_equal "$(_sev_of exposed-endpoints)" "high"
}

# MASKED-FINDING REGRESSION (PR #140): the override
# branch above used to `return 0` before the NodePort branch could run, so a
# cluster with BOTH holes was told about one of them. The operator fixed the
# mergeType, re-ran the audit, and only then met the node port. Two independent
# holes must be reported together — and in ONE finding, because the id is the
# report's key.
@test "an override and a NodePort found together are BOTH reported" {
  _spec both <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: []
YAML
  _target both net/gw.yaml <<'YAML'
apiVersion: v1
kind: Service
metadata: { name: envoy }
spec:
  type: LoadBalancer
---
apiVersion: v1
kind: Service
metadata: { name: legacy-admin }
spec:
  type: NodePort
---
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: SecurityPolicy
metadata: { name: ip-allowlist }
spec:
  targetRefs:
    - group: gateway.networking.k8s.io
      kind: Gateway
      name: gw
  authorization:
    defaultAction: Deny
---
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: SecurityPolicy
metadata: { name: sso-gate }
spec:
  targetSelectors:
    - group: gateway.networking.k8s.io
      kind: HTTPRoute
      matchLabels: { "sso.lok8s.dev/protect": "true" }
  oidc: { clientID: x }
YAML
  audit::run_domain both
  assert_equal "$(_status_of exposed-endpoints)" "fail"
  # The override is the graver of the two, so it sets the severity.
  assert_equal "$(_sev_of exposed-endpoints)" "high"
  # One finding per check id — merging the two must not fork into two rows.
  assert_equal "$(_count_of exposed-endpoints)" "1"

  local detail
  detail="$(_detail_of exposed-endpoints)"
  [[ "${detail}" == *"mergeType"* ]] \
    || fail "the override is missing from the finding: ${detail}"
  [[ "${detail}" == *"NodePort"* ]] \
    || fail "the NodePort is masked by the override — both holes are real and they are fixed by different edits: ${detail}"
}

@test "the same route-level SecurityPolicy WITH mergeType keeps the carve-out" {
  _spec mrg <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: []
YAML
  _target mrg net/gw.yaml <<'YAML'
apiVersion: v1
kind: Service
metadata: { name: envoy }
spec:
  type: LoadBalancer
---
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: SecurityPolicy
metadata: { name: ip-allowlist }
spec:
  targetRefs:
    - group: gateway.networking.k8s.io
      kind: Gateway
      name: gw
  authorization:
    defaultAction: Deny
---
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: SecurityPolicy
metadata: { name: sso-gate }
spec:
  mergeType: StrategicMerge
  targetSelectors:
    - group: gateway.networking.k8s.io
      kind: HTTPRoute
      matchLabels: { "sso.lok8s.dev/protect": "true" }
  oidc: { clientID: x }
YAML
  audit::run_domain mrg
  assert_equal "$(_status_of exposed-endpoints)" "pass"
}

@test "a non-SecurityPolicy object quoting defaultAction: Deny is not a carve-out" {
  _spec deco <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: []
YAML
  # The old text-only detector matched this ConfigMap and scored the HTTPRoute
  # below as allowlisted. Only a real SecurityPolicy may count.
  _target deco net/route.yaml <<'YAML'
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: { name: app }
---
apiVersion: v1
kind: ConfigMap
metadata: { name: docs }
data:
  snippet: |
    authorization:
      defaultAction: Deny
YAML
  audit::run_domain deco
  assert_equal "$(_status_of exposed-endpoints)" "warn"
}

@test "an unmerged route-level policy with no gateway-wide deny is not flagged" {
  _spec solo <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: []
YAML
  # Nothing to override: no gateway-wide deny exists, so the missing mergeType
  # costs nothing and must not manufacture a finding.
  _target solo net/route.yaml <<'YAML'
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: { name: app }
---
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: SecurityPolicy
metadata: { name: sso-gate }
spec:
  targetSelectors:
    - group: gateway.networking.k8s.io
      kind: HTTPRoute
  oidc: { clientID: x }
YAML
  audit::run_domain solo
  assert_equal "$(_status_of exposed-endpoints)" "warn"
}

# The mergeType test above only proved a GOOD value passes. The check
# read presence, and the CRD has no enum for this field — its only validation
# is the CEL rule `self != 'Replace'` — so every value below is admitted by the
# apiserver, merges NOTHING, and used to score a clean pass. One case per shape
# of the mistake: empty, plausible-but-wrong, wrong case.
@test "a route-level SecurityPolicy with a non-merging mergeType still cancels the deny" {
  local bad
  for bad in '""' 'Merge' 'strategicmerge' 'Replace'; do
    _spec "badmt" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: []
YAML
    _target "badmt" net/gw.yaml <<YAML
apiVersion: v1
kind: Service
metadata: { name: envoy }
spec:
  type: LoadBalancer
---
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: SecurityPolicy
metadata: { name: ip-allowlist }
spec:
  targetRefs:
    - group: gateway.networking.k8s.io
      kind: Gateway
      name: gw
  authorization:
    defaultAction: Deny
---
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: SecurityPolicy
metadata: { name: sso-gate }
spec:
  mergeType: ${bad}
  targetSelectors:
    - group: gateway.networking.k8s.io
      kind: HTTPRoute
  oidc: { clientID: x }
YAML
    audit::run_domain "badmt"
    assert_equal "mergeType=${bad} → $(_status_of exposed-endpoints)" "mergeType=${bad} → fail"
    assert_equal "mergeType=${bad} → $(_sev_of exposed-endpoints)" "mergeType=${bad} → high"
  done
}

@test "JSONMerge is the other real merge value and keeps the carve-out" {
  _spec jm <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: []
YAML
  _target jm net/gw.yaml <<'YAML'
apiVersion: v1
kind: Service
metadata: { name: envoy }
spec:
  type: LoadBalancer
---
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: SecurityPolicy
metadata: { name: ip-allowlist }
spec:
  targetRefs:
    - group: gateway.networking.k8s.io
      kind: Gateway
      name: gw
  authorization:
    defaultAction: Deny
---
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: SecurityPolicy
metadata: { name: sso-gate }
spec:
  mergeType: JSONMerge
  targetSelectors:
    - group: gateway.networking.k8s.io
      kind: HTTPRoute
  oidc: { clientID: x }
YAML
  audit::run_domain jm
  assert_equal "$(_status_of exposed-endpoints)" "pass"
}

# A false positive: the route policy replaces the gateway's deny with a
# deny of its own. Nothing became reachable that was not reachable before, and
# a security gate that fires on a safe configuration teaches people to ignore
# it. Must not be counted.
@test "a route-level policy that re-denies by itself is not an override finding" {
  _spec redeny <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: []
YAML
  _target redeny net/gw.yaml <<'YAML'
apiVersion: v1
kind: Service
metadata: { name: envoy }
spec:
  type: LoadBalancer
---
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: SecurityPolicy
metadata: { name: ip-allowlist }
spec:
  targetRefs:
    - group: gateway.networking.k8s.io
      kind: Gateway
      name: gw
  authorization:
    defaultAction: Deny
---
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: SecurityPolicy
metadata: { name: route-guard }
spec:
  targetSelectors:
    - group: gateway.networking.k8s.io
      kind: HTTPRoute
  authorization:
    defaultAction: Deny
    rules:
      - action: Allow
        principal: { clientCIDRs: ["10.0.0.0/8"] }
YAML
  audit::run_domain redeny
  assert_equal "$(_status_of exposed-endpoints)" "pass"
}

# The exemption directly above, taken at its word, WAS the next fail-open: it
# honoured the DECLARED `defaultAction` and never read the rules underneath.
# `Deny` plus `Allow 0.0.0.0/0` is a deny-by-default that admits the entire
# internet, and with no mergeType it replaces the gateway's real allowlist with
# exactly that — while the audit printed "external exposure is IP-allowlisted".
# The manifests still read locked down; the cluster is open. Same class as the
# grep this scan replaced, one field deeper.
@test "a route-level Deny that allows every client still cancels the carve-out" {
  _spec dinamo <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: []
YAML
  _target dinamo net/gw.yaml <<'YAML'
apiVersion: v1
kind: Service
metadata: { name: envoy }
spec:
  type: LoadBalancer
---
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: SecurityPolicy
metadata: { name: ip-allowlist }
spec:
  targetRefs:
    - group: gateway.networking.k8s.io
      kind: Gateway
      name: gw
  authorization:
    defaultAction: Deny
    rules:
      - action: Allow
        principal: { clientCIDRs: ["203.0.113.0/24"] }
---
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: SecurityPolicy
metadata: { name: deny-in-name-only }
spec:
  targetSelectors:
    - group: gateway.networking.k8s.io
      kind: HTTPRoute
  authorization:
    defaultAction: Deny
    rules:
      - action: Allow
        principal: { clientCIDRs: ["0.0.0.0/0"] }
YAML
  audit::run_domain dinamo
  # Before this fix the scan scored `deny=1 open=0` and the check fell through
  # to the LoadBalancer+carve-out branch: status pass, severity low, detail
  # "external exposure is IP-allowlisted".
  assert_equal "$(_status_of exposed-endpoints)" "fail"
  assert_equal "$(_sev_of exposed-endpoints)" "high"
}

# A zero prefix length ignores the address, so `10.0.0.0/0` is every IPv4
# address wearing an RFC1918 costume. It is both the likeliest typo and the
# likeliest deliberate dodge, and matching the literal strings `0.0.0.0/0` and
# `::/0` would miss it.
@test "an allow-all is read from the /0 prefix, not from the address in front of it" {
  local cidr
  for cidr in '0.0.0.0/0' '::/0' '10.0.0.0/0'; do
    _spec zeropfx <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: []
YAML
    _target zeropfx net/gw.yaml <<YAML
apiVersion: v1
kind: Service
metadata: { name: envoy }
spec:
  type: LoadBalancer
---
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: SecurityPolicy
metadata: { name: ip-allowlist }
spec:
  targetRefs:
    - group: gateway.networking.k8s.io
      kind: Gateway
      name: gw
  authorization:
    defaultAction: Deny
---
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: SecurityPolicy
metadata: { name: deny-in-name-only }
spec:
  targetSelectors:
    - group: gateway.networking.k8s.io
      kind: HTTPRoute
  authorization:
    defaultAction: Deny
    rules:
      - action: Allow
        principal: { clientCIDRs: ["${cidr}"] }
YAML
    audit::run_domain zeropfx
    assert_equal "${cidr} → $(_status_of exposed-endpoints)" "${cidr} → fail"
  done
}

# The other half of the same fix, and the half that decides whether anyone
# leaves the check switched on. A principal ANDs its fields, so
# `clientCIDRs: ["0.0.0.0/0"]` next to a `jwt` principal means "any IP, but
# only with this token" — a real guard. So does an `operation` that scopes the
# rule to some methods. Reading either as an allow-all would fire on a correct
# gateway, and a security gate that cries wolf gets muted.
@test "an Allow rule narrowed by JWT or by operation is not an allow-all" {
  local label spec_snippet
  for label in jwt operation; do
    case "${label}" in
      jwt)       spec_snippet='        principal:
          clientCIDRs: ["0.0.0.0/0"]
          jwt: { scopes: ["admin"] }' ;;
      operation) spec_snippet='        operation: { methods: ["GET"] }
        principal: { clientCIDRs: ["0.0.0.0/0"] }' ;;
    esac
    _spec narrowed <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: []
YAML
    _target narrowed net/gw.yaml <<YAML
apiVersion: v1
kind: Service
metadata: { name: envoy }
spec:
  type: LoadBalancer
---
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: SecurityPolicy
metadata: { name: ip-allowlist }
spec:
  targetRefs:
    - group: gateway.networking.k8s.io
      kind: Gateway
      name: gw
  authorization:
    defaultAction: Deny
---
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: SecurityPolicy
metadata: { name: route-guard }
spec:
  targetSelectors:
    - group: gateway.networking.k8s.io
      kind: HTTPRoute
  authorization:
    defaultAction: Deny
    rules:
      - action: Allow
${spec_snippet}
YAML
    audit::run_domain narrowed
    assert_equal "${label} → $(_status_of exposed-endpoints)" "${label} → pass"
  done
}

# One reading of "denies", used for both counts. A gateway-wide Deny that
# admits every client is not a carve-out either, and scoring it as one is the
# same false "external exposure is IP-allowlisted" the route-level case
# produced — there is no allowlist to be behind.
@test "a gateway-wide Deny that allows every client is not a carve-out" {
  _spec gwopen <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: []
YAML
  _target gwopen net/gw.yaml <<'YAML'
apiVersion: v1
kind: Service
metadata: { name: envoy }
spec:
  type: LoadBalancer
---
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: SecurityPolicy
metadata: { name: ip-allowlist }
spec:
  targetRefs:
    - group: gateway.networking.k8s.io
      kind: Gateway
      name: gw
  authorization:
    defaultAction: Deny
    rules:
      - action: Allow
        principal: { clientCIDRs: ["0.0.0.0/0"] }
YAML
  audit::run_domain gwopen
  # No real carve-out exists, so the LoadBalancer is simply unguarded: the
  # honest verdict is the no-allowlist warn, never the allowlisted pass.
  assert_equal "$(_status_of exposed-endpoints)" "warn"
  local detail
  detail="$(_detail_of exposed-endpoints)"
  [[ "${detail}" != *"IP-allowlisted"* ]] \
    || fail "the audit still calls an allow-all Deny an IP allowlist: ${detail}"
}

# =============================================================================
# Kubernetes version support (EOL)
# =============================================================================

@test "a supported k8s minor passes" {
  _spec ver-ok <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: []
YAML
  audit::run_domain ver-ok
  assert_equal "$(_status_of k8s-version-support)" "pass"
}

@test "an EOL k8s minor on a prod-intent cluster is a fail" {
  _spec ver-eol <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.31.4" }
  bootstrap: []
YAML
  audit::run_domain ver-eol
  assert_equal "$(_status_of k8s-version-support)" "fail"
}

@test "an EOL k8s minor on a kind/dev cluster is only a warn" {
  _spec ver-dev <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata: { name: dev }
spec:
  kubernetes: { version: "v1.31.4" }
  bootstrap: [ cilium ]
YAML
  audit::run_domain ver-dev
  assert_equal "$(_status_of k8s-version-support)" "warn"
}

# audit::_prod_intent: prod-intent semantics — the doc says
# "everything except kind=lo is prod-intent"; the code treated an EMPTY kind as
# dev. Now they agree, fail-closed: only kind=lo is dev; empty/unknown kinds
# are scored like production.
@test "_prod_intent: kind=lo is dev; kubeone and EMPTY/unknown kinds are prod-intent" {
  run audit::_prod_intent lo
  assert_failure
  run audit::_prod_intent kubeone
  assert_success
  run audit::_prod_intent ""
  assert_success
  run audit::_prod_intent somefuturekind
  assert_success
}

@test "a spec with NO kind is scored prod-intent (fail-closed): EOL k8s is a fail, not a warn" {
  _spec nokind <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
metadata: { name: c }
spec:
  kubernetes: { version: "v1.31.4" }
  bootstrap: []
YAML
  audit::run_domain nokind
  assert_equal "$(_status_of k8s-version-support)" "fail"
}

@test "the support table is dated: 1.34 passes the day before its EOL and fails on the date" {
  _spec ver-flip <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.34.8" }
  bootstrap: []
YAML
  _AUDIT_TODAY=2026-10-26
  audit::run_domain ver-flip
  assert_equal "$(_status_of k8s-version-support)" "pass"
  _AUDIT_TODAY=2026-10-27
  audit::run_domain ver-flip
  assert_equal "$(_status_of k8s-version-support)" "fail"
}

@test "audit::_k8s_supported lists the minors still supported, oldest first" {
  run audit::_k8s_supported 2026-10-06
  assert_output "1.34 1.35 1.36 1.37"
  run audit::_k8s_supported 2026-10-27
  assert_output "1.35 1.36 1.37"
  run audit::_k8s_supported 2028-01-01
  assert_output ""
}

@test "a support table that is all past EOL warns that it is out of date" {
  _spec ver-stale <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.36.1" }
  bootstrap: []
YAML
  _AUDIT_TODAY=2028-01-01
  audit::run_domain ver-stale
  assert_equal "$(_status_of k8s-version-support)" "warn"
}

@test "a malformed _AUDIT_TODAY falls back to today" {
  _AUDIT_TODAY=not-a-date
  run audit::_k8s_today
  assert_output "$(date -u +%Y-%m-%d)"
}

@test "a newer-than-known k8s minor warns (stale support list)" {
  _spec ver-new <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata: { name: n }
spec:
  kubernetes: { version: "v1.99.0" }
  bootstrap: [ cilium ]
YAML
  audit::run_domain ver-new
  assert_equal "$(_status_of k8s-version-support)" "warn"
}

# A Lo cluster without spec.kubernetes.version uses the default node image of
# kind (spec::kind_node_version reads it as unset). The audit reports that as a
# neutral pass, not as a version it could not parse. Go twin:
# TestCheckK8sVersionLoWithoutVersion in internal/audit.
@test "a Lo cluster without spec.kubernetes.version is a neutral pass" {
  local line
  for line in "" "  kubernetes: {}" "  kubernetes: { version: ~ }" '  kubernetes: { version: "" }' '  kubernetes: { version: "null" }'; do
    printf 'apiVersion: cluster.lok8s.dev/v1beta1\nkind: Lo\nmetadata: { name: dev }\nspec:\n  bootstrap: [ cilium ]\n%s\n' "${line}" | _spec ver-unset
    audit::run_domain ver-unset
    assert_equal "$(_status_of k8s-version-support)" "pass"
    assert_equal "$(_sev_of k8s-version-support)" "low"
    assert_equal "$(_detail_of k8s-version-support)" \
      "spec.kubernetes.version is not set. The Lo cluster uses the default node image of the installed kind release."
  done
}

@test "a missing spec.kubernetes.version is still unknown on a non-Lo cluster" {
  _spec ver-unset-ko <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  bootstrap: []
YAML
  audit::run_domain ver-unset-ko
  assert_equal "$(_status_of k8s-version-support)" "unknown"
  assert_equal "$(_detail_of k8s-version-support)" "Could not parse spec.kubernetes.version ('<empty>')."
}

@test "a Lo spec that the version reader refuses is not read as an unset version" {
  local line
  for line in "  kubernetes: []" "  kubernetes: v1.31.4"; do
    printf 'apiVersion: cluster.lok8s.dev/v1beta1\nkind: Lo\nmetadata: { name: dev }\nspec:\n  bootstrap: [ cilium ]\n%s\n' "${line}" | _spec ver-list
    audit::run_domain ver-list
    assert_equal "$(_status_of k8s-version-support)" "unknown"
  done
}

# The decision is the reader's own (spec::kind_node_version), not a plain yq
# path: a plain path skips a merge key of a scalar (null: "not set") and
# keeps the trailing newline of a block scalar ("null\n": a version).
@test "a Lo spec reads as unset exactly where the version reader says so" {
  _spec ver-badmerge <<'YAML'
s: &s v1.31.4
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata: { name: dev }
spec:
  kubernetes: { <<: *s }
  bootstrap: [ cilium ]
YAML
  audit::run_domain ver-badmerge
  assert_equal "$(_status_of k8s-version-support)" "unknown"
  _spec ver-blocknull <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata: { name: dev }
spec:
  kubernetes:
    version: |
      null
  bootstrap: [ cilium ]
YAML
  audit::run_domain ver-blocknull
  assert_equal "$(_status_of k8s-version-support)" "pass"
  assert_equal "$(_detail_of k8s-version-support)" \
    "spec.kubernetes.version is not set. The Lo cluster uses the default node image of the installed kind release."
}

# The audit takes the version from the reader (spec::kubernetes_version): a
# merged version and the last duplicate key get their support verdict, and a
# spec that the reader refuses names the reader's problem. Go twin:
# TestCheckK8sVersionLoWithoutVersion.
@test "a version behind a merge key gets its support verdict" {
  _spec ver-merge <<'YAML'
pinned: &pinned { version: "v1.35.5" }
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata: { name: dev }
spec:
  kubernetes: { <<: *pinned }
  bootstrap: [ cilium ]
YAML
  audit::run_domain ver-merge
  assert_equal "$(_status_of k8s-version-support)" "pass"
  assert_equal "$(_detail_of k8s-version-support)" \
    "Kubernetes 1.35 is within the supported window (1.34, 1.35, 1.36, 1.37)."
  _spec ver-merge-ko <<'YAML'
pinned: &pinned { version: "v1.33.2" }
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { <<: *pinned }
  bootstrap: []
YAML
  audit::run_domain ver-merge-ko
  assert_equal "$(_status_of k8s-version-support)" "fail"
}

@test "the last duplicate version key gets the support verdict" {
  printf 'apiVersion: cluster.lok8s.dev/v1beta1\nkind: KubeOne\nmetadata: { name: c }\nspec:\n  kubernetes:\n    version: v1.33.2\n    version: v1.35.5\n  bootstrap: []\n' \
    | _spec ver-dup
  audit::run_domain ver-dup
  assert_equal "$(_status_of k8s-version-support)" "pass"
}

@test "a spec that the version reader refuses names the reader's problem" {
  printf 'apiVersion: cluster.lok8s.dev/v1beta1\nkind: Lo\nmetadata: { name: dev }\nspec:\n  kubernetes: []\n  bootstrap: [ cilium ]\n' \
    | _spec ver-refused
  audit::run_domain ver-refused
  assert_equal "$(_status_of k8s-version-support)" "unknown"
  assert_equal "$(_detail_of k8s-version-support)" \
    "spec.kubernetes.version cannot be read: spec.kubernetes is a list, not a map. Write spec.kubernetes as a YAML map."
}

# =============================================================================
# Plaintext endpoints
# =============================================================================

@test "a non-HTTPS OIDC issuer is a fail" {
  _spec oidc-bad <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  oidc: { issuer: "http://insecure.example", clientID: "1" }
  bootstrap: []
YAML
  audit::run_domain oidc-bad
  assert_equal "$(_status_of plaintext-endpoints)" "fail"
}

@test "an HTTPS OIDC issuer passes" {
  _spec oidc-ok <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  oidc: { issuer: "https://id.example.cloud", clientID: "1" }
  bootstrap: []
YAML
  audit::run_domain oidc-ok
  assert_equal "$(_status_of plaintext-endpoints)" "pass"
}

# =============================================================================
# Privileged / host-level workloads
# =============================================================================

@test "a privileged target workload is a warn" {
  _spec priv <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: []
YAML
  _target priv app/pod.yaml <<'YAML'
apiVersion: v1
kind: Pod
metadata: { name: p }
spec:
  containers:
    - name: c
      image: busybox
      securityContext:
        privileged: true
YAML
  audit::run_domain priv
  assert_equal "$(_status_of privileged-workloads)" "warn"
}

@test "privileged check fires for hostNetwork/hostPath too (portable boundary)" {
  _spec hn <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: []
YAML
  _target hn app/pod.yaml <<'YAML'
apiVersion: v1
kind: Pod
metadata: { name: p }
spec:
  hostNetwork: true  # shares the node netns
  volumes:
    - name: h
      hostPath: { path: /var/run }
YAML
  audit::run_domain hn
  assert_equal "$(_status_of privileged-workloads)" "warn"
}

# =============================================================================
# Scoring, exit code, and the --json schema
# =============================================================================

@test "run_domain populates exactly the six checks + emits a fail count" {
  _cilium_values kubeone <<'YAML'
policyAuditMode: true
YAML
  _spec sixchecks <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: [ cilium ]
YAML
  audit::run_domain sixchecks
  assert_equal "${#_AUDIT_FINDINGS[@]}" "6"
  # cilium audit-mode → at least one fail
  [ "$(audit::_count_status fail)" -ge 1 ]
}

@test "main::audit exits non-zero when a fail-level finding exists" {
  _cilium_values kubeone <<'YAML'
policyAuditMode: true
YAML
  _spec failing <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: [ cilium ]
YAML
  _run() { domain="failing" main::audit; }
  run _run
  assert_failure
  assert_output --partial "cilium-policy-enforcement"
}

@test "main::audit exits zero for a clean cluster" {
  _cilium_values kubeone <<'YAML'
policyAuditMode: false
policyEnforcementMode: default
YAML
  _kubeone_encryption true
  _spec clean <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  oidc: { issuer: "https://id.example.cloud", clientID: "1" }
  bootstrap: [ cilium ]
YAML
  _run() { domain="clean" main::audit; }
  run _run
  assert_success
}

@test "--json emits the stable schema (jq-validated)" {
  _cilium_values kubeone <<'YAML'
policyAuditMode: true
YAML
  _spec jsondom <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: [ cilium ]
YAML
  _json() { audit::run_domain jsondom; audit::render_json jsondom; }
  run _json
  assert_success
  # top-level shape
  echo "${output}" | jq -e 'has("domain") and has("score") and has("grade") and has("summary") and has("checks")'
  echo "${output}" | jq -e '.summary | has("pass") and has("warn") and has("fail") and has("unknown")'
  # every check carries the full contract
  echo "${output}" | jq -e '.checks | length == 6'
  echo "${output}" | jq -e '[.checks[] | has("id") and has("title") and has("severity") and has("status") and has("detail") and has("remediation")] | all'
  # severity/status enums
  echo "${output}" | jq -e '[.checks[].severity] | all(. as $s | ["critical","high","medium","low"] | index($s) != null)'
  echo "${output}" | jq -e '[.checks[].status] | all(. as $s | ["pass","warn","fail","unknown"] | index($s) != null)'
  # the headline finding is present and failing
  echo "${output}" | jq -e '.checks[] | select(.id=="cilium-policy-enforcement") | .status=="fail" and .severity=="high"'
}

@test "score drops below 100 when findings fail" {
  _cilium_values kubeone <<'YAML'
policyAuditMode: true
YAML
  _spec scored <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata: { name: c }
spec:
  kubernetes: { version: "v1.35.5" }
  bootstrap: [ cilium ]
YAML
  _json() { audit::run_domain scored; audit::render_json scored; }
  run _json
  local score
  score=$(echo "${output}" | jq -r '.score')
  [ "${score}" -lt 100 ]
  [ "${score}" -ge 0 ]
}

@test "a deploy-only / missing cluster spec yields a fail-soft unknown" {
  mkdir -p "${PATH_CLUSTERS}/deployonly"
  cat > "${PATH_CLUSTERS}/deployonly/deploy.lok8s.yaml" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Deploy
metadata: { name: d }
YAML
  audit::run_domain deployonly
  assert_equal "$(_status_of cluster-spec)" "unknown"
}

@test "a spec file with a second document yields one unknown and no other check" {
  # The two implementations would read two different specs, so no check reads
  # the file. Go twin: TestRunDomainSecondDocument.
  local spec="${PATH_CLUSTERS}/two/cluster.lok8s.yaml"
  mkdir -p "${spec%/*}"
  printf 'kind: Lo\nspec:\n  kubernetes:\n    version: v1.20.0\n---\nkind: KubeOne\n' > "${spec}"
  audit::run_domain two
  assert_equal "${#_AUDIT_FINDINGS[@]}" 1
  assert_equal "$(_status_of cluster-spec)" "unknown"
  assert_equal "$(_sev_of cluster-spec)" "high"
  assert_equal "$(_detail_of cluster-spec)" "${spec} holds more than one YAML document. Remove lines 5 to 6 (the '---' at line 5 and everything after it)."
}

@test "a spec file with a later document that does not parse yields one unknown and no other check" {
  # The layout check reads lines, not YAML, so it runs before a check parses
  # the spec: the cilium check does not read the cilium entry of the first
  # document, and no cilium finding is made. Go twin:
  # TestRunDomainLaterDocumentThatDoesNotParse.
  local spec="${PATH_CLUSTERS}/bad/cluster.lok8s.yaml" id t s st d r
  mkdir -p "${spec%/*}"
  printf 'kind: Lo\nspec:\n  bootstrap:\n    - ./targets/cilium: {}\n---\na: [\n' > "${spec}"
  audit::run_domain bad
  assert_equal "${#_AUDIT_FINDINGS[@]}" 1
  assert_equal "$(_status_of cluster-spec)" "unknown"
  assert_equal "$(_sev_of cluster-spec)" "high"
  assert_equal "$(_detail_of cluster-spec)" "${spec} holds more than one YAML document. Remove lines 5 to 6 (the '---' at line 5 and everything after it)."
  IFS=$'\t' read -r id t s st d r <<< "${_AUDIT_FINDINGS[0]}"
  assert_equal "${r}" "Keep one YAML document in the spec file, then audit again."
}

@test "a high/critical unknown caps the grade — couldn't-check is not a perfect score" {
  # A deploy-only domain yields a single HIGH 'unknown' (cluster-spec); it must
  # NOT read as a perfect A/100 for score-keyed tooling.
  mkdir -p "${PATH_CLUSTERS}/blind"
  cat > "${PATH_CLUSTERS}/blind/deploy.lok8s.yaml" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Deploy
metadata: { name: d }
YAML
  _json() { audit::run_domain blind; audit::render_json blind; }
  run _json
  assert_success
  local grade score
  grade=$(echo "${output}" | jq -r '.grade')
  score=$(echo "${output}" | jq -r '.score')
  [ "${grade}" != "A" ]
  [ "${grade}" != "B" ]
  [ "${score}" -le 70 ]
}
