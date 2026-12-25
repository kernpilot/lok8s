#!/usr/bin/env bats
# credentials_argv_test.bats — no credential reaches a command line.
#
# Every local user can read the argv of a process (ps, /proc/<pid>/cmdline),
# and audit tools store it. Each site that sends a credential runs here with
# sentinel values and spy executables for the tools that get a credential
# (curl, jq, kubectl, yq, hcloud) and for the tools that a filter or a
# redaction step could hand one to (sed, awk, grep, tr, base64, openssl,
# env, xargs and more: ARGV_SPY_TOOLS in tests/lib/argv_sentinels.bash).
# Each test checks two things:
#   - no sentinel is in any recorded argv (assert_argv_clean);
#   - the credential still reached the request: the curl config, the body
#     or the env file, which the spies read the way the real tools do
#     (tests/lib/curl_capture.sh). REQ_LOG holds what they read.
# The agent CronJob script has the same checks in
# kubehz_agent_secret_test.bats and kubehz_heartbeat_test.bats.

setup() {
  load "../test_helper"
  setup_tmpdir

  import() { :; }
  export -f import
  # argsh `:args` stub (the kubehz_claim_test.bats pattern): `--name value`
  # pairs become variables.
  :args() {
    shift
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

  source "${_PROJECT_ROOT}/.lok8s/utils/verbose.sh"
  source "${_PROJECT_ROOT}/.lok8s/utils/http.sh"
  source "${_PROJECT_ROOT}/tests/lib/curl_capture.sh"
  source "${_PROJECT_ROOT}/tests/lib/argv_sentinels.bash"

  export PATH_BASE="${BATS_TEST_TMPDIR}"
  export PATH_CLUSTERS="${BATS_TEST_TMPDIR}/clusters"
  export REQ_LOG="${BATS_TEST_TMPDIR}/req.log"
  : > "${REQ_LOG}"
  mkdir -p "${PATH_CLUSTERS}/d.example"

  # One sentinel for each credential. The Robot password holds a quote
  # and a backslash, so the tests also cover the config quoting.
  export HCLOUD_TOKEN="hcloud-SENTINEL-1a2b"
  export KUBEHZ_TOKEN="khzt_SENTINEL_3c4d"
  export HROBOT_USER="robot-user-5e6f"
  export HROBOT_PASSWORD='robot-pw-SENTINEL-7g8h"\x'
  export KKP_TOKEN="kkp-SENTINEL-9i0j"
  export AWS_ACCESS_KEY_ID="AKIASENTINEL1K2L"
  export AWS_SECRET_ACCESS_KEY="aws-secret-SENTINEL/3m4n"
  export AGENT_TOKEN_IN_CLUSTER="khz_agt_SENTINEL_5o6p"
  ACCESS_TOKEN="access-SENTINEL-7q8r"
  SENTINELS=(hcloud-SENTINEL-1a2b khzt_SENTINEL_3c4d robot-user-5e6f robot-pw-SENTINEL-7g8h kkp-SENTINEL-9i0j
    AKIASENTINEL1K2L aws-secret-SENTINEL khz_agt_SENTINEL_5o6p access-SENTINEL-7q8r)
  # The hash of the agent token, which re-enroll sends: a value that comes
  # from a credential is one too (before the spies: sha256sum and cut).
  AGENT_TOKEN_HASH=$(printf '%s' "${AGENT_TOKEN_IN_CLUSTER}" | sha256sum | cut -d' ' -f1)
  SENTINELS+=("${AGENT_TOKEN_HASH}")

  # The real curl, for the test that runs one (resolved before the spies).
  REAL_CURL=$(command -v curl || true)
  export -f curl_respond kubectl_respond hcloud_respond
  argv_spy "${ARGV_SPY_TOOLS[@]}"
}

teardown() {
  teardown_tmpdir
}

# curl_respond: the answers of the kubehz api, Hetzner Cloud, Robot and
# KKP. Each request goes to REQ_LOG as one line: the method, the URL, the
# user, the headers and the body (a line break as \n).
curl_respond() {
  ARGV_LOG="" curl_capture "$@"
  local headers="${CURL_HEADERS%$'\n'}"
  printf '%s %s | user=%s | headers=%s | body=%s\n' "${CURL_METHOD:-GET}" "${CURL_URL}" \
    "${CURL_USER}" "${headers//$'\n'/; }" "${CURL_BODY//$'\n'/\\n}" >> "${REQ_LOG}"
  local out='{"ok":true}' code=200
  case "${CURL_URL}" in
    */server) out='[{"server":{"server_name":"worker-0","server_number":12345,"server_ip":"203.0.113.10"}}]' ;;
    */key) out='[{"key":{"fingerprint":"de:ad:be:ef"}}]' ;;
    */api/clusters/register)
      out='{"id":"cl-1","registered":true,"claimed":true,"claimKey":{"publicKey":"ssh-ed25519 AAAA k","fingerprint":"aa:bb","name":"kubehz-claim-d.example"}}' ;;
    # The claim key of d.example (lok8s.dev/kubehz-claim: the first 32 hex
    # characters of the domain's SHA-256): register replaces it, deregister
    # deletes it.
    */v1/ssh_keys\?name=*) out='{"ssh_keys":[{"id":7,"labels":{"lok8s.dev/kubehz-claim":"4832b62ed035fb411ffefd346ab61e77"}}]}' ;;
    */api/credentials) out='{"data":{"validation":{"writable":true}}}' ;;
    # A hosted create reads the list first, with the domain filter. With
    # CREATED_MARK set, the list shows no cluster until the create made
    # that file.
    */api/clusters\?perPage=500 | */api/clusters\?perPage=500\&domain=d.example)
      if [[ -n "${CREATED_MARK:-}" && ! -e "${CREATED_MARK}" ]]; then
        out='{"ok":true,"data":[]}'
      else
        out='{"ok":true,"data":[{"id":"cl-1","domain":"d.example","createdAt":"2026-01-01T00:00:00Z","status":"active","connected":true}]}'
      fi ;;
    */api/clusters)
      out='{"id":"cl-1"}'; code=201
      [[ -z "${CREATED_MARK:-}" ]] || : > "${CREATED_MARK}" ;;
    */kubeconfig) out='apiVersion: v1' ;;
    */agent-token) out='{"rotated":true,"clusterId":"cl-1"}' ;;
    */assessment) out='{"data":{}}' ;;
    */api/clusters/cl-1) out='{"data":{"status":"Running"}}' ;;
    # The node join mint: the test sets the join line.
    */nodes/join-token) out="${JOIN_MINT_BODY}"; code=201 ;;
  esac
  printf '%s' "${out}"
  # kubehz::api_call reads an empty Location line before the status (its
  # -w); the other calls read the status alone.
  if [[ " $* " == *'%header{location}'* ]]; then
    printf '\n\n%s' "${code}"
  elif [[ " $* " == *'%{http_code}'* ]]; then
    printf '\n%s' "${code}"
  fi
  return 0
}

