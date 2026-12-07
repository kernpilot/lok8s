#!/usr/bin/env bash
# hack/lib/parity.sh: the machinery shared by the parity harnesses.
#
# Every hack/parity-*.sh sources this file and keeps only its own fixtures
# and cases. The library owns the environment hygiene (parity::init), the
# differential runner (check, parity::run_pair, parity::compare), the
# exit-code contract check (expect_rc), the state and tree comparisons, the
# synthetic-project and stub builders, and the final report (report).
#
# The contract every harness relies on:
#   - The Go binary is ${LO_BIN}; the bash twin is the same binary in a
#     project whose lok8s.yaml says `spec.implementation.default: bash`
#     (parity::implementation writes it before every run; no environment
#     variable selects the implementation). Both run from a synthetic
#     project under ${WORK}, never from the developer's checkout.
#   - A case is green when exit code, stdout and stderr match. An allow
#     regex ("-" = none) drops matching lines from both streams before the
#     diff; that is how a documented divergence is tolerated per case.
#   - Results print as "ok: <label>" or "FAIL: <label> — <what>". The ok
#     lines are what hack/parity.sh counts per harness.
#
# Sourced, never executed. Usage in a harness:
#   source "$(dirname "${BASH_SOURCE[0]}")/lib/parity.sh"
#   parity::init "${1:-}"
set -euo pipefail

PARITY_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ── init / cleanup ───────────────────────────────────────────────────────────

# parity::init [path-to-go-lo]: resolve ROOT and LO_BIN (default: bin/lo),
# create WORK (removed on exit; PARITY_KEEP=1 leaves it behind for a
# post-mortem), unset the inherited project variables, pin the C locale.
#
# The harness must run against its synthetic project ONLY. Dev shells export
# PATH_BASE and friends pointing at a real lok8s project (direnv); inherited,
# they silently redirect BOTH implementations, and every WRITE a harness
# makes, into that live repo instead of ${WORK}. Harnesses unset their own
# extra variables right after init.
#
# The C locale: bash glob expansion sorts by LC_COLLATE, and the Go port
# lists stores and dirs in byte order (= C collation). Under e.g. en_US.UTF-8
# the two orderings differ for mixed-case names, a cosmetic listing-order
# divergence a differential harness must not trip over.
parity::init() {
  ROOT="$(cd "${PARITY_LIB_DIR}/../.." && pwd)"
  LO_BIN="${1:-${ROOT}/bin/lo}"
  [[ -x "${LO_BIN}" ]] || { echo "error: ${LO_BIN} not built (make build)" >&2; exit 2; }

  WORK="$(mktemp -d)"
  PROJ="${WORK}/proj"
  if [[ -n "${PARITY_KEEP:-}" ]]; then
    echo "work dir: ${WORK}"
  else
    trap parity::cleanup EXIT
  fi

  unset PATH_BASE PATH_BIN PATH_LOK8S PATH_CLUSTERS PATH_SECRETS \
    DOMAIN_NAME LOK8S_CLUSTER_NAME LOK8S_SSH_KEY SOPS_AGE_KEY SOPS_AGE_KEY_FILE DEBUG
  # PARITY_PARSE_RC is set for one case at a time (check_parse). A value
  # from the caller's shell must not apply to every case.
  unset PARITY_PARSE_RC
  # LOK8S_BINARY_VERSION: the binary sets it for each bash tree that it
  # runs, but parity::stamp sources utils/stamp.sh directly. A value from
  # the caller's shell would go into those stamps.
  unset LOK8S_BINARY_VERSION
  # GITHUB_ACTIONS: on a workflow runner `lo lint` renders its findings as
  # workflow commands when stdout is not a terminal (documented). The
  # harness proves the plain contract, so it runs without the variable.
  unset GITHUB_ACTIONS
  # KUBECONFIG names a file that does not exist, and the in-cluster
  # variables are unset. A kubectl that a harness or a stub starts without a
  # kubeconfig of its own then dials localhost:8080, not a cluster. With
  # KUBECONFIG unset, kubectl reads ~/.kube/config (a live cluster on a
  # developer machine) or the in-cluster config of a runner pod. Both lo
  # entrypoints set KUBECONFIG to the project's path before they read it
  # (.lok8s/lo; Go: applyMainEnv, cmd_build, cmd_kubeconfig). If a reader
  # sees this value anyway, a missing file keeps bash (-f) and Go
  # (fsutil.FileExists) on the same branch. /dev/null does not: FileExists
  # is true for a device, -f is false. The bats helper uses /dev/null
  # because it drives bash only (tests/test_helper.bash,
  # isolate_state_dirs). report fails the run when a tool creates this file.
  PARITY_KUBECONFIG="${WORK}/kubeconfig.absent"
  export KUBECONFIG="${PARITY_KUBECONFIG}"
  unset KUBERNETES_SERVICE_HOST KUBERNETES_SERVICE_PORT
  export LC_ALL=C

  failures=0
  go_rc=0
  bash_rc=0
  parity::prove_switch
}

