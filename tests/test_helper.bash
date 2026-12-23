#!/usr/bin/env bash
# test_helper.bash — shared setup for all bats tests
# Loads bats-support and bats-assert, sets PATH_BASE, sources verbose helpers.

_TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_PROJECT_ROOT="$(cd "${_TESTS_DIR}/.." && pwd)"

# Load bats assertion libraries via the shared loader (worktree-aware
# resolution lives there; e2e uses the same one so the suites can't drift).
source "${_TESTS_DIR}/lib/bats_libs.bash"
_load_bats_libs

# Project root used by all library scripts
export PATH_BASE="${_PROJECT_ROOT}"

# Unset ARGSH_SOURCE so the standalone guards at the bottom of each lib
# don't fire when tests `source` a lib file. The guard condition
# `[[ "$0" != "${BASH_SOURCE[0]}" && -z "${ARGSH_SOURCE:-}" ]]`
# succeeds (skips main::*) only when ARGSH_SOURCE is empty.
# Inside the argsh docker container, ARGSH_SOURCE=argsh by default —
# without unsetting it, every `source .lok8s/libs/*` would trigger
# main::* at parse time.
unset ARGSH_SOURCE

# Source verbose helpers (debug, error, warn) — these are used by all libs
source "${_PROJECT_ROOT}/.lok8s/utils/verbose.sh"

# Source utils/spec.sh — the shared spec.workers reader that kkp, kubeone and
# capi all `import`. Sourced here for the same reason verbose.sh is: a test that
# sources a driver stubs `import` first, so the driver's own `import ^utils/spec`
# is a no-op and the helpers would be undefined in every driver test. `import` is
# stubbed only for the length of this source and then removed, so a test that
# does NOT stub it still fails loudly on its own missing imports.
import() { :; }
source "${_PROJECT_ROOT}/.lok8s/utils/spec.sh"
unset -f import

# utils/domain.sh — domain::resolve / domain::driver / domain::spec_driver, the
# single domain-resolution and driver-identity point every lib now reads
# through. Same reasoning as above: a lib sourced under a stubbed `import`
# would otherwise find domain::spec_driver undefined.
source "${_PROJECT_ROOT}/.lok8s/utils/domain.sh"

# utils/submodules.sh: submodules::check, which bootstrap::apply and
# main::build call before they render. Same reasoning as above. A test
# project in a temp directory has no .git entry, so the check runs no git.
source "${_PROJECT_ROOT}/.lok8s/utils/submodules.sh"

# utils/stamp.sh: the build stamp, which build::artifacts writes after each
# render (stamp::begin, stamp::finish). Same reasoning as above. A test
# project in a temp directory has no .git entry, so the stamp reads no git.
import() { :; }
source "${_PROJECT_ROOT}/.lok8s/utils/stamp.sh"
unset -f import
# The binary sets LOK8S_BINARY_VERSION for the bash tree that it runs, and
# stamp::version prefers it to the VERSION file. A value from the shell
# that runs the suite would go into each stamp of a test.
unset LOK8S_BINARY_VERSION

# NOTE on the global sources above: they make it impossible for any test in
# this suite to fail on a lib's MISSING `import ^utils/spec` / `import
# ^utils/domain` — the definitions are already there. That is a real class of
# bug (nine libs called domain::spec_driver with no import of their own), and
# it is NOT guarded here. It is guarded by
# `tests/unit/import_convention_test.bats::every lib that calls a shared util's
# helpers imports it`, which reads the source instead of running it. That gate
# no longer needs updating when a global source is added: it DERIVES the
# namespaces it checks from `.lok8s/utils/*.sh`, so a new util is covered the
# day it lands. (It used to carry a hand-kept list here, which is the same
# class of defect the gate exists to catch.)

# ── shared sweep primitives ──────────────────────────────────────────────────
#
# Several gates sweep the shell tree for a forbidden spelling. Both halves of
# such a gate — WHICH files it reads, and WHETHER its pattern still matches the
# thing it forbids — are silent when broken: an absence assertion over an empty
# file list, or with a stale regex, passes. Both live here so the gates cannot
# derive them independently and drift (they did: three copies in two spellings,
# with differing exclusions).

