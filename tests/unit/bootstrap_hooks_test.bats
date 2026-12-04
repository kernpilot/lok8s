#!/usr/bin/env bats
# bootstrap_hooks_test.bats: the Helm hooks of an entry
# (bootstrap::_hook_objects, bootstrap::_hooks_plan,
# bootstrap::_hooks_recreate and their helpers in libs/bootstrap). The Go
# twins are in internal/bootstrap/helmhooks.go, their tests in
# helmhooks_test.go: the fixtures below are the same, and the class cases
# and the cases of the dry run come from one file each
# (tests/fixtures/helm-hook-classes.txt, helm-hook-dry-errors.txt). kubectl
# is a function of each test that records its calls, its argv and its
# stdin.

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
  unset DEBUG _BS_SCHED_DIR _BS_LIVE_FD _BS_HOOK_GONE LO_SHOW_SENSITIVE_OUTPUT
}

teardown() {
  teardown_tmpdir
}

# The render of an entry: a ConfigMap with no hook, then one hook of each
# class, an empty hook value, and a ConfigMap with another annotation of
# Helm. Each object is valid: the fake API server (_fake_refuse) takes it.
# A value of the hook that is not a string is no hook ("the name of a hook
# is escaped"): the API server refuses such an annotation.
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
    helm.sh/hook-weight: "1"'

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
# off, the end of each [error] line of a dry run, and the [error] line of
# the dry run of the Role of ROLE, which the server does not serve (the
# entry holds no CRD of its kind).
DRY_HIDDEN='. lo does not show the kubectl message: it can quote a value of the manifest. To see it, run again with LO_SHOW_SENSITIVE_OUTPUT=1'
DRY_FAIL='lo deletes no live copy of a Helm hook and does not apply the entry'
DRY_ROLE="[error] bootstrap: mon: Role mon/t: the server dry run failed (kubectl apply exited 1), so ${DRY_FAIL}${DRY_HIDDEN}"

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

# The [error] line of an entry whose apply failed after the delete of the
# Job of READ.
MISSING_JOB="[error] bootstrap: mon: lo deleted the live copies of the Helm hooks Job mon/patch, and the apply that creates them again failed, so they can be missing: to check, read ${JOB_PATH} with kubectl get --raw, and run the entry again to create them"

# The objects of the tests of the verdicts of the dry run (the Go twins:
# hookCRD, hookThing, hookNSNew, hookSvc, hookCM, hookSecret): a CRD of the
# kind Thing (example.com, served at v1 and at v1alpha1, which it does not
# store, not at v1beta1), an object of that kind, a Namespace, a Service, a
# ConfigMap and a Secret (TLS, with its keys; SECRET_NO_KEY: with no key).
# WEBHOOK_ERR: the server cannot call the webhook of the Service
# mon/hook-svc.
CRD='apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: things.example.com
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
  - name: v1beta1
    served: false
    storage: false
  - name: v1alpha1
    served: true
    storage: false'
THING='apiVersion: example.com/v1
kind: Thing
metadata:
  name: one
  namespace: mon'
NS_NEW='apiVersion: v1
kind: Namespace
metadata:
  name: new'
SVC='apiVersion: v1
kind: Service
metadata:
  name: hook-svc
  namespace: mon
spec:
  ports:
  - port: 443'
CM='apiVersion: v1
kind: ConfigMap
metadata:
  name: c
  namespace: mon'
SECRET_NO_KEY='apiVersion: v1
kind: Secret
metadata:
  name: c
  namespace: mon
type: kubernetes.io/tls'
SECRET="${SECRET_NO_KEY}"'
data:
  tls.crt: eA==
  tls.key: eA=='
WEBHOOK_ERR='Error from server (InternalError): Internal error occurred: failed calling webhook "v.example.com": failed to call webhook: Post "https://hook-svc.mon.svc:443/validate?timeout=10s": dial tcp 10.0.0.1:443: connect: connection refused'
IMMUTABLE_ERR='The Secret "c" is invalid: type: Invalid value: "kubernetes.io/tls": field is immutable'
# SEALED_ERR: the error of a change of the data of a Secret c with
# immutable: true (the Go twin: hookSealedErr).
SEALED_ERR='The Secret "c" is invalid: data: Forbidden: field is immutable when `immutable` is set'
# RACE_ERR: the error of an apply before a CRD is ready (the Go twin:
# hookRaceErr). The entry applies again.
RACE_ERR='error: resource mapping not found for name: "one" namespace: "mon" from "STDIN": no matches for kind "Thing" in version "example.com/v1"
ensure CRDs are installed first'

# _docs <doc>...: the documents of a manifest, joined with ---.
_docs() {
  local out="${1}" doc
  shift
  for doc in "$@"; do out+=$'\n---\n'"${doc}"; done
  printf '%s\n' "${out}"
}

# _dry_excused <object>: the [warn] line of an object whose dry run lo
# excuses. _dry_error <object> <why>: the [error] line of an object whose
# dry run makes the entry fail, with the opt-in off.
_dry_excused() {
  printf '[warn] bootstrap: mon: %s: the server dry run found a missing CRD or namespace that the entry creates, or a webhook whose Service the entry creates: the apply waits for these, so lo goes on' "${1}"
}
_dry_error() {
  printf '[error] bootstrap: mon: %s: %s%s%s' "${1}" "${2}" "${DRY_FAIL}" "${DRY_HIDDEN}"
}

# _dry_err <key> <message>: the dry run of the object with the key <key>
# (<namespace>/<name>, or the name alone for each namespace; alone or with
# others, not a new copy) prints <message> on stderr and exits 1.
_dry_err() {
  mkdir -p "${BATS_TEST_TMPDIR}/dryerr"
  printf '%s\n' "${2}" > "${BATS_TEST_TMPDIR}/dryerr/${1//\//_}"
}

# _immutable <namespace>/<name> <message>: the apply (not a dry run) of the
# object with this key prints <message> on stderr and exits 1 while the old
# copy is live (a field that is immutable).
_immutable() {
  mkdir -p "${BATS_TEST_TMPDIR}/immutable"
  printf '%s\n' "${2}" > "${BATS_TEST_TMPDIR}/immutable/${1//\//_}"
}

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
# group (with Secret and Service), batch, apps, apiextensions and rbac
# (with no Role: the cases of a kind at another version use it).
_std_api() {
  _api /api/v1 '{"kind":"APIResourceList","groupVersion":"v1","resources":[{"name":"configmaps","kind":"ConfigMap","namespaced":true},{"name":"namespaces","kind":"Namespace","namespaced":false},{"name":"namespaces/status","kind":"Namespace","namespaced":false},{"name":"pods","kind":"Pod","namespaced":true},{"name":"persistentvolumeclaims","kind":"PersistentVolumeClaim","namespaced":true},{"name":"persistentvolumes","kind":"PersistentVolume","namespaced":false},{"name":"serviceaccounts","kind":"ServiceAccount","namespaced":true},{"name":"serviceaccounts/token","kind":"TokenRequest","namespaced":true},{"name":"secrets","kind":"Secret","namespaced":true},{"name":"services","kind":"Service","namespaced":true}]}'
  _api /apis/batch/v1 '{"kind":"APIResourceList","groupVersion":"batch/v1","resources":[{"name":"jobs","singularName":"job","kind":"Job","namespaced":true,"verbs":["delete"]},{"name":"jobs/status","kind":"Job","namespaced":true}]}'
  _api /apis/apps/v1 '{"kind":"APIResourceList","groupVersion":"apps/v1","resources":[{"name":"statefulsets","kind":"StatefulSet","namespaced":true}]}'
  _api /apis/apiextensions.k8s.io/v1 '{"kind":"APIResourceList","groupVersion":"apiextensions.k8s.io/v1","resources":[{"name":"customresourcedefinitions","kind":"CustomResourceDefinition","namespaced":false}]}'
  _api /apis/rbac.authorization.k8s.io/v1 '{"kind":"APIResourceList","groupVersion":"rbac.authorization.k8s.io/v1","resources":[{"name":"clusterroles","kind":"ClusterRole","namespaced":false},{"name":"clusterrolebindings","kind":"ClusterRoleBinding","namespaced":false},{"name":"rolebindings","kind":"RoleBinding","namespaced":true}]}'
}

