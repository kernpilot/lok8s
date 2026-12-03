#!/usr/bin/env bats
# bootstrap_hooks_test.bats: the Helm hooks of an entry
# (bootstrap::_hook_objects, bootstrap::_hooks_plan,
# bootstrap::_hooks_recreate and their helpers in libs/bootstrap). The Go
# twins are in internal/bootstrap/helmhooks.go, their tests in
# helmhooks_test.go: the fixtures below are the same, and the class cases
# come from one file (tests/fixtures/helm-hook-classes.txt). kubectl is a
# function of each test that records its calls, its argv and its stdin.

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
  unset DEBUG _BS_SCHED_DIR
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
data:
  k: v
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

# A Role hook at rbac v1beta1 (Kubernetes 1.22 does not serve it any more),
# before the Job hook: its read of the API goes on to the group.
ROLE="apiVersion: rbac.authorization.k8s.io/v1beta1
kind: Role
metadata:
  name: t
  namespace: mon
  annotations:
    helm.sh/hook: post-install
---
${JOB}"

# The live read of the fixture: the Job is a hook, the ServiceAccount of
# the same name is not. READ_TWO: both are hooks. For printf %b.
READ='H\tbatch/v1\tJob\tmon\tpatch\tu-1\t42\thook\nH\tv1\tServiceAccount\tmon\tpatch-sa\tu-2\t7\t\n'
READ_TWO='H\tbatch/v1\tJob\tmon\tpatch\tu-1\t42\thook\nH\tv1\tServiceAccount\tmon\tpatch-sa\tu-2\t7\thook\n'
READ_JOB='H\tbatch/v1\tJob\tmon\tpatch\tu-1\t42\thook\n'

# The messages of the failure cases.
READ_FAIL='[error] bootstrap: mon: lo cannot read the live copies of the Helm hooks (kubectl get exited 1), so it does not apply the entry'
SHAPE_FAIL='[error] bootstrap: mon: lo cannot read the live copies of the Helm hooks (the answer has an unknown shape), so it does not apply the entry'
OTHER_VERSION='[error] bootstrap: mon: Helm hook Role mon/t: the server serves its kind at another version only, so lo cannot tell if a live copy exists and does not apply the entry'
KEPT_WARN='lo does not delete an object of this kind, so it applies the hook in place'
JOB_PATH=/apis/batch/v1/namespaces/mon/jobs/patch
SA_PATH=/api/v1/namespaces/mon/serviceaccounts/patch-sa
RBAC=rbac.authorization.k8s.io
ROLE_GROUP='{"kind":"APIGroup","name":"rbac.authorization.k8s.io","versions":[{"groupVersion":"rbac.authorization.k8s.io/v1","version":"v1"}]}'
ROLE_GROUP2='{"kind":"APIGroup","name":"rbac.authorization.k8s.io","versions":[{"groupVersion":"rbac.authorization.k8s.io/v1beta1","version":"v1beta1"},{"groupVersion":"rbac.authorization.k8s.io/v1","version":"v1"}]}'
ROLE_V1='{"groupVersion":"rbac.authorization.k8s.io/v1","resources":[{"name":"roles","kind":"Role","namespaced":true}]}'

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

# _std_api: the discovery of a cluster (the twin of hookStdAPI): the core
# group, batch, apps, apiextensions and rbac.
_std_api() {
  _api /api/v1 '{"kind":"APIResourceList","groupVersion":"v1","resources":[{"name":"configmaps","kind":"ConfigMap","namespaced":true},{"name":"namespaces","kind":"Namespace","namespaced":false},{"name":"namespaces/status","kind":"Namespace","namespaced":false},{"name":"pods","kind":"Pod","namespaced":true},{"name":"persistentvolumeclaims","kind":"PersistentVolumeClaim","namespaced":true},{"name":"persistentvolumes","kind":"PersistentVolume","namespaced":false},{"name":"serviceaccounts","kind":"ServiceAccount","namespaced":true},{"name":"serviceaccounts/token","kind":"TokenRequest","namespaced":true}]}'
  _api /apis/batch/v1 '{"kind":"APIResourceList","groupVersion":"batch/v1","resources":[{"name":"jobs","singularName":"job","kind":"Job","namespaced":true,"verbs":["delete"]},{"name":"jobs/status","kind":"Job","namespaced":true}]}'
  _api /apis/apps/v1 '{"kind":"APIResourceList","groupVersion":"apps/v1","resources":[{"name":"statefulsets","kind":"StatefulSet","namespaced":true}]}'
  _api /apis/apiextensions.k8s.io/v1 '{"kind":"APIResourceList","groupVersion":"apiextensions.k8s.io/v1","resources":[{"name":"customresourcedefinitions","kind":"CustomResourceDefinition","namespaced":false}]}'
  _api /apis/rbac.authorization.k8s.io/v1 '{"kind":"APIResourceList","groupVersion":"rbac.authorization.k8s.io/v1","resources":[{"name":"clusterroles","kind":"ClusterRole","namespaced":false}]}'
}

