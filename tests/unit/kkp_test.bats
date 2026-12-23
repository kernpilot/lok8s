#!/usr/bin/env bats
# kkp_test.bats — unit tests for .lok8s/drivers/kkp/{api,main}

setup() {
  load "../test_helper"
  setup_tmpdir

  export PATH_BASE="${BATS_TEST_TMPDIR}"

  import() { :; }
  export -f import

  source "${_PROJECT_ROOT}/.lok8s/utils/verbose.sh"
  source "${_PROJECT_ROOT}/.lok8s/utils/http.sh"
  source "${_PROJECT_ROOT}/.lok8s/utils/credentials.sh"
  source "${_PROJECT_ROOT}/.lok8s/drivers/kkp/api"

  # argsh `:args` builtin — minimal stub: scan the caller's `args`
  # array for bare positional names (no `|` flags) and assign each
  # to the matching positional arg from "$@" (which the caller passes
  # after the description). This covers the simple `:args "desc" "$@"`
  # pattern in driver::kubeconfig / driver::status.
  :args() {
    # shellcheck disable=SC2034
    shift  # drop description
    local -a _pos_names=()
    local i
    for ((i=0; i<${#args[@]}; i+=2)); do
      # Positional names don't contain `|`; flag specs do (e.g. 'foo|f:+').
      [[ "${args[i]}" == *"|"* ]] && continue
      _pos_names+=("${args[i]}")
    done
    local j=0
    for name in "${_pos_names[@]}"; do
      if (( $# > 0 )); then
        printf -v "${name}" '%s' "$1"
        shift
      fi
      j=$((j+1))
    done
  }
  export -f :args

  # Copy KKP cluster spec fixture
  cp "${FIXTURES_DIR}/kkp-cluster.lok8s.yaml" \
    "${BATS_TEST_TMPDIR}/kkp-cluster.lok8s.yaml"

  # Default env vars for most tests
  export KKP_TOKEN="test-kkp-token-abc123"
  export KKP_API_URL="https://kkp.test.example.com"
}

teardown() {
  teardown_tmpdir
}

# ── kkp::validate_url ─────────────────────────────────────

@test "kkp::validate_url accepts https URLs" {
  run kkp::validate_url "https://kkp.example.com"
  assert_success
}

@test "kkp::validate_url rejects http URLs" {
  run kkp::validate_url "http://kkp.example.com"
  assert_failure
  assert_output --partial "must use HTTPS"
}

@test "kkp::validate_url rejects non-http URLs" {
  run kkp::validate_url "ftp://kkp.example.com"
  assert_failure
  assert_output --partial "must use HTTPS"
}

@test "kkp::validate_url rejects empty string" {
  run kkp::validate_url ""
  assert_failure
  assert_output --partial "must use HTTPS"
}

# ── kkp::validate_credentials ─────────────────────────────

@test "kkp::validate_credentials succeeds with KKP_TOKEN and HCLOUD_TOKEN" {
  if ! command -v yq &>/dev/null; then
    yq() {
      case "$2" in
        '.spec.kkp.apiUrl // ""') echo "https://kkp.test.example.com" ;;
        '.spec.kkp.preset // ""') echo "" ;;
        '.spec.provider.name // ""') echo "hetzner" ;;
        *) echo "" ;;
      esac
    }
    export -f yq
  fi

  export KKP_TOKEN="test-token"
  export KKP_API_URL="https://kkp.test.example.com"
  export HCLOUD_TOKEN="test-hcloud-token"

  run kkp::validate_credentials "${BATS_TEST_TMPDIR}/kkp-cluster.lok8s.yaml"
  assert_success
}

@test "kkp::validate_credentials fails without KKP_TOKEN" {
  if ! command -v yq &>/dev/null; then
    yq() {
      case "$2" in
        '.spec.kkp.apiUrl // ""') echo "https://kkp.test.example.com" ;;
        '.spec.kkp.preset // ""') echo "" ;;
        '.spec.provider.name // ""') echo "hetzner" ;;
        *) echo "" ;;
      esac
    }
    export -f yq
  fi

  unset KKP_TOKEN 2>/dev/null || true
  export KKP_API_URL="https://kkp.test.example.com"
  export HCLOUD_TOKEN="test-hcloud-token"

  run kkp::validate_credentials "${BATS_TEST_TMPDIR}/kkp-cluster.lok8s.yaml"
  assert_failure
  assert_output --partial "KKP_TOKEN"
}

@test "kkp::validate_credentials fails without HCLOUD_TOKEN for hetzner" {
  if ! command -v yq &>/dev/null; then
    yq() {
      case "$2" in
        '.spec.kkp.apiUrl // ""') echo "https://kkp.test.example.com" ;;
        '.spec.kkp.preset // ""') echo "" ;;
        '.spec.provider.name // ""') echo "hetzner" ;;
        *) echo "" ;;
      esac
    }
    export -f yq
  fi

  export KKP_TOKEN="test-token"
  export KKP_API_URL="https://kkp.test.example.com"
  unset HCLOUD_TOKEN 2>/dev/null || true

  run kkp::validate_credentials "${BATS_TEST_TMPDIR}/kkp-cluster.lok8s.yaml"
  assert_failure
  assert_output --partial "HCLOUD_TOKEN"
}

