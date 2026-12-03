#!/usr/bin/env bats
# bootstrap_hooks_test.bats: the Helm hooks of an entry
# (bootstrap::_hook_objects, bootstrap::_hooks_plan and
# bootstrap::_hooks_recreate in libs/bootstrap). The Go twins are in
# internal/bootstrap/helmhooks.go, their tests in helmhooks_test.go: the
# fixture below is the same. kubectl is a function of each test that
# records its argv and its stdin.

setup() {
  load "../test_helper"
  setup_tmpdir

  import() { :; }
  export -f import
  source "${_PROJECT_ROOT}/.lok8s/utils/verbose.sh"
  source "${_PROJECT_ROOT}/.lok8s/utils/kapply.sh"
  source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap"
  type -P yq >/dev/null || fail "yq is not on PATH"
  type -P jq >/dev/null || fail "jq is not on PATH"
  unset DEBUG
}

teardown() {
  teardown_tmpdir
}

# The render of an entry: a ConfigMap with no hook, then one hook of each
# class, an empty hook value, and a value that is not a string.
FIXTURE='apiVersion: v1
kind: ConfigMap
metadata:
  name: plain
  namespace: mon
---
apiVersion: batch/v1
kind: Job
metadata:
  name: patch
  namespace: mon
  annotations:
    helm.sh/hook: pre-install, Pre-Upgrade
    helm.sh/hook-delete-policy: before-hook-creation
spec:
  template:
    spec:
      restartPolicy: OnFailure
---
apiVersion: v1
kind: Pod
metadata:
  name: test-conn
  namespace: mon
  annotations:
    helm.sh/hook: test
---
apiVersion: batch/v1
kind: Job
metadata:
  name: cleanup
  namespace: mon
  annotations:
    helm.sh/hook: pre-delete
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: old
  namespace: mon
  annotations:
    helm.sh/hook: crd-install
---
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: things.example.com
  annotations:
    helm.sh/hook: pre-install
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: patch-sa
  namespace: mon
  annotations:
    helm.sh/hook: "post-install,post-upgrade"
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: empty
  namespace: mon
  annotations:
    helm.sh/hook: ""
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: number
  namespace: mon
  annotations:
    helm.sh/hook: 1'

# _kubectl: a kubectl that records each argv (with the KUBERC that it got)
# in argv, the stdin of the read in get.stdin and of the delete in
# delete.stdin. The read prints HOOK_READ, and with HOOK_READ_ERR it prints
# that on stderr and exits 1. The delete exits HOOK_DELETE_RC (0).
_kubectl() {
  kubectl() {
    printf '%s\n' "KUBERC=${KUBERC-<unset>} $*" >> "${BATS_TEST_TMPDIR}/argv"
    case " $* " in
      *" get -f - "*)
        cat > "${BATS_TEST_TMPDIR}/get.stdin"
        printf '%b' "${HOOK_READ:-}"
        if [[ -n "${HOOK_READ_ERR:-}" ]]; then
          printf '%s\n' "${HOOK_READ_ERR}" >&2
          return 1
        fi ;;
      *" delete -f - "*)
        cat > "${BATS_TEST_TMPDIR}/delete.stdin"
        echo "job.batch \"patch\" deleted"
        return "${HOOK_DELETE_RC:-0}" ;;
      *) return 9 ;;
    esac
  }
}

@test "Helm hooks: each hook gets its class, its name and its label, in the order of the render" {
  local got want
  got="$(bootstrap::_hook_objects "${FIXTURE}")" || fail "_hook_objects failed"
  want="$(printf '%s\t%s\t%s\n' \
    run 'Job mon/patch' '"batch/v1 Job mon/patch"' \
    skip 'Pod mon/test-conn' '"v1 Pod mon/test-conn"' \
    skip 'Job mon/cleanup' '"batch/v1 Job mon/cleanup"' \
    unknown 'ConfigMap mon/old' '"v1 ConfigMap mon/old"' \
    kept 'CustomResourceDefinition things.example.com' '"apiextensions.k8s.io/v1 CustomResourceDefinition things.example.com"' \
    run 'ServiceAccount mon/patch-sa' '"v1 ServiceAccount mon/patch-sa"' \
    unknown 'ConfigMap mon/empty' '"v1 ConfigMap mon/empty"')"
  [[ "${got}" == "${want}" ]] || fail "got:
${got}
want:
${want}"
}

