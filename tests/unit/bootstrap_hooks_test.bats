#!/usr/bin/env bats
# bootstrap_hooks_test.bats: the Helm hooks of an entry
# (bootstrap::_hook_objects, bootstrap::_hooks_plan and
# bootstrap::_hooks_recreate in libs/bootstrap). The Go twins are in
# internal/bootstrap/helmhooks.go, their tests in helmhooks_test.go: the
# fixtures below are the same. kubectl is a function of each test that
# records its calls, its argv and its stdin.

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

# A Job hook of an install, for the refusal cases.
JOB='apiVersion: batch/v1
kind: Job
metadata:
  name: patch
  namespace: mon
  annotations:
    helm.sh/hook: pre-install'

# A hook of a custom kind at v1beta1, before the Job hook.
THING="apiVersion: example.com/v1beta1
kind: Thing
metadata:
  name: t
  namespace: mon
  annotations:
    helm.sh/hook: post-install
---
${JOB}"

# The live read of the fixture: the Job is a hook, the ServiceAccount of
# the same name is not. For printf %b.
READ='H\tbatch/v1\tJob\tmon\tpatch\tu-1\t42\thook\nH\tv1\tServiceAccount\tmon\tpatch-sa\tu-2\t7\t\n'

# The messages of the failure cases.
READ_FAIL='[error] bootstrap: mon: lo cannot read the live copies of the Helm hooks (kubectl get exited 1), so it does not apply the entry'
SHAPE_FAIL='[error] bootstrap: mon: lo cannot read the live copies of the Helm hooks (the answer has an unknown shape), so it does not apply the entry'
OTHER_VERSION='[error] bootstrap: mon: Helm hook Thing mon/t: the server serves its kind at another version only, so lo cannot tell if a live copy exists and does not apply the entry'
JOB_PATH=/apis/batch/v1/namespaces/mon/jobs/patch
THING_GROUP='{"kind":"APIGroup","name":"example.com","versions":[{"groupVersion":"example.com/v1","version":"v1"}]}'
THING_V1='{"resources":[{"name":"things","kind":"Thing","namespaced":true}]}'

# _api <path> <answer>: kubectl get --raw <path> prints <answer>.
# _api_err <path> <message>: it prints <message> on stderr and exits 1.
# A path with neither answers NotFound.
_api() {
  mkdir -p "${BATS_TEST_TMPDIR}/api"
  printf '%s' "${2}" > "${BATS_TEST_TMPDIR}/api/${1//\//_}"
}
_api_err() {
  mkdir -p "${BATS_TEST_TMPDIR}/api"
  printf '%s\n' "${2}" > "${BATS_TEST_TMPDIR}/api/${1//\//_}.err"
}

# _std_api: the discovery of a cluster: the core group, batch and rbac.
_std_api() {
  _api /api/v1 '{"kind":"APIResourceList","groupVersion":"v1","resources":[{"name":"configmaps","kind":"ConfigMap","namespaced":true},{"name":"namespaces","kind":"Namespace","namespaced":false},{"name":"namespaces/status","kind":"Namespace","namespaced":false},{"name":"pods","kind":"Pod","namespaced":true},{"name":"serviceaccounts","kind":"ServiceAccount","namespaced":true},{"name":"serviceaccounts/token","kind":"TokenRequest","namespaced":true}]}'
  _api /apis/batch/v1 '{"kind":"APIResourceList","groupVersion":"batch/v1","resources":[{"name":"jobs","singularName":"job","kind":"Job","namespaced":true,"verbs":["delete"]},{"name":"jobs/status","kind":"Job","namespaced":true}]}'
  _api /apis/rbac.authorization.k8s.io/v1 '{"resources":[{"name":"clusterroles","kind":"ClusterRole","namespaced":false}]}'
}

