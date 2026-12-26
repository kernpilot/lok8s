#!/usr/bin/env bats
# secrets_keys_only_test.bats — the Secret plugin's keys-only setting
# (LOK8S_INTERNAL_SECRETS_KEYS_ONLY) is internal to lo. A value the caller
# exported never reaches a child of lo: the entry pins it to 0 at the start
# (Go: cmd/lo/main.go). Only `lo build --keys-only` turns it on, for its own
# render. The render pins of build::artifacts and addons::render, and
# build::keys_only itself, are tested in build_test.bats and
# bootstrap_test.bats. The last tests are the bash version check of the
# tracing rules in utils/keysonly.sh, the trace guard under errexit and
# under a caller's set -a, and the pins of the copies of that guard.

setup() {
  load "../test_helper"
  setup_tmpdir
}

teardown() {
  teardown_tmpdir
}

# _run_stubbed <entry> <args...>: run an entry of the bash tree against a
# throwaway project dir, with stub tools first on PATH. Each stub logs the
# keys-only value it inherited. The caller's environment carries the
# setting as 1 (and the store-free switch as 1).
_run_stubbed() {
  local entry="${1}"
  shift
  local proj="${BATS_TEST_TMPDIR}/proj" stub="${BATS_TEST_TMPDIR}/stub" tool
  # .kustomize: the plugin home with a Secret plugin, which --keys-only
  # requires. A test that has put its own plugin there keeps it; else the
  # plugin has the keys-only run.
  local plugin="${proj}/.kustomize/secrets.lok8s.dev/v1/secret/Secret"
  mkdir -p "${proj}/clusters/d.dev" "${plugin%/*}" "${stub}"
  if [[ ! -e "${plugin}" ]]; then
    printf '#!/bin/sh\n[ "$1" = --capabilities ] && { printf '"'"'dry-run\\nkeys-only\\n'"'"'; exit 0; }\nexit 1\n' > "${plugin}"
    chmod +x "${plugin}"
  fi
  printf 'kind: Lo\nmetadata:\n  name: d\n' > "${proj}/clusters/d.dev/cluster.lok8s.yaml"
  printf 'resources:\n  - cm.yaml\n' > "${proj}/clusters/d.dev/kustomization.yaml"
  for tool in kubectl kind tilt docker kustomize; do
    cat > "${stub}/${tool}" <<'EOF'
#!/bin/sh
printf '%s keys-only=%s disable=%s%s\n' "$(basename "$0")" "${LOK8S_INTERNAL_SECRETS_KEYS_ONLY-<unset>}" "${LOK8S_SECRETS_DISABLE-<unset>}" "${_ko_at+ _ko_at=${_ko_at}}" >> "${STUB_LOG}"
case "$(basename "$0") ${1:-}" in
  "kustomize build") printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: stub\n' ;;
  *) echo "v1.2.3" ;;
esac
EOF
    chmod +x "${stub}/${tool}"
  done
  export STUB_LOG="${BATS_TEST_TMPDIR}/stub.log"
  : > "${STUB_LOG}"
  run env -C "${proj}" -u KUSTOMIZE_PLUGIN_HOME \
    PATH_BASE="${proj}" \
    PATH_BIN="${_PROJECT_ROOT}/.bin" \
    PATH_LOK8S="${_PROJECT_ROOT}/.lok8s" \
    PATH_SCRIPTS="${_PROJECT_ROOT}/.lok8s" \
    PATH_CLUSTERS="${proj}/clusters" \
    PATH="${stub}:${_PROJECT_ROOT}/.bin:${_PROJECT_ROOT}/.lok8s:${PATH}" \
    LOK8S_INTERNAL_SECRETS_KEYS_ONLY=1 \
    LOK8S_SECRETS_DISABLE=1 \
    "${entry}" "${@}"
}

# _run_lo_stubbed <args...>: the lo entry, run as _run_stubbed runs it.
_run_lo_stubbed() {
  _run_stubbed "${_PROJECT_ROOT}/.lok8s/lo" "${@}"
}

# `lo version` starts the toolchain with no render overlay of its own: what
# the stubs see is what the entry left in the environment.
@test "the lo entry pins the keys-only setting to 0 for every child" {
  [ -x "${_PROJECT_ROOT}/.bin/argsh" ] || skip "argsh binary not available"
  _run_lo_stubbed version </dev/null
  assert_success
  run cat "${STUB_LOG}"
  [ "${#lines[@]}" -eq 5 ] || { echo "want 5 stub lines, got: ${output}"; return 1; }
  assert_line "kubectl keys-only=0 disable=1"
  assert_line "kind keys-only=0 disable=1"
  assert_line "kustomize keys-only=0 disable=1"
  assert_line "tilt keys-only=0 disable=1"
  assert_line "docker keys-only=0 disable=1"
}

# _ko_at is the mark of a trace guard that runs (utils/keysonly.sh): while
# it is set, the first line of each guard does nothing. The lo entry
# unsets a value inherited from the caller, so the guards of lo work. The
# test measures the result: no child of lo gets _ko_at. Each stub logs
# _ko_at when it has one.
@test "no child of the lo entry gets an inherited _ko_at" {
  [ -x "${_PROJECT_ROOT}/.bin/argsh" ] || skip "argsh binary not available"
  export _ko_at=1
  _run_lo_stubbed version </dev/null
  assert_success
  run cat "${STUB_LOG}"
  [ "${#lines[@]}" -eq 5 ] || { echo "want 5 stub lines, got: ${output}"; return 1; }
  assert_line "kubectl keys-only=0 disable=1"
  assert_line "kind keys-only=0 disable=1"
  assert_line "kustomize keys-only=0 disable=1"
  assert_line "tilt keys-only=0 disable=1"
  assert_line "docker keys-only=0 disable=1"
}

# With the setting inherited as 1, `lo build` and `lo build --no-secrets`
# hand kustomize 0; only `lo build --keys-only` hands it 1 (with the
# store-free switch on), prints the render and writes no artifacts.yaml.
@test "lo build gives the keys-only setting 1 only for --keys-only" {
  [ -x "${_PROJECT_ROOT}/.bin/argsh" ] || skip "argsh binary not available"
  local args want
  for args in "build --domain d.dev|kustomize keys-only=0 disable=0" \
              "build --domain d.dev --no-secrets|kustomize keys-only=0 disable=1" \
              "build --domain d.dev --keys-only|kustomize keys-only=1 disable=1"; do
    want="${args#*|}"
    rm -f "${BATS_TEST_TMPDIR}/proj/clusters/d.dev/artifacts.yaml"
    # shellcheck disable=SC2086 # the argv is the words of the case
    _run_lo_stubbed ${args%|*} </dev/null
    assert_success
    run cat "${STUB_LOG}"
    assert_output "${want}"
  done
  # The last case: --keys-only printed the render, wrote no file.
  _run_lo_stubbed build --domain d.dev --keys-only </dev/null
  assert_success
  assert_output --partial "kind: ConfigMap"
  assert_output --partial "lo build: d.dev rendered 1 document(s) -> stdout (keys only)"
  [ ! -e "${BATS_TEST_TMPDIR}/proj/clusters/d.dev/artifacts.yaml" ]
}