@test "kkp::validate_credentials skips provider check when preset is set" {
  # Create a fixture with preset set
  cat > "${BATS_TEST_TMPDIR}/kkp-preset.lok8s.yaml" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Kkp
metadata:
  name: test-kkp-preset
spec:
  kubernetes:
    version: "v1.29.2"
  kkp:
    apiUrl: "https://kkp.test.example.com"
    projectId: "test-project-123"
    datacenter: "hetzner-fsn1"
    preset: "hetzner-default"
  provider: hetzner
  workers:
    pool-1:
      replicas: 3
      flavor: cpx31
YAML

  export KKP_TOKEN="test-token"
  export KKP_API_URL="https://kkp.test.example.com"
  unset HCLOUD_TOKEN 2>/dev/null || true

  run kkp::validate_credentials "${BATS_TEST_TMPDIR}/kkp-preset.lok8s.yaml"
  assert_success
}

@test "kkp::validate_credentials rejects http API URL" {
  if ! command -v yq &>/dev/null; then
    yq() {
      case "$2" in
        '.spec.kkp.apiUrl // ""') echo "http://kkp.insecure.example.com" ;;
        '.spec.kkp.preset // ""') echo "" ;;
        '.spec.provider.name // ""') echo "hetzner" ;;
        *) echo "" ;;
      esac
    }
    export -f yq
  fi

  export KKP_TOKEN="test-token"
  export KKP_API_URL="http://kkp.insecure.example.com"

  run kkp::validate_credentials "${BATS_TEST_TMPDIR}/kkp-cluster.lok8s.yaml"
  assert_failure
  assert_output --partial "HTTPS"
}

# ── kkp::api ──────────────────────────────────────────────

@test "kkp::api fails without KKP_TOKEN" {
  unset KKP_TOKEN 2>/dev/null || true

  run kkp::api GET "/api/v2/dc"
  assert_failure
  assert_output --partial "KKP_TOKEN is not set"
}

@test "kkp::api fails without KKP_API_URL" {
  unset KKP_API_URL 2>/dev/null || true

  run kkp::api GET "/api/v2/dc"
  assert_failure
  assert_output --partial "KKP_API_URL is not set"
}

@test "kkp::api rejects http KKP_API_URL" {
  export KKP_API_URL="http://kkp.insecure.example.com"

  run kkp::api GET "/api/v2/dc"
  assert_failure
  assert_output --partial "must use HTTPS"
}

@test "kkp::api sends the auth header and the body in the curl config, never on argv" {
  # The cluster-create body carries the cloud credentials (hc-sentinel).
  source "${_PROJECT_ROOT}/tests/lib/curl_capture.sh"
  export ARGV_LOG="${BATS_TEST_TMPDIR}/argv.log"
  curl() {
    curl_capture "$@"
    printf '%s' "${CURL_BODY}" > "${BATS_TEST_TMPDIR}/body"
    if [[ "${CURL_HEADERS}" == *"Authorization: Bearer test-kkp-token-abc123"* ]]; then
      printf '{"ok": true}\n200'
    else
      printf '{"error": "no auth"}\n401'
    fi
  }
  export -f curl

  local body=$'{\n  "cloud": {"hetzner": {"token": "hc-sentinel \\" \\\\"}},\n\t"x": 1\n}'
  run kkp::api POST "/api/v2/dc" "${body}"
  assert_success
  assert_output --partial '"ok": true'
  run grep -c -e test-kkp-token-abc123 -e hc-sentinel "${ARGV_LOG}"
  assert_output 0
  run cat "${BATS_TEST_TMPDIR}/body"
  assert_output "${body}"
}

@test "kkp::api refuses a token with a newline before curl runs" {
  curl() { echo "curl ran" >&2; return 99; }
  export -f curl
  KKP_TOKEN=$'tok\nurl = https://evil.example.com' run kkp::api GET "/api/v2/dc"
  assert_failure
  assert_output --partial "environment variable KKP_TOKEN must not contain a newline"
  refute_output --partial "curl ran"
}

@test "kkp::api passes --cacert when KKP_CA_CERT is a readable file" {
  local ca="${BATS_TEST_TMPDIR}/ca.crt"
  : > "${ca}"
  export KKP_CA_CERT="${ca}"
  curl() {
    local saw=false prev=""
    for arg in "$@"; do
      [[ "${prev}" == "--cacert" && "${arg}" == "${KKP_CA_CERT}" ]] && saw=true
      prev="${arg}"
    done
    if [[ "${saw}" == true ]]; then printf '{"ok": true}\n200'; else printf '{"miss": true}\n400'; fi
  }
  export -f curl

  run kkp::api GET "/api/v2/dc"
  assert_success
  assert_output --partial '"ok": true'
}

