#!/usr/bin/env bats
# kubehz_claim_test.bats — the mode-3 claim nonce CLI (`lo kubehz claim`) and
# the agent-token re-enrollment CLI (`lo kubehz re-enroll`).
#
# claim: validates the dashboard-minted khzn_ nonce SHAPE locally (never
# echoing the value), then places nonce + epoch stamp on the agent's marker
# ConfigMap in ONE annotate call — via the operator's kubeconfig, never the
# agent's RBAC. re-enroll: reads the CURRENT in-cluster agent token, hashes it
# (sha256 lowercase hex), resolves the platform cluster id from the registry
# (client-side domain filter) and POSTs the hash to /clusters/{id}/agent-token
# with the USER's bearer — the §1.7 R2 recovery for a regenerated Secret.

setup() {
  load "../test_helper"
  setup_tmpdir

  export PATH_BASE="${BATS_TEST_TMPDIR}"

  import() { :; }
  export -f import

  source "${_PROJECT_ROOT}/.lok8s/utils/verbose.sh"
  # re-enroll re-asserts HTTPS before any network call.
  source "${_PROJECT_ROOT}/.lok8s/utils/http.sh"
  # The api calls of main go through kubehz::api_call (libs/kubehz/shared).
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"

  # argsh `:args` builtin — absent when a lib is sourced in bats (house
  # pattern, see kkp_test.bats). Minimal stub: assign each `--name value`
  # pair to the matching variable; the subcommands under test read `nonce`
  # (claim) and fall back to env `domain` (re-enroll), so long-option
  # assignment is all the stub needs.
  :args() {
    shift # description
    while (( $# )); do
      case "$1" in
        --*)
          local _n="${1#--}"
          _n="${_n//-/_}"
          shift
          printf -v "${_n}" '%s' "${1:-}"
          ;;
      esac
      shift || true
    done
  }
  export -f :args

  mkdir -p "${BATS_TEST_TMPDIR}/clusters/test.kubehz.dev"
  touch "${BATS_TEST_TMPDIR}/clusters/test.kubehz.dev/cluster.lok8s.yaml"

  export KUBECTL_LOG="${BATS_TEST_TMPDIR}/kubectl.log"
  export KUBECTL_PATCH_OUT="${BATS_TEST_TMPDIR}/kubectl.patch"
  export CURL_BODY_OUT="${BATS_TEST_TMPDIR}/curl-body.json"
  export STUB_AT_BODY='{"rotated":true,"clusterId":"cl-123"}'
  export STUB_AT_CODE="200"
}

teardown() {
  teardown_tmpdir
}

# yq stub for kubehz::read_config: a self-hosted registered cluster with an
# HTTPS api. Individual tests override via STUB_API_URL.
_stub_config() {
  yq() {
    case "$2" in
      '.spec.kubehz.hosting // "self"') echo "self" ;;
      '.spec.kubehz.apiUrl // ""') echo "${STUB_API_URL:-https://api.kubehz.dev}" ;;
      '.spec.kubehz.access') echo "registered" ;;
      '.spec.kubehz.connectHcloudToken // false') echo "false" ;;
      *) echo "" ;;
    esac
  }
  export -f yq
}

# kubectl stub: logs every call; serves the marker ConfigMap get and the
# kubehz-agent Secret's agent-token (base64, as jsonpath emits it). The
# nonce goes on kubehz-agent-state; a call on kubehz-agent-config (the agent's
# configuration) fails, so a claim on the old ConfigMap fails here.
_stub_kubectl() {
  kubectl() {
    printf '%s\n' "$*" >> "${KUBECTL_LOG}"
    case "$*" in
      *"configmap kubehz-agent-config"*)
        echo 'Error from server (Forbidden): configmaps "kubehz-agent-config" is forbidden' >&2
        return 1 ;;
      *"get configmap kubehz-agent-state"*)
        printf 'KUBERC=%s\n' "${KUBERC-}" > "${KUBECTL_LOG}.get-env"
        [ -z "${STUB_CM_MISSING:-}" ] || return 1
        return 0 ;;
      *"annotate"*) return 0 ;;
      # The claim patch comes on stdin (--patch-file /dev/stdin). The stub
      # also records the KUBERC of the call.
      *"patch configmap"*)
        printf 'KUBERC=%s\n' "${KUBERC-}" > "${KUBECTL_PATCH_OUT}.env"
        cat > "${KUBECTL_PATCH_OUT}"; return 0 ;;
      *"get secret kubehz-agent"*)
        [ -z "${STUB_SECRET_MISSING:-}" ] || return 1
        printf 'khz_agt_bats' | base64 | tr -d '\n' ;;
    esac
    return 0
  }
  export -f kubectl
}