@test "lo build --keys-only refuses --split and --single" {
  [ -x "${_PROJECT_ROOT}/.bin/argsh" ] || skip "argsh binary not available"
  local flag
  for flag in --split --single; do
    _run_lo_stubbed build --domain d.dev --keys-only "${flag}" </dev/null
    assert_failure
    assert_output --partial "--keys-only and --split/--single are mutually exclusive (--keys-only writes no file)"
    [ ! -e "${BATS_TEST_TMPDIR}/proj/clusters/d.dev/artifacts.yaml" ]
  done
}

# The k8s lib is also an entry of its own (`.lok8s/libs/k8s infrastructure`),
# without the lo entry and its pin. Its two renders hand kustomize the
# keys-only setting 0 when the caller exported 1.
@test "the k8s entry's renders pin the keys-only setting to 0" {
  [ -x "${_PROJECT_ROOT}/.bin/argsh" ] || skip "argsh binary not available"
  local proj="${BATS_TEST_TMPDIR}/proj" cmd
  mkdir -p "${proj}/clusters/d.dev/targets" "${proj}/clusters/d.dev/secrets" "${proj}/.k8s/overlays/d.dev"
  echo '*' > "${proj}/clusters/d.dev/secrets/.gitignore"
  for cmd in infrastructure platform; do
    _run_stubbed "${_PROJECT_ROOT}/.lok8s/libs/k8s" "${cmd}" --domain d.dev </dev/null
    assert_success
    run cat "${STUB_LOG}"
    assert_output "kustomize keys-only=0 disable=1"
  done
  [ -s "${proj}/clusters/d.dev/artifacts/infrastructure.yaml" ]
  [ -s "${proj}/.k8s/overlays/d.dev/artifacts/platform.yaml" ]
}

# Through the lo entry: `lo build --keys-only` refuses an installed Secret
# plugin without the keys-only run (one that prints only dry-run for
# --capabilities), before kustomize runs. The plugin gets the probe only.
@test "lo build --keys-only refuses an older Secret plugin" {
  [ -x "${_PROJECT_ROOT}/.bin/argsh" ] || skip "argsh binary not available"
  local plugin="${BATS_TEST_TMPDIR}/proj/.kustomize/secrets.lok8s.dev/v1/secret/Secret"
  mkdir -p "${plugin%/*}"
  export PLUGIN_LOG="${BATS_TEST_TMPDIR}/plugin.log"
  printf '#!/bin/sh\necho "plugin $*" >> "${PLUGIN_LOG}"\necho dry-run\n' > "${plugin}"
  chmod +x "${plugin}"
  _run_lo_stubbed build --domain d.dev --keys-only </dev/null
  assert_failure
  assert_output --partial "the Secret plugin .kustomize/secrets.lok8s.dev/v1/secret/Secret does not have the keys-only run"
  refute_output --partial "kind: ConfigMap"
  run cat "${STUB_LOG}"
  refute_output --partial "kustomize"
  run cat "${PLUGIN_LOG}"
  assert_output "plugin --capabilities"
}

# The tracing rules of utils/keysonly.sh need `local -` (bash 4.4) when
# xtrace, functrace or errtrace is on. lo states bash 4.3 as its minimum:
# bash 4.3 with one of these options on stops at the start of lo, with a
# message, and not at the point that holds a Secret value. Without them,
# and with bash 4.4 or later, lo goes on.
@test "keysonly::check_trace_support stops bash 4.3 under a trace, at the start of lo" {
  error() { printf '%s\n' "$*" >&2; }
  # shellcheck source=/dev/null
  source "${_PROJECT_ROOT}/.lok8s/utils/keysonly.sh"
  local flags version
  for flags in himxB hiTB hiEB ehuxTE; do
    run keysonly::check_trace_support 4 3 "${flags}"
    assert_failure 1
    assert_output "lo: bash 4.3 cannot keep Secret values out of a trace or the environment: run lo without set -x, set -T, set -E and set -a, or use bash 4.4 or later"
  done
  run keysonly::check_trace_support 3 2 x
  assert_failure 1
  assert_output --partial "lo: bash 3.2 cannot keep Secret values out of a trace"
  run keysonly::check_trace_support 4 3 ehuBH
  assert_success
  assert_output ""
  for version in "4 4" "4 10" "5 0" "5 3" "6 0"; do
    # shellcheck disable=SC2086 # the major and the minor version
    run keysonly::check_trace_support ${version} ehuxTE
    assert_success
    assert_output ""
  done
  # The lo entry calls it with the version and the options of its bash,
  # before main runs.
  local call main
  call="$(grep -nF 'keysonly::check_trace_support "${BASH_VERSINFO[0]}" "${BASH_VERSINFO[1]}" "$-" || exit 1' "${_PROJECT_ROOT}/.lok8s/lo" | cut -d: -f1)"
  main="$(grep -n '^main() {' "${_PROJECT_ROOT}/.lok8s/lo" | cut -d: -f1)"
  [ -n "${call}" ] && [ -n "${main}" ] && [ "${call}" -lt "${main}" ]
  [[ "$(sed -n "${call}p" "${_PROJECT_ROOT}/.lok8s/lo")" == keysonly::* ]]
}

# The KubeOne merges (drivers/kubeone/config) turn allexport off for a call
# with `local -` (bash 4.4): bash 4.3 with set -a on stops at the start of
# lo as well. Without it, and with bash 4.4 or later, lo goes on.
@test "keysonly::check_trace_support stops bash 4.3 under set -a, at the start of lo" {
  error() { printf '%s\n' "$*" >&2; }
  # shellcheck source=/dev/null
  source "${_PROJECT_ROOT}/.lok8s/utils/keysonly.sh"
  local flags version
  for flags in ahB ehuaBH; do
    run keysonly::check_trace_support 4 3 "${flags}"
    assert_failure 1
    assert_output "lo: bash 4.3 cannot keep Secret values out of a trace or the environment: run lo without set -x, set -T, set -E and set -a, or use bash 4.4 or later"
  done
  for flags in hB ehuBH; do
    run keysonly::check_trace_support 4 3 "${flags}"
    assert_success
    assert_output ""
  done
  for version in "4 4" "5 3"; do
    # shellcheck disable=SC2086 # the major and the minor version
    run keysonly::check_trace_support ${version} ehuaBH
    assert_success
    assert_output ""
  done
}

