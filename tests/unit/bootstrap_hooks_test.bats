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
  unset DEBUG _BS_SCHED_DIR _BS_LIVE_FD LO_SHOW_SENSITIVE_OUTPUT
}

teardown() {
  teardown_tmpdir
}

# The render of an entry: a ConfigMap with no hook, then one hook of each
# class, an empty hook value, and a value that is not a string. Each object
# is valid: the fake API server (_fake_refuse) takes it.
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
      containers:
      - name: patch
        image: example.com/patch:1
---
apiVersion: v1
kind: Pod
metadata:
  name: test-conn
  namespace: mon
  annotations:
    helm.sh/hook: test
spec:
  containers:
  - name: test
    image: example.com/test:1
---
apiVersion: batch/v1
kind: Job
metadata:
  name: cleanup
  namespace: mon
  annotations:
    helm.sh/hook: pre-delete
spec:
  template:
    spec:
      restartPolicy: Never
      containers:
      - name: cleanup
        image: example.com/cleanup:1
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
spec:
  group: example.com
  names:
    plural: things
    kind: Thing
  scope: Namespaced
  versions:
  - name: v1
    served: true
    storage: true
    schema:
      openAPIV3Schema:
        type: object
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

# A valid Job hook of an install.
JOB='apiVersion: batch/v1
kind: Job
metadata:
  name: patch
  namespace: mon
  annotations:
    helm.sh/hook: pre-install
spec:
  template:
    spec:
      restartPolicy: Never
      containers:
      - name: patch
        image: example.com/patch:1'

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

# A ClusterRoleBinding hook with the namespace a in the manifest (kubectl
# drops it), its live copy and its path.
CRB='apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: operator
  namespace: a
  annotations:
    helm.sh/hook: pre-install
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: operator
subjects:
- kind: ServiceAccount
  name: operator
  namespace: a'
CRB_READ='H\trbac.authorization.k8s.io/v1\tClusterRoleBinding\t\toperator\tu-4\t5\thook\n'
CRB_PATH=/apis/rbac.authorization.k8s.io/v1/clusterrolebindings/operator

# The line of the delete of the Job of READ and of the ServiceAccount of
# READ_TWO, and the lines of the copies that are gone or can be gone.
DEL_JOB='bootstrap: mon: Helm hook Job mon/patch: lo deletes the live copy, so that the apply creates it again (when the run stops before the apply, run the entry again)'
DEL_SA='bootstrap: mon: Helm hook ServiceAccount mon/patch-sa: lo deletes the live copy, so that the apply creates it again (when the run stops before the apply, run the entry again)'
GONE_JOB='[error] bootstrap: mon: the live copies of the Helm hooks Job mon/patch are gone and lo did not create them again: run the entry again to create them'
MAYBE_JOB='[error] bootstrap: mon: the live copies of the Helm hooks Job mon/patch can be gone (lo cannot tell from the result of the delete), and lo did not create them again: run the entry again to create them'

# The end of the [error] line of a dry run that failed, with the opt-in
# off, and the line of the dry run of the other objects.
DRY_HIDDEN='. lo does not show the kubectl message: it can quote a value of the manifest. To see it, run again with LO_SHOW_SENSITIVE_OUTPUT=1'
DRY_OTHER="[error] bootstrap: mon: the server dry run of the other objects of the entry failed (kubectl apply exited 1), so lo deletes no live copy of a Helm hook and does not apply the entry${DRY_HIDDEN}"
DRY_WARN='[warn] bootstrap: mon: the server dry run of the other objects of the entry found a missing CRD or namespace that the entry creates, a webhook that is not ready, or an immutable or terminating object: the apply handles these, so lo goes on'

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
# group, batch, apps, apiextensions and rbac (with no Role: the cases of a
# kind at another version use it).
_std_api() {
  _api /api/v1 '{"kind":"APIResourceList","groupVersion":"v1","resources":[{"name":"configmaps","kind":"ConfigMap","namespaced":true},{"name":"namespaces","kind":"Namespace","namespaced":false},{"name":"namespaces/status","kind":"Namespace","namespaced":false},{"name":"pods","kind":"Pod","namespaced":true},{"name":"persistentvolumeclaims","kind":"PersistentVolumeClaim","namespaced":true},{"name":"persistentvolumes","kind":"PersistentVolume","namespaced":false},{"name":"serviceaccounts","kind":"ServiceAccount","namespaced":true},{"name":"serviceaccounts/token","kind":"TokenRequest","namespaced":true}]}'
  _api /apis/batch/v1 '{"kind":"APIResourceList","groupVersion":"batch/v1","resources":[{"name":"jobs","singularName":"job","kind":"Job","namespaced":true,"verbs":["delete"]},{"name":"jobs/status","kind":"Job","namespaced":true}]}'
  _api /apis/apps/v1 '{"kind":"APIResourceList","groupVersion":"apps/v1","resources":[{"name":"statefulsets","kind":"StatefulSet","namespaced":true}]}'
  _api /apis/apiextensions.k8s.io/v1 '{"kind":"APIResourceList","groupVersion":"apiextensions.k8s.io/v1","resources":[{"name":"customresourcedefinitions","kind":"CustomResourceDefinition","namespaced":false}]}'
  _api /apis/rbac.authorization.k8s.io/v1 '{"kind":"APIResourceList","groupVersion":"rbac.authorization.k8s.io/v1","resources":[{"name":"clusterroles","kind":"ClusterRole","namespaced":false},{"name":"clusterrolebindings","kind":"ClusterRoleBinding","namespaced":false},{"name":"rolebindings","kind":"RoleBinding","namespaced":true}]}'
}