# curl stub: the registry list resolves cl-123 for test.kubehz.dev; the
# agent-token POST captures the body and answers STUB_AT_BODY + the trailing
# `\n<code>` line the CLI's `-w '\n%{http_code}'` parsing expects.
_stub_curl() {
  # The bearer comes in a curl config, the body on stdin (curl_capture).
  source "${_PROJECT_ROOT}/tests/lib/curl_capture.sh"
  curl() {
    [[ " $* " != *"khzt_bats"* ]] || { echo "the user bearer is on argv: $*" >&2; return 1; }
    curl_capture "$@"
    if [[ "${CURL_URL}" == *"/agent-token" ]]; then
      printf '%s' "${CURL_BODY}" > "${CURL_BODY_OUT}"
      [[ "${CURL_HEADERS}" == *"Authorization: Bearer khzt_bats"* ]] \
        || { echo "agent-token POST missing the user bearer: ${CURL_HEADERS}" >&2; return 1; }
      printf '%s\n%s' "${STUB_AT_BODY}" "${STUB_AT_CODE}"
      return 0
    fi
    # GET /api/clusters (registry list) — two rows so the client-side domain
    # filter is what picks the right one (never .data[0]). STUB_LIST_BODY
    # replaces the list.
    # The lookup of re-enroll asks for the status (-w): STUB_LIST_CODE.
    if [[ -n "${STUB_LIST_BODY:-}" ]]; then
      printf '%s' "${STUB_LIST_BODY}"
    else
      printf '%s' '{"data":[{"id":"cl-999","domain":"other.kubehz.dev"},{"id":"cl-123","domain":"test.kubehz.dev"}]}'
    fi
    if [[ " $* " == *'%header{location}'* ]]; then printf '\n\n%s' "${STUB_LIST_CODE:-200}"; elif [[ " $* " == *'%{http_code}'* ]]; then printf '\n%s' "${STUB_LIST_CODE:-200}"; fi
    return 0
  }
  export -f curl
}

# ── claim: shape validation (value never echoed) ─────────

@test "claim: rejects a malformed nonce without touching the cluster" {
  _stub_kubectl
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"

  run kubehz::claim --nonce "khzt_wrong_prefix_value_000000"
  assert_failure
  assert_output --partial "invalid claim nonce"
  # The value is a claim ticket — never echoed, not even on rejection.
  refute_output --partial "khzt_wrong_prefix_value_000000"
  # No kubectl call was made.
  [ ! -s "${KUBECTL_LOG}" ]
}

@test "claim: rejects a too-short khzn_ value" {
  _stub_kubectl
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"

  run kubehz::claim --nonce "khzn_short"
  assert_failure
  assert_output --partial "invalid claim nonce"
}

# ── claim: placement (one annotate call, operator kubeconfig) ─

@test "claim: places nonce + epoch stamp in ONE patch on stdin and never prints the value" {
  _stub_kubectl
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"

  local nonce="khzn_batsPlacedNonce_43charsBase64urlValue000"
  run kubehz::claim --nonce "${nonce}"
  assert_success
  assert_output --partial "claim nonce placed"
  assert_output --partial "15 minutes"
  refute_output --partial "${nonce}"

  # ONE patch call carries BOTH annotations (the agent clears a stampless
  # nonce as unsourced, so a half-written pair must be impossible). The
  # nonce is a claim ticket: on stdin, never on argv (the Go twin's call).
  run grep -c "patch configmap" "${KUBECTL_LOG}"
  assert_output "1"
  run grep "patch configmap" "${KUBECTL_LOG}"
  assert_output "-n kubehz-system patch configmap kubehz-agent-state --type merge --patch-file /dev/stdin"
  # The ConfigMap check before the patch names the state ConfigMap too.
  run grep -c "configmap kubehz-agent-config" "${KUBECTL_LOG}"
  assert_output "0"
  run grep -c -F "${nonce}" "${KUBECTL_LOG}"
  assert_output "0"
  run command jq -r '.metadata.annotations["kubehz.cloud/claim-nonce"]' "${KUBECTL_PATCH_OUT}"
  assert_output "${nonce}"
  run command jq -r '.metadata.annotations["kubehz.cloud/claim-nonce-placed"] | test("^[0-9]+$")' "${KUBECTL_PATCH_OUT}"
  assert_output "true"
}

# The patch is a write: it runs with the kubectl user defaults off
# (KUBERC=off), as the Go twin. The read of the ConfigMap before it keeps
# the kuberc of the user.
@test "claim: the patch runs with the kubectl user defaults off (KUBERC=off), the read keeps them" {
  _stub_kubectl
  unset KUBERC
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"

  run kubehz::claim --nonce "khzn_batsPlacedNonce_43charsBase64urlValue000"
  assert_success
  run cat "${KUBECTL_PATCH_OUT}.env"
  assert_output "KUBERC=off"
  run cat "${KUBECTL_LOG}.get-env"
  assert_output "KUBERC="
}

@test "claim: --nonce - reads the nonce from stdin, as the Go twin" {
  _stub_kubectl
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"

  local nonce="khzn_batsStdinNonce_43charsBase64urlValue0000"
  run kubehz::claim --nonce - <<<"  ${nonce}  "
  assert_success
  refute_output --partial "${nonce}"
  run command jq -r '.metadata.annotations["kubehz.cloud/claim-nonce"]' "${KUBECTL_PATCH_OUT}"
  assert_output "${nonce}"

  run kubehz::claim --nonce - < /dev/null
  assert_failure
  assert_output --partial "no claim nonce on stdin (--nonce - reads one line)"
}