@test "kkp::api fails when KKP_CA_CERT points to a missing file" {
  export KKP_CA_CERT="${BATS_TEST_TMPDIR}/does-not-exist.crt"
  curl() { printf '{"ok": true}\n200'; }   # must never be reached
  export -f curl

  run kkp::api GET "/api/v2/dc"
  assert_failure
  assert_output --partial "not a readable file"
}

@test "kkp::validate_credentials exports KKP_CA_CERT from spec.kkp.caCert" {
  unset KKP_CA_CERT 2>/dev/null || true
  local ca="${BATS_TEST_TMPDIR}/myca.crt"
  : > "${ca}"
  cat > "${BATS_TEST_TMPDIR}/kkp-ca.lok8s.yaml" <<'YAML'
apiVersion: cluster.lok8s.dev/v1
kind: Kkp
metadata: {name: t}
spec:
  kkp:
    apiUrl: https://kkp.test.example.com
    caCert: myca.crt
  provider: {name: byo}
YAML
  # Call directly (not `run`) so the export is visible in the test shell.
  kkp::validate_credentials "${BATS_TEST_TMPDIR}/kkp-ca.lok8s.yaml"
  [ "${KKP_CA_CERT:-}" = "${ca}" ]
}

@test "kkp::validate_credentials rejects a missing spec.kkp.caCert file" {
  unset KKP_CA_CERT 2>/dev/null || true
  cat > "${BATS_TEST_TMPDIR}/kkp-ca-bad.lok8s.yaml" <<'YAML'
apiVersion: cluster.lok8s.dev/v1
kind: Kkp
metadata: {name: t}
spec:
  kkp:
    apiUrl: https://kkp.test.example.com
    caCert: /nope/missing-ca.crt
  provider: {name: byo}
YAML
  run kkp::validate_credentials "${BATS_TEST_TMPDIR}/kkp-ca-bad.lok8s.yaml"
  assert_failure
  assert_output --partial "spec.kkp.caCert points to a missing file"
}

@test "kkp::api does not log token in debug output" {
  export DEBUG=1
  curl() { printf '{"ok": true}\n200'; }
  export -f curl

  run kkp::api GET "/api/v2/dc"
  assert_success
  refute_output --partial "test-kkp-token-abc123"
  assert_output --partial "<redacted>"
}

@test "kkp::api retries on 429 rate limit" {
  local call_count_file="${BATS_TEST_TMPDIR}/call_count"
  echo "0" > "${call_count_file}"

  curl() {
    local count
    count=$(cat "${call_count_file}")
    count=$(( count + 1 ))
    echo "${count}" > "${call_count_file}"
    if (( count < 2 )); then
      printf '{"error": "rate limited"}\n429'
    else
      printf '{"ok": true}\n200'
    fi
  }
  export -f curl

  sleep() { :; }
  export -f sleep

  export KKP_RETRY_DELAY=0

  run kkp::api GET "/api/v2/dc"
  assert_success
  assert_output --partial '"ok": true'
}

@test "kkp::api returns error on 4xx/5xx" {
  curl() { printf '{"error": "not found"}\n404'; }
  export -f curl

  run kkp::api GET "/api/v2/projects/bad/clusters/bad"
  assert_failure
  assert_output --partial "HTTP 404"
}

# ── kkp::create_cluster ───────────────────────────────────

@test "kkp::create_cluster returns cluster ID" {
  curl() { printf '{"id": "abc123cluster"}\n200'; }
  export -f curl

  run kkp::create_cluster "project-1" '{"cluster":{"name":"test"}}'
  assert_success
  assert_output "abc123cluster"
}

@test "kkp::create_cluster fails when no ID in response" {
  curl() { printf '{}\n200'; }
  export -f curl

  run kkp::create_cluster "project-1" '{"cluster":{"name":"test"}}'
  assert_failure
  assert_output --partial "no cluster ID"
}

# ── kkp::delete_cluster ───────────────────────────────────

@test "kkp::delete_cluster succeeds on 200" {
  curl() { printf '\n200'; }
  export -f curl

  run kkp::delete_cluster "project-1" "cluster-abc"
  assert_success
}

# ── kkp::get_kubeconfig ──────────────────────────────────

@test "kkp::get_kubeconfig writes kubeconfig to file" {
  curl() { printf 'apiVersion: v1\nkind: Config\nclusters: []\n200'; }
  export -f curl

  local outfile="${BATS_TEST_TMPDIR}/kubeconfig.yaml"

  run kkp::get_kubeconfig "project-1" "cluster-abc" "${outfile}"
  assert_success
  [ -f "${outfile}" ]
}

# ── kkp::create_machinedeployment ─────────────────────────

@test "kkp::create_machinedeployment returns MD ID" {
  curl() { printf '{"id": "md-pool1-xyz"}\n200'; }
  export -f curl

  run kkp::create_machinedeployment "proj-1" "cluster-1" '{"name":"pool-1"}'
  assert_success
  assert_output "md-pool1-xyz"
}

# ── kkp::core_healthy ─────────────────────────────────────
# The v2 REST API exposes no .status.phase; readiness comes from the
# /health endpoint (verified against a real KKP 2.30 install).