# _fake_refuse <file>: the twin of hookHandler.refuse. Prints the error of
# each object of the stream in <file> that an API server refuses, as
# kubectl prints it, and returns 1 when it refuses one: an object of a kind
# that the API of _api does not serve, an annotation that is not a string,
# and an invalid Job, Pod, TLS Secret, CustomResourceDefinition or
# (Cluster)RoleBinding (with the canary in the message).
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
      | ((.metadata // {}).annotations // {}) as $a
      | if ($a | type) == "object" and any($a[]; type != "string") then "metadata.annotations: Invalid value: the value of an annotation must be a string"
        elif $g == "batch" and $k == "Job" then
          (.spec.template.spec // {}) as $s
          | if ($s.restartPolicy != "Never" and $s.restartPolicy != "OnFailure") then "spec.template.spec.restartPolicy: Required value: valid values: \"OnFailure\", \"Never\""
            elif (($s.containers // []) | length) == 0 then "spec.template.spec.containers: Required value" else "" end
        elif $g == "" and $k == "Pod" then (if ((.spec.containers // []) | length) == 0 then "spec.containers: Required value" else "" end)
        elif $g == "" and $k == "Secret" and .type == "kubernetes.io/tls" then
          (if ((.data // {})["tls.crt"] // "") == "" then "data[tls.crt]: Required value" else "" end)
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
# "read", "get", "apply-dry", "tmp-get", "copy-dry", "delete <path>",
# "wait"), each argv (with the KUBERC that it got) in argv, and the stdin
# of each call, one after the other, in <call>.stdin (get.stdin,
# delete.stdin and so on). get --raw answers as _api set it. The read of
# the field managers ("read": get -f - with --show-managed-fields) prints
# HOOK_CSA_READ (printf %b). The read of the live copies prints the lines
# of HOOK_READ (printf %b) whose copy is not in deleted; with HOOK_READ_ERR
# it prints that on stderr and exits 1. After the call HOOK_RACE_AT (a
# client-side writer writes the hook), the reads print HOOK_CSA_AFTER and
# HOOK_READ_AFTER. The read of a temporary name ("tmp-get": get -f -
# --ignore-not-found -o name) keeps its stdin in tmp.last and the name in
# tmp-names, and prints HOOK_TMP_OUT; with HOOK_TMP_ERR it prints that on
# stderr and exits 1. A server dry run must have the args of the apply
# (apply --server-side --force-conflicts --dry-run=server -f -). The dry
# run whose stdin is tmp.last is the dry run of a new copy ("copy-dry"):
# it must get one object with a name that ends in -lodry (or -lodrx), else
# it touches bad_copy and exits 9; with HOOK_COPY_ERR it prints that on
# stderr and exits 1. Another dry run ("apply-dry": the other objects, or
# one of them) writes the names of its objects to a line of
# apply-dry.names and its stdin to apply-dry.<number of that line>, prints
# HOOK_BATCH_ERR and exits 1 when that is set and it gets more than one
# object, and prints the message of _dry_err of the first of its objects
# that has one and exits 1. Each dry run refuses what _fake_refuse refuses.
# The apply (apply --server-side --force-conflicts -f -, the pass of the
# real kapply::apply) with HOOK_RACE_APPLY prints RACE_ERR (a CRD that is
# not ready) and exits 1 the first time. Else it makes each object live
# again (_fake_apply); for an object with a message of _immutable that replace
# did not create again, it prints that message, and for an object whose
# create replace refused, HOOK_CREATE_ERR; then it exits 1. replace
# --force -f - writes the key <namespace>/<name> of each object of its
# stdin to replaced (the delete), then creates them: with HOOK_CREATE_ERR
# the server refuses the create (it prints HOOK_CREATE_ERR, the keys go to
# refused_create, exit 1), else the keys go to recreated. A delete must have the args "-f -" and a
# DeleteOptions with the preconditions uid and resourceVersion and the
# policy Background on stdin, else it touches bad_delete and exits 9. The
# delete of the path HOOK_DELETE_ERR_PATH prints HOOK_DELETE_ERR on stderr
# and exits 1; the delete of the path HOOK_DELETE_LOST_PATH deletes the
# copy and exits 1 with an EOF (the answer is lost); another delete works.
# A path that a delete deleted (also at a NotFound) goes to deleted: the
# copy stays gone for the next read. The wait exits HOOK_WAIT_RC (0). At
# the call HOOK_CANCEL_AT, kubectl removes the dir _BS_SCHED_DIR (the
# cancel of the scheduler). At the call HOOK_HANG_AT, it touches hang and
# then waits ten seconds (a worker that the scheduler stops).
_kubectl() {
  kubectl() {
    local d="${BATS_TEST_TMPDIR}" call n
    printf '%s\n' "KUBERC=${KUBERC-<unset>} $*" >> "${d}/argv"
    case " $* " in
      *" get --raw "*) call="api ${5}" ;;
      *" get -f - --ignore-not-found --show-managed-fields "*) call=read ;;
      *" get -f - --ignore-not-found -o name ") call=tmp-get ;;
      *" get -f - "*) call=get ;;
      *" apply --server-side --force-conflicts --dry-run=server -f - ") call=apply-dry ;;
      *" delete --raw "*) call="delete ${5}" ;;
      *" wait --for=delete -f - "*) call=wait ;;
      *" apply --server-side --force-conflicts -f - ") call=apply ;;
      *" replace --force -f - ") call=replace ;;
      *) return 9 ;;
    esac
    : > "${d}/in"
    [[ "${call}" == api* ]] || cat > "${d}/in"
    [[ "${call}" != apply-dry || ! -e "${d}/tmp.last" ]] || ! cmp -s "${d}/in" "${d}/tmp.last" || call=copy-dry
    printf '%s\n' "${call}" >> "${d}/calls"
    [[ "${call}" == api* ]] || cat "${d}/in" >> "${d}/${call%% *}.stdin"
    [[ -z "${HOOK_RACE_AT:-}" || "${call}" != "${HOOK_RACE_AT}" ]] || touch "${d}/raced"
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
      read)
        if [[ -e "${d}/raced" ]]; then printf '%b' "${HOOK_CSA_AFTER:-}"; else printf '%b' "${HOOK_CSA_READ:-}"; fi ;;
      get)
        local read="${HOOK_READ:-}"
        [[ ! -e "${d}/raced" ]] || read="${HOOK_READ_AFTER:-}"
        if [[ -s "${d}/deleted" ]]; then
          printf '%b' "${read}" | awk -F'\t' -v del="${d}/deleted" '
            BEGIN { while ((getline l < del) > 0) gone[l] = 1 }
            NF == 8 && $5 != "" {
              p = (index($2, "/") ? "/apis/" : "/api/") $2
              if ($4 != "") p = p "/namespaces/" $4
              if ((p "/" tolower($3) "s/" $5) in gone) next
            }
            { print }'
        else
          printf '%b' "${read}"
        fi
        if [[ -n "${HOOK_READ_ERR:-}" ]]; then
          printf '%s\n' "${HOOK_READ_ERR}" >&2
          return 1
        fi ;;
      tmp-get)
        cp "${d}/in" "${d}/tmp.last"
        yq -o=json -I=0 'select(. != null and tag == "!!map")' < "${d}/in" | jq -r '.metadata.name // ""' >> "${d}/tmp-names"
        printf '%s' "${HOOK_TMP_OUT:-}"
        if [[ -n "${HOOK_TMP_ERR:-}" ]]; then
          printf '%s\n' "${HOOK_TMP_ERR}" >&2
          return 1
        fi ;;
      copy-dry)
        rm -f "${d}/tmp.last"
        n="$(yq -o=json -I=0 'select(. != null and tag == "!!map")' < "${d}/in" | jq -s -r 'if length == 1 then .[0].metadata.name else "" end')"
        if [[ "${n}" != *-lodry && "${n}" != *-lodrx ]]; then
          touch "${d}/bad_copy"
          return 9
        fi
        if [[ -n "${HOOK_COPY_ERR:-}" ]]; then
          printf '%s\n' "${HOOK_COPY_ERR}" >&2
          return 1
        fi
        _fake_refuse "${d}/in" || return 1 ;;
      apply-dry)
        yq -o=json -I=0 'select(. != null and tag == "!!map")' < "${d}/in" | jq -s -r 'map(.metadata.name // "") | join(",")' >> "${d}/apply-dry.names"
        cp "${d}/in" "${d}/apply-dry.$(wc -l < "${d}/apply-dry.names" | tr -d ' ')"
        if [[ -n "${HOOK_BATCH_ERR:-}" ]] && (( $(yq -o=json -I=0 'select(. != null and tag == "!!map")' < "${d}/in" | jq -s length) > 1 )); then
          printf '%s\n' "${HOOK_BATCH_ERR}" >&2
          return 1
        fi
        local k f
        while IFS= read -r k; do
          n="${k#*/}"
          for f in "${d}/dryerr/${k%%/*}_${n}" "${d}/dryerr/${n}"; do
            if [[ -n "${n}" && -e "${f}" ]]; then
              cat "${f}" >&2
              return 1
            fi
          done
        done < <(_fake_keys "${d}/in")
        _fake_refuse "${d}/in" || return 1 ;;
      apply)
        local k rc=0
        if [[ -n "${HOOK_RACE_APPLY:-}" && ! -e "${d}/race_done" ]]; then
          touch "${d}/race_done"
          printf '%s\n' "${RACE_ERR}" >&2
          return 1
        fi
        _fake_apply "$(cat "${d}/in")"
        while IFS= read -r k; do
          if grep -qxF -- "${k}" "${d}/refused_create" 2>/dev/null; then
            printf '%s\n' "${HOOK_CREATE_ERR}" >&2
            rc=1
          elif [[ -e "${d}/immutable/${k//\//_}" ]] && ! grep -qxF -- "${k}" "${d}/recreated" 2>/dev/null; then
            cat "${d}/immutable/${k//\//_}" >&2
            rc=1
          fi
        done < <(_fake_keys "${d}/in")
        return "${rc}" ;;
      replace)
        _fake_keys "${d}/in" >> "${d}/replaced"
        if [[ -n "${HOOK_CREATE_ERR:-}" ]]; then
          _fake_keys "${d}/in" >> "${d}/refused_create"
          printf '%s\n' "${HOOK_CREATE_ERR}" >&2
          return 1
        fi
        _fake_keys "${d}/in" >> "${d}/recreated" ;;
      delete*)
        if [[ $# != 7 || "${6}" != -f || "${7}" != - ]] || ! jq -e '.kind == "DeleteOptions" and .apiVersion == "v1"
            and (.preconditions.uid | type == "string" and length > 0)
            and (.preconditions.resourceVersion | type == "string" and length > 0)
            and .propagationPolicy == "Background"' "${d}/in" >/dev/null 2>&1; then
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
        return "${HOOK_WAIT_RC:-0}" ;;
    esac
  }
}

# _fake_keys <file>: the key <namespace>/<name> of each object of the
# stream in <file>, one on each line.
_fake_keys() {
  yq -o=json -I=0 'select(. != null and tag == "!!map")' < "${1}" | jq -r '(.metadata.namespace // "") + "/" + (.metadata.name // "")'
}