# _kubectl: a kubectl that records each call in calls ("api <path>",
# "get", "delete <path>", "wait"), each argv (with the KUBERC that it got)
# in argv, the stdin of the read in get.stdin, of each delete in
# delete.stdin (one after the other) and of the wait in wait.stdin. get
# --raw answers as _api set it. The read prints the lines of HOOK_READ
# (printf %b) whose copy is not in deleted; with HOOK_READ_ERR it prints
# that on stderr and exits 1. A delete must have the args "-f -" and a
# DeleteOptions with the preconditions uid and resourceVersion and the
# policy Background on stdin, else it touches bad_delete and exits 9. The
# delete of the path HOOK_DELETE_ERR_PATH prints HOOK_DELETE_ERR on stderr
# and exits 1; another delete works. A path that a delete deleted (also at
# a NotFound) goes to deleted: the copy stays gone for the next read. The
# wait exits HOOK_WAIT_RC (0). At the call HOOK_CANCEL_AT, kubectl removes
# the dir _BS_SCHED_DIR (the cancel of the scheduler).
_kubectl() {
  kubectl() {
    local d="${BATS_TEST_TMPDIR}" call
    printf '%s\n' "KUBERC=${KUBERC-<unset>} $*" >> "${d}/argv"
    case " $* " in
      *" get --raw "*) call="api ${5}" ;;
      *" get -f - "*) call=get ;;
      *" delete --raw "*) call="delete ${5}" ;;
      *" wait --for=delete -f - "*) call=wait ;;
      *) return 9 ;;
    esac
    printf '%s\n' "${call}" >> "${d}/calls"
    [[ -z "${HOOK_CANCEL_AT:-}" || "${call}" != "${HOOK_CANCEL_AT}" ]] || rm -rf -- "${_BS_SCHED_DIR:?}"
    case "${call}" in
      api*)
        local f="${d}/api/${5//\//_}"
        [[ ! -e "${f}" ]] || cat "${f}"
        if [[ -e "${f}.err" ]]; then cat "${f}.err" >&2; return 1; fi
        if [[ ! -e "${f}" ]]; then
          echo 'Error from server (NotFound): the server could not find the requested resource' >&2
          return 1
        fi ;;
      get)
        cat > "${d}/get.stdin"
        if [[ -s "${d}/deleted" ]]; then
          printf '%b' "${HOOK_READ:-}" | awk -F'\t' -v del="${d}/deleted" '
            BEGIN { while ((getline l < del) > 0) gone[l] = 1 }
            NF == 8 && $5 != "" {
              p = (index($2, "/") ? "/apis/" : "/api/") $2
              if ($4 != "") p = p "/namespaces/" $4
              if ((p "/" tolower($3) "s/" $5) in gone) next
            }
            { print }'
        else
          printf '%b' "${HOOK_READ:-}"
        fi
        if [[ -n "${HOOK_READ_ERR:-}" ]]; then
          printf '%s\n' "${HOOK_READ_ERR}" >&2
          return 1
        fi ;;
      delete*)
        cat > "${d}/delete.one"
        cat "${d}/delete.one" >> "${d}/delete.stdin"
        if [[ $# != 7 || "${6}" != -f || "${7}" != - ]] || ! jq -e '.kind == "DeleteOptions" and .apiVersion == "v1"
            and (.preconditions.uid | type == "string" and length > 0)
            and (.preconditions.resourceVersion | type == "string" and length > 0)
            and .propagationPolicy == "Background"' "${d}/delete.one" >/dev/null 2>&1; then
          touch "${d}/bad_delete"
          echo 'the fake: no DeleteOptions with the preconditions on stdin' >&2
          return 9
        fi
        echo '{"kind":"Job","data":"CANARY-HOOK-VALUE"}'
        if [[ "${5}" == "${HOOK_DELETE_ERR_PATH:-}" ]]; then
          [[ "${HOOK_DELETE_ERR}" != *"(NotFound)"* ]] || printf '%s\n' "${5}" >> "${d}/deleted"
          printf '%s\n' "${HOOK_DELETE_ERR}" >&2
          return 1
        fi
        printf '%s\n' "${5}" >> "${d}/deleted" ;;
      wait)
        cat > "${d}/wait.stdin"
        return "${HOOK_WAIT_RC:-0}" ;;
    esac
  }
}

# _recreate <manifest>: the plan and then the recreate of <manifest> for
# the entry mon with the kubeconfig /kc, with _kubectl. rc gets the rc of
# the recreate; out and err its stdout and stderr; gone the copies that
# are gone (_hk_gone), joined with commas.
_recreate() {
  local _hk_manifest _hk_recreate _hk_drop _hk_run _hk_left
  local -a _hk_gone=()
  bootstrap::_hooks_plan mon "${1}" 2>/dev/null || fail "_hooks_plan failed"
  _kubectl
  rc=0
  bootstrap::_hooks_recreate mon /kc "${1}" > "${BATS_TEST_TMPDIR}/out" 2> "${BATS_TEST_TMPDIR}/err" || rc=$?
  ( IFS=,; printf '%s' "${_hk_gone[*]-}" ) > "${BATS_TEST_TMPDIR}/gone"
}

# _again: a new run against the same fake: the calls, the argv and the
# stdins go, the deleted copies stay deleted.
_again() {
  rm -f "${BATS_TEST_TMPDIR}"/{calls,argv,gone,get.stdin,delete.stdin,wait.stdin}
}

