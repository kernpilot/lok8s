#!/usr/bin/env bats
# tilt_preflight_test.bats — gating tests for `lo tilt preflight`.
#
# kapply::preflight (the sweep itself) is covered in kapply_test.bats; here
# we pin the GATE in tilt::preflight: the kill switch, the non-kind driver
# refusal, the LOK8S_FORCE_CLEAR_TERMINATING override, and the --age
# passthrough. kapply::preflight is stubbed to a recorder — these tests never
# touch kubectl.

setup() {
  load "../test_helper"
  setup_tmpdir
  command -v yq &>/dev/null || skip "yq required (domain::driver reads the cluster spec)"

  import() { :; }
  export -f import
  source "${_PROJECT_ROOT}/.lok8s/utils/verbose.sh"
  source "${_PROJECT_ROOT}/.lok8s/utils/domain.sh"
  source "${_PROJECT_ROOT}/.lok8s/utils/keysonly.sh"

  # Minimal :args shim (same rationale as tilt_ci_test.bats: argsh builtins
  # are not loaded when a lib is sourced in bats): populate age/crds/
  # crd_allow from their --flag <v> | --flag=<v> | -short <v> forms.
  :args() {
    shift
    while (( $# )); do
      case "$1" in
        --age=*|--age|-a)
          if [[ "$1" == *=* ]]; then age="${1#*=}"; else age="${2:-}"; shift; fi ;;
        --crds=*|--crds|-c)
          if [[ "$1" == *=* ]]; then crds="${1#*=}"; else crds="${2:-}"; shift; fi ;;
        --crd-allow=*|--crd-allow)
          if [[ "$1" == *=* ]]; then crd_allow="${1#*=}"; else crd_allow="${2:-}"; shift; fi ;;
      esac
      shift
    done
  }
  export -f :args
  source "${_PROJECT_ROOT}/.lok8s/libs/tilt"

  export PATH_CLUSTERS="${BATS_TEST_TMPDIR}/clusters"
  mkdir -p "${PATH_CLUSTERS}/dev.test" "${PATH_CLUSTERS}/prod.test"
  echo 'kind: Lo' > "${PATH_CLUSTERS}/dev.test/cluster.lok8s.yaml"
  echo 'kind: KubeOne' > "${PATH_CLUSTERS}/prod.test/cluster.lok8s.yaml"

  SWEEP_LOG="${BATS_TEST_TMPDIR}/sweep.log"; : > "${SWEEP_LOG}"
  kapply::preflight() { echo "kapply::preflight $*" >> "${SWEEP_LOG}"; cat >/dev/null; }
  export -f kapply::preflight
  unset LOK8S_PREFLIGHT LOK8S_FORCE_CLEAR_TERMINATING DOMAIN_NAME
}

teardown() { teardown_tmpdir; }

# The apply guard runs before every switch: with the kill switch (the
# Tiltfile sets it for preflight = False), on a non-kind driver, with the
# spec's preflight off, and on a sweep run. A manifest with a keys-only
# Secret (from the domain artifact or a service overlay) fails the call, so
# the Tiltfile load stops before any k8s_yaml; the sweep does not run. Go:
# TestPreflightRefusesAKeysOnlyManifest.
@test "tilt::preflight refuses a manifest with a keys-only Secret" {
  local marked
  marked=$'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: a\n---\napiVersion: v1\nkind: Secret\nmetadata:\n  name: app\n  annotations:\n    secrets.lok8s.dev/keys-only: "true"\ndata:\n  PASSWORD: ""'
  local want="preflight: refusing to apply the Tilt manifest: it holds a keys-only Secret (secrets.lok8s.dev/keys-only), which would replace each value with an empty one"
  local case
  for case in sweep kill non-kind spec-off; do
    unset LOK8S_PREFLIGHT
    export DOMAIN_NAME=dev.test
    echo 'kind: Lo' > "${PATH_CLUSTERS}/dev.test/cluster.lok8s.yaml"
    case "${case}" in
      kill) export LOK8S_PREFLIGHT=0 ;;
      non-kind) export DOMAIN_NAME=prod.test ;;
      spec-off) printf 'kind: Lo\nspec:\n  tilt:\n    preflight: false\n' > "${PATH_CLUSTERS}/dev.test/cluster.lok8s.yaml" ;;
    esac
    run tilt::preflight <<< "${marked}"
    assert_failure
    assert_output --partial "${want}"
    [[ ! -s "${SWEEP_LOG}" ]] || { echo "${case}: the sweep ran"; return 1; }
  done
  # The sweep gets the manifest once the guard passes.
  unset LOK8S_PREFLIGHT
  export DOMAIN_NAME=dev.test
  echo 'kind: Lo' > "${PATH_CLUSTERS}/dev.test/cluster.lok8s.yaml"
  kapply::preflight() { echo "kapply::preflight $*" >> "${SWEEP_LOG}"; cat >> "${SWEEP_LOG}"; }
  run tilt::preflight <<< $'kind: ConfigMap\nmetadata:\n  name: swept'
  assert_success
  run cat "${SWEEP_LOG}"
  assert_output --partial "name: swept"
}