# _recreate <manifest>: the plan and then the recreate of <manifest> for
# the entry mon with the kubeconfig /kc, with _kubectl; what the entry
# applies is the manifest of the plan. rc gets the rc of the recreate; out
# and err its stdout and stderr; gone the copies that are gone (_hk_gone)
# and maybe the copies that can be gone (_hk_maybe), joined with commas.
_recreate() {
  local _hk_manifest _hk_recreate _hk_drop _hk_run _hk_left
  local -a _hk_gone=() _hk_maybe=() _hk_gone_paths=() _hk_maybe_paths=()
  bootstrap::_hooks_plan mon "${1}" 2>/dev/null || fail "_hooks_plan failed"
  _kubectl
  rc=0
  bootstrap::_hooks_recreate mon /kc "${1}" "${_hk_manifest}" > "${BATS_TEST_TMPDIR}/out" 2> "${BATS_TEST_TMPDIR}/err" || rc=$?
  ( IFS=,; printf '%s' "${_hk_gone[*]-}" ) > "${BATS_TEST_TMPDIR}/gone"
  ( IFS=,; printf '%s' "${_hk_maybe[*]-}" ) > "${BATS_TEST_TMPDIR}/maybe"
}

# _again: a new run against the same fake: the calls, the argv, the
# stdins, the errors of _dry_err and the race go, the deleted copies stay
# deleted.
_again() {
  rm -f "${BATS_TEST_TMPDIR}"/{calls,argv,gone,maybe,in,tmp.last,tmp-names,raced,race_done,apply-dry.names,replaced,recreated,refused_create}
  rm -f "${BATS_TEST_TMPDIR}"/apply-dry.[0-9]*
  rm -f "${BATS_TEST_TMPDIR}"/{read,get,tmp-get,apply-dry,copy-dry,delete,wait,apply,replace}.stdin
  rm -rf "${BATS_TEST_TMPDIR}/dryerr" "${BATS_TEST_TMPDIR}/immutable"
}

# _expect <rc> <calls> <end of stderr> [<gone>] [<maybe>]: the result of
# _recreate. calls, gone and maybe are joined with commas; gone and maybe
# are empty when not given. lo printed no kubectl output, each delete had
# its DeleteOptions, and each dry run of a new copy its temporary name. No
# dry run and no read of a temporary name came after a delete.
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
  [[ "${err}" != *CANARY* && "${err}" != *'" deleted'* ]] || fail "lo printed the kubectl output: ${err}"
  [[ ! -s "${BATS_TEST_TMPDIR}/out" ]] || fail "stdout: $(cat "${BATS_TEST_TMPDIR}/out")"
  [[ ! -e "${BATS_TEST_TMPDIR}/bad_delete" ]] || fail "a delete came with no DeleteOptions on stdin"
  [[ ! -e "${BATS_TEST_TMPDIR}/bad_copy" ]] || fail "a dry run of a new copy came with no temporary name"
  [[ "${calls}" != *delete*-dry* && "${calls}" != *delete*tmp-get* ]] || fail "a dry run after a delete: ${calls}"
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