# _expect <rc> <calls> <end of stderr> [<gone>]: the result of _recreate.
# calls and gone are joined with commas; gone is empty when not given. lo
# printed no kubectl output, and each delete had its DeleteOptions.
_expect() {
  local calls err gone
  calls="$(paste -sd, "${BATS_TEST_TMPDIR}/calls" 2>/dev/null || true)"
  err="$(cat "${BATS_TEST_TMPDIR}/err")"
  gone="$(cat "${BATS_TEST_TMPDIR}/gone" 2>/dev/null || true)"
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
  [[ "${gone}" == "${4:-}" ]] || fail "gone: ${gone}, not ${4:-}"
  [[ "${err}" != *CANARY* && "${err}" != *deleted* ]] || fail "lo printed the kubectl output: ${err}"
  [[ ! -s "${BATS_TEST_TMPDIR}/out" ]] || fail "stdout: $(cat "${BATS_TEST_TMPDIR}/out")"
  [[ ! -e "${BATS_TEST_TMPDIR}/bad_delete" ]] || fail "a delete came with no DeleteOptions on stdin"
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

# The values are YAML in double quotes: \t, \v, \0 and \u are escapes. The
# cases are the cases of the Go test (TestClassifyHook).
@test "Helm hooks: the class of each value of helm.sh/hook" {
  local line value class got n=0
  while IFS= read -r line; do
    [[ "${line}" != '#'* ]] || continue
    value="${line%|*}" class="${line##*|}" n=$(( n + 1 ))
    got="$(bootstrap::_hook_objects "$(printf 'apiVersion: batch/v1\nkind: Job\nmetadata:\n  name: x\n  annotations:\n    helm.sh/hook: "%s"\n' "${value}")" | cut -f1)"
    [[ "${got}" == "${class}" ]] || fail "'${value}' is ${got}, not ${class}"
  done < "${_PROJECT_ROOT}/tests/fixtures/helm-hook-classes.txt"
  [[ "${n}" == 30 ]] || fail "${n} class cases"
}

# The twin of TestClassifyHookDeletableKinds.
@test "Helm hooks: lo deletes only the kinds of its list, in any case" {
  local gk av kind value class got
  for gk in v1:Pod v1:pod v1:ServiceAccount v1:SERVICEACCOUNT v1:ConfigMap v1:Secret batch/v1:Job batch/v1:JOB \
    "${RBAC}/v1:Role" "${RBAC}/v1:RoleBinding" "${RBAC}/v1:ClusterRole" "${RBAC}/v1:clusterrolebinding"; do
    for value in post-upgrade:run test:skip pre-install,typo:unknown; do
      av="${gk%:*}" kind="${gk##*:}" class="${value##*:}" value="${value%:*}"
      got="$(bootstrap::_hook_objects "$(printf 'apiVersion: %s\nkind: %s\nmetadata:\n  name: x\n  annotations:\n    helm.sh/hook: "%s"\n' "${av}" "${kind}" "${value}")" | cut -f1)"
      [[ "${got}" == "${class}" ]] || fail "${av} ${kind} with ${value} is ${got}, not ${class}"
    done
  done
  for gk in apiextensions.k8s.io/v1:CustomResourceDefinition v1:Namespace v1:namespace v1:NAMESPACE \
    v1:PersistentVolumeClaim v1:persistentvolume apps/v1:StatefulSet apps/v1:Deployment v1:Service batch/v1:CronJob \
    v1:Job example.com/v1:Job batch.example.com/v1:Job Batch/v1:Job "${RBAC}/v1:Pod" v1:Pods v1:ConfigMapList; do
    for value in post-upgrade:kept test:skip pre-install,typo:unknown; do
      av="${gk%:*}" kind="${gk##*:}" class="${value##*:}" value="${value%:*}"
      got="$(bootstrap::_hook_objects "$(printf 'apiVersion: %s\nkind: %s\nmetadata:\n  name: x\n  annotations:\n    helm.sh/hook: "%s"\n' "${av}" "${kind}" "${value}")" | cut -f1)"
      [[ "${got}" == "${class}" ]] || fail "${av} ${kind} with ${value} is ${got}, not ${class}"
    done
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
  local _hk_manifest _hk_recreate _hk_drop _hk_run _hk_left names want n kept render
  DEBUG=1 bootstrap::_hooks_plan mon "${FIXTURE}" 2> "${BATS_TEST_TMPDIR}/err" || fail "_hooks_plan failed"
  [[ "${_hk_run}" == 2 && "${_hk_left}" == 4 ]] || fail "counts ${_hk_run} ${_hk_left}"
  [[ "${_hk_recreate}" == '["batch/v1 Job mon/patch","v1 ServiceAccount mon/patch-sa"]' ]] || fail "recreate: ${_hk_recreate}"
  [[ "${_hk_drop}" == '["batch/v1 Job mon/patch","v1 ServiceAccount mon/patch-sa","v1 Pod mon/test-conn","batch/v1 Job mon/cleanup","v1 ConfigMap mon/old","v1 ConfigMap mon/empty"]' ]] \
    || fail "drop: ${_hk_drop}"
  names="$(yq -r '.metadata.name' <<<"${_hk_manifest}" | grep -v '^---$' | paste -sd,)"
  [[ "${names}" == plain,patch,things.example.com,patch-sa,number ]] || fail "the manifest holds ${names}"
  [[ "${_hk_manifest}" == *$'\n' && "${_hk_manifest}" != *$'\n\n' ]] || fail "the manifest does not end with one line break"
  # The objects that the plan keeps have the content of the render.
  for n in plain patch things.example.com patch-sa number; do
    kept="$(yq -o=json -I=0 "select(.metadata.name == \"${n}\")" <<<"${_hk_manifest}")"
    render="$(yq -o=json -I=0 "select(.metadata.name == \"${n}\")" <<<"${FIXTURE}")"
    [[ -n "${kept}" && "${kept}" == "${render}" ]] || fail "${n} changed: ${kept}
the render: ${render}"
  done
  [[ "${_hk_manifest}" == *'restartPolicy: OnFailure'* && "${_hk_manifest}" == *'k: v'* ]] || fail "the spec or the data is gone: ${_hk_manifest}"
  want="[debug] bootstrap: mon: Helm hook Job mon/patch: lo creates it again at each apply
[debug] bootstrap: mon: Helm hook Pod mon/test-conn: left out (lo does not run test, delete and rollback hooks)
[debug] bootstrap: mon: Helm hook Job mon/cleanup: left out (lo does not run test, delete and rollback hooks)
[warn] bootstrap: mon: Helm hook ConfigMap mon/old: Helm does not know one of its events, so lo leaves the hook out, as Helm does
[warn] bootstrap: mon: Helm hook CustomResourceDefinition things.example.com: ${KEPT_WARN}
[debug] bootstrap: mon: Helm hook ServiceAccount mon/patch-sa: lo creates it again at each apply
[warn] bootstrap: mon: Helm hook ConfigMap mon/empty: Helm does not know one of its events, so lo leaves the hook out, as Helm does"
  [[ "$(cat "${BATS_TEST_TMPDIR}/err")" == "${want}" ]] || fail "stderr:
$(cat "${BATS_TEST_TMPDIR}/err")"
  local _hk_run=2 _hk_left=4
  bootstrap::_hooks_counts mon 2> "${BATS_TEST_TMPDIR}/err"
  [[ "$(cat "${BATS_TEST_TMPDIR}/err")" == 'bootstrap: mon: Helm hooks: 2 re-created, 4 left out' ]] || fail "counts: $(cat "${BATS_TEST_TMPDIR}/err")"
  _hk_run=0 _hk_left=0
  bootstrap::_hooks_counts mon 2> "${BATS_TEST_TMPDIR}/err"
  [[ ! -s "${BATS_TEST_TMPDIR}/err" ]] || fail "counts with no hook: $(cat "${BATS_TEST_TMPDIR}/err")"
}

# The twin of TestPlanHooksRefusals.
@test "Helm hooks: the plan refuses a List next to a hook, a value that is not ASCII, and two objects with one identity next to a hook" {
  local _hk_manifest _hk_recreate _hk_drop _hk_run _hk_left name want_rc want_err manifest rc line
  local list_err='[error] bootstrap: mon: the manifest holds a List and a Helm hook, so lo does not apply the entry'
  local list_item=$'apiVersion: v1\nkind: List\nitems:\n- apiVersion: batch/v1\n  kind: Job\n  metadata:\n    name: cleanup\n    annotations:\n      helm.sh/hook: pre-delete\n'
  local list_plain=$'apiVersion: v1\nkind: List\nitems:\n- apiVersion: v1\n  kind: ConfigMap\n  metadata:\n    name: c\n'
  local job2=$'apiVersion: batch/v1\nkind: Job\nmetadata:\n  name: x\n  namespace: mon\nspec:\n  a: 1\n'
  local job2_other=$'apiVersion: batch/v1beta1\nkind: job\nmetadata:\n  name: x\n  namespace: mon\nspec:\n  a: 2\n'
  local job_no_ns=$'apiVersion: batch/v1\nkind: Job\nmetadata:\n  name: patch\nspec:\n  a: 3\n'
  local job_other_ns=$'apiVersion: batch/v1\nkind: Job\nmetadata:\n  name: patch\n  namespace: other\n'
  local job_other_group=$'apiVersion: example.com/v1\nkind: Job\nmetadata:\n  name: patch\n  namespace: mon\n'
  local test_pod=$'apiVersion: v1\nkind: Pod\nmetadata:\n  name: t\n  namespace: mon\n  annotations:\n    helm.sh/hook: test\n'
  local crole=$'apiVersion: rbac.authorization.k8s.io/v1\nkind: ClusterRole\nmetadata:\n  name: r\n  annotations:\n    helm.sh/hook: pre-install\n'
  _case() {
    name="${1}" want_rc="${2}" want_err="${3}" manifest="${4}" rc=0
    bootstrap::_hooks_plan mon "${manifest}" 2> "${BATS_TEST_TMPDIR}/err" || rc=$?
    [[ "${rc}" == "${want_rc}" ]] || fail "${name}: rc ${rc}, not ${want_rc}: $(cat "${BATS_TEST_TMPDIR}/err")"
    [[ "$(cat "${BATS_TEST_TMPDIR}/err")" == "${want_err}" ]] || fail "${name}: stderr:
$(cat "${BATS_TEST_TMPDIR}/err")
want:
${want_err}"
    [[ "${want_rc}" != 0 || "${_hk_recreate}" == '[]' || "${name}" != 'a '* ]] || fail "${name}: recreate ${_hk_recreate}"
  }
  _case "a hook on an item of a List" 1 "${list_err}" "${list_item}"
  _case "a hook on the List" 1 "${list_err}" $'apiVersion: v1\nkind: List\nmetadata:\n  annotations:\n    helm.sh/hook: pre-install\nitems: []\n'
  _case "a hook in a List of an item" 1 "${list_err}" \
    $'apiVersion: v1\nkind: List\nitems:\n- apiVersion: v1\n  kind: List\n  items:\n  - apiVersion: v1\n    kind: Namespace\n    metadata:\n      name: production\n      annotations:\n        helm.sh/hook: pre-install\n'
  _case "a hook on an item of a *List" 1 "${list_err}" \
    $'apiVersion: v1\nkind: ConfigMapList\nitems:\n- apiVersion: v1\n  kind: ConfigMap\n  metadata:\n    name: c\n    annotations:\n      helm.sh/hook: ""\n'
  _case "a List with a hook next to other hooks" 1 "${list_err}" "${JOB}"$'\n---\n'"${list_item}"
  _case "a List with no hook next to a hook" 1 "${list_err}" "${JOB}"$'\n---\n'"${list_plain}"
  _case "a hook next to a List with no hook" 1 "${list_err}" "${list_plain}---"$'\n'"${test_pod}"
  _case "a List with no hook" 0 "" "${list_plain}"
  _case "a byte that is not ASCII" 1 \
    '[error] bootstrap: mon: Helm hook ConfigMap mon/x: the value of helm.sh/hook holds a character that is not ASCII, so lo does not apply the entry' \
    "${JOB}"$'\n---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: x\n  namespace: mon\n  annotations:\n    helm.sh/hook: "\\u00a0pre-delete\\u00a0"\n'
  _case "two objects with one identity next to a hook" 1 \
    '[error] bootstrap: mon: the manifest holds job mon/x two times, so lo does not apply the entry' \
    "${job2}---"$'\n'"${job2_other}---"$'\n'"${test_pod}"
  _case "two hooks with one identity" 1 \
    '[error] bootstrap: mon: the manifest holds Job mon/patch two times, so lo does not apply the entry' \
    "${JOB}"$'\n---\n'"${JOB}"
  _case "a hook and the same object with no namespace" 1 \
    '[error] bootstrap: mon: the manifest holds Job patch two times, so lo does not apply the entry' \
    "${JOB}"$'\n---\n'"${job_no_ns}"
  _case "an object with no namespace and the same hook" 1 \
    '[error] bootstrap: mon: the manifest holds Job mon/patch two times, so lo does not apply the entry' \
    "${job_no_ns}---"$'\n'"${JOB}"
  _case "two cluster-scoped hooks with one name" 1 \
    '[error] bootstrap: mon: the manifest holds ClusterRole r two times, so lo does not apply the entry' \
    "${crole}---"$'\n'"${crole}"
  _case "one name in two namespaces" 0 "" "${JOB}"$'\n---\n'"${job_other_ns}"
  _case "one name and kind in two groups" 0 "" "${JOB}"$'\n---\n'"${job_other_group}"
  _case "two objects with one identity and no hook" 0 "" "${job2}---"$'\n'"${job2_other}"
  _case "two names" 0 "" "${job2}---"$'\n'"${job2_other/name: x/name: y}---"$'\n'"${test_pod}"
  _case "a Namespace in lower case" 0 \
    "[warn] bootstrap: mon: Helm hook namespace production: ${KEPT_WARN}" \
    $'apiVersion: v1\nkind: namespace\nmetadata:\n  name: production\n  annotations:\n    helm.sh/hook: pre-install\n'
  _case "a StatefulSet" 0 \
    "[warn] bootstrap: mon: Helm hook StatefulSet mon/db: ${KEPT_WARN}" \
    $'apiVersion: apps/v1\nkind: StatefulSet\nmetadata:\n  name: db\n  namespace: mon\n  annotations:\n    helm.sh/hook: post-upgrade\n'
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
[debug] bootstrap: mon: Helm hook Job mon/patch: gone, the apply creates it again' ]] || fail "stderr:
$(cat "${BATS_TEST_TMPDIR}/err")"
  [[ "$(cat "${BATS_TEST_TMPDIR}/gone")" == 'Job mon/patch' ]] || fail "gone: $(cat "${BATS_TEST_TMPDIR}/gone")"
  [[ ! -s "${BATS_TEST_TMPDIR}/out" && ! -e "${BATS_TEST_TMPDIR}/bad_delete" ]] || fail "stdout: $(cat "${BATS_TEST_TMPDIR}/out")"
}

# The stdin of the wait has no "---" line: kubectl v1.31 fails to parse a
# JSON stream with one.
@test "Helm hooks: the delete of a live copy has its path and its preconditions, and the wait gets one document for each copy" {
  _std_api
  HOOK_READ="${READ_TWO}" _recreate "${FIXTURE}"
  _expect 0 "api /apis/batch/v1,api /api/v1,get,delete ${JOB_PATH},delete ${SA_PATH},wait" "" "Job mon/patch,ServiceAccount mon/patch-sa"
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
  _expect 0 "api /apis/rbac.authorization.k8s.io/v1,get,delete /apis/rbac.authorization.k8s.io/v1/clusterroles/system:patch,wait" "" "ClusterRole system:patch"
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
    _again
    _std_api
    HOOK_READ="${READ}" HOOK_READ_ERR="${c}" _recreate "${FIXTURE}"
    _expect 1 "api /apis/batch/v1,api /api/v1,get" "${READ_FAIL}"
  done
}

@test "Helm hooks: a read of another shape stops the entry" {
  local c
  for c in 'H\tbatch/v1\tJob\tmon\tpatch\thook\n' 'H\tbatch/v1\tJob\tmon\t\tu-1\t42\thook\n' 'H\tv1\tList\t\t\tu-1\t\t\n' '<no value>\n'; do
    _again
    _std_api
    HOOK_READ="${c}" _recreate "${FIXTURE}"
    _expect 1 "api /apis/batch/v1,api /api/v1,get" "${SHAPE_FAIL}"
  done
}

@test "Helm hooks: a delete that fails stops the entry, and lo does not print the kubectl output" {
  local c
  for c in 'Error from server (Forbidden): CANARY-HOOK-READ' $'Error from server (NotFound): x\nerror: CANARY-HOOK-READ'; do
    _again
    _std_api
    HOOK_READ="${READ}" HOOK_DELETE_ERR_PATH="${JOB_PATH}" HOOK_DELETE_ERR="${c}" _recreate "${FIXTURE}"
    _expect 1 "api /apis/batch/v1,api /api/v1,get,delete ${JOB_PATH}" \
      '[error] bootstrap: mon: lo cannot delete the live copies of the Helm hooks (kubectl delete exited 1), so it does not apply the entry'
  done
}

# The twin of TestApplyOneDeleteNotFoundGoesOn.
@test "Helm hooks: a delete that finds the copy gone goes on" {
  _std_api
  HOOK_READ="${READ_TWO}" HOOK_DELETE_ERR_PATH="${JOB_PATH}" HOOK_DELETE_ERR=$'Warning: x\nError from server (NotFound): jobs.batch "patch" not found' \
    DEBUG=1 _recreate "${FIXTURE}"
  _expect 0 "api /apis/batch/v1,api /api/v1,get,delete ${JOB_PATH},delete ${SA_PATH},wait" \
    '[debug] bootstrap: mon: Helm hook ServiceAccount mon/patch-sa: gone, the apply creates it again' "Job mon/patch,ServiceAccount mon/patch-sa"
  [[ "$(cat "${BATS_TEST_TMPDIR}/err")" == *'[debug] bootstrap: mon: Helm hook Job mon/patch: the live copy was gone at the delete'* ]] \
    || fail "stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
  [[ "$(cat "${BATS_TEST_TMPDIR}/err")" != *'[error]'* ]] || fail "stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
  [[ "$(cat "${BATS_TEST_TMPDIR}/wait.stdin"; printf .)" == '{"apiVersion":"batch/v1","kind":"Job","metadata":{"name":"patch","namespace":"mon"}}
{"apiVersion":"v1","kind":"ServiceAccount","metadata":{"name":"patch-sa","namespace":"mon"}}
.' ]] || fail "the wait got: $(cat "${BATS_TEST_TMPDIR}/wait.stdin")"
}

@test "Helm hooks: a precondition that fails (the live copy changed after the read) stops the entry" {
  _std_api
  HOOK_READ="${READ}" HOOK_DELETE_ERR_PATH="${JOB_PATH}" \
    HOOK_DELETE_ERR='Error from server (Conflict): Operation cannot be fulfilled on jobs.batch "patch": Precondition failed: UID in precondition: u-1, UID in object meta: CANARY-HOOK-READ' \
    _recreate "${FIXTURE}"
  _expect 1 "api /apis/batch/v1,api /api/v1,get,delete ${JOB_PATH}" \
    '[error] bootstrap: mon: Job mon/patch: the live copy changed after the read, so lo does not delete it and does not apply the entry'
}

# The twin of TestApplyOneTwoDeletesAndARunAgain: the fake keeps the first
# copy gone.
@test "Helm hooks: lo checks all live copies before the first delete, a precondition that fails on the second copy stops the entry with no wait, and a new run deletes the rest" {
  _std_api
  HOOK_READ="${READ_TWO}" HOOK_DELETE_ERR_PATH="${SA_PATH}" HOOK_DELETE_ERR=$'Warning: x\nError from server (Conflict): Precondition failed' \
    _recreate "${FIXTURE}"
  _expect 1 "api /apis/batch/v1,api /api/v1,get,delete ${JOB_PATH},delete ${SA_PATH}" \
    '[error] bootstrap: mon: ServiceAccount mon/patch-sa: the live copy changed after the read, so lo does not delete it and does not apply the entry' \
    "Job mon/patch"
  [[ "$(cat "${BATS_TEST_TMPDIR}/deleted")" == "${JOB_PATH}" ]] || fail "deleted: $(cat "${BATS_TEST_TMPDIR}/deleted")"
  local -a _hk_gone=("Job mon/patch")
  bootstrap::_hooks_gone mon 2> "${BATS_TEST_TMPDIR}/err"
  [[ "$(cat "${BATS_TEST_TMPDIR}/err")" == '[error] bootstrap: mon: the live copies of the Helm hooks Job mon/patch are gone and lo did not create them again: run the entry again to create them' ]] \
    || fail "the gone line: $(cat "${BATS_TEST_TMPDIR}/err")"
  _again
  HOOK_READ="${READ_TWO}" _recreate "${FIXTURE}"
  _expect 0 "api /apis/batch/v1,api /api/v1,get,delete ${SA_PATH},wait" "" "ServiceAccount mon/patch-sa"
  [[ "$(cat "${BATS_TEST_TMPDIR}/wait.stdin")" == '{"apiVersion":"v1","kind":"ServiceAccount","metadata":{"name":"patch-sa","namespace":"mon"}}' ]] \
    || fail "the wait got: $(cat "${BATS_TEST_TMPDIR}/wait.stdin")"
}

@test "Helm hooks: a wait that fails stops the entry" {
  _std_api
  HOOK_READ="${READ}" HOOK_WAIT_RC=1 _recreate "${FIXTURE}"
  _expect 1 "api /apis/batch/v1,api /api/v1,get,delete ${JOB_PATH},wait" \
    '[error] bootstrap: mon: lo cannot wait until the live copies of the Helm hooks are gone (kubectl wait exited 1), so it does not apply the entry' \
    "Job mon/patch"
}

@test "Helm hooks: the line of the copies that are gone names each copy, and no line when none is gone" {
  local -a _hk_gone=()
  bootstrap::_hooks_gone mon 2> "${BATS_TEST_TMPDIR}/err"
  [[ ! -s "${BATS_TEST_TMPDIR}/err" ]] || fail "stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
  _hk_gone=("Job mon/patch" "ServiceAccount mon/patch-sa")
  bootstrap::_hooks_gone mon 2> "${BATS_TEST_TMPDIR}/err"
  [[ "$(cat "${BATS_TEST_TMPDIR}/err")" == '[error] bootstrap: mon: the live copies of the Helm hooks Job mon/patch, ServiceAccount mon/patch-sa are gone and lo did not create them again: run the entry again to create them' ]] \
    || fail "stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
}

@test "Helm hooks: --skip-client-side-owned takes the objects that it leaves out out of the hooks that lo creates again" {
  local _hk_recreate='["batch/v1 Job mon/patch","v1 ServiceAccount mon/patch-sa"]' _hk_run=2
  local _csa_dropped='["batch/v1 Job mon/patch","v1 ConfigMap mon/plain"]'
  bootstrap::_hooks_keep mon || fail "_hooks_keep failed"
  [[ "${_hk_recreate}" == '["v1 ServiceAccount mon/patch-sa"]' && "${_hk_run}" == 1 ]] || fail "recreate ${_hk_recreate} ${_hk_run}"
  _csa_dropped='[]'
  bootstrap::_hooks_keep mon || fail "_hooks_keep failed"
  [[ "${_hk_recreate}" == '["v1 ServiceAccount mon/patch-sa"]' && "${_hk_run}" == 1 ]] || fail "recreate ${_hk_recreate} ${_hk_run}"
  _csa_dropped='["v1 ServiceAccount mon/patch-sa"]'
  bootstrap::_hooks_keep mon || fail "_hooks_keep failed"
  [[ "${_hk_recreate}" == '[]' && "${_hk_run}" == 0 ]] || fail "recreate ${_hk_recreate} ${_hk_run}"
  # No hook to create again: no call of kubectl.
  _kubectl
  bootstrap::_hooks_recreate mon /kc "${FIXTURE}" || fail "_hooks_recreate failed"
  [[ ! -e "${BATS_TEST_TMPDIR}/argv" ]] || fail "kubectl ran: $(cat "${BATS_TEST_TMPDIR}/argv")"
}

# The twin of TestRecreateHooksCancel: the private dir of the scheduler is
# the mark of a cancel (bootstrap::_sched_signal removes it).
@test "Helm hooks: a worker sends no delete after the cancel of the scheduler" {
  local dir="${BATS_TEST_TMPDIR}/sched"
  mkdir "${dir}"
  _std_api
  _BS_SCHED_DIR="${dir}" HOOK_CANCEL_AT=get HOOK_READ="${READ_TWO}" _recreate "${FIXTURE}"
  _expect 1 "api /apis/batch/v1,api /api/v1,get" ""
  [[ ! -s "${BATS_TEST_TMPDIR}/err" ]] || fail "stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
  _again
  mkdir "${dir}"
  _BS_SCHED_DIR="${dir}" HOOK_CANCEL_AT="delete ${JOB_PATH}" HOOK_READ="${READ_TWO}" _recreate "${FIXTURE}"
  _expect 1 "api /apis/batch/v1,api /api/v1,get,delete ${JOB_PATH}" "" "Job mon/patch"
  [[ ! -s "${BATS_TEST_TMPDIR}/err" ]] || fail "stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
  # The dir is there: the deletes go on.
  rm -f "${BATS_TEST_TMPDIR}/deleted"
  _again
  mkdir "${dir}"
  _BS_SCHED_DIR="${dir}" HOOK_READ="${READ_TWO}" _recreate "${FIXTURE}"
  _expect 0 "api /apis/batch/v1,api /api/v1,get,delete ${JOB_PATH},delete ${SA_PATH},wait" "" "Job mon/patch,ServiceAccount mon/patch-sa"
}

@test "Helm hooks: the cancel of the scheduler removes its dir, stops each worker and sends the signal again" {
  local dir="${BATS_TEST_TMPDIR}/sched" pidf="${BATS_TEST_TMPDIR}/worker.pid" donef="${BATS_TEST_TMPDIR}/worker.done" rc=0 pid
  mkdir "${dir}"
  (
    _BS_SCHED_DIR="${dir}" _BS_SCHED_PREV="" _BS_INFLIGHT=()
    ( for _ in {1..100}; do sleep 0.1; done; touch "${donef}" ) >/dev/null 2>&1 3>&- &
    _BS_INFLIGHT+=("$!")
    echo "$!" > "${pidf}"
    bootstrap::_sched_signal TERM
    echo "the signal did not stop the shell" >&2
  ) || rc=$?
  pid="$(cat "${pidf}")"
  [[ "${rc}" == 143 ]] || fail "rc ${rc}, not 143"
  [[ ! -e "${dir}" ]] || fail "the dir is still there"
  ! kill -0 "${pid}" 2>/dev/null || { kill "${pid}"; fail "the worker still runs"; }
  [[ ! -e "${donef}" ]] || fail "the worker ran to its end"
}

@test "Helm hooks: a live copy that lo did not ask for stops the entry before a delete" {
  local c
  for c in "${READ}"'H\trbac.authorization.k8s.io/v1\tClusterRole\t\tpatch\tu-3\t9\thook\n|ClusterRole patch' \
    'H\tbatch/v1\tJob\tother\tpatch\tu-1\t42\thook\n|Job other/patch' \
    "${READ}"'H\tbatch/v1\tJob\tmon\tpatch\tu-9\t43\thook\n|Job mon/patch' \
    'H\tbatch/v1\tjob\tmon\tpatch\tu-1\t42\thook\n|job mon/patch' \
    'H\tbatch/v1beta1\tJob\tmon\tpatch\tu-1\t42\thook\n|Job mon/patch'; do
    _again
    _std_api
    HOOK_READ="${c%|*}" _recreate "${FIXTURE}"
    _expect 1 "api /apis/batch/v1,api /api/v1,get" "[error] bootstrap: mon: the read gave ${c##*|}, which lo did not ask for, so it does not apply the entry"
  done
}

# The twin of TestRecreateHooksRefusesAKeptKindOfTheServer: the plan never
# gives such a hook, so the test sets _hk_recreate by hand. Each case is
# "<apiVersion>|<kind of the manifest>|<namespace>|<name>|<API path>|<kind
# of the server>".
@test "Helm hooks: the delete refuses a kind that lo does not delete, as the server gave it" {
  local c av kind ns name api skind manifest label obj
  local -a f
  for c in "v1|namespace||production|/api/v1|Namespace" \
    "v1|PersistentVolumeClaim|mon|data|/api/v1|PersistentVolumeClaim" \
    "v1|PersistentVolume||pv-1|/api/v1|PersistentVolume" \
    "apiextensions.k8s.io/v1|CustomResourceDefinition||things.example.com|/apis/apiextensions.k8s.io/v1|CustomResourceDefinition" \
    "apps/v1|StatefulSet|mon|db|/apis/apps/v1|StatefulSet" \
    "example.com/v1|Job|mon|patch|/apis/example.com/v1|Job"; do
    IFS='|' read -r av kind ns name api skind <<< "${c}"
    _again
    _std_api
    _api /apis/example.com/v1 '{"groupVersion":"example.com/v1","resources":[{"name":"jobs","kind":"Job","namespaced":true}]}'
    manifest="apiVersion: ${av}"$'\n'"kind: ${kind}"$'\n'"metadata:"$'\n'"  name: ${name}"$'\n'"${ns:+  namespace: ${ns}$'\n'}  annotations:"$'\n'"    helm.sh/hook: pre-install"$'\n'
    label="${av} ${kind} ${ns:+${ns}/}${name}" obj="${skind} ${ns:+${ns}/}${name}"
    local _hk_recreate
    _hk_recreate="$(jq -c -n --arg l "${label}" '[$l]')"
    local -a _hk_gone=()
    _kubectl
    rc=0
    HOOK_READ="H\\t${av}\\t${skind}\\t${ns}\\t${name}\\tu-5\\t3\\thook\\n" \
      bootstrap::_hooks_recreate mon /kc "${manifest}" > "${BATS_TEST_TMPDIR}/out" 2> "${BATS_TEST_TMPDIR}/err" || rc=$?
    ( IFS=,; printf '%s' "${_hk_gone[*]-}" ) > "${BATS_TEST_TMPDIR}/gone"
    _expect 1 "api ${api},get" "[error] bootstrap: mon: ${obj}: lo does not delete an object of this kind, so it does not apply the entry"
  done
}

@test "Helm hooks: a live copy with a word that lo does not put into a path builds no delete" {
  _std_api
  HOOK_READ='H\tbatch/v1\tJob\tmon\ta?b\tu-1\t42\thook\n' _recreate "${JOB/name: patch/name: a?b}"
  _expect 1 "api /apis/batch/v1,get" '[error] bootstrap: mon: Job mon/a?b: lo cannot build the delete of the live copy, so it does not apply the entry'
  _again
  _std_api
  HOOK_READ='H\tbatch/v1\tJob\tmon\tpatch\t\t42\thook\n' _recreate "${JOB}"
  _expect 1 "api /apis/batch/v1,get" '[error] bootstrap: mon: Job mon/patch: lo cannot build the delete of the live copy, so it does not apply the entry'
}

@test "Helm hooks: a read of the API that fails or has an unknown shape stops the entry" {
  local c
  _std_api
  _api_err /apis/batch/v1 'Error from server (ServiceUnavailable): CANARY-HOOK-READ'
  _recreate "${FIXTURE}"
  _expect 1 "api /apis/batch/v1" '[error] bootstrap: mon: lo cannot read the API /apis/batch/v1 (kubectl get --raw exited 1), so it does not apply the entry'
  for c in '["CANARY-HOOK-VALUE"]' '{}' '{"groupVersion":"batch/v2","resources":[]}'; do
    rm -rf "${BATS_TEST_TMPDIR}/api"
    _again
    _std_api
    _api /apis/batch/v1 "${c}"
    _recreate "${FIXTURE}"
    _expect 1 "api /apis/batch/v1" '[error] bootstrap: mon: lo cannot read the API /apis/batch/v1 (the answer has an unknown shape), so it does not apply the entry'
  done
}

# The twin of TestParseDiscoveryShapes: an answer such as {} is no list
# with no kind.
@test "Helm hooks: an answer of discovery of another shape stops the entry" {
  local -A _hk_api_state=() _hk_api_doc=()
  local raw rc
  local list_err='[error] bootstrap: mon: lo cannot read the API /apis/batch/v1 (the answer has an unknown shape), so it does not apply the entry'
  local group_err='[error] bootstrap: mon: lo cannot read the API /apis/example.com (the answer has an unknown shape), so it does not apply the entry'
  _kubectl
  _api /apis/batch/v1 '{"kind":"APIResourceList","groupVersion":"batch/v1","resources":[{"name":"jobs","kind":"Job","namespaced":true},{"name":"jobs/status","kind":"Job","namespaced":true}]}'
  bootstrap::_hook_api mon /kc /apis/batch/v1 list batch/v1 || fail "a list of the right shape fails"
  [[ "${_hk_api_doc[/apis/batch/v1]}" == '[{"kind":"Job","plural":"jobs","namespaced":true}]' ]] || fail "doc ${_hk_api_doc[/apis/batch/v1]}"
  _hk_api_state=() _hk_api_doc=()
  _api /apis/batch/v1 '{"groupVersion":"batch/v1","resources":[]}'
  bootstrap::_hook_api mon /kc /apis/batch/v1 list batch/v1 || fail "an empty list fails"
  [[ "${_hk_api_doc[/apis/batch/v1]}" == '[]' ]] || fail "doc ${_hk_api_doc[/apis/batch/v1]}"
  for raw in '{}' '{"resources":false}' '{"resources":[]}' '{"groupVersion":"batch/v1"}' '{"groupVersion":"batch/v1","resources":null}' \
    '{"groupVersion":"batch/v2","resources":[]}' '{"groupVersion":1,"resources":[]}' 'null' '[]' '"x"' '' '{' \
    '{"groupVersion":"batch/v1","resources":[null]}' \
    '{"groupVersion":"batch/v1","resources":["jobs"]}' \
    '{"groupVersion":"batch/v1","resources":[{"name":"jobs","kind":"Job"}]}' \
    '{"groupVersion":"batch/v1","resources":[{"name":"jobs","kind":"Job","namespaced":"true"}]}' \
    '{"groupVersion":"batch/v1","resources":[{"name":"","kind":"Job","namespaced":true}]}' \
    '{"groupVersion":"batch/v1","resources":[{"name":"jobs","kind":"","namespaced":true}]}' \
    '{"groupVersion":"batch/v1","resources":[{"name":"jobs","kind":1,"namespaced":true}]}' \
    '{"groupVersion":"batch/v1","resources":[{"name":"jobs/status","namespaced":true}]}'; do
    _hk_api_state=() _hk_api_doc=()
    _api /apis/batch/v1 "${raw}"
    rc=0
    bootstrap::_hook_api mon /kc /apis/batch/v1 list batch/v1 2> "${BATS_TEST_TMPDIR}/err" || rc=$?
    [[ "${rc}" == 1 && "$(cat "${BATS_TEST_TMPDIR}/err")" == "${list_err}" ]] || fail "${raw}: rc ${rc}, stderr $(cat "${BATS_TEST_TMPDIR}/err")"
  done
  _hk_api_state=() _hk_api_doc=()
  _api /apis/example.com '{"kind":"APIGroup","name":"example.com","versions":[{"groupVersion":"example.com/v1","version":"v1"},{"groupVersion":"example.com/v1beta1","version":"v1beta1"}]}'
  bootstrap::_hook_api mon /kc /apis/example.com group example.com || fail "a group of the right shape fails"
  [[ "${_hk_api_doc[/apis/example.com]}" == '["v1","v1beta1"]' ]] || fail "doc ${_hk_api_doc[/apis/example.com]}"
  for raw in '{}' '{"versions":false}' '{"name":"example.com"}' '{"name":"example.com","versions":[]}' \
    '{"name":"other.com","versions":[{"groupVersion":"other.com/v1","version":"v1"}]}' \
    '{"versions":[{"groupVersion":"example.com/v1","version":"v1"}]}' 'null' '' \
    '{"name":"example.com","versions":[null]}' \
    '{"name":"example.com","versions":[{"version":"v1"}]}' \
    '{"name":"example.com","versions":[{"groupVersion":"example.com/v2","version":"v1"}]}' \
    '{"name":"example.com","versions":[{"groupVersion":"example.com/V1","version":"V1"}]}' \
    '{"name":"example.com","versions":[{"groupVersion":"example.com/v1","version":1}]}'; do
    _hk_api_state=() _hk_api_doc=()
    _api /apis/example.com "${raw}"
    rc=0
    bootstrap::_hook_api mon /kc /apis/example.com group example.com 2> "${BATS_TEST_TMPDIR}/err" || rc=$?
    [[ "${rc}" == 1 && "$(cat "${BATS_TEST_TMPDIR}/err")" == "${group_err}" ]] || fail "${raw}: rc ${rc}, stderr $(cat "${BATS_TEST_TMPDIR}/err")"
  done
}

@test "Helm hooks: a kind that the server does not serve at any version has no live copy" {
  _std_api
  HOOK_READ="${READ_JOB}" _recreate "${ROLE}"
  _expect 0 "api /apis/${RBAC}/v1beta1,api /apis/${RBAC},api /apis/batch/v1,get,delete ${JOB_PATH},wait" "" "Job mon/patch"
  [[ "$(yq -r '.metadata.name' "${BATS_TEST_TMPDIR}/get.stdin" | grep -v '^---$' | paste -sd,)" == patch ]] \
    || fail "the read got: $(cat "${BATS_TEST_TMPDIR}/get.stdin")"
}

@test "Helm hooks: an answer of the group of another shape stops the entry" {
  _std_api
  _api "/apis/${RBAC}" '{"resources":false}'
  HOOK_READ="${READ_JOB}" _recreate "${ROLE}"
  _expect 1 "api /apis/${RBAC}/v1beta1,api /apis/${RBAC}" \
    "[error] bootstrap: mon: lo cannot read the API /apis/${RBAC} (the answer has an unknown shape), so it does not apply the entry"
}

@test "Helm hooks: a version that the server does not serve any more stops the entry" {
  _std_api
  _api "/apis/${RBAC}" "${ROLE_GROUP}"
  _api "/apis/${RBAC}/v1" "${ROLE_V1}"
  HOOK_READ="${READ_JOB}" _recreate "${ROLE}"
  _expect 1 "api /apis/${RBAC}/v1beta1,api /apis/${RBAC},api /apis/${RBAC}/v1" "${OTHER_VERSION}"
}

@test "Helm hooks: a kind at another version of a served group stops the entry, a kind at no version has no live copy" {
  _std_api
  _api "/apis/${RBAC}/v1beta1" '{"groupVersion":"rbac.authorization.k8s.io/v1beta1","resources":[{"name":"clusterroles","kind":"ClusterRole","namespaced":false}]}'
  _api "/apis/${RBAC}" "${ROLE_GROUP2}"
  _api "/apis/${RBAC}/v1" "${ROLE_V1}"
  HOOK_READ="${READ_JOB}" _recreate "${ROLE}"
  _expect 1 "api /apis/${RBAC}/v1beta1,api /apis/${RBAC},api /apis/${RBAC}/v1" "${OTHER_VERSION}"
  rm -rf "${BATS_TEST_TMPDIR}/api"
  _again
  _std_api
  _api "/apis/${RBAC}/v1beta1" '{"groupVersion":"rbac.authorization.k8s.io/v1beta1","resources":[]}'
  _api "/apis/${RBAC}" "${ROLE_GROUP2}"
  HOOK_READ="${READ_JOB}" _recreate "${ROLE}"
  _expect 0 "api /apis/${RBAC}/v1beta1,api /apis/${RBAC},api /apis/${RBAC}/v1,api /apis/batch/v1,get,delete ${JOB_PATH},wait" "" "Job mon/patch"
}

@test "Helm hooks: a version of the group that the server does not serve stops the entry" {
  _std_api
  _api "/apis/${RBAC}" '{"kind":"APIGroup","name":"rbac.authorization.k8s.io","versions":[{"groupVersion":"rbac.authorization.k8s.io/v2","version":"v2"}]}'
  HOOK_READ="${READ_JOB}" _recreate "${ROLE}"
  _expect 1 "api /apis/${RBAC}/v1beta1,api /apis/${RBAC},api /apis/${RBAC}/v2" \
    "[error] bootstrap: mon: lo cannot read the API /apis/${RBAC}/v2 (the server does not serve it), so it does not apply the entry"
}