# A manifest that cannot be read from stdin cannot be checked: the guard
# refuses it, also with the kill switch. A directory on stdin opens and
# fails each read. (A closed stdin is no test: the pipe of the command
# substitution takes descriptor 0, and cat reads its own output.) Go:
# TestPreflightRefusesAManifestThatCannotBeRead.
@test "tilt::preflight refuses a manifest that cannot be read from stdin" {
  local want="preflight: refusing to apply the Tilt manifest: it cannot be read, so it cannot be checked for a keys-only Secret (secrets.lok8s.dev/keys-only)"
  export DOMAIN_NAME=dev.test
  run tilt::preflight < "${BATS_TEST_TMPDIR}"
  assert_failure
  assert_output --partial "${want}"
  [[ ! -s "${SWEEP_LOG}" ]]
  export LOK8S_PREFLIGHT=0
  run tilt::preflight < "${BATS_TEST_TMPDIR}"
  assert_failure
  assert_output --partial "${want}"
}

# tilt::preflight holds the manifest with tracing off (the rules at the top
# of utils/keysonly.sh): under bash -x, and with BASH_XTRACEFD on a file, no
# Secret value of the manifest is in stdout, stderr or the trace. The sweep
# stub shows that the value reached the sweep.
@test "tilt::preflight traces no Secret value of the manifest" {
  export DOMAIN_NAME=dev.test MANIFEST="${BATS_TEST_TMPDIR}/manifest.yaml"
  printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: app\nstringData:\n  PASSWORD: xtrace-canary-tilt\n' > "${MANIFEST}"
  kapply::preflight() { cat >> "${SWEEP_LOG}"; }
  _preflight_from_file() { tilt::preflight < "${MANIFEST}"; }
  assert_no_trace_leak xtrace-canary-tilt _preflight_from_file
  grep -qF xtrace-canary-tilt "${SWEEP_LOG}"
}

@test "preflight gate: LOK8S_PREFLIGHT=0 disables the sweep entirely" {
  export DOMAIN_NAME=dev.test LOK8S_PREFLIGHT=0
  run tilt::preflight <<< 'kind: ConfigMap'
  assert_success
  [[ ! -s "${SWEEP_LOG}" ]]
}

@test "preflight gate: LOK8S_PREFLIGHT=false disables too (not only literal 0)" {
  export DOMAIN_NAME=dev.test LOK8S_PREFLIGHT=false
  run tilt::preflight <<< 'kind: ConfigMap'
  assert_success
  [[ ! -s "${SWEEP_LOG}" ]]
}

@test "preflight gate: non-kind driver refuses without the override" {
  export DOMAIN_NAME=prod.test
  run tilt::preflight <<< 'kind: ConfigMap'
  assert_success
  assert_output --partial 'not force-clearing'
  [[ ! -s "${SWEEP_LOG}" ]]
}

