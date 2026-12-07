#!/usr/bin/env bats
# provision_gate_test.bats — unit tests for the real-infrastructure gate
# (provision::confirm_infra). Cloud drivers (kubeone/capi/kkp) must show a
# summary and get an interactive yes before any provider/driver runs; the
# local kind driver stays frictionless; --force (the global flag, inherited
# via argsh dynamic scoping) and `lo recover`'s pre-authorization bypass it.

setup() {
  load "../test_helper"
  setup_tmpdir

  export PATH_BASE="${BATS_TEST_TMPDIR}"

  import() { :; }
  export -f import

  source "${_PROJECT_ROOT}/.lok8s/utils/verbose.sh"
  source "${_PROJECT_ROOT}/.lok8s/libs/provision"

  # A minimal cloud-driver spec — confirm_infra reads it directly.
  SPEC="${BATS_TEST_TMPDIR}/cluster.lok8s.yaml"
  cat > "${SPEC}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata:
  name: test-prod
spec:
  kubernetes:
    version: "v1.35.5"
  cluster:
    domain: test.prod
  provider:
    name: hetzner
  bootstrap:
    - name: cilium
    - name: metallb
    - name: cert-manager
YAML
}

teardown() {
  teardown_tmpdir
}

# Force the interactive/non-interactive branch without a real terminal.
_assume_tty()  { provision::_interactive() { return 0; }; }
_assume_no_tty() { provision::_interactive() { return 1; }; }

# ── Exemptions ───────────────────────────────────────────

@test "gate: local kind driver (lo) passes without prompt or output" {
  _assume_no_tty
  run provision::confirm_infra "test.dev" "${SPEC}" "lo" "reconcile"
  assert_success
  assert_output ""
}

@test "gate: --force (inherited via dynamic scoping) bypasses silently" {
  _assume_no_tty
  local force=1
  run provision::confirm_infra "test.prod" "${SPEC}" "kubeone" "reconcile"
  assert_success
  assert_output ""
}

@test "gate: remote-mode lo driver is NOT exempt (cloud VM)" {
  _assume_no_tty
  export LOK8S_REMOTE=1
  run provision::confirm_infra "test.dev" "${SPEC}" "lo" "reconcile"
  [ "${status}" -eq 3 ]
  assert_output --partial "provisions/updates the remote VM"
  assert_output --partial "refusing to reconcile"
}

# ── Non-interactive refusal ──────────────────────────────

@test "gate: non-interactive reconcile refuses with summary + hint" {
  _assume_no_tty
  run provision::confirm_infra "test.prod" "${SPEC}" "kubeone" "reconcile"
  assert_failure
  assert_output --partial "targets"
  assert_output --partial "real infrastructure"
  assert_output --partial "kubeone driver · provider hetzner"
  assert_output --partial "bootstrap DAG (3 addons)"
  assert_output --partial "refusing to reconcile 'test.prod' non-interactively — re-run with --force"
}

@test "gate: LOK8S_NONINTERACTIVE forces the refusal branch" {
  export LOK8S_NONINTERACTIVE=1
  run provision::confirm_infra "test.prod" "${SPEC}" "kubeone" "reconcile"
  assert_failure
  assert_output --partial "refusing to reconcile"
}

# ── Interactive prompt ───────────────────────────────────

@test "gate: reconcile accepts y and yes" {
  _assume_tty
  run provision::confirm_infra "test.prod" "${SPEC}" "kubeone" "reconcile" <<< "y"
  assert_success
  assert_output --partial "proceed? [y/N]"

  run provision::confirm_infra "test.prod" "${SPEC}" "kubeone" "reconcile" <<< "yes"
  assert_success
}

@test "gate: reconcile aborts on n / empty answer with sentinel rc 3" {
  _assume_tty
  run provision::confirm_infra "test.prod" "${SPEC}" "kubeone" "reconcile" <<< "n"
  [ "${status}" -eq 3 ]
  assert_output --partial "aborted — 'test.prod' left untouched"

  run provision::confirm_infra "test.prod" "${SPEC}" "kubeone" "reconcile" <<< ""
  [ "${status}" -eq 3 ]
}

@test "gate: bootstrap action names the addon re-apply" {
  _assume_tty
  run provision::confirm_infra "test.prod" "${SPEC}" "kubeone" "bootstrap" <<< "y"
  assert_success
  assert_output --partial "re-apply 3 bootstrap addons on the LIVE cluster"
}

# ── Destroy: literal yes ─────────────────────────────────

@test "gate: destroy rejects a mere y" {
  _assume_tty
  run provision::confirm_infra "test.prod" "${SPEC}" "kubeone" "destroy" <<< "y"
  assert_failure
  assert_output --partial "type yes to continue"
  assert_output --partial "aborted"
}