# shell_sources — every bash/argsh source under .lok8s, one path per line.
#
# `init.d` is excluded by name: it is the scaffolding lok8s writes into a
# user's project, not framework code, and it is TypeScript. The extension
# exclusions drop data files that the header grep would otherwise have to read.
#
# Fails loudly on a near-empty result — a broken predicate must not read as
# "nothing to find".
shell_sources() {
  local -a files=()
  mapfile -t files < <(
    find "${_PROJECT_ROOT}/.lok8s" -type f \
      ! -path '*/init.d/*' \
      ! -name '*.yaml' ! -name '*.yml' ! -name '*.json' ! -name '*.ts' \
      -print0 \
      | xargs -0 grep -lE '^#!/usr/bin/env (argsh|bash)|^# shellcheck shell=bash' 2>/dev/null
  )
  # 67 today. The floor only has to be high enough that a predicate which
  # matches almost nothing cannot pass for a tree that has almost nothing.
  (( ${#files[@]} >= 50 )) || {
    echo "shell_sources found only ${#files[@]} bash/argsh file(s) under .lok8s" >&2
    echo "— the discovery predicate is broken, not the tree." >&2
    return 1
  }
  printf '%s\n' "${files[@]}"
}

# assert_pattern_matches <label> <ere> <sample> — the anti-vacuity half of an
# absence gate.
#
# A gate that asserts "this spelling appears nowhere" is green both when the
# spelling is gone and when the pattern stopped recognising it. Feeding the
# pattern a canary line that MUST match separates the two without needing a
# live specimen of the forbidden form to sit in the tree.
assert_pattern_matches() {
  local label="$1" ere="$2" sample="$3"
  printf '%s\n' "${sample}" | grep -qE "${ere}" && return 0
  echo "${label}: the pattern no longer matches its own canary, so the gate" >&2
  echo "below is measuring nothing. Fix the pattern, not the tree." >&2
  echo "  pattern: ${ere}" >&2
  echo "  canary:  ${sample}" >&2
  return 1
}

# assert_no_trace_leak <canary> <command> [args...] — run the command five
# times in a subshell with tracing on, and fail when <canary> (a Secret
# value of the input) is in its stdout, its stderr or its trace.
#
# Each run starts with the options of .lok8s/lo (set -euo pipefail, without
# the errtrace and functrace of a bats test body) and set -x. The runs:
#   x    the trace goes to stderr (bash -x);
#   fd   the trace goes to a file through BASH_XTRACEFD;
#   ret  functrace on and `trap 'set -x' RETURN`: each function inherits
#        the trap, and the return of a helper turns tracing on again;
#   dbg  functrace on and `trap 'set -x' DEBUG`: the trap turns tracing on
#        again before each command;
#   err  errtrace on and `trap 'set -x' ERR`.
# Each run must succeed, and each trace must show the call of the command:
# a run that did not trace, or that failed before it held the value, would
# pass the absence check without measuring anything. The caller proves
# that the value was in flight (a stub that records it). After the
# command, the ret, dbg and err runs must still have their option and
# their trap: the command sets them back.
#
# The subshell of a run is a job that the helper waits for (`( … ) &` and
# `wait`), not the left side of `||`: bash ignores errexit in all of a
# command on the left of `||`, and it does not run the ERR trap there, so
# such a run would not have the errexit of lo.
#
# A caller that sets the array trace_fail to a command that fails (the
# command itself, with an input that stops it) gets a sixth run, after the
# err run: errexit and errtrace on, an ERR trap that writes a line (its
# function and its options) and turns tracing on, and set -x. That run
# must fail, and the ERR trap must run once, in the frame that called the
# command (this helper), with errtrace on again: the command returns its
# failure to its caller (the trace guard of utils/keysonly.sh) and does not
# end the shell in the middle of a function that holds the value.
assert_no_trace_leak() {
  local canary="${1}"; shift
  local d mode rc want_opt want_trap
  d="$(mktemp -d "${BATS_TEST_TMPDIR}/trace.XXXXXX")"
  for mode in x fd ret dbg err; do
    rc=0
    (
      set +eET; trap - DEBUG RETURN ERR; set -euo pipefail
      case "${mode}" in
        fd) exec 9>"${d}/trace.fd"; BASH_XTRACEFD=9 ;;
        ret) set -T; trap 'set -x' RETURN ;;
        dbg) set -T; trap 'set -x' DEBUG ;;
        err) set -E; trap 'set -x' ERR ;;
      esac
      set -x
      "$@"
      { set +x; } 2>/dev/null
      printf '%s\n' "$-" "$(trap -p DEBUG RETURN ERR)" > "${d}/after.${mode}"
    ) <&0 >"${d}/stdout.${mode}" 2>"${d}/stderr.${mode}" &
    wait "$!" || rc=$?
    (( rc == 0 )) || { echo "${1} failed in the ${mode} run (rc ${rc}):" >&2; cat "${d}/stderr.${mode}" >&2; return 1; }
  done
  grep -qF -- "+ ${1}" "${d}/stderr.x" || { echo "no trace of ${1} on stderr" >&2; return 1; }
  grep -qF -- "+ ${1}" "${d}/trace.fd" || { echo "no trace of ${1} in BASH_XTRACEFD" >&2; return 1; }
  for mode in ret dbg err; do
    grep -qF -- "+ ${1}" "${d}/stderr.${mode}" || { echo "no trace of ${1} in the ${mode} run" >&2; return 1; }
    case "${mode}" in
      ret) want_opt=T want_trap="trap -- 'set -x' RETURN" ;;
      dbg) want_opt=T want_trap="trap -- 'set -x' DEBUG" ;;
      err) want_opt=E want_trap="trap -- 'set -x' ERR" ;;
    esac
    if [[ "$(head -n 1 "${d}/after.${mode}")" != *"${want_opt}"* ]] || ! grep -qxF -- "${want_trap}" "${d}/after.${mode}"; then
      echo "${1} did not set the option ${want_opt} and its trap back in the ${mode} run:" >&2
      cat "${d}/after.${mode}" >&2
      return 1
    fi
  done
  if [[ -n "${trace_fail[*]+set}" ]]; then
    rc=0
    (
      set +eET; trap - DEBUG RETURN ERR; set -euo pipefail; set -E
      # shellcheck disable=SC2064 # the path of the record goes in now
      trap "printf '%s %s\\n' \"\${FUNCNAME[0]-}\" \"\$-\" >> $(printf %q "${d}/errfail.trap"); set -x" ERR
      set -x
      "${trace_fail[@]}"
      { set +x; } 2>/dev/null
      echo "the command returned 0" >> "${d}/errfail.trap"
    ) <&0 >"${d}/stdout.errfail" 2>"${d}/stderr.errfail" &
    wait "$!" || rc=$?
    local fired
    fired="$(cat "${d}/errfail.trap" 2>/dev/null || true)"
    if (( rc == 0 )) || [[ "${fired}" != "assert_no_trace_leak "*E* || "${fired}" == *$'\n'* ]]; then
      echo "${trace_fail[0]} under errexit and errtrace (rc ${rc}): want a failure, and the ERR trap once in the caller, with errtrace; the trap wrote:" >&2
      printf '%s\n' "${fired:-(nothing)}" >&2
      cat "${d}/stderr.errfail" >&2
      return 1
    fi
  fi
  if grep -lF -- "${canary}" "${d}"/* >&2; then
    echo "the value of the input is in the files above" >&2
    return 1
  fi
}

# trace_run_counts <file> <ERE>: the number of lines of <file> that match
# <ERE> in each run of a trace probe, divided by spaces. The command of the
# probe writes a line "run" to <file> before its call and a line "end"
# after it. The last number counts the matching lines outside the marks:
# the sixth run (trace_fail) comes after the last "end". The ERE goes to
# awk in its environment (ENVIRON): awk -v would read each backslash of it
# as an escape. re="${2}" is a prefix assignment of the awk command, so it
# does not stay in the shell, and a variable re of the caller keeps its
# value.
trace_run_counts() {
  re="${2}" awk '
    $0 == "run" { n++; c[n] = 0; on = 1; next }
    $0 == "end" { on = 0; next }
    $0 ~ ENVIRON["re"] { if (on) c[n]++; else tail++ }
    END { for (i = 1; i <= n; i++) printf "%d ", c[i]; printf "%d\n", tail }
  ' "${1}"
}

# Fixture directory
export FIXTURES_DIR="${_TESTS_DIR}/fixtures"

# isolate_state_dirs: give the test its own state directories.
#
# The lo driver writes each rendered registry config to
# ${LO_REGISTRY_STATE_DIR}/<container>.yaml. The default directory is
# ${XDG_STATE_HOME:-$HOME/.local/state}/lok8s/registries. On a developer
# machine, the shared registry containers bind-mount their configs from that
# directory. A test that writes its stub config there replaces the live
# config, and the registry fails at its next restart ("no storage
# configuration provided").
#
# This function sets both variables to directories under BATS_TEST_TMPDIR.
# It also moves XDG_CACHE_HOME there, because lo keeps the kubehz token cache
# under it. It replaces the values that the calling shell exports, because
# those values point at the real directories.
#
# It also keeps kubectl away from every real cluster. KUBECONFIG goes to
# /dev/null, so a kubectl that a test did not stub never reads the developer's
# ~/.kube/config. KUBERNETES_SERVICE_HOST and KUBERNETES_SERVICE_PORT are
# unset: with an empty kubeconfig, kubectl uses the in-cluster config when
# both are set, and a CI runner pod would then reach its own cluster. With
# these values, an unstubbed kubectl fails or dials localhost:8080. That
# happened once: a script change put `timeout 30 kubectl` in front of a
# stubbed kubectl, and a test file without a timeout() stub ran the real
# kubectl from PATH (lok8s #317). A test that needs a kubeconfig sets its own
# path after setup. The parity harnesses use a missing file instead
# (hack/lib/parity.sh, parity::init): they also drive Go, and Go's
# fsutil.FileExists is true for /dev/null.
#
# The call below this function runs for every test that loads this helper.
# setup_tmpdir calls it again, because setup_tmpdir replaces BATS_TEST_TMPDIR.
# The guards are tests/unit/test_helper_isolation_test.bats (the call at load)
# and the test "lo.sh driver::provision writes the registry configs under
# BATS_TEST_TMPDIR" in tests/unit/kind_contract_test.bats.
#
# bats creates BATS_TEST_TMPDIR before setup() runs. A file that loads this
# helper in setup_file() or at file scope has no BATS_TEST_TMPDIR yet. Then
# the load fails, and no test runs against the real directories. The call below needs its
# `|| return 1`: bats sources this file inside `if ! source`, where errexit
# is off, so a failed command alone does not stop the load.
isolate_state_dirs() {
  if [[ -z "${BATS_TEST_TMPDIR:-}" ]]; then
    echo "isolate_state_dirs: BATS_TEST_TMPDIR is not set; load test_helper in setup()" >&2
    return 1
  fi
  export XDG_STATE_HOME="${BATS_TEST_TMPDIR}/xdg-state"
  export XDG_CACHE_HOME="${BATS_TEST_TMPDIR}/xdg-cache"
  export LO_REGISTRY_STATE_DIR="${BATS_TEST_TMPDIR}/registry-state"
  export KUBECONFIG=/dev/null
  unset KUBERNETES_SERVICE_HOST KUBERNETES_SERVICE_PORT
}
isolate_state_dirs || return 1

# Create a temporary directory per test for scratch files.
# Also exports PATH_BASE / PATH_LOK8S / PATH_SCRIPTS pointed at the
# tmpdir so that library code reading those vars resolves under the
# per-test sandbox, and moves the state directories into it
# (isolate_state_dirs).
setup_tmpdir() {
  BATS_TEST_TMPDIR="$(mktemp -d)"
  export BATS_TEST_TMPDIR
  isolate_state_dirs
  export PATH_BASE="${BATS_TEST_TMPDIR}"
  export PATH_LOK8S="${BATS_TEST_TMPDIR}/.lok8s"
  export PATH_SCRIPTS="${PATH_LOK8S}"
  export PATH_CLUSTERS="${BATS_TEST_TMPDIR}/clusters"
}

teardown_tmpdir() {
  [[ -d "${BATS_TEST_TMPDIR:-}" ]] && rm -rf "${BATS_TEST_TMPDIR}"
}

# The HOME that bats started with, recorded at the first load: a setup that
# moves HOME later does not change it.
: "${_LOK8S_REAL_HOME=${HOME:-}}"
export _LOK8S_REAL_HOME

# isolate_secrets_home: for a test that reaches the secrets library, a key
# lookup or the real sops.
#
# The secrets library defaults LOK8S_SSH_KEY to ${HOME}/.ssh/id_ed25519, a
# private key, and sops reads ${XDG_CONFIG_HOME:-$HOME/.config}/sops/age/keys.txt
# and the SSH keys under ~/.ssh. So a test that runs with the HOME of the
# developer can read a real key. A bats test cannot pass --ssh-key either:
# the test files stub :args, so the key goes in LOK8S_SSH_KEY.
#
# This function moves HOME and XDG_CONFIG_HOME under BATS_TEST_TMPDIR. It
# unsets every LOK8S_* variable (LOK8S_SSH_KEY and each other one that can
# name a path), the sops identity variables, PATH_SECRETS, and GNUPGHOME and
# GIT_CONFIG_GLOBAL (a gpg or git config outside HOME). Then it checks the
# result (assert_no_real_home). Call it after setup_tmpdir, which
# replaces BATS_TEST_TMPDIR, and end the teardown with teardown_secrets_home.
# The guard tests/unit/test_helper_isolation_test.bats checks that every test
# file that sources the secrets library or runs the real sops calls it.
isolate_secrets_home() {
  if [[ -z "${BATS_TEST_TMPDIR:-}" ]]; then
    echo "isolate_secrets_home: BATS_TEST_TMPDIR is not set; call it in setup()" >&2
    return 1
  fi
  export HOME="${BATS_TEST_TMPDIR}/home"
  export XDG_CONFIG_HOME="${HOME}/.config"
  mkdir -p "${HOME}" || return 1
  local v
  for v in $(compgen -v LOK8S_); do
    unset "${v}"
  done
  unset SOPS_AGE_KEY SOPS_AGE_KEY_FILE SOPS_AGE_KEY_CMD SOPS_AGE_SSH_PRIVATE_KEY_FILE PATH_SECRETS GNUPGHOME GIT_CONFIG_GLOBAL
  assert_no_real_home
}

# assert_no_real_home: fails when HOME is the HOME that bats started with
# (_LOK8S_REAL_HOME), or when a variable that names a key, an identity or a
# store names a path under it. A path under BATS_TEST_TMPDIR or under the
# checkout (_PROJECT_ROOT: test data) is no leak, also when these are under
# that HOME, as the checkout of a CI runner is. Without a HOME (empty or /)
# there is nothing to guard. It prints the name of the variable, not its
# value. Go twin: realHomeLeak in internal/secrets/testutil_test.go.
assert_no_real_home() {
  local real="${_LOK8S_REAL_HOME:-}" tmp="${BATS_TEST_TMPDIR:-/nonexistent}" repo="${_PROJECT_ROOT:-/nonexistent}" v val
  [[ -n "${real}" && "${real}" != / ]] || return 0
  for v in HOME XDG_CONFIG_HOME SOPS_AGE_KEY_FILE SOPS_AGE_SSH_PRIVATE_KEY_FILE PATH_SECRETS PATH_BASE PATH_CLUSTERS GNUPGHOME GIT_CONFIG_GLOBAL $(compgen -v LOK8S_); do
    val="${!v:-}"
    [[ -n "${val}" ]] || continue
    case "${val}" in
      "${tmp}" | "${tmp}"/* | "${repo}" | "${repo}"/*) continue ;;
      "${real}" | "${real}"/*)
        echo "assert_no_real_home: ${v} names a path under the HOME that bats started with; call isolate_secrets_home after setup_tmpdir" >&2
        return 1
        ;;
    esac
  done
}

# teardown_secrets_home: the teardown of a test that called
# isolate_secrets_home. It checks again, because a test body can set a
# variable, then removes the temp dir in either case.
teardown_secrets_home() {
  local rc=0
  assert_no_real_home || rc=1
  teardown_tmpdir || rc=1
  return "${rc}"
}

# Vendor the framework utils that drivers/lo/main sources unconditionally
# (ip, oidc, yqbound, dnssearch, kapply) into the per-test PATH_LOK8S tree, so
# a sandbox can source the real lo driver. Single source of truth: when the driver gains
# a new framework-util dependency, add it here — not to every sandbox's setup().
# Requires setup_tmpdir (BATS_TEST_TMPDIR) + _PROJECT_ROOT.
vendor_lo_utils() {
  mkdir -p "${BATS_TEST_TMPDIR}/.lok8s/utils"
  local util
  for util in ip oidc yqbound dnssearch kapply; do
    cp "${_PROJECT_ROOT}/.lok8s/utils/${util}.sh" "${BATS_TEST_TMPDIR}/.lok8s/utils/${util}.sh"
  done
}

# no_mint_plugin <plugin home> <caps>: a Secret plugin in <plugin home> for
# the no-mint check (build::_no_mint_capable). On each run it appends the
# name of its working directory to ${BATS_TEST_TMPDIR}/plugin-runs: the
# probe runs in a new lok8s-no-mint-* directory. It prints <caps> for
# --capabilities and nothing for other arguments. Requires setup_tmpdir.
no_mint_plugin() {
  local plugin="${1}/secrets.lok8s.dev/v1/secret/Secret"
  mkdir -p "${plugin%/*}" || return 1
  # The format is the text of the fake plugin: its ${PWD##*/} and ${1:-}
  # must expand when the plugin runs, not here.
  # shellcheck disable=SC2016
  printf '#!%s\nprintf "%%s\\n" "${PWD##*/}" >> %q\n[[ "${1:-}" != --capabilities ]] || printf %%s %q\n' \
    "${BASH}" "${BATS_TEST_TMPDIR}/plugin-runs" "${2}" > "${plugin}" || return 1
  chmod +x "${plugin}"
}