_ALL_UP='{"apiserver":"HealthStatusUp","etcd":"HealthStatusUp","controller":"HealthStatusUp","scheduler":"HealthStatusUp","machineController":"HealthStatusDown"}'

@test "kkp::core_healthy succeeds when core components are up" {
  run kkp::core_healthy "${_ALL_UP}"
  assert_success
}

@test "kkp::core_healthy ignores provider-dependent components" {
  # machineController is down in the fixture (bringyourown) — still healthy
  run kkp::core_healthy "${_ALL_UP}"
  assert_success
}

@test "kkp::core_healthy fails when etcd is provisioning" {
  run kkp::core_healthy '{"apiserver":"HealthStatusUp","etcd":"HealthStatusProvisioning","controller":"HealthStatusUp","scheduler":"HealthStatusUp"}'
  assert_failure
}

@test "kkp::core_healthy fails when a core component is missing" {
  run kkp::core_healthy '{"apiserver":"HealthStatusUp"}'
  assert_failure
}

@test "kkp::core_healthy accepts legacy numeric health values" {
  run kkp::core_healthy '{"apiserver":1,"etcd":1,"controller":1,"scheduler":1}'
  assert_success
}

# ── kkp::wait_ready ───────────────────────────────────────

@test "kkp::wait_ready returns when control plane is healthy" {
  curl() { printf '%s\n200' "${_ALL_UP}"; }
  export -f curl

  run kkp::wait_ready "project-1" "cluster-abc" 5
  assert_success
}

@test "kkp::wait_ready fails on timeout while provisioning" {
  curl() { printf '{"apiserver":"HealthStatusProvisioning","etcd":"HealthStatusProvisioning","controller":"HealthStatusProvisioning","scheduler":"HealthStatusProvisioning"}\n200'; }
  export -f curl

  sleep() { :; }
  export -f sleep

  export KKP_WAIT_INTERVAL=1

  run kkp::wait_ready "project-1" "cluster-abc" 1
  assert_failure
  assert_output --partial "Timed out"
}

# ── driver::status (health-derived) ───────────────────────

_setup_status_state() {
  # driver::status reads saved IDs from the domain work dir
  mkdir -p "${PATH_CLUSTERS}/test-domain/.kkp"
  echo "cluster-abc" > "${PATH_CLUSTERS}/test-domain/.kkp/cluster_id"
  echo "project-1" > "${PATH_CLUSTERS}/test-domain/.kkp/project_id"
  cp "${BATS_TEST_TMPDIR}/kkp-cluster.lok8s.yaml" \
    "${PATH_CLUSTERS}/test-domain/cluster.lok8s.yaml"
}

@test "driver::status returns NotFound when no cluster_id file" {
  source "${_PROJECT_ROOT}/.lok8s/drivers/kkp/main"
  mkdir -p "${PATH_CLUSTERS}/test-domain"
  cp "${BATS_TEST_TMPDIR}/kkp-cluster.lok8s.yaml" \
    "${PATH_CLUSTERS}/test-domain/cluster.lok8s.yaml"

  run driver::status "test-domain"
  assert_success
  assert_output "NotFound"
}

@test "driver::status returns Running when core healthy" {
  source "${_PROJECT_ROOT}/.lok8s/drivers/kkp/main"
  _setup_status_state

  curl() { printf '%s\n200' "${_ALL_UP}"; }
  export -f curl

  run driver::status "test-domain"
  assert_success
  assert_output "Running"
}

@test "driver::status returns Provisioning when core not yet healthy" {
  source "${_PROJECT_ROOT}/.lok8s/drivers/kkp/main"
  _setup_status_state

  curl() { printf '{"apiserver":"HealthStatusProvisioning","etcd":"HealthStatusProvisioning","controller":"HealthStatusProvisioning","scheduler":"HealthStatusProvisioning"}\n200'; }
  export -f curl

  run driver::status "test-domain"
  assert_success
  assert_output "Provisioning"
}

@test "driver::status returns Unknown when the API errors" {
  source "${_PROJECT_ROOT}/.lok8s/drivers/kkp/main"
  _setup_status_state

  curl() { printf '{"error":"boom"}\n500'; }
  export -f curl

  run driver::status "test-domain"
  assert_success
  assert_output "Unknown"
}

# ── driver::kubeconfig ────────────────────────────────────

@test "driver::kubeconfig returns metadata.name-based path" {
  source "${_PROJECT_ROOT}/.lok8s/drivers/kkp/main"
  mkdir -p "${PATH_CLUSTERS}/test-domain"
  cp "${BATS_TEST_TMPDIR}/kkp-cluster.lok8s.yaml" \
    "${PATH_CLUSTERS}/test-domain/cluster.lok8s.yaml"

  run driver::kubeconfig "test-domain"
  assert_success
  assert_output "${PATH_BASE}/.kubeconfig/test-kkp-cluster.yaml"
}

# ── kkp::wait_components ──────────────────────────────────