# parity::prove_switch: the bash twin must really be bash. `lo version`
# prints a `bash` row from the frozen tree and none from Go; a switch that
# silently ran Go on both sides would leave every diff green and prove
# nothing. Exit 2 unless each side answers as itself.
#
# Both implementations of `lo version` run each tool of their list that
# they find, docker included (internal/cli/cmd_version.go versionTools,
# .lok8s/libs/version). So the probe has its own .bin (parity::probe_bin),
# first on its PATH (parity::probe_path), with a stub for each host tool.
# Exit 2 also when the PATH does not resolve a host tool to its stub or
# the stub log cannot be written (parity::probe_selfcheck), or when a stub
# refused a call (parity::probe_refused).
parity::prove_switch() {
  local probe="${WORK}/probe" out
  PARITY_PROBE_LOG="${WORK}/probe-refused.log"
  parity::new_project "${probe}"
  parity::probe_bin "${probe}" "${PARITY_PROBE_LOG}"
  parity::probe_selfcheck "${probe}" "${PARITY_PROBE_LOG}"
  parity::implementation "${probe}" bash
  out="$(cd "${probe}" && PATH="$(parity::probe_path "${probe}")" "${LO_BIN}" version </dev/null 2>&1)" || true
  parity::probe_refused
  if ! grep -q '^bash ' <<<"${out}"; then
    printf 'error: the bash twin did not run the bash tree (lo version):\n%s\n' "${out}" >&2
    exit 2
  fi
  parity::implementation "${probe}" go
  out="$(cd "${probe}" && PATH="$(parity::probe_path "${probe}")" "${LO_BIN}" version </dev/null 2>&1)" || true
  parity::probe_refused
  if grep -q '^bash ' <<<"${out}"; then
    echo "error: the Go side ran the bash tree (lo version printed a bash row)" >&2
    exit 2
  fi
  rm -rf "${probe}"
}

# PARITY_PROBE_TOOLS: the host tools that the probe must not run. The
# probe's .bin has a stub for each one (parity::probe_stub). An entry
# "<tool>=<argv>" lets the stub answer that one argv: it is the version
# query that `lo version` sends. A plain "<tool>" answers no call.
# tests/unit/parity_probe_test.bats reads the version lists of the two
# implementations and fails when a host tool of a list is not here with
# its version argv.
PARITY_PROBE_TOOLS=(
  "docker=--version"
  "kubectl=version --client"
  "kind=--version"
  "tilt=version"
  helm hcloud ssh curl
)

# PARITY_PROBE_EMPTY: the calls "<tool>=<argv>" that the stub answers with
# no output and exit 0. `kind get clusters` gets an empty cluster list:
# `lo drivers lo status <domain>` sends it (parity-leaves.sh), and with an
# empty list both implementations print NotFound.
PARITY_PROBE_EMPTY=(
  "kind=get clusters"
)