@test "claim: a missing agent ConfigMap errors with deploy guidance" {
  _stub_kubectl
  export STUB_CM_MISSING=1
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"

  run kubehz::claim --nonce "khzn_batsPlacedNonce_43charsBase64urlValue000"
  assert_failure
  assert_output --partial "configmap/kubehz-agent-state not found in kubehz-system"
  assert_output --partial "Deploy the heartbeat agent"
  # An agent that an older lo deployed has no kubehz-agent-state.
  assert_output --partial "run 'lo kubehz deploy' again for an agent that an older lo deployed"
  # No patch without the ConfigMap.
  run grep -c "patch configmap" "${KUBECTL_LOG}"
  assert_output "0"
}

# ── re-enroll: happy path ────────────────────────────────

@test "re-enroll: hashes the in-cluster token, resolves the id by domain, reports rotated" {
  _stub_config
  _stub_kubectl
  _stub_curl
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"

  export domain="test.kubehz.dev" DOMAIN_NAME="test.kubehz.dev"
  export KUBEHZ_TOKEN="khzt_bats"

  run kubehz::re-enroll
  assert_success
  assert_output --partial "agent token re-enrolled for test.kubehz.dev (cl-123)"
  assert_output --partial "heartbeats resume"
  # The token plaintext never surfaces.
  refute_output --partial "khz_agt_bats"

  # The POSTed hash is the sha256 (lowercase hex) of the in-cluster token.
  local expect
  expect=$(printf %s "khz_agt_bats" | sha256sum | cut -d' ' -f1)
  run command jq -r '.agentTokenHash' "${CURL_BODY_OUT}"
  assert_output "${expect}"
}

@test "re-enroll: an already-live token reports no rotation (idempotent)" {
  _stub_config
  _stub_kubectl
  _stub_curl
  export STUB_AT_BODY='{"rotated":false,"clusterId":"cl-123"}'
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"

  export domain="test.kubehz.dev" DOMAIN_NAME="test.kubehz.dev"
  export KUBEHZ_TOKEN="khzt_bats"

  run kubehz::re-enroll
  assert_success
  assert_output --partial "already the live one"
  refute_output --partial "re-enrolled for"
}

# ── re-enroll: honest failure reporting ──────────────────

@test "re-enroll: a 409 AGENT_TOKEN_CONFLICT surfaces the code and fails" {
  _stub_config
  _stub_kubectl
  _stub_curl
  export STUB_AT_CODE="409"
  export STUB_AT_BODY='{"statusCode":409,"data":{"code":"AGENT_TOKEN_CONFLICT","message":"That agent token is already registered"}}'
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"

  export domain="test.kubehz.dev" DOMAIN_NAME="test.kubehz.dev"
  export KUBEHZ_TOKEN="khzt_bats"

  run kubehz::re-enroll
  assert_failure
  assert_output --partial "HTTP 409"
  assert_output --partial "AGENT_TOKEN_CONFLICT"
}

@test "re-enroll: requires KUBEHZ_TOKEN" {
  _stub_config
  _stub_kubectl
  _stub_curl
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"

  export domain="test.kubehz.dev" DOMAIN_NAME="test.kubehz.dev"
  unset KUBEHZ_TOKEN

  run kubehz::re-enroll
  assert_failure
  assert_output --partial "KUBEHZ_TOKEN is required"
  assert_output --partial "an API token with the read scope and the clusters:write scope"
}

@test "re-enroll: a missing in-cluster Secret errors with agent guidance" {
  _stub_config
  _stub_kubectl
  _stub_curl
  export STUB_SECRET_MISSING=1
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"

  export domain="test.kubehz.dev" DOMAIN_NAME="test.kubehz.dev"
  export KUBEHZ_TOKEN="khzt_bats"

  run kubehz::re-enroll
  assert_failure
  assert_output --partial "no agent-token"
}

@test "re-enroll: refuses a plain-HTTP apiUrl before any network call" {
  _stub_config
  _stub_kubectl
  export STUB_API_URL="http://api.kubehz.dev"
  curl() { echo "curl should not run over plain HTTP" >&2; return 99; }
  export -f curl
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"

  export domain="test.kubehz.dev" DOMAIN_NAME="test.kubehz.dev"
  export KUBEHZ_TOKEN="khzt_bats"

  run kubehz::re-enroll
  assert_failure
  assert_output --partial "must use HTTPS"
}

# The warning of assess and re-enroll for more than one cluster of the
# domain: they use the oldest, as the server does.
_several_list='{"data":[
  {"id":"cl-new","domain":"test.kubehz.dev","createdAt":"2026-02-01T00:00:00Z"},
  {"id":"cl-old","domain":"test.kubehz.dev","createdAt":"2026-01-01T00:00:00Z"}]}'