# _fake_refuse <file>: the twin of hookHandler.refuse. Prints the error of
# each object of the stream in <file> that an API server refuses, as
# kubectl prints it, and returns 1 when it refuses one: an object of a kind
# that the API of _api does not serve, and an invalid Job, Pod,
# CustomResourceDefinition or (Cluster)RoleBinding (with the canary in the
# message).
_fake_refuse() {
  local d="${BATS_TEST_TMPDIR}" obj av kind name ns path f why rc=0
  while IFS= read -r obj; do
    av="$(jq -r '.apiVersion // ""' <<< "${obj}")" kind="$(jq -r '.kind // ""' <<< "${obj}")"
    name="$(jq -r '.metadata.name // ""' <<< "${obj}")" ns="$(jq -r '.metadata.namespace // ""' <<< "${obj}")"
    if [[ "${av}" == */* ]]; then path="/apis/${av}"; else path="/api/${av}"; fi
    f="${d}/api/${path//\//_}"
    if [[ ! -e "${f}" ]] || ! jq -e --arg k "${kind}" 'any(.resources[]?; .kind == $k)' "${f}" >/dev/null 2>&1; then
      printf 'error: resource mapping not found for name: "%s" namespace: "%s" from "STDIN": no matches for kind "%s" in version "%s"\nensure CRDs are installed first\n' \
        "${name}" "${ns}" "${kind}" "${av}" >&2
      rc=1
      continue
    fi
    why="$(jq -r '(.apiVersion | split("/") | if length > 1 then .[0] else "" end) as $g | .kind as $k
      | if $g == "batch" and $k == "Job" then
          (.spec.template.spec // {}) as $s
          | if ($s.restartPolicy != "Never" and $s.restartPolicy != "OnFailure") then "spec.template.spec.restartPolicy: Required value: valid values: \"OnFailure\", \"Never\""
            elif (($s.containers // []) | length) == 0 then "spec.template.spec.containers: Required value" else "" end
        elif $g == "" and $k == "Pod" then (if ((.spec.containers // []) | length) == 0 then "spec.containers: Required value" else "" end)
        elif $g == "apiextensions.k8s.io" and $k == "CustomResourceDefinition" then
          (if (.spec.group // "") == "" or (.spec.names.plural // "") == "" or ((.spec.versions // []) | length) == 0 then "spec: Required value" else "" end)
        elif $g == "rbac.authorization.k8s.io" and ($k == "RoleBinding" or $k == "ClusterRoleBinding") then
          (if (.roleRef.kind != "Role" and .roleRef.kind != "ClusterRole") or (.roleRef.name // "") == "" or .roleRef.apiGroup != "rbac.authorization.k8s.io"
            then "roleRef.kind: Unsupported value" else "" end)
        else "" end' <<< "${obj}")"
    if [[ -n "${why}" ]]; then
      printf 'The %s "%s" is invalid: %s (CANARY-HOOK-VALUE)\n' "${kind}" "${name}" "${why}" >&2
      rc=1
    fi
  done < <(yq -o=json -I=0 'select(. != null and tag == "!!map")' < "${1}")
  return "${rc}"
}

# _fake_apply <manifest>: the apply of <manifest> on the fake: each object
# that it holds is live again (its path leaves deleted).
_fake_apply() {
  local d="${BATS_TEST_TMPDIR}" p
  [[ -e "${d}/deleted" ]] || return 0
  while IFS= read -r p; do
    grep -vxF -- "${p}" "${d}/deleted" > "${d}/deleted.new" || true
    mv "${d}/deleted.new" "${d}/deleted"
  done < <(printf '%s\n' "${1}" | yq -o=json -I=0 'select(. != null and tag == "!!map")' \
    | jq -r "${_BOOTSTRAP_HOOK_SCOPE_JQ}"'.kind as $k | (.apiVersion | if test("/") then split("/")[0] else "" end) as $g
      | ((.metadata.namespace // "") | objns($g; $k)) as $ns
      | (.apiVersion | if test("/") then "/apis/" + . else "/api/" + . end)
        + (if $ns != "" then "/namespaces/" + $ns else "" end) + "/" + ($k | ascii_downcase) + "s/" + .metadata.name')
}

# _kubectl: a kubectl that records each call in calls ("api <path>",
# "get", "apply-dry", "create-dry", "delete <path>", "wait"), each argv
# (with the KUBERC that it got) in argv, the stdin of the read in
# get.stdin, of each dry run in apply-dry.stdin and create-dry.stdin, of
# each delete in delete.stdin (one after the other) and of the wait in
# wait.stdin. get --raw answers as _api set it. The read prints the lines
# of HOOK_READ (printf %b) whose copy is not in deleted; with HOOK_READ_ERR
# it prints that on stderr and exits 1. The dry run of the other objects
# prints HOOK_DRYAPPLY_ERR and exits 1 when it is set; the dry run of a new
# copy must get one object with a name that ends in -lodry, else it
# touches bad_create and exits 9; both refuse what _fake_refuse refuses. A
# delete must have the args "-f -" and a DeleteOptions with the
# preconditions uid and resourceVersion and the policy Background on
# stdin, else it touches bad_delete and exits 9. The delete of the path
# HOOK_DELETE_ERR_PATH prints HOOK_DELETE_ERR on stderr and exits 1; the
# delete of the path HOOK_DELETE_LOST_PATH deletes the copy and exits 1
# with an EOF (the answer is lost); another delete works. A path that a
# delete deleted (also at a NotFound) goes to deleted: the copy stays gone
# for the next read. The wait exits HOOK_WAIT_RC (0). At the call
# HOOK_CANCEL_AT, kubectl removes the dir _BS_SCHED_DIR (the cancel of the
# scheduler). At the call HOOK_HANG_AT, it touches hang and then waits ten
# seconds (a worker that the scheduler stops).
_kubectl() {
  kubectl() {
    local d="${BATS_TEST_TMPDIR}" call
    printf '%s\n' "KUBERC=${KUBERC-<unset>} $*" >> "${d}/argv"
    case " $* " in
      *" get --raw "*) call="api ${5}" ;;
      *" get -f - "*) call=get ;;
      *" apply --server-side --force-conflicts --dry-run=server -f - ") call=apply-dry ;;
      *" create --dry-run=server -f - ") call=create-dry ;;
      *" delete --raw "*) call="delete ${5}" ;;
      *" wait --for=delete -f - "*) call=wait ;;
      *) return 9 ;;
    esac
    printf '%s\n' "${call}" >> "${d}/calls"
    [[ -z "${HOOK_CANCEL_AT:-}" || "${call}" != "${HOOK_CANCEL_AT}" ]] || rm -rf -- "${_BS_SCHED_DIR:?}"
    if [[ -n "${HOOK_HANG_AT:-}" && "${call}" == "${HOOK_HANG_AT}" ]]; then
      touch "${d}/hang"
      for _ in {1..100}; do sleep 0.1; done
      touch "${d}/hang.done"
    fi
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
      apply-dry)
        cat > "${d}/dry.one"
        cat "${d}/dry.one" >> "${d}/apply-dry.stdin"
        if [[ -n "${HOOK_DRYAPPLY_ERR:-}" ]]; then
          printf '%s\n' "${HOOK_DRYAPPLY_ERR}" >&2
          return 1
        fi
        _fake_refuse "${d}/dry.one" || return 1 ;;
      create-dry)
        cat > "${d}/dry.one"
        cat "${d}/dry.one" >> "${d}/create-dry.stdin"
        if [[ "$(yq -o=json -I=0 'select(. != null and tag == "!!map")' < "${d}/dry.one" | jq -s -r 'if length == 1 then .[0].metadata.name else "" end')" != *-lodry ]]; then
          touch "${d}/bad_create"
          return 9
        fi
        _fake_refuse "${d}/dry.one" || return 1 ;;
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
        if [[ "${5}" == "${HOOK_DELETE_LOST_PATH:-}" ]]; then
          printf '%s\n' "${5}" >> "${d}/deleted"
          printf 'error: Delete "https://127.0.0.1:6443%s": EOF\n' "${5}" >&2
          return 1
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
# the entry mon with the kubeconfig /kc, with _kubectl; what the entry
# applies is the manifest of the plan. rc gets the rc of the recreate; out
# and err its stdout and stderr; gone the copies that are gone (_hk_gone)
# and maybe the copies that can be gone (_hk_maybe), joined with commas.
_recreate() {
  local _hk_manifest _hk_recreate _hk_drop _hk_run _hk_left
  local -a _hk_gone=() _hk_maybe=()
  bootstrap::_hooks_plan mon "${1}" 2>/dev/null || fail "_hooks_plan failed"
  _kubectl
  rc=0
  bootstrap::_hooks_recreate mon /kc "${1}" "${_hk_manifest}" > "${BATS_TEST_TMPDIR}/out" 2> "${BATS_TEST_TMPDIR}/err" || rc=$?
  ( IFS=,; printf '%s' "${_hk_gone[*]-}" ) > "${BATS_TEST_TMPDIR}/gone"
  ( IFS=,; printf '%s' "${_hk_maybe[*]-}" ) > "${BATS_TEST_TMPDIR}/maybe"
}

# _again: a new run against the same fake: the calls, the argv and the
# stdins go, the deleted copies stay deleted.
_again() {
  rm -f "${BATS_TEST_TMPDIR}"/{calls,argv,gone,maybe,get.stdin,apply-dry.stdin,create-dry.stdin,delete.stdin,wait.stdin}
}

# _expect <rc> <calls> <end of stderr> [<gone>] [<maybe>]: the result of
# _recreate. calls, gone and maybe are joined with commas; gone and maybe
# are empty when not given. lo printed no kubectl output, each delete had
# its DeleteOptions, and each dry run of a new copy its temporary name. No
# delete came before a dry run.
_expect() {
  local calls err gone maybe
  calls="$(paste -sd, "${BATS_TEST_TMPDIR}/calls" 2>/dev/null || true)"
  err="$(cat "${BATS_TEST_TMPDIR}/err")"
  gone="$(cat "${BATS_TEST_TMPDIR}/gone" 2>/dev/null || true)"
  maybe="$(cat "${BATS_TEST_TMPDIR}/maybe" 2>/dev/null || true)"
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
  [[ "${maybe}" == "${5:-}" ]] || fail "maybe: ${maybe}, not ${5:-}"
  [[ "${err}" != *CANARY* && "${err}" != *deleted* ]] || fail "lo printed the kubectl output: ${err}"
  [[ ! -s "${BATS_TEST_TMPDIR}/out" ]] || fail "stdout: $(cat "${BATS_TEST_TMPDIR}/out")"
  [[ ! -e "${BATS_TEST_TMPDIR}/bad_delete" ]] || fail "a delete came with no DeleteOptions on stdin"
  [[ ! -e "${BATS_TEST_TMPDIR}/bad_create" ]] || fail "a dry run of a new copy came with no temporary name"
  [[ "${calls}" != *delete*dry* ]] || fail "a delete before a dry run: ${calls}"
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
  local crb_plain=$'apiVersion: rbac.authorization.k8s.io/v1\nkind: ClusterRoleBinding\nmetadata:\n  name: operator\n  namespace: b\n'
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
  _case "a cluster-scoped object and a hook with one name in two namespaces" 1 \
    '[error] bootstrap: mon: the manifest holds ClusterRoleBinding operator two times, so lo does not apply the entry' \
    "${crb_plain}---"$'\n'"${CRB}"
  _case "a cluster-scoped hook and an object with one name in two namespaces" 1 \
    '[error] bootstrap: mon: the manifest holds clusterrolebinding operator two times, so lo does not apply the entry' \
    "${CRB}"$'\n---\n'"${crb_plain/kind: ClusterRoleBinding/kind: clusterrolebinding}"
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
KUBERC=off --kubeconfig /kc apply --server-side --force-conflicts --dry-run=server -f -
KUBERC=off --kubeconfig /kc create --dry-run=server -f -
KUBERC=off --kubeconfig /kc delete --raw ${JOB_PATH} -f -
KUBERC=off --kubeconfig /kc wait --for=delete -f - --timeout=120s" ]] || fail "argv:
${argv}"
  [[ "$(yq -r '.metadata.name' "${BATS_TEST_TMPDIR}/get.stdin" | grep -v '^---$' | paste -sd,)" == patch,patch-sa ]] \
    || fail "the read got: $(cat "${BATS_TEST_TMPDIR}/get.stdin")"
  [[ "$(cat "${BATS_TEST_TMPDIR}/delete.stdin"; printf .)" == '{"kind":"DeleteOptions","apiVersion":"v1","preconditions":{"uid":"u-1","resourceVersion":"42"},"propagationPolicy":"Background"}
.' ]] || fail "the delete got: $(cat "${BATS_TEST_TMPDIR}/delete.stdin")"
  [[ "$(cat "${BATS_TEST_TMPDIR}/wait.stdin"; printf .)" == '{"apiVersion":"batch/v1","kind":"Job","metadata":{"name":"patch","namespace":"mon"}}
.' ]] || fail "the wait got: $(cat "${BATS_TEST_TMPDIR}/wait.stdin")"
  [[ "$(yq -r '.metadata.name' "${BATS_TEST_TMPDIR}/apply-dry.stdin" | grep -v '^---$' | paste -sd,)" == plain,things.example.com,patch-sa,number ]] \
    || fail "the dry run of the other objects got: $(cat "${BATS_TEST_TMPDIR}/apply-dry.stdin")"
  [[ "$(jq -c '{n: .metadata.name, s: .metadata.namespace, r: .spec.template.spec.restartPolicy}' "${BATS_TEST_TMPDIR}/create-dry.stdin")" == '{"n":"patch-lodry","s":"mon","r":"OnFailure"}' ]] \
    || fail "the dry run of the new copy got: $(cat "${BATS_TEST_TMPDIR}/create-dry.stdin")"
  [[ "$(cat "${BATS_TEST_TMPDIR}/err")" == "[warn] bootstrap: mon: ServiceAccount mon/patch-sa: the live object is not a Helm hook, so lo does not delete it before the apply
${DEL_JOB}
[debug] bootstrap: mon: Helm hook Job mon/patch: gone, the apply creates it again" ]] || fail "stderr:
$(cat "${BATS_TEST_TMPDIR}/err")"
  [[ "$(cat "${BATS_TEST_TMPDIR}/gone")" == 'Job mon/patch' ]] || fail "gone: $(cat "${BATS_TEST_TMPDIR}/gone")"
  [[ ! -s "${BATS_TEST_TMPDIR}/out" && ! -e "${BATS_TEST_TMPDIR}/bad_delete" ]] || fail "stdout: $(cat "${BATS_TEST_TMPDIR}/out")"
}

# The stdin of the wait has no "---" line: kubectl v1.31 fails to parse a
# JSON stream with one.
@test "Helm hooks: the delete of a live copy has its path and its preconditions, and the wait gets one document for each copy" {
  _std_api
  HOOK_READ="${READ_TWO}" _recreate "${FIXTURE}"
  _expect 0 "api /apis/batch/v1,api /api/v1,get,apply-dry,create-dry,create-dry,delete ${JOB_PATH},delete ${SA_PATH},wait" "" "Job mon/patch,ServiceAccount mon/patch-sa"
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
  _expect 0 "api /apis/rbac.authorization.k8s.io/v1,get,create-dry,delete /apis/rbac.authorization.k8s.io/v1/clusterroles/system:patch,wait" "" "ClusterRole system:patch"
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
    _expect 1 "api /apis/batch/v1,api /api/v1,get,apply-dry,create-dry,delete ${JOB_PATH}" \
      '[error] bootstrap: mon: lo cannot delete the live copies of the Helm hooks (kubectl delete exited 1), so it does not apply the entry' "" "Job mon/patch"
  done
}

# The twin of TestApplyOneLostDeleteAnswerAndARunAgain: the server deleted
# the copy, and kubectl lost the answer (EOF).
@test "Helm hooks: a lost answer of a delete names the copy as one that can be gone, and a new run creates it" {
  _std_api
  HOOK_READ="${READ}" HOOK_DELETE_LOST_PATH="${JOB_PATH}" _recreate "${FIXTURE}"
  _expect 1 "api /apis/batch/v1,api /api/v1,get,apply-dry,create-dry,delete ${JOB_PATH}" \
    "${DEL_JOB}
[error] bootstrap: mon: lo cannot delete the live copies of the Helm hooks (kubectl delete exited 1), so it does not apply the entry" "" "Job mon/patch"
  [[ "$(cat "${BATS_TEST_TMPDIR}/deleted")" == "${JOB_PATH}" ]] || fail "deleted: $(cat "${BATS_TEST_TMPDIR}/deleted")"
  local -a _hk_gone=() _hk_maybe=("Job mon/patch")
  bootstrap::_hooks_gone mon 2> "${BATS_TEST_TMPDIR}/err"
  [[ "$(cat "${BATS_TEST_TMPDIR}/err")" == "${MAYBE_JOB}" ]] || fail "the line: $(cat "${BATS_TEST_TMPDIR}/err")"
  # The run again: no live copy of the Job, so no delete; the apply creates it.
  _again
  HOOK_READ="${READ}" _recreate "${FIXTURE}"
  _expect 0 "api /apis/batch/v1,api /api/v1,get" "[warn] bootstrap: mon: ServiceAccount mon/patch-sa: the live object is not a Helm hook, so lo does not delete it before the apply"
  _fake_apply "${FIXTURE}"
  [[ ! -s "${BATS_TEST_TMPDIR}/deleted" ]] || fail "deleted after the apply: $(cat "${BATS_TEST_TMPDIR}/deleted")"
}

# The twin of TestApplyOneDeleteNotFoundGoesOn.
@test "Helm hooks: a delete that finds the copy gone goes on" {
  _std_api
  HOOK_READ="${READ_TWO}" HOOK_DELETE_ERR_PATH="${JOB_PATH}" HOOK_DELETE_ERR=$'Warning: x\nError from server (NotFound): jobs.batch "patch" not found' \
    DEBUG=1 _recreate "${FIXTURE}"
  _expect 0 "api /apis/batch/v1,api /api/v1,get,apply-dry,create-dry,create-dry,delete ${JOB_PATH},delete ${SA_PATH},wait" \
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
  _expect 1 "api /apis/batch/v1,api /api/v1,get,apply-dry,create-dry,delete ${JOB_PATH}" \
    "${DEL_JOB}
[error] bootstrap: mon: Job mon/patch: the live copy changed after the read, so lo does not delete it and does not apply the entry"
}

# The twin of TestApplyOneTwoDeletesAndARunAgain: the fake keeps the first
# copy gone, and the apply after the new run (_fake_apply) makes both live
# again: a read gives both.
@test "Helm hooks: lo checks all live copies before the first delete, a precondition that fails on the second copy stops the entry with no wait, and a new run deletes the rest" {
  _std_api
  HOOK_READ="${READ_TWO}" HOOK_DELETE_ERR_PATH="${SA_PATH}" HOOK_DELETE_ERR=$'Warning: x\nError from server (Conflict): Precondition failed' \
    _recreate "${FIXTURE}"
  _expect 1 "api /apis/batch/v1,api /api/v1,get,apply-dry,create-dry,create-dry,delete ${JOB_PATH},delete ${SA_PATH}" \
    "${DEL_JOB}
${DEL_SA}
[error] bootstrap: mon: ServiceAccount mon/patch-sa: the live copy changed after the read, so lo does not delete it and does not apply the entry" \
    "Job mon/patch"
  [[ "$(cat "${BATS_TEST_TMPDIR}/deleted")" == "${JOB_PATH}" ]] || fail "deleted: $(cat "${BATS_TEST_TMPDIR}/deleted")"
  local -a _hk_gone=("Job mon/patch") _hk_maybe=()
  bootstrap::_hooks_gone mon 2> "${BATS_TEST_TMPDIR}/err"
  [[ "$(cat "${BATS_TEST_TMPDIR}/err")" == "${GONE_JOB}" ]] || fail "the gone line: $(cat "${BATS_TEST_TMPDIR}/err")"
  _again
  HOOK_READ="${READ_TWO}" _recreate "${FIXTURE}"
  _expect 0 "api /apis/batch/v1,api /api/v1,get,apply-dry,create-dry,delete ${SA_PATH},wait" "${DEL_SA}" "ServiceAccount mon/patch-sa"
  [[ "$(cat "${BATS_TEST_TMPDIR}/wait.stdin")" == '{"apiVersion":"v1","kind":"ServiceAccount","metadata":{"name":"patch-sa","namespace":"mon"}}' ]] \
    || fail "the wait got: $(cat "${BATS_TEST_TMPDIR}/wait.stdin")"
  # The apply creates both again: the read gives both live copies.
  _fake_apply "${FIXTURE}"
  [[ "$(cd "${BATS_TEST_TMPDIR}" && HOOK_READ="${READ_TWO}" kubectl --kubeconfig /kc get -f - </dev/null | cut -f5 | paste -sd,)" == patch,patch-sa ]] \
    || fail "the read after the apply: deleted $(cat "${BATS_TEST_TMPDIR}/deleted")"
}

@test "Helm hooks: a wait that fails stops the entry" {
  _std_api
  HOOK_READ="${READ}" HOOK_WAIT_RC=1 _recreate "${FIXTURE}"
  _expect 1 "api /apis/batch/v1,api /api/v1,get,apply-dry,create-dry,delete ${JOB_PATH},wait" \
    '[error] bootstrap: mon: lo cannot wait until the live copies of the Helm hooks are gone (kubectl wait exited 1), so it does not apply the entry' \
    "Job mon/patch"
}

# The twin of TestHookGoneText.
@test "Helm hooks: the line of the copies that are gone names each copy and each copy that can be gone, and no line when there is none" {
  local -a _hk_gone=() _hk_maybe=()
  bootstrap::_hooks_gone mon 2> "${BATS_TEST_TMPDIR}/err"
  [[ ! -s "${BATS_TEST_TMPDIR}/err" ]] || fail "stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
  _hk_gone=("Job mon/patch" "ClusterRole r")
  bootstrap::_hooks_gone mon 2> "${BATS_TEST_TMPDIR}/err"
  [[ "$(cat "${BATS_TEST_TMPDIR}/err")" == '[error] bootstrap: mon: the live copies of the Helm hooks Job mon/patch, ClusterRole r are gone and lo did not create them again: run the entry again to create them' ]] \
    || fail "stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
  _hk_gone=() _hk_maybe=("Job mon/patch")
  bootstrap::_hooks_gone mon 2> "${BATS_TEST_TMPDIR}/err"
  [[ "$(cat "${BATS_TEST_TMPDIR}/err")" == "${MAYBE_JOB}" ]] || fail "stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
  _hk_gone=("Job mon/patch" "ClusterRole r") _hk_maybe=("ServiceAccount mon/patch-sa")
  bootstrap::_hooks_gone mon 2> "${BATS_TEST_TMPDIR}/err"
  [[ "$(cat "${BATS_TEST_TMPDIR}/err")" == '[error] bootstrap: mon: the live copies of the Helm hooks Job mon/patch, ClusterRole r are gone, the live copies of ServiceAccount mon/patch-sa can be gone (lo cannot tell from the result of the delete), and lo did not create them again: run the entry again to create them' ]] \
    || fail "stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
}

# The line of each delete and the line of the copies go to the stderr of
# the run (_BS_LIVE_FD of the scheduler) when lo set it, else to stderr. A
# value from the environment, or a descriptor that is not open, does not
# count.
@test "Helm hooks: the line of a delete and of the copies go to the stderr of the run" {
  local -a _hk_gone=("Job mon/patch") _hk_maybe=()
  local live="${BATS_TEST_TMPDIR}/live"
  (
    exec {_BS_LIVE_FD}> "${live}"
    bootstrap::_hooks_live "${DEL_JOB}"
    bootstrap::_hooks_gone mon
  ) 2> "${BATS_TEST_TMPDIR}/err"
  [[ "$(cat "${live}")" == "${DEL_JOB}"$'\n'"${GONE_JOB}" && ! -s "${BATS_TEST_TMPDIR}/err" ]] \
    || fail "live: $(cat "${live}"); stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
  : > "${live}"
  (
    exec 7> "${live}"
    export _BS_LIVE_FD=7
    bootstrap::_hooks_live "${DEL_JOB}"
  ) 2> "${BATS_TEST_TMPDIR}/err"
  [[ ! -s "${live}" && "$(cat "${BATS_TEST_TMPDIR}/err")" == "${DEL_JOB}" ]] || fail "an exported value counts: $(cat "${live}")"
  ( _BS_LIVE_FD=213; bootstrap::_hooks_gone mon ) 2> "${BATS_TEST_TMPDIR}/err"
  [[ "$(cat "${BATS_TEST_TMPDIR}/err")" == "${GONE_JOB}" ]] || fail "a closed descriptor: $(cat "${BATS_TEST_TMPDIR}/err")"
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
  _expect 1 "api /apis/batch/v1,api /api/v1,get,apply-dry,create-dry,create-dry,delete ${JOB_PATH}" "" "Job mon/patch"
  [[ "$(cat "${BATS_TEST_TMPDIR}/err")" == "${DEL_JOB}" ]] || fail "stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
  # A cancel in a dry run: no delete.
  _again
  mkdir "${dir}"
  rm -f "${BATS_TEST_TMPDIR}/deleted"
  _BS_SCHED_DIR="${dir}" HOOK_CANCEL_AT=create-dry HOOK_READ="${READ_TWO}" _recreate "${FIXTURE}"
  _expect 1 "api /apis/batch/v1,api /api/v1,get,apply-dry,create-dry" ""
  [[ ! -s "${BATS_TEST_TMPDIR}/err" ]] || fail "stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
  # The dir is there: the deletes go on.
  rm -f "${BATS_TEST_TMPDIR}/deleted"
  _again
  mkdir -p "${dir}"
  _BS_SCHED_DIR="${dir}" HOOK_READ="${READ_TWO}" _recreate "${FIXTURE}"
  _expect 0 "api /apis/batch/v1,api /api/v1,get,apply-dry,create-dry,create-dry,delete ${JOB_PATH},delete ${SA_PATH},wait" "" "Job mon/patch,ServiceAccount mon/patch-sa"
}

# The twin of TestApplyCancelKeepsTheLineOfTheDelete: a worker of the
# scheduler (its output buffered into the private dir, as bootstrap::apply
# starts it) hangs in its first delete; the cancel removes the dir with the
# buffer and stops the worker, and the line of the delete is on the stderr
# of the scheduler.
@test "Helm hooks: a cancel of the scheduler after a delete keeps the line of the delete on its stderr" {
  local dir="${BATS_TEST_TMPDIR}/sched" pidf="${BATS_TEST_TMPDIR}/worker.pid" rc=0 pid
  mkdir "${dir}"
  _std_api
  _kubectl
  (
    bootstrap::_sched_trap "${dir}"
    _BS_INFLIGHT=()
    (
      local _hk_manifest _hk_recreate _hk_drop _hk_run _hk_left
      local -a _hk_gone=() _hk_maybe=()
      bootstrap::_hooks_plan mon "${FIXTURE}"
      HOOK_READ="${READ}" HOOK_HANG_AT="delete ${JOB_PATH}" bootstrap::_hooks_recreate mon /kc "${FIXTURE}" "${_hk_manifest}" || bootstrap::_hooks_gone mon
    ) > "${dir}/1.out" 2>&1 &
    _BS_INFLIGHT+=("$!")
    echo "$!" > "${pidf}"
    for _ in {1..100}; do [[ ! -e "${BATS_TEST_TMPDIR}/hang" ]] || break; sleep 0.1; done
    [[ -e "${BATS_TEST_TMPDIR}/hang" ]] || { echo "the worker did not reach the delete" >&2; exit 3; }
    bootstrap::_sched_signal TERM
    echo "the signal did not stop the shell" >&2
  ) 2> "${BATS_TEST_TMPDIR}/sched.err" || rc=$?
  pid="$(cat "${pidf}")"
  [[ "${rc}" == 143 ]] || fail "rc ${rc}, not 143: $(cat "${BATS_TEST_TMPDIR}/sched.err")"
  [[ ! -e "${dir}" ]] || fail "the dir is still there"
  ! kill -0 "${pid}" 2>/dev/null || { kill "${pid}"; fail "the worker still runs"; }
  [[ ! -e "${BATS_TEST_TMPDIR}/hang.done" ]] || fail "the worker ran on after the cancel"
  [[ "$(cat "${BATS_TEST_TMPDIR}/sched.err")" == "${DEL_JOB}" ]] || fail "the stderr of the scheduler: $(cat "${BATS_TEST_TMPDIR}/sched.err")"
}

# The twin of the Go resolveParked: the re-apply of a parked entry is a
# worker in _BS_INFLIGHT, so a cancel stops it at once. A foreground
# subshell would run to its end (its deletes and its apply) before the
# trap.
@test "Helm hooks: a cancel stops the re-apply of a parked entry" {
  local dir="${BATS_TEST_TMPDIR}/sched" pidf="${BATS_TEST_TMPDIR}/worker.pid" donef="${BATS_TEST_TMPDIR}/worker.done" rc=0 pid
  mkdir "${dir}"
  (
    bootstrap::_sched_trap "${dir}"
    _BS_INFLIGHT=()
    bootstrap::_apply_one() {
      [[ "${LOK8S_FORCE_RECREATE:-}" == 1 ]] || return 7
      echo "${BASHPID}" > "${pidf}"
      for _ in {1..100}; do sleep 0.1; done
      touch "${donef}"
    }
    bootstrap::_skip_dependents() { :; }
    local -a _names=(addonA) _dirs=(/x) _inlines=("") _envs=("") _waits=("false")
    local -A _istarget=()
    local kind=lo provider_name=hetzner kubeconfig=/kc me="${BASHPID}"
    declare -gA _BS_COMPLETED=(); _BS_DONE=0; _BS_OVERALL_RC=0; _BS_PARKED=(0); _BS_PARKED_NS=()
    LOK8S_FORCE_RECREATE=1
    ( for _ in {1..100}; do [[ ! -s "${pidf}" ]] || break; sleep 0.1; done; kill -s TERM "${me}" ) >/dev/null 2>&1 &
    bootstrap::_resolve_parked
    echo "the signal did not stop the shell" >&2
  ) 2> "${BATS_TEST_TMPDIR}/err" || rc=$?
  [[ -s "${pidf}" ]] || fail "the re-apply did not start: $(cat "${BATS_TEST_TMPDIR}/err")"
  pid="$(cat "${pidf}")"
  [[ "${rc}" == 143 ]] || fail "rc ${rc}, not 143: $(cat "${BATS_TEST_TMPDIR}/err")"
  ! kill -0 "${pid}" 2>/dev/null || { kill "${pid}"; fail "the re-apply still runs"; }
  [[ ! -e "${donef}" ]] || fail "the re-apply ran to its end after the cancel"
  [[ "$(cat "${BATS_TEST_TMPDIR}/err")" != *recreated* ]] || fail "stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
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

# The twin of TestRecreateHooksRefusesAKeptKindOfTheServer. A backup test:
# no render gives such a plan, so the test sets _hk_recreate by hand. The
# guard of the render is the class test ("lo deletes only the kinds of its
# list, in any case"): the plan applies a hook of these kinds in place.
# Each case is "<apiVersion>|<kind of the manifest>|<namespace>|<name>|<API
# path>|<kind of the server>".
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
    local -a _hk_gone=() _hk_maybe=()
    _kubectl
    rc=0
    HOOK_READ="H\\t${av}\\t${skind}\\t${ns}\\t${name}\\tu-5\\t3\\thook\\n" \
      bootstrap::_hooks_recreate mon /kc "${manifest}" "${manifest}" > "${BATS_TEST_TMPDIR}/out" 2> "${BATS_TEST_TMPDIR}/err" || rc=$?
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

# The dry run of the other objects refuses the Role: the server does not
# serve its kind, and the entry holds no CRD.
@test "Helm hooks: a kind that the server does not serve at any version has no live copy" {
  _std_api
  HOOK_READ="${READ_JOB}" _recreate "${ROLE}"
  _expect 1 "api /apis/${RBAC}/v1beta1,api /apis/${RBAC},api /apis/batch/v1,get,apply-dry" "${DRY_OTHER}"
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
  _expect 1 "api /apis/${RBAC}/v1beta1,api /apis/${RBAC},api /apis/${RBAC}/v1,api /apis/batch/v1,get,apply-dry" "${DRY_OTHER}"
}

@test "Helm hooks: a version of the group that the server does not serve stops the entry" {
  _std_api
  _api "/apis/${RBAC}" '{"kind":"APIGroup","name":"rbac.authorization.k8s.io","versions":[{"groupVersion":"rbac.authorization.k8s.io/v2","version":"v2"}]}'
  HOOK_READ="${READ_JOB}" _recreate "${ROLE}"
  _expect 1 "api /apis/${RBAC}/v1beta1,api /apis/${RBAC},api /apis/${RBAC}/v2" \
    "[error] bootstrap: mon: lo cannot read the API /apis/${RBAC}/v2 (the server does not serve it), so it does not apply the entry"
}

# The twin of TestManifestObjectsDropTheNamespaceOfAClusterScopedKind and
# TestClusterScopedKindsMatchTheBashTwin: the check of the field managers
# drops the namespace of a cluster-scoped kind, so the live
# ClusterRoleBinding (no namespace) finds its object of the manifest (the
# namespace a); the label keeps the namespace. A key of the metadata that
# is not a string hides nothing.
@test "Helm hooks: the check of the field managers drops the namespace of a cluster-scoped kind" {
  local docs read got
  docs="$(bootstrap::_csa_docs "${CRB}"$'\n---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  1: x\n  name: n\n  namespace: mon\n  labels:\n    2: y\n    app: z\n')" \
    || fail "_csa_docs failed"
  [[ "$(jq -c '{l, s, n, lk}' <<< "${docs}" | paste -sd' ')" == '{"l":"rbac.authorization.k8s.io/v1 ClusterRoleBinding a/operator","s":"","n":"operator","lk":[]} {"l":"v1 ConfigMap mon/n","s":"mon","n":"n","lk":["2","app"]}' ]] \
    || fail "docs: ${docs}"
  read=$'O\trbac.authorization.k8s.io/v1\tClusterRoleBinding\t\toperator\nM\tkubectl-client-side-apply\tUpdate\t\trbac.authorization.k8s.io/v1\t\t{"f:kubectl.kubernetes.io/last-applied-configuration":{}}\n'
  got="$(bootstrap::_csa_objects "${CRB}" "${read}" | cut -f4)" || fail "_csa_objects failed"
  [[ "${got}" == '"rbac.authorization.k8s.io/v1 ClusterRoleBinding a/operator"' ]] || fail "the label of the match: ${got}"
  got="$(jq -n -r "${_BOOTSTRAP_HOOK_SCOPE_JQ}"'[("a" | objns("rbac.authorization.k8s.io"; "ClusterRoleBinding")), ("a" | objns("rbac.authorization.k8s.io"; "clusterrolebinding")),
    ("x" | objns(""; "Namespace")), ("a" | objns("rbac.authorization.k8s.io"; "RoleBinding")), ("a" | objns("example.com"; "ClusterRoleBinding"))] | join(",")')"
  [[ "${got}" == ',,,a,a' ]] || fail "objns: ${got}"
}

# The twin of the cluster-scoped cases of TestApplyOneHelmHookFailures: the
# request of a ClusterRoleBinding hook has no namespace, so it finds its
# live copy, and the delete has no namespace in its path.
@test "Helm hooks: a hook ClusterRoleBinding with a namespace in the manifest finds its live copy" {
  _std_api
  HOOK_READ="${CRB_READ}" _recreate "${CRB}"
  _expect 0 "api /apis/${RBAC}/v1,get,create-dry,delete ${CRB_PATH},wait" "" "ClusterRoleBinding operator"
  [[ "$(jq -r '.metadata.name' "${BATS_TEST_TMPDIR}/create-dry.stdin")" == operator-lodry ]] || fail "the dry run got: $(cat "${BATS_TEST_TMPDIR}/create-dry.stdin")"
}

# The twin of the dry-run cases of TestApplyOneHelmHookFailures: a new copy
# that the server refuses (a Job with restartPolicy Always, a
# ClusterRoleBinding with a bad roleRef), or other objects that it
# refuses, stop the entry before the first delete, and lo does not print
# the kubectl message.
@test "Helm hooks: a server dry run that fails stops the entry before the first delete" {
  _std_api
  HOOK_READ="${READ_JOB}" _recreate "${JOB/restartPolicy: Never/restartPolicy: Always}"
  _expect 1 "api /apis/batch/v1,get,create-dry" \
    "[error] bootstrap: mon: Helm hook Job mon/patch: the server dry run of a new copy failed (kubectl create exited 1), so lo deletes no live copy and does not apply the entry${DRY_HIDDEN}"
  _again
  HOOK_READ="${CRB_READ}" _recreate "${CRB/  kind: ClusterRole/  kind: Bad}"
  _expect 1 "api /apis/${RBAC}/v1,get,create-dry" \
    "[error] bootstrap: mon: Helm hook ClusterRoleBinding operator: the server dry run of a new copy failed (kubectl create exited 1), so lo deletes no live copy and does not apply the entry${DRY_HIDDEN}"
  _again
  HOOK_READ="${READ}" HOOK_DRYAPPLY_ERR='Error from server (Invalid): ConfigMap "plain" is invalid: CANARY-HOOK-READ' _recreate "${FIXTURE}"
  _expect 1 "api /apis/batch/v1,api /api/v1,get,apply-dry" "${DRY_OTHER}"
  _again
  HOOK_READ="${READ}" HOOK_DRYAPPLY_ERR=$'Error from server (InternalError): failed calling webhook "x"\nError from server (Invalid): CANARY-HOOK-READ' _recreate "${FIXTURE}"
  _expect 1 "api /apis/batch/v1,api /api/v1,get,apply-dry" "${DRY_OTHER}"
  [[ ! -e "${BATS_TEST_TMPDIR}/deleted" ]] || fail "deleted: $(cat "${BATS_TEST_TMPDIR}/deleted")"
}

# The twin of TestHookDryRunExcuses. Each case is "<name>|<rc>|<manifest
# variable>|<dry-run error>".
@test "Helm hooks: the dry run of the other objects lets the apply handle a missing CRD or namespace of the entry, a webhook, an immutable or terminating object" {
  local thing=$'apiVersion: example.com/v1\nkind: Thing\nmetadata:\n  name: one\n  namespace: mon\n'
  local ns=$'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: new\n'
  local crd
  crd="$(yq 'select(.kind == "CustomResourceDefinition")' <<< "${FIXTURE}")"
  local -A man=([fixture]="${FIXTURE}" [ns]="${ns}"$'---\n'"${FIXTURE}" [crd]="${crd}"$'\n---\n'"${JOB}"$'\n---\n'"${thing}" [nocrd]="${JOB}"$'\n---\n'"${thing}")
  local c name want_rc m dry
  for c in "a webhook that is not ready|0|fixture|Warning: x"$'\n''Error from server (InternalError): Internal error occurred: failed calling webhook "v.example.com": CANARY-HOOK-READ' \
    "an immutable object|0|fixture|The StatefulSet \"db\" is invalid: spec: Forbidden: field is immutable CANARY-HOOK-READ" \
    "a terminating object|0|fixture|Error from server (Forbidden): unable to create new content in namespace mon because it is being terminated CANARY-HOOK-READ" \
    "a missing namespace with a Namespace|0|ns|Error from server (NotFound): namespaces \"new\" not found" \
    "a missing namespace with no Namespace|1|fixture|Error from server (NotFound): namespaces \"new\" not found" \
    "a missing CRD with a CRD|0|crd|" \
    "a missing CRD with no CRD|1|nocrd|"; do
    IFS='|' read -r name want_rc m dry <<< "${c}"
    [[ "${name}" != "a webhook that is not ready" ]] || dry="${c#*|*|*|}"
    _again
    rm -f "${BATS_TEST_TMPDIR}/deleted"
    _std_api
    HOOK_READ="${READ_JOB}" HOOK_DRYAPPLY_ERR="${dry}" _recreate "${man[${m}]}"
    if [[ "${want_rc}" == 0 ]]; then
      [[ "${rc}" == 0 && "$(cat "${BATS_TEST_TMPDIR}/err")" == *"${DRY_WARN}"* && "$(cat "${BATS_TEST_TMPDIR}/calls")" == *"delete ${JOB_PATH}"* ]] \
        || fail "${name}: rc ${rc}, calls $(paste -sd, "${BATS_TEST_TMPDIR}/calls"), stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
    else
      [[ "${rc}" == 1 && "$(cat "${BATS_TEST_TMPDIR}/err")" == *"${DRY_OTHER}" && "$(tail -n1 "${BATS_TEST_TMPDIR}/calls")" == apply-dry ]] \
        || fail "${name}: rc ${rc}, calls $(paste -sd, "${BATS_TEST_TMPDIR}/calls"), stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
    fi
    [[ "$(cat "${BATS_TEST_TMPDIR}/err")" != *CANARY* ]] || fail "${name}: lo printed the kubectl output"
  done
}

# The twin of TestHookDryRunShowsTheMessageUnderTheOptIn.
@test "Helm hooks: under LO_SHOW_SENSITIVE_OUTPUT=1 a dry run that failed shows the kubectl message" {
  _std_api
  HOOK_READ="${READ_JOB}" LO_SHOW_SENSITIVE_OUTPUT=1 _recreate "${JOB/restartPolicy: Never/restartPolicy: Always}"
  [[ "${rc}" == 1 && "$(cat "${BATS_TEST_TMPDIR}/err")" == '[warn] bootstrap: LO_SHOW_SENSITIVE_OUTPUT=1: lo shows the kubectl message of the dry run, which can quote a value of the manifest
The Job "patch-lodry" is invalid: spec.template.spec.restartPolicy: Required value: valid values: "OnFailure", "Never" (CANARY-HOOK-VALUE)
[error] bootstrap: mon: Helm hook Job mon/patch: the server dry run of a new copy failed (kubectl create exited 1), so lo deletes no live copy and does not apply the entry' ]] \
    || fail "rc ${rc}, stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
  [[ "$(paste -sd, "${BATS_TEST_TMPDIR}/calls")" != *delete* ]] || fail "a delete: $(paste -sd, "${BATS_TEST_TMPDIR}/calls")"
}

# The twin of TestHookDryName: the temporary name is the name cut to 57
# characters with no - or . at the end of the cut, then -lodry.
@test "Helm hooks: the dry run of a new copy has the temporary name" {
  local c name want
  for c in "$(printf 'a%.0s' {1..56})-bcccccccccc|$(printf 'a%.0s' {1..56})-lodry" \
    "$(printf 'x%.0s' {1..63})|$(printf 'x%.0s' {1..57})-lodry" \
    "$(printf 'y%.0s' {1..55}).-z|$(printf 'y%.0s' {1..55})-lodry"; do
    name="${c%|*}" want="${c#*|}"
    _again
    rm -f "${BATS_TEST_TMPDIR}/deleted"
    _std_api
    HOOK_READ="H\\tbatch/v1\\tJob\\tmon\\t${name}\\tu-1\\t42\\thook\\n" _recreate "${JOB/name: patch/name: ${name}}"
    [[ "${rc}" == 0 && "$(jq -r '.metadata.name' "${BATS_TEST_TMPDIR}/create-dry.stdin")" == "${want}" ]] \
      || fail "${name}: rc ${rc}, the dry run got $(cat "${BATS_TEST_TMPDIR}/create-dry.stdin")"
  done
}

# The Go twin reads the whole read first: a line of another shape after a
# live object without the annotation gives no [warn] line before the
# [error] line.
@test "Helm hooks: a read with a line of another shape gives no line of an earlier copy" {
  _std_api
  HOOK_READ="${READ}"'<no value>\n' _recreate "${FIXTURE}"
  _expect 1 "api /apis/batch/v1,api /api/v1,get" "${SHAPE_FAIL}"
  [[ "$(cat "${BATS_TEST_TMPDIR}/err")" == "${SHAPE_FAIL}" ]] || fail "stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
}

# The twin of TestPlanHooksKeyTwoTimes: a key two times in a map keeps its
# last value, as in Go and kubectl (yq, then jq).
@test "Helm hooks: a key two times in a map keeps its last value" {
  local _hk_manifest _hk_recreate _hk_drop _hk_run _hk_left manifest nl=$'\n'
  manifest="${JOB/  name: patch/  name: old${nl}  name: patch}"
  manifest="${manifest/    helm.sh\/hook: pre-install/    helm.sh\/hook: test${nl}    helm.sh\/hook: pre-install}"
  bootstrap::_hooks_plan mon "${manifest}" 2>/dev/null || fail "_hooks_plan failed"
  [[ "${_hk_recreate}" == '["batch/v1 Job mon/patch"]' && "${_hk_left}" == 0 ]] || fail "recreate ${_hk_recreate}, left ${_hk_left}"
  _std_api
  HOOK_READ="${READ_JOB}" _recreate "${manifest}"
  _expect 0 "api /apis/batch/v1,get,create-dry,delete ${JOB_PATH},wait" "" "Job mon/patch"
  [[ "$(jq -c '.metadata' "${BATS_TEST_TMPDIR}/create-dry.stdin")" == '{"name":"patch-lodry","namespace":"mon","annotations":{"helm.sh/hook":"pre-install"}}' ]] \
    || fail "the dry run got: $(cat "${BATS_TEST_TMPDIR}/create-dry.stdin")"
}