# The trace guard (the first of the two tracing lines of utils/keysonly.sh),
# in a new bash with the options of lo and errtrace and functrace on: a
# command that fails in a function that the guarded function calls, after
# the guarded function holds a value, ends both functions there. The
# guarded function returns the status to its caller, the ERR trap of the
# caller runs once in the caller (main), with errtrace, functrace and the
# RETURN trap of the caller back, and errexit then ends the shell. The ERR
# trap turns tracing on: the value is in no trace. Without errexit, and in
# an `if` condition (where bash ignores errexit), the function goes on after
# the failed command, as bash does without the guard, and the ERR trap of
# the caller does not run in the function.
@test "the trace guard returns a failure to its caller under set -eE" {
  local guard dir="${BATS_TEST_TMPDIR}/unwind" opts
  guard="$(sed -n '/^keysonly::read_checked_file() {$/{n;p;q;}' "${_PROJECT_ROOT}/.lok8s/utils/keysonly.sh")"
  [[ "${guard}" == '  [[ $- != *[TE]* '* ]] || { echo "no trace guard: ${guard}"; return 1; }
  mkdir -p "${dir}"
  {
    printf 'probe() {\n%s\n' "${guard}"
    # shellcheck disable=SC2016 # the lines of the probe
    printf '%s\n' '  [[ $- != *[xa]* ]] || { local -; set +xa; }' \
      '  local value="unwind-canary"' \
      '  probe_step "${value}"' \
      '  echo "probe went on" >> "${UNWIND_DIR}/after"' \
      '}' \
      'probe_step() { false; echo "step went on" >> "${UNWIND_DIR}/after"; }' \
      'on_err() { printf "%s E=%s T=%s %s\n" "${FUNCNAME[1]-main}" "${1//[^E]/}" "${1//[^T]/}" "$(trap -p RETURN)" >> "${UNWIND_DIR}/err"; }'
  } > "${dir}/probe.sh"
  export UNWIND_DIR="${dir}"
  for opts in -eE -E if; do
    rm -f "${dir}/after" "${dir}/err"
    # shellcheck disable=SC2016 # the script of the new bash
    run bash -c '
      set -uo pipefail -E -T
      [[ "$1" == -E ]] || set -e
      source "$2"
      trap "on_err \"\$-\"; set -x" ERR
      trap ":" RETURN
      set -x
      if [[ "$1" == if ]]; then if probe; then echo "probe returned 0" >> "${UNWIND_DIR}/after"; fi; else probe; fi
      echo "caller went on" >> "${UNWIND_DIR}/after"' _ "${opts}" "${dir}/probe.sh"
    refute_output --partial "unwind-canary"
    if [[ "${opts}" == -eE ]]; then
      assert_failure 1
      [ ! -e "${dir}/after" ] || { echo "-eE: $(cat "${dir}/after")"; return 1; }
      [ "$(cat "${dir}/err")" = "main E=E T=T trap -- ':' RETURN" ] || { echo "-eE: the ERR trap wrote: $(cat "${dir}/err" 2>/dev/null)"; return 1; }
    else
      assert_success
      [ ! -e "${dir}/err" ] || { echo "${opts}: the ERR trap ran: $(cat "${dir}/err")"; return 1; }
      local want=$'step went on\nprobe went on\ncaller went on'
      [[ "${opts}" != if ]] || want=$'step went on\nprobe went on\nprobe returned 0\ncaller went on'
      [ "$(cat "${dir}/after")" = "${want}" ] || { echo "${opts}: $(cat "${dir}/after")"; return 1; }
    fi
  done
}

# The trace guard in a function that a guarded function calls, under
# functrace and a RETURN trap of the caller (as build::split calls
# build::_secret_unchanged): the outer function sets a RETURN trap (its
# cleanup) and calls the inner one in a pipeline, in a command substitution
# and as a plain command. While the outer guard runs, the inner guard does
# not run again: it would set the RETURN trap of the outer function back in
# its own frame, and bash would run that cleanup when the inner function
# returns. The cleanup runs once, when the outer function returns.
@test "the trace guard does not run again in a function that a guarded function calls" {
  local guard dir="${BATS_TEST_TMPDIR}/nested"
  guard="$(sed -n '/^keysonly::read_checked_file() {$/{n;p;q;}' "${_PROJECT_ROOT}/.lok8s/utils/keysonly.sh")"
  [[ "${guard}" == '  [[ $- != *[TE]* '* ]] || { echo "no trace guard: ${guard}"; return 1; }
  mkdir -p "${dir}"
  {
    printf 'outer() {\n%s\n' "${guard}"
    # shellcheck disable=SC2016 # the lines of the probe
    printf '%s\n' '  [[ $- != *[xa]* ]] || { local -; set +xa; }' \
      '  trap '\''echo cleanup >> "${NESTED_DIR}/log"'\'' RETURN' \
      '  echo in | inner pipe' \
      '  local got; got="$(inner comsub < /dev/null)"; echo "${got}" >> "${NESTED_DIR}/log"' \
      '  inner plain < /dev/null' \
      '  echo "outer went on" >> "${NESTED_DIR}/log"' \
      '}'
    printf 'inner() {\n%s\n' "${guard}"
    # shellcheck disable=SC2016 # the lines of the probe
    printf '%s\n' '  [[ $- != *[xa]* ]] || { local -; set +xa; }' \
      '  cat > /dev/null' \
      '  [[ "${1}" == comsub ]] && echo "inner ${1}" || echo "inner ${1}" >> "${NESTED_DIR}/log"' \
      '}'
  } > "${dir}/probe.sh"
  export NESTED_DIR="${dir}"
  # shellcheck disable=SC2016 # the script of the new bash
  run bash -c '
    set -euo pipefail -E -T
    source "$1"
    trap ":" RETURN
    outer
    echo "caller went on" >> "${NESTED_DIR}/log"' _ "${dir}/probe.sh"
  assert_success
  [ "$(cat "${dir}/log")" = $'inner pipe\ninner comsub\ninner plain\nouter went on\ncleanup\ncaller went on' ] \
    || { cat "${dir}/log"; return 1; }
}