@test "Helm hooks: an event of an install or an upgrade wins next to other events, and only test, delete and rollback events leave a hook out" {
  local value class
  while IFS='|' read -r value class; do
    got="$(bootstrap::_hook_objects "$(printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: x\n  annotations:\n    helm.sh/hook: "%s"\n' "${value}")" | cut -f1)"
    [[ "${got}" == "${class}" ]] || fail "'${value}' is ${got}, not ${class}"
  done <<'CASES'
pre-install|run
post-install|run
pre-upgrade|run
post-upgrade|run
test,pre-upgrade|run
crd-install,post-install|run
test|skip
test-success|skip
test-failure|skip
pre-delete|skip
post-delete|skip
pre-rollback|skip
post-rollback|skip
test,pre-delete,post-rollback|skip
  PRE-DELETE\t|skip
test,crd-install|unknown
crd-install|unknown
,|unknown
pre-install-x|unknown
CASES
}

@test "Helm hooks: a hook of a kind that lo never deletes is kept, only with an event of an install or an upgrade" {
  local kind
  for kind in CustomResourceDefinition Namespace PersistentVolumeClaim PersistentVolume; do
    got="$(bootstrap::_hook_objects "$(printf 'apiVersion: v1\nkind: %s\nmetadata:\n  name: x\n  annotations:\n    helm.sh/hook: post-upgrade\n' "${kind}")" | cut -f1)"
    [[ "${got}" == kept ]] || fail "${kind} with post-upgrade is ${got}, not kept"
    got="$(bootstrap::_hook_objects "$(printf 'apiVersion: v1\nkind: %s\nmetadata:\n  name: x\n  annotations:\n    helm.sh/hook: test\n' "${kind}")" | cut -f1)"
    [[ "${got}" == skip ]] || fail "${kind} with test is ${got}, not skip"
  done
}

@test "Helm hooks: the name of a hook is escaped" {
  got="$(bootstrap::_hook_objects "$(printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: "a\\eb\\\\c"\n  annotations:\n    helm.sh/hook: test\n')" | cut -f2)"
  [[ "${got}" == 'ConfigMap a\x1bb\\c' ]] || fail "the name is ${got}"
}

@test "Helm hooks: a manifest that does not parse is no failure, and gets a debug line only" {
  local _hk_manifest _hk_recreate _hk_drop _hk_run _hk_left
  DEBUG=1 bootstrap::_hooks_plan mon $'a: [\n' 2> "${BATS_TEST_TMPDIR}/err" || fail "_hooks_plan failed"
  [[ "$(cat "${BATS_TEST_TMPDIR}/err")" == '[debug] bootstrap: mon: lo cannot read the objects of the manifest, so it does not look for Helm hooks' ]] \
    || fail "stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
  [[ "${_hk_manifest}" == $'a: [\n' && "${_hk_run}" == 0 && "${_hk_left}" == 0 && "${_hk_recreate}" == '[]' ]] \
    || fail "the plan changed: ${_hk_manifest} ${_hk_run} ${_hk_left} ${_hk_recreate}"
}

@test "Helm hooks: a manifest with no hook gets no line, and the plan keeps it byte for byte" {
  local _hk_manifest _hk_recreate _hk_drop _hk_run _hk_left manifest
  manifest=$'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: plain\n  # a comment\ndata:\n  k: "yes"\n\n'
  DEBUG=1 bootstrap::_hooks_plan mon "${manifest}" 2> "${BATS_TEST_TMPDIR}/err" || fail "_hooks_plan failed"
  [[ ! -s "${BATS_TEST_TMPDIR}/err" ]] || fail "stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
  [[ "${_hk_manifest}" == "${manifest}" ]] || fail "the manifest changed: ${_hk_manifest}"
  [[ "${_hk_run}" == 0 && "${_hk_left}" == 0 && "${_hk_recreate}" == '[]' && "${_hk_drop}" == '[]' ]] \
    || fail "the plan: ${_hk_run} ${_hk_left} ${_hk_recreate} ${_hk_drop}"
}

@test "Helm hooks: the plan leaves out the hooks of a test, a delete or a rollback, and names each hook" {
  local _hk_manifest _hk_recreate _hk_drop _hk_run _hk_left names want
  DEBUG=1 bootstrap::_hooks_plan mon "${FIXTURE}" 2> "${BATS_TEST_TMPDIR}/err" || fail "_hooks_plan failed"
  [[ "${_hk_run}" == 2 && "${_hk_left}" == 2 ]] || fail "counts ${_hk_run} ${_hk_left}"
  [[ "${_hk_recreate}" == '["batch/v1 Job mon/patch","v1 ServiceAccount mon/patch-sa"]' ]] || fail "recreate: ${_hk_recreate}"
  [[ "${_hk_drop}" == '["batch/v1 Job mon/patch","v1 ServiceAccount mon/patch-sa","v1 Pod mon/test-conn","batch/v1 Job mon/cleanup"]' ]] \
    || fail "drop: ${_hk_drop}"
  names="$(yq -r '.metadata.name' <<<"${_hk_manifest}" | grep -v '^---$' | paste -sd,)"
  [[ "${names}" == plain,patch,old,things.example.com,patch-sa,empty,number ]] || fail "the manifest holds ${names}"
  [[ "${_hk_manifest}" == *$'\n' && "${_hk_manifest}" != *$'\n\n' ]] || fail "the manifest does not end with one line break"
  want='[debug] bootstrap: mon: Helm hook Job mon/patch: lo creates it again at each apply
[debug] bootstrap: mon: Helm hook Pod mon/test-conn: left out (lo does not run test, delete and rollback hooks)
[debug] bootstrap: mon: Helm hook Job mon/cleanup: left out (lo does not run test, delete and rollback hooks)
[warn] bootstrap: mon: Helm hook ConfigMap mon/old: lo does not know its event, so it applies the object as an object without a hook
[warn] bootstrap: mon: Helm hook CustomResourceDefinition things.example.com: lo never deletes an object of this kind, so it applies the object in place
[debug] bootstrap: mon: Helm hook ServiceAccount mon/patch-sa: lo creates it again at each apply
[warn] bootstrap: mon: Helm hook ConfigMap mon/empty: lo does not know its event, so it applies the object as an object without a hook'
  [[ "$(cat "${BATS_TEST_TMPDIR}/err")" == "${want}" ]] || fail "stderr:
$(cat "${BATS_TEST_TMPDIR}/err")"
}

@test "Helm hooks: lo deletes each live copy with the annotation, and names a live object without it" {
  local _hk_manifest _hk_recreate _hk_drop _hk_run _hk_left
  bootstrap::_hooks_plan mon "${FIXTURE}" 2>/dev/null || fail "_hooks_plan failed"
  _kubectl
  HOOK_READ='H\tbatch/v1\tJob\tmon\tpatch\thook\nH\tv1\tServiceAccount\tmon\tpatch-sa\t\nH\tv1\tList\t\t\t\n' \
    DEBUG=1 bootstrap::_hooks_recreate mon /kc "${FIXTURE}" 2> "${BATS_TEST_TMPDIR}/err" || fail "_hooks_recreate failed: $(cat "${BATS_TEST_TMPDIR}/err")"
  local argv
  argv="$(cat "${BATS_TEST_TMPDIR}/argv")"
  [[ "${argv}" == "KUBERC=off --kubeconfig /kc get -f - --ignore-not-found -o go-template=${_BOOTSTRAP_HOOK_TEMPLATE}
KUBERC=off --kubeconfig /kc delete -f - --ignore-not-found --wait --timeout=120s" ]] || fail "argv:
${argv}"
  [[ "$(yq -r '.metadata.name' "${BATS_TEST_TMPDIR}/get.stdin" | grep -v '^---$' | paste -sd,)" == patch,patch-sa ]] \
    || fail "the read got: $(cat "${BATS_TEST_TMPDIR}/get.stdin")"
  [[ "$(cat "${BATS_TEST_TMPDIR}/delete.stdin")" == '{"apiVersion":"batch/v1","kind":"Job","metadata":{"name":"patch","namespace":"mon"}}' ]] \
    || fail "the delete got: $(cat "${BATS_TEST_TMPDIR}/delete.stdin")"
  [[ "$(cat "${BATS_TEST_TMPDIR}/err")" == '[warn] bootstrap: mon: ServiceAccount mon/patch-sa: the live object is not a Helm hook, so lo does not delete it before the apply
[debug] bootstrap: mon: Helm hook Job mon/patch: deleted, the apply creates it again' ]] || fail "stderr:
$(cat "${BATS_TEST_TMPDIR}/err")"
}

@test "Helm hooks: the delete gets one document for each live copy, and a cluster-scoped copy has no namespace" {
  local _hk_manifest _hk_recreate _hk_drop _hk_run _hk_left
  bootstrap::_hooks_plan mon "${FIXTURE}" 2>/dev/null || fail "_hooks_plan failed"
  _kubectl
  HOOK_READ='H\tbatch/v1\tJob\tmon\tpatch\thook\nH\tv1\tServiceAccount\tmon\tpatch-sa\thook\nH\trbac.authorization.k8s.io/v1\tClusterRole\t\tpatch\thook\n' \
    bootstrap::_hooks_recreate mon /kc "${FIXTURE}" 2>/dev/null || fail "_hooks_recreate failed"
  [[ "$(cat "${BATS_TEST_TMPDIR}/delete.stdin"; printf .)" == '{"apiVersion":"batch/v1","kind":"Job","metadata":{"name":"patch","namespace":"mon"}}
---
{"apiVersion":"v1","kind":"ServiceAccount","metadata":{"name":"patch-sa","namespace":"mon"}}
---
{"apiVersion":"rbac.authorization.k8s.io/v1","kind":"ClusterRole","metadata":{"name":"patch"}}
.' ]] || fail "the delete got: $(cat "${BATS_TEST_TMPDIR}/delete.stdin")"
}

@test "Helm hooks: no live copy, or no hook to create again, makes no delete" {
  local _hk_manifest _hk_recreate _hk_drop _hk_run _hk_left
  bootstrap::_hooks_plan mon "${FIXTURE}" 2>/dev/null || fail "_hooks_plan failed"
  _kubectl
  HOOK_READ='H\tv1\tList\t\t\t\n' bootstrap::_hooks_recreate mon /kc "${FIXTURE}" 2> "${BATS_TEST_TMPDIR}/err" || fail "_hooks_recreate failed"
  [[ "$(grep -c ' delete ' "${BATS_TEST_TMPDIR}/argv")" == 0 ]] || fail "a delete ran: $(cat "${BATS_TEST_TMPDIR}/argv")"
  [[ ! -s "${BATS_TEST_TMPDIR}/err" ]] || fail "stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
  rm -f "${BATS_TEST_TMPDIR}/argv"
  _hk_recreate='[]'
  bootstrap::_hooks_recreate mon /kc "${FIXTURE}" || fail "_hooks_recreate failed"
  [[ ! -e "${BATS_TEST_TMPDIR}/argv" ]] || fail "kubectl ran: $(cat "${BATS_TEST_TMPDIR}/argv")"
}

@test "Helm hooks: a read that fails stops the entry, and lo does not print the kubectl message" {
  local _hk_manifest _hk_recreate _hk_drop _hk_run _hk_left
  bootstrap::_hooks_plan mon "${FIXTURE}" 2>/dev/null || fail "_hooks_plan failed"
  _kubectl
  local rc=0
  HOOK_READ_ERR='Error from server (Forbidden): jobs is forbidden: CANARY-HOOK-READ' \
    bootstrap::_hooks_recreate mon /kc "${FIXTURE}" 2> "${BATS_TEST_TMPDIR}/err" || rc=$?
  [[ "${rc}" == 1 ]] || fail "rc ${rc}"
  [[ "$(cat "${BATS_TEST_TMPDIR}/err")" == '[error] bootstrap: mon: lo cannot read the live copies of the Helm hooks (kubectl get exited 1), so it does not apply the entry' ]] \
    || fail "stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
  [[ "$(grep -c ' delete ' "${BATS_TEST_TMPDIR}/argv")" == 0 ]] || fail "a delete ran"
}

@test "Helm hooks: a read that fails only for a missing CRD loses nothing" {
  local _hk_manifest _hk_recreate _hk_drop _hk_run _hk_left
  bootstrap::_hooks_plan mon "${FIXTURE}" 2>/dev/null || fail "_hooks_plan failed"
  _kubectl
  HOOK_READ='H\tbatch/v1\tJob\tmon\tpatch\thook\n' \
    HOOK_READ_ERR='error: resource mapping not found for name: "x" namespace: "": no matches for kind "Thing"' \
    bootstrap::_hooks_recreate mon /kc "${FIXTURE}" 2> "${BATS_TEST_TMPDIR}/err" || fail "_hooks_recreate failed: $(cat "${BATS_TEST_TMPDIR}/err")"
  [[ "$(grep -c ' delete ' "${BATS_TEST_TMPDIR}/argv")" == 1 ]] || fail "no delete ran"
}

@test "Helm hooks: a delete that fails stops the entry, and lo does not print the kubectl output" {
  local _hk_manifest _hk_recreate _hk_drop _hk_run _hk_left
  bootstrap::_hooks_plan mon "${FIXTURE}" 2>/dev/null || fail "_hooks_plan failed"
  _kubectl
  local rc=0
  HOOK_READ='H\tbatch/v1\tJob\tmon\tpatch\thook\n' HOOK_DELETE_RC=1 \
    bootstrap::_hooks_recreate mon /kc "${FIXTURE}" > "${BATS_TEST_TMPDIR}/out" 2> "${BATS_TEST_TMPDIR}/err" || rc=$?
  [[ "${rc}" == 1 ]] || fail "rc ${rc}"
  [[ "$(cat "${BATS_TEST_TMPDIR}/err")" == '[error] bootstrap: mon: lo cannot delete the live copies of the Helm hooks (kubectl delete exited 1), so it does not apply the entry' ]] \
    || fail "stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
  [[ ! -s "${BATS_TEST_TMPDIR}/out" ]] || fail "stdout: $(cat "${BATS_TEST_TMPDIR}/out")"
}