# no_mint_probes: the number of no-mint probes that the no_mint_plugin saw.
no_mint_probes() {
  [[ -f "${BATS_TEST_TMPDIR}/plugin-runs" ]] || { echo 0; return 0; }
  grep -c '^lok8s-no-mint-' "${BATS_TEST_TMPDIR}/plugin-runs" || true
}

# Mock a command by creating a bash function that overrides it.
# Usage: mock_command <name> [exit_code] [stdout_output]
mock_command() {
  local name="$1" exit_code="${2:-0}" stdout="${3:-}"
  eval "${name}() { echo '${stdout}'; return ${exit_code}; }"
  # shellcheck disable=SC2163  # the expansion IS the point: the eval above
  # defined a function named after ${name}, and that is the function to
  # export. Exporting the literal string "name" is what the check
  # suggests instead, and it is not what this line means.
  export -f "${name}"
}

# Mock yq to return a specific value for any call.
# Usage: mock_yq_value <value>
mock_yq_value() {
  local value="$1"
  yq() { echo "${value}"; }
  export -f yq
}

# stub_tools <tool>... — a failing stub of each <tool> FIRST on PATH. A stub
# logs its argv to ${BATS_TEST_TMPDIR}/tools.log and exits 97, so a call that
# the function stubs of a test miss never reaches the host's docker or a live
# cluster. A function of the same name still answers first: the net is for
# the calls that no function stub answers. Call it after setup_tmpdir, and
# call assert_no_tool_ran in teardown, before teardown_tmpdir.
stub_tools() {
  (( $# )) || { echo "stub_tools: name at least one tool" >&2; return 1; }
  [[ -d "${BATS_TEST_TMPDIR:-}" ]] || { echo "stub_tools: BATS_TEST_TMPDIR is not a directory (call stub_tools in setup or in a test, not in setup_file)" >&2; return 1; }
  local tool
  mkdir -p "${BATS_TEST_TMPDIR}/stub-bin"
  for tool in "$@"; do
    [[ "${tool}" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]] || { echo "stub_tools: '${tool}' is not a tool name" >&2; return 1; }
    printf '#!%s\necho "%s $*" >> %q\nexit 97\n' \
      "${BASH}" "${tool}" "${BATS_TEST_TMPDIR}/tools.log" > "${BATS_TEST_TMPDIR}/stub-bin/${tool}"
    chmod +x "${BATS_TEST_TMPDIR}/stub-bin/${tool}"
  done
  export PATH="${BATS_TEST_TMPDIR}/stub-bin:${PATH}"
}

# assert_no_tool_ran — fail when a stub of stub_tools ran, and print its
# calls. It also fails when the net is not there: stub_tools did not run in
# this test, or a stub is no longer the first <tool> on PATH (a test that
# reset PATH). A check without the net would pass for any call.
assert_no_tool_ran() {
  [[ -d "${BATS_TEST_TMPDIR:-}/stub-bin" ]] || {
    echo "assert_no_tool_ran: no stub_tools net in this test (call stub_tools in setup)" >&2
    return 1
  }
  local stub
  for stub in "${BATS_TEST_TMPDIR}/stub-bin"/*; do
    [[ "$(type -P "${stub##*/}")" == "${stub}" ]] || {
      echo "assert_no_tool_ran: ${stub##*/} on PATH is '$(type -P "${stub##*/}")', not the stub of stub_tools" >&2
      return 1
    }
  done
  [ ! -s "${BATS_TEST_TMPDIR}/tools.log" ] || {
    echo "a tool on PATH ran (only the function stubs may answer):" >&2
    cat "${BATS_TEST_TMPDIR}/tools.log" >&2
    return 1
  }
}