# parity::probe_bin <dir> <log>: the probe's own .bin. The toolchain is
# linked entry by entry (parity::own_bin), then each tool of
# PARITY_PROBE_TOOLS gets its stub in place of a link. <log> starts empty.
parity::probe_bin() {
  local dir="${1}" log="${2}" entry
  parity::own_bin "${dir}"
  : >"${log}"
  for entry in "${PARITY_PROBE_TOOLS[@]}"; do
    if [[ "${entry}" == *=* ]]; then
      parity::probe_stub "${dir}" "${entry%%=*}" "${entry#*=}" "${log}"
    else
      parity::probe_stub "${dir}" "${entry}" "" "${log}"
    fi
  done
}

# parity::probe_stub <dir> <tool> <argv> <log>: the stub of a host tool.
# A call with exactly <argv> (not empty) prints "parity-stub v0.0.0" and
# exits 0: both implementations read a version from that line. A call of
# PARITY_PROBE_EMPTY for <tool> prints nothing and exits 0. The stub
# refuses every other call: it writes the call to <log> and exits 1.
parity::probe_stub() {
  local dir="${1}" tool="${2}" argv="${3}" log="${4}" answer=":" entry
  if [[ -n "${argv}" ]]; then
    answer="[[ \"\$*\" != $(printf '%q' "${argv}") ]] || { echo 'parity-stub v0.0.0'; exit 0; }"
  fi
  for entry in "${PARITY_PROBE_EMPTY[@]}"; do
    [[ "${entry%%=*}" == "${tool}" ]] || continue
    answer+=$'\n'"[[ \"\$*\" != $(printf '%q' "${entry#*=}") ]] || exit 0"
  done
  parity::stub "${dir}" "${tool}" <<SH
#!/usr/bin/env bash
# The parity probe's ${tool}: a stub, never the host tool (hack/lib/parity.sh).
${answer}
printf '%s\n' "${tool} \$*" >>$(printf '%q' "${log}")
echo "parity stub: the probe must not run ${tool} \$*" >&2
exit 1
SH
}

# parity::probe_path <dir>: the PATH of a probe run, <dir>/.bin first. Go
# looks in the project's .bin before PATH (execx.Look). The bash shim runs
# with the PATH <dir>/.lok8s:<dir>/.bin:... (internal/cli/shim.go
# childPATH, execx.PrependPATH: <dir>/.bin is on this PATH already, so
# only the tree dir goes in front of it). No file in <dir>/.lok8s has the
# name of a probe tool (.lok8s/tilt is a directory), so both find the stubs.
parity::probe_path() {
  printf '%s\n' "${1}/.bin:${PATH}"
}

# parity::probe_which <dir> <tool>: the file that the probe PATH resolves
# <tool> to (type -P), or nothing. PATH is local to this function, and
# hash -r clears the hashed paths, which type -P would print first.
parity::probe_which() {
  local probe_path
  probe_path="$(parity::probe_path "${1}")"
  local PATH="${probe_path}"
  hash -r
  type -P "${2}"
}

# parity::probe_selfcheck <dir> <log>: exit 2 unless the stub log <log>
# can be written (parity::probe_log_check) and the probe's PATH resolves
# each tool of PARITY_PROBE_TOOLS to its stub in <dir>/.bin. A tool that
# resolves to a host file (for example /usr/bin/docker) would run for real.
# The stub is a file: a link there is the toolchain entry that no stub
# replaced.
parity::probe_selfcheck() {
  local dir="${1}" entry tool got
  parity::probe_log_check "${2}"
  for entry in "${PARITY_PROBE_TOOLS[@]}"; do
    tool="${entry%%=*}"
    got="$(parity::probe_which "${dir}" "${tool}")" || got=""
    if [[ -L "${got}" ]]; then got="${got} -> $(readlink "${got}")"; fi
    if [[ "${got}" != "${dir}/.bin/${tool}" ]]; then
      printf 'error: the probe PATH resolves %s to %s, not to its stub %s\n' \
        "${tool}" "${got:-nothing}" "${dir}/.bin/${tool}" >&2
      exit 2
    fi
  done
}

# parity::probe_refused: exit 2 when a probe stub refused a call (its log
# is not empty). Each line names a call that a stub refused: a host tool
# call, or a version query that the stub does not know (a changed argv).
# Then the log must still be writable (parity::probe_log_check): if a stub
# could not write its line, the empty log does not prove that no stub
# refused a call.
parity::probe_refused() {
  if [[ -f "${PARITY_PROBE_LOG}" && -s "${PARITY_PROBE_LOG}" ]]; then
    echo "error: a parity stub refused a call (a host tool call, or a version query that the stub does not know):" >&2
    sed 's/^/  /' "${PARITY_PROBE_LOG}" >&2
    exit 2
  fi
  parity::probe_log_check "${PARITY_PROBE_LOG}"
}

# parity::probe_log_check <log>: exit 2 unless a line written to <log>
# reads back and <log> can be emptied again. A stub that cannot write its
# line refuses a call and leaves no trace, so the guard fails closed: the
# probe checks the log before lo runs and after each run.
parity::probe_log_check() {
  local log="${1}" line="parity probe: the stub log can be written"
  if { printf '%s\n' "${line}" >>"${log}"; } 2>/dev/null \
     && [[ -f "${log}" && "$(cat "${log}")" == "${line}" ]] \
     && { : >"${log}"; } 2>/dev/null; then
    return 0
  fi
  echo "error: the probe cannot write its stub log ${log}: a refused call would leave no line" >&2
  exit 2
}

# parity::probe_case <dir> <command...>: one case command (check,
# expect_rc, ...) that runs `lo version` or `lo drivers lo status` in
# <dir>, a project that links the real toolchain (parity::new_project).
# For that command, <dir>/.bin is a probe .bin (parity::probe_bin), first
# on PATH, as in the probe. Then the project's own .bin and the PATH come
# back. The command runs in this shell, so it counts its failure as
# before. Exit 2 as in the probe, and exit 2 before any change when <dir>
# is not a directory under WORK: this function moves and removes
# <dir>/.bin.
parity::probe_case() {
  local dir="${1}" saved="${WORK}/probe-case.bin" path="${PATH}" real_dir real_work
  shift
  real_dir="$(CDPATH='' cd -P -- "${dir}" 2>/dev/null && pwd -P)" || real_dir=""
  real_work="$(CDPATH='' cd -P -- "${WORK}" 2>/dev/null && pwd -P)" || real_work=""
  if [[ -z "${real_dir}" || -z "${real_work}" || "${real_dir}" != "${real_work}"/?* ]]; then
    echo "error: parity::probe_case: ${dir} is not a directory under the work dir ${WORK}" >&2
    exit 2
  fi
  mv "${dir}/.bin" "${saved}"
  parity::probe_bin "${dir}" "${PARITY_PROBE_LOG}"
  parity::probe_selfcheck "${dir}" "${PARITY_PROBE_LOG}"
  PATH="$(parity::probe_path "${dir}")"
  "$@"
  PATH="${path}"
  parity::probe_refused
  rm -rf "${dir}/.bin"
  mv "${saved}" "${dir}/.bin"
}

# parity::cleanup: the EXIT trap. A harness-defined parity_cleanup hook
# (stop a stub server, …) runs first, then the work dir goes.
parity::cleanup() {
  if declare -F parity_cleanup >/dev/null; then parity_cleanup; fi
  rm -rf "${WORK}"
}

# parity::require_tools <tool...>: exit 2 unless every tool is on PATH.
parity::require_tools() {
  local tool
  for tool in "$@"; do
    command -v "${tool}" >/dev/null 2>&1 \
      || { echo "error: ${tool} required (the bash side uses it)" >&2; exit 2; }
  done
}

# ── the differential runner ──────────────────────────────────────────────────

# parity::implementation <dir> <go|bash> [command...]: write the project
# file <dir>/lok8s.yaml that selects the implementation — the ONE switch
# the binary honours (spec.implementation; cmd/lo reads no variable for
# it). Extra arguments become spec.implementation.bash.commands: the
# top-level commands routed to the bash tree under a `go` default.
parity::implementation() {
  local dir="${1}" impl="${2}"; shift 2
  {
    printf 'apiVersion: lok8s.dev/v1\nkind: Project\nmetadata:\n  name: parity\nspec:\n  implementation:\n    default: %s\n' "${impl}"
    if (( $# )); then
      printf '    bash:\n      commands: [%s]\n' "$(IFS=,; echo "$*")"
    fi
  } > "${dir}/lok8s.yaml"
}

# parity::select <dir> <impl>: parity::implementation for one run — `go`
# with the commands in PARITY_ROUTE_GO (space-separated) routed to bash,
# or the whole tree with `bash`.
parity::select() {
  if [[ "${2}" == bash ]]; then
    parity::implementation "${1}" bash
  else
    # shellcheck disable=SC2086  # PARITY_ROUTE_GO is a word list
    parity::implementation "${1}" go ${PARITY_ROUTE_GO:-}
  fi
}

# parity::run <impl> <dir> <argv...>: one implementation (go | bash), run
# from <dir> with stdin from PARITY_STDIN (empty = closed). The project
# file is written for the implementation first (parity::select). Outputs
# land in ${WORK}/<impl>.out and ${WORK}/<impl>.err; the exit code is
# returned. Hooks: PARITY_PRE_EACH (a function name) runs before the
# command, PARITY_POST_EACH <impl> after it. Stateful harnesses use them
# to restore fixtures and to snapshot generated files per implementation.
parity::run() {
  local impl="${1}" dir="${2}"; shift 2
  parity::select "${dir}" "${impl}"
  [[ -z "${PARITY_PRE_EACH:-}" ]] || "${PARITY_PRE_EACH}"
  local rc=0
  if [[ -n "${PARITY_STDIN:-}" ]]; then
    (cd "${dir}" && "${LO_BIN}" "$@" <<<"${PARITY_STDIN}" >"${WORK}/${impl}.out" 2>"${WORK}/${impl}.err") || rc=$?
  else
    (cd "${dir}" && "${LO_BIN}" "$@" </dev/null >"${WORK}/${impl}.out" 2>"${WORK}/${impl}.err") || rc=$?
  fi
  [[ -z "${PARITY_POST_EACH:-}" ]] || "${PARITY_POST_EACH}" "${impl}"
  return "${rc}"
}

# parity::run_pair <argv...>: both implementations, the Go binary first,
# then the bash twin, from PARITY_DIR_GO / PARITY_DIR_BASH (default:
# ${PROJ} for both; stateful sections give each implementation its own
# clone). Exit codes land in go_rc / bash_rc. The outputs are normalized:
# the project dir becomes PROJ and the work dir WORK (findings and usage
# lines embed absolute paths); a harness-defined parity_normalize
# <files...> hook runs after that.
parity::run_pair() {
  local dgo="${PARITY_DIR_GO:-${PROJ}}" dbash="${PARITY_DIR_BASH:-${PROJ}}"
  go_rc=0; bash_rc=0
  parity::run go "${dgo}" "$@" || go_rc=$?
  parity::run bash "${dbash}" "$@" || bash_rc=$?
  sed -i "s|${dgo}|PROJ|g; s|${WORK}|WORK|g" "${WORK}/go.out" "${WORK}/go.err"
  sed -i "s|${dbash}|PROJ|g; s|${WORK}|WORK|g" "${WORK}/bash.out" "${WORK}/bash.err"
  if declare -F parity_normalize >/dev/null; then
    parity_normalize "${WORK}/go.out" "${WORK}/go.err" "${WORK}/bash.out" "${WORK}/bash.err"
  fi
}

# parity::rc_tolerated: the one documented rc divergence. argsh exits 2 on
# its own parse errors ("Error: too many arguments: …"), the Go binary exits
# 1 with the identical message (cli.argshErrorf; the cli-wide convention).
# PARITY_PARSE_RC=1 tolerates exactly that pair; PARITY_PARSE_RC=auto only
# when the first line of the bash stderr is the argsh line
# "Error: too many arguments: <args>". In the auto mode, parity::compare
# also requires that pair: equal codes fail the case (the opt-in is not
# needed there).
parity::rc_tolerated() {
  (( bash_rc == 2 && go_rc == 1 )) || return 1
  case "${PARITY_PARSE_RC:-0}" in
    1) return 0 ;;
    auto) [[ "$(sed -n 1p "${WORK}/bash.err")" =~ ^Error:\ too\ many\ arguments:\ [^[:space:]] ]] ;;
    *) return 1 ;;
  esac
}