@test "kkp::wait_components returns when named components are up" {
  curl() { printf '{"machineController":"HealthStatusUp","operatingSystemManager":"HealthStatusUp"}\n200'; }
  export -f curl

  run kkp::wait_components "project-1" "cluster-abc" 5 machineController operatingSystemManager
  assert_success
}

@test "kkp::wait_components times out while a component is provisioning" {
  curl() { printf '{"machineController":"HealthStatusUp","operatingSystemManager":"HealthStatusProvisioning"}\n200'; }
  export -f curl

  sleep() { :; }
  export -f sleep
  export KKP_WAIT_INTERVAL=1

  run kkp::wait_components "project-1" "cluster-abc" 1 machineController operatingSystemManager
  assert_failure
  assert_output --partial "Timed out"
}

# ── machine deployment payload ────────────────────────────

@test "_build_machinedeployment_json hetzner uses REST field 'type'" {
  source "${_PROJECT_ROOT}/.lok8s/drivers/kkp/main"

  run _build_machinedeployment_json "pool-1" 1 "cpx22" "ubuntu" "hetzner" 0 0
  assert_success
  assert_output --partial '"type": "cpx22"'
  refute_output --partial "serverType"
}

# ── bringyourown provider ─────────────────────────────────

@test "_build_cloud_spec byo needs no credentials" {
  source "${_PROJECT_ROOT}/.lok8s/drivers/kkp/main"

  run _build_cloud_spec "byo" "${BATS_TEST_TMPDIR}/kkp-cluster.lok8s.yaml" ""
  assert_success
  assert_output --partial '"bringyourown"'
}

# ── the cluster payload fails closed ──────────────────────
#
# A failure of the cloud spec or of jq stops the payload, and the provision
# stops before the create. The Go twin: buildClusterJSON returns the error
# (TestBuildCloudSpecUnsupported).

@test "_build_cluster_json: a cloud spec that fails stops the payload before jq builds it" {
  source "${_PROJECT_ROOT}/.lok8s/drivers/kkp/main"
  jq() {
    [[ "$*" != *'input as $cloud'* ]] || echo payload >> "${BATS_TEST_TMPDIR}/jq.log"
    command jq "$@"
  }
  run _build_cluster_json d 1.33.0 dc gcp "${BATS_TEST_TMPDIR}/kkp-cluster.lok8s.yaml"
  assert_failure
  assert_output --partial "Unsupported KKP provider: gcp"
  refute_output --partial '"cluster"'
  [ ! -e "${BATS_TEST_TMPDIR}/jq.log" ]
}

@test "_build_cluster_json: a jq that fails on the payload gives a failure and no payload" {
  source "${_PROJECT_ROOT}/.lok8s/drivers/kkp/main"
  export HCLOUD_TOKEN="test-hcloud-token"
  jq() {
    if [[ "$*" == *'input as $cloud'* ]]; then
      echo "jq: the payload stand-in fails" >&2
      return 5
    fi
    command jq "$@"
  }
  run _build_cluster_json d 1.33.0 dc hetzner "${BATS_TEST_TMPDIR}/kkp-cluster.lok8s.yaml"
  assert_failure
  assert_output "jq: the payload stand-in fails"
}

@test "driver::provision stops before the create when the cluster payload fails" {
  source "${_PROJECT_ROOT}/.lok8s/drivers/kkp/main"
  export PATH_CLUSTERS="${BATS_TEST_TMPDIR}/clusters"
  mkdir -p "${PATH_CLUSTERS}/d.example"
  cp "${BATS_TEST_TMPDIR}/kkp-cluster.lok8s.yaml" "${PATH_CLUSTERS}/d.example/cluster.lok8s.yaml"
  export HCLOUD_TOKEN="test-hcloud-token"
  _build_cluster_json() { return 1; }
  kkp::wait_ready() { return 1; }
  _create_worker_pools() { return 1; }
  curl() { printf '%s\n' "$*" >> "${BATS_TEST_TMPDIR}/curl.log"; printf '{"id":"c1"}\n201'; }
  run driver::provision d.example
  assert_failure
  [ ! -e "${BATS_TEST_TMPDIR}/curl.log" ]
  [ ! -e "${PATH_CLUSTERS}/d.example/.kkp/cluster_id" ]
}

@test "kkp::validate_credentials succeeds for byo without HCLOUD_TOKEN" {
  cat > "${BATS_TEST_TMPDIR}/kkp-byo.lok8s.yaml" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Kkp
metadata:
  name: test-kkp-byo
spec:
  kubernetes:
    version: "1.35.5"
  kkp:
    apiUrl: "https://kkp.test.example.com"
    projectId: "test-project-123"
    datacenter: "byo-local"
  provider:
    name: byo
YAML

  export KKP_TOKEN="test-token"
  export KKP_API_URL="https://kkp.test.example.com"
  unset HCLOUD_TOKEN 2>/dev/null || true

  run kkp::validate_credentials "${BATS_TEST_TMPDIR}/kkp-byo.lok8s.yaml"
  assert_success
}