# kubectl_path_stub — an executable kubectl FIRST on PATH, in place of a
# kubectl function (it removes one): each kubectl call then starts a child
# process with the environment that lo gave it, so a test sees what kubectl
# gets (a `KUBERC=off kubectl …` prefix, for example), not what a function
# sees. Each call appends one line to ${KUBECTL_PATH_LOG}: KUBERC=<the
# KUBERC of the child, or <unset>>, a tab, then its argv. The child then
# runs kubectl_path_answer with its argv when the test exported that
# function (the output and the exit code of the call); else it reads its
# stdin for a `-f -` and exits 0. Call it after setup_tmpdir.
kubectl_path_stub() {
  [[ -d "${BATS_TEST_TMPDIR:-}" ]] || { echo "kubectl_path_stub: BATS_TEST_TMPDIR is not a directory" >&2; return 1; }
  local bin="${BATS_TEST_TMPDIR}/kubectl-bin"
  mkdir -p "${bin}"
  export KUBECTL_PATH_LOG="${BATS_TEST_TMPDIR}/kubectl-path.log"
  : > "${KUBECTL_PATH_LOG}"
  {
    printf '#!%s\n' "${BASH}"
    cat <<'SH'
printf 'KUBERC=%s\t%s\n' "${KUBERC-<unset>}" "$*" >> "${KUBECTL_PATH_LOG}"
if declare -F kubectl_path_answer >/dev/null; then
  kubectl_path_answer "$@"
  exit
fi
[[ " $* " != *" -f - "* ]] || cat >/dev/null
SH
  } > "${bin}/kubectl"
  chmod +x "${bin}/kubectl"
  unset -f kubectl
  export PATH="${bin}:${PATH}"
}