_oldest_warn='[warn] kubehz: your account has 2 clusters for test.kubehz.dev. lo uses the oldest, cl-old.
  The server binds the agent to the oldest active cluster of a domain.
  - cluster cl-old
  - cluster cl-new'

@test "re-enroll: several clusters of the domain: warns and uses the oldest" {
  _stub_config
  _stub_kubectl
  _stub_curl
  export STUB_LIST_BODY="${_several_list}"
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"

  export domain="test.kubehz.dev" DOMAIN_NAME="test.kubehz.dev"
  export KUBEHZ_TOKEN="khzt_bats"

  run kubehz::re-enroll
  assert_success
  assert_output --partial "${_oldest_warn}"
  assert_output --partial "agent token re-enrolled for test.kubehz.dev (cl-old)"
}

# kubehz::assess starts with the two trace lines of utils/keysonly.sh:
# under a caller's trace, and under a caller's functrace or errtrace with a
# trap that turns tracing on again (assert_no_trace_leak), the list read
# and the assessment read show no bearer.
@test "trace: assess under a caller's trace or trap shows no token" {
  _stub_config
  export ASSESS_LOG="${BATS_TEST_TMPDIR}/assess"
  : > "${ASSESS_LOG}"
  curl() {
    local url="${*: -1}" cfg=""
    [[ " $* " != *" -K - "* ]] || cfg="$(cat)"
    # The bearer of the test: curl gets no KUBEHZ_TOKEN in its environment.
    [[ "${cfg}" != *"Bearer khzt_${canary}"* ]] || printf 'bearer %s\n' "${url}" >> "${ASSESS_LOG}"
    case "${url}" in
      */assessment) printf '%s\n\n200' '{"data":{"assessment":null}}' ;;
      *) printf '%s\n\n200' '{"data":[{"id":"cl-old","domain":"test.kubehz.dev","createdAt":"2026-01-01T00:00:00Z"}]}' ;;
    esac
  }
  export -f curl
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"
  local canary="assess_trace_canary_c4e8"
  export domain="test.kubehz.dev" DOMAIN_NAME="test.kubehz.dev" KUBEHZ_TOKEN="khzt_${canary}"
  _assess_run() { echo run >> "${ASSESS_LOG}"; kubehz::assess; echo end >> "${ASSESS_LOG}"; }
  assert_no_trace_leak "${canary}" _assess_run
  ! grep -rqF -- "${canary}" "${BATS_TEST_TMPDIR}"/trace.* || fail "a file of the trace runs holds the token"
  # The bearer was in flight in each run: the list read and the assessment.
  assert_equal "$(trace_run_counts "${ASSESS_LOG}" '^bearer https://api[.]kubehz[.]dev/api/clusters/cl-old/assessment$')" "1 1 1 1 1 0"
  assert_equal "$(trace_run_counts "${ASSESS_LOG}" '^bearer https://api[.]kubehz[.]dev/api/clusters[?]')" "1 1 1 1 1 0"
}

@test "assess: several clusters of the domain: warns and uses the oldest; a bad oldest id stops" {
  _stub_config
  export ASSESS_LOG="${BATS_TEST_TMPDIR}/assess"
  curl() {
    local url="${*: -1}"
    case "${url}" in
      */assessment) printf '%s\n' "${url}" >> "${ASSESS_LOG}"; printf '%s\n\n200' '{"data":{"assessment":null}}' ;;
      *) printf '%s\n\n200' "${STUB_LIST_BODY}" ;;
    esac
  }
  export -f curl
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"

  export domain="test.kubehz.dev" DOMAIN_NAME="test.kubehz.dev"
  export KUBEHZ_TOKEN="khzt_bats"

  STUB_LIST_BODY="${_several_list}" run kubehz::assess
  assert_success
  assert_output --partial "${_oldest_warn}"
  run cat "${ASSESS_LOG}"
  assert_output "https://api.kubehz.dev/api/clusters/cl-old/assessment"

  rm -- "${ASSESS_LOG}"
  STUB_LIST_BODY='{"data":[
    {"id":"cl-new","domain":"test.kubehz.dev","createdAt":"2026-02-01T00:00:00Z"},
    {"id":"A1","domain":"test.kubehz.dev","createdAt":"2026-01-01T00:00:00Z"}]}' run kubehz::assess
  assert_failure
  assert_output --partial "no cluster found for test.kubehz.dev"
  refute_output --partial "lo uses the oldest"
  [ ! -e "${ASSESS_LOG}" ]
}

@test "re-enroll: an unresolvable cluster id fails with registry guidance" {
  _stub_config
  _stub_kubectl
  curl() { printf '%s' '{"data":[]}'; if [[ " $* " == *'%header{location}'* ]]; then printf '\n\n200'; elif [[ " $* " == *'%{http_code}'* ]]; then printf '\n200'; fi; }
  export -f curl
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"

  export domain="test.kubehz.dev" DOMAIN_NAME="test.kubehz.dev"
  export KUBEHZ_TOKEN="khzt_bats"

  run kubehz::re-enroll
  assert_failure
  assert_output --partial "no cluster found for test.kubehz.dev"
  refute_output --partial "was refused"
}