@test "kkp::validate_credentials handles scalar provider shape" {
  # `provider: hetzner` (bare scalar) must behave like `provider.name: hetzner`
  cat > "${BATS_TEST_TMPDIR}/kkp-scalar.lok8s.yaml" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Kkp
metadata:
  name: test-kkp-scalar
spec:
  kkp:
    apiUrl: "https://kkp.test.example.com"
    projectId: "test-project-123"
    datacenter: "hetzner-fsn1"
  provider: hetzner
YAML

  export KKP_TOKEN="test-token"
  export KKP_API_URL="https://kkp.test.example.com"
  unset HCLOUD_TOKEN 2>/dev/null || true

  run kkp::validate_credentials "${BATS_TEST_TMPDIR}/kkp-scalar.lok8s.yaml"
  assert_failure
  assert_output --partial "HCLOUD_TOKEN"
}

# ── HTTPS enforcement (integration-level) ─────────────────

@test "driver::ensure_credentials rejects http API URL from spec" {
  source "${_PROJECT_ROOT}/.lok8s/drivers/kkp/main"

  # Create a fixture with http:// URL to test HTTPS enforcement
  cat > "${BATS_TEST_TMPDIR}/kkp-insecure.lok8s.yaml" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Kkp
metadata:
  name: test-kkp-insecure
spec:
  kubernetes:
    version: "v1.29.2"
  kkp:
    apiUrl: "http://kkp.insecure.example.com"
    projectId: "test-project-123"
    datacenter: "hetzner-fsn1"
  provider: hetzner
YAML

  unset KKP_API_URL 2>/dev/null || true
  export KKP_TOKEN="test-token"

  run driver::ensure_credentials "${BATS_TEST_TMPDIR}/kkp-insecure.lok8s.yaml"
  assert_failure
  assert_output --partial "HTTPS"
}

# The functions of the kkp driver that hold the KKP token or the cloud
# credentials and the trace guard, as "<file under .lok8s> <function>". The
# trace probes of tests/unit/credentials_argv_test.bats run each guard; this
# list pins the two lines in each of them.
KKP_TRACE_ENTRIES=(
  "drivers/kkp/api kkp::api"
  "drivers/kkp/main driver::provision"
  "drivers/kkp/main _build_cluster_json"
  "drivers/kkp/main _build_cloud_spec"
)

# Each listed function starts with the trace guard of utils/keysonly.sh,
# then the line that clears set -x and set -a for its own run. The list
# holds each function with the guard in the kkp driver, so a new guard
# there needs a row here.
@test "kkp: each function that holds a credential starts with the two trace guard lines" {
  local te entry fn guarded
  local -a lines
  te="$(sed -n '/^keysonly::read_checked_file() {$/{n;p;q}' "${_PROJECT_ROOT}/.lok8s/utils/keysonly.sh")"
  [[ "${te}" == *'_ko_traps="'* ]] || { echo "no trace guard in keysonly::read_checked_file: ${te}"; return 1; }
  for entry in "${KKP_TRACE_ENTRIES[@]}"; do
    fn="${entry#* }"
    mapfile -t lines < <(awk -v f="${fn}() {" '$0 == f { getline a; getline b; print a; print b; exit }' \
      "${_PROJECT_ROOT}/.lok8s/${entry%% *}")
    [[ "${lines[0]-}" == "${te}" ]] || { echo "${fn}: the first line is not the trace guard: ${lines[0]-}"; return 1; }
    [[ "${lines[1]-}" == '  [[ $- != *[xa]* ]] || { local -; set +xa; }  # '?* ]] ||
      { echo "${fn}: the second line does not clear x and a: ${lines[1]-}"; return 1; }
  done
  guarded="$(cd "${_PROJECT_ROOT}/.lok8s" &&
    awk '/^[A-Za-z_:.-]+[(][)] [{]$/ { fn = $1; sub(/[(][)]$/, "", fn); getline l; if (l ~ /_ko_traps="/) print FILENAME " " fn }' drivers/kkp/api drivers/kkp/main | sort)"
  assert_equal "${guarded}" "$(printf '%s\n' "${KKP_TRACE_ENTRIES[@]}" | sort)"
}

# ── _create_worker_pools ──────────────────────────────────
# The pool step of a provision with the KKP API stubbed: the component gate
# and each create log a line in pools.log; the cluster has no pool yet.
_pools_setup() {
  source "${_PROJECT_ROOT}/.lok8s/utils/spec.sh"
  source "${_PROJECT_ROOT}/.lok8s/drivers/kkp/main"
  POOLS_LOG="${BATS_TEST_TMPDIR}/pools.log"
  : > "${POOLS_LOG}"
  kkp::wait_components() { printf 'wait\n' >> "${POOLS_LOG}"; }
  kkp::list_machinedeployments() { printf '[]\n'; }
  _build_machinedeployment_json() { printf '%s' "${1}"; }
  kkp::create_machinedeployment() { printf 'create %s\n' "${3}" >> "${POOLS_LOG}"; }
  POOLS_SPEC="${BATS_TEST_TMPDIR}/pools.lok8s.yaml"
  cp "${BATS_TEST_TMPDIR}/kkp-cluster.lok8s.yaml" "${POOLS_SPEC}"
}