# kubectl_path_file_calls — the lines of ${KUBECTL_PATH_LOG}
# (kubectl_path_stub) whose kubectl call reads a manifest or a patch from a
# file or stdin: an argument -f, --filename, --patch-file, -k or
# --kustomize (also in the --flag=value form).
kubectl_path_file_calls() {
  grep -E $'\t(.* )?(-f|--filename|--patch-file|-k|--kustomize)( |=|$)' "${KUBECTL_PATH_LOG}" || true
}

# _workers_case <spec> <out> <case>: a copy of the cluster spec <spec> at
# <out> whose spec.workers (a block mapping after a line "  workers:")
# gets one edit, written as YAML text (yq would merge 1 and "1", and would
# put an anchor after its alias):
#   add:<lines>  the lines right after "  workers:" (awk -v: \n is a line
#                end of the file, \\n a backslash and an n in it);
#   set:<value>  spec.workers: <value>, the old pools under spec.unused;
#   alias:       spec.workers: *w, with w: &w {aliased: ...} at the top and
#                the old pools under spec.unused.
_workers_case() {
  local spec="${1}" out="${2}" case="${3}"
  case "${case}" in
    add:*) awk -v add="${case#add:}" '{print} /^  workers:$/ {print add}' "${spec}" > "${out}" ;;
    set:*) sed "s/^  workers:$/  workers: ${case#set:}\\n  unused:/" "${spec}" > "${out}" ;;
    alias:) { printf 'w: &w {aliased: {type: cax11, flavor: cpx31}}\n'; sed 's/^  workers:$/  workers: *w\n  unused:/' "${spec}"; } > "${out}" ;;
    *) echo "_workers_case: ${case}" >&2; return 1 ;;
  esac
}