# parity::compare <label> [allow-regex|-]: diff the last run_pair. The exit
# codes first (PARITY_PARSE_RC is read HERE, not by run_pair), then stdout
# and stderr with the allowed lines removed from both sides. Prints the FAIL
# lines; returns 1 on any difference. Never counts: the caller records the
# case (parity::record) so one case is one failure.
parity::compare() {
  local label="${1}" allow="${2:--}"
  local ok=1
  if [[ "${PARITY_PARSE_RC:-0}" == auto ]] && (( go_rc == bash_rc )); then
    echo "FAIL: ${label} — the opt-in is not needed: bash and Go exit ${go_rc}"
    ok=0
  elif (( go_rc != bash_rc )) && ! parity::rc_tolerated; then
    echo "FAIL: ${label} — rc: bash=${bash_rc} go=${go_rc}"
    ok=0
  fi
  local stream diff_out
  for stream in out err; do
    if [[ "${allow}" == "-" ]]; then
      diff_out="$(diff "${WORK}/bash.${stream}" "${WORK}/go.${stream}" || true)"
    else
      diff_out="$(diff <(grep -vE "${allow}" "${WORK}/bash.${stream}") \
                       <(grep -vE "${allow}" "${WORK}/go.${stream}") || true)"
    fi
    if [[ -n "${diff_out}" ]]; then
      echo "FAIL: ${label} — std${stream} differs:"
      echo "${diff_out}" | head -20 | sed 's/^/  /'
      ok=0
    fi
  done
  (( ok ))
}