# kubectl_respond: the env file of --from-env-file=/dev/stdin goes to
# REQ_LOG; the agent Secret of the cluster answers AGENT_TOKEN_IN_CLUSTER.
kubectl_respond() {
  local env
  case "$*" in
    *"--from-env-file=/dev/stdin"*)
      env=$(cat)
      printf 'env-file: %s\n' "${env//$'\n'/;}" >> "${REQ_LOG}"
      printf 'kind: Secret\n'
      ;;
    "apply "*) cat > /dev/null ;;
    *"patch configmap kubehz-agent-state --type merge --patch-file /dev/stdin")
      printf 'patch: %s\n' "$(cat)" >> "${REQ_LOG}"
      ;;
    *"get secret kubehz-agent"*) printf '%s' "${AGENT_TOKEN_IN_CLUSTER}" | base64 | tr -d '\n' ;;
  esac
  return 0
}

# hcloud_respond: the hcloud CLI reads HCLOUD_TOKEN from the environment.
hcloud_respond() {
  case "$1 $2" in
    "server list") echo '[{"name":"cp-0","status":"running","public_net":{"ipv4":{"ip":"192.0.2.10"}},"private_net":[{"ip":"10.0.0.3"}],"labels":{"lok8s.dev/cluster":"test-cluster","lok8s.dev/role":"control-plane","lok8s.dev/group":"cp"}}]' ;;
    "load-balancer list" | "network list") echo '[]' ;;
  esac
  return 0
}

# req_count <fixed text>: how many requests in REQ_LOG hold the text. The
# grep runs with ARGV_LOG empty: its pattern can hold a sentinel.
req_count() { ARGV_LOG="" grep -cF -- "${1}" "${REQ_LOG}" || true; }

# _cluster_yaml: a self-hosted registered cluster spec for d.example.
_cluster_yaml() {
  cat > "${PATH_CLUSTERS}/d.example/cluster.lok8s.yaml" <<'YAML'
kind: Lo
metadata:
  name: d
spec:
  cluster:
    domain: d.example
  kubehz:
    hosting: self
    access: registered
    apiUrl: https://api.kubehz.example
YAML
  echo "${PATH_CLUSTERS}/d.example/cluster.lok8s.yaml"
}

# ── the config writer ──

@test "http::curl_config quotes a value, escapes the data options and refuses a line break elsewhere" {
  run http::curl_config header 'Authorization: Bearer a"b\c' user 'u:p'
  assert_success
  assert_output 'header = "Authorization: Bearer a\"b\\c"
user = "u:p"'
  run http::curl_config data-raw $'{\n\t"k": "v"}\r'
  assert_output 'data-raw = "{\n\t\"k\": \"v\"}\r"'
  # A refused value gets an error and a config line that curl refuses, so
  # no request goes out without the credential.
  local bad
  for bad in $'a\nb' $'a\rb' $'a\tb' $'a\x01b'; do
    run http::curl_config header "${bad}"
    assert_failure
    assert_output --partial "a value for the curl option header holds a control character: lo sends no request"
    assert_output --partial 'proto = "-all"'
    refute_output --partial "a${bad:1:1}b"
  done
  run http::curl_config data-raw $'a\x01b'
  assert_failure
  assert_output --partial 'a value for the curl option data-raw holds a control character'
  assert_output --partial 'proto = "-all"'
}

@test "http::curl_config: curl stops on the refused line before it connects" {
  [[ -n "${REAL_CURL}" ]] || skip "no curl on this machine"
  local cfg
  cfg=$(http::curl_config header $'Authorization: Bearer tok\r' 2>/dev/null) || :
  # Port 9 (discard): a connect attempt would fail with 7. curl 8.20 refuses
  # the line (2), older versions refuse the protocol (1).
  # -q first, as in the production call: no config file of this host can
  # change the result.
  run "${REAL_CURL}" -q -sS -K <(printf '%s\n' "${cfg}") http://127.0.0.1:9/
  [[ "${status}" == 1 || "${status}" == 2 ]]
  run "${REAL_CURL}" -q -sS --proto =https -K <(printf '%s\n' "${cfg}") https://127.0.0.1:9/
  [[ "${status}" == 1 || "${status}" == 2 ]]
}