@test "_create_worker_pools creates each pool of the spec" {
  command -v yq &>/dev/null || skip "yq required"
  _pools_setup
  yq -i '.spec.workers = {"pool-a": {"replicas": 1, "flavor": "cpx31"}, "pool-b": {"replicas": 2, "flavor": "cpx31"}}' "${POOLS_SPEC}"
  run _create_worker_pools proj-1 c1 "${POOLS_SPEC}" hetzner
  assert_success
  run cat "${POOLS_LOG}"
  assert_output "wait
create pool-a
create pool-b"
}

@test "_create_worker_pools stops when a read of the worker pools fails, ends early or repeats a name, before the gate and any create" {
  command -v yq &>/dev/null || skip "yq required"
  _pools_setup
  local case dir="${BATS_TEST_TMPDIR}/stubyq" saved_path="${PATH}"
  # pool-a and pool-ab: a list cut after its first name, or that gives it
  # twice, still names a pool of the spec each time.
  yq -i '.spec.workers = {"pool-a": {"replicas": 1, "flavor": "cpx31"}, "pool-ab": {"replicas": 1, "flavor": "cpx31"}}' "${POOLS_SPEC}"
  for case in 'kind:fail' 'kind:empty' 'kind:word' 'kind:okfail' 'keys | length:fail' 'keys | length:empty' \
    'keys | length:word' 'keys | length:octal' 'keys | length:okfail' 'keys | length:byte' 'keys | .[]:fail' \
    'keys | .[]:empty' 'keys | .[]:first' 'keys | .[]:twice' 'keys | .[]:cut' 'keys | .[]:okfail'; do
    yq_stub "${dir}" ".spec.workers // {} | ${case%:*}" "${case##*:}"
    PATH="${dir}:${saved_path}"
    run _create_worker_pools proj-1 c1 "${POOLS_SPEC}" hetzner
    PATH="${saved_path}"
    assert_failure
    assert_output --partial "[error] cannot read the worker pools (spec.workers) of ${POOLS_SPEC}"
    [ ! -s "${POOLS_LOG}" ] || { echo "the gate or a create ran after ${case}" >&2; return 1; }
  done
}

@test "_create_worker_pools skips an empty pool name, also as the last pool, as the Go driver does" {
  command -v yq &>/dev/null || skip "yq required"
  _pools_setup
  yq -i '.spec.workers = {"pool-a": {"replicas": 1, "flavor": "cpx31"}, "": {"replicas": 1, "flavor": "cpx31"}}' "${POOLS_SPEC}"
  run _create_worker_pools proj-1 c1 "${POOLS_SPEC}" hetzner
  assert_success
  run cat "${POOLS_LOG}"
  assert_output "wait
create pool-a"
}

@test "_create_worker_pools stops on a spec.workers it cannot read whole, before any create" {
  command -v yq &>/dev/null || skip "yq required"
  _pools_setup
  local case
  for case in 'add:    "pool-1\\npool-b": {flavor: cpx31}\n    pool-b: {flavor: cpx31}' 'add:    "pool-b\\0": {flavor: cpx31}' \
    'add:    1: {flavor: cpx31}\n    "1": {flavor: cpx31}' 'set:[pool-1]' 'set:pool-1' 'alias:'; do
    _workers_case "${BATS_TEST_TMPDIR}/kkp-cluster.lok8s.yaml" "${POOLS_SPEC}" "${case}"
    run _create_worker_pools proj-1 c1 "${POOLS_SPEC}" hetzner
    assert_failure
    assert_output --partial "[error] cannot read the worker pools (spec.workers) of ${POOLS_SPEC}"
    [ ! -s "${POOLS_LOG}" ] || { echo "a create ran for ${case}" >&2; return 1; }
  done
}

@test "_create_worker_pools skips a pool that exists in a long list when no temp file can be written" {
  # The match against the existing pools ran grep on a here-string. A list
  # this long needs a temp file; when it cannot get one, grep does not run
  # and the pool was created again. The stubs print to stdout: the file
  # size limit stops each write to a file.
  command -v yq &>/dev/null || skip "yq required"
  command -v jq &>/dev/null || skip "jq required"
  _pools_setup
  yq -i '.spec.workers = {"pool-a": {"replicas": 1, "flavor": "cpx31"}}' "${POOLS_SPEC}"
  kkp::wait_components() { printf 'wait\n'; }
  kkp::create_machinedeployment() { printf 'create %s\n' "${3}"; }
  kkp::list_machinedeployments() {
    local i
    {
      printf '['
      for (( i = 1; i <= 5000; i++ )); do printf '{"name":"existing-pool-%s"},' "${i}"; done
      printf '{"name":"pool-a"}]\n'
    }
  }
  run no_temp_files _create_worker_pools proj-1 c1 "${POOLS_SPEC}" hetzner
  assert_success
  assert_output "wait"
}