# parity::record <ok> <label>: "ok: <label>", or one more failure.
parity::record() {
  if (( ${1} )); then
    echo "ok: ${2}"
  else
    failures=$((failures + 1))
  fi
}

# parity::finish <label> [allow-regex|-] [ok-label]: compare the last
# run_pair and record it (the ok line defaults to the label).
parity::finish() {
  local ok=1
  parity::compare "${1}" "${2:--}" || ok=0
  parity::record "${ok}" "${3:-${1}}"
}

# check <allow-diff-regex|-> <argv...>: one differential case. Runs
# `lo <argv>` in both implementations, diffs, labels it "lo <argv>".
check() {
  local allow="${1}"; shift
  parity::run_pair "$@"
  parity::finish "lo $*" "${allow}"
}

# fail <text>: a standalone failure line (a guard outside a case).
fail() { echo "FAIL: ${*}"; failures=$((failures + 1)); }

# expect_rc <rc> <argv...>: the CONTRACT check on the Go binary alone:
# parity would also pass if both implementations drifted together, so the
# documented exit codes are pinned explicitly. Runs from PARITY_DIR
# (default: ${PROJ}) with stdin closed, the project file set to `go`
# (plus PARITY_ROUTE_GO, see parity::select) first: the last run_pair left
# it at `bash`. A harness that takes the dir as an argument wraps
# parity::expect_rc under its own signature.
expect_rc() { parity::expect_rc "$@"; }
parity::expect_rc() {
  local want="${1}"; shift
  local rc=0 dir="${PARITY_DIR:-${PROJ}}"
  parity::select "${dir}" go
  (cd "${dir}" && "${LO_BIN}" "$@" </dev/null >/dev/null 2>&1) || rc=$?
  if (( rc == want )); then
    echo "ok: rc ${want}: lo $*"
  else
    echo "FAIL: lo $* — rc=${rc}, want ${want}"
    failures=$((failures + 1))
  fi
}

