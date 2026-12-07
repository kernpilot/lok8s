#!/usr/bin/env bats
# hooks_test.bats — unit tests for .lok8s/libs/hooks (the `lo hooks` command).
# Covers the pure logic: the label-selector → yq translation (incl. injection
# rejection — security critical, it builds a yq expression) and the artifact
# label-filter. The kubectl verbs (recreate/restart/apply) need a live cluster
# and are exercised by the Tilt hooks: integration, not here.

setup() {
  load "../test_helper"
  setup_tmpdir

  export PATH_CLUSTERS="${BATS_TEST_TMPDIR}/clusters"
  # The stamp check of recreate and apply reads the secret store of the
  # domain: without PATH_SECRETS, it is ${PATH_BASE}/.secrets in the temp
  # directory. test_helper sources utils/stamp.sh.
  unset PATH_SECRETS

  # Stub argsh builtins so the lib sources without an argsh runtime.
  import() { :; }; export -f import
  :usage() { :; }; export -f :usage
  :args() { shift; }; export -f :args

  source "${_PROJECT_ROOT}/.lok8s/utils/verbose.sh"
  source "${_PROJECT_ROOT}/.lok8s/utils/keysonly.sh"
  source "${_PROJECT_ROOT}/.lok8s/libs/hooks"
}

# write_stamp [<domain> [<lo> [<secrets>]]]: writes the build stamp of
# ARTIFACT as lo build writes it for a project in no git checkout, with the
# domain <domain> (default d.dev), the lo version <lo> (default dev, the
# version of lo without a VERSION file) and the secrets line <secrets>
# (default "secrets none"). The Go twin: writeStamp.
write_stamp() {
  {
    printf '%s\nstamp 1\ndomain %s\n' "$(stamp::_comment)" "${1:-d.dev}"
    printf 'artifact sha256:%s 1\n' "$(stamp::file_sum "${ARTIFACT}")"
    printf 'built 2026-12-07T00:00:00Z\nlo %s\n%s\n' "${2:-dev}" "${3:-secrets none}"
    printf 'project none\nsource . none none\n'
  } > "${ARTIFACT}.stamp"
}

# write_workload: ARTIFACT with one Deployment that the selector
# lok8s.dev/role=seed selects.
write_workload() {
  printf 'apiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: web\n  labels:\n    lok8s.dev/role: seed\n' > "${ARTIFACT}"
}