@test "driver::provision refuses a spec.workers it cannot read before it creates the cluster" {
  source "${_PROJECT_ROOT}/.lok8s/drivers/kkp/main"
  export PATH_CLUSTERS="${BATS_TEST_TMPDIR}/clusters"
  export HCLOUD_TOKEN="test-hcloud-token"
  mkdir -p "${PATH_CLUSTERS}/d.example"
  cp "${BATS_TEST_TMPDIR}/kkp-cluster.lok8s.yaml" "${PATH_CLUSTERS}/d.example/cluster.lok8s.yaml"
  yq -i '.spec.workers = ["pool-1"]' "${PATH_CLUSTERS}/d.example/cluster.lok8s.yaml"
  curl() { printf '%s\n' "$*" >> "${BATS_TEST_TMPDIR}/curl.log"; printf '{"id":"c1"}\n201'; }
  # A run that gets past the read stops at the wait, with the create done.
  kkp::wait_ready() { return 1; }
  run driver::provision d.example
  assert_failure
  assert_output --partial "[error] cannot read the worker pools (spec.workers) of ${PATH_CLUSTERS}/d.example/cluster.lok8s.yaml"
  [ ! -e "${BATS_TEST_TMPDIR}/curl.log" ]
  [ ! -e "${PATH_CLUSTERS}/d.example/.kkp/cluster_id" ]
}

@test "_create_worker_pools stops on a list of machine deployments it cannot read, before any create" {
  command -v yq &>/dev/null || skip "yq required"
  command -v jq &>/dev/null || skip "jq required"
  _pools_setup
  yq -i '.spec.workers = {"pool-a": {"replicas": 1, "flavor": "cpx31"}}' "${POOLS_SPEC}"
  local body
  for body in FAIL '' '   ' '[] []' '[{"name":"pool-a"}' 'null' '[{"name":5}]' '{"name":"pool-a"}' \
    '[{"name":"pool-a\u0000"}]' '[{"name":"pool-a"},"x"]'; do
    LIST_BODY="${body}"
    kkp::list_machinedeployments() {
      [[ "${LIST_BODY}" != FAIL ]] || return 1
      printf '%s\n' "${LIST_BODY}"
    }
    : > "${POOLS_LOG}"
    run _create_worker_pools proj-1 c1 "${POOLS_SPEC}" hetzner
    assert_failure
    assert_output --partial "[error] cannot read the machine deployments of KKP cluster c1, so lo creates no worker pool"
    run cat "${POOLS_LOG}"
    assert_output "wait"
  done
}

@test "_create_worker_pools matches an existing pool by its bytes, also under nocasematch" {
  command -v yq &>/dev/null || skip "yq required"
  command -v jq &>/dev/null || skip "jq required"
  _pools_setup
  yq -i '.spec.workers = {"pool-a": {"replicas": 1, "flavor": "cpx31"}}' "${POOLS_SPEC}"
  kkp::list_machinedeployments() { printf '%s\n' '[{"name":"Pool-A"}]'; }
  shopt -s nocasematch
  run _create_worker_pools proj-1 c1 "${POOLS_SPEC}" hetzner
  shopt -u nocasematch
  assert_success
  run cat "${POOLS_LOG}"
  assert_output "wait
create pool-a"
}

@test "_create_worker_pools stops on a list output that jq ends early, before any create" {
  # The list holds pool-b and pool-a. A jq that gives only part of its
  # output and exits 0 made the list read as pool-b only, and pool-a was
  # created again.
  command -v yq &>/dev/null || skip "yq required"
  command -v jq &>/dev/null || skip "jq required"
  _pools_setup
  yq -i '.spec.workers = {"pool-a": {"replicas": 1, "flavor": "cpx31"}}' "${POOLS_SPEC}"
  kkp::list_machinedeployments() { printf '%s\n' '[{"name":"pool-b"},{"name":"pool-a"}]'; }
  local mode dir="${BATS_TEST_TMPDIR}/stubjq" saved_path="${PATH}"
  for mode in first cut okfail; do
    yq_stub "${dir}" 'machine deployments' "${mode}" jq
    : > "${POOLS_LOG}"
    PATH="${dir}:${saved_path}"
    run _create_worker_pools proj-1 c1 "${POOLS_SPEC}" hetzner
    PATH="${saved_path}"
    assert_failure
    assert_output --partial "[error] cannot read the machine deployments of KKP cluster c1, so lo creates no worker pool"
    run cat "${POOLS_LOG}"
    assert_output "wait"
  done
}

@test "_create_worker_pools reads a name with a Unicode control (NEL) as a name, as Go does: only ASCII controls stop the list" {
  command -v yq &>/dev/null || skip "yq required"
  command -v jq &>/dev/null || skip "jq required"
  _pools_setup
  yq -i '.spec.workers = {"pool-a": {"replicas": 1, "flavor": "cpx31"}}' "${POOLS_SPEC}"
  kkp::list_machinedeployments() { printf '%s\n' '[{"name":"pool-a\u0085"}]'; }
  run _create_worker_pools proj-1 c1 "${POOLS_SPEC}" hetzner
  assert_success
  run cat "${POOLS_LOG}"
  assert_output "wait
create pool-a"
}