@test "gate: destroy accepts a literal yes" {
  _assume_tty
  run provision::confirm_infra "test.prod" "${SPEC}" "kubeone" "destroy" <<< "yes"
  assert_success
  assert_output --partial "deprovisions the cluster's cloud resources"
}

# ── Dispatch wiring ──────────────────────────────────────

# Minimal dispatch harness: resolve/creds stubbed, a fake kubeone driver dir
# so the kind check passes, recorders proving the gate fires FIRST.
_setup_dispatch_stubs() {
  mkdir -p "${BATS_TEST_TMPDIR}/.lok8s/drivers/kubeone"
  cat > "${BATS_TEST_TMPDIR}/.lok8s/drivers/kubeone/main" <<'EOF'
driver::provision() { echo "DRIVER-PROVISION-RAN"; }
driver::destroy()   { echo "DRIVER-DESTROY-RAN"; }
EOF
  provision::resolve_spec() { LOK8S_SPEC_FILE="${SPEC}"; LOK8S_SPEC_KIND="kubeone"; }
  provision::load_provider_creds() { :; }
  kubehz::read_config() { :; }
  kubehz::deregister_cluster() { echo "DEREGISTERED"; }
  LOK8S_KUBEHZ_ACCESS="agent"
}

@test "dispatch_destroy: decline stops before deregistration and the driver" {
  _assume_tty
  _setup_dispatch_stubs
  run provision::dispatch_destroy "test.prod" <<< "no"
  [ "${status}" -eq 3 ]
  refute_output --partial "DEREGISTERED"
  refute_output --partial "DRIVER-DESTROY-RAN"
}

@test "dispatch_destroy: accept runs deregistration then the driver" {
  _assume_tty
  _setup_dispatch_stubs
  run provision::dispatch_destroy "test.prod" <<< "yes"
  assert_success
  assert_output --partial "DEREGISTERED"
  assert_output --partial "DRIVER-DESTROY-RAN"
}

# The check of every submodule of the checkout of the project
# (bootstrap::preflight) runs before the gate and the driver: a refusal
# changes no infrastructure. It gets the kind of provision::read_kind and
# does not read it again.
# The Go twin is TestDispatchRunsThePreflightBeforeTheGateAndTheDriver.
@test "provision::dispatch runs bootstrap::preflight before the gate" {
  _assume_tty
  _setup_dispatch_stubs
  bootstrap::preflight() { echo "PREFLIGHT ${1} ${2} ${3-none}"; return 1; }
  run provision::dispatch "test.prod" 1 <<< "yes"
  assert_failure 1
  assert_line "PREFLIGHT test.prod ${SPEC} kubeone"
  refute_output --partial "re-apply 3 bootstrap addons"
  refute_output --partial "DRIVER-PROVISION-RAN"
  bootstrap::preflight() { echo "PREFLIGHT"; }
  run provision::dispatch "test.prod" 1 <<< "n"
  [ "${status}" -eq 3 ]
  assert_line --index 0 "PREFLIGHT"
  assert_output --partial "re-apply 3 bootstrap addons"
  refute_output --partial "DRIVER-PROVISION-RAN"
}

# lo up passes --allow-unpinned-submodules on to the bootstrap step of the
# dispatch (bootstrap_allow_unpinned, dynamic scoping), and sets it in every
# run, so a variable of that name in the environment does not reach it.
# main::up is in lo, which runs main at source time: the test evaluates the
# function alone. :args sets what the parse of the flag sets when
# ARGS_ALLOW_UNPINNED is 1 (the argsh parse is the parity harness's).
@test "main::up passes --allow-unpinned-submodules to the dispatch, and an ambient bootstrap_allow_unpinned does not" {
  eval "$(sed -n '/^main::up()/,/^}/p' "${_PROJECT_ROOT}/.lok8s/lo")"
  declare -f main::up >/dev/null || fail "no main::up in lo"
  :args() {
    domain="test.prod"
    [[ "${ARGS_ALLOW_UNPINNED:-0}" != 1 ]] || allow_unpinned_submodules=1
  }
  _lo_header() { :; }
  tilt::up() { :; }
  provision::dispatch() { echo "DISPATCH ${1} allow=${bootstrap_allow_unpinned:-unset}"; }

  ARGS_ALLOW_UNPINNED=1 run main::up
  assert_success
  assert_output "DISPATCH test.prod allow=1"
  run main::up
  assert_success
  assert_output "DISPATCH test.prod allow=0"
  bootstrap_allow_unpinned=1 run main::up
  assert_success
  assert_output "DISPATCH test.prod allow=0"
}

@test "dispatch: bootstrap_only maps to the bootstrap gate action" {
  _assume_tty
  _setup_dispatch_stubs
  run provision::dispatch "test.prod" 1 <<< "n"
  [ "${status}" -eq 3 ]
  assert_output --partial "re-apply 3 bootstrap addons"
  refute_output --partial "DRIVER-PROVISION-RAN"
}