# ── generated state ──────────────────────────────────────────────────────────

# parity::state_same <bash-file> <go-file> <label>: the file must be
# byte-identical across the two clones. Prints "ok: state <label>" or the
# FAIL block; returns 1 on a difference (the caller counts it).
parity::state_same() {
  if diff -q "${1}" "${2}" >/dev/null 2>&1; then
    echo "ok: state ${3}"
  else
    echo "FAIL: state ${3} differs between implementations"
    diff "${1}" "${2}" | head -10 | sed 's/^/  /' || true
    return 1
  fi
}

# tree_check <dir-go> <dir-bash> <label>: every file under the two clones
# (the framework/toolchain dirs and the project file that selects the
# implementation excluded) must be byte-identical, and the file LISTS must
# match. Symlinks are compared by target. One case.
tree_check() {
  local dgo="${1}" dbash="${2}" label="${3}"
  local list_go list_bash
  list_go="$(cd "${dgo}" && find . -path ./.lok8s -prune -o -path ./.bin -prune -o -path ./lok8s.yaml -prune -o \( -type f -o -type l \) -print | sort)"
  list_bash="$(cd "${dbash}" && find . -path ./.lok8s -prune -o -path ./.bin -prune -o -path ./lok8s.yaml -prune -o \( -type f -o -type l \) -print | sort)"
  if [[ "${list_go}" != "${list_bash}" ]]; then
    echo "FAIL: tree ${label} — file lists differ:"
    diff <(echo "${list_bash}") <(echo "${list_go}") | head -20 | sed 's/^/  /' || true
    failures=$((failures + 1))
    return
  fi
  local f bad=0
  while IFS= read -r f; do
    [[ -n "${f}" ]] || continue
    if [[ -L "${dgo}/${f}" || -L "${dbash}/${f}" ]]; then
      local tgo tbash
      tgo="$(readlink "${dgo}/${f}" | sed "s|${dgo}|PROJ|")"
      tbash="$(readlink "${dbash}/${f}" | sed "s|${dbash}|PROJ|")"
      if [[ "${tgo}" != "${tbash}" ]]; then
        echo "FAIL: tree ${label} — symlink ${f}: bash=${tbash} go=${tgo}"
        bad=1
      fi
    elif ! cmp -s "${dbash}/${f}" "${dgo}/${f}"; then
      echo "FAIL: tree ${label} — ${f} differs between implementations:"
      diff "${dbash}/${f}" "${dgo}/${f}" | head -10 | sed 's/^/  /' || true
      bad=1
    fi
  done <<< "${list_go}"
  if (( bad )); then
    failures=$((failures + 1))
  else
    echo "ok: tree ${label} ($(echo "${list_go}" | grep -c . ) files identical)"
  fi
}