# _kubectl: a kubectl that records each call in calls ("api <path>",
# "get", "delete <path>", "wait"), each argv (with the KUBERC that it got)
# in argv, the stdin of the read in get.stdin, of each delete in
# delete.stdin (one after the other) and of the wait in wait.stdin. get
# --raw answers as _api set it. The read prints HOOK_READ (printf %b);
# with HOOK_READ_ERR it prints that on stderr and exits 1. The delete of
# the path HOOK_DELETE_ERR_PATH prints HOOK_DELETE_ERR on stderr and exits
# 1. The wait exits HOOK_WAIT_RC (0).
_kubectl() {
  kubectl() {
    local d="${BATS_TEST_TMPDIR}" f
    printf '%s\n' "KUBERC=${KUBERC-<unset>} $*" >> "${d}/argv"
    case " $* " in
      *" get --raw "*)
        printf 'api %s\n' "${5}" >> "${d}/calls"
        f="${d}/api/${5//\//_}"
        [[ ! -e "${f}" ]] || cat "${f}"
        if [[ -e "${f}.err" ]]; then cat "${f}.err" >&2; return 1; fi
        if [[ ! -e "${f}" ]]; then
          echo 'Error from server (NotFound): the server could not find the requested resource' >&2
          return 1
        fi ;;
      *" get -f - "*)
        echo get >> "${d}/calls"
        cat > "${d}/get.stdin"
        printf '%b' "${HOOK_READ:-}"
        if [[ -n "${HOOK_READ_ERR:-}" ]]; then
          printf '%s\n' "${HOOK_READ_ERR}" >&2
          return 1
        fi ;;
      *" delete --raw "*" -f - "*)
        printf 'delete %s\n' "${5}" >> "${d}/calls"
        cat >> "${d}/delete.stdin"
        echo '{"kind":"Job","data":"CANARY-HOOK-VALUE"}'
        if [[ "${5}" == "${HOOK_DELETE_ERR_PATH:-}" ]]; then
          printf '%s\n' "${HOOK_DELETE_ERR}" >&2
          return 1
        fi ;;
      *" wait --for=delete -f - "*)
        echo wait >> "${d}/calls"
        cat > "${d}/wait.stdin"
        return "${HOOK_WAIT_RC:-0}" ;;
      *) return 9 ;;
    esac
  }
}

# _recreate <manifest>: the plan and then the recreate of <manifest> for
# the entry mon with the kubeconfig /kc, with _kubectl. rc gets the rc of
# the recreate; out and err its stdout and stderr.
_recreate() {
  local _hk_manifest _hk_recreate _hk_drop _hk_run _hk_left
  bootstrap::_hooks_plan mon "${1}" 2>/dev/null || fail "_hooks_plan failed"
  _kubectl
  rc=0
  bootstrap::_hooks_recreate mon /kc "${1}" > "${BATS_TEST_TMPDIR}/out" 2> "${BATS_TEST_TMPDIR}/err" || rc=$?
}