# _guard_trap_probe <name> <options> <kinds> [fail]: the probe of the tests
# below. It runs a function with the trace guard of
# keysonly::read_checked_file in a new bash, under the options <options>
# (set -T, set -E or both) and a trap of the caller for each kind in
# <kinds> (DEBUG, RETURN, ERR). Each trap writes its kind, the subshell
# level and the function of each of its runs to the file log. With fail,
# the function ends with a failed command, so that it returns 1. After the
# call, the new bash runs the traps again: DEBUG before the next commands,
# RETURN when the function other returns, ERR after a failed command. It
# writes its options and its traps before and after the call with no
# command substitution, so that no trap of the probe itself runs in a
# subshell.
_guard_trap_probe() {
  local guard dir="${BATS_TEST_TMPDIR}/read-${1}" last=':'
  [[ "${4-}" != fail ]] || last='false'
  guard="$(sed -n '/^keysonly::read_checked_file() {$/{n;p;q;}' "${_PROJECT_ROOT}/.lok8s/utils/keysonly.sh")"
  [[ "${guard}" == '  [[ $- != *[TE]* '* ]] || { echo "no trace guard: ${guard}"; return 1; }
  mkdir -p "${dir}"
  {
    printf 'probe() {\n%s\n' "${guard}"
    # shellcheck disable=SC2016 # the lines of the probe
    printf '%s\n' '  [[ $- != *[xa]* ]] || { local -; set +xa; }' \
      '  echo "probe went on"' \
      "  ${last}" \
      '}' \
      'other() { :; }' \
      'log_line='\''printf "%s %s %s\n" KIND "${BASH_SUBSHELL}" "${FUNCNAME[0]-main}" >> "${PROBE_DIR}/log"'\'
  } > "${dir}/probe.sh"
  export PROBE_DIR="${dir}"
  # shellcheck disable=SC2016 # the script of the new bash
  run bash -c '
    set +eET; trap - DEBUG RETURN ERR
    d="$1" opts="$2" kinds="$3"
    source "${d}/probe.sh"
    set "${opts}"
    for kind in ${kinds}; do trap "${log_line/KIND/${kind}}" "${kind}"; done
    { printf "%s\n" "$-"; trap -p DEBUG RETURN ERR; } > "${d}/before"
    probe
    rc=$?
    { printf "%s\n" "$-"; trap -p DEBUG RETURN ERR; } > "${d}/after"
    echo "probe rc ${rc}"
    other
    false
    trap - DEBUG RETURN ERR
    cmp -s "${d}/before" "${d}/after" && echo "state back"' _ "${dir}" "${2}" "${3}"
}

# The trace guard reads the traps of its caller with functrace off
# (utils/keysonly.sh): the command substitution of the read inherits no
# DEBUG or RETURN trap. For each kind of trap, and for the three kinds
# under set -T and set -E together, the trap of the caller runs at the
# subshell level of the caller only (0), the function goes on, the options
# and the traps of the caller are back after the call, and the trap runs
# again after it.
@test "the trace guard reads the traps with functrace off: a DEBUG trap of the caller" {
  local log="${BATS_TEST_TMPDIR}/read-debug/log"
  _guard_trap_probe debug -T DEBUG
  assert_success
  assert_output $'probe went on\nprobe rc 0\nstate back'
  grep -qx 'DEBUG 0 probe' "${log}" || { echo "the trap did not run in the function:"; cat "${log}"; return 1; }
  grep -qx 'DEBUG 0 other' "${log}" || { echo "the trap did not run after the call:"; cat "${log}"; return 1; }
  ! grep -qv '^DEBUG 0 ' "${log}" || { echo "the trap ran in a subshell:"; grep -v '^DEBUG 0 ' "${log}"; return 1; }
}

@test "the trace guard reads the traps with functrace off: a RETURN trap of the caller" {
  local log="${BATS_TEST_TMPDIR}/read-return/log"
  _guard_trap_probe return -T RETURN
  assert_success
  assert_output $'probe went on\nprobe rc 0\nstate back'
  [ "$(cat "${log}")" = $'RETURN 0 probe\nRETURN 0 other' ] || { cat "${log}"; return 1; }
}

@test "the trace guard reads the traps with functrace off: an ERR trap of the caller" {
  local log="${BATS_TEST_TMPDIR}/read-err/log"
  _guard_trap_probe err -E ERR
  assert_success
  assert_output $'probe went on\nprobe rc 0\nstate back'
  [ "$(cat "${log}")" = 'ERR 0 main' ] || { cat "${log}"; return 1; }
}

# A failed command at the end of the function, under set -E: the function
# returns 1, and the ERR trap of the caller runs once for the call, in the
# frame of the caller, and not in the function. Then it runs once more for
# the failed command after the call.
@test "the trace guard reads the traps with functrace off: an ERR trap of the caller and a failed command" {
  local log="${BATS_TEST_TMPDIR}/read-err-fail/log"
  _guard_trap_probe err-fail -E ERR fail
  assert_success
  assert_output $'probe went on\nprobe rc 1\nstate back'
  [ "$(cat "${log}")" = $'ERR 0 main\nERR 0 main' ] || { cat "${log}"; return 1; }
}

# set -T and set -E together, with a DEBUG, a RETURN and an ERR trap of
# the caller, and a failed command at the end of the function.
@test "the trace guard reads the traps with functrace off: three traps of the caller under set -ET" {
  local log="${BATS_TEST_TMPDIR}/read-all/log"
  _guard_trap_probe all -ET 'DEBUG RETURN ERR' fail
  assert_success
  assert_output $'probe went on\nprobe rc 1\nstate back'
  ! grep -qv '^[A-Z]* 0 ' "${log}" || { echo "a trap ran in a subshell:"; grep -v '^[A-Z]* 0 ' "${log}"; return 1; }
  grep -qx 'DEBUG 0 probe' "${log}" || { echo "the DEBUG trap did not run in the function:"; cat "${log}"; return 1; }
  grep -qx 'DEBUG 0 other' "${log}" || { echo "the DEBUG trap did not run after the call:"; cat "${log}"; return 1; }
  [ "$(grep -v '^DEBUG ' "${log}")" = $'RETURN 0 probe\nERR 0 main\nRETURN 0 other\nERR 0 main' ] || { cat "${log}"; return 1; }
}

# _guard_errexit_probe: the probe of the test below. It runs a function
# with the trace guard of keysonly::read_checked_file in a new bash, under
# set -eET and a DEBUG, a RETURN and an ERR trap of the caller. A command
# fails in the middle of the function. Each trap writes its kind, the
# subshell level and the function of each of its runs to the file log. The
# ERR trap also writes the options and the traps of the caller to the file
# after, as the new bash wrote them to the file before ahead of the call.
_guard_errexit_probe() {
  local guard dir="${BATS_TEST_TMPDIR}/read-errexit"
  guard="$(sed -n '/^keysonly::read_checked_file() {$/{n;p;q;}' "${_PROJECT_ROOT}/.lok8s/utils/keysonly.sh")"
  [[ "${guard}" == '  [[ $- != *[TE]* '* ]] || { echo "no trace guard: ${guard}"; return 1; }
  mkdir -p "${dir}"
  {
    printf 'probe() {\n%s\n' "${guard}"
    # shellcheck disable=SC2016 # the lines of the probe
    printf '%s\n' '  [[ $- != *[xa]* ]] || { local -; set +xa; }' \
      '  echo "probe went on"' \
      '  false' \
      '  echo "probe went on after the failed command"' \
      '}' \
      'log_line='\''printf "%s %s %s\n" KIND "${BASH_SUBSHELL}" "${FUNCNAME[0]-main}" >> "${PROBE_DIR}/log"'\' \
      'st_line='\''printf "%s\n" "$-" > "${PROBE_DIR}/after"; builtin trap -p DEBUG RETURN ERR >> "${PROBE_DIR}/after"'\'
  } > "${dir}/probe.sh"
  export PROBE_DIR="${dir}"
  # shellcheck disable=SC2016 # the script of the new bash
  run bash -c '
    set +eET; trap - DEBUG RETURN ERR
    d="$1"
    source "${d}/probe.sh"
    set -eET
    trap "${log_line/KIND/DEBUG}" DEBUG
    trap "${log_line/KIND/RETURN}" RETURN
    trap "${log_line/KIND/ERR}; ${st_line}" ERR
    printf "%s\n" "$-" > "${d}/before"
    builtin trap -p DEBUG RETURN ERR >> "${d}/before"
    probe
    echo "caller went on"' _ "${dir}"
}