# no_temp_files <command…>: run <command…> with a file size limit of 0
# (and SIGXFSZ ignored): a here-string too large for a pipe then cannot get
# its temp file, and bash skips the command that reads it. A read-only
# TMPDIR does not do this: bash then takes /tmp. Run it under `run` (a
# subshell), so the limit stays there.
no_temp_files() {
  ulimit -f 0
  trap "" XFSZ
  "$@"
}

# yq_stub <dir> <needle> <mode> [<tool>]: a yq (or <tool>, such as jq) in
# <dir>, for the front of PATH. A call whose arguments (joined by spaces)
# hold the text <needle> gets <mode>; each other call runs the real tool:
#   fail   exit 1 with an error line;
#   empty  exit 0 with no output;
#   first  exit 0 with the first line of the real output only;
#   twice  exit 0 with the first line of the real output, two times;
#   cut    exit 0 with the real output less its last byte (its line end);
#   word   exit 0 with the line "1 x" (not a number, and not an
#          arithmetic expression);
#   octal  exit 0 with the line "08" (bash arithmetic reads it as a bad
#          octal number);
#   okfail the whole real output, then exit 1 (a read that fails after a
#          complete result);
#   byte   exit 0 with the first byte of the real output only (a count of
#          10 cut to 1, with no line end).
yq_stub() {
  local dir="${1}" tool="${4:-yq}" real
  real="$(command -v "${tool}")" || { echo "yq_stub: no ${tool} on PATH" >&2; return 1; }
  mkdir -p "${dir}"
  {
    printf '#!/usr/bin/env bash\n'
    printf 'real=%q needle=%q mode=%q\n' "${real}" "${2}" "${3}"
    cat <<'STUB'
if [[ "$*" == *"${needle}"* ]]; then
  case "${mode}" in
    fail) echo "Error: boom" >&2; exit 1 ;;
    empty) exit 0 ;;
    first) out="$("${real}" "$@")" || exit; printf '%s\n' "${out%%$'\n'*}"; exit 0 ;;
    twice) out="$("${real}" "$@")" || exit; printf '%s\n%s\n' "${out%%$'\n'*}" "${out%%$'\n'*}"; exit 0 ;;
    cut) out="$("${real}" "$@" && printf .)" || exit; out="${out%.}"; printf %s "${out%?}"; exit 0 ;;
    word) echo "1 x"; exit 0 ;;
    octal) echo 08; exit 0 ;;
    okfail) "${real}" "$@"; exit 1 ;;
    byte) out="$("${real}" "$@")" || exit; printf '%s' "${out:0:1}"; exit 0 ;;
  esac
fi
exec "${real}" "$@"
STUB
  } > "${dir}/${tool}"
  chmod +x "${dir}/${tool}"
}

# _path_without_yq <dir> — make <dir> a PATH that has the tools of the
# bounded yq reads (yqbound.sh, spec.sh, dnssearch.sh) and no yq: a link
# to each of them, found on PATH. Prints <dir>. For the cases of a missing
# yq, or of a yq that cannot run.
_path_without_yq() {
  local tool path
  mkdir -p "${1}"
  for tool in mktemp mkfifo rm cat grep head sleep; do
    path="$(type -P "${tool}")" || { echo "_path_without_yq: no ${tool} on PATH" >&2; return 1; }
    ln -sf "${path}" "${1}/${tool}"
  done
  echo "${1}"
}

# _yq_fault <text> [status]: defines yq, which runs the real yq, except for
# a call with an argument equal to <text>: that call prints an error line of
# yq on stderr and returns <status> (default 1), as a fault of yq itself does
# (for example a yq older than a flag). A test runs `unset -f yq` after the
# call that it checks.
_yq_fault() {
  export YQ_FAULT_TEXT="${1}" YQ_FAULT_RC="${2:-1}"
  yq() {
    local _a
    for _a in "$@"; do
      if [[ "${_a}" == "${YQ_FAULT_TEXT}" ]]; then
        echo "Error: a fault of yq" >&2
        return "${YQ_FAULT_RC}"
      fi
    done
    command yq "$@"
  }
}

# _yq_cut <text> <mode> [n]: defines yq, which runs the real yq, except for
# a call with an argument that holds <text> (a text that starts with ^ is
# an extended regular expression that the argument must match). Such a call
# writes a line to ${YQ_CUT_LOG}, then: mode fail returns 1 with no output;
# mode cut prints the output of the real yq without its last line and
# returns 0; mode chop prints that output without its last character
# (before the line end) and returns 0; mode head prints the first n lines
# of that output and returns 0. A test runs `unset -f yq` after the call
# that it checks. Requires setup_tmpdir.
_yq_cut() {
  export YQ_CUT_TEXT="${1}" YQ_CUT_MODE="${2}" YQ_CUT_N="${3:-1}" YQ_CUT_LOG="${BATS_TEST_TMPDIR}/yq-cut.log"
  : > "${YQ_CUT_LOG}"
  yq() {
    local _a _hit=0 _out
    for _a in "$@"; do
      if [[ "${YQ_CUT_TEXT}" == '^'* ]]; then
        [[ ! "${_a}" =~ ${YQ_CUT_TEXT} ]] || _hit=1
      else
        [[ "${_a}" != *"${YQ_CUT_TEXT}"* ]] || _hit=1
      fi
    done
    if (( ! _hit )); then
      command yq "$@"
      return
    fi
    echo x >> "${YQ_CUT_LOG}"
    case "${YQ_CUT_MODE}" in
      fail) return 1 ;;
      cut)
        _out="$(command yq "$@")" || return
        printf '%s\n' "${_out}" | awk 'NR > 1 { print prev } { prev = $0 }'
        ;;
      chop)
        _out="$(command yq "$@")" || return
        printf '%s\n' "${_out%?}"
        ;;
      head)
        _out="$(command yq "$@")" || return
        printf '%s\n' "${_out}" | awk -v n="${YQ_CUT_N}" 'NR <= n'
        ;;
    esac
    return 0
  }
}

