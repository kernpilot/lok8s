#!/usr/bin/env bats
# kubeone_apiserver_flags_test.bats — spec.controlPlane.apiServer.flags →
# controlPlaneComponents.apiServer.flags in the frozen bash twin
# (kubeone::_inject_apiserver_flags, run through kubeone::generate_config).
# The Go twin is pinned by internal/driver/kubeone/apiserverflags_test.go
# (TestAPIServerFlagsMatchBash runs this reader on the Go cases);
# hack/parity-orchestrate.sh diffs the two. Uses the real yq / envsubst
# provided by `argsh test`.

setup() {
  load "../test_helper"
  setup_tmpdir

  export PATH_CLUSTERS="${BATS_TEST_TMPDIR}/clusters"
  export PATH_LOK8S="${_PROJECT_ROOT}/.lok8s"

  import() { :; }
  export -f import

  if ! command -v yq &>/dev/null; then skip "yq not available"; fi
  if ! command -v envsubst &>/dev/null; then skip "envsubst not available"; fi

  provider::detect() { echo "hetzner"; }
  export -f provider::detect
  source "${_PROJECT_ROOT}/.lok8s/utils/template.sh"
  source "${_PROJECT_ROOT}/.lok8s/utils/oidc.sh"
  source "${_PROJECT_ROOT}/.lok8s/drivers/kubeone/config"

  CY="${PATH_CLUSTERS}/ko.cloud/cluster.lok8s.yaml"
  OUT="${PATH_CLUSTERS}/ko.cloud/.kubeone"
  M="${OUT}/kubeone.yaml"
  mkdir -p "${PATH_CLUSTERS}/ko.cloud"
}

teardown() {
  teardown_tmpdir
}

# _spec [extra-spec-lines] — the cluster spec; extra lines are appended under
# spec: (two-space indent, as written by the caller).
_spec() {
  cat >"${CY}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata:
  name: ko-test
spec:
  kubernetes:
    version: "v1.35.5"
  provider:
    name: hetzner
YAML
  if [[ -n "${1:-}" ]]; then printf '%s\n' "${1}" >>"${CY}"; fi
}

# _flags <flag-lines> — a spec.controlPlane block with the given lines
# (eight-space indent, under flags).
_flags() {
  printf '  controlPlane:\n    apiServer:\n      flags:\n%s' "${1}"
}