# Under set -eET, a failed command in the middle of the function: the
# function stops there, and the failure reaches the caller as under
# errexit. The ERR trap of the caller runs once, in the frame of the
# caller, with the options and the traps of the caller back. Then errexit
# ends the shell with the status of the failed command.
@test "the trace guard sets the traps back under set -eET: a failed command in the function" {
  local dir="${BATS_TEST_TMPDIR}/read-errexit" opts
  _guard_errexit_probe
  assert_failure 1
  assert_output "probe went on"
  ! grep -qv '^[A-Z]* 0 ' "${dir}/log" || { echo "a trap ran in a subshell:"; grep -v '^[A-Z]* 0 ' "${dir}/log"; return 1; }
  [ "$(grep '^ERR ' "${dir}/log")" = 'ERR 0 main' ] || { cat "${dir}/log"; return 1; }
  cmp -s "${dir}/before" "${dir}/after" || { echo "before:"; cat "${dir}/before"; echo "after:"; cat "${dir}/after" 2>&1; return 1; }
  opts="$(head -n 1 "${dir}/after")"
  [[ "${opts}" == *e* && "${opts}" == *E* && "${opts}" == *T* ]] || { echo "${opts}"; return 1; }
  [ "$(grep -c '^trap -- ' "${dir}/after")" -eq 3 ] || { cat "${dir}/after"; return 1; }
}

# _guard_read_probe <case>: the probe of the three tests below. It runs a
# function with the trace guard of keysonly::read_checked_file in a new
# bash, under set -T and the state of the caller of <case>:
#   trap-fn       a function of the caller named trap, which prints a
#                 command line for -p and then runs the builtin; a DEBUG
#                 trap.
#   xtrace        set -x, a trace to stdout (BASH_XTRACEFD=1) and a PS4
#                 that holds a newline and a command line.
#   xtrace-debug  the trace and the PS4 of xtrace, and a DEBUG trap that
#                 turns on xtrace before the read of the traps, and nowhere
#                 else. So the trap does not turn xtrace on again before the
#                 state after the call is written.
# Each command line writes the file sentinel. The new bash writes its
# options and its traps before and after the call, each with a simple
# command and the builtin, so that a trace goes to stdout and not into the
# files.
_guard_read_probe() {
  local guard dir="${BATS_TEST_TMPDIR}/read-${1}"
  guard="$(sed -n '/^keysonly::read_checked_file() {$/{n;p;q;}' "${_PROJECT_ROOT}/.lok8s/utils/keysonly.sh")"
  [[ "${guard}" == '  [[ $- != *[TE]* '* ]] || { echo "no trace guard: ${guard}"; return 1; }
  mkdir -p "${dir}"
  {
    printf 'probe() {\n%s\n' "${guard}"
    # shellcheck disable=SC2016 # the lines of the probe
    printf '%s\n' '  [[ $- != *[xa]* ]] || { local -; set +xa; }' \
      '  echo "probe went on"' \
      '}' \
      'st() { printf "%s\n" "$-" > "${PROBE_DIR}/$1"; builtin trap -p DEBUG RETURN ERR >> "${PROBE_DIR}/$1"; }'
  } > "${dir}/probe.sh"
  export PROBE_DIR="${dir}"
  # shellcheck disable=SC2016 # the script of the new bash
  run bash -c '
    set +eET; trap - DEBUG RETURN ERR
    d="$1"
    source "${d}/probe.sh"
    line="touch ${d@Q}/sentinel"
    case "$2" in
      trap-fn)
        trap() { [[ "${1-}" != -p ]] || printf "%s\n" "${line}"; builtin trap "$@"; }
        set -T; trap ":" DEBUG ;;
      xtrace) PS4="+ "$'"'"'\n'"'"'"${line}"$'"'"'\n'"'"'; BASH_XTRACEFD=1; set -xT ;;
      xtrace-debug) PS4="+ "$'"'"'\n'"'"'"${line}"$'"'"'\n'"'"'; BASH_XTRACEFD=1; set -xT
        trap '"'"'[[ "${BASH_COMMAND}" != _ko_traps=* ]] || set -x'"'"' DEBUG ;;
    esac
    st before
    probe
    st after
    builtin trap - DEBUG RETURN ERR
    { set +x; } 2> /dev/null
    cmp -s "${d}/before" "${d}/after" && echo "state back"' _ "${dir}" "${1}"
}

# The trace guard reads the traps through the builtin, with tracing and
# functrace off (utils/keysonly.sh). Under a function of the caller named
# trap, and under a trace to stdout with a PS4 that holds a command line,
# the command line does not run, the function goes on, and the options
# (xtrace too) and the traps of the caller are back after the call.
@test "the trace guard reads the traps through the builtin: a function of the caller named trap" {
  local dir="${BATS_TEST_TMPDIR}/read-trap-fn"
  _guard_read_probe trap-fn
  assert_success
  assert_output $'probe went on\nstate back'
  [ ! -e "${dir}/sentinel" ] || { echo "the command line ran"; return 1; }
  [[ "$(head -n 1 "${dir}/after")" == *T* ]] || { cat "${dir}/after"; return 1; }
  grep -qxF "trap -- ':' DEBUG" "${dir}/after" || { cat "${dir}/after"; return 1; }
}

@test "the trace guard reads the traps with tracing off: a trace to stdout under set -xT" {
  local dir="${BATS_TEST_TMPDIR}/read-xtrace"
  _guard_read_probe xtrace
  assert_success
  assert_line "probe went on"
  assert_line "state back"
  [ ! -e "${dir}/sentinel" ] || { echo "the command line ran"; return 1; }
  [[ "$(head -n 1 "${dir}/after")" == *x*T* ]] || { cat "${dir}/after"; return 1; }
}

@test "the trace guard reads the traps with tracing off: a trace to stdout and a DEBUG trap that turns on tracing before the read" {
  local dir="${BATS_TEST_TMPDIR}/read-xtrace-debug"
  _guard_read_probe xtrace-debug
  assert_success
  assert_line "probe went on"
  assert_line "state back"
  [ ! -e "${dir}/sentinel" ] || { echo "the command line ran"; return 1; }
  [[ "$(head -n 1 "${dir}/after")" == *x*T* ]] || { cat "${dir}/after"; return 1; }
  grep -qF "_ko_traps=* ]] || set -x' DEBUG" "${dir}/after" || { cat "${dir}/after"; return 1; }
}

