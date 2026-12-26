# shellcheck shell=bash
# argv_sentinels.bash — run code under argv spies and check that no secret
# reaches a command line.
#
# Every local user can read the argv of a process (ps, /proc/<pid>/cmdline),
# and audit tools store it. A credential must reach curl, jq or kubectl
# through a pipe, a config on stdin or a file, never as an argument. These
# helpers prove that with sentinel values:
#
#   argv_spy curl jq kubectl   put spy executables first on PATH
#   assert_argv_clean           fail when a sentinel is in a recorded argv
#   assert_env_clean curl NAME  fail when a recorded environment of curl
#                               exports NAME (ENV_LOG set)
#
# A spy is a real executable, not a shell function, so `command curl` cannot
# go around it, and it records the argv that the kernel would show. It
# appends one line to ARGV_LOG (curl_capture.sh argv_log), then runs
# <tool>_respond when the test exports one, else the real tool. A
# <tool>_respond that calls curl_capture runs it with ARGV_LOG empty: the
# spy logged the call already.

# argv_spy <tool...>
argv_spy() {
  local dir="${BATS_TEST_TMPDIR}/spy-bin" tool real
  mkdir -p "${dir}"
  export CURL_CAPTURE_LIB="${_PROJECT_ROOT}/tests/lib/curl_capture.sh"
  : "${ARGV_LOG:=${BATS_TEST_TMPDIR}/argv.log}"
  export ARGV_LOG
  touch "${ARGV_LOG}"
  for tool in "$@"; do
    real=$(PATH="${PATH//${dir}:/}" command -v "${tool}" || true)
    cat > "${dir}/${tool}" <<SPY
#!/usr/bin/env bash
# shellcheck source=/dev/null
. "\${CURL_CAPTURE_LIB}"
argv_log ${tool} "\$@"
[[ -z "\${ENV_LOG:-}" ]] || { printf '# %s\n' ${tool}; export -p; } >> "\${ENV_LOG}"
if declare -F ${tool}_respond >/dev/null; then
  ${tool}_respond "\$@"
  exit \$?
fi
exec "${real:-/bin/false}" "\$@"
SPY
    chmod +x "${dir}/${tool}"
  done
  case ":${PATH}:" in
    *":${dir}:"*) ;;
    *) export PATH="${dir}:${PATH}" ;;
  esac
}

# assert_argv_clean [sentinel...]: no recorded argv holds a sentinel. With
# no arguments, the sentinels are the SENTINELS array. Fails when nothing
# is in the log: an empty log proves nothing. Its own grep runs with
# ARGV_LOG empty: a spied grep would log the sentinel it looks for.
assert_argv_clean() {
  local -a values=("$@")
  (( ${#values[@]} )) || values=("${SENTINELS[@]}")
  local log="${ARGV_LOG}" v hits=0
  if [[ ! -s "${log}" ]]; then
    echo "assert_argv_clean: the argv log is empty (${log})" >&2
    return 1
  fi
  for v in "${values[@]}"; do
    [[ -n "${v}" ]] || continue
    if ARGV_LOG="" grep -qF -- "${v}" "${log}"; then
      echo "a secret is on argv: ${v}" >&2
      ARGV_LOG="" grep -nF -- "${v}" "${log}" >&2
      hits=$(( hits + 1 ))
    fi
  done
  (( hits == 0 ))
}

# assert_env_clean <tool> <name...>: no environment that a spy of <tool>
# wrote to ENV_LOG (export -p, after a line "# <tool>") exports one of
# the names. Fails when ENV_LOG holds no environment of <tool>: an empty
# log proves nothing. Its own grep and awk run with ARGV_LOG and ENV_LOG
# empty: a spy would record them.
assert_env_clean() {
  local tool="${1}" log="${ENV_LOG}" name hits=0
  shift
  if ! ARGV_LOG="" ENV_LOG="" grep -qxF -- "# ${tool}" "${log}"; then
    echo "assert_env_clean: no environment of ${tool} in ${log}" >&2
    return 1
  fi
  for name in "$@"; do
    if ARGV_LOG="" ENV_LOG="" awk -v t="# ${tool}" -v n="declare -x ${name}" '
        /^# / { on = ($0 == t); next }
        on && ($0 == n || index($0, n "=") == 1) { f = 1 }
        END { exit !f }' "${log}"; then
      echo "${tool} got ${name} in its environment" >&2
      hits=$(( hits + 1 ))
    fi
  done
  (( hits == 0 ))
}

# The tools that the spies of the sentinel tests cover: the tools that get
# a credential, and the tools that a filter or redaction step could hand
# one to.
# shellcheck disable=SC2034  # the suites that source this file read it
ARGV_SPY_TOOLS=(curl jq kubectl yq hcloud sed awk grep tr base64 openssl env xargs
  sha256sum cut head tail od wc date)