# ── synthetic projects and stubs ─────────────────────────────────────────────

# parity::new_project <dir>: a synthetic project. clusters/, the framework
# tree COPIED (a command routed to bash runs <project>/.lok8s/lo, and a
# tree that resolves outside the project is refused, so a link would not
# do), the toolchain linked.
parity::new_project() {
  local dir="${1}"
  mkdir -p "${dir}/clusters"
  cp -R "${ROOT}/.lok8s" "${dir}/.lok8s"
  ln -s "${ROOT}/.bin" "${dir}/.bin"
}

# parity::stamp <dir> <domain>: write the build stamp of the artifact of
# <domain> in the project <dir>, as lo build writes it after a render
# (stamp::begin and stamp::finish of the project's bash tree). lo deploy
# refuses an artifact without a stamp, so a case that writes artifacts.yaml
# by hand calls this after each write. The stamp is the bash one: the Go
# deploy accepting it is part of what the case checks. Exit 2 when no stamp
# is written.
parity::stamp() {
  local dir="${1}" domain="${2}"
  (
    set -euo pipefail
    export PATH_BASE="${dir}" PATH_LOK8S="${dir}/.lok8s" PATH_CLUSTERS="${dir}/clusters"
    export PATH="${dir}/.bin:${PATH}"
    import() { :; }
    # shellcheck source=/dev/null
    source "${dir}/.lok8s/utils/verbose.sh"
    # shellcheck source=/dev/null
    source "${dir}/.lok8s/utils/submodules.sh"
    # shellcheck source=/dev/null
    source "${dir}/.lok8s/utils/stamp.sh"
    artifact="${dir}/clusters/${domain}/artifacts.yaml"
    docs="$(grep -c '^kind:' "${artifact}" || true)"
    stamp::begin "${domain}" 0
    stamp::finish "${domain}" "${artifact}" "${docs:-0}" "$(stamp::file_sum "${artifact}")"
  ) >&2
  if [[ ! -f "${dir}/clusters/${domain}/artifacts.yaml.stamp" ]]; then
    echo "error: parity::stamp: no build stamp for ${domain}" >&2
    exit 2
  fi
}