@test "a credential with a control character is refused by its name before any request" {
  # A CRLF .env file leaves a CR at the end of the value.
  export LOK8S_KUBEHZ_API_URL="https://api.kubehz.example" HCLOUD_API_BASE="https://hc.example"
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"
  local want="must not contain a control character"

  KUBEHZ_TOKEN=$'khzt_SENTINEL_3c4d\r' run kubehz::space_api GET /api/spaces
  assert_failure
  assert_output --partial "environment variable KUBEHZ_TOKEN ${want}"
  assert_output --partial "CRLF line ends"
  KUBEHZ_TOKEN=$'khzt_SENTINEL_3c4d\r' run kubehz::resolve_cluster_id d.example https://api.kubehz.example
  assert_failure
  assert_output --partial "environment variable KUBEHZ_TOKEN ${want}"
  KUBEHZ_TOKEN=$'khzt_SENTINEL_3c4d\r' run kubehz::deregister_cluster d.example "$(_cluster_yaml)"
  assert_failure
  assert_output --partial "environment variable KUBEHZ_TOKEN ${want}"
  HCLOUD_TOKEN=$'hcloud-SENTINEL-1a2b\r' run kubehz::ensure_claim_key d.example https://api.kubehz.example
  assert_failure
  assert_output --partial "environment variable HCLOUD_TOKEN ${want}"

  _robot_fixture
  # The doctor names the problem; a helper whose caller drops stderr still
  # sends nothing.
  HROBOT_PASSWORD=$'robot-pw-SENTINEL-7g8h\r' run provider::doctor "${ROBOT_DESC}"
  assert_output --partial $'warn\tHROBOT_USER or HROBOT_PASSWORD holds a control character'
  HROBOT_PASSWORD=$'robot-pw-SENTINEL-7g8h\r' run hetzner::_robot_reset 12345
  assert_failure
  HROBOT_PASSWORD=$'robot-pw-SENTINEL-7g8h\r' run hetzner::_robot_curl -f -sS "${HROBOT_API}/server"
  assert_failure
  assert_output --partial "environment variable HROBOT_PASSWORD ${want}"

  # No request went out with a refused credential: no call of the kubehz
  # api or of Robot. The deregister still retires the claim key with the
  # valid HCLOUD_TOKEN (best effort, as before).
  [ "$(req_count "api.kubehz.example")" = 0 ]
  [ "$(req_count "robot.test")" = 0 ]
  [ "$(req_count $'\r')" = 0 ]
  [ "$(req_count "https://hc.example/")" = 2 ]
}

# ── the claim nonce: a claim ticket ──

@test "kubehz claim: the nonce reaches kubectl in a merge patch on stdin, also with --nonce -" {
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"
  local nonce="khzn_SENTINEL_n0ncE_43charsBase64urlValue00"
  run kubehz::claim --nonce "${nonce}"
  assert_success
  run kubehz::claim --nonce - <<<"${nonce}"
  assert_success
  refute_output --partial "${nonce}"

  assert_argv_clean "${nonce}"
  [ "$(req_count "patch: {\"metadata\":{\"annotations\":{\"kubehz.cloud/claim-nonce\":\"${nonce}\",\"kubehz.cloud/claim-nonce-placed\":\"")" = 2 ]
}

# ── Hetzner Robot: the password can boot a server into rescue ──

# _robot_fixture: the hetzner provider with a descriptor of one cloud node
# and one bare-metal worker, at ${ROBOT_DESC}.
_robot_fixture() {
  export PATH_LOK8S="${_PROJECT_ROOT}/.lok8s" CLOUD_LOG_FILE="${BATS_TEST_TMPDIR}/hetzner.log"
  export HROBOT_API="https://robot.test"
  source "${_PROJECT_ROOT}/.lok8s/utils/template.sh"
  ssh() { return 0; }
  ssh-keygen() { printf '256 MD5:de:ad:be:ef test (ED25519)\n'; }
  export -f ssh ssh-keygen
  local cfg="${PATH_CLUSTERS}/d.example"
  mkdir -p "${cfg}/cloud-init" "${cfg}/pub"
  printf 'ssh-ed25519 AAAAtest test\n' > "${cfg}/pub/id.pub"
  : > "${BATS_TEST_TMPDIR}/id_key"
  cat > "${cfg}/hetzner.json" <<JSON
{
  "cluster_name": "test-cluster", "sshUser": "root",
  "sshPrivateKey": "${BATS_TEST_TMPDIR}/id_key", "sshPublicKey": "${cfg}/pub/id.pub",
  "cloudInit": { "path": "cloud-init", "modules": "node", "sshPubPath": "${cfg}/pub" },
  "server": [
    { "name": "cp-0", "type": "cx43", "image": "ubuntu-24.04", "#cloud.d": "node",
      "label": "lok8s.dev/cluster=test-cluster,lok8s.dev/role=control-plane" },
    { "name": "worker-0", "#cloud.root": "true", "#external-ip": "203.0.113.10",
      "#internal-ip": "10.0.1.10", "#cloud.d": "node:worker",
      "#labels": "lok8s.dev/cluster=test-cluster,lok8s.dev/role=worker" }
  ]
}
JSON
  ROBOT_DESC="${cfg}/hetzner.json"
  source "${_PROJECT_ROOT}/.lok8s/providers/hetzner/main"
}

@test "Robot: lookup, rescue, reset and doctor send the user and password in a curl config" {
  _robot_fixture
  run hetzner::_robot_server_number_by_ip 203.0.113.10
  assert_success
  assert_output 12345
  run hetzner::_robot_rescue 12345 de:ad:be:ef
  assert_success
  run hetzner::_robot_reset 12345
  assert_success
  PROVIDER_ROBOT_RESCUE_FP=de:ad:be:ef run provider::doctor "${ROBOT_DESC}"
  assert_output --partial $'ok\tRobot API reachable'
  assert_output --partial "rescue SSH key registered in Robot"

  assert_argv_clean
  # Every Robot request carried the user and the password: /server (lookup,
  # doctor), /boot/…/rescue, /reset/…, /key.
  local n
  n=$(req_count "https://robot.test/")
  (( n >= 5 ))
  [ "$(req_count "user=${HROBOT_USER}:${HROBOT_PASSWORD} ")" = "${n}" ]
  [ "$(req_count "https://robot.test/key")" -ge 1 ]
  [ "$(req_count "https://robot.test/reset/12345")" = 1 ]
}

@test "Robot: the kubeone worker naming sends the user and password in a curl config" {
  source "${_PROJECT_ROOT}/.lok8s/drivers/kubeone/config"
  local manifest="${BATS_TEST_TMPDIR}/kubeone.yaml"
  cat > "${manifest}" <<'YAML'
staticWorkers:
  hosts:
    - hostname: worker-0
      publicAddress: 203.0.113.10
YAML
  run kubeone::_name_robot_workers "${manifest}"
  assert_success

  assert_argv_clean
  [ "$(req_count "robot-ws.your-server.de")" = 2 ]
  [ "$(req_count "user=${HROBOT_USER}:${HROBOT_PASSWORD} ")" = 2 ]
  [ "$(req_count "/server/12345 | user=")" = 1 ]
}

# ── kubehz: the api bearer and the Hetzner Cloud token ──

@test "kubehz: the claim key, the direct claim and the token connect send no credential on argv" {
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"
  # The environment of each spied child too: setup exported the tokens.
  export ENV_LOG="${BATS_TEST_TMPDIR}/env.log"
  : > "${ENV_LOG}"
  kubehz::get_ssh_fingerprint() { echo "lo:d.example"; }
  export HCLOUD_API_BASE="https://hc.example"

  run kubehz::ensure_claim_key d.example https://api.kubehz.example
  assert_success
  LOK8S_KUBEHZ_CONNECT_TOKEN=true run kubehz::direct_claim d.example "$(_cluster_yaml)" https://api.kubehz.example
  assert_success
  assert_output --partial "provisioning is enabled"

  assert_argv_clean
  # The three Hetzner Cloud calls of the claim key: list, delete, upload.
  [ "$(req_count "https://hc.example/")" = 3 ]
  [ "$(req_count "Authorization: Bearer ${HCLOUD_TOKEN} |")" = 3 ]
  [ "$(req_count "POST https://api.kubehz.example/api/clusters/register | user= | headers=Content-Type: application/json; Authorization: Bearer ${KUBEHZ_TOKEN} |")" = 1 ]
  [ "$(req_count "POST https://api.kubehz.example/api/credentials | user= | headers=Content-Type: application/json; Authorization: Bearer ${KUBEHZ_TOKEN} |")" = 1 ]
  # The token is in the body of the connect (compact JSON), in the curl
  # config.
  [ "$(req_count "\"value\":\"${HCLOUD_TOKEN}\"")" = 1 ]
  assert_env_clean curl KUBEHZ_TOKEN HCLOUD_TOKEN
}

@test "kubehz: deregister, status, assess, re-enroll and the cluster lookup send no credential on argv" {
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"
  # The environment of each spied child too: setup exported the tokens.
  export ENV_LOG="${BATS_TEST_TMPDIR}/env.log"
  : > "${ENV_LOG}"
  local yaml
  yaml=$(_cluster_yaml)
  export domain="d.example" DOMAIN_NAME="d.example"
  export LOK8S_KUBEHZ_API_URL="https://api.kubehz.example" HCLOUD_API_BASE="https://hc.example"

  run kubehz::resolve_cluster_id d.example https://api.kubehz.example
  assert_success
  assert_output cl-1
  run kubehz::status
  assert_success
  run kubehz::assess
  assert_success
  run kubehz::re-enroll
  assert_success
  run kubehz::deregister_cluster d.example "${yaml}"
  assert_success

  assert_argv_clean
  [ "$(req_count "api.kubehz.example")" -ge 7 ]
  [ "$(req_count "api.kubehz.example")" = "$(req_count "Authorization: Bearer ${KUBEHZ_TOKEN} |")" ]
  [ "$(req_count "POST https://api.kubehz.example/api/clusters/cl-1/agent-token")" = 1 ]
  [ "$(req_count "DELETE https://api.kubehz.example/api/clusters/cl-1")" = 1 ]
  [ "$(req_count "https://hc.example/")" = 2 ]
  [ "$(req_count "https://hc.example/")" = "$(req_count "Authorization: Bearer ${HCLOUD_TOKEN} |")" ]
  # The hash of the agent token went in the body of the rotation (in the
  # curl config), and on no argv (SENTINELS).
  [ "$(req_count "\"agentTokenHash\":\"${AGENT_TOKEN_HASH}\"")" = 1 ]
  assert_env_clean curl KUBEHZ_TOKEN HCLOUD_TOKEN
}

@test "kubehz token: the cache file and the exec credential keep the access token off jq's argv" {
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"
  local file="${BATS_TEST_TMPDIR}/cache/t.json"
  run kubehz::token_cache_write "${file}" "${ACCESS_TOKEN}" 1700000000
  assert_success
  run cat "${file}"
  assert_output "{\"access_token\":\"${ACCESS_TOKEN}\",\"expires_at\":1700000000}"
  run kubehz::token_emit exec-credential "${ACCESS_TOKEN}" 1700000000
  assert_success
  assert_output "{\"apiVersion\":\"client.authentication.k8s.io/v1\",\"kind\":\"ExecCredential\",\"status\":{\"token\":\"${ACCESS_TOKEN}\",\"expirationTimestamp\":\"2023-11-14T22:13:20Z\"}}"
  assert_argv_clean
}

@test "kubehz hosted: create, wait, kubeconfig and destroy send the bearer in a curl config" {
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/hosted"
  local yaml
  yaml=$(_cluster_yaml)
  # A hosted create needs a version (provision_hosted refuses a spec without one).
  printf '  kubernetes:\n    version: v1.31.10\n' >> "${yaml}"
  export LOK8S_KUBEHZ_API_URL="https://api.kubehz.example"
  export CREATED_MARK="${BATS_TEST_TMPDIR}/created"

  run kubehz::provision_hosted d.example "${yaml}"
  assert_success
  run kubehz::destroy_hosted d.example "${yaml}"
  assert_success

  assert_argv_clean
  [ "$(req_count "POST https://api.kubehz.example/api/clusters | user= | headers=Content-Type: application/json; Authorization: Bearer ${KUBEHZ_TOKEN}")" = 1 ]
  # The list before the create and the lookup of the destroy, both with
  # the domain filter.
  [ "$(req_count "GET https://api.kubehz.example/api/clusters?perPage=500&domain=d.example | user= | headers=Authorization: Bearer ${KUBEHZ_TOKEN} |")" = 2 ]
  [ "$(req_count "GET https://api.kubehz.example/api/clusters?perPage=500 | user= | headers=Authorization: Bearer ${KUBEHZ_TOKEN} |")" = 0 ]
  [ "$(req_count "GET https://api.kubehz.example/api/clusters/cl-1 ")" -ge 1 ]
  [ "$(req_count "GET https://api.kubehz.example/api/clusters/cl-1/kubeconfig")" = 1 ]
  [ "$(req_count "DELETE https://api.kubehz.example/api/clusters/cl-1")" = 1 ]
  [ "$(req_count "api.kubehz.example")" = "$(req_count "Authorization: Bearer ${KUBEHZ_TOKEN} |")" ]
}

@test "kubehz shared: space_api sends the bearer in a curl config" {
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"
  export LOK8S_KUBEHZ_API_URL="https://api.kubehz.example"
  run kubehz::space_api POST /api/spaces '{"name":"acme"}'
  assert_success
  assert_argv_clean
  [ "$(req_count "POST https://api.kubehz.example/api/spaces | user= | headers=Content-Type: application/json; Authorization: Bearer ${KUBEHZ_TOKEN} | body={\"name\":\"acme\"}")" = 1 ]
}

# ── kubehz node join: the bootstrap token ──

# kubeadm_respond: `kubeadm version -o short` answers a version. At
# `kubeadm join --config <path>` the config goes to REQ_LOG as one line (a
# line break as ;): the token reached kubeadm in the file. It reads the file
# with a builtin, so no spy logs it.
kubeadm_respond() {
  local config
  case "$*" in
    "version -o short") printf 'v1.36.0\n' ;;
    "join --config "*)
      config=$(< "${3}")
      printf 'join-config: %s\n' "${config//$'\n'/;}" >> "${REQ_LOG}"
      ;;
  esac
  return 0
}

@test "kubehz node join: the bootstrap token reaches kubeadm in the config file, on no argv" {
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/node"
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"
  local join_token=sntnl1.sentinel0join0to
  export JOIN_MINT_BODY="{\"ok\":true,\"data\":{\"joinCommand\":\"kubeadm join cp.example.test:6443 --token ${join_token} --discovery-token-ca-cert-hash sha256:1111111111111111111111111111111111111111111111111111111111111111 --node-name box-1\",\"expiresAt\":\"2026-09-01T12:00:00Z\",\"ready\":true}}"
  export -f kubeadm_respond
  argv_spy kubeadm
  cat > "${PATH_CLUSTERS}/d.example/cluster.lok8s.yaml" <<'YAML'
kind: Lo
metadata:
  name: d
spec:
  cluster:
    domain: d.example
  kubehz:
    hosting: hosted
    apiUrl: https://api.kubehz.example
YAML
  export TMPDIR="${BATS_TEST_TMPDIR}/tmp"
  mkdir -p "${TMPDIR}"
  node::is_root() { return 0; }

  run node::join --domain d.example --name box-1 --pool metal
  assert_success
  assert_output --partial "node 'box-1' joined cluster cl-1"

  assert_argv_clean "${SENTINELS[@]}" "${join_token}" --token
  # The token still reached kubeadm: in the config, once.
  [ "$(req_count "join-config: apiVersion: kubeadm.k8s.io/v1beta4;kind: JoinConfiguration;")" = 1 ]
  [ "$(req_count "    token: \"${join_token}\";")" = 1 ]
  [ "$(req_count "${join_token}")" = 1 ]
  # kubeadm ran twice (the version, the join), and the config is gone.
  [ "$(ARGV_LOG="" grep -c '^kubeadm ' "${ARGV_LOG}")" = 2 ]
  local -a left=("${TMPDIR}"/*)
  [ ! -e "${left[0]}" ]
}

# http::curl_config holds the credential line in its locals (opt, value,
# out). Under shopt localvar_inherit a local takes the attributes and the
# value of a variable of the same name in a caller scope: an integer one
# would print the credential in an arithmetic error, and an inherited
# value would go in front of the config. Here each is an integer local of
# the caller of the api call: nothing is printed, and the request still
# carries the bearer. A readonly name (also a readonly nameref) makes a
# local fail: the function then refuses with the line curl refuses, and
# the target of the nameref gets nothing.
@test "http::curl_config: an integer or a readonly nameref of a caller gets no credential" {
  local name
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"
  export LOK8S_KUBEHZ_API_URL="https://api.kubehz.example"
  _inherit_call() {
    shopt -s localvar_inherit
    local -i opt=0 value=0 out=0
    kubehz::space_api POST /api/spaces '{"name":"acme"}'
  }
  run _inherit_call
  assert_success
  refute_output --partial "${KUBEHZ_TOKEN}"
  assert_argv_clean
  [ "$(req_count "POST https://api.kubehz.example/api/spaces | user= | headers=Content-Type: application/json; Authorization: Bearer ${KUBEHZ_TOKEN} | body={\"name\":\"acme\"}")" = 1 ]
  _nameref_config() {
    local rc=0
    export escaped=''
    declare -g -r -n "${1}=escaped"
    http::curl_config header "Authorization: Bearer ${KUBEHZ_TOKEN}" || rc=$?
    printf '%s' "${escaped}" > "${BATS_TEST_TMPDIR}/escaped.after"
    return "${rc}"
  }
  for name in opt value out; do
    rm -f -- "${BATS_TEST_TMPDIR}/escaped.after"
    run _nameref_config "${name}"
    assert_failure 1
    assert_output --partial "http::curl_config: a local cannot be declared (a readonly name)"
    assert_output --partial 'proto = "-all"'
    refute_output --partial "${KUBEHZ_TOKEN}"
    [ -e "${BATS_TEST_TMPDIR}/escaped.after" ]
    [ ! -s "${BATS_TEST_TMPDIR}/escaped.after" ]
  done
}

# ── drivers: KKP and CAPI ──

@test "KKP: the cloud spec and the api call keep the tokens off argv" {
  export KKP_API_URL="https://kkp.example"
  source "${_PROJECT_ROOT}/.lok8s/drivers/kkp/api"
  source "${_PROJECT_ROOT}/.lok8s/drivers/kkp/main"
  local hetzner aws yaml cluster
  hetzner=$(_build_cloud_spec hetzner "" "")
  aws=$(_build_cloud_spec aws "" "")
  # The cluster payload: the cloud spec reaches jq on stdin.
  yaml="$(_kkp_cluster_yaml hetzner)"
  cluster=$(_build_cluster_json d 1.33.0 dc hetzner "${yaml}")
  assert_equal "$(printf '%s' "${cluster}" | jq -c .)" \
    '{"cluster":{"name":"d","spec":{"version":"1.33.0","cloud":{"dc":"dc","hetzner":{"token":"hcloud-SENTINEL-1a2b"}}}}}'
  cluster=$(_build_cluster_json d 1.33.0 dc aws "${yaml}")
  assert_equal "$(printf '%s' "${cluster}" | jq -c .)" \
    '{"cluster":{"name":"d","spec":{"version":"1.33.0","cloud":{"dc":"dc","aws":{"accessKeyID":"AKIASENTINEL1K2L","secretAccessKey":"aws-secret-SENTINEL/3m4n"}}}}}'
  run kkp::api POST /api/v2/projects/p/clusters "{\"cloud\": ${hetzner}}"
  assert_success
  run kkp::api POST /api/v2/projects/p/clusters "{\"cloud\": ${aws}}"
  assert_success

  assert_argv_clean
  [ "$(req_count "headers=Content-Type: application/json; Accept: application/json; Authorization: Bearer ${KKP_TOKEN} |")" = 2 ]
  [ "$(req_count "\"token\": \"${HCLOUD_TOKEN}\"")" = 1 ]
  [ "$(req_count "\"secretAccessKey\": \"${AWS_SECRET_ACCESS_KEY}\"")" = 1 ]
}

# ── a trace of the KKP token and the cloud credentials ──
#
# assert_no_trace_leak (tests/test_helper.bash) runs a command under a
# caller's trace, and under a caller's functrace or errtrace with a trap
# that turns tracing on again. Where a stand-in gets the credential, the
# command of the probe writes "run" and "end" to REQ_LOG around its call,
# and trace_run_counts counts the credential in each run: a run that sent
# nothing would pass the absence check without measuring anything.

# _kkp_traces_clean: no file of the trace runs holds a sentinel.
_kkp_traces_clean() {
  local v
  for v in "${SENTINELS[@]}"; do
    if ARGV_LOG="" grep -rqF -- "${v}" "${BATS_TEST_TMPDIR}"/trace.*; then
      echo "a file of the trace runs holds ${v}" >&2
      return 1
    fi
  done
}

# _kkp_cluster_yaml <provider>: a KKP cluster spec in d.example.
_kkp_cluster_yaml() {
  local yaml="${PATH_CLUSTERS}/d.example/cluster.lok8s.yaml"
  printf 'kind: KKP\nmetadata:\n  name: d\nspec:\n  provider: %s\n  kubernetes:\n    version: 1.33.0\n  kkp:\n    apiUrl: https://kkp.example\n    projectId: p\n    datacenter: dc\n' "${1}" > "${yaml}"
  printf '%s' "${yaml}"
}

# kkp::validate_credentials has no trace guard: each check that a
# credential is set reads ${NAME:+set}, also the checks of the cloud
# credentials in credentials::require (hetzner, aws).
@test "trace: kkp::validate_credentials under a caller's trace or trap shows no credential" {
  source "${_PROJECT_ROOT}/.lok8s/utils/credentials.sh"
  source "${_PROJECT_ROOT}/.lok8s/drivers/kkp/api"
  local yaml
  yaml="$(_kkp_cluster_yaml hetzner)"
  assert_no_trace_leak "hcloud-SENTINEL-1a2b" kkp::validate_credentials "${yaml}"
  _kkp_traces_clean
  # Each run checked a set KKP token and a set hcloud token: an empty one
  # fails its check.
  KKP_TOKEN="" run kkp::validate_credentials "${yaml}"
  assert_failure
  assert_output --partial "KKP_TOKEN env var is required"
  HCLOUD_TOKEN="" run kkp::validate_credentials "${yaml}"
  assert_failure
  assert_output --partial "required environment variable HCLOUD_TOKEN is not set"
  yaml="$(_kkp_cluster_yaml aws)"
  assert_no_trace_leak "aws-secret-SENTINEL" kkp::validate_credentials "${yaml}"
  _kkp_traces_clean
  AWS_ACCESS_KEY_ID="" run kkp::validate_credentials "${yaml}"
  assert_failure
  assert_output --partial "required environment variable AWS_ACCESS_KEY_ID is not set"
  AWS_SECRET_ACCESS_KEY="" run kkp::validate_credentials "${yaml}"
  assert_failure
  assert_output --partial "required environment variable AWS_SECRET_ACCESS_KEY is not set"
}

@test "trace: kkp::api under a caller's trace or trap shows no KKP token" {
  source "${_PROJECT_ROOT}/.lok8s/drivers/kkp/api"
  export KKP_API_URL="https://kkp.example"
  # KKP refuses the path denied (403): the sixth run (trace_fail) is the
  # failure path, after curl got the bearer.
  curl_respond() {
    ARGV_LOG="" curl_capture "$@"
    printf '%s %s | headers=%s\n' "${CURL_METHOD:-GET}" "${CURL_URL}" "${CURL_HEADERS//$'\n'/; }" >> "${REQ_LOG}"
    case "${CURL_URL}" in
      */denied) printf '{"message":"denied"}\n403' ;;
      *) printf '{"ok":true}\n200' ;;
    esac
  }
  export -f curl_respond
  _kkp_api_run() { echo run >> "${REQ_LOG}"; kkp::api GET /api/v2/projects/p/clusters/c1 > /dev/null; echo end >> "${REQ_LOG}"; }
  local -a trace_fail=(kkp::api GET /api/v2/projects/p/clusters/denied)
  assert_no_trace_leak "kkp-SENTINEL-9i0j" _kkp_api_run
  _kkp_traces_clean
  # curl got the bearer in its config in each run, the failure run too.
  assert_equal "$(trace_run_counts "${REQ_LOG}" '^GET https://kkp[.]example/api/v2/projects/p/clusters/(c1|denied) [|].*Authorization: Bearer kkp-SENTINEL-9i0j')" "1 1 1 1 1 1"
}

# The cloud spec and the payload are the answer of the functions: they go
# to REQ_LOG.
@test "trace: the KKP cloud spec and cluster payload under a caller's trace or trap show no credential" {
  source "${_PROJECT_ROOT}/.lok8s/drivers/kkp/main"
  local yaml
  yaml="$(_kkp_cluster_yaml hetzner)"
  _cloud_run() { echo run >> "${REQ_LOG}"; _build_cloud_spec "${1}" "" "" >> "${REQ_LOG}"; echo end >> "${REQ_LOG}"; }
  _payload_run() { echo run >> "${REQ_LOG}"; _build_cluster_json d 1.33.0 dc hetzner "${1}" >> "${REQ_LOG}"; echo end >> "${REQ_LOG}"; }
  assert_no_trace_leak "hcloud-SENTINEL-1a2b" _cloud_run hetzner
  assert_equal "$(trace_run_counts "${REQ_LOG}" '"token": "hcloud-SENTINEL-1a2b"$')" "1 1 1 1 1 0"
  : > "${REQ_LOG}"
  assert_no_trace_leak "aws-secret-SENTINEL" _cloud_run aws
  assert_equal "$(trace_run_counts "${REQ_LOG}" '"(accessKeyID": "AKIASENTINEL1K2L",|secretAccessKey": "aws-secret-SENTINEL/3m4n")$')" "2 2 2 2 2 0"
  : > "${REQ_LOG}"
  assert_no_trace_leak "hcloud-SENTINEL-1a2b" _payload_run "${yaml}"
  assert_equal "$(trace_run_counts "${REQ_LOG}" '"token": "hcloud-SENTINEL-1a2b"$')" "1 1 1 1 1 0"
  _kkp_traces_clean
}

# A provision with a KKP stand-in that gives the create an id; the wait and
# the worker pools are stand-ins. Each run starts with no saved cluster id,
# so each run sends the create. The admin kubeconfig of the cluster holds a
# sentinel too: the provision writes it to a file. The sixth run
# (trace_fail) starts with the saved cluster id of the fifth run: KKP does
# not know it, and KKP refuses the create of that run (403), after curl got
# the payload.
@test "trace: the KKP provision under a caller's trace or trap shows no credential" {
  source "${_PROJECT_ROOT}/.lok8s/utils/credentials.sh"
  source "${_PROJECT_ROOT}/.lok8s/drivers/kkp/api"
  source "${_PROJECT_ROOT}/.lok8s/drivers/kkp/main"
  _kkp_cluster_yaml hetzner > /dev/null
  :args() { domain="${2}"; }
  kkp::wait_ready() { return 0; }
  _create_worker_pools() { return 0; }
  curl_respond() {
    ARGV_LOG="" curl_capture "$@"
    printf '%s %s | headers=%s | body=%s\n' "${CURL_METHOD:-GET}" "${CURL_URL}" \
      "${CURL_HEADERS//$'\n'/; }" "${CURL_BODY//$'\n'/ }" >> "${REQ_LOG}"
    case "${CURL_METHOD:-GET} ${CURL_URL}" in
      "GET "*/api/v2/projects/p/clusters/c1) printf '{"message":"not found"}\n404' ;;
      "POST "*/api/v2/projects/p/clusters)
        if [[ -e "${PATH_CLUSTERS}/d.example/.kkp/cluster_id" ]]; then
          printf '{"message":"denied"}\n403'
        else
          printf '{"id":"c1"}\n201'
        fi ;;
      *"/api/v2/projects/p/clusters/c1/kubeconfig")
        printf 'apiVersion: v1\nusers:\n- name: admin\n  user:\n    token: %s\n200' "${KUBECONFIG_SENTINEL}" ;;
      *) printf 'apiVersion: v1\n200' ;;
    esac
  }
  export -f curl_respond
  export KUBECONFIG_SENTINEL="kubeconfig-SENTINEL-5s6t"
  SENTINELS+=("${KUBECONFIG_SENTINEL}")
  _provision_run() {
    echo run >> "${REQ_LOG}"
    rm -rf -- "${PATH_CLUSTERS}/d.example/.kkp"
    driver::provision d.example
    echo end >> "${REQ_LOG}"
  }
  local -a trace_fail=(driver::provision d.example)
  assert_no_trace_leak "hcloud-SENTINEL-1a2b" _provision_run
  _kkp_traces_clean
  # Each run sent one create with the token in the body and the bearer in
  # the header, the failure run too.
  assert_equal "$(trace_run_counts "${REQ_LOG}" '^POST https://kkp[.]example/api/v2/projects/p/clusters [|] headers=.*Authorization: Bearer kkp-SENTINEL-9i0j[; ]* [|] body=.*"token": "hcloud-SENTINEL-1a2b"')" "1 1 1 1 1 1"
  # Each of the five runs read the admin kubeconfig; the failure run did not.
  assert_equal "$(trace_run_counts "${REQ_LOG}" '^GET https://kkp[.]example/api/v2/projects/p/clusters/c1/kubeconfig ')" "1 1 1 1 1 0"
  grep -qF -- "${KUBECONFIG_SENTINEL}" "${PATH_BASE}/.kubeconfig/d.yaml"
  [ "$(cat "${PATH_CLUSTERS}/d.example/.kkp/cluster_id")" = c1 ]
}

@test "CAPI: the credentials Secret gets its values from an env file on stdin" {
  source "${_PROJECT_ROOT}/.lok8s/utils/credentials.sh"
  source "${_PROJECT_ROOT}/.lok8s/utils/kapply.sh"
  source "${_PROJECT_ROOT}/.lok8s/drivers/capi/generate"
  local yaml="${PATH_CLUSTERS}/d.example/cluster.lok8s.yaml"
  printf 'kind: CAPI\nmetadata:\n  name: d\n' > "${yaml}"
  run capi::ensure_credentials "${yaml}" hetzner "${BATS_TEST_TMPDIR}/kc"
  assert_success
  AWS_REGION=eu-central-1 run capi::ensure_credentials "${yaml}" aws "${BATS_TEST_TMPDIR}/kc"
  assert_success

  assert_argv_clean
  [ "$(req_count "env-file: hcloud-token=${HCLOUD_TOKEN};robot-user=${HROBOT_USER};robot-password=${HROBOT_PASSWORD}")" = 1 ]
  [ "$(req_count "env-file: access-key-id=${AWS_ACCESS_KEY_ID};secret-access-key=${AWS_SECRET_ACCESS_KEY};region=eu-central-1")" = 1 ]

  # A value with a line break would start another key: refused, the Go
  # twin's text, kubectl never runs.
  : > "${ARGV_LOG}"
  HCLOUD_TOKEN=$'tok\nrobot-password=x' run capi::ensure_credentials "${yaml}" hetzner "${BATS_TEST_TMPDIR}/kc"
  assert_failure
  assert_output --partial "environment variable HCLOUD_TOKEN must not contain a newline"
  [ "$(ARGV_LOG="" grep -c '^kubectl' "${ARGV_LOG}")" = 0 ]
}

# ── a trace of the provider credentials ──
#
# assert_no_trace_leak (tests/test_helper.bash) runs a command under a
# caller's trace, and under a caller's functrace or errtrace with a trap
# that turns tracing on again. The command of each probe writes "run" and
# "end" to REQ_LOG around its call, and trace_run_counts counts the
# credential that reached a stand-in in each run: a run that sent nothing
# would pass the absence check without measuring anything.

# _no_sentinel_in_traces: no file of the trace runs holds a sentinel.
_no_sentinel_in_traces() {
  local v
  for v in "${SENTINELS[@]}"; do
    if ARGV_LOG="" grep -rqF -- "${v}" "${BATS_TEST_TMPDIR}"/trace.*; then
      echo "a file of the trace runs holds ${v}" >&2
      return 1
    fi
  done
}

# _hcloud_token_log: the hcloud stand-in logs each server-type list with
# the token in its environment.
_hcloud_token_log() {
  hcloud_respond() {
    [[ "$1 $2" != "server-type list" ]] || printf 'hcloud server-type list | token=%s\n' "${HCLOUD_TOKEN}" >> "${REQ_LOG}"
    return 0
  }
  export -f hcloud_respond
}

@test "trace: credentials::require under a caller's trace or trap shows no credential" {
  source "${_PROJECT_ROOT}/.lok8s/utils/credentials.sh"
  assert_no_trace_leak "hcloud-SENTINEL-1a2b" credentials::require hetzner
  assert_no_trace_leak "AKIASENTINEL1K2L" credentials::require aws
  assert_no_trace_leak "aws-secret-SENTINEL" credentials::require aws
  _no_sentinel_in_traces
  # Each run checked a set credential: an empty one fails the check.
  HCLOUD_TOKEN="" run credentials::require hetzner
  assert_failure
  AWS_SECRET_ACCESS_KEY="" run credentials::require aws
  assert_failure
}

@test "trace: provider::validate under a caller's trace or trap shows no hcloud token" {
  source "${_PROJECT_ROOT}/.lok8s/utils/credentials.sh"
  _robot_fixture
  _hcloud_token_log
  _validate_run() { echo run >> "${REQ_LOG}"; provider::validate; echo end >> "${REQ_LOG}"; }
  assert_no_trace_leak "hcloud-SENTINEL-1a2b" _validate_run
  _no_sentinel_in_traces
  # hcloud got the token in each run: the read that proves it works.
  assert_equal "$(trace_run_counts "${REQ_LOG}" '^hcloud server-type list [|] token=hcloud-SENTINEL-1a2b$')" "1 1 1 1 1 0"
}

@test "trace: hetzner::_robot_curl under a caller's trace or trap shows no Robot credential" {
  _robot_fixture
  _robot_run() { echo run >> "${REQ_LOG}"; hetzner::_robot_curl -f -sS "${HROBOT_API}/server" > /dev/null; echo end >> "${REQ_LOG}"; }
  assert_no_trace_leak "robot-pw-SENTINEL-7g8h" _robot_run
  _no_sentinel_in_traces
  # The user and the password reached curl in each run, in its config.
  assert_equal "$(trace_run_counts "${REQ_LOG}" 'user=robot-user-5e6f:robot-pw-SENTINEL-7g8h')" "1 1 1 1 1 0"
}

@test "trace: provider::credential_data under a caller's trace or trap shows no credential" {
  _robot_fixture
  # The key=value lines are the answer of the function: they go to REQ_LOG.
  _data_run() { echo run >> "${REQ_LOG}"; provider::credential_data >> "${REQ_LOG}"; echo end >> "${REQ_LOG}"; }
  assert_no_trace_leak "robot-pw-SENTINEL-7g8h" _data_run
  _no_sentinel_in_traces
  assert_equal "$(trace_run_counts "${REQ_LOG}" '^(hcloud-token=hcloud-SENTINEL-1a2b|robot-user=robot-user-5e6f|robot-password=robot-pw-SENTINEL-7g8h)')" "3 3 3 3 3 0"
}

# hetzner::_doctor_checks with no descriptor runs its first two checks only:
# the hcloud read and the Robot read.
@test "trace: the hetzner doctor checks under a caller's trace or trap show no credential" {
  _robot_fixture
  _hcloud_token_log
  _doctor_run() { echo run >> "${REQ_LOG}"; hetzner::_doctor_checks "${BATS_TEST_TMPDIR}/none.json" > /dev/null; echo end >> "${REQ_LOG}"; }
  assert_no_trace_leak "robot-pw-SENTINEL-7g8h" _doctor_run
  _no_sentinel_in_traces
  assert_equal "$(trace_run_counts "${REQ_LOG}" '(token=hcloud-SENTINEL-1a2b$|user=robot-user-5e6f:robot-pw-SENTINEL-7g8h)')" "2 2 2 2 2 0"
}

# The store holds the hcloud token and the Robot user as files, and the
# Robot password only as an encrypted entry: a stand-in decrypt prints it.
# After each call, printenv writes the exported values to REQ_LOG, outside
# the trace.
@test "trace: provision::load_provider_creds under a caller's trace or trap shows no credential" {
  source "${_PROJECT_ROOT}/.lok8s/libs/provision"
  local secd="${PATH_CLUSTERS}/d.example/secrets"
  mkdir -p "${secd}"
  printf '%s' "${HCLOUD_TOKEN}" > "${secd}/Secret.hetzner.provisioning.HCLOUD_TOKEN"
  printf '%s' "${HROBOT_USER}" > "${secd}/Secret.hetzner.provisioning.HROBOT_USER"
  : > "${secd}/Secret.hetzner.provisioning.HROBOT_PASSWORD.enc"
  printf '%s' "${HROBOT_PASSWORD}" > "${BATS_TEST_TMPDIR}/password.plain"
  secrets::decrypt_entry() { cat "${BATS_TEST_TMPDIR}/password.plain"; }
  unset HCLOUD_TOKEN HROBOT_USER HROBOT_PASSWORD ROBOT_USER ROBOT_PASSWORD HETZNER_ROBOT_USER HETZNER_ROBOT_PASSWORD
  _load_run() {
    echo run >> "${REQ_LOG}"
    provision::load_provider_creds d.example
    printenv HCLOUD_TOKEN ROBOT_USER HETZNER_ROBOT_PASSWORD >> "${REQ_LOG}"
    echo end >> "${REQ_LOG}"
  }
  assert_no_trace_leak "robot-pw-SENTINEL-7g8h" _load_run
  _no_sentinel_in_traces
  assert_equal "$(trace_run_counts "${REQ_LOG}" '^(hcloud-SENTINEL-1a2b|robot-user-5e6f|robot-pw-SENTINEL-7g8h)')" "3 3 3 3 3 0"
}

@test "trace: capi::ensure_credentials under a caller's trace or trap shows no credential" {
  source "${_PROJECT_ROOT}/.lok8s/utils/credentials.sh"
  source "${_PROJECT_ROOT}/.lok8s/utils/kapply.sh"
  source "${_PROJECT_ROOT}/.lok8s/drivers/capi/generate"
  local yaml="${PATH_CLUSTERS}/d.example/cluster.lok8s.yaml"
  printf 'kind: CAPI\nmetadata:\n  name: d\n' > "${yaml}"
  export AWS_REGION=eu-central-1
  _capi_run() { echo run >> "${REQ_LOG}"; capi::ensure_credentials "${yaml}" "${1}" "${BATS_TEST_TMPDIR}/kc"; echo end >> "${REQ_LOG}"; }
  # kubectl reads the env file on stdin in each run.
  assert_no_trace_leak "robot-pw-SENTINEL-7g8h" _capi_run hetzner
  assert_equal "$(trace_run_counts "${REQ_LOG}" '^env-file: hcloud-token=hcloud-SENTINEL-1a2b;robot-user=robot-user-5e6f;robot-password=robot-pw-SENTINEL-7g8h')" "1 1 1 1 1 0"
  : > "${REQ_LOG}"
  assert_no_trace_leak "aws-secret-SENTINEL" _capi_run aws
  assert_equal "$(trace_run_counts "${REQ_LOG}" '^env-file: access-key-id=AKIASENTINEL1K2L;secret-access-key=aws-secret-SENTINEL/3m4n;region=eu-central-1$')" "1 1 1 1 1 0"
  _no_sentinel_in_traces
}

# The worker naming runs under kubeone::apply, which has the guard; the
# probe calls the function itself, with no guarded caller.
@test "trace: the kubeone worker naming under a caller's trace or trap shows no Robot credential" {
  source "${_PROJECT_ROOT}/.lok8s/drivers/kubeone/config"
  local manifest="${BATS_TEST_TMPDIR}/kubeone.yaml"
  printf 'staticWorkers:\n  hosts:\n    - hostname: worker-0\n      publicAddress: 203.0.113.10\n' > "${manifest}"
  _naming_run() { echo run >> "${REQ_LOG}"; kubeone::_name_robot_workers "${1}"; echo end >> "${REQ_LOG}"; }
  assert_no_trace_leak "robot-pw-SENTINEL-7g8h" _naming_run "${manifest}"
  _no_sentinel_in_traces
  # Each run lists the servers and names one, each with the user and the
  # password in the curl config.
  assert_equal "$(trace_run_counts "${REQ_LOG}" 'robot-ws[.]your-server[.]de/server.* [|] user=robot-user-5e6f:robot-pw-SENTINEL-7g8h')" "2 2 2 2 2 0"
}

# The errexit path: the sixth run of assert_no_trace_leak (trace_fail)
# calls the Robot call against a URL where curl fails, under the caller's
# errexit and errtrace and an ERR trap that turns tracing on. The call
# fails, the trap of the caller runs once, and no trace shows a credential.
@test "trace: hetzner::_robot_curl that fails under a caller's errexit and ERR trap shows no Robot credential" {
  _robot_fixture
  curl_respond() {
    ARGV_LOG="" curl_capture "$@"
    printf '%s %s | user=%s\n' "${CURL_METHOD:-GET}" "${CURL_URL}" "${CURL_USER}" >> "${REQ_LOG}"
    [[ "${CURL_URL}" != */fail ]] || return 22
    printf '[]'
  }
  export -f curl_respond
  _robot_ok_run() { echo run >> "${REQ_LOG}"; hetzner::_robot_curl -f -sS "${HROBOT_API}/server" > /dev/null; echo end >> "${REQ_LOG}"; }
  local -a trace_fail=(hetzner::_robot_curl -f -sS "${HROBOT_API}/fail")
  assert_no_trace_leak "robot-pw-SENTINEL-7g8h" _robot_ok_run
  _no_sentinel_in_traces
  # curl got the user and the password in each run, also in the run that
  # fails (the last number).
  assert_equal "$(trace_run_counts "${REQ_LOG}" '[|] user=robot-user-5e6f:robot-pw-SENTINEL-7g8h')" "1 1 1 1 1 1"
}