# KIND_READ_TEXT: a text that only the program of the kind read of
# domain::spec_driver holds (it reads the kind key through to_entries). The
# kind stubs below, and the rows that cut the kind read with _yq_cut, find
# that read by it.
export KIND_READ_TEXT='to_entries[] | select(.key | '

# _kind_read_stub <fail|cut> [parse-fails|parse-rc-<n>]: defines yq, which runs the real
# yq, except for two calls of domain::spec_driver:
#   - a call with an argument that holds the program of the kind read
#     (KIND_READ_TEXT). It writes the line "kind" to ${KIND_STUB_LOG}, then:
#     mode fail returns 1 with no output; mode cut prints the output of the
#     real yq without its last line and returns 0.
#   - the parse check (yq ea true <file>). It writes the line "parse" to
#     ${KIND_STUB_LOG}. With parse-fails it returns 1 with no output (yq's
#     answer for a file that it cannot read or parse); with parse-rc-<n> it
#     returns <n> with no output (127: no yq, 137: killed); else it runs the
#     real yq.
# A test runs `unset -f yq` after the call that it checks, and reads the
# calls with _kind_stub_calls. Requires setup_tmpdir.
_kind_read_stub() {
  export KIND_STUB_MODE="${1}" KIND_STUB_PARSE="${2-}" KIND_STUB_LOG="${BATS_TEST_TMPDIR}/kind-stub.log"
  : > "${KIND_STUB_LOG}"
  yq() {
    local _a _hit=0 _out
    if [[ "${1-}" == ea && "${2-}" == true ]]; then
      echo parse >> "${KIND_STUB_LOG}"
      case "${KIND_STUB_PARSE}" in
        parse-fails) return 1 ;;
        parse-rc-*) return "${KIND_STUB_PARSE#parse-rc-}" ;;
      esac
      command yq "$@"
      return
    fi
    for _a in "$@"; do
      [[ "${_a}" != *"${KIND_READ_TEXT}"* ]] || _hit=1
    done
    if (( ! _hit )); then
      command yq "$@"
      return
    fi
    echo kind >> "${KIND_STUB_LOG}"
    [[ "${KIND_STUB_MODE}" != fail ]] || return 1
    _out="$(command yq "$@")" || return
    printf '%s\n' "${_out}" | awk 'NR > 1 { print prev } { prev = $0 }'
  }
}

# _kind_stub_calls: the calls that _kind_read_stub answered, in their order,
# joined by spaces ("kind parse", for example).
_kind_stub_calls() {
  local -a calls=()
  mapfile -t calls < "${KIND_STUB_LOG}"
  echo "${calls[*]}"
}

# _kind_read_reply <kind> <yq args...>: the answer of a yq stub (a function
# that stands in for yq) to the two calls of domain::spec_driver. The first
# line of such a stub is `_kind_read_reply <kind> "$@" && return`.
#   - the kind read (an argument holds KIND_READ_TEXT and the end line of
#     the read): prints the lines of the read of a spec whose one kind key
#     has the value <kind>, a bare name (no kind key for an empty <kind>),
#     then the end line, and returns 0, as yq does for such a spec;
#   - the parse check (yq ea true <file>): returns 0 with no output, as yq
#     does for a file that parses;
#   - any other call: returns 1 with no output.
# The stub needs no spec file: a stub stands in for yq.
_kind_read_reply() {
  local kind="${1}" a end=""
  shift
  if [[ "${1-}" == ea && "${2-}" == true ]]; then
    return 0
  fi
  for a in "$@"; do
    if [[ "${a}" == *"${KIND_READ_TEXT}"* && "${a}" =~ (lo-end-of-read-[0-9a-f]{32}) ]]; then
      end="${BASH_REMATCH[1]}"
    fi
  done
  [[ -n "${end}" ]] || return 1
  # The merge keys, the alias keys that name kind and the kind keys of the
  # top mapping, then the node kind, the tag and the text line of the value.
  if [[ -z "${kind}" ]]; then
    printf '0\n0\n0\n'
  else
    printf '0\n0\n1\nscalar\n!!str\n=%s\n' "${kind}"
  fi
  printf '%s\n' "${end}"
}
export -f _kind_read_reply

# _kind_read_stub_reply <lines>: defines yq, which runs the real yq, except
# for the kind read of domain::spec_driver (an argument holds
# KIND_READ_TEXT and the end line of the read). That call prints <lines>,
# then the end line, and returns 0: the output of a read that yq does not
# print, for the rows of the shape check. A test runs `unset -f yq` after
# the call that it checks.
_kind_read_stub_reply() {
  export KIND_STUB_REPLY="${1}"
  yq() {
    local _a _end=""
    for _a in "$@"; do
      if [[ "${_a}" == *"${KIND_READ_TEXT}"* && "${_a}" =~ (lo-end-of-read-[0-9a-f]{32}) ]]; then
        _end="${BASH_REMATCH[1]}"
      fi
    done
    if [[ -z "${_end}" ]]; then
      command yq "$@"
      return
    fi
    printf '%s\n%s\n' "${KIND_STUB_REPLY}" "${_end}"
  }
}

