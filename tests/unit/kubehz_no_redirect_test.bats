#!/usr/bin/env bats
# kubehz_no_redirect_test.bats: the curl calls of libs/kubehz follow no
# redirect, except the calls of the allowlist.
#
# A curl call with -L (a short option group with an L, or --location or
# --location-trusted) follows a redirect. kubehz::api_call
# (libs/kubehz/shared) sends each call of the Space, node and hosted
# cluster routes without one. The allowlist names each call that still
# follows a redirect, as "<file under .lok8s> <function> <number of
# calls>", with the reason. The Go twin: TestRedirectFollowingCallSites
# (internal/kubehz/redirect_test.go).

setup() {
  load "../test_helper"
  source "${_PROJECT_ROOT}/tests/lib/curl_gate.bash"
}

NO_REDIRECT_ALLOW=(
  # A presigned https URL of a handover snapshot, with no token.
  "libs/kubehz/handover handover::fetch_snapshot 1"
  # The script of the agent CronJob runs in its own image: its calls get a
  # change of their own (no function: "-").
  "libs/kubehz/manifests/agent/cronjob.yaml - 3"
  # The register, claim, status, assess, re-enroll and deregister flows:
  # the second change of #632 moves them.
  "libs/kubehz/main kubehz::deregister_cluster 2"
  "libs/kubehz/main kubehz::ensure_claim_key 3"
)

# _follows_redirect <text>: rc 0 when the words of <text> (a curl call)
# hold an option that follows a redirect.
_follows_redirect() {
  local w
  local -a words=()
  read -r -a words <<<"${1}"
  for w in "${words[@]}"; do
    case "${w}" in
      --location | --location-trusted) return 0 ;;
      --*) ;;
      -*L*) [[ "${w}" =~ ^-[A-Za-z]+$ ]] && return 0 ;;
    esac
  done
  return 1
}

# _no_redirect_function <file> <line>: the name of the last function
# definition at the start of a line up to <line> (its body in braces or
# in a subshell), or "-".
_no_redirect_function() {
  awk -v n="${2}" 'NR > n { exit } /^[A-Za-z_][A-Za-z0-9_:.-]*\(\) *[{(]/ { f = $1 } END { sub(/\(\).*/, "", f); print (f == "" ? "-" : f) }' "${1}"
}

# _no_redirect_calls: "<file under .lok8s> <function>" for each curl call
# of libs/kubehz and drivers/kubehz that follows a redirect: the curl
# calls that the source gate finds (curl_gate list), with the text of
# the line of the call and of each line that a backslash joins to it. The
# function is the last definition at the start of a line before the call
# (a body in braces or in a subshell), or "-".
_no_redirect_calls() {
  local root="${_PROJECT_ROOT}/.lok8s" entry file line text fn
  local -a files=()
  mapfile -t files < <(find "${root}/libs/kubehz" "${root}/drivers/kubehz" -type f | LC_ALL=C sort)
  (( ${#files[@]} >= 10 )) || {
    echo "only ${#files[@]} file(s) under libs/kubehz and drivers/kubehz: the discovery is broken" >&2
    return 1
  }
  while read -r entry _; do
    file="${entry%:*}" line="${entry##*:}"
    text=$(awk -v n="${line}" 'NR >= n { s = s $0; if ($0 !~ /\\$/) { print s; exit }; sub(/\\$/, "", s) }' "${file}")
    _follows_redirect "${text}" || continue
    fn=$(_no_redirect_function "${file}" "${line}")
    printf '%s %s\n' "${file#"${root}/"}" "${fn}"
  done < <(curl_gate list "${files[@]}")
}

@test "no redirect: the curl calls of libs/kubehz follow none, except the calls of the allowlist" {
  run _no_redirect_calls
  assert_success
  local got want
  got=$(printf '%s\n' "${output}" | LC_ALL=C sort | uniq -c | awk '{ print $2, $3, $1 }')
  want=$(printf '%s\n' "${NO_REDIRECT_ALLOW[@]}" | LC_ALL=C sort)
  assert_equal "${got}" "${want}"
}

@test "no redirect: the check finds each option that follows a redirect, and no other" {
  local text
  for text in "curl -q -fsSL x" "curl -q -L x" "curl -q -sS --location x" "curl -q --location-trusted x" \
    "( http::tls_log_vars_unset && curl -q -K - -sSL -w '%{http_code}' x )"; do
    run _follows_redirect "${text}"
    assert_success
  done
  for text in "curl -q -K - -sS -w x -X DELETE https://a.example/L" "curl -q -fsS --proto-redir =https x" \
    "curl -q -H 'X-L: 1' x" "curl -q --max-redirs 0 x"; do
    run _follows_redirect "${text}"
    assert_failure
  done
}

# The core of the api calls is a curl call of the gate, and follows no
# redirect: the gate reads it, so the first case covers it.
@test "no redirect: the source gate finds the curl call of kubehz::api_call" {
  run curl_gate list "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"
  assert_success
  [ "$(grep -c ' credential$' <<<"${output}")" -eq 1 ]
  run _no_redirect_calls
  assert_success
  refute_output --partial "libs/kubehz/shared"
  refute_output --partial "libs/kubehz/hosted"
}

@test "no redirect: a call is named after the last function before it, a body in braces or in a subshell" {
  local f="${BATS_TEST_TMPDIR}/lib"
  printf '%s\n' 'x=1' 'a::one() {' '  curl -q x' '}' 'a::two() (' '  curl -q y' ')' > "${f}"
  run _no_redirect_function "${f}" 1
  assert_equal "${output}" "-"
  run _no_redirect_function "${f}" 3
  assert_output "a::one"
  run _no_redirect_function "${f}" 6
  assert_output "a::two"
}