# A read of the kind that fails or ends early (domain::driver rc 3) names
# the read, not an unknown driver, and the sweep does not run. With the
# override, the sweep runs, as for every driver. Bash only: the Go twin
# reads the spec in memory.
@test "preflight gate: a read of the kind that fails or ends early names the read and does not sweep" {
  local mode want
  export DOMAIN_NAME=dev.test
  for mode in fail cut; do
    want=kind
    [[ "${mode}" != fail ]] || want="kind parse"
    : > "${SWEEP_LOG}"
    _kind_read_stub "${mode}"
    run tilt::preflight <<< 'kind: ConfigMap'
    unset -f yq
    assert_success
    assert_output "[warn] preflight: failed to read the kind of ${PATH_CLUSTERS}/dev.test/cluster.lok8s.yaml, so lo does not force-clear stuck objects (set LOK8S_FORCE_CLEAR_TERMINATING=1 to override)"
    [[ ! -s "${SWEEP_LOG}" ]] || { echo "${mode}: the sweep ran"; return 1; }
    assert_equal "$(_kind_stub_calls)" "${want}"
  done
  export LOK8S_FORCE_CLEAR_TERMINATING=1
  _kind_read_stub fail
  run tilt::preflight <<< 'kind: ConfigMap'
  unset -f yq
  assert_success
  run cat "${SWEEP_LOG}"
  assert_output --partial 'kapply::preflight'
}

@test "preflight gate: LOK8S_FORCE_CLEAR_TERMINATING=1 overrides the driver refusal" {
  export DOMAIN_NAME=prod.test LOK8S_FORCE_CLEAR_TERMINATING=1
  run tilt::preflight <<< 'kind: ConfigMap'
  assert_success
  run cat "${SWEEP_LOG}"
  assert_output --partial 'kapply::preflight'
}

@test "preflight gate: lo driver sweeps and --age passes through" {
  export DOMAIN_NAME=dev.test
  run tilt::preflight --age 120 <<< 'kind: ConfigMap'
  assert_success
  run cat "${SWEEP_LOG}"
  assert_output --partial 'kapply::preflight --age 120'
}

@test "preflight spec: no spec section → no flags passed (kapply owns the defaults)" {
  export DOMAIN_NAME=dev.test
  run tilt::preflight <<< 'kind: ConfigMap'
  assert_success
  run cat "${SWEEP_LOG}"
  assert_output --partial 'kapply::preflight'
  refute_output --partial ' --'
}

@test "preflight spec: spec.tilt.preflight.enabled=false disables the sweep" {
  export DOMAIN_NAME=dev.test
  cat > "${PATH_CLUSTERS}/dev.test/cluster.lok8s.yaml" <<'YAML'
kind: Lo
spec:
  tilt:
    preflight:
      enabled: false
YAML
  run tilt::preflight <<< 'kind: ConfigMap'
  assert_success
  [[ ! -s "${SWEEP_LOG}" ]]
}

@test "preflight spec: scalar shorthand 'preflight: false' disables too" {
  export DOMAIN_NAME=dev.test
  cat > "${PATH_CLUSTERS}/dev.test/cluster.lok8s.yaml" <<'YAML'
kind: Lo
spec:
  tilt:
    preflight: false
YAML
  run tilt::preflight <<< 'kind: ConfigMap'
  assert_success
  [[ ! -s "${SWEEP_LOG}" ]]
}

@test "preflight spec: age/crds/crdForceAllow flow through from the cluster spec" {
  export DOMAIN_NAME=dev.test
  cat > "${PATH_CLUSTERS}/dev.test/cluster.lok8s.yaml" <<'YAML'
kind: Lo
spec:
  tilt:
    preflight:
      age: 60
      crds: force
      crdForceAllow:
        - kubehzclusters.kubehz.dev
        - kubehzmigrations.kubehz.dev
YAML
  run tilt::preflight <<< 'kind: ConfigMap'
  assert_success
  run cat "${SWEEP_LOG}"
  assert_output --partial '--age 60'
  assert_output --partial '--crds force'
  assert_output --partial '--crd-allow kubehzclusters.kubehz.dev,kubehzmigrations.kubehz.dev'
}

@test "preflight spec: an explicit CLI flag outranks the cluster spec" {
  export DOMAIN_NAME=dev.test
  cat > "${PATH_CLUSTERS}/dev.test/cluster.lok8s.yaml" <<'YAML'
kind: Lo
spec:
  tilt:
    preflight:
      crds: skip
YAML
  run tilt::preflight --crds drain <<< 'kind: ConfigMap'
  assert_success
  run cat "${SWEEP_LOG}"
  assert_output --partial '--crds drain'
  refute_output --partial '--crds skip'
}