# _expect <rc> <calls> <end of stderr>: the result of _recreate. calls are
# joined with commas. lo printed no kubectl output.
_expect() {
  local calls err
  calls="$(paste -sd, "${BATS_TEST_TMPDIR}/calls" 2>/dev/null || true)"
  err="$(cat "${BATS_TEST_TMPDIR}/err")"
  [[ "${rc}" == "${1}" ]] || fail "rc ${rc}, not ${1}; stderr:
${err}"
  [[ "${calls}" == "${2}" ]] || fail "calls:
${calls}
want:
${2}"
  [[ "${err}" == *"${3}" ]] || fail "stderr:
${err}
want the end:
${3}"
  [[ "${err}" != *CANARY* && "${err}" != *deleted* ]] || fail "lo printed the kubectl output: ${err}"
  [[ ! -s "${BATS_TEST_TMPDIR}/out" ]] || fail "stdout: $(cat "${BATS_TEST_TMPDIR}/out")"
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

# The values are YAML in double quotes: \t, \v, \0 and \u are escapes.
@test "Helm hooks: the class of each value of helm.sh/hook" {
  local value class got
  while IFS='|' read -r value class; do
    got="$(bootstrap::_hook_objects "$(printf 'apiVersion: v1\nkind: Job\nmetadata:\n  name: x\n  annotations:\n    helm.sh/hook: "%s"\n' "${value}")" | cut -f1)"
    [[ "${got}" == "${class}" ]] || fail "'${value}' is ${got}, not ${class}"
  done <<'CASES'
pre-install|run
post-install|run
pre-upgrade|run
post-upgrade|run
test,pre-upgrade|run
pre-install, Pre-Upgrade|run
\tPOST-INSTALL \v|run
test|skip
test-success|skip
pre-delete|skip
post-delete|skip
pre-rollback|skip
post-rollback|skip
test,pre-delete,post-rollback|skip
  PRE-DELETE\t|skip
test-failure|unknown
crd-install|unknown
crd-install,post-install|unknown
pre-install,typo|unknown
pre-delete,typo|unknown
test,crd-install|unknown
,|unknown
pre-install,|unknown
pre-install-x|unknown
|unknown
pre_install|unknown
pre-install\0|unknown
 pre-delete |invalid
pre-install,é|invalid
PRE-İNSTALL|invalid
CASES
}

@test "Helm hooks: a hook of a kind that lo never deletes is kept, in any case" {
  local kind value class got
  for kind in CustomResourceDefinition Namespace PersistentVolumeClaim PersistentVolume \
    namespace NAMESPACE nameSpace customresourcedefinition persistentvolumeclaim PERSISTENTVOLUME; do
    for value in post-upgrade:kept test:skip pre-install,typo:unknown; do
      class="${value##*:}" value="${value%:*}"
      got="$(bootstrap::_hook_objects "$(printf 'apiVersion: v1\nkind: %s\nmetadata:\n  name: x\n  annotations:\n    helm.sh/hook: "%s"\n' "${kind}" "${value}")" | cut -f1)"
      [[ "${got}" == "${class}" ]] || fail "${kind} with ${value} is ${got}, not ${class}"
    done
  done
  for kind in Job Namespaces NamespaceClaim; do
    got="$(bootstrap::_hook_objects "$(printf 'apiVersion: v1\nkind: %s\nmetadata:\n  name: x\n  annotations:\n    helm.sh/hook: post-upgrade\n' "${kind}")" | cut -f1)"
    [[ "${got}" == run ]] || fail "${kind} with post-upgrade is ${got}, not run"
  done
}

@test "Helm hooks: the name of a hook is escaped" {
  got="$(bootstrap::_hook_objects "$(printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: "a\\eb\\\\c"\n  annotations:\n    helm.sh/hook: test\n')" | cut -f2)"
  [[ "${got}" == 'ConfigMap a\x1bb\\c' ]] || fail "the name is ${got}"
  got="$(bootstrap::_hook_objects $'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: n\n  annotations:\n    helm.sh/hook: [test]\n')"
  [[ -z "${got}" ]] || fail "a list value is a hook: ${got}"
  got="$(bootstrap::_hook_objects $'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: n\n  annotations:\n    1: x\n    helm.sh/hook: test\n' | cut -f1)"
  [[ "${got}" == skip ]] || fail "a key that is not a string hides the hook: ${got}"
}

@test "Helm hooks: a manifest that does not parse gets a debug line only, unless it holds the text helm.sh/hook" {
  local _hk_manifest _hk_recreate _hk_drop _hk_run _hk_left rc=0
  DEBUG=1 bootstrap::_hooks_plan mon $'a: [\n' 2> "${BATS_TEST_TMPDIR}/err" || fail "_hooks_plan failed"
  [[ "$(cat "${BATS_TEST_TMPDIR}/err")" == '[debug] bootstrap: mon: lo cannot read the objects of the manifest, so it does not look for Helm hooks' ]] \
    || fail "stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
  [[ "${_hk_manifest}" == $'a: [\n' && "${_hk_run}" == 0 && "${_hk_left}" == 0 && "${_hk_recreate}" == '[]' ]] \
    || fail "the plan changed: ${_hk_manifest} ${_hk_run} ${_hk_left} ${_hk_recreate}"
  bootstrap::_hooks_plan mon $'metadata:\n  annotations:\n    helm.sh/hook: pre-delete\n  a: [\n' 2> "${BATS_TEST_TMPDIR}/err" || rc=$?
  [[ "${rc}" == 1 ]] || fail "a manifest with helm.sh/hook that does not parse is applied"
  [[ "$(cat "${BATS_TEST_TMPDIR}/err")" == '[error] bootstrap: mon: lo cannot read the objects of the manifest, and the manifest holds the text helm.sh/hook, so lo does not apply the entry' ]] \
    || fail "stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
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
  [[ "${_hk_run}" == 2 && "${_hk_left}" == 4 ]] || fail "counts ${_hk_run} ${_hk_left}"
  [[ "${_hk_recreate}" == '["batch/v1 Job mon/patch","v1 ServiceAccount mon/patch-sa"]' ]] || fail "recreate: ${_hk_recreate}"
  [[ "${_hk_drop}" == '["batch/v1 Job mon/patch","v1 ServiceAccount mon/patch-sa","v1 Pod mon/test-conn","batch/v1 Job mon/cleanup","v1 ConfigMap mon/old","v1 ConfigMap mon/empty"]' ]] \
    || fail "drop: ${_hk_drop}"
  names="$(yq -r '.metadata.name' <<<"${_hk_manifest}" | grep -v '^---$' | paste -sd,)"
  [[ "${names}" == plain,patch,things.example.com,patch-sa,number ]] || fail "the manifest holds ${names}"
  [[ "${_hk_manifest}" == *$'\n' && "${_hk_manifest}" != *$'\n\n' ]] || fail "the manifest does not end with one line break"
  want='[debug] bootstrap: mon: Helm hook Job mon/patch: lo creates it again at each apply
[debug] bootstrap: mon: Helm hook Pod mon/test-conn: left out (lo does not run test, delete and rollback hooks)
[debug] bootstrap: mon: Helm hook Job mon/cleanup: left out (lo does not run test, delete and rollback hooks)
[warn] bootstrap: mon: Helm hook ConfigMap mon/old: Helm does not know one of its events, so lo leaves the hook out, as Helm does
[warn] bootstrap: mon: Helm hook CustomResourceDefinition things.example.com: lo never deletes an object of this kind, so it applies the object in place
[debug] bootstrap: mon: Helm hook ServiceAccount mon/patch-sa: lo creates it again at each apply
[warn] bootstrap: mon: Helm hook ConfigMap mon/empty: Helm does not know one of its events, so lo leaves the hook out, as Helm does'
  [[ "$(cat "${BATS_TEST_TMPDIR}/err")" == "${want}" ]] || fail "stderr:
$(cat "${BATS_TEST_TMPDIR}/err")"
}

# The twin of TestPlanHooksRefusals: each case is "<name>|<rc>|<stderr>"
# and the manifest after it, up to a line "==".
@test "Helm hooks: the plan refuses a List with a hook, a value that is not ASCII, and two objects with one identity next to a hook" {
  local _hk_manifest _hk_recreate _hk_drop _hk_run _hk_left name want_rc want_err manifest rc line
  local list_err='[error] bootstrap: mon: the manifest holds a List with a Helm hook, so lo does not apply the entry'
  local list_item=$'apiVersion: v1\nkind: List\nitems:\n- apiVersion: batch/v1\n  kind: Job\n  metadata:\n    name: cleanup\n    annotations:\n      helm.sh/hook: pre-delete\n'
  local job2=$'apiVersion: batch/v1\nkind: Job\nmetadata:\n  name: x\n  namespace: mon\nspec:\n  a: 1\n'
  local job2_other=$'apiVersion: batch/v1beta1\nkind: job\nmetadata:\n  name: x\n  namespace: mon\nspec:\n  a: 2\n'
  local test_pod=$'apiVersion: v1\nkind: Pod\nmetadata:\n  name: t\n  namespace: mon\n  annotations:\n    helm.sh/hook: test\n'
  _case() {
    name="${1}" want_rc="${2}" want_err="${3}" manifest="${4}" rc=0
    bootstrap::_hooks_plan mon "${manifest}" 2> "${BATS_TEST_TMPDIR}/err" || rc=$?
    [[ "${rc}" == "${want_rc}" ]] || fail "${name}: rc ${rc}, not ${want_rc}: $(cat "${BATS_TEST_TMPDIR}/err")"
    [[ "$(cat "${BATS_TEST_TMPDIR}/err")" == "${want_err}" ]] || fail "${name}: stderr:
$(cat "${BATS_TEST_TMPDIR}/err")
want:
${want_err}"
    [[ "${want_rc}" != 0 || "${_hk_recreate}" == '[]' ]] || fail "${name}: recreate ${_hk_recreate}"
  }
  _case "a hook on an item of a List" 1 "${list_err}" "${list_item}"
  _case "a hook on the List" 1 "${list_err}" $'apiVersion: v1\nkind: List\nmetadata:\n  annotations:\n    helm.sh/hook: pre-install\nitems: []\n'
  _case "a hook in a List of an item" 1 "${list_err}" \
    $'apiVersion: v1\nkind: List\nitems:\n- apiVersion: v1\n  kind: List\n  items:\n  - apiVersion: v1\n    kind: Namespace\n    metadata:\n      name: production\n      annotations:\n        helm.sh/hook: pre-install\n'
  _case "a hook on an item of a *List" 1 "${list_err}" \
    $'apiVersion: v1\nkind: ConfigMapList\nitems:\n- apiVersion: v1\n  kind: ConfigMap\n  metadata:\n    name: c\n    annotations:\n      helm.sh/hook: ""\n'
  _case "a List with a hook next to other hooks" 1 "${list_err}" "${JOB}"$'\n---\n'"${list_item}"
  _case "a List with no hook" 0 "" $'apiVersion: v1\nkind: List\nitems:\n- apiVersion: v1\n  kind: ConfigMap\n  metadata:\n    name: c\n'
  _case "a byte that is not ASCII" 1 \
    '[error] bootstrap: mon: Helm hook ConfigMap mon/x: the value of helm.sh/hook holds a character that is not ASCII, so lo does not apply the entry' \
    "${JOB}"$'\n---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: x\n  namespace: mon\n  annotations:\n    helm.sh/hook: "\\u00a0pre-delete\\u00a0"\n'
  _case "two objects with one identity next to a hook" 1 \
    '[error] bootstrap: mon: the manifest holds job mon/x two times, so lo does not apply the entry' \
    "${job2}---"$'\n'"${job2_other}---"$'\n'"${test_pod}"
  _case "two hooks with one identity" 1 \
    '[error] bootstrap: mon: the manifest holds Job mon/patch two times, so lo does not apply the entry' \
    "${JOB}"$'\n---\n'"${JOB}"
  _case "two objects with one identity and no hook" 0 "" "${job2}---"$'\n'"${job2_other}"
  _case "two names" 0 "" "${job2}---"$'\n'"${job2_other/name: x/name: y}---"$'\n'"${test_pod}"
  _case "a Namespace in lower case" 0 \
    '[warn] bootstrap: mon: Helm hook namespace production: lo never deletes an object of this kind, so it applies the object in place' \
    $'apiVersion: v1\nkind: namespace\nmetadata:\n  name: production\n  annotations:\n    helm.sh/hook: pre-install\n'
}

@test "Helm hooks: lo reads the API, deletes each live copy with the annotation with the preconditions of the read, waits, and names a live object without it" {
  _std_api
  HOOK_READ="${READ}" DEBUG=1 _recreate "${FIXTURE}"
  [[ "${rc}" == 0 ]] || fail "rc ${rc}: $(cat "${BATS_TEST_TMPDIR}/err")"
  local argv
  argv="$(cat "${BATS_TEST_TMPDIR}/argv")"
  [[ "${argv}" == "KUBERC=off --kubeconfig /kc get --raw /apis/batch/v1
KUBERC=off --kubeconfig /kc get --raw /api/v1
KUBERC=off --kubeconfig /kc get -f - --ignore-not-found -o go-template=${_BOOTSTRAP_HOOK_TEMPLATE}
KUBERC=off --kubeconfig /kc delete --raw ${JOB_PATH} -f -
KUBERC=off --kubeconfig /kc wait --for=delete -f - --timeout=120s" ]] || fail "argv:
${argv}"
  [[ "$(yq -r '.metadata.name' "${BATS_TEST_TMPDIR}/get.stdin" | grep -v '^---$' | paste -sd,)" == patch,patch-sa ]] \
    || fail "the read got: $(cat "${BATS_TEST_TMPDIR}/get.stdin")"
  [[ "$(cat "${BATS_TEST_TMPDIR}/delete.stdin"; printf .)" == '{"kind":"DeleteOptions","apiVersion":"v1","preconditions":{"uid":"u-1","resourceVersion":"42"},"propagationPolicy":"Background"}
.' ]] || fail "the delete got: $(cat "${BATS_TEST_TMPDIR}/delete.stdin")"
  [[ "$(cat "${BATS_TEST_TMPDIR}/wait.stdin"; printf .)" == '{"apiVersion":"batch/v1","kind":"Job","metadata":{"name":"patch","namespace":"mon"}}
.' ]] || fail "the wait got: $(cat "${BATS_TEST_TMPDIR}/wait.stdin")"
  [[ "$(cat "${BATS_TEST_TMPDIR}/err")" == '[warn] bootstrap: mon: ServiceAccount mon/patch-sa: the live object is not a Helm hook, so lo does not delete it before the apply
[debug] bootstrap: mon: Helm hook Job mon/patch: deleted, the apply creates it again' ]] || fail "stderr:
$(cat "${BATS_TEST_TMPDIR}/err")"
  [[ ! -s "${BATS_TEST_TMPDIR}/out" ]] || fail "stdout: $(cat "${BATS_TEST_TMPDIR}/out")"
}

# The stdin of the wait has no "---" line: kubectl v1.31 fails to parse a
# JSON stream with one.
@test "Helm hooks: the delete of a live copy has its path and its preconditions, and the wait gets one document for each copy" {
  _std_api
  HOOK_READ='H\tbatch/v1\tJob\tmon\tpatch\tu-1\t42\thook\nH\tv1\tServiceAccount\tmon\tpatch-sa\tu-2\t7\thook\n' _recreate "${FIXTURE}"
  _expect 0 "api /apis/batch/v1,api /api/v1,get,delete ${JOB_PATH},delete /api/v1/namespaces/mon/serviceaccounts/patch-sa,wait" ""
  [[ "$(cat "${BATS_TEST_TMPDIR}/delete.stdin"; printf .)" == '{"kind":"DeleteOptions","apiVersion":"v1","preconditions":{"uid":"u-1","resourceVersion":"42"},"propagationPolicy":"Background"}
{"kind":"DeleteOptions","apiVersion":"v1","preconditions":{"uid":"u-2","resourceVersion":"7"},"propagationPolicy":"Background"}
.' ]] || fail "the deletes got: $(cat "${BATS_TEST_TMPDIR}/delete.stdin")"
  [[ "$(cat "${BATS_TEST_TMPDIR}/wait.stdin"; printf .)" == '{"apiVersion":"batch/v1","kind":"Job","metadata":{"name":"patch","namespace":"mon"}}
{"apiVersion":"v1","kind":"ServiceAccount","metadata":{"name":"patch-sa","namespace":"mon"}}
.' ]] || fail "the wait got: $(cat "${BATS_TEST_TMPDIR}/wait.stdin")"
}

@test "Helm hooks: the delete of a cluster-scoped copy has no namespace in its path" {
  _std_api
  HOOK_READ='H\trbac.authorization.k8s.io/v1\tClusterRole\t\tsystem:patch\tu-3\t9\thook\n' \
    _recreate $'apiVersion: rbac.authorization.k8s.io/v1\nkind: ClusterRole\nmetadata:\n  name: system:patch\n  annotations:\n    helm.sh/hook: pre-install\n'
  _expect 0 "api /apis/rbac.authorization.k8s.io/v1,get,delete /apis/rbac.authorization.k8s.io/v1/clusterroles/system:patch,wait" ""
  [[ "$(cat "${BATS_TEST_TMPDIR}/wait.stdin")" == '{"apiVersion":"rbac.authorization.k8s.io/v1","kind":"ClusterRole","metadata":{"name":"system:patch"}}' ]] \
    || fail "the wait got: $(cat "${BATS_TEST_TMPDIR}/wait.stdin")"
}

@test "Helm hooks: no live copy, or no hook to create again, makes no delete" {
  _std_api
  HOOK_READ='H\tv1\tList\t\t\t\t\t\n' _recreate "${FIXTURE}"
  _expect 0 "api /apis/batch/v1,api /api/v1,get" ""
  [[ ! -s "${BATS_TEST_TMPDIR}/err" ]] || fail "stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
  rm -f "${BATS_TEST_TMPDIR}/argv" "${BATS_TEST_TMPDIR}/calls"
  local _hk_recreate='[]'
  bootstrap::_hooks_recreate mon /kc "${FIXTURE}" || fail "_hooks_recreate failed"
  [[ ! -e "${BATS_TEST_TMPDIR}/argv" ]] || fail "kubectl ran: $(cat "${BATS_TEST_TMPDIR}/argv")"
}

@test "Helm hooks: each error of the read of the live copies stops the entry before a delete" {
  local c
  for c in 'Error from server (Forbidden): jobs is forbidden: CANARY-HOOK-READ' \
    'Error from server (InternalError): Internal error occurred: failed calling webhook "CANARY-HOOK-READ"' \
    'error: resource mapping not found for name: "x" namespace: "": no matches for kind "Thing" in version "CANARY-HOOK-READ"'; do
    rm -f "${BATS_TEST_TMPDIR}/calls" "${BATS_TEST_TMPDIR}/argv"
    _std_api
    HOOK_READ="${READ}" HOOK_READ_ERR="${c}" _recreate "${FIXTURE}"
    _expect 1 "api /apis/batch/v1,api /api/v1,get" "${READ_FAIL}"
  done
}

@test "Helm hooks: a read of another shape stops the entry" {
  local c
  for c in 'H\tbatch/v1\tJob\tmon\tpatch\thook\n' 'H\tbatch/v1\tJob\tmon\t\tu-1\t42\thook\n' 'H\tv1\tList\t\t\tu-1\t\t\n' '<no value>\n'; do
    rm -f "${BATS_TEST_TMPDIR}/calls" "${BATS_TEST_TMPDIR}/argv"
    _std_api
    HOOK_READ="${c}" _recreate "${FIXTURE}"
    _expect 1 "api /apis/batch/v1,api /api/v1,get" "${SHAPE_FAIL}"
  done
}

@test "Helm hooks: a delete that fails stops the entry, and lo does not print the kubectl output" {
  _std_api
  HOOK_READ="${READ}" HOOK_DELETE_ERR_PATH="${JOB_PATH}" HOOK_DELETE_ERR='Error from server (Forbidden): CANARY-HOOK-READ' _recreate "${FIXTURE}"
  _expect 1 "api /apis/batch/v1,api /api/v1,get,delete ${JOB_PATH}" \
    '[error] bootstrap: mon: lo cannot delete the live copies of the Helm hooks (kubectl delete exited 1), so it does not apply the entry'
}

@test "Helm hooks: a precondition that fails (the live copy changed after the read) stops the entry" {
  _std_api
  HOOK_READ="${READ}" HOOK_DELETE_ERR_PATH="${JOB_PATH}" \
    HOOK_DELETE_ERR='Error from server (Conflict): Operation cannot be fulfilled on jobs.batch "patch": Precondition failed: UID in precondition: u-1, UID in object meta: CANARY-HOOK-READ' \
    _recreate "${FIXTURE}"
  _expect 1 "api /apis/batch/v1,api /api/v1,get,delete ${JOB_PATH}" \
    '[error] bootstrap: mon: Job mon/patch: the live copy changed after the read, so lo does not delete it and does not apply the entry'
}

@test "Helm hooks: lo checks all live copies before the first delete, and a precondition that fails on the second copy stops the entry with no wait" {
  _std_api
  HOOK_READ='H\tbatch/v1\tJob\tmon\tpatch\tu-1\t42\thook\nH\tv1\tServiceAccount\tmon\tpatch-sa\tu-2\t7\thook\n' \
    HOOK_DELETE_ERR_PATH=/api/v1/namespaces/mon/serviceaccounts/patch-sa HOOK_DELETE_ERR=$'Warning: x\nError from server (Conflict): Precondition failed' \
    _recreate "${FIXTURE}"
  _expect 1 "api /apis/batch/v1,api /api/v1,get,delete ${JOB_PATH},delete /api/v1/namespaces/mon/serviceaccounts/patch-sa" \
    '[error] bootstrap: mon: ServiceAccount mon/patch-sa: the live copy changed after the read, so lo does not delete it and does not apply the entry'
}

@test "Helm hooks: a wait that fails stops the entry" {
  _std_api
  HOOK_READ="${READ}" HOOK_WAIT_RC=1 _recreate "${FIXTURE}"
  _expect 1 "api /apis/batch/v1,api /api/v1,get,delete ${JOB_PATH},wait" \
    '[error] bootstrap: mon: lo cannot wait until the live copies of the Helm hooks are gone (kubectl wait exited 1), so it does not apply the entry'
}

@test "Helm hooks: a live copy that lo did not ask for stops the entry before a delete" {
  local c
  for c in "${READ}"'H\trbac.authorization.k8s.io/v1\tClusterRole\t\tpatch\tu-3\t9\thook\n|ClusterRole patch' \
    'H\tbatch/v1\tJob\tother\tpatch\tu-1\t42\thook\n|Job other/patch' \
    "${READ}"'H\tbatch/v1\tJob\tmon\tpatch\tu-9\t43\thook\n|Job mon/patch' \
    'H\tbatch/v1\tjob\tmon\tpatch\tu-1\t42\thook\n|job mon/patch' \
    'H\tbatch/v1beta1\tJob\tmon\tpatch\tu-1\t42\thook\n|Job mon/patch'; do
    rm -f "${BATS_TEST_TMPDIR}/calls" "${BATS_TEST_TMPDIR}/argv"
    _std_api
    HOOK_READ="${c%|*}" _recreate "${FIXTURE}"
    _expect 1 "api /apis/batch/v1,api /api/v1,get" "[error] bootstrap: mon: the read gave ${c##*|}, which lo did not ask for, so it does not apply the entry"
  done
}

@test "Helm hooks: the delete refuses a kind that lo never deletes, as the server gave it" {
  local _hk_recreate='["v1 namespace production"]' ns=$'apiVersion: v1\nkind: namespace\nmetadata:\n  name: production\n  annotations:\n    helm.sh/hook: pre-install\n'
  _std_api
  _kubectl
  rc=0
  HOOK_READ='H\tv1\tNamespace\t\tproduction\tu-5\t3\thook\n' \
    bootstrap::_hooks_recreate mon /kc "${ns}" > "${BATS_TEST_TMPDIR}/out" 2> "${BATS_TEST_TMPDIR}/err" || rc=$?
  _expect 1 "api /api/v1,get" '[error] bootstrap: mon: Namespace production: lo never deletes an object of this kind, so it does not apply the entry'
}

@test "Helm hooks: a live copy with a word that lo does not put into a path builds no delete" {
  _std_api
  HOOK_READ='H\tbatch/v1\tJob\tmon\ta?b\tu-1\t42\thook\n' _recreate "${JOB/name: patch/name: a?b}"
  _expect 1 "api /apis/batch/v1,get" '[error] bootstrap: mon: Job mon/a?b: lo cannot build the delete of the live copy, so it does not apply the entry'
  rm -f "${BATS_TEST_TMPDIR}/calls" "${BATS_TEST_TMPDIR}/argv"
  _std_api
  HOOK_READ='H\tbatch/v1\tJob\tmon\tpatch\t\t42\thook\n' _recreate "${JOB}"
  _expect 1 "api /apis/batch/v1,get" '[error] bootstrap: mon: Job mon/patch: lo cannot build the delete of the live copy, so it does not apply the entry'
}

@test "Helm hooks: a read of the API that fails or has an unknown shape stops the entry" {
  _std_api
  _api_err /apis/batch/v1 'Error from server (ServiceUnavailable): CANARY-HOOK-READ'
  _recreate "${FIXTURE}"
  _expect 1 "api /apis/batch/v1" '[error] bootstrap: mon: lo cannot read the API /apis/batch/v1 (kubectl get --raw exited 1), so it does not apply the entry'
  rm -rf "${BATS_TEST_TMPDIR}/calls" "${BATS_TEST_TMPDIR}/argv" "${BATS_TEST_TMPDIR}/api"
  _std_api
  _api /apis/batch/v1 '["CANARY-HOOK-VALUE"]'
  _recreate "${FIXTURE}"
  _expect 1 "api /apis/batch/v1" '[error] bootstrap: mon: lo cannot read the API /apis/batch/v1 (the answer has an unknown shape), so it does not apply the entry'
}

@test "Helm hooks: a kind that the server does not serve at any version has no live copy" {
  _std_api
  HOOK_READ='H\tbatch/v1\tJob\tmon\tpatch\tu-1\t42\thook\n' _recreate "${THING}"
  _expect 0 "api /apis/example.com/v1beta1,api /apis/example.com,api /apis/batch/v1,get,delete ${JOB_PATH},wait" ""
  [[ "$(yq -r '.metadata.name' "${BATS_TEST_TMPDIR}/get.stdin" | grep -v '^---$' | paste -sd,)" == patch ]] \
    || fail "the read got: $(cat "${BATS_TEST_TMPDIR}/get.stdin")"
}

@test "Helm hooks: a version that the server does not serve any more stops the entry" {
  _std_api
  _api /apis/example.com "${THING_GROUP}"
  _api /apis/example.com/v1 "${THING_V1}"
  HOOK_READ='H\tbatch/v1\tJob\tmon\tpatch\tu-1\t42\thook\n' _recreate "${THING}"
  _expect 1 "api /apis/example.com/v1beta1,api /apis/example.com,api /apis/example.com/v1" "${OTHER_VERSION}"
}

@test "Helm hooks: a kind at another version of a served group stops the entry, a kind at no version has no live copy" {
  _std_api
  _api /apis/example.com/v1beta1 '{"resources":[{"name":"others","kind":"Other","namespaced":true}]}'
  _api /apis/example.com '{"versions":[{"version":"v1beta1"},{"version":"v1"}]}'
  _api /apis/example.com/v1 "${THING_V1}"
  HOOK_READ='H\tbatch/v1\tJob\tmon\tpatch\tu-1\t42\thook\n' _recreate "${THING}"
  _expect 1 "api /apis/example.com/v1beta1,api /apis/example.com,api /apis/example.com/v1" "${OTHER_VERSION}"
  rm -rf "${BATS_TEST_TMPDIR}/calls" "${BATS_TEST_TMPDIR}/argv" "${BATS_TEST_TMPDIR}/api"
  _std_api
  _api /apis/example.com/v1beta1 '{"resources":[]}'
  _api /apis/example.com '{"versions":[{"version":"v1beta1"},{"version":"v1"}]}'
  _api /apis/example.com/v1 '{"resources":[{"name":"others","kind":"Other","namespaced":true}]}'
  HOOK_READ='H\tbatch/v1\tJob\tmon\tpatch\tu-1\t42\thook\n' _recreate "${THING}"
  _expect 0 "api /apis/example.com/v1beta1,api /apis/example.com,api /apis/example.com/v1,api /apis/batch/v1,get,delete ${JOB_PATH},wait" ""
}

@test "Helm hooks: a version of the group that the server does not serve stops the entry" {
  _std_api
  _api /apis/example.com "${THING_GROUP}"
  HOOK_READ='H\tbatch/v1\tJob\tmon\tpatch\tu-1\t42\thook\n' _recreate "${THING}"
  _expect 1 "api /apis/example.com/v1beta1,api /apis/example.com,api /apis/example.com/v1" \
    '[error] bootstrap: mon: lo cannot read the API /apis/example.com/v1 (the server does not serve it), so it does not apply the entry'
}