# _ppid <pid> / _children <pid> — from /proc where it exists (the CI bats
# container has no ps), else from ps (macOS).
_ppid() {
  if [[ -r "/proc/${1}/stat" ]]; then
    local stat ppid
    stat="$(< "/proc/${1}/stat")" || return 1
    stat="${stat##*) }"
    # The state field comes first.
    read -r _ ppid _ <<< "${stat}"
    echo "${ppid}"
  else
    ps -o ppid= -p "${1}" | tr -d ' '
  fi
}
_children() {
  if [[ -d /proc/self ]]; then
    local dir
    for dir in /proc/[0-9]*; do
      [[ "$(_ppid "${dir#/proc/}" 2>/dev/null)" != "${1}" ]] || echo "${dir#/proc/}"
    done
  else
    ps -A -o pid=,ppid= | awk -v p="${1}" '$2 == p { print $1 }'
  fi
}

# _stat_field <pid> <n> — field <n> of /proc/<pid>/stat after the command
# name (1: the state, 2: the parent, 3: the process group) where /proc
# exists, else from ps (macOS) for 2 and 3. Empty when the process is gone.
# The file is one record: the fields start after its last ") ", so a
# command name with a space, a ")" or a newline does not move them. A
# stand-in script does not load this file: write the function into it with
# declare -f.
_stat_field() {
  if [[ -d /proc/self ]]; then
    local stat
    local -a fields
    { stat="$(< "/proc/${1}/stat")"; } 2>/dev/null || return 1
    stat="${stat##*) }"
    read -r -a fields <<< "${stat}"
    echo "${fields[$(( ${2} - 1 ))]}"
  else
    case "${2}" in 2) ps -o ppid= -p "${1}" ;; 3) ps -o pgid= -p "${1}" ;; esac 2>/dev/null | tr -d ' '
  fi
}

# _pgrep_f <ERE> — the pids whose command line (its arguments joined by
# spaces) matches <ERE>, as pgrep's full-command mode gives them, leaving
# out the shell that scans. From /proc where it exists (the CI bats
# container has no pgrep), else from pgrep (macOS). No match is status 0
# on both; any other status is an error.
_pgrep_f() {
  if [[ -d /proc/self ]]; then
    # mapfile -d needs bash 4.4. An older bash would find no process.
    if (( BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1] < 404 )); then
      echo "_pgrep_f: bash ${BASH_VERSION} has no mapfile -d (4.4 or later)" >&2
      return 2
    fi
    local dir cmd IFS=' '
    local -a args
    for dir in /proc/[0-9]*; do
      [[ "${dir#/proc/}" != "${BASHPID}" ]] || continue
      # A builtin read, no fork per process. The braces also catch the
      # error of a process that ended during the scan.
      { mapfile -t -d '' args < "${dir}/cmdline"; } 2>/dev/null || continue
      cmd="${args[*]}"
      if [[ -n "${cmd}" && "${cmd}" =~ ${1} ]]; then echo "${dir#/proc/}"; fi
    done
  else
    pgrep -f "${1}" || (( $? == 1 ))
  fi
}

# ── KubeOne host keys ────────────────────────────────────
# The fixture keys (internal/driver/kubeone/testdata/host-key-fixtures.env,
# shared with the Go tests): EC1..EC3 with their *_FP, ED25519, P384, and
# BAD (EC1 with a point off the curve).
load_host_key_fixtures() {
  # shellcheck source=/dev/null
  source "${_PROJECT_ROOT}/internal/driver/kubeone/testdata/host-key-fixtures.env"
}

# stub_ssh_keygen — the argsh container has no ssh-keygen. This function
# answers `ssh-keygen -l -E sha256 -f -` as ssh-keygen does for an ECDSA
# P-256 line on stdin: "256 SHA256:<fp> no comment (ECDSA)", where <fp> is
# the base64 (no padding) of the SHA256 of the key blob. It refuses the BAD
# fixture (the real ssh-keygen refuses a point off the curve; the Go tests
# check that with x/crypto), and any line it cannot decode. Each call is
# logged in SSH_KEYGEN_LOG when that is set.
stub_ssh_keygen() {
  ssh-keygen() {
    [[ -z "${SSH_KEYGEN_LOG:-}" ]] || printf '%s\n' "$*" >> "${SSH_KEYGEN_LOG}"
    [[ "$*" == "-l -E sha256 -f -" ]] || return 2
    local type key rest hex esc="" i
    read -r type key rest || true
    [[ "${type}" == ecdsa-sha2-nistp256 && -n "${key}" && -z "${rest}" ]] || return 255
    [[ "${key}" != "${BAD:-}" ]] || return 255
    hex="$(printf '%s' "${key}" | base64 -d 2>/dev/null | sha256sum | cut -d' ' -f1)" || return 255
    [[ "${hex}" =~ ^[0-9a-f]{64}$ ]] || return 255
    for (( i = 0; i < 64; i += 2 )); do esc+="\\x${hex:i:2}"; done
    # shellcheck disable=SC2059 # the format is the \x escapes of the hash
    printf '256 SHA256:%s no comment (ECDSA)\n' "$(printf "${esc}" | base64 | tr -d '=\n')"
  }
}

# write_host_keys <file> <name>=<fixture>... — a pin file with the fixture
# key <fixture> (EC1, EC2, …) as the pin of <name>, written by the bash
# writer (kubeone::_host_keys_text, so drivers/kubeone/config is sourced).
write_host_keys() {
  local file="${1}" pins='{}' arg fixture
  shift
  for arg in "$@"; do
    fixture="${arg#*=}"
    pins="$(jq -c --arg n "${arg%%=*}" --arg v "ecdsa-sha2-nistp256 ${!fixture}" '.[$n] = $v' <<<"${pins}")"
  done
  mkdir -p "$(dirname "${file}")"
  kubeone::_host_keys_text "${pins}" > "${file}"
}