# parity::own_bin <dir>: give the project its OWN .bin, the real toolchain
# entry by entry (symlinks), so single tools can be replaced by stubs. Both
# implementations resolve tools through that directory first. A linked
# .bin (parity::new_project) is replaced.
parity::own_bin() {
  local dir="${1}" entry
  if [[ -L "${dir}/.bin" ]]; then rm "${dir}/.bin"; fi
  mkdir -p "${dir}/.bin"
  for entry in "${ROOT}"/.bin/*; do
    ln -s "${entry}" "${dir}/.bin/$(basename "${entry}")"
  done
}

# parity::stub <dir> <tool>: replace <dir>/.bin/<tool> with the script on
# stdin (a heredoc), executable. The linked real tool goes first.
parity::stub() {
  rm -f "${1}/.bin/${2}"
  cat > "${1}/.bin/${2}"
  chmod +x "${1}/.bin/${2}"
}

# parity::stub_refuse <dir> <tool>: a stub that fails loudly. The tool must
# never be reached from a harness.
parity::stub_refuse() {
  parity::stub "${1}" "${2}" <<SH
#!/usr/bin/env bash
echo "parity stub: ${2} must not be reached" >&2
exit 1
SH
}

# parity::stub_kubectl_fail <dir>: a kubectl that fails silently. No live
# cluster may be reached, and every caller must cope with an absent one.
parity::stub_kubectl_fail() {
  parity::stub "${1}" kubectl <<'SH'
#!/usr/bin/env bash
# Parity stub: every kubectl fails silently (no live cluster may be reached).
exit 1
SH
}

# ── report ───────────────────────────────────────────────────────────────────

# report: the failure summary; exit 1 on any failure. A kubeconfig at
# PARITY_KUBECONFIG is a failure too: a tool that the harness process started
# wrote one (kubectl config set-*, kind export kubeconfig). A tool that lo
# starts writes to the project's kubeconfig instead, because lo sets
# KUBECONFIG first. So a pass does not prove that no unstubbed tool ran.
report() {
  if [[ -e "${PARITY_KUBECONFIG:-}" ]]; then
    fail "a tool wrote ${PARITY_KUBECONFIG}: an unstubbed kubectl or kind ran"
  fi
  if (( failures )); then
    echo; echo "${failures} parity failure(s)"
    exit 1
  fi
  echo; echo "parity: all checks passed"
}