# The lookup of re-enroll reads the registry, so a token with clusters:write
# alone stops there, before the POST, with the code and the message of the
# api and the help that names both scopes.
@test "re-enroll: a refused lookup prints the code and the message of the api" {
  _stub_config
  _stub_kubectl
  _stub_curl
  export STUB_LIST_CODE="403"
  export STUB_LIST_BODY='{"statusCode":403,"data":{"code":"TOKEN_SCOPE_MISSING","message":"This API token does not have the read scope"}}'
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"

  export domain="test.kubehz.dev" DOMAIN_NAME="test.kubehz.dev"
  export KUBEHZ_TOKEN="khzt_bats"

  bats_require_minimum_version 1.5.0
  run --separate-stderr kubehz::re-enroll
  assert_failure
  # The refusal and the help on stderr, nothing on stdout.
  [[ -z "${output}" ]]
  [[ "${stderr}" == "[error] kubehz: the cluster lookup for test.kubehz.dev was refused (HTTP 403 TOKEN_SCOPE_MISSING): This API token does not have the read scope
  re-enroll needs an API token of the owning tenant in KUBEHZ_TOKEN: the read scope for the lookup and the clusters:write scope for the rotation. An agent key cannot rotate the agent token." ]]
  [ ! -e "${CURL_BODY_OUT}" ]
}

@test "re-enroll: a lookup refused with no problem body prints the status alone" {
  _stub_config
  _stub_kubectl
  _stub_curl
  export STUB_LIST_CODE="500"
  export STUB_LIST_BODY='upstream failed'
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"

  export domain="test.kubehz.dev" DOMAIN_NAME="test.kubehz.dev"
  export KUBEHZ_TOKEN="khzt_bats"

  run kubehz::re-enroll
  assert_failure
  assert_output --partial "the cluster lookup for test.kubehz.dev was refused (HTTP 500)"
  refute_output --partial "upstream failed"
  refute_output --partial "the read scope for the lookup and the clusters:write scope for the rotation"
  # The lookup stops re-enroll: no rotation.
  [ ! -e "${CURL_BODY_OUT}" ]
}

@test "re-enroll: a 403 of the rotation names both scopes" {
  _stub_config
  _stub_kubectl
  _stub_curl
  export STUB_AT_CODE="403"
  export STUB_AT_BODY='{"statusCode":403,"data":{"code":"TOKEN_SCOPE_MISSING","message":"This API token does not have the clusters:write scope"}}'
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"

  export domain="test.kubehz.dev" DOMAIN_NAME="test.kubehz.dev"
  export KUBEHZ_TOKEN="khzt_bats"

  bats_require_minimum_version 1.5.0
  run --separate-stderr kubehz::re-enroll
  assert_failure
  # The refusal and the help on stderr, nothing on stdout.
  [[ -z "${output}" ]]
  [[ "${stderr}" == "[error] kubehz: re-enroll refused (HTTP 403 TOKEN_SCOPE_MISSING): This API token does not have the clusters:write scope
  re-enroll needs an API token of the owning tenant in KUBEHZ_TOKEN: the read scope for the lookup and the clusters:write scope for the rotation. An agent key cannot rotate the agent token." ]]
}

@test "re-enroll: the code and the message of a refusal are server strings" {
  _stub_config
  _stub_kubectl
  _stub_curl
  export STUB_AT_CODE="409"
  export STUB_AT_BODY='{"statusCode":409,"data":{"code":"not a code","message":"\u001b[2Jcleared"}}'
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"

  export domain="test.kubehz.dev" DOMAIN_NAME="test.kubehz.dev"
  export KUBEHZ_TOKEN="khzt_bats"

  run kubehz::re-enroll
  assert_failure
  assert_output --partial "re-enroll refused (HTTP 409): [2Jcleared"
  refute_output --partial "not a code"
  refute_output --partial $'\e'
  refute_output --partial "the read scope for the lookup and the clusters:write scope for the rotation"
}

# The refusals of re-enroll as the Go twin prints them
# (TestReEnrollRefusalLines): one [error] line on stderr, the help of a 403
# on the next stderr line, nothing on stdout. The message prints on one
# line, with no unshown characters, clipped at 256 characters, so it cannot
# print a line such as "[info] kubehz: agent token re-enrolled" of its own.
_re_enroll_run() {
  export domain="test.kubehz.dev" DOMAIN_NAME="test.kubehz.dev"
  export KUBEHZ_TOKEN="khzt_bats"
  run --separate-stderr kubehz::re-enroll
}

# The JSON of a forged line: an OSC title, a BEL, CR and LF, then a line
# of lo, and 300 x after it.
_forged_message() {
  printf '%s' 'Te\u001b]0;x\u0007a\r\n[info] kubehz: agent token re-enrolled '
  printf 'x%.0s' {1..300}
}

# What lo prints of it: the CR and the LF are spaces, the OSC introducer
# and the BEL are gone, and the clip keeps 256 characters, then one ellipsis.
_forged_shown() {
  local shown="Te]0;xa  [info] kubehz: agent token re-enrolled " pad
  pad=$(printf 'x%.0s' {1..300})
  printf '%s%s' "${shown}" "${pad:0:$(( 256 - ${#shown} ))}"
  printf '\xe2\x80\xa6'
}

@test "re-enroll: a refused lookup prints server strings on one line, scrubbed and clipped" {
  bats_require_minimum_version 1.5.0
  _stub_config
  _stub_kubectl
  _stub_curl
  export STUB_LIST_CODE="418"
  STUB_LIST_BODY='{"statusCode":418,"data":{"code":"not a code","message":"'"$(_forged_message)"'"}}'
  export STUB_LIST_BODY
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"

  _re_enroll_run
  assert_failure
  [[ -z "${output}" ]]
  [[ "${stderr}" == "[error] kubehz: the cluster lookup for test.kubehz.dev was refused (HTTP 418): $(_forged_shown)" ]]
  [ ! -e "${CURL_BODY_OUT}" ]
}

@test "re-enroll: a refused lookup reads the code and the message outside .data" {
  bats_require_minimum_version 1.5.0
  _stub_config
  _stub_kubectl
  _stub_curl
  export STUB_LIST_CODE="401"
  export STUB_LIST_BODY='{"statusCode":401,"code":"UNAUTHORIZED","message":"Invalid or expired API token"}'
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"

  _re_enroll_run
  assert_failure
  [[ -z "${output}" ]]
  [[ "${stderr}" == "[error] kubehz: the cluster lookup for test.kubehz.dev was refused (HTTP 401 UNAUTHORIZED): Invalid or expired API token" ]]
}

@test "re-enroll: a refused lookup takes only a string message and a code without a line break" {
  bats_require_minimum_version 1.5.0
  _stub_config
  _stub_kubectl
  _stub_curl
  export STUB_LIST_CODE="400"
  export STUB_LIST_BODY='{"statusCode":400,"data":"oops","code":"BAD_REQUEST","message":{"a":1}}'
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"

  _re_enroll_run
  assert_failure
  [[ "${stderr}" == "[error] kubehz: the cluster lookup for test.kubehz.dev was refused (HTTP 400 BAD_REQUEST)" ]]

  export STUB_LIST_BODY='{"statusCode":400,"data":{"code":"BAD_REQUEST\n","message":"slug:\ninvalid"}}'
  _re_enroll_run
  assert_failure
  [[ "${stderr}" == "[error] kubehz: the cluster lookup for test.kubehz.dev was refused (HTTP 400): slug: invalid" ]]
}

@test "re-enroll: a refused lookup reads only the first JSON value of the answer" {
  bats_require_minimum_version 1.5.0
  _stub_config
  _stub_kubectl
  _stub_curl
  export STUB_LIST_CODE="409"
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"

  # A second value cannot print a line of its own, or put its code first.
  export STUB_LIST_BODY='{"message":"a"}{"message":"[info] kubehz: agent token re-enrolled"}'
  _re_enroll_run
  assert_failure
  [[ -z "${output}" ]]
  [[ "${stderr}" == "[error] kubehz: the cluster lookup for test.kubehz.dev was refused (HTTP 409): a" ]]

  export STUB_LIST_BODY='{"statusCode":409,"data":{"code":"FIRST","message":"a"}}{"data":{"code":"SECOND","message":"b"}}'
  _re_enroll_run
  assert_failure
  [[ "${stderr}" == "[error] kubehz: the cluster lookup for test.kubehz.dev was refused (HTTP 409 FIRST): a" ]]

  # Text after the first value is not read, as in Go.
  export STUB_LIST_BODY='{"statusCode":409,"data":{"code":"CONFLICT","message":"taken"}} trailing text'
  _re_enroll_run
  assert_failure
  [[ "${stderr}" == "[error] kubehz: the cluster lookup for test.kubehz.dev was refused (HTTP 409 CONFLICT): taken" ]]
  [ ! -e "${CURL_BODY_OUT}" ]
}

@test "problem_code: a code with a letter outside A to Z is no code, also in a UTF-8 locale" {
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"
  local loc e=$'\xc3\x89'
  loc=$(locale -a 2>/dev/null | grep -i -m1 -E '^en_US\.utf-?8$') || skip "no en_US UTF-8 locale"
  # The control: in that locale, a bash pattern [A-Z] matches the letter.
  # Without the match, the test cannot tell the locales apart.
  ( export LC_ALL="${loc}"; [[ "${e}" =~ ^[A-Z]$ ]] ) || skip "[A-Z] does not match an accented letter in ${loc}"
  export LC_ALL="${loc}"
  run kubehz::problem_code <<< '{"code":"\u00c9RROR"}'
  assert_success
  [[ -z "${output}" ]]
  run kubehz::problem_code <<< '{"code":"ERROR"}'
  assert_success
  assert_output "ERROR"
}

# kubehz::problem_code sets LC_ALL=C for its check. A readonly LC_ALL of
# the caller stops that local, and [A-Z] would then follow the locale of
# the caller: the function fails and prints no code.
@test "problem_code: a readonly LC_ALL of the caller gives no code" {
  bats_require_minimum_version 1.5.0
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"
  run --separate-stderr kubehz::problem_code <<< '{"code":"ERROR"}'
  assert_success
  assert_output "ERROR"
  _readonly_lc_all() { export LC_ALL=C.UTF-8; readonly LC_ALL; "$@"; }
  run --separate-stderr _readonly_lc_all kubehz::problem_code <<< '{"code":"ERROR"}'
  assert_failure 1
  assert_equal "${output}" ""
}

# jq reads past a UTF-8 byte order mark at the start of its input, and the
# Go decoder does not: such a reply is no JSON, so the problem readers take
# no code, no message and no help from it. Go twin: parseJSON.
@test "problem_code, problem_message and problem_help: a reply that starts with a byte order mark is no JSON" {
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"
  local body='{"data":{"code":"AT_CAPACITY","message":"full","help":"try later"}}' bom=$'\xef\xbb\xbf'
  assert_equal "$(printf '%s\n' "${body}" | kubehz::problem_code)" "AT_CAPACITY"
  assert_equal "$(printf '%s\n' "${body}" | kubehz::problem_message)" "full"
  assert_equal "$(printf '%s\n' "${body}" | kubehz::problem_help)" "try later"
  assert_equal "$(printf '%s\n' "${bom}${body}" | kubehz::problem_code)" ""
  assert_equal "$(printf '%s\n' "${bom}${body}" | kubehz::problem_message)" ""
  assert_equal "$(printf '%s\n' "${bom}${body}" | kubehz::problem_help)" ""
}

@test "re-enroll: a refused rotation prints server strings on one line, scrubbed and clipped" {
  bats_require_minimum_version 1.5.0
  _stub_config
  _stub_kubectl
  _stub_curl
  export STUB_AT_CODE="409"
  STUB_AT_BODY='{"statusCode":409,"code":"AGENT_TOKEN_CONFLICT","message":"'"$(_forged_message)"'"}'
  export STUB_AT_BODY
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"

  _re_enroll_run
  assert_failure
  [[ -z "${output}" ]]
  [[ "${stderr}" == "[error] kubehz: re-enroll refused (HTTP 409 AGENT_TOKEN_CONFLICT): $(_forged_shown)" ]]
}

# re-enroll and the names of the caller.
# re-enroll declares each name that holds the agent token, its hash, or a
# value of the lookup or of the answer with local +x +i at its start. So an
# exported name of the caller gives a child (jq, curl) no value of the
# command, and a readonly name stops the command before the token read and
# before any request.

# _re_enroll_child_hits <grep -e args...>: the count of the lines of the
# child environments that match. The STUB_AT_* lines of the stub are left
# out: the test exports the answer for the curl stub.
_re_enroll_child_hits() {
  grep -v -E '^STUB_AT_' "${CHILD_ENV}" | grep -c -F "$@" || true
}

@test "re-enroll: the status and the answer reach no child, also with exported names of the caller" {
  bats_require_minimum_version 1.5.0
  _stub_config
  _stub_kubectl
  _stub_curl
  export CHILD_ENV="${BATS_TEST_TMPDIR}/child.env"
  jq() { env >> "${CHILD_ENV}"; command jq "$@"; }
  export -f jq
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"
  export http_code=caller-code body=caller-body response=caller-response cluster_id=caller-id
  export code=caller-code msg=caller-msg rotated=caller-rotated

  # A rotation: jq reads .rotated after the status is set.
  rm -f -- "${CHILD_ENV}"
  export STUB_AT_CODE="200" STUB_AT_BODY='{"rotated":true,"clusterId":"cl-123","note":"answer-canary"}'
  _re_enroll_run
  assert_success
  [ -s "${CHILD_ENV}" ]
  assert_equal "$(_re_enroll_child_hits -e answer-canary -e 'http_code=200' -e 'cluster_id=cl-123')" "0"

  # A refused rotation: the problem readers run after the status is set.
  rm -f -- "${CHILD_ENV}"
  export STUB_AT_CODE="409" STUB_AT_BODY='{"statusCode":409,"data":{"code":"AGENT_TOKEN_CONFLICT","message":"refusal-canary"}}'
  _re_enroll_run
  assert_failure 1
  [ -s "${CHILD_ENV}" ]
  assert_equal "$(_re_enroll_child_hits -e refusal-canary -e AGENT_TOKEN_CONFLICT -e 'http_code=409' -e 'cluster_id=cl-123')" "0"
}

# _re_enroll_readonly <name>: re-enroll under a readonly global <name> of
# the caller.
_re_enroll_readonly() {
  declare -gr "${1}=caller-value"
  kubehz::re-enroll
}

@test "re-enroll: a readonly name of the caller stops it with a refusal line before the token read and any request" {
  bats_require_minimum_version 1.5.0
  _stub_config
  _stub_kubectl
  export CURL_CALLED="${BATS_TEST_TMPDIR}/curl.called"
  curl() { : > "${CURL_CALLED}"; }
  export -f curl
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"
  export domain="test.kubehz.dev" DOMAIN_NAME="test.kubehz.dev" KUBEHZ_TOKEN="khzt_bats"

  local name
  for name in http_code cluster_id refused_msg code msg rotated; do
    rm -f -- "${KUBECTL_LOG}" "${CURL_CALLED}"
    run --separate-stderr _re_enroll_readonly "${name}"
    assert_failure 1
    assert_equal "${output}" ""
    # bash names the variable first, then the command prints its refusal.
    assert_equal "${#stderr_lines[@]}" 2
    [[ "${stderr_lines[0]}" == *"local: ${name}: readonly variable" ]]
    assert_equal "${stderr_lines[1]}" "[error] kubehz::re-enroll: a local cannot be declared (a readonly name)"
    [ ! -e "${KUBECTL_LOG}" ]
    [ ! -e "${CURL_CALLED}" ]
  done
}

# The lookup of assess and of re-enroll follows no redirect: each stops
# after the refusal with no line of its own, and sends no later request.
# The assessment read refuses its own redirect too. The Go twin:
# TestTheClusterLookupRefusesARedirect.
@test "assess and re-enroll: a redirect of the lookup or of the assessment is refused, with no line of their own" {
  bats_require_minimum_version 1.5.0
  _stub_config
  _stub_kubectl
  export CALLS="${BATS_TEST_TMPDIR}/calls"
  : > "${CALLS}"
  # The list replies with a redirect (and a body with a code, which adds
  # nothing); each other request fails as curl does when it cannot connect.
  curl() {
    printf '%s\n' "$*" >> "${CALLS}"
    [[ "$*" == *"/api/clusters?perPage=500"* ]] || return 7
    printf '%s\n%s\n302' '{"ok":false,"data":{"code":"TOKEN_SCOPE_MISSING","message":"m"}}' 'https://other.example/moved'
  }
  export -f curl
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"
  export domain="test.kubehz.dev" DOMAIN_NAME="test.kubehz.dev" KUBEHZ_TOKEN="khzt_bats"
  local want="[error] kubehz: the api replied to GET /api/clusters with HTTP 302, a redirect to other.example.
  lo follows no redirect on a call to the api. Set spec.kubehz.apiUrl to the address that replies without a redirect."
  run --separate-stderr kubehz::assess
  assert_failure
  assert_equal "${stderr}" "${want}"
  run grep -c -e '/assessment' "${CALLS}"
  assert_output 0
  : > "${CALLS}"
  run --separate-stderr kubehz::re-enroll
  assert_failure
  assert_equal "${stderr}" "${want}"
  run grep -c -e '/agent-token' "${CALLS}"
  assert_output 0
  # The assessment read: the list has the cluster, the read replies with a
  # redirect.
  curl() {
    case "$*" in
      *"/api/clusters?perPage=500"*) printf '%s\n\n200' '{"data":[{"id":"cl-old","domain":"test.kubehz.dev"}]}' ;;
      *"/assessment"*) printf '\n%s\n302' 'https://other.example/moved' ;;
      *) return 7 ;;
    esac
  }
  export -f curl
  run --separate-stderr kubehz::assess
  assert_failure
  assert_equal "${stderr}" "[error] kubehz: the api replied to GET /api/clusters/cl-old/assessment with HTTP 302, a redirect to other.example.
  lo follows no redirect on a call to the api. Set spec.kubehz.apiUrl to the address that replies without a redirect."
}

# The rotation of re-enroll follows no redirect: re-enroll stops after the
# refusal with no line of its own (no "re-enroll refused", no scope help).
# The Go twin: TestTheRotationAndTheDeleteRefuseARedirect.
@test "re-enroll: a redirect of the rotation is refused, with no line of its own" {
  bats_require_minimum_version 1.5.0
  _stub_config
  _stub_kubectl
  curl() {
    case "$*" in
      *"/agent-token"*)
        printf '%s\n%s\n302' '{"ok":false,"data":{"code":"TOKEN_SCOPE_MISSING","message":"m"}}' 'https://other.example/moved' ;;
      *) printf '%s\n\n200' '{"data":[{"id":"cl-999","domain":"other.kubehz.dev"},{"id":"cl-123","domain":"test.kubehz.dev"}]}' ;;
    esac
  }
  export -f curl
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"
  export domain="test.kubehz.dev" DOMAIN_NAME="test.kubehz.dev" KUBEHZ_TOKEN="khzt_bats"
  run --separate-stderr kubehz::re-enroll
  assert_failure
  assert_equal "${stderr}" "[error] kubehz: the api replied to POST /api/clusters/cl-123/agent-token with HTTP 302, a redirect to other.example.
  lo follows no redirect on a call to the api. Set spec.kubehz.apiUrl to the address that replies without a redirect."
  assert_output ""
}