# The second line of the guard turns off allexport (set -a) too: under
# allexport each assignment of a function, also to a local, goes into the
# environment of each child that it starts (utils/keysonly.sh). Each trace
# guard has that line next. The other lines of the bash tree do not turn
# off tracing or allexport: a set +x or set +a outside the two guard lines,
# in any spacing, fails the test.
@test "each trace guard has the line that turns off tracing and allexport next" {
  local second='  [[ $- != *[xa]* ]] || { local -; set +xa; }' hit line i rest
  local -a pairs hits
  mapfile -t hits < <(grep -rnE --exclude-dir=legacy --exclude='Secret.*' \
    'set[[:space:]]+(\+[[:alpha:]]*[xa]|\+o[[:space:]]+(xtrace|allexport))' "${_PROJECT_ROOT}/.lok8s" |
    grep -v -E '^[^:]+:[0-9]+:[[:space:]]*#' || true)
  (( ${#hits[@]} >= 2 * 103 )) || { echo "${#hits[@]} lines turn off tracing or allexport"; return 1; }
  for hit in "${hits[@]}"; do
    line="${hit#*:*:}"
    line="${line//"${second#  }"/}"
    line="${line//'set +xT -E;'/}"
    line="${line//'{ set +x; } > /dev/null 2>&1; builtin trap -p'/}"
    [[ ! "${line}" =~ set[[:space:]]+(\+[[:alpha:]]*[xa]|\+o[[:space:]]+(xtrace|allexport)) ]] ||
      { echo "not a guard line: ${hit}"; return 1; }
  done
  mapfile -t pairs < <(grep -rh -A1 --no-group-separator --exclude-dir=legacy --exclude='Secret.*' -F '_ko_traps="' \
    "${_PROJECT_ROOT}/.lok8s")
  (( ${#pairs[@]} % 2 == 0 && ${#pairs[@]} >= 2 * 103 )) || { echo "${#pairs[@]} lines"; return 1; }
  # The line, then nothing, or two spaces or more and a comment.
  for ((i = 1; i < ${#pairs[@]}; i += 2)); do
    rest="${pairs[i]#"${second}"}"
    [[ "${pairs[i]}" == "${second}"* && ( -z "${rest}" || ( "${rest}" == '  '*'#'* && "${rest%%#*}" != *[!' ']* ) ) ]] ||
      { echo "after a trace guard: ${pairs[i]}"; return 1; }
  done
}

# Some functions that hold Secret bytes have no trace guard, only the line
# that turns off tracing and allexport, as their first line. The list holds
# each of them: a function of the list without that line first, or such a
# function that is not in the list, fails the test.
@test "each guarded function without a trace guard starts with the line that turns off tracing and allexport" {
  local second='  [[ $- != *[xa]* ]] || { local -; set +xa; }' i rest got
  local -a pairs names=() want=(
    bootstrap::_hooks_dry_failed bootstrap::_hooks_gone bootstrap::_wait_asked
    kapply::heal_scope kapply::heals kapply::non_scalar_key
    kubehz::_hosted_kubeconfig_get kubehz::api_call node::join_config
    stamp::_ensure_key stamp::_entry stamp::_file_id stamp::_hmac stamp::_link_record
    stamp::_read_key stamp::_record stamp::_sum stamp::_tree_records stamp::begin
    stamp::check stamp::file_sum stamp::finish stamp::identity stamp::store_mac
  )
  mapfile -t pairs < <(grep -rh -B1 --no-group-separator --exclude-dir=legacy --exclude='Secret.*' -F "${second#  }" \
    "${_PROJECT_ROOT}/.lok8s")
  (( ${#pairs[@]} % 2 == 0 )) || { echo "${#pairs[@]} lines"; return 1; }
  for ((i = 1; i < ${#pairs[@]}; i += 2)); do
    if [[ "${pairs[i]}" =~ ^[[:space:]]*# || "${pairs[i - 1]}" == *'_ko_traps="'* ]]; then continue; fi
    [[ "${pairs[i - 1]}" =~ ^([A-Za-z_][A-Za-z0-9_:]*)\(\)\ \{$ ]] || { echo "before the line: ${pairs[i - 1]}"; return 1; }
    rest="${pairs[i]#"${second}"}"
    [[ "${pairs[i]}" == "${second}"* && ( -z "${rest}" || ( "${rest}" == '  '*'#'* && "${rest%%#*}" != *[!' ']* ) ) ]] ||
      { echo "in ${BASH_REMATCH[1]}: ${pairs[i]}"; return 1; }
    names+=("${BASH_REMATCH[1]}")
  done
  got="$(printf '%s\n' "${names[@]}" | LC_ALL=C sort)"
  [ "${got}" = "$(printf '%s\n' "${want[@]}" | LC_ALL=C sort)" ] ||
    { diff <(printf '%s\n' "${want[@]}" | LC_ALL=C sort) <(printf '%s\n' "${got}") || true; return 1; }
}

# Under a caller's set -a, bash exports each assignment, also to a local,
# so each child of a function would get the values that the function holds.
# Here two guarded functions hold an artifact with a Secret value and run yq
# on it (keysonly::has_marker). The yq first on PATH writes its environment
# to a file, then runs the real yq. The value is in no such environment,
# both functions give the copy back, and the caller keeps set -a.
@test "under a caller's set -a, a guarded function puts no Secret value into the environment of a child" {
  local dir="${BATS_TEST_TMPDIR}/allexport" real
  real="$(command -v yq)"
  mkdir -p "${dir}/bin"
  printf '#!/usr/bin/env bash\nenv >> "%s/env.log"\nexec "%s" "$@"\n' "${dir}" "${real}" > "${dir}/bin/yq"
  chmod +x "${dir}/bin/yq"
  printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: s\nstringData:\n  password: allexport-canary-7q2w\n' > "${dir}/artifact.yaml"
  : > "${dir}/env.log"
  # shellcheck disable=SC2016 # the script of the new bash
  PATH="${dir}/bin:${PATH}" run bash -c '
    source "$1/utils/verbose.sh"; source "$1/utils/keysonly.sh"
    set -a
    keysonly::read_checked_artifact d.dev "$2" > "$3/a.out" || exit 1
    keysonly::read_checked_file lo "the artifact" "$2" > "$3/f.out" || exit 1
    if [[ $- == *a* ]]; then echo "allexport: on"; else echo "allexport: off"; fi' _ "${_PROJECT_ROOT}/.lok8s" "${dir}/artifact.yaml" "${dir}"
  assert_success
  assert_output "allexport: on"
  cmp "${dir}/artifact.yaml" "${dir}/a.out"
  cmp "${dir}/artifact.yaml" "${dir}/f.out"
  (( $(grep -c '^PATH=' "${dir}/env.log") >= 2 )) || { echo "yq ran $(grep -c '^PATH=' "${dir}/env.log") times"; return 1; }
  ! grep -q 'allexport-canary-7q2w' "${dir}/env.log" || { echo "a child of the function got the value"; return 1; }
}

# A set -a while the libraries are sourced exports each assignment of their
# top level, also the empty KAPPLY_LAST_OUTPUT of utils/kapply.sh. A later
# assignment keeps the export attribute, also under the set +a of a guard.
# kapply::_apply_pass stores the kubectl output in that global. Here the
# kubectl first on PATH prints an error with a Secret value, and the next
# child writes its environment to a file: the value is not in it.
@test "under a set -a while the libraries are sourced, the kubectl output of an apply goes to no child" {
  local dir="${BATS_TEST_TMPDIR}/allexport-source"
  mkdir -p "${dir}/bin"
  printf '#!/usr/bin/env bash\ncat > /dev/null\necho "Error: secret \\"s\\" is invalid: data.password: %s"\nexit 1\n' \
    'kapply-canary-4m8x' > "${dir}/bin/kubectl"
  chmod +x "${dir}/bin/kubectl"
  # shellcheck disable=SC2016 # the script of the new bash
  PATH="${dir}/bin:${PATH}" run bash -c '
    unset KAPPLY_PRIVATE_LOG KAPPLY_TTY LO_SHOW_SENSITIVE_OUTPUT
    set -a
    source "$1/utils/verbose.sh"; source "$1/utils/kapply.sh"
    kapply::_apply_pass probe "kind: ConfigMap" > /dev/null 2>&1
    [[ "${KAPPLY_LAST_OUTPUT}" == *"$3"* ]] || { echo "the global has no output"; exit 1; }
    env > "$2/env.log"
    if [[ $- == *a* ]]; then echo "allexport: on"; else echo "allexport: off"; fi' _ "${_PROJECT_ROOT}/.lok8s" "${dir}" 'kapply-canary-4m8x'
  assert_success
  assert_output "allexport: on"
  grep -q '^PATH=' "${dir}/env.log"
  ! grep -q 'kapply-canary-4m8x' "${dir}/env.log" || { echo "a child got the kubectl output"; return 1; }
}

# Each copy of the trace guard in the bash tree is the same line, so the
# test above holds for each of them (utils/keysonly.sh).
@test "each copy of the trace guard is the same line" {
  local -a copies
  mapfile -t copies < <(grep -rh '_ko_traps="' "${_PROJECT_ROOT}/.lok8s" | sed 's/^ *//' | sort | uniq -c)
  [ "${#copies[@]}" -eq 1 ] || { printf '%s\n' "${copies[@]}"; return 1; }
  [[ "${copies[0]}" =~ ^\ *([0-9]+)\ \[\[\ \$-\ !=\ \*\[TE\]\*\  ]] || { echo "${copies[0]}"; return 1; }
  (( BASH_REMATCH[1] >= 38 )) || { echo "${BASH_REMATCH[1]} copies"; return 1; }
}

# A check that a credential is set reads ${NAME:+set} (utils/keysonly.sh):
# bash -x prints the expanded word, so [[ -n "${HCLOUD_TOKEN:-}" ]] would
# put the token in the trace of a caller, also in a function with no trace
# guard. The names are the provider and platform credentials of lo (the KKP
# token too), also the Robot password under the names of the CCM. An indirect check
# (${!name}) can read any of them, so it reads ${!name:+set} too. The
# patterns find each form of the check that expands the value: -n or -z
# with the value quoted or not, a bare operand ([[ "${X:-}" ]]), a compare
# with "", and : "${X:?}"; the value as ${X}, ${X:-}, ${X-}, ${X:?},
# ${X:=} or $X. A comment line does not count.
@test "no check that a credential is set expands its value" {
  local names exp hits form
  local -a pats
  names='HCLOUD_TOKEN|HROBOT_USER|HROBOT_PASSWORD|ROBOT_PASSWORD|HETZNER_ROBOT_PASSWORD|AWS_ACCESS_KEY_ID|AWS_SECRET_ACCESS_KEY|KUBEHZ_TOKEN|KUBEHZ_AGENT_CLIENT_SECRET|KKP_TOKEN'
  exp='(\$\{('"${names}"'|![A-Za-z_][A-Za-z0-9_]*)(:?[-?=][^}]*)?\}|\$('"${names}"')([^A-Za-z0-9_]|$))'
  pats=(
    -e '-[nz] +"?'"${exp}"
    -e '-[nz] +"[^"]*'"${exp}"
    -e '(\[\[|\[|test|&&|\|\|) +"?'"${exp}"'"? *(\]\]|\]|&&|\|\||[!=]?= *""|$)'
    -e '(^[[:space:]]*|[;&|] *): +"?\$\{('"${names}"'|![A-Za-z_][A-Za-z0-9_]*):?[?=]'
  )
  hits="$(grep -rnE --exclude-dir=legacy --exclude='Secret.*' "${pats[@]}" "${_PROJECT_ROOT}/.lok8s" |
    grep -v -E '^[^:]+:[0-9]+:[[:space:]]*#' || true)"
  [[ -z "${hits}" ]] || { printf '%s\n' "${hits}"; return 1; }
  # The patterns find each old form, and not the new one.
  for form in '[[ -n "${HCLOUD_TOKEN:-}" ]]' '[[ -n ${HCLOUD_TOKEN:-} ]]' '[[ -n "$HCLOUD_TOKEN" ]]' \
    '[[ -n "${HROBOT_PASSWORD-}" ]]' '[[ "${KUBEHZ_TOKEN:-}" ]]' '[[ "${HCLOUD_TOKEN:-}" != "" ]]' \
    '[ -n "${AWS_ACCESS_KEY_ID:-}" ]' 'test -n "${AWS_SECRET_ACCESS_KEY:-}"' '[[ -z "${HROBOT_PASSWORD}" ]]' \
    '[[ -n "${ctx}" || -n "${KUBEHZ_TOKEN:-}" ]]' '[[ -n "${ctx}" && "${KUBEHZ_TOKEN}" ]]' \
    '[[ -n "${KUBEHZ_AGENT_CLIENT_ID:+set}${KUBEHZ_AGENT_CLIENT_SECRET:-}" ]]' \
    '[[ -n "${ROBOT_PASSWORD:-}" ]]' '[[ -n "${HETZNER_ROBOT_PASSWORD:-}" ]]' \
    '[[ -n "${!name:-}" ]]' '[[ -z "${!k}" ]]' '[[ -n "${HCLOUD_TOKEN:?}" ]]' \
    ': "${HCLOUD_TOKEN:?missing}"' '  : "${HROBOT_USER:=x}"' '[[ -z "${KKP_TOKEN:-}" ]]'; do
    printf '%s\n' "${form}" | grep -qE "${pats[@]}" || { echo "the patterns miss: ${form}"; return 1; }
  done
  for form in '[[ -n "${HCLOUD_TOKEN:+set}" ]]' '[[ -n "${!name:+set}" ]]' '[[ -n "${HCLOUD_TOKEN+set}" ]]' \
    '[[ -z "${KKP_TOKEN:+set}" ]]' '[[ -n "${HCLOUD_CONTEXT:-}" ]]' '[[ -n "${HCLOUD_TOKEN_FILE:-}" ]]' '(( ${#HCLOUD_TOKEN} ))' \
    '[[ "${HCLOUD_TOKEN}" == *[[:cntrl:]]* ]]' 'error "HCLOUD_TOKEN: ${HCLOUD_TOKEN:-}"'; do
    ! printf '%s\n' "${form}" | grep -qE "${pats[@]}" || { echo "the patterns find: ${form}"; return 1; }
  done
}

# The functions of the kubehz libs that hold the trace guard, as
# "<file under .lok8s/libs/kubehz> <function>": the entries that send a
# credential (a bearer, an hcloud token, a client secret) and the helpers
# that write a join file. A probe of one entry (assert_no_trace_leak) runs
# the guard; this list pins the two lines in each of them.
KUBEHZ_TRACE_ENTRIES=(
  "agent kubehz::space::list"
  "agent kubehz::space::get"
  "agent kubehz::space::create"
  "agent kubehz::space::delete"
  "agent kubehz::space::lease"
  "agent kubehz::space::kubeconfig"
  "agent kubehz::cluster::list"
  "agent kubehz::cluster::get"
  "agent kubehz::cluster::lease"
  "agent kubehz::cluster::kubeconfig"
  "hosted kubehz::provision_hosted"
  "hosted kubehz::destroy_hosted"
  "main kubehz::claim_key_own"
  "main kubehz::ensure_claim_key"
  "main kubehz::direct_claim"
  "main kubehz::register_cluster"
  "main kubehz::deregister_cluster"
  "main kubehz::status"
  "main kubehz::assess"
  "main kubehz::token"
  "main kubehz::re-enroll"
  "node node::join"
  "node node::remove"
  "node node::status"
  "shared kubehz::_api_call"
  "shared kubehz::space_api_call"
  "shared kubehz::write_join_file"
  "shared kubehz::space_write_join_ticket"
  "shared kubehz::space_mint_join"
)

# Each listed function starts with the trace guard of utils/keysonly.sh,
# then the line that clears set -x and set -a for its own run. The list
# holds each function of the kubehz libs with the guard, so a new guard
# needs a row here.
@test "each kubehz entry that sends a credential starts with the two trace guard lines" {
  local te entry fn guarded
  local -a lines files=()
  te="$(sed -n '/^keysonly::read_checked_file() {$/{n;p;q}' "${_PROJECT_ROOT}/.lok8s/utils/keysonly.sh")"
  [[ "${te}" == *'_ko_traps="'* ]] || { echo "no trace guard in keysonly::read_checked_file: ${te}"; return 1; }
  for entry in "${KUBEHZ_TRACE_ENTRIES[@]}"; do
    fn="${entry#* }"
    mapfile -t lines < <(awk -v f="${fn}() {" '$0 == f { getline a; getline b; print a; print b; exit }' \
      "${_PROJECT_ROOT}/.lok8s/libs/kubehz/${entry%% *}")
    [[ "${lines[0]-}" == "${te}" ]] || { echo "${fn}: the first line is not the trace guard: ${lines[0]-}"; return 1; }
    [[ "${lines[1]-}" == '  [[ $- != *[xa]* ]] || { local -; set +xa; }  # '?* ]] ||
      { echo "${fn}: the second line does not clear x and a: ${lines[1]-}"; return 1; }
  done
  for entry in "${_PROJECT_ROOT}"/.lok8s/libs/kubehz/*; do
    [[ ! -f "${entry}" ]] || files+=("${entry##*/}")
  done
  guarded="$(cd "${_PROJECT_ROOT}/.lok8s/libs/kubehz" &&
    awk '/^[A-Za-z_:.-]+[(][)] [{]$/ { fn = $1; sub(/[(][)]$/, "", fn); getline l; if (l ~ /_ko_traps="/) print FILENAME " " fn }' "${files[@]}" | sort)"
  assert_equal "${guarded}" "$(printf '%s\n' "${KUBEHZ_TRACE_ENTRIES[@]}" | sort)"
}

# The functions outside the kubehz libs that hold a provider credential and
# the trace guard, as "<file under .lok8s> <function>". The probes of
# tests/unit/credentials_argv_test.bats and curl_user_config_test.bats run
# each guard; this list pins the two lines in each of them. The kubeone
# driver has more guarded functions; the list holds its Robot call only.
PROVIDER_TRACE_ENTRIES=(
  "utils/http.sh http::credential_ok"
  "providers/hetzner/main hetzner::_robot_curl"
  "providers/hetzner/main provider::credential_data"
  "libs/provision provision::load_provider_creds"
  "drivers/capi/generate capi::ensure_credentials"
  "drivers/kubeone/config kubeone::_name_robot_workers"
)

# Each listed function starts with the trace guard of utils/keysonly.sh,
# then the line that clears set -x and set -a for its own run. The list
# holds each function with the guard in the files of the list (not in the
# kubeone driver), so a new guard there needs a row here.
@test "each provider credential function starts with the two trace guard lines" {
  local te entry fn guarded
  local -a lines files=() uniq=()
  te="$(sed -n '/^keysonly::read_checked_file() {$/{n;p;q}' "${_PROJECT_ROOT}/.lok8s/utils/keysonly.sh")"
  [[ "${te}" == *'_ko_traps="'* ]] || { echo "no trace guard in keysonly::read_checked_file: ${te}"; return 1; }
  for entry in "${PROVIDER_TRACE_ENTRIES[@]}"; do
    fn="${entry#* }"
    mapfile -t lines < <(awk -v f="${fn}() {" '$0 == f { getline a; getline b; print a; print b; exit }' \
      "${_PROJECT_ROOT}/.lok8s/${entry%% *}")
    [[ "${lines[0]-}" == "${te}" ]] || { echo "${fn}: the first line is not the trace guard: ${lines[0]-}"; return 1; }
    [[ "${lines[1]-}" == '  [[ $- != *[xa]* ]] || { local -; set +xa; }  # '?* ]] ||
      { echo "${fn}: the second line does not clear x and a: ${lines[1]-}"; return 1; }
    [[ "${entry}" == "drivers/kubeone/config "* ]] || files+=("${entry%% *}")
  done
  mapfile -t uniq < <(printf '%s\n' "${files[@]}" | sort -u)
  guarded="$(cd "${_PROJECT_ROOT}/.lok8s" &&
    awk '/^[A-Za-z_:.-]+[(][)] [{]$/ { fn = $1; sub(/[(][)]$/, "", fn); getline l; if (l ~ /_ko_traps="/) print FILENAME " " fn }' "${uniq[@]}" | sort)"
  assert_equal "${guarded}" "$(printf '%s\n' "${PROVIDER_TRACE_ENTRIES[@]}" | grep -v '^drivers/kubeone/config ' | sort)"
}