@test "generate_config merges the flags into controlPlaneComponents.apiServer.flags as strings" {
  _spec "  oidc:
    issuer: https://id.example.com
    clientID: kubectl
$(_flags '        etcd-servers: https://192.0.2.11:2379,https://192.0.2.12:2379
        shutdown-delay-duration: 10s
        profiling: false
        max-requests-inflight: 800
        goaway-chance: 0.001
        enable-priority-and-fairness: True
        service-account-issuer: "https://kubernetes.default.svc"')"
  run kubeone::generate_config "${CY}" hetzner "${OUT}"
  assert_success
  # Each value is a string (KubeOne reads a map of strings): a YAML bool or
  # number lands as its text.
  run yq -r '.controlPlaneComponents.apiServer.flags | to_entries | map(.key + "=" + (.value | tag) + ":" + .value) | join(" ")' "${M}"
  assert_output "etcd-servers=!!str:https://192.0.2.11:2379,https://192.0.2.12:2379 shutdown-delay-duration=!!str:10s profiling=!!str:false max-requests-inflight=!!str:800 goaway-chance=!!str:0.001 enable-priority-and-fairness=!!str:True service-account-issuer=!!str:https://kubernetes.default.svc"
  # The sibling features survive the merge, and controlPlaneComponents
  # holds only apiServer.
  run yq -r '.features.openidConnect.enable' "${M}"
  assert_output "true"
  run yq -r '.features.encryptionProviders.enable' "${M}"
  assert_output "true"
  run yq -r '.controlPlaneComponents | keys | join(" ")' "${M}"
  assert_output "apiServer"
}

@test "the merge adds controlPlaneComponents and changes nothing else" {
  _spec
  run kubeone::generate_config "${CY}" hetzner "${OUT}"
  assert_success
  yq -o=json -P 'sort_keys(..)' "${M}" > "${BATS_TEST_TMPDIR}/base.json"
  _spec "$(_flags '        shutdown-delay-duration: 10s')"
  run kubeone::generate_config "${CY}" hetzner "${OUT}"
  assert_success
  run yq -r 'has("controlPlaneComponents")' "${M}"
  assert_output "true"
  yq -o=json -P 'del(.controlPlaneComponents) | sort_keys(..)' "${M}" > "${BATS_TEST_TMPDIR}/flags.json"
  diff "${BATS_TEST_TMPDIR}/base.json" "${BATS_TEST_TMPDIR}/flags.json"
}

@test "without flags the manifest is byte for byte the one of a spec without the field" {
  _spec
  run kubeone::generate_config "${CY}" hetzner "${OUT}"
  assert_success
  cp "${M}" "${BATS_TEST_TMPDIR}/base.yaml"
  run yq -r 'has("controlPlaneComponents")' "${M}"
  assert_output "false"
  local block
  for block in '  controlPlane:' \
    $'  controlPlane:\n    replicas: 3' \
    $'  controlPlane:\n    apiServer:' \
    $'  controlPlane:\n    apiServer: {}' \
    $'  controlPlane:\n    apiServer:\n      flags:' \
    $'  controlPlane:\n    apiServer:\n      flags: ~' \
    $'  controlPlane:\n    apiServer:\n      flags: {}' \
    '  controlPlane: {apiServer: {flags: {}}}'; do
    _spec "${block}"
    run kubeone::generate_config "${CY}" hetzner "${OUT}"
    assert_success
    cmp "${M}" "${BATS_TEST_TMPDIR}/base.yaml" || { echo "the manifest changed for: ${block}" >&2; return 1; }
  done
}

# _with_anchors <anchors> <spec-lines>: the spec, with the anchor lines at the
# top of the file.
_with_anchors() {
  _spec "${2}"
  printf '%s\n' "${1}" | cat - "${CY}" > "${CY}.tmp" && mv "${CY}.tmp" "${CY}"
}

@test "an alias on the path is the node that it names" {
  # yq reads .spec.controlPlane.replicas through an alias, so an aliased
  # spec.controlPlane worked before the flags, and it still does. The Go
  # twin has the same cases (apiServerFlagsAliases).
  _spec
  run kubeone::generate_config "${CY}" hetzner "${OUT}"
  assert_success
  cp "${M}" "${BATS_TEST_TMPDIR}/base.yaml"
  local -a nochange=(
    'cp: &cp {replicas: 3}|  controlPlane: *cp'
    'nul: &nul ~|  controlPlane: *nul'
    $'fl: &fl {}|  controlPlane:\n    apiServer:\n      flags: *fl'
  )
  local c
  for c in "${nochange[@]}"; do
    _with_anchors "${c%%|*}" "${c#*|}"
    run kubeone::generate_config "${CY}" hetzner "${OUT}"
    assert_success
    cmp "${M}" "${BATS_TEST_TMPDIR}/base.yaml" || { echo "the manifest changed for: ${c}" >&2; return 1; }
  done
  local -a lands=(
    'cp: &cp {replicas: 3, apiServer: {flags: {shutdown-delay-duration: 10s}}}|  controlPlane: *cp|shutdown-delay-duration=!!str:10s'
    $'as: &as {flags: {shutdown-delay-duration: 10s}}|  controlPlane:\n    apiServer: *as|shutdown-delay-duration=!!str:10s'
    $'fl: &fl {shutdown-delay-duration: 10s, profiling: false}|  controlPlane:\n    apiServer:\n      flags: *fl|shutdown-delay-duration=!!str:10s profiling=!!str:false'
    $'fl: &fl {etcd-servers: https://192.0.2.11:2379}\nas: &as {flags: *fl}\ncp: &cp {apiServer: *as}|  controlPlane: *cp|etcd-servers=!!str:https://192.0.2.11:2379'
  )
  local anchors rest lines want
  for c in "${lands[@]}"; do
    anchors="${c%%|*}" rest="${c#*|}"
    lines="${rest%|*}" want="${rest##*|}"
    _with_anchors "${anchors}" "${lines}"
    run kubeone::generate_config "${CY}" hetzner "${OUT}"
    assert_success
    run yq -r '.controlPlaneComponents.apiServer.flags | to_entries | map(.key + "=" + (.value | tag) + ":" + .value) | join(" ")' "${M}"
    assert_output "${want}"
  done
  # Inside an aliased mapping, a name or a value that is an alias is still
  # refused.
  _refused $'  controlPlane:\n    apiServer:\n      flags: *fl' \
    "apiserver flags: cannot read the flag names of spec.controlPlane.apiServer.flags in ${CY}" \
    $'n: &n profiling\nfl: &fl {*n : "false"}'
  _refused $'  controlPlane:\n    apiServer:\n      flags: *fl' \
    "apiserver flags: spec.controlPlane.apiServer.flags.shutdown-delay-duration in ${CY} is an alias (*name). Write the value out in full." \
    $'v: &v 10s\nfl: &fl {shutdown-delay-duration: *v}'
}

@test "a merge key on the path follows the merge rule of the YAML spec" {
  # A key of the mapping wins over a merged key, and in a merge list the
  # first mapping wins (yq --yaml-fix-merge-anchor-to-spec). The Go twin has
  # the same cases (apiServerFlagsAliases).
  _spec
  run kubeone::generate_config "${CY}" hetzner "${OUT}"
  assert_success
  cp "${M}" "${BATS_TEST_TMPDIR}/base.yaml"
  _with_anchors 'base: &base {replicas: 3}' '  controlPlane: {<<: *base}'
  run kubeone::generate_config "${CY}" hetzner "${OUT}"
  assert_success
  cmp "${M}" "${BATS_TEST_TMPDIR}/base.yaml" || { echo "the manifest changed for a merge key with no flags" >&2; return 1; }
  # A null of the mapping wins over a merged mapping: no flags.
  _with_anchors 'base: &base {apiServer: {flags: {profiling: "false"}}}' '  controlPlane: {apiServer: ~, <<: *base}'
  run kubeone::generate_config "${CY}" hetzner "${OUT}"
  assert_success
  cmp "${M}" "${BATS_TEST_TMPDIR}/base.yaml" || { echo "the manifest changed for a null apiServer before a merge key" >&2; return 1; }
  local -a lands=(
    'base: &base {apiServer: {flags: {profiling: "false"}}}|  controlPlane: {<<: *base}|profiling=!!str:false'
    $'as: &as {flags: {shutdown-delay-duration: 10s}}|  controlPlane:\n    apiServer: {<<: *as}|shutdown-delay-duration=!!str:10s'
    'base: &base {apiServer: {flags: {profiling: "false"}}}|  controlPlane: {<<: *base, apiServer: {flags: {profiling: "true"}}}|profiling=!!str:true'
    'base: &base {apiServer: {flags: {profiling: "false"}}}|  controlPlane: {apiServer: {flags: {profiling: "true"}}, <<: *base}|profiling=!!str:true'
    'base: &base {apiServer: 5}|  controlPlane: {apiServer: {flags: {profiling: "true"}}, <<: *base}|profiling=!!str:true'
    $'a: &a {flags: {profiling: "false"}}\nb: &b {flags: {profiling: "true"}}|  controlPlane:\n    apiServer: {<<: [*a, *b]}|profiling=!!str:false'
    # The second mapping holds another kind of value: the tag read and the
    # control character read must take the first mapping too.
    $'a: &a {flags: {profiling: "false"}}\nb: &b {flags: {profiling: ~}}|  controlPlane:\n    apiServer: {<<: [*a, *b]}|profiling=!!str:false'
    $'a: &a {flags: {profiling: "false"}}\nb: &b {flags: {profiling: "x\\ny"}}|  controlPlane:\n    apiServer: {<<: [*a, *b]}|profiling=!!str:false'
  )
  local c anchors rest lines want
  for c in "${lands[@]}"; do
    anchors="${c%%|*}" rest="${c#*|}"
    lines="${rest%|*}" want="${rest##*|}"
    _with_anchors "${anchors}" "${lines}"
    # The reader prints no warning of yq about the merge key. (The read of
    # spec.controlPlane.replicas in kubeone::extract_vars reads without the
    # merge rule of the YAML spec, so generate_config can print one.)
    run kubeone::_apiserver_flags_read "${CY}"
    assert_success
    assert_output ""
    run kubeone::generate_config "${CY}" hetzner "${OUT}"
    assert_success
    run yq -r '.controlPlaneComponents.apiServer.flags | to_entries | map(.key + "=" + (.value | tag) + ":" + .value) | join(" ")' "${M}"
    assert_output "${want}"
  done
  # A merge key in the flags is not a flag name, and a field next to a merge
  # key in apiServer is still checked.
  _refused "$(_flags '        <<: *m')" \
    "apiserver flags: spec.controlPlane.apiServer.flags.<< in ${CY} is not a valid flag name." \
    'm: &m {profiling: "false"}'
  _refused $'  controlPlane:\n    apiServer: {<<: *as, flag: {a: b}}' \
    "apiserver flags: spec.controlPlane.apiServer.flag in ${CY} is not a known field. Use flags." \
    'as: &as {flags: {profiling: "false"}}'
}

@test "kubeone::_apiserver_flags_read gives the text of each value, in document order" {
  _spec "$(_flags '        z-last-name-first: a
        bool-true: true
        bool-title: True
        int: 10
        hex: 0x1F
        float: 1.50
        duration: 10s
        quoted-int: "10"
        single-quoted: '"'x y'"'
        tagged: !!str 5
        empty: ""
        folded: >-
          one
          two
        spaces: " x "')"
  kubeone::_apiserver_flags_read "${CY}"
  local i got=""
  for i in "${!_APISERVER_FLAG_NAMES[@]}"; do
    got+="${_APISERVER_FLAG_NAMES[i]}=[${_APISERVER_FLAG_VALUES[i]}] "
  done
  [ "${got}" = "z-last-name-first=[a] bool-true=[true] bool-title=[True] int=[10] hex=[0x1F] float=[1.50] duration=[10s] quoted-int=[10] single-quoted=[x y] tagged=[5] empty=[] folded=[one two] spaces=[ x ] " ] \
    || { echo "got: ${got}" >&2; return 1; }
}

@test "kubeone::_apiserver_flags_read gives no flag when the field is absent, null or empty" {
  local block
  for block in '' '  controlPlane:' "$(_flags '        {}')"; do
    _spec "${block}"
    _APISERVER_FLAG_NAMES=(stale) _APISERVER_FLAG_VALUES=(stale)
    kubeone::_apiserver_flags_read "${CY}"
    [ "${#_APISERVER_FLAG_NAMES[@]}" -eq 0 ] || { echo "flags for '${block}': ${_APISERVER_FLAG_NAMES[*]}" >&2; return 1; }
    [ "${#_APISERVER_FLAG_VALUES[@]}" -eq 0 ]
  done
}

# _refused <spec-lines> <expected error text> [<anchors>] — generate_config
# must fail with the text, and leave no kubeone.yaml and no temp file behind
# (the render writes a temp file and renames it only on success). The
# anchors go at the top of the file.
_refused() {
  _spec "${1}"
  if [[ -n "${3:-}" ]]; then
    printf '%s\n' "${3}" | cat - "${CY}" > "${CY}.tmp" && mv "${CY}.tmp" "${CY}"
  fi
  run kubeone::_apiserver_flags_read "${CY}"
  assert_failure
  assert_output --partial "${2}"
  rm -rf "${OUT}"
  run kubeone::generate_config "${CY}" hetzner "${OUT}"
  assert_failure
  assert_output --partial "${2}"
  [ ! -e "${M}" ] || { echo "a refused render left ${M}" >&2; return 1; }
  local left; left=$(find "${OUT}" -name '.kubeone.yaml.*' 2>/dev/null)
  [ -z "${left}" ] || { echo "a refused render left temp files: ${left}" >&2; return 1; }
}

@test "generate_config refuses a field on the path that is not a mapping" {
  local fix="Set spec.controlPlane.apiServer.flags to a mapping of kube-apiserver flag names to values."
  _refused '  controlPlane: 3' "apiserver flags: spec.controlPlane in ${CY} is not a mapping. ${fix}"
  _refused '  controlPlane: [a]' "apiserver flags: spec.controlPlane in ${CY} is not a mapping. ${fix}"
  _refused $'  controlPlane:\n    apiServer: true' "apiserver flags: spec.controlPlane.apiServer in ${CY} is not a mapping. ${fix}"
  _refused '  controlPlane: *three' "apiserver flags: spec.controlPlane in ${CY} is not a mapping. ${fix}" 'three: &three 3'
  _refused "$(_flags '        - shutdown-delay-duration=10s')" "apiserver flags: spec.controlPlane.apiServer.flags in ${CY} is not a mapping. ${fix}"
  _refused $'  controlPlane:\n    apiServer:\n      flags: --profiling=false' "apiserver flags: spec.controlPlane.apiServer.flags in ${CY} is not a mapping. ${fix}"
  _refused $'  controlPlane:\n    apiServer:\n      flags: *fl' "apiserver flags: spec.controlPlane.apiServer.flags in ${CY} is not a mapping. ${fix}" 'fl: &fl [a]'
}

@test "generate_config refuses an unknown spec.controlPlane.apiServer field, and a field twice" {
  _refused $'  controlPlane:\n    apiServer:\n      flag:\n        a: b' \
    "apiserver flags: spec.controlPlane.apiServer.flag in ${CY} is not a known field. Use flags."
  _refused $'  controlPlane:\n    apiServer:\n      flags: {a: b}\n      "flags": {c: d}' \
    "apiserver flags: cannot read the fields of spec.controlPlane.apiServer in ${CY}"
}

@test "generate_config refuses flag names that it cannot read" {
  local want="apiserver flags: cannot read the flag names of spec.controlPlane.apiServer.flags in ${CY}"
  _refused "$(_flags $'        profiling: "false"\n        "profiling": "true"')" "${want}"
  _refused "$(_flags '        "profiling\nx": "false"')" "${want}"
  _refused "$(_flags '        *n : "false"')" "${want}" 'n: &n profiling'
}

@test "generate_config refuses a name that is not a kube-apiserver flag name" {
  local key
  for key in --etcd-servers Profiling max_requests_inflight profiling- '"profiling=false"' '""'; do
    local shown="${key//\"/}"
    _refused "$(_flags "        ${key}: x")" \
      "apiserver flags: spec.controlPlane.apiServer.flags.${shown} in ${CY} is not a valid flag name. Write the name without the leading dashes, in lowercase letters, digits and hyphens, for example shutdown-delay-duration."
  done
}

@test "generate_config refuses feature-gates, the encryption and authentication config, and the flags that spec.oidc and spec.auditLog own" {
  _refused "$(_flags '        feature-gates: SomeGate=true')" \
    "apiserver flags: spec.controlPlane.apiServer.flags.feature-gates in ${CY} is not supported. This field does not set feature gates, and KubeOne refuses the feature-gates flag here. Remove the flag."
  _refused "$(_flags '        encryption-provider-config: /etc/kubernetes/encryption.yaml')" \
    "apiserver flags: spec.controlPlane.apiServer.flags.encryption-provider-config in ${CY} is not supported. KubeOne sets this flag for the encryption of Secrets at rest (features.encryptionProviders in the KubeOne template), and a flag here conflicts with it."
  _refused "$(_flags '        authentication-config: /etc/kubernetes/auth.yaml')" \
    "apiserver flags: spec.controlPlane.apiServer.flags.authentication-config in ${CY} is not supported. Use spec.oidc for the OIDC settings: the driver cannot put an authentication config file on each control plane, and kube-apiserver refuses the flag next to the OIDC flags of spec.oidc."
  _refused "$(_flags '        oidc-issuer-url: https://id.example.com')" \
    "apiserver flags: spec.controlPlane.apiServer.flags.oidc-issuer-url in ${CY} is not supported. Use spec.oidc for the OIDC settings: the driver gives spec.oidc to KubeOne, and a flag here conflicts with it."
  _refused "$(_flags '        audit-log-maxage: "30"')" \
    "apiserver flags: spec.controlPlane.apiServer.flags.audit-log-maxage in ${CY} is not supported. Use spec.auditLog for the audit log settings: the driver gives spec.auditLog to KubeOne, and a flag here conflicts with it."
}

@test "generate_config refuses a value that is null, a mapping, a list or an alias" {
  local f="spec.controlPlane.apiServer.flags"
  _refused "$(_flags '        shutdown-delay-duration:')" \
    "apiserver flags: ${f}.shutdown-delay-duration in ${CY} has no value. Set a value, or remove the flag."
  _refused "$(_flags '        shutdown-delay-duration: ~')" \
    "apiserver flags: ${f}.shutdown-delay-duration in ${CY} has no value. Set a value, or remove the flag."
  _refused "$(_flags '        etcd-servers: {a: b}')" \
    "apiserver flags: ${f}.etcd-servers in ${CY} is not a single value (found !!map). Set it to one text, number or boolean."
  _refused "$(_flags $'        etcd-servers:\n          - https://192.0.2.11:2379')" \
    "apiserver flags: ${f}.etcd-servers in ${CY} is not a single value (found !!seq). Set it to one text, number or boolean."
  _refused "$(_flags '        shutdown-delay-duration: *v')" \
    "apiserver flags: ${f}.shutdown-delay-duration in ${CY} is an alias (*name). Write the value out in full." 'v: &v 10s'
}

@test "generate_config refuses a value with a control character" {
  local want="apiserver flags: the value of spec.controlPlane.apiServer.flags.etcd-servers in ${CY} has a control character, for example a line end or a tab. Write the value on one line."
  _refused "$(_flags '        etcd-servers: "a\nb"')" "${want}"
  _refused "$(_flags $'        etcd-servers: |\n          https://192.0.2.11:2379')" "${want}"
  _refused "$(_flags '        etcd-servers: "a\tb"')" "${want}"
  # bash drops a NUL: yq checks the value before bash reads it.
  _refused "$(_flags '        etcd-servers: "a\0b"')" "${want}"
}

@test "a spec that is a list or a text stops the check" {
  printf 'kind: KubeOne\nspec: [a]\n' > "${CY}"
  run kubeone::_apiserver_flags_read "${CY}"
  assert_failure
  assert_output --partial "apiserver flags: cannot read ${CY}"
  printf 'kind: KubeOne\nspec: x\n' > "${CY}"
  run kubeone::_apiserver_flags_read "${CY}"
  assert_failure
  assert_output --partial "apiserver flags: spec.controlPlane in ${CY} is not a mapping."
}

@test "a read of the flag names that fails, ends early or repeats a name stops the render" {
  # --etcd-servers is not a valid name: each wrong read must stop, not let
  # it pass.
  local case mode dir="${BATS_TEST_TMPDIR}/stubyq" saved_path="${PATH}"
  for case in 'keys | length:fail' 'keys | .[]:fail' 'keys | length:empty' 'keys | .[]:empty' \
    'keys | .[]:first' 'keys | .[]:twice' 'keys | .[]:cut'; do
    mode="${case##*:}"
    yq_stub "${dir}" ".spec.controlPlane.apiServer.flags | ${_SPEC_HOP_NODE} | ${case%:*}" "${mode}"
    PATH="${dir}:${saved_path}"
    _refused "$(_flags $'        profiling: "false"\n        --etcd-servers: x')" \
      "apiserver flags: cannot read the flag names of spec.controlPlane.apiServer.flags in ${CY}"
    PATH="${saved_path}"
  done
}

@test "a yq read of a value that fails stops the check" {
  _spec "$(_flags '        shutdown-delay-duration: 10s')"
  local dir="${BATS_TEST_TMPDIR}/stubyq"
  yq_stub "${dir}" 'flags["shutdown-delay-duration"] | tostring' fail
  PATH="${dir}:${PATH}" run kubeone::_apiserver_flags_read "${CY}"
  assert_failure
  assert_output --partial "apiserver flags: cannot read spec.controlPlane.apiServer.flags.shutdown-delay-duration in ${CY}"
}

@test "a flag of the spec wins over the template, and the template's other flags stay" {
  # A project's ejected template may already carry flags and feature gates.
  local lok8s="${BATS_TEST_TMPDIR}/lok8s"
  mkdir -p "${lok8s}/drivers/kubeone/cluster/core"
  cat "${_PROJECT_ROOT}/.lok8s/drivers/kubeone/cluster/core/kubeone.yaml" - > "${lok8s}/drivers/kubeone/cluster/core/kubeone.yaml" <<'YAML'

controlPlaneComponents:
  apiServer:
    flags:
      profiling: "false"
      shutdown-delay-duration: 5s
    featureGates:
      SomeGate: true
YAML
  _spec "$(_flags $'        shutdown-delay-duration: 30s\n        etcd-servers: https://192.0.2.11:2379')"
  PATH_LOK8S="${lok8s}" run kubeone::generate_config "${CY}" hetzner "${OUT}"
  assert_success
  run yq -r '.controlPlaneComponents.apiServer.flags | to_entries | map(.key + "=" + .value) | join(" ")' "${M}"
  assert_output "profiling=false shutdown-delay-duration=30s etcd-servers=https://192.0.2.11:2379"
  run yq -r '.controlPlaneComponents.apiServer.featureGates.SomeGate' "${M}"
  assert_output "true"
}

@test "kubeone::_inject_apiserver_flags names the cause: a manifest that does not parse, or a failed write" {
  _spec "$(_flags '        shutdown-delay-duration: 10s')"
  local m="${BATS_TEST_TMPDIR}/m.yaml"
  printf 'features: [\n' > "${m}"
  run kubeone::_inject_apiserver_flags "${m}" "${CY}"
  assert_failure
  assert_output --partial "apiserver flags: lok8s cannot parse the rendered manifest in ${BATS_TEST_TMPDIR} as YAML. Check the KubeOne template (drivers/kubeone/cluster/core/kubeone.yaml), then run lo provision again."
  run kubeone::_inject_apiserver_flags "${BATS_TEST_TMPDIR}/absent.yaml" "${CY}"
  assert_failure
  assert_output --partial "apiserver flags: lok8s cannot read the rendered manifest in ${BATS_TEST_TMPDIR}. Check the permissions of the directory, then run lo provision again."
  [[ "$(id -u)" != 0 ]] || skip "root writes a read-only file"
  local ro="${BATS_TEST_TMPDIR}/ro"
  mkdir -p "${ro}"
  printf 'features: {}\n' > "${ro}/m.yaml"
  chmod 400 "${ro}/m.yaml"
  chmod 500 "${ro}"
  run kubeone::_inject_apiserver_flags "${ro}/m.yaml" "${CY}"
  chmod 700 "${ro}"
  chmod 600 "${ro}/m.yaml"
  assert_failure
  assert_output --partial "apiserver flags: cannot write the manifest in ${ro}. Check the free disk space and the permissions of the directory, then run lo provision again."
}

@test "kubeone::_inject_apiserver_flags without flags does not read the manifest" {
  _spec
  local m="${BATS_TEST_TMPDIR}/m.yaml"
  printf 'features: [\n' > "${m}"
  run kubeone::_inject_apiserver_flags "${m}" "${CY}"
  assert_success
  [ "$(cat "${m}")" = "features: [" ]
}

@test "a refused render keeps the manifest of the last good render" {
  _spec "$(_flags '        shutdown-delay-duration: 10s')"
  run kubeone::generate_config "${CY}" hetzner "${OUT}"
  assert_success
  cp "${M}" "${BATS_TEST_TMPDIR}/good.yaml"
  _spec "$(_flags '        --shutdown-delay-duration: 10s')"
  run kubeone::generate_config "${CY}" hetzner "${OUT}"
  assert_failure
  cmp -s "${M}" "${BATS_TEST_TMPDIR}/good.yaml" || { echo "the last good manifest changed" >&2; return 1; }
  [ -z "$(find "${OUT}" -name '.kubeone.yaml.*')" ]
}

@test "driver::provision checks spec.controlPlane.apiServer.flags before the infrastructure step" {
  # The real check, wired into the real driver::provision: a bad flag must
  # fail before provider::provision reconciles any server.
  source "${_PROJECT_ROOT}/.lok8s/drivers/kubeone/main"
  :args() { domain="ko.cloud"; }
  kubehz::read_config() { export LOK8S_KUBEHZ_HOSTING="self-hosted"; return 0; }
  local trace="${BATS_TEST_TMPDIR}/trace"; : > "${trace}"
  provider::provision() { echo provision >> "${trace}"; return 0; }
  export PROVIDER_CONFIG_FILE="${BATS_TEST_TMPDIR}/provider.json" PROVIDER_NAME=hetzner
  _spec "$(_flags '        --shutdown-delay-duration: 10s')"
  local rc=0
  driver::provision ko.cloud 2>"${BATS_TEST_TMPDIR}/err" || rc=$?
  [ "${rc}" -ne 0 ]
  grep -q "spec.controlPlane.apiServer.flags.--shutdown-delay-duration" "${BATS_TEST_TMPDIR}/err"
  [ ! -s "${trace}" ] || { echo "provider::provision ran before the spec.controlPlane.apiServer.flags check" >&2; return 1; }
}

# LOK8S_TEST_BASH: a bash < 4.4 to run these in (there an empty "${a[@]}"
# under set -u is an unbound variable); the default bash runs them too. lo
# sources the driver into a process with set -euo pipefail.
@test "under set -euo pipefail: no options, empty mappings and flags read without an unbound variable" {
  local sh="${LOK8S_TEST_BASH:-bash}" d="${BATS_TEST_TMPDIR}/u"
  mkdir -p "${d}"
  printf 'kind: KubeOne\nspec:\n  auditLog: {}\n' > "${d}/plain.yaml"
  printf 'kind: KubeOne\nspec:\n  controlPlane:\n    apiServer: {}\n' > "${d}/api.yaml"
  printf 'kind: KubeOne\nspec:\n  controlPlane:\n    apiServer:\n      flags: {}\n' > "${d}/flags.yaml"
  printf 'kind: KubeOne\nspec:\n  controlPlane:\n    apiServer:\n      flags: {shutdown-delay-duration: 10s}\n' > "${d}/one.yaml"
  run "${sh}" -euo pipefail -c 'import() { :; }
    source "$1/utils/verbose.sh"; source "$1/utils/spec.sh"; source "$1/utils/keysonly.sh"; source "$1/drivers/kubeone/config"
    declare -a pools=() keys=()
    spec::pool_list pools "$2"; echo "pools=${#pools[@]}"
    spec::read_keys keys "$2" ".spec.auditLog"; echo "auditLog=${#keys[@]}"
    for f in "$3" "$4" "$5"; do
      kubeone::_apiserver_flags_read "${f}"; echo "flags=${#_APISERVER_FLAG_NAMES[@]}"
    done' _ "${_PROJECT_ROOT}/.lok8s" "${d}/plain.yaml" "${d}/api.yaml" "${d}/flags.yaml" "${d}/one.yaml"
  [ "${status}" -eq 0 ] || { echo "${sh}: status ${status}: ${output}" >&2; return 1; }
  [[ "${output}" != *"unbound variable"* ]] || { echo "${sh}: ${output}" >&2; return 1; }
  [ "${output}" == $'pools=0\nauditLog=0\nflags=0\nflags=0\nflags=1' ] || { echo "${sh}: ${output}" >&2; return 1; }
}

@test "the arrays of the flags reader and of spec::read_keys are expanded with the + guard (bash < 4.4 under set -u)" {
  # No array value expansion without the guard in these functions: each
  # array there can be empty. Code lines only: a comment may name the
  # construct.
  local fn file hits body
  for fn in 'kubeone::_apiserver_flags_read|drivers/kubeone/config' 'kubeone::_inject_apiserver_flags|drivers/kubeone/config' \
    'spec::read_keys|utils/spec.sh'; do
    file="${_PROJECT_ROOT}/.lok8s/${fn#*|}"
    body="$(awk -v f="${fn%%|*}() {" '$0 == f {p=1} p {print} p && /^}/ {exit}' "${file}")"
    [ -n "${body}" ] || { echo "no body of ${fn%%|*} in ${file}" >&2; return 1; }
    hits="$(grep -nE '^[^#]*[^+#]"\$\{[A-Za-z_][A-Za-z_0-9]*\[@\]\}"' <<<"${body}" || true)"
    [ -z "${hits}" ] || { echo "an unguarded expansion in ${fn%%|*}:" >&2; echo "${hits}" >&2; return 1; }
  done
}

@test "a yq that does not know --yaml-fix-merge-anchor-to-spec, and no yq, are named as the cause" {
  # Each read of the flags passes the flag, which a yq before v4.47.1 does
  # not know. The check runs for every spec, also one without the field.
  source "${_PROJECT_ROOT}/.lok8s/utils/keysonly.sh"
  _spec
  yq_stub "${BATS_TEST_TMPDIR}/oldyq" "--yaml-fix-merge-anchor-to-spec --version" fail
  PATH="${BATS_TEST_TMPDIR}/oldyq:${PATH}" run kubeone::_apiserver_flags_read "${CY}"
  assert_failure
  assert_output "[error] apiserver flags: the installed yq does not know the flag --yaml-fix-merge-anchor-to-spec. Install yq v4.54.3 or later (b install installs the pinned yq)."
  local nyq
  nyq="$(_path_without_yq "${BATS_TEST_TMPDIR}/no-yq")"
  PATH="${nyq}" run kubeone::_apiserver_flags_read "${CY}"
  assert_failure
  assert_output "[error] apiserver flags: yq is not installed. Install yq v4.54.3 or later (b install installs the pinned yq)."
}