# JOB_COPY: the new copy of the Job of the fixture that the dry run sends
# (the Go twin: hookJobCopy): its YAML with the temporary name in double
# quotes. Each value keeps its text and its style; yq and Go indent the
# items of a list.
JOB_COPY='apiVersion: batch/v1
kind: Job
metadata:
  name: "patch-lodry"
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
'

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
KUBERC=off --kubeconfig /kc get -f - --ignore-not-found -o name
KUBERC=off --kubeconfig /kc apply --server-side --force-conflicts --dry-run=server -f -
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
  # The read of the temporary name and the dry run of the new copy get the
  # bytes of the Go twin (hookJobCopy).
  [[ "$(cat "${BATS_TEST_TMPDIR}/copy-dry.stdin"; printf .)" == "${JOB_COPY}." ]] \
    && cmp -s "${BATS_TEST_TMPDIR}/tmp-get.stdin" "${BATS_TEST_TMPDIR}/copy-dry.stdin" \
    || fail "the dry run of the new copy got: $(cat "${BATS_TEST_TMPDIR}/copy-dry.stdin")"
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
  _expect 0 "api /apis/batch/v1,api /api/v1,get,apply-dry,tmp-get,copy-dry,tmp-get,copy-dry,delete ${JOB_PATH},delete ${SA_PATH},wait" "" "Job mon/patch,ServiceAccount mon/patch-sa"
  [[ "$(cat "${BATS_TEST_TMPDIR}/delete.stdin"; printf .)" == '{"kind":"DeleteOptions","apiVersion":"v1","preconditions":{"uid":"u-1","resourceVersion":"42"},"propagationPolicy":"Background"}
{"kind":"DeleteOptions","apiVersion":"v1","preconditions":{"uid":"u-2","resourceVersion":"7"},"propagationPolicy":"Background"}
.' ]] || fail "the deletes got: $(cat "${BATS_TEST_TMPDIR}/delete.stdin")"
  [[ "$(cat "${BATS_TEST_TMPDIR}/wait.stdin"; printf .)" == '{"apiVersion":"batch/v1","kind":"Job","metadata":{"name":"patch","namespace":"mon"}}
{"apiVersion":"v1","kind":"ServiceAccount","metadata":{"name":"patch-sa","namespace":"mon"}}
.' ]] || fail "the wait got: $(cat "${BATS_TEST_TMPDIR}/wait.stdin")"
}

# The re-apply of a parked entry: the first run deletes the copies of
# READ_TWO and keeps them in the memory of the entry (the file
# _BS_HOOK_GONE). The apply that failed created them again: the Job with a
# new uid. The second run keeps that copy with a [warn] line and does not
# delete it, and it deletes the ServiceAccount, whose uid is the uid of the
# memory, as before. With no memory, the run deletes both. The Go twin:
# TestRecreateHooksKeepsACopyAfterItsDelete.
@test "Helm hooks: a re-apply keeps a copy that came after its delete in this run" {
  local again='H\tbatch/v1\tJob\tmon\tpatch\tu-11\t50\thook\nH\tv1\tServiceAccount\tmon\tpatch-sa\tu-2\t7\thook\n'
  local kept='[warn] bootstrap: mon: Job mon/patch: lo deleted the live copy earlier in this run, and this copy came after that delete (for example from the apply that failed), so lo does not delete it again and the apply updates it in place'
  local both="api /apis/batch/v1,api /api/v1,get,apply-dry,tmp-get,copy-dry,tmp-get,copy-dry,delete ${JOB_PATH},delete ${SA_PATH},wait"
  local _BS_HOOK_GONE="${BATS_TEST_TMPDIR}/memory"
  _std_api
  HOOK_READ="${READ_TWO}" _recreate "${FIXTURE}"
  _expect 0 "${both}" "" "Job mon/patch,ServiceAccount mon/patch-sa"
  [[ "$(cat "${_BS_HOOK_GONE}")" == '{"g":"batch","k":"Job","s":"mon","n":"patch","u":"u-1"}
{"g":"","k":"ServiceAccount","s":"mon","n":"patch-sa","u":"u-2"}' ]] || fail "the memory: $(cat "${_BS_HOOK_GONE}")"
  # The apply that failed created the copies again.
  _again; rm -f "${BATS_TEST_TMPDIR}/deleted"
  HOOK_READ="${again}" _recreate "${FIXTURE}"
  _expect 0 "api /apis/batch/v1,api /api/v1,get,apply-dry,tmp-get,copy-dry,delete ${SA_PATH},wait" "" "ServiceAccount mon/patch-sa"
  grep -qxF -- "${kept}" "${BATS_TEST_TMPDIR}/err" || fail "no [warn] line of the kept copy: $(cat "${BATS_TEST_TMPDIR}/err")"
  # With no memory, the run deletes both.
  _again; rm -f "${BATS_TEST_TMPDIR}/deleted"
  _BS_HOOK_GONE='' HOOK_READ="${again}" _recreate "${FIXTURE}"
  _expect 0 "${both}" "" "Job mon/patch,ServiceAccount mon/patch-sa"
  ! grep -qF -- 'came after that delete' "${BATS_TEST_TMPDIR}/err" || fail "a [warn] line with no memory: $(cat "${BATS_TEST_TMPDIR}/err")"
}

# A memory that lo cannot write makes the entry fail after the wait, before
# its apply: without the memory, a re-apply of the entry would delete a
# copy that the apply creates. lo writes the whole memory to a new file and
# renames it: a write that fails leaves the old memory as it was. The Go
# twin keeps the memory in a slice, and no write of it can fail.
@test "Helm hooks: a memory that lo cannot write stops the entry before its apply" {
  local both="api /apis/batch/v1,api /api/v1,get,apply-dry,tmp-get,copy-dry,tmp-get,copy-dry,delete ${JOB_PATH},delete ${SA_PATH},wait"
  local end='[error] bootstrap: mon: lo cannot keep the Helm hook copies that it deleted for a re-apply of the entry, so it does not apply the entry'
  local old='{"g":"","k":"ConfigMap","s":"mon","n":"other","u":"u-9"}'
  # The directory of the memory is gone (as after a cancel).
  local _BS_HOOK_GONE="${BATS_TEST_TMPDIR}/no-dir/memory"
  _std_api
  HOOK_READ="${READ_TWO}" _recreate "${FIXTURE}"
  _expect 1 "${both}" "${end}" "Job mon/patch,ServiceAccount mon/patch-sa"
  [[ ! -e "${BATS_TEST_TMPDIR}/no-dir" ]] || fail "lo made the directory of the memory"
  # The new file cannot be written: the old memory stays as it was.
  _again; rm -f "${BATS_TEST_TMPDIR}/deleted"
  _BS_HOOK_GONE="${BATS_TEST_TMPDIR}/memory"
  printf '%s\n' "${old}" > "${_BS_HOOK_GONE}"
  mkdir "${_BS_HOOK_GONE}.new"
  _std_api
  HOOK_READ="${READ_TWO}" _recreate "${FIXTURE}"
  _expect 1 "${both}" "${end}" "Job mon/patch,ServiceAccount mon/patch-sa"
  [[ "$(cat "${_BS_HOOK_GONE}")" == "${old}" ]] || fail "the memory: $(cat "${_BS_HOOK_GONE}")"
}

# A record of the memory must be an object with the strings g, k, s, n and
# u (k, n and u not empty). A record of another shape makes the entry fail
# before a delete: a record with no u would make lo keep each live copy of
# that place.
@test "Helm hooks: a memory record of another shape stops the entry before a delete" {
  local end='[error] bootstrap: mon: lo cannot read the Helm hook copies that it deleted earlier in this run, so it does not apply the entry'
  local _BS_HOOK_GONE="${BATS_TEST_TMPDIR}/memory" r
  for r in '{"g":"batch","k":"Job","s":"mon","n":"patch"}' \
    '{"g":"batch","k":"Job","s":"mon","n":"patch","u":7}' \
    '{"g":"batch","k":"Job","s":"mon","n":"patch","u":""}' \
    '{"k":"Job","s":"mon","n":"patch","u":"u-0"}' \
    '["batch","Job","mon","patch","u-0"]' \
    '{"g":"batch","k":"Job","s":"mon","n":"patch","u":"u-0"'; do
    _again
    printf '%s\n' "${r}" > "${_BS_HOOK_GONE}"
    _std_api
    HOOK_READ="${READ_TWO}" _recreate "${FIXTURE}"
    _expect 1 "api /apis/batch/v1,api /api/v1,get" "${end}"
  done
  # A record of the right shape goes on.
  _again
  printf '%s\n' '{"g":"batch","k":"Job","s":"mon","n":"patch","u":"u-0"}' > "${_BS_HOOK_GONE}"
  _std_api
  HOOK_READ="${READ_TWO}" _recreate "${FIXTURE}"
  [[ "${rc}" == 0 ]] || fail "rc ${rc}: $(cat "${BATS_TEST_TMPDIR}/err")"
}

@test "Helm hooks: the delete of a cluster-scoped copy has no namespace in its path" {
  _std_api
  HOOK_READ='H\trbac.authorization.k8s.io/v1\tClusterRole\t\tsystem:patch\tu-3\t9\thook\n' \
    _recreate $'apiVersion: rbac.authorization.k8s.io/v1\nkind: ClusterRole\nmetadata:\n  name: system:patch\n  annotations:\n    helm.sh/hook: pre-install\n'
  _expect 0 "api /apis/rbac.authorization.k8s.io/v1,get,tmp-get,copy-dry,delete /apis/rbac.authorization.k8s.io/v1/clusterroles/system:patch,wait" "" "ClusterRole system:patch"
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
    _expect 1 "api /apis/batch/v1,api /api/v1,get,apply-dry,tmp-get,copy-dry,delete ${JOB_PATH}" \
      '[error] bootstrap: mon: lo cannot delete the live copies of the Helm hooks (kubectl delete exited 1), so it does not apply the entry' "" "Job mon/patch"
  done
}

# The twin of TestApplyOneLostDeleteAnswerAndARunAgain: the server deleted
# the copy, and kubectl lost the answer (EOF).
@test "Helm hooks: a lost answer of a delete names the copy as one that can be gone, and a new run creates it" {
  _std_api
  HOOK_READ="${READ}" HOOK_DELETE_LOST_PATH="${JOB_PATH}" _recreate "${FIXTURE}"
  _expect 1 "api /apis/batch/v1,api /api/v1,get,apply-dry,tmp-get,copy-dry,delete ${JOB_PATH}" \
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
  _expect 0 "api /apis/batch/v1,api /api/v1,get,apply-dry,tmp-get,copy-dry,tmp-get,copy-dry,delete ${JOB_PATH},delete ${SA_PATH},wait" \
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
  _expect 1 "api /apis/batch/v1,api /api/v1,get,apply-dry,tmp-get,copy-dry,delete ${JOB_PATH}" \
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
  _expect 1 "api /apis/batch/v1,api /api/v1,get,apply-dry,tmp-get,copy-dry,tmp-get,copy-dry,delete ${JOB_PATH},delete ${SA_PATH}" \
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
  _expect 0 "api /apis/batch/v1,api /api/v1,get,apply-dry,tmp-get,copy-dry,delete ${SA_PATH},wait" "${DEL_SA}" "ServiceAccount mon/patch-sa"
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
  _expect 1 "api /apis/batch/v1,api /api/v1,get,apply-dry,tmp-get,copy-dry,delete ${JOB_PATH},wait" \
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
  _expect 1 "api /apis/batch/v1,api /api/v1,get,apply-dry,tmp-get,copy-dry,tmp-get,copy-dry,delete ${JOB_PATH}" "" "Job mon/patch"
  [[ "$(cat "${BATS_TEST_TMPDIR}/err")" == "${DEL_JOB}" ]] || fail "stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
  # A cancel in a dry run: no delete.
  _again
  mkdir "${dir}"
  rm -f "${BATS_TEST_TMPDIR}/deleted"
  _BS_SCHED_DIR="${dir}" HOOK_CANCEL_AT=copy-dry HOOK_READ="${READ_TWO}" _recreate "${FIXTURE}"
  _expect 1 "api /apis/batch/v1,api /api/v1,get,apply-dry,tmp-get,copy-dry" ""
  [[ ! -s "${BATS_TEST_TMPDIR}/err" ]] || fail "stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
  # The dir is there: the deletes go on.
  rm -f "${BATS_TEST_TMPDIR}/deleted"
  _again
  mkdir -p "${dir}"
  _BS_SCHED_DIR="${dir}" HOOK_READ="${READ_TWO}" _recreate "${FIXTURE}"
  _expect 0 "api /apis/batch/v1,api /api/v1,get,apply-dry,tmp-get,copy-dry,tmp-get,copy-dry,delete ${JOB_PATH},delete ${SA_PATH},wait" "" "Job mon/patch,ServiceAccount mon/patch-sa"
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
# serve its kind, and the entry holds no CRD. The dry run of all the other
# objects fails, so the Role gets a dry run alone, and lo names it.
@test "Helm hooks: a kind that the server does not serve at any version has no live copy" {
  _std_api
  HOOK_READ="${READ_JOB}" _recreate "${ROLE}"
  _expect 1 "api /apis/${RBAC}/v1beta1,api /apis/${RBAC},api /apis/batch/v1,get,apply-dry,apply-dry" "${DRY_ROLE}"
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
  _expect 1 "api /apis/${RBAC}/v1beta1,api /apis/${RBAC},api /apis/${RBAC}/v1,api /apis/batch/v1,get,apply-dry,apply-dry" "${DRY_ROLE}"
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
  read=$'O\trbac.authorization.k8s.io/v1\tClusterRoleBinding\t\toperator\tu-4\t5\nM\tkubectl-client-side-apply\tUpdate\t\trbac.authorization.k8s.io/v1\t\t{"f:kubectl.kubernetes.io/last-applied-configuration":{}}\n'
  got="$(bootstrap::_csa_objects "${CRB}" "${read}" | cut -f4)" || fail "_csa_objects failed"
  [[ "${got}" == '["rbac.authorization.k8s.io/v1 ClusterRoleBinding a/operator"]' ]] || fail "the labels of the match: ${got}"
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
  _expect 0 "api /apis/${RBAC}/v1,get,tmp-get,copy-dry,delete ${CRB_PATH},wait" "" "ClusterRoleBinding operator"
  [[ "$(cat "${BATS_TEST_TMPDIR}/tmp-names")" == op-lodry && "$(yq '.metadata | keys | join(",")' "${BATS_TEST_TMPDIR}/copy-dry.stdin")" == name,namespace,annotations ]] \
    || fail "the dry run got: $(cat "${BATS_TEST_TMPDIR}/copy-dry.stdin")"
}

# The twin of the dry-run cases of TestApplyOneHelmHookFailures: a new copy
# that the server refuses (a Job with restartPolicy Always, a
# ClusterRoleBinding with a bad roleRef), an other object that it refuses
# (named, with no opt-in), a read of the temporary name that fails or
# finds a live object, a hook name that is an alias or has an anchor, and
# an object with an alias key (the heal cannot know which object it is: no
# dry run) stop the entry before the first delete, and lo does not print
# the kubectl message.
@test "Helm hooks: a server dry run that fails stops the entry before the first delete" {
  local alias="${JOB#*$'\n'*$'\n'*$'\n'*$'\n'}" anchor
  # The Job with the name as an alias of a label, and as an anchor.
  alias=$'apiVersion: batch/v1\nkind: Job\nmetadata:\n  labels:\n    app: &n patch\n  name: *n\n'"${alias}"
  anchor=$'apiVersion: batch/v1\nkind: Job\nmetadata:\n  name: &n patch\n'"${JOB#*$'\n'*$'\n'*$'\n'*$'\n'}"
  _std_api
  HOOK_READ="${READ_JOB}" _recreate "${JOB/restartPolicy: Never/restartPolicy: Always}"
  _expect 1 "api /apis/batch/v1,get,tmp-get,copy-dry" \
    "[error] bootstrap: mon: Helm hook Job mon/patch: the server dry run of a new copy failed (kubectl apply exited 1), so ${DRY_FAIL}${DRY_HIDDEN}"
  _again
  HOOK_READ="${CRB_READ}" _recreate "${CRB/  kind: ClusterRole/  kind: Bad}"
  _expect 1 "api /apis/${RBAC}/v1,get,tmp-get,copy-dry" \
    "[error] bootstrap: mon: Helm hook ClusterRoleBinding operator: the server dry run of a new copy failed (kubectl apply exited 1), so ${DRY_FAIL}${DRY_HIDDEN}"
  _again
  _dry_err plain 'The ConfigMap "plain" is invalid: data: Invalid value: CANARY-HOOK-READ'
  HOOK_READ="${READ}" _recreate "${FIXTURE}"
  _expect 1 "api /apis/batch/v1,api /api/v1,get,apply-dry,apply-dry" \
    "$(_dry_error 'ConfigMap mon/plain' 'the server dry run failed (kubectl apply exited 1), so ')"
  _again
  _dry_err things.example.com 'Error from server (Forbidden): CANARY-HOOK-READ'
  HOOK_READ="${READ}" _recreate "${FIXTURE}"
  _expect 1 "api /apis/batch/v1,api /api/v1,get,apply-dry,apply-dry,apply-dry" \
    "$(_dry_error 'CustomResourceDefinition things.example.com' 'the server dry run failed (kubectl apply exited 1), so ')"
  _again
  HOOK_READ="${READ_JOB}" HOOK_TMP_OUT=$'job.batch/patch-lodry\n' _recreate "${JOB}"
  _expect 1 "api /apis/batch/v1,get,tmp-get" \
    "[error] bootstrap: mon: Helm hook Job mon/patch: a live object has the temporary name patch-lodry of the dry run, so ${DRY_FAIL}"
  _again
  HOOK_READ="${READ_JOB}" HOOK_TMP_ERR='Error from server (Forbidden): CANARY-HOOK-READ' _recreate "${JOB}"
  _expect 1 "api /apis/batch/v1,get,tmp-get" \
    "[error] bootstrap: mon: Helm hook Job mon/patch: lo cannot read the temporary name patch-lodry of the dry run (kubectl get exited 1), so ${DRY_FAIL}"
  _again
  HOOK_READ="${READ_JOB}" _recreate "${alias}"
  _expect 1 "api /apis/batch/v1,get" \
    "[error] bootstrap: mon: Helm hook Job mon/patch: lo cannot build the dry run of a new copy (metadata.name must be one plain string, with no anchor, alias, tag or merge key), so ${DRY_FAIL}"
  _again
  HOOK_READ="${READ_JOB}" _recreate "${anchor}"
  _expect 1 "api /apis/batch/v1,get" \
    "[error] bootstrap: mon: Helm hook Job mon/patch: lo cannot build the dry run of a new copy (metadata.name must be one plain string, with no anchor, alias, tag or merge key), so ${DRY_FAIL}"
  _again
  # The twin of hookAliasKeyDoc: yq reads its namespace as a, kubectl as b.
  HOOK_READ="${READ_JOB}" _recreate "${JOB}"$'\n---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: c\n  namespace: b\n  labels: {key: &namespace generateName}\n  *namespace : a\nimmutable: true\n'
  _expect 1 "api /apis/batch/v1,get" \
    "[error] bootstrap: mon: an object of the entry has a key that is an alias, a map or a list, so lo cannot know which object the heal of the apply recreates; ${DRY_FAIL}"
  [[ ! -e "${BATS_TEST_TMPDIR}/deleted" ]] || fail "deleted: $(cat "${BATS_TEST_TMPDIR}/deleted")"
}

# The twin of TestHookDryRunEachObjectAlone: the dry run of the other
# objects runs once for all of them, and only when it fails once for each
# object (each label once). When each object works alone, the entry fails
# too: lo cannot tell what failed.
@test "Helm hooks: the dry run of the other objects runs each object alone only when it fails" {
  _std_api
  HOOK_READ="${READ_JOB}" _recreate "$(_docs "${JOB}" "${CM}" "${SVC}")"
  _expect 0 "api /apis/batch/v1,get,apply-dry,tmp-get,copy-dry,delete ${JOB_PATH},wait" "" "Job mon/patch"
  [[ "$(paste -sd' ' "${BATS_TEST_TMPDIR}/apply-dry.names")" == c,hook-svc ]] || fail "the dry runs got: $(cat "${BATS_TEST_TMPDIR}/apply-dry.names")"
  _again
  rm -f "${BATS_TEST_TMPDIR}/deleted"
  HOOK_READ="${READ_JOB}" HOOK_BATCH_ERR='Error from server (Forbidden): CANARY-HOOK-READ' _recreate "$(_docs "${JOB}" "${CM}" "${SVC}")"
  _expect 1 "api /apis/batch/v1,get,apply-dry,apply-dry,apply-dry" \
    "[error] bootstrap: mon: the server dry run of the other objects of the entry failed (kubectl apply exited 1), and the dry run of each object alone worked, so ${DRY_FAIL}"
  [[ "$(paste -sd' ' "${BATS_TEST_TMPDIR}/apply-dry.names")" == 'c,hook-svc c hook-svc' ]] || fail "the dry runs got: $(cat "${BATS_TEST_TMPDIR}/apply-dry.names")"
}

# _entry <manifest>: bootstrap::_apply_one of the entry mon that renders
# <manifest>, with _kubectl. kapply::apply is the apply of the fake: it
# records "apply" in calls and its stdin in apply.stdin, makes each object
# of its stdin live again (_fake_apply: kubectl goes on after an object
# that the server refuses), and then exits HOOK_APPLY_RC (0) with an error
# of the server in KAPPLY_LAST_OUTPUT. rc gets the rc, out and err the
# stdout and the stderr.
_entry() {
  export HOOK_RENDER="${1}"
  addons::render() { printf '%s' "${HOOK_RENDER}"; }
  keysonly::refuse_stream() { cat >/dev/null; }
  bootstrap::_skip_reason() { return 1; }
  bootstrap::_reserved_env_name() { return 1; }
  bootstrap::_wait_asked() { :; }
  kapply::apply() {
    local in
    in="$(cat)"
    printf 'apply\n' >> "${BATS_TEST_TMPDIR}/calls"
    printf '%s\n' "${in}" >> "${BATS_TEST_TMPDIR}/apply.stdin"
    _fake_apply "${in}"
    KAPPLY_LAST_OUTPUT=''
    if (( ${HOOK_APPLY_RC:-0} != 0 )); then
      KAPPLY_LAST_OUTPUT='Error from server (Invalid): CANARY-HOOK-APPLY'
      return "${HOOK_APPLY_RC}"
    fi
  }
  _kubectl
  rc=0
  bootstrap::_apply_one mon /addons/mon lo hetzner /kc "" "" "" > "${BATS_TEST_TMPDIR}/out" 2> "${BATS_TEST_TMPDIR}/err" || rc=$?
}

# _entry_real <manifest>: _entry with the real kapply::apply: its apply
# passes and its replace --force go to _kubectl.
_entry_real() {
  export HOOK_RENDER="${1}"
  addons::render() { printf '%s' "${HOOK_RENDER}"; }
  keysonly::refuse_stream() { cat >/dev/null; }
  bootstrap::_skip_reason() { return 1; }
  bootstrap::_reserved_env_name() { return 1; }
  bootstrap::_wait_asked() { :; }
  _kubectl
  rc=0
  bootstrap::_apply_one mon /addons/mon lo hetzner /kc "" "" "" > "${BATS_TEST_TMPDIR}/out" 2> "${BATS_TEST_TMPDIR}/err" || rc=$?
}

# _verdict <name> <force> <manifest> <name of the object with a dry-run
# error> <the error> <the end of the [error] line> <a line of stderr> <the
# temporary names>: a case of the twin of TestHookDryRunVerdicts, through
# bootstrap::_apply_one. With an [error] line, the entry fails before any
# delete. Else it deletes the Job and applies, once with an apply that
# works (the counts end stderr) and once with an apply that fails (the
# Job is named as a copy that can be missing); the apply creates the Job
# again in both. <force> 1 sets LOK8S_FORCE_RECREATE.
_verdict() {
  local name="${1}" force="${2}" manifest="${3}" ename="${4}" emsg="${5}" want="${6}" line="${7}" copies="${8}"
  local fails err calls end wrc
  for fails in 0 1; do
    [[ -z "${want}" || "${fails}" == 0 ]] || continue
    _again
    rm -rf "${BATS_TEST_TMPDIR}/deleted" "${BATS_TEST_TMPDIR}/api"
    _std_api
    [[ -z "${ename}" ]] || _dry_err "${ename}" "${emsg}"
    if [[ "${force}" == 1 ]]; then export LOK8S_FORCE_RECREATE=1; else unset LOK8S_FORCE_RECREATE; fi
    HOOK_READ="${READ_JOB}" HOOK_APPLY_RC="${fails}" _entry "${manifest}"
    err="$(cat "${BATS_TEST_TMPDIR}/err")" calls="$(paste -sd, "${BATS_TEST_TMPDIR}/calls")"
    if [[ -n "${want}" ]]; then
      [[ "${rc}" == 1 && "${err}" == *"${want}" && "${calls}" != *"delete "* ]] \
        || fail "${name}: rc ${rc}, calls ${calls}, stderr:
${err}
want the end:
${want}"
    else
      end='bootstrap: mon: Helm hooks: 1 re-created, 0 left out' wrc=0
      (( fails == 0 )) || end="[error] bootstrap: mon apply failed (rc=1) — see above"$'\n'"${MISSING_JOB}" wrc=1
      [[ "${rc}" == "${wrc}" && "${err}" == *"${end}" && "${calls}" == *"delete ${JOB_PATH},wait,apply" ]] \
        || fail "${name} (the apply fails: ${fails}): rc ${rc}, calls ${calls}, stderr:
${err}
want the end:
${end}"
      [[ -z "${line}" || "${err}" == *"${line}"* ]] || fail "${name}: stderr:
${err}
want the line:
${line}"
      ! grep -qxF -- "${JOB_PATH}" "${BATS_TEST_TMPDIR}/deleted" || fail "${name}: the apply did not create the Job again"
      [[ "$(paste -sd, "${BATS_TEST_TMPDIR}/tmp-names")" == "${copies}" ]] || fail "${name}: the reads of the temporary names got $(paste -sd, "${BATS_TEST_TMPDIR}/tmp-names")"
    fi
    [[ "${err}" != *CANARY* && ! -e "${BATS_TEST_TMPDIR}/bad_copy" ]] || fail "${name}: lo printed the kubectl output, or a bad dry run of a new copy: ${err}"
    [[ "${calls}" != *delete*-dry* && "${calls}" != *delete*tmp-get* ]] || fail "${name}: a dry run after a delete: ${calls}"
  done
  unset LOK8S_FORCE_RECREATE
}

# The twin of TestHookDryRunVerdicts: the server dry run of the other
# objects finds each object that fails, names it with no opt-in, and gives
# it the verdict of the causes of its error. An object is excused only
# when each cause is: a missing kind when the entry holds the CRD of that
# group and kind, a missing namespace when it holds that Namespace, a
# webhook that the server cannot call when it holds its Service. A field
# that is immutable is excused only with force, and then a new copy gets a
# dry run under a temporary name. An excused object can still make the
# apply fail: the entry then names the deleted copies as copies that can
# be missing.
@test "Helm hooks: the verdicts of the dry run of the other objects, and an apply that fails after an excused error" {
  local cm_new="${CM/namespace: mon/namespace: new}" ns_err='Error from server (NotFound): namespaces "new" not found' failed='the server dry run failed (kubectl apply exited 1), so '
  _verdict "a missing CRD that the entry creates" 0 "$(_docs "${JOB}" "${CRD}" "${THING}")" "" "" "" "$(_dry_excused 'Thing mon/one')" patch-lodry
  _verdict "a missing CRD of another kind" 0 "$(_docs "${JOB}" "${CRD}" "${THING/kind: Thing/kind: Other}")" "" "" "$(_dry_error 'Other mon/one' "${failed}")"
  _verdict "a missing CRD with no CRD" 0 "$(_docs "${JOB}" "${THING}")" "" "" "$(_dry_error 'Thing mon/one' "${failed}")"
  _verdict "a missing namespace that the entry creates" 0 "$(_docs "${JOB}" "${NS_NEW}" "${cm_new}")" c "${ns_err}" "" "$(_dry_excused 'ConfigMap new/c')" patch-lodry
  _verdict "a missing namespace that the entry does not create" 0 "$(_docs "${JOB}" "${cm_new}")" c "${ns_err}" "$(_dry_error 'ConfigMap new/c' "${failed}")"
  _verdict "a missing namespace that the entry creates next to another error" 0 "$(_docs "${JOB}" "${NS_NEW}" "${cm_new}")" c \
    "${ns_err}"$'\nError from server (Forbidden): CANARY-HOOK-VALUE' "$(_dry_error 'ConfigMap new/c' "${failed}")"
  _verdict "a webhook whose Service the entry creates" 0 "$(_docs "${JOB}" "${SVC}" "${CM}")" c $'Warning: x\n'"${WEBHOOK_ERR}" "" "$(_dry_excused 'ConfigMap mon/c')" patch-lodry
  _verdict "a webhook whose Service the entry does not create" 0 "$(_docs "${JOB}" "${CM}")" c "${WEBHOOK_ERR}" \
    "$(_dry_error 'ConfigMap mon/c' 'the server dry run cannot call the webhook v.example.com, and the entry does not create its Service: wait until the webhook serves, then run the entry again; ')"
  _verdict "a terminating object" 0 "$(_docs "${JOB}" "${CM}")" c 'Error from server (Forbidden): unable to create new content in namespace mon because it is being terminated' \
    "$(_dry_error 'ConfigMap mon/c' 'the object or its namespace is terminating (the server dry run): wait until it is gone, then run the entry again; ')"
  _verdict "a field that is immutable, with no force" 0 "$(_docs "${JOB}" "${SECRET}")" c "${IMMUTABLE_ERR}" \
    "$(_dry_error 'Secret mon/c' 'a field is immutable (the server dry run), so only a recreate can change the object: run again with --force-recreate, or answer yes at the prompt; ')"
  _verdict "a field that is immutable, with force" 1 "$(_docs "${JOB}" "${SECRET}")" c "${IMMUTABLE_ERR}" "" \
    '[warn] bootstrap: mon: Secret mon/c: a field cannot change in place, and the apply recreates the object (--force-recreate): lo dry-runs a new copy under a temporary name' patch-lodry,c-lodry
  _verdict "a field that is immutable, with force, and a new copy that the server refuses" 1 "$(_docs "${JOB}" "${SECRET_NO_KEY}")" c "${IMMUTABLE_ERR}" \
    "$(_dry_error 'Secret mon/c' 'the server dry run of a new copy failed (kubectl apply exited 1), so ')"
  _verdict "a field that is immutable, with force, in an error of another object" 1 "$(_docs "${JOB}" "${SECRET}")" c "${IMMUTABLE_ERR/\"c\"/\"other\"}" \
    "$(_dry_error 'Secret mon/c' "${failed}")"
  _verdict "a sealed Secret, with no force" 0 "$(_docs "${JOB}" "${SECRET}"$'\nimmutable: true')" c "${SEALED_ERR}" \
    "$(_dry_error 'Secret mon/c' 'a field is immutable (the server dry run), so only a recreate can change the object: run again with --force-recreate, or answer yes at the prompt; ')"
  _verdict "a sealed Secret, with force" 1 "$(_docs "${JOB}" "${SECRET}"$'\nimmutable: true')" c "${SEALED_ERR}" "" \
    '[warn] bootstrap: mon: Secret mon/c: a field cannot change in place, and the apply recreates the object (--force-recreate): lo dry-runs a new copy under a temporary name' patch-lodry,c-lodry
  _verdict "a CRD version that the CRD does not serve" 0 "$(_docs "${JOB}" "${CRD}" "${THING/example.com\/v1/example.com/v1beta1}")" "" "" \
    "$(_dry_error 'Thing mon/one' "${failed}")"
  _verdict "a CRD version that the CRD serves and does not store" 0 "$(_docs "${JOB}" "${CRD}" "${THING/example.com\/v1/example.com/v1alpha1}")" "" "" "" \
    "$(_dry_excused 'Thing mon/one')" patch-lodry
  _verdict "a Secret from Opaque to TLS with no key, with force" 1 "$(_docs "${JOB}" "${SECRET_NO_KEY}")" c \
    $'The Secret "c" is invalid: \n* type: Invalid value: "kubernetes.io/tls": field is immutable\n* data[tls.crt]: Required value\n* data[tls.key]: Required value' \
    "$(_dry_error 'Secret mon/c' "${failed}")"
}

# TWO_CM: the ConfigMap c (sealed) in the namespaces mon and other (the Go
# twin: hookTwoCM). SEALED_CM_ERR: the error of a change of the data of a
# sealed ConfigMap c; kubectl names the object with no namespace.
TWO_CM='apiVersion: v1
kind: ConfigMap
metadata:
  name: c
  namespace: mon
immutable: true
data:
  k: new
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: c
  namespace: other
immutable: true
data:
  k: new'
SEALED_CM_ERR='The ConfigMap "c" is invalid: data: Forbidden: field is immutable when `immutable` is set'

# _heal <name> <read> <key with a dry-run error> <create error> <replaced>
# <rc> <end of stderr> <unchecked>: a case of the twin of
# TestHookHealScope, through bootstrap::_apply_one with the real
# kapply::apply and force. mon/c is immutable in the apply. <replaced>:
# the keys of the objects that replace --force deleted, joined with
# commas. <unchecked> 1: the fixed line of kapply for an error that names
# no object of the scope.
_heal() {
  local name="${1}" err replaced line='[warn] kapply: an immutable-field error named an object whose new copy no server dry run checked, so lo does not recreate it'
  _again
  rm -rf "${BATS_TEST_TMPDIR}/deleted" "${BATS_TEST_TMPDIR}/api"
  _std_api
  [[ -z "${3}" ]] || _dry_err "${3}" "${SEALED_CM_ERR}"
  _immutable mon/c "${SEALED_CM_ERR}"
  HOOK_READ="${2}" HOOK_CREATE_ERR="${4}" LOK8S_FORCE_RECREATE=1 _entry_real "$(_docs "${JOB}" "${TWO_CM}")"
  err="$(cat "${BATS_TEST_TMPDIR}/err")"
  replaced="$(paste -sd, "${BATS_TEST_TMPDIR}/replaced" 2>/dev/null || true)"
  [[ "${rc}" == "${6}" && "${err}" == *"${7}" ]] || fail "${name}: rc ${rc}, calls $(paste -sd, "${BATS_TEST_TMPDIR}/calls"), stderr:
${err}
want rc ${6} and the end:
${7}"
  [[ "${replaced}" == "${5}" ]] || fail "${name}: replace --force deleted ${replaced}, not ${5}"
  if [[ "${8}" == 1 ]]; then
    [[ "${err}" == *"${line}"* ]] || fail "${name}: no fixed line: ${err}"
  else
    [[ "${err}" != *"${line}"* ]] || fail "${name}: the fixed line: ${err}"
  fi
  [[ "${err}" != *CANARY* && ! -e "${BATS_TEST_TMPDIR}/bad_copy" ]] || fail "${name}: lo printed the kubectl output, or a bad dry run of a new copy: ${err}"
}

# The twin of TestHookHealScope: the heal of the apply recreates only the
# objects that the hook path gave the verdict replace and whose new copy
# passed the server dry run (the identity: apiVersion, kind, namespace,
# name), not each object with the kind and the name of the error. The fake
# goes through the immutable failure of the apply, the delete of replace
# --force and the create. A refused create fails the entry with the line
# of the failed apply and names the deleted hooks. An apply that is
# immutable after a dry run that passed recreates nothing. An entry that
# deletes no hook (no dry run) recreates each object with the kind and the
# name, as before. When the first apply hits a CRD that is not ready, lo
# applies again (the retry) with the same scope.
@test "Helm hooks: the heal recreates only the objects that the dry run checked" {
  local created='Error from server (Forbidden): admission webhook "deny.example.com" denied the request: CANARY-HOOK-VALUE'
  _heal "one of two namespaces" "${READ_JOB}" mon/c "" mon/c 0 'bootstrap: mon: Helm hooks: 1 re-created, 0 left out' 0
  _heal "a refused create" "${READ_JOB}" mon/c "${created}" mon/c 1 "[error] bootstrap: mon apply failed (rc=1) — see above"$'\n'"${MISSING_JOB}" 0
  _heal "no verdict replace" "${READ_JOB}" "" "" "" 1 \
    "[error] bootstrap: mon has objects blocked by an immutable/terminating conflict — see above (try: lo up --force-recreate)"$'\n'"${MISSING_JOB}" 1
  _heal "no hook to delete" 'H\tv1\tList\t\t\t\t\t\n' "" "" mon/c,other/c 0 'bootstrap: mon: Helm hooks: 1 re-created, 0 left out' 0
  HOOK_RACE_APPLY=1 _heal "a race before the heal" "${READ_JOB}" mon/c "" mon/c 0 'bootstrap: mon: Helm hooks: 1 re-created, 0 left out' 0
  [[ -e "${BATS_TEST_TMPDIR}/race_done" && "$(grep -c '^apply$' "${BATS_TEST_TMPDIR}/calls")" -ge 3 ]] \
    || fail "a race before the heal: no apply again: $(paste -sd, "${BATS_TEST_TMPDIR}/calls")"
}

# The twin of TestHookDryOtherGetsTheBytesOfTheApply: when the dry run of
# the other objects fails, the dry run of each object alone gets the bytes
# of the object in the apply. The ConfigMap keep ends with a block with the
# indicator |+ and three line breaks before the next document.
@test "Helm hooks: the dry run of each other object alone gets the bytes of the apply" {
  local keep=$'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: keep\n  namespace: mon\ndata:\n  k: |+\n    a\n\n\n'
  _std_api
  HOOK_READ="${READ_JOB}" HOOK_BATCH_ERR='Error from server (Forbidden): CANARY-HOOK-READ' _recreate "${JOB}"$'\n---\n'"${keep}"$'---\n'"${SVC}"$'\n'
  [[ "$(paste -sd' ' "${BATS_TEST_TMPDIR}/apply-dry.names")" == 'keep,hook-svc keep hook-svc' ]] || fail "the dry runs got: $(cat "${BATS_TEST_TMPDIR}/apply-dry.names")"
  printf '%s' "${keep}" | cmp -s - "${BATS_TEST_TMPDIR}/apply-dry.2" \
    || fail "the dry run of keep alone got: $(cat -A "${BATS_TEST_TMPDIR}/apply-dry.2")"
}

# The twin of TestHookDryCopyGetsTheBytesOfTheApply: the hook ConfigMap
# keep of tests/fixtures/helm-hook-copy-docs.yaml ends with a block with
# the indicator |+ and three line breaks before the next document. The
# copy of the dry run is the copy of the fixture, and it equals the
# document of the apply byte for byte, apart from the name. The read of the
# live copies gets the document too.
@test "Helm hooks: the dry run of a new copy gets the bytes of the apply" {
  local fx="${_PROJECT_ROOT}/tests/fixtures/helm-hook-copy-docs.yaml" i doc copy
  i="$(yq '[.[].tmp] | to_entries | map(select(.value == "keep-lodry")) | .[0].key' "${fx}")"
  doc="$(I="${i}" yq '.[env(I)].doc' "${fx}"; printf .)" doc="${doc%$'\n.'}"
  copy="$(I="${i}" yq '.[env(I)].copy' "${fx}"; printf .)" copy="${copy%$'\n.'}"
  [[ "${doc}" == *$'a\n\n\n' && "${copy/\"keep-lodry\"/keep}" == "${doc}" ]] || fail "the case keep of the fixture: ${doc@Q} ${copy@Q}"
  _std_api
  HOOK_READ='H\tv1\tConfigMap\tmon\tkeep\tu-5\t3\thook\n' _entry_real "${doc}---"$'\n'"${CM}"
  [[ "${rc}" == 0 ]] || fail "rc ${rc}, calls $(paste -sd, "${BATS_TEST_TMPDIR}/calls"), stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
  printf '%s' "${copy}" | cmp -s - "${BATS_TEST_TMPDIR}/copy-dry.stdin" \
    || fail "the dry run of the new copy got: $(cat -A "${BATS_TEST_TMPDIR}/copy-dry.stdin")"
  printf '%s' "${doc}" | cmp -s - "${BATS_TEST_TMPDIR}/get.stdin" \
    || fail "the read of the live copies got: $(cat -A "${BATS_TEST_TMPDIR}/get.stdin")"
  [[ "$(cat "${BATS_TEST_TMPDIR}/apply.stdin"; printf .)" == *"${doc}---"$'\n'* ]] \
    || fail "the apply got: $(cat -A "${BATS_TEST_TMPDIR}/apply.stdin")"
}

# The twin of TestDryClassifyCases: the verdict of each case of
# tests/fixtures/helm-hook-dry-errors.txt, with the context of the entry
# that holds the CRD of Thing (example.com, served at v1 and v1alpha1), the
# Namespace new and the Service mon/hook-svc. The stderr of a case is a
# YAML string in double quotes: yq reads it.
@test "Helm hooks: the verdict of each case of the dry run" {
  local ctx line force want raw stderr got n=0
  ctx="$(bootstrap::_dry_context "$(_docs "${CRD}" "${NS_NEW}" "${SVC}" "${CM}")")"
  [[ "${ctx}" == '{"crds":[["example.com","Thing","v1"],["example.com","Thing","v1alpha1"]],"ns":["new"],"svcs":[["mon","hook-svc"]]}' ]] || fail "context ${ctx}"
  while IFS= read -r line; do
    [[ "${line}" != '#'* ]] || continue
    force="${line%%|*}" raw="${line#*|}"
    want="${raw%%|*}" raw="${raw#*|}"
    [[ "${force}" == 0 || "${force}" == 1 ]] || fail "a case of another shape: ${line}"
    stderr="$(printf 's: "%s"\n' "${raw}" | yq '.s' && printf .)" || fail "yq cannot read ${line}"
    stderr="${stderr%$'\n.'}"
    got="$(bootstrap::_dry_classify "${stderr}" "${ctx}" "${force}")"
    got="${got/$'\t'/:}"
    [[ "${got}" == "${want}" ]] || fail "force ${force}, ${raw}: ${got}, not ${want}"
    n=$(( n + 1 ))
  done < "${_PROJECT_ROOT}/tests/fixtures/helm-hook-dry-errors.txt"
  [[ "${n}" == 53 ]] || fail "${n} cases of the dry run"
}

# The twin of TestHookDryRunShowsTheMessageUnderTheOptIn.
@test "Helm hooks: under LO_SHOW_SENSITIVE_OUTPUT=1 a dry run that failed shows the kubectl message" {
  _std_api
  HOOK_READ="${READ_JOB}" LO_SHOW_SENSITIVE_OUTPUT=1 _recreate "${JOB/restartPolicy: Never/restartPolicy: Always}"
  [[ "${rc}" == 1 && "$(cat "${BATS_TEST_TMPDIR}/err")" == '[warn] bootstrap: mon: LO_SHOW_SENSITIVE_OUTPUT=1: lo shows the kubectl message of the dry run, which can quote a value of the manifest
The Job "patch-lodry" is invalid: spec.template.spec.restartPolicy: Required value: valid values: "OnFailure", "Never" (CANARY-HOOK-VALUE)
[error] bootstrap: mon: Helm hook Job mon/patch: the server dry run of a new copy failed (kubectl apply exited 1), so lo deletes no live copy of a Helm hook and does not apply the entry' ]] \
    || fail "rc ${rc}, stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
  [[ "$(paste -sd, "${BATS_TEST_TMPDIR}/calls")" != *delete* ]] || fail "a delete: $(paste -sd, "${BATS_TEST_TMPDIR}/calls")"
}

# The twin of TestHookDryName: the temporary name has the length of the
# name: its end becomes -lodry (a - or . before it becomes x); a name of
# at most 6 characters gets -lodry after it; a name that would not change
# ends with x.
@test "Helm hooks: the temporary name of the dry run of a new copy has the length of the name" {
  local c name want got
  for c in patch:patch-lodry abcdef:abcdef-lodry abcdefg:a-lodry cilium-sa:cil-lodry ab-cdefgh:abx-lodry a.bcdefg:ax-lodry \
    x-lodry:x-lodrx -lodry:-lodry-lodry "$(printf 'x%.0s' {1..63}):$(printf 'x%.0s' {1..57})-lodry"; do
    name="${c%%:*}" want="${c#*:}"
    got="$(bootstrap::_dry_name "${name}")"
    [[ "${got}" == "${want}" ]] && (( ${#name} <= 6 || ${#got} == ${#name} )) || fail "${name}: ${got}, not ${want}"
  done
}

# The twin of TestDryCopyDoc: the cases of
# tests/fixtures/helm-hook-copy-docs.yaml (the same documents and bytes).
# The dry run of a new copy changes only metadata.name (to the temporary
# name, in double quotes): each value keeps its text and its style (an
# octal 0755 and a YAML 1.1 bool yes stay as they are), a comment stays,
# and a last value in a block with |+ keeps its final line breaks. The
# read of the temporary name and the dry run get the same bytes. lo
# refuses a name that it cannot change alone (an alias, an anchor, a tag,
# also on a flow map, a merge key, a key two times, a block, a name that
# is not an ASCII string, a document that is not one object) before any
# call of kubectl.
@test "Helm hooks: the dry run of a new copy keeps the YAML, and refuses a name that lo cannot change alone" {
  local i n doc want tmp calls
  local refused="[error] bootstrap: mon: x: lo cannot build the dry run of a new copy (metadata.name must be one plain string, with no anchor, alias, tag or merge key), so ${DRY_FAIL}"
  local cases="${_PROJECT_ROOT}/tests/fixtures/helm-hook-copy-docs.yaml"
  n="$(yq 'length' "${cases}")"
  [[ "${n}" == 25 ]] || fail "${n} cases"
  _std_api
  _kubectl
  # The bytes are the point here, not what the fake server takes.
  _fake_refuse() { return 0; }
  for (( i = 0; i < n; i++ )); do
    doc="$(I="${i}" yq '.[env(I)].doc' "${cases}"; printf .)" doc="${doc%$'\n.'}"
    want="$(I="${i}" yq '.[env(I)].copy' "${cases}"; printf .)" want="${want%$'\n.'}"
    tmp="$(I="${i}" yq '.[env(I)].tmp' "${cases}")"
    _again
    rc=0
    bootstrap::_hooks_dry_copy mon /kc x "${doc}" > "${BATS_TEST_TMPDIR}/out" 2> "${BATS_TEST_TMPDIR}/err" || rc=$?
    calls="$(paste -sd, "${BATS_TEST_TMPDIR}/calls" 2>/dev/null || true)"
    if [[ -n "${want}" ]]; then
      [[ "${rc}" == 0 && "${calls}" == tmp-get,copy-dry && "$(cat "${BATS_TEST_TMPDIR}/copy-dry.stdin"; printf .)" == "${want}." \
        && "$(cat "${BATS_TEST_TMPDIR}/tmp-names")" == "${tmp}" ]] \
        && cmp -s "${BATS_TEST_TMPDIR}/tmp-get.stdin" "${BATS_TEST_TMPDIR}/copy-dry.stdin" \
        || fail "${doc}: rc ${rc}, calls ${calls}, the copy:
$(cat "${BATS_TEST_TMPDIR}/copy-dry.stdin" 2>/dev/null)
want:
${want}
stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
    else
      [[ "${rc}" == 1 && -z "${calls}" && "$(cat "${BATS_TEST_TMPDIR}/err")" == "${refused}" ]] \
        || fail "${doc}: rc ${rc}, calls ${calls}, stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
    fi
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
# last value in the plan, as in Go and kubectl (yq, then jq). The dry run
# of a new copy cannot change a name that is there two times, so the
# entry fails before the first delete.
@test "Helm hooks: a key two times in a map keeps its last value, and the dry run of a new copy refuses it" {
  local _hk_manifest _hk_recreate _hk_drop _hk_run _hk_left manifest nl=$'\n'
  manifest="${JOB/  name: patch/  name: old${nl}  name: patch}"
  manifest="${manifest/    helm.sh\/hook: pre-install/    helm.sh\/hook: test${nl}    helm.sh\/hook: pre-install}"
  bootstrap::_hooks_plan mon "${manifest}" 2>/dev/null || fail "_hooks_plan failed"
  [[ "${_hk_recreate}" == '["batch/v1 Job mon/patch"]' && "${_hk_left}" == 0 ]] || fail "recreate ${_hk_recreate}, left ${_hk_left}"
  _std_api
  HOOK_READ="${READ_JOB}" _recreate "${manifest}"
  _expect 1 "api /apis/batch/v1,get" \
    "[error] bootstrap: mon: Helm hook Job mon/patch: lo cannot build the dry run of a new copy (metadata.name must be one plain string, with no anchor, alias, tag or merge key), so ${DRY_FAIL}"
}

# The twin of TestApplyOneSkipClientSideOwnedOneRead: under
# --skip-client-side-owned the delete of a live copy takes its
# preconditions from the read that checked its field managers. A
# client-side writer that writes the hook between the two reads (the fake
# changes the managedFields and the resourceVersion after the read of the
# field managers), a copy with another uid, or a copy that the check did
# not read stops the entry before the dry run and any delete.
@test "Helm hooks: under --skip-client-side-owned the delete takes its preconditions from the check of the field managers" {
  local bootstrap_skip_csa=1 c name csa read after want_rc end
  local server_side='O\tbatch/v1\tJob\tmon\tpatch\tu-1\t42\nM\tkubectl\tApply\t\tbatch/v1\t\t\n'
  local client_side='O\tbatch/v1\tJob\tmon\tpatch\tu-1\t43\nM\tkubectl-client-side-apply\tUpdate\t\tbatch/v1\t\t{"f:kubectl.kubernetes.io/last-applied-configuration":{}}\n'
  local changed='[error] bootstrap: mon: Job mon/patch: the live copy changed after the check of the field managers, so lo does not delete it and does not apply the entry'
  for c in "the same copy|${server_side}|${READ_JOB}||0|bootstrap: mon: Helm hooks: 1 re-created, 0 left out" \
    "a client-side write between the reads|${server_side}|${READ_JOB}|H\\tbatch/v1\\tJob\\tmon\\tpatch\\tu-1\\t43\\thook\\n|1|${changed}" \
    "another uid|${server_side}|H\\tbatch/v1\\tJob\\tmon\\tpatch\\tu-9\\t42\\thook\\n||1|${changed}" \
    "a copy that the check did not read||${READ_JOB}||1|[error] bootstrap: mon: Job mon/patch: the check of the field managers did not read the live copy, so lo does not delete it and does not apply the entry"; do
    IFS='|' read -r name csa read after want_rc end <<< "${c}"
    _again
    rm -rf "${BATS_TEST_TMPDIR}/deleted" "${BATS_TEST_TMPDIR}/api"
    _std_api
    HOOK_CSA_READ="${csa}" HOOK_READ="${read}" HOOK_RACE_AT="${after:+api /apis/batch/v1}" HOOK_CSA_AFTER="${client_side}" HOOK_READ_AFTER="${after}" \
      _entry "${JOB}"
    [[ "${rc}" == "${want_rc}" && "$(cat "${BATS_TEST_TMPDIR}/err")" == *"${end}" ]] \
      || fail "${name}: rc ${rc}, calls $(paste -sd, "${BATS_TEST_TMPDIR}/calls"), stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
    if [[ "${want_rc}" != 0 ]]; then
      [[ "$(paste -sd, "${BATS_TEST_TMPDIR}/calls")" == "read,api /apis/batch/v1,get" && ! -e "${BATS_TEST_TMPDIR}/deleted" ]] \
        || fail "${name}: calls $(paste -sd, "${BATS_TEST_TMPDIR}/calls")"
    else
      [[ "$(cat "${BATS_TEST_TMPDIR}/delete.stdin")" == '{"kind":"DeleteOptions","apiVersion":"v1","preconditions":{"uid":"u-1","resourceVersion":"42"},"propagationPolicy":"Background"}' ]] \
        || fail "${name}: the delete got $(cat "${BATS_TEST_TMPDIR}/delete.stdin")"
    fi
  done
}

# The twin of the case of TestApplyOneHelmHookFailures "a cluster-scoped
# hook with a namespace at another version only": the request of the hook
# has no namespace, so the line names the ClusterRoleBinding with no
# namespace.
@test "Helm hooks: a cluster-scoped hook with a namespace at another version only is named with no namespace" {
  _std_api
  _api "/apis/${RBAC}" "${ROLE_GROUP2}"
  HOOK_READ="${CRB_READ}" _recreate "${CRB/apiVersion: rbac.authorization.k8s.io\/v1/apiVersion: rbac.authorization.k8s.io\/v1beta1}"
  _expect 1 "api /apis/${RBAC}/v1beta1,api /apis/${RBAC},api /apis/${RBAC}/v1" \
    '[error] bootstrap: mon: Helm hook ClusterRoleBinding operator: the server serves its kind at another version only, so lo cannot tell if a live copy exists and does not apply the entry'
}

# The twin of the case of TestHookGoneText with the apply: from the apply
# on, lo cannot tell which copies the apply created again, so the line
# names each copy that it deleted or that can be gone as a copy that can
# be missing, with the path of each to read.
@test "Helm hooks: after the apply, the line names each deleted copy as one that can be missing, with its path" {
  local _hk_applied=1
  local -a _hk_gone=("Job mon/patch" "ClusterRole r") _hk_maybe=("ServiceAccount mon/patch-sa")
  local -a _hk_gone_paths=("${JOB_PATH}" /apis/rbac.authorization.k8s.io/v1/clusterroles/r) _hk_maybe_paths=("${SA_PATH}")
  bootstrap::_hooks_gone mon 2> "${BATS_TEST_TMPDIR}/err"
  [[ "$(cat "${BATS_TEST_TMPDIR}/err")" == "[error] bootstrap: mon: lo deleted the live copies of the Helm hooks Job mon/patch, ClusterRole r, ServiceAccount mon/patch-sa, and the apply that creates them again failed, so they can be missing: to check, read ${JOB_PATH}, /apis/rbac.authorization.k8s.io/v1/clusterroles/r, ${SA_PATH} with kubectl get --raw, and run the entry again to create them" ]] \
    || fail "stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
  _hk_gone=("Job mon/patch") _hk_maybe=() _hk_gone_paths=("${JOB_PATH}") _hk_maybe_paths=()
  bootstrap::_hooks_gone mon 2> "${BATS_TEST_TMPDIR}/err"
  [[ "$(cat "${BATS_TEST_TMPDIR}/err")" == "${MISSING_JOB}" ]] || fail "stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
}