# stub_verbs: the stubs of the verb tests. kubectl and kapply::apply write
# one line for each call to CALLS.
stub_verbs() {
  :args() { shift; while (( $# )); do [[ "$1" != --selector ]] || { selector="$2"; shift; }; shift; done; }
  _resolve_kubeconfig_for_domain() { :; }
  deploy::_has_objects() { grep -q 'kind:'; }
  kubectl() { echo "kubectl $*" >> "${CALLS}"; [[ " $* " != *" -f - "* ]] || cat > /dev/null; }
  kapply::apply() { echo "kapply $*" >> "${CALLS}"; cat > /dev/null; }
  hooks::_preserve_images() { cat; }
}

# cannot_run <reason>: the test cannot run here. With CI set, it fails;
# else it skips. The argsh container of the unit-test step of CI has no
# git and does not get CI, so a test that needs git skips there; the
# real-git step runs it on the runner, with CI set (as in stamp_test.bats).
cannot_run() {
  [[ -z "${CI:-}" ]] || fail "${1}, and CI must run this test"
  skip "${1}"
}

# hermetic_git: the real git with no user or system configuration, a fixed
# author, and none of the variables that point git at another repository
# or change how git reads a pathspec (as in stamp_test.bats).
hermetic_git() {
  command -v git > /dev/null || cannot_run "git is not installed"
  export HOME="${BATS_TEST_TMPDIR}/home" XDG_CONFIG_HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}"
  export GIT_CONFIG_GLOBAL="${HOME}/gitconfig" GIT_CONFIG_NOSYSTEM=1
  : > "${GIT_CONFIG_GLOBAL}"
  export GIT_AUTHOR_NAME="lo test" GIT_AUTHOR_EMAIL=test@example.com
  export GIT_COMMITTER_NAME="lo test" GIT_COMMITTER_EMAIL=test@example.com
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY \
    GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT \
    GIT_LITERAL_PATHSPECS GIT_GLOB_PATHSPECS GIT_NOGLOB_PATHSPECS GIT_ICASE_PATHSPECS \
    GIT_CEILING_DIRECTORIES "${!GIT_CONFIG_KEY_@}" "${!GIT_CONFIG_VALUE_@}"
}

@test "_yq_filter: multi-label selector → AND-joined select()" {
  run hooks::_yq_filter 'lok8s.dev/type=seed,lok8s.dev/name=zitadel'
  assert_success
  assert_output 'select((.metadata.labels."lok8s.dev/type" == "seed") and (.metadata.labels."lok8s.dev/name" == "zitadel"))'
}

@test "_yq_filter: single label" {
  run hooks::_yq_filter 'app=kubehz-auth'
  assert_success
  assert_output 'select((.metadata.labels."app" == "kubehz-auth"))'
}

@test "_yq_filter: rejects shell/yq injection in the value" {
  run hooks::_yq_filter 'a=b;rm -rf /'
  assert_failure
  assert_output --partial 'invalid selector clause'
}

@test "_yq_filter: rejects a clause without '='" {
  run hooks::_yq_filter 'noequalshere'
  assert_failure
  assert_output --partial 'must be key=value'
}

@test "_yq_filter: rejects an empty selector" {
  run hooks::_yq_filter ''
  assert_failure
  assert_output --partial 'required'
}

@test "_select: returns only label-matching objects from the rendered artifact" {
  mkdir -p "${PATH_CLUSTERS}/d.dev"
  cat > "${PATH_CLUSTERS}/d.dev/artifacts.yaml" <<'YAML'
apiVersion: batch/v1
kind: Job
metadata:
  name: zitadel-provision
  labels:
    lok8s.dev/role: seed
    lok8s.dev/name: zitadel
---
apiVersion: batch/v1
kind: Job
metadata:
  name: zitadel-setup
  labels:
    lok8s.dev/name: zitadel
YAML
  run hooks::_select d.dev 'lok8s.dev/role=seed'
  assert_success
  assert_output --partial 'zitadel-provision'
  refute_output --partial 'zitadel-setup'
}

# The hooks read the domain artifact through the apply guard of lo deploy:
# an artifact with a keys-only Secret (lo build --keys-only output) is
# refused, even when the selector matches only other objects; so is one
# that does not parse. recreate, apply and restart all select through
# hooks::_select. Go: TestHooksRefuseAKeysOnlyArtifact.
@test "_select: refuses an artifact with a keys-only Secret, and one that does not parse" {
  mkdir -p "${PATH_CLUSTERS}/d.dev"
  local artifact="${PATH_CLUSTERS}/d.dev/artifacts.yaml"
  cat > "${artifact}" <<'YAML'
apiVersion: batch/v1
kind: Job
metadata:
  name: provision
  labels:
    lok8s.dev/role: seed
---
apiVersion: v1
kind: Secret
metadata:
  name: app
  annotations:
    secrets.lok8s.dev/keys-only: "true"
data:
  PASSWORD: ""
YAML
  run hooks::_select d.dev 'lok8s.dev/role=seed'
  assert_failure
  assert_output --partial "refusing to apply d.dev: ${artifact} holds a keys-only Secret (secrets.lok8s.dev/keys-only), which would replace each value with an empty one — run 'lo build' again"
  refute_output --partial 'name: provision'
  printf 'kind: Job\nmetadata: [a\n' > "${artifact}"
  run hooks::_select d.dev 'lok8s.dev/role=seed'
  assert_failure
  assert_output --partial "refusing to apply d.dev: ${artifact} does not parse as YAML, so it cannot be checked for a keys-only Secret (secrets.lok8s.dev/keys-only)"
}

# The three verbs refuse such an artifact before any kubectl call; with a
# clean artifact (and its build stamp) each one reaches kubectl. lo reads
# the artifact once: yq selects from the copy that passed the check and
# never reads the file itself. Go: TestHooksRefuseAKeysOnlyArtifact.
@test "recreate, apply and restart refuse an artifact with a keys-only Secret" {
  mkdir -p "${PATH_CLUSTERS}/d.dev"
  export ARTIFACT="${PATH_CLUSTERS}/d.dev/artifacts.yaml" CALLS="${BATS_TEST_TMPDIR}/calls"
  local workload='apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
  labels:
    lok8s.dev/role: seed'
  printf '%s\n---\napiVersion: v1\nkind: Secret\nmetadata:\n  name: app\n  annotations:\n    secrets.lok8s.dev/keys-only: "true"\ndata:\n  PASSWORD: ""\n' "${workload}" > "${ARTIFACT}"
  :args() { shift; while (( $# )); do [[ "$1" != --selector ]] || { selector="$2"; shift; }; shift; done; }
  _resolve_kubeconfig_for_domain() { :; }
  deploy::_has_objects() { grep -q 'kind:'; }
  kubectl() { echo "kubectl $*" >> "${CALLS}"; [[ " $* " != *" -f - "* ]] || cat > /dev/null; }
  kapply::apply() { echo "kapply $*" >> "${CALLS}"; cat > /dev/null; }
  hooks::_preserve_images() { cat; }
  yq() { [[ " $* " != *" ${ARTIFACT} "* ]] || echo "yq read ${ARTIFACT}" >> "${CALLS}"; command yq "$@"; }
  local verb domain=d.dev
  for verb in recreate apply restart; do
    rm -f "${CALLS}"
    run "hooks::${verb}" --selector lok8s.dev/role=seed
    [ "${status}" -ne 0 ] || { echo "${verb}: status 0"; return 1; }
    [[ "${output}" == *"refusing to apply d.dev: ${ARTIFACT} holds a keys-only Secret (secrets.lok8s.dev/keys-only)"* ]] || { echo "${verb}: ${output}"; return 1; }
    [ ! -f "${CALLS}" ] || { echo "${verb}: $(cat "${CALLS}")"; return 1; }
  done
  printf '%s\n' "${workload}" > "${ARTIFACT}"
  write_stamp
  for verb in recreate apply restart; do
    rm -f "${CALLS}"
    run "hooks::${verb}" --selector lok8s.dev/role=seed
    [ "${status}" -eq 0 ] || { echo "${verb}: ${output}"; return 1; }
    grep -q '^kubectl\|^kapply' "${CALLS}" || { echo "${verb}: no kubectl call"; return 1; }
    run grep -q "^yq read" "${CALLS}"
    [ "${status}" -ne 0 ] || { echo "${verb}: yq read the artifact file"; return 1; }
  done
}

# The three verbs hold the selected objects with tracing off (the rules at
# the top of utils/keysonly.sh): under bash -x, and with BASH_XTRACEFD on a
# file, no Secret value of the artifact is in stdout, stderr or the trace.
# The stubs show that the value reached kubectl.
@test "recreate, apply and restart trace no Secret value" {
  mkdir -p "${PATH_CLUSTERS}/d.dev"
  export ARTIFACT="${PATH_CLUSTERS}/d.dev/artifacts.yaml" CALLS="${BATS_TEST_TMPDIR}/calls"
  printf 'apiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: web\n  labels:\n    lok8s.dev/role: seed\n---\napiVersion: v1\nkind: Secret\nmetadata:\n  name: app\n  labels:\n    lok8s.dev/role: seed\nstringData:\n  PASSWORD: xtrace-canary-hooks\n' > "${ARTIFACT}"
  write_stamp
  :args() { shift; while (( $# )); do [[ "$1" != --selector ]] || { selector="$2"; shift; }; shift; done; }
  _resolve_kubeconfig_for_domain() { :; }
  deploy::_has_objects() { grep -E 'kind:' >/dev/null; }
  kubectl() { [[ " $* " != *" -f - "* ]] || cat >> "${CALLS}"; }
  kapply::apply() { cat >> "${CALLS}"; }
  hooks::_live_images() { printf '[]'; }
  local verb domain=d.dev
  for verb in recreate apply restart; do
    rm -f "${CALLS}"
    assert_no_trace_leak xtrace-canary-hooks "hooks::${verb}" --selector lok8s.dev/role=seed
    [[ "${verb}" == restart ]] || grep -qF xtrace-canary-hooks "${CALLS}" || { echo "${verb}: the value did not reach kubectl"; return 1; }
  done
}

# The last value of the artifact is a `|+` block scalar that ends in three
# newlines: kubectl gets the selected objects byte for byte, with the
# newlines (Go: TestHooksKeepALastKeepChompedValue).
@test "recreate and apply keep the final newlines of a |+ value" {
  mkdir -p "${PATH_CLUSTERS}/d.dev"
  export ARTIFACT="${PATH_CLUSTERS}/d.dev/artifacts.yaml" CALLS="${BATS_TEST_TMPDIR}/calls"
  printf 'apiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: web\n  labels:\n    lok8s.dev/role: seed\n---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: cfg\n  labels:\n    lok8s.dev/role: seed\ndata:\n  tail: |+\n    x\n\n\n' > "${ARTIFACT}"
  write_stamp
  :args() { shift; while (( $# )); do [[ "$1" != --selector ]] || { selector="$2"; shift; }; shift; done; }
  _resolve_kubeconfig_for_domain() { :; }
  deploy::_has_objects() { grep -E 'kind:' >/dev/null; }
  # The stubs run in pipelines (subshells): one file per call.
  kubectl() { [[ " $* " != *" -f - "* ]] || cat > "${CALLS}.kubectl"; }
  kapply::apply() { cat > "${CALLS}.kapply"; }
  hooks::_live_images() { printf '[]'; }
  local domain=d.dev
  hooks::recreate --selector lok8s.dev/role=seed
  cmp "${ARTIFACT}" "${CALLS}.kubectl"
  cmp "${ARTIFACT}" "${CALLS}.kapply"
  rm -f "${CALLS}".*
  hooks::apply --selector lok8s.dev/role=seed
  [ ! -e "${CALLS}.kubectl" ]
  cmp "${ARTIFACT}" "${CALLS}.kapply"
}

# recreate and apply check the build stamp of the artifact as lo deploy
# does, before any kubectl call: each refusal that they keep prints the
# line of lo deploy, and no delete or apply runs. Go:
# TestRecreateAndApplyRefuseAStampThatDoesNotAgree.
@test "recreate and apply refuse a stamp that does not agree, before any kubectl call" {
  mkdir -p "${PATH_CLUSTERS}/d.dev"
  export ARTIFACT="${PATH_CLUSTERS}/d.dev/artifacts.yaml" CALLS="${BATS_TEST_TMPDIR}/calls"
  local key="${PATH_CLUSTERS}/d.dev/.artifacts.stamp.key"
  local store="secrets .secrets hmac-sha256:$(printf '0%.0s' {1..64})"
  stub_verbs
  local verb kind want domain=d.dev
  for verb in recreate apply; do
    for kind in none domain edited lo store key; do
      write_workload
      rm -f "${CALLS}" "${ARTIFACT}.stamp" "${key}"
      case "${kind}" in
        none)
          want="refusing to apply d.dev: ${ARTIFACT} has no build stamp (${ARTIFACT}.stamp)" ;;
        domain)
          write_stamp e.dev
          want="refusing to apply d.dev: the build stamp of ${ARTIFACT} is for the domain e.dev." ;;
        edited)
          write_stamp
          printf '  # an edit after the build\n' >> "${ARTIFACT}"
          want="refusing to apply d.dev: ${ARTIFACT} changed after lo build wrote it" ;;
        lo)
          write_stamp d.dev 0.0.1
          want="refusing to apply d.dev: lo 0.0.1 built ${ARTIFACT}, and this is lo dev." ;;
        store)
          # A key that lo can read, and a digest of the store that is not
          # the digest of the store now.
          write_stamp d.dev dev "${store}"
          printf '%s\n' "$(printf 'ab%.0s' {1..32})" > "${key}"
          want="refusing to apply d.dev: the secret store .secrets changed after lo build made ${ARTIFACT}." ;;
        key)
          write_stamp d.dev dev "${store}"
          want="refusing to apply d.dev: lo cannot read the stamp key clusters/d.dev/.artifacts.stamp.key" ;;
      esac
      run "hooks::${verb}" --selector lok8s.dev/role=seed
      [ "${status}" -ne 0 ] || { echo "${verb} ${kind}: status 0"; return 1; }
      [[ "${output}" == *"${want}"* ]] || { echo "${verb} ${kind}: ${output}"; return 1; }
      [ ! -f "${CALLS}" ] || { echo "${verb} ${kind}: $(cat "${CALLS}")"; return 1; }
    done
  done
}

# A stamp that agrees passes: recreate and apply reach kubectl, and the
# check does not read the checkout (stamp::identity does not run, and no
# "lo deploy:" warning names the checkout). Go:
# TestRecreateAndApplyPassAStampThatAgrees.
@test "recreate and apply pass a stamp that agrees and do not read the checkout" {
  mkdir -p "${PATH_CLUSTERS}/d.dev"
  export ARTIFACT="${PATH_CLUSTERS}/d.dev/artifacts.yaml" CALLS="${BATS_TEST_TMPDIR}/calls"
  write_workload
  write_stamp
  stub_verbs
  stamp::identity() { echo "identity $*" >> "${CALLS}"; return 1; }
  local verb domain=d.dev
  for verb in recreate apply; do
    rm -f "${CALLS}"
    run "hooks::${verb}" --selector lok8s.dev/role=seed
    [ "${status}" -eq 0 ] || { echo "${verb}: ${output}"; return 1; }
    [[ "${output}" != *"lo deploy:"* && "${output}" != *refusing* ]] || { echo "${verb}: ${output}"; return 1; }
    grep -q '^kapply' "${CALLS}" || { echo "${verb}: no apply"; return 1; }
    ! grep -q '^identity' "${CALLS}" || { echo "${verb}: the check read the checkout"; return 1; }
  done
}

# restart applies nothing, so it does not check the stamp: an artifact
# without one still reaches kubectl. Go: TestRestartDoesNotCheckTheStamp.
@test "restart does not check the stamp" {
  mkdir -p "${PATH_CLUSTERS}/d.dev"
  export ARTIFACT="${PATH_CLUSTERS}/d.dev/artifacts.yaml" CALLS="${BATS_TEST_TMPDIR}/calls"
  write_workload
  stub_verbs
  local domain=d.dev
  run hooks::restart --selector lok8s.dev/role=seed
  assert_success
  refute_output --partial 'refusing'
  grep -q '^kubectl' "${CALLS}"
}

# A Tilt hook runs after an edit in a service directory that no lo build
# saw yet. In a git checkout, the full check of lo deploy refuses the stamp
# then (the uncommitted changes differ), but recreate and apply pass,
# because they do not compare the sources. The stamp comes from the build
# functions (stamp::begin, stamp::finish). Go:
# TestRecreateAndApplyPassAnUncommittedEditInAServiceDirectory.
# bats test_tags=real-git
@test "recreate and apply pass an uncommitted edit in a service directory" {
  hermetic_git
  local root p log content verb domain=d.dev
  root="$(cd -P "${BATS_TEST_TMPDIR}" && pwd -P)"
  p="${root}/proj" log="${BATS_TEST_TMPDIR}/git-setup.log"
  mkdir -p "${p}/apps/svc" "${p}/clusters/d.dev"
  printf 'package main\n' > "${p}/apps/svc/main.go"
  printf '%s\n' '**/clusters/*/artifacts.yaml' '**/clusters/*/artifacts.yaml.stamp' \
    '**/clusters/*/artifacts.yaml.stamp.*' '**/clusters/*/.artifacts.stamp.key' \
    '**/clusters/*/.artifacts.stamp.key.*' > "${p}/.gitignore"
  git -C "${p}" init -q -b main 2>> "${log}"
  git -C "${p}" add . 2>> "${log}"
  git -C "${p}" commit -q -m project 2>> "${log}"
  export PATH_BASE="${p}" PATH_CLUSTERS="${p}/clusters" PATH_LOK8S="${p}/.lok8s"
  export PATH_SCRIPTS="${PATH_LOK8S}"
  export ARTIFACT="${p}/clusters/d.dev/artifacts.yaml" CALLS="${BATS_TEST_TMPDIR}/calls"
  write_workload
  stamp::begin d.dev 0
  run stamp::finish d.dev "${ARTIFACT}" 1 "$(stamp::file_sum "${ARTIFACT}")"
  assert_success
  assert_output ""
  [ "$(sed -n 8p "${ARTIFACT}.stamp")" = "project ." ]
  content="$(cat -- "${ARTIFACT}" && printf x)"
  content="${content%x}"
  run stamp::check d.dev "${ARTIFACT}" "${content}"
  assert_success
  printf 'package main\n\nfunc main() {}\n' > "${p}/apps/svc/main.go"
  run stamp::check d.dev "${ARTIFACT}" "${content}"
  assert_failure
  assert_output --partial "refusing to apply d.dev: the uncommitted changes of the checkout are not the ones lo build saw when it made ${ARTIFACT}"
  stub_verbs
  for verb in recreate apply; do
    rm -f "${CALLS}"
    run "hooks::${verb}" --selector lok8s.dev/role=seed
    [ "${status}" -eq 0 ] || { echo "${verb}: ${output}"; return 1; }
    [[ "${output}" != *refusing* ]] || { echo "${verb}: ${output}"; return 1; }
    grep -q '^kapply' "${CALLS}" || { echo "${verb}: no apply"; return 1; }
  done
}

@test "_select: empty when nothing matches" {
  mkdir -p "${PATH_CLUSTERS}/d.dev"
  printf 'kind: Job\nmetadata:\n  name: x\n  labels: {lok8s.dev/name: other}\n' \
    > "${PATH_CLUSTERS}/d.dev/artifacts.yaml"
  run hooks::_select d.dev 'lok8s.dev/role=seed'
  assert_success
  refute_output --partial 'name: x'
}

@test "_yq_filter: accepts '/' in a VALUE too (regex matches the key set + message)" {
  # Regression for the round-1 fix: the value branch used to reject '/', which
  # both contradicted the error message and diverged from the Starlark _SEL_CHARS.
  run hooks::_yq_filter 'role=a/b'
  assert_success
  assert_output 'select((.metadata.labels."role" == "a/b"))'
}

@test "_yq_filter: still rejects a value with a space (arg-split / injection)" {
  run hooks::_yq_filter 'role=a b'
  assert_failure
  assert_output --partial 'invalid selector clause'
}

# ── Image preservation across recreate ───────────────────────────────────────
# `recreate` re-applies from the rendered artifact, which carries the DECLARED
# image ref. Under Tilt the running object carries Tilt's built-and-pushed ref —
# injection happens on Tilt's deploy path, not in the YAML — so re-applying the
# declared ref points the workload at an image nobody pushed. Measured on a
# DB migration Job: after the hook fired, the re-apply pointed the Job at
# that image, and the migration stayed blocked.

@test "_overlay_images: replaces the declared ref with the live one, by container name" {
  run hooks::_overlay_images '[{"name":"migrate","image":"reg/lok8s.local_kubehz-api-migrate:tilt-abc"}]' <<'YAML'
apiVersion: batch/v1
kind: Job
metadata:
  name: mig
  namespace: ns
spec:
  template:
    spec:
      containers:
        - name: migrate
          image: lok8s.local/kubehz-api-migrate
YAML
  assert_success
  assert_output --partial 'reg/lok8s.local_kubehz-api-migrate:tilt-abc'
  refute_output --partial 'image: lok8s.local/kubehz-api-migrate'
}

@test "_overlay_images: a container the live object does not have keeps its rendered ref" {
  run hooks::_overlay_images '[{"name":"migrate","image":"reg/a:tilt-1"}]' <<'YAML'
apiVersion: batch/v1
kind: Job
metadata:
  name: mig
spec:
  template:
    spec:
      containers:
        - name: migrate
          image: lok8s.local/a
        - name: sidecar
          image: lok8s.local/b
YAML
  assert_success
  assert_output --partial 'reg/a:tilt-1'
  assert_output --partial 'lok8s.local/b'
}

@test "_overlay_images: initContainers are preserved too" {
  run hooks::_overlay_images '[{"name":"wait","image":"reg/wait:tilt-9"},{"name":"app","image":"reg/app:tilt-9"}]' <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: d
spec:
  template:
    spec:
      initContainers:
        - name: wait
          image: lok8s.local/wait
      containers:
        - name: app
          image: lok8s.local/app
YAML
  assert_success
  assert_output --partial 'reg/wait:tilt-9'
  assert_output --partial 'reg/app:tilt-9'
}

@test "_overlay_images: an empty live list is a no-op (first-ever apply)" {
  run hooks::_overlay_images '[]' <<'YAML'
apiVersion: batch/v1
kind: Job
metadata:
  name: mig
spec:
  template:
    spec:
      containers:
        - name: migrate
          image: lok8s.local/kubehz-api-migrate
YAML
  assert_success
  assert_output --partial 'lok8s.local/kubehz-api-migrate'
}

@test "_live_images: a missing object yields an empty array, not a failure" {
  kubectl() { return 1; }
  run hooks::_live_images Job nope ns
  assert_success
  assert_output '[]'
}

# ── Tilt owns the recreate when Tilt owns the objects ────────────────────────
# Preserving live image refs only helps while something is running; a completed,
# cleaned-up Job has nothing to preserve and the raw ref ships anyway
# (measured). Tilt knows the real ref in both cases.

@test "_object_names: one metadata.name per document" {
  run hooks::_object_names "$(cat <<'YAML'
apiVersion: batch/v1
kind: Job
metadata:
  name: mig-a
---
apiVersion: batch/v1
kind: Job
metadata:
  name: mig-b
YAML
)"
  assert_success
  assert_line --index 0 'mig-a'
  assert_line --index 1 'mig-b'
}

@test "_tilt_can_recreate: false when the tilt helpers are not loaded" {
  run hooks::_tilt_can_recreate "$(printf 'kind: Job\nmetadata:\n  name: mig\n')"
  assert_failure
}

@test "_tilt_can_recreate: true only when Tilt knows EVERY object" {
  tilt::has_resource() { [ "$1" = "known" ]; }
  run hooks::_tilt_can_recreate "$(printf 'kind: Job\nmetadata:\n  name: known\n')"
  assert_success
  run hooks::_tilt_can_recreate "$(printf 'kind: Job\nmetadata:\n  name: known\n---\nkind: Job\nmetadata:\n  name: other\n')"
  assert_failure
}

@test "_tilt_can_recreate: false when the selection is empty" {
  tilt::has_resource() { return 0; }
  run hooks::_tilt_can_recreate ""
  assert_failure
}
