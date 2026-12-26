#!/usr/bin/env bats
# kubehz_shared_test.bats — unit tests for hosting: shared (kubehz Spaces)
#
# The curl mock is keyed on "<METHOD> <path>" and answers with the api's
# enveloped shapes; every response carries the trailing status line the
# -w $'\n%{http_code}' contract in kubehz::space_api expects.

setup() {
  load "../test_helper"
  setup_tmpdir

  export PATH_BASE="${BATS_TEST_TMPDIR}"

  import() { :; }
  export -f import

  source "${_PROJECT_ROOT}/.lok8s/utils/verbose.sh"
  source "${_PROJECT_ROOT}/.lok8s/utils/http.sh"
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main"
  # The ticket writer checks the node name with node::assert_node_name;
  # libs/kubehz/main imports node in lo, and import is a no-op here.
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/node"

  # A mint writes its ticket file below the test's own tree, never into the
  # host's temp dir.
  export TMPDIR="${BATS_TEST_TMPDIR}/tmp"
  mkdir -p "${TMPDIR}"

  mkdir -p "${BATS_TEST_TMPDIR}/clusters/acme.example.org"
  touch "${BATS_TEST_TMPDIR}/clusters/acme.example.org/cluster.lok8s.yaml"

  export LOK8S_KUBEHZ_API_URL="https://api.example.test"
  export KUBEHZ_TOKEN="khz_test_token"

  # A no-op sleep keeps the wait loops instant.
  sleep() { :; }
  export -f sleep
}

teardown() {
  # A server of tests/lib/http_stub.bash that a failed test left running.
  [[ -z "${STUB_PID:-}" ]] || kill "${STUB_PID}" 2>/dev/null || :
  teardown_tmpdir
}

# yq mock for a spec with an explicit space block + two declared machines.
# The limits block is the space: nodes 3, namespaces 2, object cap 128 KiB.
yq_space_spec() {
  yq() {
    case "$2" in
      '.spec.kubehz.space.slug // ""')   echo "acme" ;;
      '.spec.kubehz.space.name // ""')   echo "Acme Prod" ;;
      '.spec.kubehz.space.region // ""') echo "" ;;
      '.spec.kubehz.space.plan // ""')   echo "" ;;
      '.spec.kubehz.space.limits.nodes | type')        echo '!!int' ;;
      '.spec.kubehz.space.limits.namespaces | type')   echo '!!int' ;;
      '.spec.kubehz.space.limits.objectCapKiB | type') echo '!!int' ;;
      '.spec.kubehz.space.limits.nodes')        echo "3" ;;
      '.spec.kubehz.space.limits.namespaces')   echo "2" ;;
      '.spec.kubehz.space.limits.objectCapKiB') echo "128" ;;
      '.spec.kubehz.space.nodes[]?')     printf 'worker-1\nworker-2\n' ;;
      *) echo "" ;;
    esac
  }
  export -f yq
}

# yq mock with NO space block at all — every default must hold.
yq_space_defaults() {
  yq() {
    case "$2" in
      '.spec.kubehz.space.nodes[]?') : ;;
      *'| type') echo '!!null' ;;
      *'// ""'*) echo "" ;;
      *) echo "" ;;
    esac
  }
  export -f yq
}

# yq mock with ONE limits field set to a value the caller names.
# Usage: yq_space_field <field> <type> <value>
yq_space_field() {
  export _SPACE_FIELD="$1" _SPACE_TYPE="$2" _SPACE_VALUE="$3"
  yq() {
    case "$2" in
      ".spec.kubehz.space.limits.${_SPACE_FIELD} | type") echo "${_SPACE_TYPE}" ;;
      ".spec.kubehz.space.limits.${_SPACE_FIELD}")        echo "${_SPACE_VALUE}" ;;
      '.spec.kubehz.space.nodes[]?') : ;;
      *'| type') echo '!!null' ;;
      *'// ""'*) echo "" ;;
      *) echo "" ;;
    esac
  }
  export -f yq
}

# ── validate_config: the hosting enum ────────────────────

@test "validate_config: accepts hosting=shared with apiUrl and kind Kubehz" {
  yq() {
    _kind_read_reply "Kubehz" "$@" && return
    case "$2" in
      *) echo "" ;;
    esac
  }
  export -f yq
  export LOK8S_SPEC_FILE="${BATS_TEST_TMPDIR}/clusters/acme.example.org/cluster.lok8s.yaml"
  LOK8S_KUBEHZ_HOSTING="shared" LOK8S_KUBEHZ_ACCESS="none"
  LOK8S_KUBEHZ_API_URL="https://api.example.test"

  run kubehz::validate_config
  assert_success
}

@test "validate_config: rejects hosting=shared without apiUrl" {
  export LOK8S_SPEC_FILE="${BATS_TEST_TMPDIR}/clusters/acme.example.org/cluster.lok8s.yaml"
  LOK8S_KUBEHZ_HOSTING="shared" LOK8S_KUBEHZ_ACCESS="none" LOK8S_KUBEHZ_API_URL=""

  run kubehz::validate_config
  assert_failure
  assert_output --partial "apiUrl is required when hosting: shared"
}

@test "validate_config: rejects hosting=shared with a non-Kubehz kind" {
  yq() {
    _kind_read_reply "KubeOne" "$@" && return
    case "$2" in
      *) echo "" ;;
    esac
  }
  export -f yq
  export LOK8S_SPEC_FILE="${BATS_TEST_TMPDIR}/clusters/acme.example.org/cluster.lok8s.yaml"
  LOK8S_KUBEHZ_HOSTING="shared" LOK8S_KUBEHZ_ACCESS="none"
  LOK8S_KUBEHZ_API_URL="https://api.example.test"

  run kubehz::validate_config
  assert_failure
  assert_output --partial "requires kind: Kubehz"
}

@test "validate_config: rejects kind Kubehz without hosting=shared" {
  yq() {
    _kind_read_reply "Kubehz" "$@" && return
    case "$2" in
      *) echo "" ;;
    esac
  }
  export -f yq
  export LOK8S_SPEC_FILE="${BATS_TEST_TMPDIR}/clusters/acme.example.org/cluster.lok8s.yaml"
  LOK8S_KUBEHZ_HOSTING="self" LOK8S_KUBEHZ_ACCESS="none" LOK8S_KUBEHZ_API_URL=""

  run kubehz::validate_config
  assert_failure
  assert_output --partial "kind: Kubehz requires spec.kubehz.hosting: shared"
}

@test "validate_config: still rejects an unknown hosting value" {
  LOK8S_KUBEHZ_HOSTING="communal" LOK8S_KUBEHZ_ACCESS="none" LOK8S_KUBEHZ_API_URL=""

  run kubehz::validate_config
  assert_failure
  assert_output --partial "invalid spec.kubehz.hosting"
}

# ── space_config: defaults ───────────────────────────────

@test "space_config: slug defaults to the domain's first label, name to slug" {
  yq_space_defaults

  kubehz::space_config "acme.example.org" "/dev/null"

  [ "${LOK8S_SPACE_SLUG}" = "acme" ]
  [ "${LOK8S_SPACE_NAME}" = "acme" ]
  [ "${#LOK8S_SPACE_NODES[@]}" -eq 0 ]
  # No limits block: no number is set, so none is sent.
  [ -z "${LOK8S_SPACE_MAX_NODES}" ]
  [ -z "${LOK8S_SPACE_MAX_NAMESPACES}" ]
  [ -z "${LOK8S_SPACE_MAX_OBJECT_KIB}" ]
}

# ── space_limits: the three numbers and their bounds ─────

@test "space_limits: reads the three numbers the limits block sets" {
  yq_space_spec

  kubehz::space_limits "/dev/null"

  [ "${LOK8S_SPACE_MAX_NODES}" -eq 3 ]
  [ "${LOK8S_SPACE_MAX_NAMESPACES}" -eq 2 ]
  [ "${LOK8S_SPACE_MAX_OBJECT_KIB}" -eq 128 ]
}

# Only the SHAPE is local: a whole number, 1 or more. Zero and a negative
# number can never be a ceiling, so they die here.
@test "space_limits: refuses zero nodes" {
  yq_space_field nodes '!!int' 0

  run kubehz::space_limits "/dev/null"
  assert_failure
  assert_output --partial "invalid spec.kubehz.space.limits.nodes: 0 (expected a whole number of 1 or more)"
}

@test "space_limits: refuses a negative node count" {
  yq_space_field nodes '!!int' -1

  run kubehz::space_limits "/dev/null"
  assert_failure
  assert_output --partial "invalid spec.kubehz.space.limits.nodes: -1 (expected a whole number of 1 or more)"
}

@test "space_limits: refuses a zero object cap" {
  yq_space_field objectCapKiB '!!int' 0

  run kubehz::space_limits "/dev/null"
  assert_failure
  assert_output --partial "invalid spec.kubehz.space.limits.objectCapKiB: 0 (expected a whole number of 1 or more)"
}

# A fraction and a boolean are scalars: the refusal names the value the spec
# carries, the same as a word does. Only a list and a map have no value to
# name. The Go twin pins the same three.
@test "space_limits: names the value of a fraction" {
  yq_space_field nodes '!!float' 2.5

  run kubehz::space_limits "/dev/null"
  assert_failure
  assert_output --partial "invalid spec.kubehz.space.limits.nodes: 2.5 (expected a whole number of 1 or more)"
}

@test "space_limits: names the value of a boolean" {
  yq_space_field nodes '!!bool' true

  run kubehz::space_limits "/dev/null"
  assert_failure
  assert_output --partial "invalid spec.kubehz.space.limits.nodes: true (expected a whole number of 1 or more)"
}

@test "space_limits: a map under a limit has no value to name" {
  yq_space_field nodes '!!map' ''

  run kubehz::space_limits "/dev/null"
  assert_failure
  assert_output --partial "invalid spec.kubehz.space.limits.nodes: expected a whole number of 1 or more"
}

# The contract is digits only: no sign, no spaces. The Go twin follows this
# tree, not strconv's leniency.
@test "space_limits: refuses a leading plus" {
  yq_space_field nodes '!!str' '+5'

  run kubehz::space_limits "/dev/null"
  assert_failure
  assert_output --partial "invalid spec.kubehz.space.limits.nodes: +5 (expected a whole number of 1 or more)"
}

@test "space_limits: refuses a padded value" {
  yq_space_field nodes '!!str' ' 5 '

  run kubehz::space_limits "/dev/null"
  assert_failure
  assert_output --partial "invalid spec.kubehz.space.limits.nodes:  5  (expected a whole number of 1 or more)"
}

# Past the strconv range the Go twin parses. `(( ))` would wrap silently here.
@test "space_limits: refuses a value past the integer range" {
  yq_space_field nodes '!!int' 99999999999999999999

  run kubehz::space_limits "/dev/null"
  assert_failure
  assert_output --partial "invalid spec.kubehz.space.limits.nodes: 99999999999999999999 (expected a whole number of 1 or more)"
}

# A leading zero is NOT octal. `(( 008 ))` would print `value too great for
# base`; both trees read eight and print eight.
@test "space_limits: a leading zero is a decimal, not an octal" {
  yq_space_field nodes '!!int' 008

  run kubehz::space_limits "/dev/null"
  assert_success
  refute_output --partial "value too great for base"

  yq_space_field nodes '!!int' 008
  kubehz::space_limits "/dev/null"
  [ "${LOK8S_SPACE_MAX_NODES}" = "8" ]
}

# There is NO local upper bound any more. What an account may ask for differs
# per account and extra resources are bought, so a number the platform will
# refuse still leaves this CLI: the api answers with the account's real
# ceiling. All three were refused locally before.
@test "space_limits: accepts a node count the platform will refuse" {
  yq_space_field nodes '!!int' 6

  run kubehz::space_limits "/dev/null"
  assert_success
}

@test "space_limits: accepts a namespace count the platform will refuse" {
  yq_space_field namespaces '!!int' 4

  run kubehz::space_limits "/dev/null"
  assert_success
}

@test "space_limits: accepts an object cap the platform will refuse" {
  yq_space_field objectCapKiB '!!int' 513

  run kubehz::space_limits "/dev/null"
  assert_success
}

# A spec that names no number leaves every one of them EMPTY: lo holds no
# default of its own, and an empty value is left out of the request.
@test "space_limits: a spec with no limits block sets no number" {
  yq_space_defaults

  kubehz::space_limits "/dev/null"

  [ -z "${LOK8S_SPACE_MAX_NODES}" ]
  [ -z "${LOK8S_SPACE_MAX_NAMESPACES}" ]
  [ -z "${LOK8S_SPACE_MAX_OBJECT_KIB}" ]
}

# ANY plan node is a plan. yq's `//` reads `false` and `""` as absent, so a
# check built on it would let those two specs through unrefused. The Go twin
# pins the same set.
yq_space_plan_type() {
  export _PLAN_TYPE="$1"
  yq() {
    case "$2" in
      '.spec.kubehz.space.plan | type') echo "${_PLAN_TYPE}" ;;
      *'| type') echo '!!null' ;;
      *) echo "" ;;
    esac
  }
  export -f yq
}

@test "space_limits: refuses a retired plan" {
  local t
  for t in '!!str' '!!bool' '!!int' '!!map'; do
    yq_space_plan_type "${t}"

    run kubehz::space_limits "/dev/null"
    assert_failure
    assert_output --partial "spec.kubehz.space.plan is not valid: space plans are retired"
    assert_output --partial "spec.kubehz.space.limits.objectCapKiB instead."
  done
}

@test "space_limits: an explicit null plan is not a plan" {
  yq_space_plan_type '!!null'

  run kubehz::space_limits "/dev/null"
  assert_success
}

@test "space_limits: a list under limits.nodes names both fields" {
  yq_space_field nodes '!!seq' ''

  run kubehz::space_limits "/dev/null"
  assert_failure
  assert_output --partial "spec.kubehz.space.limits.nodes is a list: it is the node ceiling"
  assert_output --partial "Set spec.kubehz.space.limits.nodes to a whole number of 1 or more."
  assert_output --partial "The machine names stay under spec.kubehz.space.nodes."
}

@test "space_config: the machine-name list under space.nodes is untouched" {
  yq_space_spec

  kubehz::space_config "acme.example.org" "/dev/null"

  [ "${#LOK8S_SPACE_NODES[@]}" -eq 2 ]
  [ "${LOK8S_SPACE_NODES[0]}" = "worker-1" ]
}

# ── provision: create → wait → mint per node ─────────────

@test "provision_shared: creates the space, waits Active, mints one ticket per declared node" {
  yq_space_spec
  curl() {
    local method="GET" url=""
    while (( $# )); do
      case "$1" in
        -X) method="$2"; shift 2 ;;
        https://*) url="$1"; shift ;;
        -d) shift 2 ;;
        *) shift ;;
      esac
    done
    case "${method} ${url##*api.example.test}" in
      "GET /api/spaces")
        printf '{"ok":true,"data":[]}\n200' ;;
      "POST /api/spaces")
        printf '{"ok":true,"data":{"id":"sp-123","slug":"acme","status":"Pending"}}\n201' ;;
      "GET /api/spaces/sp-123")
        printf '{"ok":true,"data":{"id":"sp-123","status":"Active"}}\n200' ;;
      "POST /api/spaces/sp-123/join-token")
        printf '{"ok":true,"data":{"token":"a1b2c3.d4e5f6g7h8i9j0k1","nodeName":"w","expiresAt":"2026-08-07T20:00:00Z"}}\n201' ;;
      *)
        printf '{"ok":false}\n500' ;;
    esac
  }
  export -f curl

  run kubehz::provision_shared "acme.example.org" "/dev/null"
  assert_success
  assert_output --partial "Space 'acme' is Active (id: sp-123)"
  assert_output --partial "worker-1"
  assert_output --partial "worker-2"
  # Two nodes declared → two ticket files; stdout repeats neither ticket.
  local ticket
  ticket=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  refute_output --partial "${ticket}"
  [ "$(grep -c ', mode 0600)$' <<<"${output}")" -eq 2 ]
  local node files
  for node in worker-1 worker-2; do
    files=("${TMPDIR}"/kubehz-join-*/"kubehz-join-${node}.token")
    [ "${#files[@]}" -eq 1 ]
    [ -f "${files[0]}" ]
  done
}

# The curl mock of the two trace probes below: the space list holds
# STUB_SPACE_LIST, a create makes sp-123, sp-123 is Active, the kubeconfig
# route is absent, and a join ticket of sp-123 is STUB_TICKET. A line
# "bearer" goes to BEARERS for each call whose config on stdin holds the
# bearer of KUBEHZ_TOKEN (its value when the helper runs: curl gets no
# KUBEHZ_TOKEN in its environment).
_shared_bearer_curl() {
  export BEARERS="${BATS_TEST_TMPDIR}/bearers" STUB_WANT_BEARER="${KUBEHZ_TOKEN}"
  : > "${BEARERS}"
  curl() {
    local method="GET" url="" cfg=""
    [[ " $* " != *" -K - "* ]] || cfg="$(cat)"
    [[ "${cfg}" != *"Bearer ${STUB_WANT_BEARER}"* ]] || echo "bearer" >> "${BEARERS}"
    while (( $# )); do
      case "$1" in
        -X) method="$2"; shift 2 ;;
        https://*) url="$1"; shift ;;
        -d) shift 2 ;;
        *) shift ;;
      esac
    done
    case "${method} ${url##*api.example.test}" in
      "GET /api/spaces")
        printf '{"ok":true,"data":%s}\n200' "${STUB_SPACE_LIST}" ;;
      "POST /api/spaces")
        printf '{"ok":true,"data":{"id":"sp-123","slug":"acme","status":"Pending"}}\n201' ;;
      "GET /api/spaces/sp-123")
        printf '{"ok":true,"data":{"id":"sp-123","status":"Active"}}\n200' ;;
      "POST /api/spaces/sp-123/join-token")
        printf '{"ok":true,"data":{"token":"%s","nodeName":"w","expiresAt":"2026-08-07T20:00:00Z"}}\n201' "${STUB_TICKET}" ;;
      *)
        printf '{"ok":false}\n500' ;;
    esac
  }
  export -f curl
}

# kubehz::provision_shared checks KUBEHZ_TOKEN as ${KUBEHZ_TOKEN:+set}: the
# check never expands the token. Under a caller's trace, and under a
# caller's functrace or errtrace with a trap that turns tracing on again
# (assert_no_trace_leak), the create, the wait and the two mints show no
# bearer and no ticket.
@test "trace: provision_shared under a caller's trace or trap shows no token and no ticket" {
  yq_space_spec
  local canary="shared_trace_canary_81d0" ticket
  ticket=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  export KUBEHZ_TOKEN="khzt_${canary}" STUB_SPACE_LIST='[]' STUB_TICKET="${ticket}"
  _shared_bearer_curl
  _provision_run() { echo run >> "${BEARERS}"; kubehz::provision_shared acme.example.org /dev/null; echo end >> "${BEARERS}"; }
  assert_no_trace_leak "${canary}" _provision_run
  ! grep -rqF -- "${canary}" "${BATS_TEST_TMPDIR}"/trace.* || fail "a file of the trace runs holds the token"
  ! grep -rqF -- "${ticket}" "${BATS_TEST_TMPDIR}"/trace.* || fail "a file of the trace runs holds the ticket"
  # The bearer was in flight in each run: the list, the create, the wait,
  # the kubeconfig read and the two mints.
  assert_equal "$(trace_run_counts "${BEARERS}" '^bearer$')" "6 6 6 6 6 0"
}

# kubehz::join checks KUBEHZ_TOKEN as ${KUBEHZ_TOKEN:+set}, as
# provision_shared does: the lookup and the mint show no bearer and no
# ticket.
@test "trace: join under a caller's trace or trap shows no token and no ticket" {
  export PATH_CLUSTERS="${BATS_TEST_TMPDIR}/clusters" DOMAIN_NAME="acme.example.org"
  yq() {
    case "$2" in
      '.spec.kubehz.hosting // "self"')           echo "shared" ;;
      '.spec.kubehz.apiUrl // ""')                echo "https://api.example.test" ;;
      '.spec.kubehz.access')                      echo "null" ;;
      '.spec.kubehz.connectHcloudToken // false') echo "false" ;;
      '.spec.kubehz.agent // "cronjob"')          echo "cronjob" ;;
      '.spec.kubehz.space.nodes[]?')              : ;;
      *'| type')                                  echo '!!null' ;;
      *) echo "" ;;
    esac
  }
  export -f yq
  # argsh `:args` is absent in bats: the node name is the first argument.
  :args() { node="${2:-}"; }
  export -f :args
  local canary="join_trace_canary_47b2" ticket
  ticket=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  export KUBEHZ_TOKEN="khzt_${canary}" STUB_TICKET="${ticket}"
  export STUB_SPACE_LIST='[{"id":"sp-123","slug":"acme","status":"Active"}]'
  _shared_bearer_curl
  _join_run() { echo run >> "${BEARERS}"; kubehz::join worker-1; echo end >> "${BEARERS}"; }
  assert_no_trace_leak "${canary}" _join_run
  ! grep -rqF -- "${canary}" "${BATS_TEST_TMPDIR}"/trace.* || fail "a file of the trace runs holds the token"
  ! grep -rqF -- "${ticket}" "${BATS_TEST_TMPDIR}"/trace.* || fail "a file of the trace runs holds the ticket"
  # The bearer was in flight in each run: the space list and the mint.
  assert_equal "$(trace_run_counts "${BEARERS}" '^bearer$')" "2 2 2 2 2 0"
}

# A curl mock that saves the create body to ${CURL_BODY}.
curl_capture_create() {
  CURL_BODY="${BATS_TEST_TMPDIR}/body"
  export CURL_BODY
  curl() {
    local method="GET" url="" body=""
    while (( $# )); do
      case "$1" in
        -X) method="$2"; shift 2 ;;
        https://*) url="$1"; shift ;;
        -d) body="$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    case "${method} ${url##*api.example.test}" in
      "GET /api/spaces")
        printf '{"ok":true,"data":[]}\n200' ;;
      "POST /api/spaces")
        printf '%s' "${body}" > "${CURL_BODY}"
        printf '{"ok":true,"data":{"id":"sp-123"}}\n201' ;;
      *)
        printf '{"ok":false}\n500' ;;
    esac
  }
  export -f curl
}

@test "space_ensure: the create body carries the three numbers" {
  yq_space_spec
  curl_capture_create

  kubehz::space_config "acme.example.org" "/dev/null"
  run kubehz::space_ensure "acme.example.org" "/dev/null"
  assert_success
  # Byte for byte what the Go twin sends (TestProvisionSharedCreatesWaitsMints).
  run cat "${CURL_BODY}"
  assert_output '{"name":"Acme Prod","slug":"acme","maxNodes":3,"maxNamespaces":2,"maxObjectKiB":128}'
}

# A limit the spec does not name is LEFT OUT of the create body. lo holds no
# default of its own, so the api applies the platform's — and a value the
# account may later have more of is never pinned by this CLI. The Go twin
# sends the same bytes (TestProvisionSharedOmitsTheLimitsTheSpecLeavesOut).
@test "space_ensure: a limit the spec leaves out is not in the create body" {
  yq() {
    case "$2" in
      '.spec.kubehz.space.slug // ""')   echo "acme" ;;
      '.spec.kubehz.space.name // ""')   echo "Acme Prod" ;;
      '.spec.kubehz.space.limits.namespaces | type') echo '!!int' ;;
      '.spec.kubehz.space.limits.namespaces')        echo "2" ;;
      '.spec.kubehz.space.nodes[]?') : ;;
      *'| type') echo '!!null' ;;
      *) echo "" ;;
    esac
  }
  export -f yq
  curl_capture_create

  kubehz::space_config "acme.example.org" "/dev/null"
  run kubehz::space_ensure "acme.example.org" "/dev/null"
  assert_success
  run cat "${CURL_BODY}"
  assert_output '{"name":"Acme Prod","slug":"acme","maxNamespaces":2}'
}

@test "space_ensure: a spec with no limits block sends none of the three" {
  yq_space_defaults
  curl_capture_create

  kubehz::space_config "acme.example.org" "/dev/null"
  run kubehz::space_ensure "acme.example.org" "/dev/null"
  assert_success
  run cat "${CURL_BODY}"
  assert_output '{"name":"acme","slug":"acme"}'
}

@test "provision_shared: adopts an existing space instead of re-creating" {
  yq_space_defaults
  CURL_POSTS="${BATS_TEST_TMPDIR}/posts"
  export CURL_POSTS
  curl() {
    local method="GET" url=""
    while (( $# )); do
      case "$1" in
        -X) method="$2"; shift 2 ;;
        https://*) url="$1"; shift ;;
        -d) shift 2 ;;
        *) shift ;;
      esac
    done
    [[ "${method}" == "POST" ]] && echo "${url}" >> "${CURL_POSTS}"
    case "${method} ${url##*api.example.test}" in
      "GET /api/spaces")
        printf '{"ok":true,"data":[{"id":"sp-777","slug":"acme","status":"Active"}]}\n200' ;;
      "GET /api/spaces/sp-777")
        printf '{"ok":true,"data":{"id":"sp-777","status":"Active"}}\n200' ;;
      *)
        printf '{"ok":false}\n500' ;;
    esac
  }
  export -f curl

  run kubehz::provision_shared "acme.example.org" "/dev/null"
  assert_success
  assert_output --partial "Space 'acme' is Active (id: sp-777)"
  # Adoption must be read-only: no POST may have fired.
  [ ! -f "${CURL_POSTS}" ]
}

@test "provision_shared: renders the capacity rejection on NO_SHARD_AVAILABLE" {
  yq_space_defaults
  curl() {
    local method="GET" url=""
    while (( $# )); do
      case "$1" in
        -X) method="$2"; shift 2 ;;
        https://*) url="$1"; shift ;;
        -d) shift 2 ;;
        *) shift ;;
      esac
    done
    case "${method} ${url##*api.example.test}" in
      "GET /api/spaces")
        printf '{"ok":true,"data":[]}\n200' ;;
      "POST /api/spaces")
        printf '{"ok":false,"data":{"code":"NO_SHARD_AVAILABLE","message":"no capacity"}}\n409' ;;
      *)
        printf '{"ok":false}\n500' ;;
    esac
  }
  export -f curl

  run kubehz::provision_shared "acme.example.org" "/dev/null"
  assert_failure
  assert_output --partial "no shared control plane has room"
  assert_output --partial "hosting: self"
}

# One curl mock for the limit refusals: the create answers the code, the
# status and the message the caller names. jq builds the body, so a message
# may carry quotes, backslashes, control characters and newlines.
# Usage: curl_space_refusal <code> <status> [message] [help]
curl_space_refusal() {
  _REFUSE_BODY=$(jq -nc --arg c "$1" --arg m "${3:-}" --arg h "${4:-}" \
    '{ok: false, data: {code: $c, message: $m, help: $h}}')
  export _REFUSE_BODY _REFUSE_STATUS="$2"
  curl() {
    local method="GET" url=""
    while (( $# )); do
      case "$1" in
        -X) method="$2"; shift 2 ;;
        https://*) url="$1"; shift ;;
        -d) shift 2 ;;
        *) shift ;;
      esac
    done
    case "${method} ${url##*api.example.test}" in
      "GET /api/spaces")
        printf '{"ok":true,"data":[]}\n200' ;;
      "POST /api/spaces")
        printf '%s\n%s' "${_REFUSE_BODY}" "${_REFUSE_STATUS}" ;;
      *)
        printf '{"ok":false}\n500' ;;
    esac
  }
  export -f curl
}

# The ACCOUNT's ceiling differs per account and extra resources are bought, so
# the api's own message is the only place the real numbers exist. lo prints it,
# adds the values it sent, and names the next step.
@test "provision_shared: the free refusal prints the api message and help" {
  yq_space_spec
  curl_space_refusal SPACE_LIMITS_ABOVE_FREE 403 \
    "A free account allows 2 nodes, 1 namespace and an object cap of 256 KiB for one space: maxNodes is 3, the limit is 2" \
    "Add a payment method to the account, or lower the values."

  run kubehz::provision_shared "acme.example.org" "/dev/null"
  assert_failure
  assert_output --partial "kubehz refused the space limits (nodes 3, namespaces 2, object cap 128 KiB): A free account allows 2 nodes, 1 namespace and an object cap of 256 KiB for one space: maxNodes is 3, the limit is 2"
  assert_output --partial "  Add a payment method to the account, or lower the values."
  assert_output --partial "Decrease the values in spec.kubehz.space.limits, or raise the ceiling"
  assert_output --partial "of the account in the kubehz dashboard."
}

@test "provision_shared: the shared refusal prints the api message" {
  yq_space_spec
  curl_space_refusal SPACE_LIMITS_ABOVE_SHARED 400 \
    "This account allows 5 nodes, 3 namespaces and an object cap of 512 KiB for one space: maxNodes is 9, the limit is 5" \
    "Lower the values, or create a hosted control plane for a larger cluster."

  run kubehz::provision_shared "acme.example.org" "/dev/null"
  assert_failure
  assert_output --partial "kubehz refused the space limits (nodes 3, namespaces 2, object cap 128 KiB): This account allows 5 nodes, 3 namespaces and an object cap of 512 KiB for one space: maxNodes is 9, the limit is 5"
  assert_output --partial "  Lower the values, or create a hosted control plane for a larger cluster."
  assert_output --partial "plane: set spec.kubehz.hosting to hosted."
}

# An api that sends the code alone still gets a usable line. The fallback
# states NO number: lo does not know the account's ceiling.
@test "provision_shared: the free refusal falls back without an api message" {
  yq_space_spec
  curl_space_refusal SPACE_LIMITS_ABOVE_FREE 403 "" ""

  run kubehz::provision_shared "acme.example.org" "/dev/null"
  assert_failure
  assert_output --partial "kubehz refused the space limits (nodes 3, namespaces 2, object cap 128 KiB): they are above what this account allows"
  # The spec names numbers, so the next step is to lower them.
  assert_output --partial "Decrease the values in spec.kubehz.space.limits, or raise the ceiling"
  assert_output --partial "of the account in the kubehz dashboard."
}

@test "provision_shared: the shared refusal falls back without an api message" {
  yq_space_spec
  curl_space_refusal SPACE_LIMITS_ABOVE_SHARED 400 "" ""

  run kubehz::provision_shared "acme.example.org" "/dev/null"
  assert_failure
  assert_output --partial "kubehz refused the space limits (nodes 3, namespaces 2, object cap 128 KiB): they are above what this account may set on a shared control plane"
  assert_output --partial "plane: set spec.kubehz.hosting to hosted."
}

@test "provision_shared: the retired-plan refusal prints the api message" {
  yq_space_spec
  curl_space_refusal SPACE_PLAN_RETIRED 400 \
    "Space plans are retired. The request sends planId, which the platform no longer accepts." \
    "Send maxNodes, maxNamespaces and maxObjectKiB instead."

  run kubehz::provision_shared "acme.example.org" "/dev/null"
  assert_failure
  assert_output --partial "kubehz refused the request: Space plans are retired. The request sends planId, which the platform no longer accepts."
  assert_output --partial "  Send maxNodes, maxNamespaces and maxObjectKiB instead."
  assert_output --partial "A space uses spec.kubehz.space.limits: nodes, namespaces and objectCapKiB."
}

# A spec that names no number still gets a readable refusal.
@test "provision_shared: the refusal says so when the spec sets no number" {
  yq_space_defaults
  curl_space_refusal SPACE_LIMITS_ABOVE_FREE 403 "" ""

  run kubehz::provision_shared "acme.example.org" "/dev/null"
  assert_failure
  assert_output --partial "kubehz refused the space limits (the spec sets none): they are above what this account allows"
  # Nothing to decrease: the next step is to SET the values.
  assert_output --partial "Set the values in spec.kubehz.space.limits, or raise the ceiling"
  refute_output --partial "Decrease the values"
}

# A refusal message and its help are SERVER strings. The api could hide an
# escape sequence in either and redraw this terminal, so both implementations
# scrub them and clip them to 256 characters. A backslash stays: error()
# and the plain echo of the help print it as it is.
#
# The fixtures and the expected bytes are the GOLDEN SET the Go twin owns
# (internal/kubehz/testdata/golden/, written by `go test ./internal/kubehz/
# -run TestProvisionSharedScrubsTheSharedCeilingMessage -update`). Both
# implementations are fed the same strings and asserted against the same
# bytes, so a drift on either side turns one of the two suites red. The parity
# harness cannot carry this case: spec.kubehz.apiUrl must be HTTPS, so no
# plain-http stub can answer either implementation.
@test "provision_shared: the shared refusal is scrubbed, clipped and escaped" {
  local golden_dir="${_PROJECT_ROOT}/internal/kubehz/testdata/golden"
  yq_space_spec
  curl_space_refusal SPACE_LIMITS_ABOVE_SHARED 400 \
    "$(cat "${golden_dir}/space-above-shared-message.txt")" \
    "$(cat "${golden_dir}/space-above-shared-help.txt")"

  run kubehz::provision_shared "acme.example.org" "/dev/null"
  assert_failure
  # Byte for byte what the Go twin renders from the same two strings.
  assert_output "$(cat "${golden_dir}/space-above-shared.txt")"
  # No control character reaches the terminal.
  refute_output --partial "$(printf '\033')"
  refute_output --partial "$(printf '\007')"
  # The inputs also hold a C1 CSI, a line separator and a bidi override.
  refute_output --partial $'\xc2\x9b'
  refute_output --partial $'\xe2\x80\xa8'
  refute_output --partial $'\xe2\x80\xae'
  # The characters the api sent stay exactly as many characters, on BOTH
  # print paths.
  assert_output --partial 'literal:\033[2J'
  assert_output --partial 'literal:\t and \\ stay'
}

# scrub drops each character that shown_name shows as '?' (the def unshown,
# utils/verbose.sh), but keeps a tab, a newline and a backslash. For each case
# of the shared table (internal/ui/testdata/shown.json), the input without each
# other character that the case's result shows as '?' is what scrub gives. The
# Go twin is TestScrubDropsEachUnshownCharacterButTabAndNewline.
@test "scrub: drops each character that shown_name shows as '?', keeps a tab, a newline and a backslash" {
  CASES="${_PROJECT_ROOT}/internal/ui/testdata/shown.json"
  run jq -r "${KUBEHZ_SCRUB_JQ}"' .[]
    | ([(.in | explode), (.want | explode)] | transpose
       | map(select(.[1] != 63 or .[0] == 63 or .[0] == 92 or .[0] == 9 or .[0] == 10) | .[0]) | implode) as $want
    | (.in | scrub) as $got | select($got != $want)
    | "\(.case): \($got | @json), want \($want | @json)"' "${CASES}"
  assert_success
  assert_output ""
  # The table drops something: else the test proves nothing.
  run jq -r "${KUBEHZ_SCRUB_JQ}"' [.[] | select((.in | scrub) != .in)] | length' "${CASES}"
  assert_success
  (( output >= 15 ))
}

# kubehz::scrub works on code points, also in the C locale (tr -d worked on
# bytes): the bytes of a C1 CSI (U+009B), a line separator (U+2028), a bidi
# override (U+202E) and an ESC go; a tab and a newline stay.
@test "kubehz::scrub: U+009B, U+2028, U+202E and ESC go in the C locale, a tab and a newline stay" {
  export LC_ALL=C
  local in want
  in=$(printf 'a\xc2\x9bb\xe2\x80\xa8c\xe2\x80\xaed\te\nf\x1b[2Jg')
  want=$(printf 'abcd\te\nf[2Jg')
  run kubehz::scrub "${in}"
  assert_success
  assert_output "${want}"
}

# space_api_error is the FIRST thing an api can print through: `lo provision`
# lists the spaces before it does anything else. A message carrying an escape
# sequence would clear the caller's terminal, so both halves are scrubbed and
# bounded, exactly as the refusal path does. Same golden set, same bytes as
# TestSpaceAPIErrorScrubsAndClipsBothHalves.
@test "space_api_error: both halves are scrubbed and clipped" {
  local golden_dir="${_PROJECT_ROOT}/internal/kubehz/testdata/golden"
  yq_space_spec
  _ERR_BODY=$(jq -nc \
    --arg m "$(cat "${golden_dir}/space-above-shared-message.txt")" \
    --arg h "$(cat "${golden_dir}/space-above-shared-help.txt")" \
    '{ok: false, message: $m, help: $h}')
  export _ERR_BODY
  curl() {
    printf '%s\n500' "${_ERR_BODY}"
  }
  export -f curl

  run kubehz::provision_shared "acme.example.org" "/dev/null"
  assert_failure
  # Byte for byte what the Go twin renders from the same two strings.
  assert_output "$(cat "${golden_dir}/space-api-error.txt")"
  refute_output --partial "$(printf '\033')"
  refute_output --partial "$(printf '\007')"
  # The inputs also hold a C1 CSI, a line separator and a bidi override.
  refute_output --partial $'\xc2\x9b'
  refute_output --partial $'\xe2\x80\xa8'
  refute_output --partial $'\xe2\x80\xae'
  assert_output --partial 'literal:\033[2J'
  assert_output --partial 'literal:\t and \\ stay'
}

# The expiry of a join ticket is a server string too: scrubbed, then clipped
# at 256 characters (the Go twin's
# TestSpaceMintJoinScrubsServerStringsAndRefusesAnOddTicket).
@test "space_mint_join: the expiry is scrubbed and clipped" {
  local ticket
  ticket=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  _MINT_BODY='{"ok":true,"data":{"token":"'"${ticket}"'","expiresAt":"2026\u001b[2J\u009b\u2028\u202e-08-07"}}'
  export _MINT_BODY
  curl() {
    printf '%s\n201' "${_MINT_BODY}"
  }
  export -f curl

  run kubehz::space_mint_join sp-123 worker-1
  assert_success
  assert_output --partial "valid until 2026[2J-08-07, single use"
  refute_output --partial $'\033'
  refute_output --partial $'\xc2\x9b'
  refute_output --partial $'\xe2\x80\xa8'
  refute_output --partial $'\xe2\x80\xae'

  local long
  long=$(printf 'y%.0s' {1..300})
  _MINT_BODY=$(jq -nc --arg t "${ticket}" --arg e "${long}" '{ok: true, data: {token: $t, expiresAt: $e}}')
  run kubehz::space_mint_join sp-123 worker-1
  assert_success
  assert_output --partial "valid until ${long:0:256}…, single use"
}

# A mint writes the ticket to a private file and names the file on stdout,
# as the Go twin does without a script
# (TestSpaceMintJoinWithoutScriptWritesTheTicketPrivately): a fresh 0700
# directory below TMPDIR, the file 0600, the ticket and a newline in it.
# A name planted in the fresh directory: the next test.
@test "space_mint_join: the ticket goes to a private file, not to stdout" {
  local ticket
  ticket=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  _MINT_BODY=$(jq -nc --arg t "${ticket}" '{ok: true, data: {token: $t, expiresAt: "2026-08-07T20:00:00Z"}}')
  export _MINT_BODY
  curl() {
    printf '%s\n201' "${_MINT_BODY}"
  }
  export -f curl

  run kubehz::space_mint_join sp-123 worker-1
  assert_success
  refute_output --partial "${ticket}"
  local files
  # The writer resolves each symlink of TMPDIR and prints that path.
  files=("$(_real "${TMPDIR}")"/kubehz-join-*/kubehz-join-worker-1.token)
  [ "${#files[@]}" -eq 1 ]
  [ -f "${files[0]}" ]
  [ ! -L "${files[0]}" ]
  assert_output --partial "  Node 'worker-1' — join ticket (valid until 2026-08-07T20:00:00Z, single use):
    (written to ${files[0]}, mode 0600)
  On the machine, follow the node-join guide for your platform
  (kubehz docs: Spaces → Joining nodes).
  Delete the ticket file (and its directory) once the node has joined.
  The ticket is bound to this node name and expires quickly — mint a
  fresh one with:
    lo kubehz join worker-1"
  [ "$(cat "${files[0]}")" = "${ticket}" ]
  [ "$(wc -c < "${files[0]}")" -eq $(( ${#ticket} + 1 )) ]
  [ "$(stat -c %a "${files[0]}")" = 600 ]
  [ "$(stat -c %a "$(dirname "${files[0]}")")" = 700 ]
  [ "$(dirname "${files[0]}")" != "${TMPDIR}" ]
}

# The path with each symlink resolved, as the writer resolves TMPDIR.
_real() {
  (cd -P -- "${1}" && pwd -P)
}

# A mktemp stand-in: it records its template in MKTEMP_ARG and returns
# MKTEMP_DIR, which the test prepared (made by MKTEMP_PREP when set).
_stub_mktemp() {
  MKTEMP_ARG="${BATS_TEST_TMPDIR}/mktemp.arg"
  MKTEMP_DIR="${BATS_TEST_TMPDIR}/priv"
  export MKTEMP_ARG MKTEMP_DIR
  mktemp() {
    printf '%s\n' "${*: -1}" > "${MKTEMP_ARG}"
    printf '%s\n' "${MKTEMP_DIR}"
  }
  export -f mktemp
}

# A name planted at the very path of the ticket (a symlink to a victim, in
# the directory mktemp gave) is never written through: noclobber refuses
# it, the live-ticket note follows, the victim keeps its bytes, and the
# directory goes. As the Go twin's
# TestSpaceMintJoinNeverWritesThroughAPlantedName.
@test "space_mint_join: a name planted at the ticket path is never written through" {
  local ticket
  ticket=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  _MINT_BODY=$(jq -nc --arg t "${ticket}" '{ok: true, data: {token: $t, expiresAt: "2026-08-07T20:00:00Z"}}')
  export _MINT_BODY
  curl() {
    printf '%s\n201' "${_MINT_BODY}"
  }
  export -f curl
  _stub_mktemp
  mkdir -m 700 "${MKTEMP_DIR}"
  printf 'untouched\n' > "${BATS_TEST_TMPDIR}/victim"
  ln -s "${BATS_TEST_TMPDIR}/victim" "${MKTEMP_DIR}/kubehz-join-worker-1.token"

  run kubehz::space_mint_join sp-123 worker-1
  assert_failure
  assert_output --partial "could not write the join ticket for 'worker-1': the file cannot be created (it exists, or the directory cannot be written)"
  assert_output --partial "The ticket was minted before the write failed"
  refute_output --partial "${ticket}"
  [ "$(cat "${BATS_TEST_TMPDIR}/victim")" = untouched ]
  [ ! -e "${MKTEMP_DIR}" ]
  [ ! -L "${MKTEMP_DIR}" ]
  [ "$(cat "${MKTEMP_ARG}")" = "$(_real "${TMPDIR}")/kubehz-join-XXXXXXXXXX" ]
}

# A write that fails in the fresh directory (one the user cannot write:
# 0500) leaves nothing: the directory goes, and the live-ticket note
# follows. The chmod to 0700 does not take (as GNU chmod 700 on a setgid
# directory), or it fails.
@test "space_mint_join: a failed write in the fresh directory removes it" {
  [[ "$(id -u)" != 0 ]] || skip "root writes into a 0500 directory"
  local ticket c
  ticket=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  _MINT_BODY=$(jq -nc --arg t "${ticket}" '{ok: true, data: {token: $t, expiresAt: "2026-08-07T20:00:00Z"}}')
  export _MINT_BODY
  curl() {
    printf '%s\n201' "${_MINT_BODY}"
  }
  export -f curl
  _stub_mktemp
  chmod() {
    if [[ "${*: -1}" == "${MKTEMP_DIR}" ]]; then
      [[ "${CHMOD_STUB}" == noop ]]
      return
    fi
    command chmod "$@"
  }
  export -f chmod
  for c in noop fail; do
    CHMOD_STUB="${c}"
    export CHMOD_STUB
    command rm -rf -- "${MKTEMP_DIR}"
    mkdir -m 500 "${MKTEMP_DIR}"
    run kubehz::space_mint_join sp-123 worker-1
    assert_failure
    case "${c}" in
      noop) assert_output --partial "could not write the join ticket for 'worker-1': not a private directory (mode 0700)" ;;
      fail) assert_output --partial "could not write the join ticket for 'worker-1': the mode of the directory cannot be set to 0700" ;;
    esac
    assert_output --partial "The ticket was minted before the write failed"
    refute_output --partial "${ticket}"
    [ ! -e "${MKTEMP_DIR}" ]
  done
}

# A write that fails after a part of the ticket went out: a printf
# stand-in writes 5 bytes into the ticket file, then fails (as on a full
# disk). The cleanup removes the file and the directory, and the note says
# that no copy was saved. When the cleanup fails too (an rm or an rmdir
# stand-in fails), the note names the directory, which may still hold a
# part of the ticket, and does not say that no copy was saved.
@test "space_mint_join: a partial write is removed, or its directory is named" {
  local ticket c
  ticket=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  _MINT_BODY=$(jq -nc --arg t "${ticket}" '{ok: true, data: {token: $t, expiresAt: "2026-08-07T20:00:00Z"}}')
  export _MINT_BODY
  curl() {
    printf '%s\n201' "${_MINT_BODY}"
  }
  export -f curl
  _stub_mktemp
  # The stand-ins live in the subshell of run only.
  _partial_write() {
    printf() {
      if [[ -n "${path-}" && /dev/stdout -ef "${path}" ]]; then
        builtin printf '%s' "${2:0:5}"
        return 1
      fi
      builtin printf "$@"
    }
    case "${1}" in
      rm) rm() { return 1; } ;;
      rmdir) rmdir() { return 1; } ;;
    esac
    kubehz::space_mint_join sp-123 worker-1
  }
  for c in none rm rmdir; do
    command rm -rf -- "${MKTEMP_DIR}"
    mkdir -m 700 "${MKTEMP_DIR}"
    run _partial_write "${c}"
    assert_failure
    assert_output --partial "could not write the join ticket for 'worker-1': the write failed"
    assert_output --partial "The ticket was minted before the write failed"
    refute_output --partial "${ticket}"
    refute_output --partial "${ticket#*.}"
    case "${c}" in
      none)
        assert_output --partial "single use, and no copy was saved."
        [ ! -e "${MKTEMP_DIR}" ]
        ;;
      rm)
        assert_output --partial "single use. The cleanup failed too: ${MKTEMP_DIR} may still hold a part of it;"
        assert_output --partial "delete that directory. Mint a fresh one once the temp dir (TMPDIR) is writable:"
        refute_output --partial "no copy was saved"
        [ "$(wc -c < "${MKTEMP_DIR}/kubehz-join-worker-1.token")" -eq 5 ]
        ;;
      rmdir)
        assert_output --partial "single use. The cleanup failed too: ${MKTEMP_DIR} may still hold a part of it;"
        refute_output --partial "no copy was saved"
        [ -d "${MKTEMP_DIR}" ]
        [ ! -e "${MKTEMP_DIR}/kubehz-join-worker-1.token" ]
        ;;
    esac
  done
  command rm -rf -- "${MKTEMP_DIR}"
}

# The modes are checked before any byte of the ticket goes in, as in the Go
# twin. A stat stand-in reads 755 for the fresh directory (a mode the
# umask did not give, as on a file system that ignores it), or 644 for the
# ticket file, and records what is there when it is called. At the check of
# the directory it is empty; at the check of the file, the file is empty.
# The write fails with its cause, the directory goes, and no ticket is
# printed.
@test "space_mint_join: the modes are checked before the ticket is written" {
  local ticket c
  ticket=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  _MINT_BODY=$(jq -nc --arg t "${ticket}" '{ok: true, data: {token: $t, expiresAt: "2026-08-07T20:00:00Z"}}')
  export _MINT_BODY
  curl() {
    printf '%s\n201' "${_MINT_BODY}"
  }
  export -f curl
  _stub_mktemp
  SEEN="${BATS_TEST_TMPDIR}/seen"
  # The stand-in lives in the subshell of run only. Its argument picks the
  # mode it fakes: of the directory (dir) or of the ticket file (file).
  _wide_mode() {
    local wide="${1}"
    stat() {
      local f="${*: -1}"
      if [[ "${wide}" == dir && "${f}" == "${MKTEMP_DIR}" ]]; then
        command ls -A -- "${f}" > "${SEEN}"
        echo 755
        return 0
      elif [[ "${wide}" == file && "${f}" == "${MKTEMP_DIR}/kubehz-join-worker-1.token" ]]; then
        command wc -c < "${f}" > "${SEEN}"
        echo 644
        return 0
      fi
      command stat "$@"
    }
    kubehz::space_mint_join sp-123 worker-1
  }
  for c in dir file; do
    command rm -rf -- "${MKTEMP_DIR}" "${SEEN}"
    mkdir -m 700 "${MKTEMP_DIR}"
    run _wide_mode "${c}"
    assert_failure
    case "${c}" in
      dir)
        assert_output --partial "could not write the join ticket for 'worker-1': not a private directory (mode 0700)"
        [ -e "${SEEN}" ]
        [ ! -s "${SEEN}" ]
        ;;
      file)
        assert_output --partial "could not write the join ticket for 'worker-1': not a private file"
        [ "$(cat "${SEEN}")" = 0 ]
        ;;
    esac
    assert_output --partial "single use, and no copy was saved."
    refute_output --partial "${ticket}"
    refute_output --partial "${ticket#*.}"
    [ ! -e "${MKTEMP_DIR}" ]
  done
}

# TMPDIR=/ (and //) is the root directory, not the working directory, as
# in the Go twin; a trailing slash goes, and each symlink is resolved (the
# writer checks the resolved path and makes the directory there).
@test "space_write_join_ticket: TMPDIR=/ is the root directory" {
  local ticket pair tmpdir want real_t
  ticket=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  _stub_mktemp
  mkdir -m 700 "${BATS_TEST_TMPDIR}/t"
  ln -s "${BATS_TEST_TMPDIR}/t" "${BATS_TEST_TMPDIR}/link"
  real_t=$(_real "${BATS_TEST_TMPDIR}/t")
  # TMPDIR|the template's directory
  for pair in "/|" "//|" "${BATS_TEST_TMPDIR}/t/|${real_t}" "${BATS_TEST_TMPDIR}/link/|${real_t}"; do
    tmpdir="${pair%%|*}"
    want="${pair#*|}"
    rm -rf -- "${MKTEMP_DIR}"
    mkdir -m 700 "${MKTEMP_DIR}"
    TMPDIR="${tmpdir}" run kubehz::space_write_join_ticket worker-1 "${ticket}"
    assert_success
    assert_output "${MKTEMP_DIR}/kubehz-join-worker-1.token"
    [ "$(cat "${MKTEMP_ARG}")" = "${want}/kubehz-join-XXXXXXXXXX" ]
  done
}

# TMPDIR=<safe>/link/.. with link pointing to <unsafe>/child: ".." goes up
# from the target of the link, as the kernel does (cd -P), so the check
# reads <unsafe>, which its group can write, and refuses it. A lexical clean
# would read <safe> and pass. Also as a relative TMPDIR. As the Go twin's
# TestSpaceMintJoinResolvesDotDotAfterALinkPhysically.
@test "space_join_tmp_dir: .. after a link goes up from the target of the link" {
  local base
  base="${BATS_TEST_TMPDIR}/ll"
  mkdir -m 700 "${base}" "${base}/safe"
  mkdir -m 770 "${base}/unsafe"
  mkdir -m 700 "${base}/unsafe/child"
  ln -s "${base}/unsafe/child" "${base}/safe/link"
  TMPDIR="${base}/safe/link/.." run kubehz::space_join_tmp_dir
  assert_failure 2
  assert_output --partial "the temp dir for the join ticket is not safe: $(_real "${base}/unsafe") is writable by its group and has no sticky bit"
  _relative_link_dotdot() {
    cd -- "${1}" && TMPDIR=link/.. kubehz::space_join_tmp_dir
  }
  run _relative_link_dotdot "${base}/safe"
  assert_failure 2
  assert_output --partial "the temp dir for the join ticket is not safe: $(_real "${base}/unsafe") is writable by its group and has no sticky bit"
}

# The writer checks the node name itself (the name is part of the path),
# not only space_mint_join before the mint.
@test "space_write_join_ticket: a path-shaped node name is refused before any directory" {
  local ticket dirs
  ticket=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  run kubehz::space_write_join_ticket ../escaped "${ticket}"
  assert_failure 2
  assert_output --partial "is not a node name the platform accepts"
  refute_output --partial "${ticket}"
  dirs=("${TMPDIR}"/kubehz-join-*)
  [ ! -e "${dirs[0]}" ]
}

# The write fails after the mint: the live-ticket note, nothing on stdout.
# A path-shaped node name is refused before the mint (no request, so no
# live ticket) and before any directory is made.
@test "space_mint_join: a failed ticket write prints the live-ticket note" {
  local ticket
  ticket=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  _MINT_BODY=$(jq -nc --arg t "${ticket}" '{ok: true, data: {token: $t, expiresAt: "2026-08-07T20:00:00Z"}}')
  export _MINT_BODY
  curl() {
    printf '%s\n201' "${_MINT_BODY}"
  }
  export -f curl

  TMPDIR="${BATS_TEST_TMPDIR}/does-not-exist" run kubehz::space_mint_join sp-123 worker-1
  assert_failure
  assert_output --partial "could not write the join ticket for 'worker-1'"
  assert_output --partial "The ticket was minted before the write failed. It stays valid until 2026-08-07T20:00:00Z,"
  assert_output --partial "lo kubehz join worker-1"
  refute_output --partial "${ticket}"

  CURL_CALLS="${BATS_TEST_TMPDIR}/curl.calls"
  export CURL_CALLS
  curl() {
    echo called >> "${CURL_CALLS}"
    printf '%s\n201' "${_MINT_BODY}"
  }
  export -f curl
  run kubehz::space_mint_join sp-123 ../escaped
  assert_failure
  assert_output --partial "is not a node name the platform accepts"
  refute_output --partial "${ticket}"
  [ ! -e "${CURL_CALLS}" ]
  local dirs=("${TMPDIR}"/kubehz-join-*)
  [ ! -e "${dirs[0]}" ]
}

# A signal to the writer during the ticket write: the trap of the writer
# removes what it made, and the note says that a signal stopped the write
# (the note form of the node join), not that the temp dir must become
# writable.
@test "space_mint_join: a signal during the ticket write says so, not that TMPDIR must be writable" {
  local ticket
  ticket=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  _MINT_BODY=$(jq -nc --arg t "${ticket}" '{ok: true, data: {token: $t, expiresAt: "2026-08-07T20:00:00Z"}}')
  export _MINT_BODY
  curl() {
    printf '%s\n201' "${_MINT_BODY}"
  }
  chmod() {
    [[ "${1}" != 00700 ]] || kill -TERM "${BASHPID}"
    command chmod "$@"
  }
  export -f curl chmod
  run kubehz::space_mint_join sp-123 worker-1
  assert_failure 1
  assert_output --partial "kubehz: interrupted after the ticket was minted. It stays valid until 2026-08-07T20:00:00Z, single use, and no copy was saved."
  assert_output --partial "Mint a fresh one if you are not retrying:  lo kubehz join worker-1"
  refute_output --partial "could not write the join ticket"
  refute_output --partial "is writable"
  refute_output --partial "${ticket}"
  local dirs=("${TMPDIR}"/kubehz-join-*)
  [ ! -e "${dirs[0]}" ]
}

# A ticket outside the kubeadm bootstrap-token shape is refused before
# anything is printed or written, as by the Go twin's joinTokenRe: an
# uppercase letter, a non-ASCII letter, a short secret, an escape, a second
# line, a separator other than the dot, and a trailing newline, a NUL or a
# CR (the token is read as JSON text, so $(...) strips and drops nothing).
# The shape check spells its characters out, so the locale does not widen
# it (the next test).
@test "space_mint_join: a ticket outside the bootstrap-token shape is refused" {
  local good bad
  good=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  curl() {
    printf '%s\n201' "${_MINT_BODY}"
  }
  export -f curl
  for bad in "${good^^}" "${good/a1/é1}" "${good%k1}" "${good}"$'\e[2J' "${good}"$'\n'"${good}" "${good/./-}"; do
    _MINT_BODY=$(jq -nc --arg t "${bad}" '{ok: true, data: {token: $t, expiresAt: "soon"}}')
    export _MINT_BODY
    run kubehz::space_mint_join sp-123 worker-1
    assert_failure
    assert_output --partial "kubehz API returned a join ticket for 'worker-1' in a shape this CLI does not recognise; nothing was written"
    refute_output --partial "join ticket (valid until"
    refute_output --partial "${bad}"
  done
  local sfx
  for sfx in '\n' '\u0000' '\r'; do
    _MINT_BODY=$(jq -nc --arg t "${good}" "{ok: true, data: {token: (\$t + \"${sfx}\"), expiresAt: \"soon\"}}")
    export _MINT_BODY
    run kubehz::space_mint_join sp-123 worker-1
    assert_failure
    assert_output --partial "kubehz API returned a join ticket for 'worker-1' in a shape this CLI does not recognise; nothing was written"
    refute_output --partial "join ticket (valid until"
    refute_output --partial "${good}"
  done
  local dirs=("${TMPDIR}"/kubehz-join-*)
  [ ! -e "${dirs[0]}" ]
}

# In a UTF-8 locale where a bash range [a-z] matches e with an accent
# (en_US.UTF-8 with glibc does), the spelled-out class still refuses a
# non-ASCII letter. Skipped where no such locale exists.
@test "space_mint_join: the shape check does not widen with the locale" {
  local good loc wide="" bad e_acute=$'\xc3\xa9' sharp_s=$'\xc3\x9f'
  good=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  for loc in $(locale -a 2>/dev/null); do
    [[ "${loc,,}" == *utf*8* ]] || continue
    if LC_ALL="${loc}" bash -c '[[ $1 =~ ^[a-z]$ ]]' _ "${e_acute}" 2>/dev/null; then
      wide="${loc}"
      break
    fi
  done
  [[ -n "${wide}" ]] || skip "no locale here widens [a-z]"
  export LC_ALL="${wide}"
  # The range widens in this shell too, so the check below is the real one.
  [[ "${e_acute}" =~ ^[a-z]$ ]]
  curl() {
    printf '%s\n201' "${_MINT_BODY}"
  }
  export -f curl
  for bad in "${good/a1/${e_acute}1}" "${good/a1/${sharp_s}1}"; do
    _MINT_BODY=$(jq -nc --arg t "${bad}" '{ok: true, data: {token: $t, expiresAt: "soon"}}')
    export _MINT_BODY
    run kubehz::space_mint_join sp-123 worker-1
    assert_failure
    assert_output --partial "in a shape this CLI does not recognise; nothing was written"
  done
}

# A FIFO planted at the very path of the ticket, or a link to one, gets no
# byte of the ticket: noclobber lets a FIFO through, so the writer makes
# the file empty first and checks it is a regular file of ours, not a link,
# before the write. The test holds the FIFO open for reading and writing:
# no open by the writer can block, and the FIFO keeps what it gets for the
# read after the mint. The live-ticket note follows, and the directory
# goes. As the Go twin's TestSpaceMintJoinNeverWritesIntoAPlantedFIFO.
@test "space_mint_join: a FIFO at the ticket path, or a link to one, gets no byte of the ticket" {
  local ticket kind fifo got ffd
  ticket=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  _MINT_BODY=$(jq -nc --arg t "${ticket}" '{ok: true, data: {token: $t, expiresAt: "2026-08-07T20:00:00Z"}}')
  export _MINT_BODY
  curl() {
    printf '%s\n201' "${_MINT_BODY}"
  }
  export -f curl
  _stub_mktemp
  for kind in fifo link; do
    rm -rf -- "${MKTEMP_DIR}"
    mkdir -m 700 "${MKTEMP_DIR}"
    fifo="${MKTEMP_DIR}/kubehz-join-worker-1.token"
    if [[ "${kind}" == link ]]; then
      fifo="${BATS_TEST_TMPDIR}/fifo"
      rm -f -- "${fifo}"
      ln -s "${fifo}" "${MKTEMP_DIR}/kubehz-join-worker-1.token"
    fi
    mkfifo -m 600 "${fifo}"
    exec {ffd}<>"${fifo}"
    run kubehz::space_mint_join sp-123 worker-1
    got=""
    read -r -t 1 -u "${ffd}" got || true
    exec {ffd}>&-
    assert_failure
    assert_output --partial "could not write the join ticket for 'worker-1'"
    assert_output --partial "The ticket was minted before the write failed"
    refute_output --partial "${ticket}"
    [ -z "${got}" ]
    [ ! -e "${MKTEMP_DIR}" ]
  done
}

# A TMPDIR whose path a foreign owner could change is refused before any
# directory is made: a part its group or others can write without the
# sticky bit (the TMPDIR itself or a parent), and a link to such a directory (the resolved
# path counts). A part with the sticky bit passes, as /tmp does. As the Go
# twin's TestSpaceMintJoinRefusesATMPDIROthersCanChange.
@test "space_write_join_ticket: a TMPDIR others can change is refused" {
  local ticket pair tmpdir bad dirs
  ticket=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  mkdir "${BATS_TEST_TMPDIR}/gw" "${BATS_TEST_TMPDIR}/ow" "${BATS_TEST_TMPDIR}/wp" "${BATS_TEST_TMPDIR}/lw" "${BATS_TEST_TMPDIR}/st"
  mkdir "${BATS_TEST_TMPDIR}/wp/sub"
  chmod 770 "${BATS_TEST_TMPDIR}/gw" "${BATS_TEST_TMPDIR}/lw"
  chmod 707 "${BATS_TEST_TMPDIR}/ow"
  chmod 777 "${BATS_TEST_TMPDIR}/wp"
  chmod 700 "${BATS_TEST_TMPDIR}/wp/sub"
  chmod 1777 "${BATS_TEST_TMPDIR}/st"
  ln -s "${BATS_TEST_TMPDIR}/lw" "${BATS_TEST_TMPDIR}/link"
  # TMPDIR|the part that fails|the class that has the write bit
  for pair in "gw|gw|its group" "ow|ow|others" "wp/sub|wp|others" "link|lw|its group"; do
    tmpdir="${BATS_TEST_TMPDIR}/${pair%%|*}"
    bad="${pair#*|}"
    bad=$(_real "${BATS_TEST_TMPDIR}/${bad%%|*}")
    TMPDIR="${tmpdir}" run kubehz::space_write_join_ticket worker-1 "${ticket}"
    assert_failure 1
    assert_output --partial "the temp dir for the join ticket is not safe: ${bad} is writable by ${pair##*|} and has no sticky bit"
    assert_output --partial "Set TMPDIR to a directory of your own that only you can write (mode 0700)."
    refute_output --partial "${ticket}"
    dirs=("${tmpdir}"/kubehz-join-*)
    [ ! -e "${dirs[0]}" ]
  done
  TMPDIR="${BATS_TEST_TMPDIR}/st" run kubehz::space_write_join_ticket worker-1 "${ticket}"
  assert_success
  [ "$(cat "${output}")" = "${ticket}" ]
}

# A part of another user is refused, also when its owner is the overflow
# uid: a user namespace that maps only this user shows the parts of root
# with that owner, and only "/" may have it (the next test). The first part
# below / on the path to the test's TMPDIR that is not ours (often /tmp,
# sticky or not) is refused: the walk goes top-down. So is /usr. Skipped
# where no user namespace can be made.
@test "space_write_join_ticket: a TMPDIR part of another user is refused" {
  unshare --user --map-current-user true 2>/dev/null || skip "no user namespace here"
  local ticket ovf part foreign="" tmpdir want
  ticket=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  printf '%s' "${ticket}" > "${BATS_TEST_TMPDIR}/ticket"
  ovf=$(cat /proc/sys/kernel/overflowuid 2>/dev/null) || ovf=65534
  # The first part below / that is not ours: the walk goes top-down.
  local rest
  part="" rest=$(_real "${TMPDIR}")
  rest="${rest#/}"
  while [[ -n "${rest}" ]]; do
    part+="/${rest%%/*}"
    if [[ "$(stat -c %u -- "${part}")" != "${EUID}" ]]; then
      foreign="${part}"
      break
    fi
    if [[ "${rest}" == */* ]]; then rest="${rest#*/}"; else rest=""; fi
  done
  [[ -n "${foreign}" && "${foreign}" != / ]] || skip "every part above TMPDIR but / is ours"
  # TMPDIR|the part that fails
  for tmpdir in "${TMPDIR}|${foreign}" "/usr|/usr"; do
    want="${tmpdir#*|}"
    run unshare --user --map-current-user bash -c '
      import() { :; }
      source "${1}/.lok8s/utils/verbose.sh"
      source "${1}/.lok8s/libs/kubehz/shared"
      source "${1}/.lok8s/libs/kubehz/node"
      TMPDIR="${3}" kubehz::space_write_join_ticket worker-1 "$(cat "${2}")"' _ "${_PROJECT_ROOT}" "${BATS_TEST_TMPDIR}/ticket" "${tmpdir%%|*}"
    assert_failure 1
    assert_output --partial "the temp dir for the join ticket is not safe: ${want} belongs to another user (uid ${ovf})"
    refute_output --partial "${ticket}"
  done
  local dirs=("${TMPDIR}"/kubehz-join-*)
  [ ! -e "${dirs[0]}" ]
}

# "/" alone may show the overflow uid: in a user namespace that maps only
# this user, the host's "/" (root's) shows that owner. A tmpfs on /tmp
# (ours inside the namespace) gives a TMPDIR whose only foreign part is
# "/", and the ticket is written there, 0600 in a 0700 directory. Skipped
# where no user namespace with a tmpfs mount can be made.
@test "space_write_join_ticket: in a user namespace, a / of the overflow uid passes" {
  unshare --user --map-current-user --keep-caps --mount sh -c 'mount -t tmpfs none /tmp' 2>/dev/null \
    || skip "no user namespace with a tmpfs mount here"
  local ticket ovf
  ticket=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  printf '%s' "${ticket}" > "${BATS_TEST_TMPDIR}/ticket"
  ovf=$(cat /proc/sys/kernel/overflowuid 2>/dev/null) || ovf=65534
  # The sources and the ticket are read before the tmpfs hides /tmp.
  run unshare --user --map-current-user --keep-caps --mount bash -c '
    import() { :; }
    source "${1}/.lok8s/utils/verbose.sh"
    source "${1}/.lok8s/libs/kubehz/shared"
    source "${1}/.lok8s/libs/kubehz/node"
    t=$(cat "${2}")
    echo "owner of /: $(stat -c %u /)"
    mount -t tmpfs -o mode=1777 none /tmp || exit 9
    mkdir -m 700 /tmp/t
    p=$(TMPDIR=/tmp/t kubehz::space_write_join_ticket worker-1 "${t}") || exit 3
    echo "path: ${p}"
    echo "modes: $(stat -c %a "${p%/*}") $(stat -c %a "${p}")"
    if [ "$(cat "${p}")" = "${t}" ]; then echo "content: the ticket"; fi' _ "${_PROJECT_ROOT}" "${BATS_TEST_TMPDIR}/ticket"
  assert_success
  assert_output --partial "owner of /: ${ovf}"
  assert_output --regexp "path: /tmp/t/kubehz-join-[A-Za-z0-9]+/kubehz-join-worker-1\.token"
  assert_output --partial "modes: 700 600"
  assert_output --partial "content: the ticket"
  refute_output --partial "not safe"
  refute_output --partial "${ticket}"
}

# The overflow uid comes from /proc/sys/kernel/overflowuid, else 65534. A
# file bound over it says 4242: the "/" of the namespace (it shows the real
# overflow uid) is then another user's and is refused. An empty file gives
# 65534, and "/" passes where the real overflow uid is 65534. Skipped where
# no user namespace with mounts can be made.
@test "space_join_tmp_dir: the overflow uid comes from the kernel file, else 65534" {
  unshare --user --map-current-user --keep-caps --mount sh -c 'mount -t tmpfs none /tmp' 2>/dev/null \
    || skip "no user namespace with a tmpfs mount here"
  printf '4242\n' > "${BATS_TEST_TMPDIR}/num"
  : > "${BATS_TEST_TMPDIR}/empty"
  local f
  for f in num empty; do
    run unshare --user --map-current-user --keep-caps --mount bash -c '
      import() { :; }
      source "${1}/.lok8s/utils/verbose.sh"
      source "${1}/.lok8s/libs/kubehz/shared"
      mount --bind "${2}" /proc/sys/kernel/overflowuid || exit 9
      echo "owner of /: $(stat -c %u /)"
      mount -t tmpfs -o mode=1777 none /tmp || exit 9
      mkdir -m 700 /tmp/t
      TMPDIR=/tmp/t kubehz::space_join_tmp_dir' _ "${_PROJECT_ROOT}" "${BATS_TEST_TMPDIR}/${f}"
    if [[ "${f}" == num ]]; then
      assert_failure 2
      assert_output --partial "the temp dir for the join ticket is not safe: / belongs to another user (uid "
    elif [[ "${output}" == *"owner of /: 65534"* ]]; then
      assert_success
      assert_line "/tmp/t"
    fi
  done
}

# Without a mapping for this user (unshare --user alone), this user and
# every other unmapped owner show the overflow uid, so "ours" proves
# nothing. Each part but / shows that owner, so the walk (top-down) stops
# at the first part below /: /usr (root's on the host), and the top part
# of the path to a 1777 directory, are refused with the hint for an
# unmapped user, and the mint sends no join-token request (the curl
# stand-in logs each call).
# Skipped where no user namespace can be made.
@test "space_join_tmp_dir: a caller without a uid mapping trusts no part of its own uid" {
  unshare --user true 2>/dev/null || skip "no user namespace here"
  local ovf tmpdir want top
  ovf=$(cat /proc/sys/kernel/overflowuid 2>/dev/null) || ovf=65534
  mkdir -m 1777 "${BATS_TEST_TMPDIR}/sticky"
  top=$(_real "${BATS_TEST_TMPDIR}/sticky")
  top="/$(cut -d / -f 2 <<< "${top}")"
  # TMPDIR|the part that fails
  for tmpdir in "/usr|/usr" "${BATS_TEST_TMPDIR}/sticky|${top}"; do
    want="${tmpdir#*|}"
    rm -f -- "${BATS_TEST_TMPDIR}/calls"
    run unshare --user bash -c '
      import() { :; }
      source "${1}/.lok8s/utils/verbose.sh"
      source "${1}/.lok8s/libs/kubehz/shared"
      source "${1}/.lok8s/libs/kubehz/node"
      curl() { echo called >> "${3}"; }
      echo "uid: ${EUID}"
      rc=0
      TMPDIR="${2}" kubehz::space_join_tmp_dir || rc=$?
      echo "check rc: ${rc}"
      rc=0
      TMPDIR="${2}" kubehz::space_mint_join sp-123 worker-1 || rc=$?
      echo "mint rc: ${rc}"' _ "${_PROJECT_ROOT}" "${tmpdir%%|*}" "${BATS_TEST_TMPDIR}/calls"
    assert_success
    assert_line "uid: ${ovf}"
    assert_line "check rc: 2"
    assert_line "mint rc: 1"
    assert_output --partial "the temp dir for the join ticket is not safe: ${want} cannot be checked (uid ${ovf})"
    assert_output --partial "The uid of this user is not mapped in the namespace, so the CLI cannot check who owns TMPDIR."
    refute_output --partial "Set TMPDIR to a directory of your own"
    [ ! -e "${BATS_TEST_TMPDIR}/calls" ]
  done
}

# The TMPDIR check runs before the mint as well: a TMPDIR that fails it
# costs no ticket. No join-token request goes out (the curl stand-in logs
# each call), and no live-ticket note follows. As the Go twin's
# TestSpaceMintJoinRefusesATMPDIROthersCanChange.
@test "space_mint_join: a TMPDIR that fails the check mints nothing" {
  local tmpd
  CALLS="${BATS_TEST_TMPDIR}/calls"
  export CALLS
  curl() {
    printf '%s\n' "$*" >> "${CALLS}"
    printf '%s\n201' '{"ok":true,"data":{}}'
  }
  export -f curl
  tmpd="${BATS_TEST_TMPDIR}/gw"
  mkdir "${tmpd}"
  chmod 770 "${tmpd}"
  TMPDIR="${tmpd}" run kubehz::space_mint_join sp-123 worker-1
  assert_failure
  assert_output --partial "the temp dir for the join ticket is not safe: $(_real "${tmpd}") is writable by its group and has no sticky bit"
  assert_output --partial "Set TMPDIR to a directory of your own that only you can write (mode 0700)."
  refute_output --partial "could not write"
  refute_output --partial "The ticket was minted"
  [ ! -e "${CALLS}" ]
  local dirs=("${tmpd}"/kubehz-join-*)
  [ ! -e "${dirs[0]}" ]
}

# The writer checks the TMPDIR again: it can change between the check
# before the mint and the write. Here the curl stand-in makes it
# group-writable while it answers the mint. The writer refuses, no
# directory is made, and the live-ticket note follows (the mint has
# happened). As the Go twin's TestSpaceMintJoinChecksTheTMPDIRAgainAtTheWrite.
@test "space_mint_join: the writer checks the TMPDIR again" {
  local ticket
  ticket=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  _MINT_BODY=$(jq -nc --arg t "${ticket}" '{ok: true, data: {token: $t, expiresAt: "2026-08-07T20:00:00Z"}}')
  CHG_DIR="${BATS_TEST_TMPDIR}/changes"
  export _MINT_BODY CHG_DIR
  mkdir -m 700 "${CHG_DIR}"
  curl() {
    chmod 770 "${CHG_DIR}"
    printf '%s\n201' "${_MINT_BODY}"
  }
  export -f curl
  TMPDIR="${CHG_DIR}" run kubehz::space_mint_join sp-123 worker-1
  assert_failure
  assert_output --partial "the temp dir for the join ticket is not safe: $(_real "${CHG_DIR}") is writable by its group and has no sticky bit"
  assert_output --partial "could not write the join ticket for 'worker-1'"
  assert_output --partial "The ticket was minted before the write failed"
  refute_output --partial "${ticket}"
  local dirs=("${CHG_DIR}"/kubehz-join-*)
  [ ! -e "${dirs[0]}" ]
}

# The modes do not follow the umask: under 0400 (which would give a 0300
# directory) and 0077, the directory is 0700 and the file 0600, and the
# ticket is in it. As the Go twin's TestSpaceMintJoinSetsTheModesUnderAnyUmask.
@test "space_mint_join: the modes do not follow the umask" {
  local ticket mask tmpd files
  ticket=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  _MINT_BODY=$(jq -nc --arg t "${ticket}" '{ok: true, data: {token: $t, expiresAt: "2026-08-07T20:00:00Z"}}')
  export _MINT_BODY
  curl() {
    printf '%s\n201' "${_MINT_BODY}"
  }
  export -f curl
  _masked_mint() {
    umask "${1}"
    kubehz::space_mint_join sp-123 worker-1
  }
  for mask in 0400 0077; do
    tmpd="${BATS_TEST_TMPDIR}/u${mask}"
    mkdir -m 700 "${tmpd}"
    TMPDIR="${tmpd}" run _masked_mint "${mask}"
    assert_success
    files=("${tmpd}"/kubehz-join-*/kubehz-join-worker-1.token)
    [ "${#files[@]}" -eq 1 ]
    [ "$(stat -c %a "${files[0]}")" = 600 ]
    [ "$(stat -c %a "$(dirname "${files[0]}")")" = 700 ]
    [ "$(cat "${files[0]}")" = "${ticket}" ]
  done
}

# A default ACL on TMPDIR wins over the umask: a file made in it gets the
# group's bits from the ACL (0660 here), not 0600. The writer sets the mode
# of the empty file before the write, as the Go twin does through the
# handle, so the ticket file is 0600 in a 0700 directory all the same.
# Skipped where no ACL can be set.
@test "space_write_join_ticket: a default ACL on TMPDIR does not widen the modes" {
  local ticket tmpd files
  command -v setfacl >/dev/null || skip "no setfacl here"
  ticket=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  tmpd="${BATS_TEST_TMPDIR}/acl"
  mkdir -m 700 "${tmpd}"
  setfacl -d -m u::rwx,g::rwx,o::-,m::rwx "${tmpd}" 2>/dev/null || skip "no ACL on this file system"
  # The ACL is live: a plain file made in it is 0660 under umask 077.
  ( umask 077 && : > "${tmpd}/probe" )
  [ "$(stat -c %a "${tmpd}/probe")" = 660 ]
  rm -- "${tmpd}/probe"
  TMPDIR="${tmpd}" run kubehz::space_write_join_ticket worker-1 "${ticket}"
  assert_success
  files=("${tmpd}"/kubehz-join-*/kubehz-join-worker-1.token)
  [ "${#files[@]}" -eq 1 ]
  [ "${output}" = "$(_real "${tmpd}")/${files[0]#"${tmpd}/"}" ]
  [ "$(stat -c %a "${files[0]}")" = 600 ]
  [ "$(stat -c %a "$(dirname "${files[0]}")")" = 700 ]
  [ "$(cat "${files[0]}")" = "${ticket}" ]
}

# In a setgid TMPDIR, mktemp -d makes a 2700 directory (it takes the setgid
# bit). The writer sets it to 0700 before the check, as the Go twin does:
# the ticket is written, and its directory is 0700.
@test "space_write_join_ticket: a setgid TMPDIR gives a 0700 directory and the ticket" {
  local ticket tmpd probe files
  ticket=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  tmpd="${BATS_TEST_TMPDIR}/sgid"
  mkdir -m 700 "${tmpd}"
  chmod g+s "${tmpd}" 2>/dev/null || skip "chmod g+s is refused here"
  [ "$(stat -c %a "${tmpd}")" = 2700 ] || skip "no setgid bit on this directory"
  # The bit is live: mktemp -d in it makes a 2700 directory under umask 077.
  probe=$(umask 077 && mktemp -d "${tmpd}/probe-XXXXXX")
  [ "$(stat -c %a "${probe}")" = 2700 ]
  rmdir -- "${probe}"
  TMPDIR="${tmpd}" run kubehz::space_write_join_ticket worker-1 "${ticket}"
  assert_success
  files=("${tmpd}"/kubehz-join-*/kubehz-join-worker-1.token)
  [ "${#files[@]}" -eq 1 ]
  [ "${output}" = "$(_real "${tmpd}")/${files[0]#"${tmpd}/"}" ]
  [ "$(stat -c %a "$(dirname "${files[0]}")")" = 700 ]
  [ "$(stat -c %a "${files[0]}")" = 600 ]
  [ "$(cat "${files[0]}")" = "${ticket}" ]
}

# Under set -x (the trace on stdout: BASH_XTRACEFD=1) the trace holds no
# ticket, no response and no API token, also when a RETURN trap under
# set -T turns tracing on again inside (the first guard line). Lines before
# and after the mint prove that the trace was on. The response comes from
# a file, so no exported variable of the test holds the ticket.
@test "space_mint_join: a trace holds no ticket and no API token" {
  local ticket
  ticket=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  MINT_FILE="${BATS_TEST_TMPDIR}/mint.json"
  jq -nc --arg t "${ticket}" '{ok: true, data: {token: $t, expiresAt: "2026-08-07T20:00:00Z"}}' > "${MINT_FILE}"
  export MINT_FILE
  curl() {
    printf '%s\n201' "$(cat "${MINT_FILE}")"
  }
  export -f curl
  _traced_mint() {
    BASH_XTRACEFD=1
    set -x
    : trace-on
    kubehz::space_mint_join sp-123 worker-1
    : trace-after
  }
  _traced_mint_t() {
    BASH_XTRACEFD=1
    set -T
    trap 'set -x' RETURN
    set -x
    : trace-on
    kubehz::space_mint_join sp-123 worker-1
    trap - RETURN
    : trace-after
  }
  local fn
  for fn in _traced_mint _traced_mint_t; do
    run "${fn}"
    assert_success
    assert_output --partial "+ : trace-on"
    assert_output --partial "+ : trace-after"
    assert_output --partial "(written to "
    refute_output --partial "${ticket}"
    refute_output --partial "${ticket#*.}"
    refute_output --partial "${KUBEHZ_TOKEN}"
  done
}

# The shape check leaves the quoted ticket in BASH_REMATCH, a global, and a
# trace after the mint prints it when PS4 names it. The mint clears it on
# each path: after a success, and after a failed write (TMPDIR does not
# exist). The trace goes to stdout (BASH_XTRACEFD=1); the mint's own
# output goes to a file.
@test "space_mint_join: no ticket stays in BASH_REMATCH for a later trace" {
  local ticket tmpdir
  ticket=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  MINT_FILE="${BATS_TEST_TMPDIR}/mint.json"
  jq -nc --arg t "${ticket}" '{ok: true, data: {token: $t, expiresAt: "2026-08-07T20:00:00Z"}}' > "${MINT_FILE}"
  export MINT_FILE
  curl() {
    printf '%s\n201' "$(cat "${MINT_FILE}")"
  }
  export -f curl
  _ps4_after_mint() {
    TMPDIR="${1}" kubehz::space_mint_join sp-123 worker-1 > "${BATS_TEST_TMPDIR}/mint.out" 2>&1 || true
    PS4='+${BASH_REMATCH[0]-} '
    BASH_XTRACEFD=1
    set -x
    : trace-after
    set +x
  }
  for tmpdir in "${TMPDIR}" "${BATS_TEST_TMPDIR}/does-not-exist"; do
    run _ps4_after_mint "${tmpdir}"
    assert_success
    assert_output --partial "+ : trace-after"
    refute_output --partial "${ticket#*.}"
    if [[ "${tmpdir}" == "${TMPDIR}" ]]; then
      grep -q -F "(written to " "${BATS_TEST_TMPDIR}/mint.out"
    else
      grep -q -F "could not write the join ticket for 'worker-1'" "${BATS_TEST_TMPDIR}/mint.out"
    fi
  done
}

# Each api call keeps the bearer out of a trace too, not only the mint:
# the bearer goes to curl in a config on stdin, through a function argument
# that a trace would print.
@test "space_api: a trace holds no API token" {
  curl() {
    cat > /dev/null
    printf '%s\n200' '{"ok":true,"data":[]}'
  }
  export -f curl
  _traced_api() {
    BASH_XTRACEFD=1
    set -x
    : trace-on
    kubehz::space_api GET /api/spaces
    : trace-after
  }
  run _traced_api
  assert_success
  assert_output --partial "+ : trace-on"
  assert_output --partial "+ : trace-after"
  refute_output --partial "${KUBEHZ_TOKEN}"
}

# Under set -a no child gets the ticket or the response: not during the
# write (a mktemp stand-in records its environment), and not after it.
# The response global was exported before (as an earlier export would);
# the writer takes the export off, and the mint unsets it at the end.
@test "space_mint_join: under set -a no child gets the ticket" {
  local ticket
  ticket=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  MINT_FILE="${BATS_TEST_TMPDIR}/mint.json"
  jq -nc --arg t "${ticket}" '{ok: true, data: {token: $t, expiresAt: "2026-08-07T20:00:00Z"}}' > "${MINT_FILE}"
  ENV_DIR="${BATS_TEST_TMPDIR}"
  export MINT_FILE ENV_DIR
  curl() {
    printf '%s\n201' "$(cat "${MINT_FILE}")"
  }
  mktemp() {
    env > "${ENV_DIR}/during.env"
    command mktemp "$@"
  }
  export -f curl mktemp
  _exported_mint() {
    export KUBEHZ_SPACE_API_BODY=""
    set -a
    kubehz::space_mint_join sp-123 worker-1 || return
    env > "${ENV_DIR}/after.env"
    printf '%s\n' "${KUBEHZ_SPACE_API_BODY-<unset>}" > "${ENV_DIR}/body.after"
  }
  run _exported_mint
  assert_success
  assert_output --partial "(written to "
  [ -s "${ENV_DIR}/during.env" ]
  [ -s "${ENV_DIR}/after.env" ]
  # Not `! grep`: bash ignores errexit for a negated command, so that line
  # could never fail the test.
  [ "$(grep -c -F -- "${ticket#*.}" "${ENV_DIR}/during.env")" -eq 0 ]
  [ "$(grep -c -F -- "${ticket#*.}" "${ENV_DIR}/after.env")" -eq 0 ]
  [ "$(cat "${ENV_DIR}/body.after")" = "<unset>" ]
}

# A local takes the export flag of an exported variable of the same name.
# Each name that holds the ticket, the response, the request body or the
# API token in the api call (body, raw, extra), in http::curl_config
# (value, out), in the mint (token_json, token, expires, payload) and in
# the writer (token, node_name, dir, priv, path) is exported before the
# mint, empty. Under set -a no child gets the ticket or the API token: the
# curl stand-in (during the request), mktemp (during the write) and a
# child after the mint record their environment. The API token is a shell
# variable here, not exported, so only a leak can put it into a child.
@test "space_mint_join: exported names of the locals carry nothing to a child" {
  local ticket f
  ticket=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  MINT_FILE="${BATS_TEST_TMPDIR}/mint.json"
  jq -nc --arg t "${ticket}" '{ok: true, data: {token: $t, expiresAt: "2026-08-07T20:00:00Z"}}' > "${MINT_FILE}"
  ENV_DIR="${BATS_TEST_TMPDIR}"
  export MINT_FILE ENV_DIR
  curl() {
    env > "${ENV_DIR}/curl.env"
    cat > /dev/null
    printf '%s\n201' "$(cat "${MINT_FILE}")"
  }
  mktemp() {
    env > "${ENV_DIR}/mktemp.env"
    command mktemp "$@"
  }
  export -f curl mktemp
  _exported_names_mint() {
    export -n KUBEHZ_TOKEN
    export body='' raw='' extra='' value='' out='' token_json='' token='' expires='' payload=''
    export node_name='' dir='' priv='' path=''
    set -a
    kubehz::space_mint_join sp-123 worker-1 || return
    env > "${ENV_DIR}/after.env"
  }
  run _exported_names_mint
  assert_success
  assert_output --partial "(written to "
  for f in curl mktemp after; do
    [ -s "${ENV_DIR}/${f}.env" ]
    [ "$(grep -c -F -- "${ticket#*.}" "${ENV_DIR}/${f}.env")" -eq 0 ]
    [ "$(grep -c -F -- "${KUBEHZ_TOKEN}" "${ENV_DIR}/${f}.env")" -eq 0 ]
  done
}

# The api call holds the request body in a local: an exported name body
# (or raw, extra) must not carry it to curl. The body here is a canary.
@test "space_api: exported names of the locals carry no request body to curl" {
  local canary
  canary="canary-$(printf '%s' body-of-the-request)"
  ENV_DIR="${BATS_TEST_TMPDIR}"
  export ENV_DIR
  curl() {
    env > "${ENV_DIR}/curl.env"
    cat > /dev/null
    printf '%s\n200' '{"ok":true,"data":{}}'
  }
  export -f curl
  _exported_names_api() {
    export body='' raw='' extra=''
    set -a
    kubehz::space_api POST /api/spaces "{\"note\":\"${1}\"}"
  }
  run _exported_names_api "${canary}"
  assert_success
  [ -s "${ENV_DIR}/curl.env" ]
  [ "$(grep -c -F -- "${canary}" "${ENV_DIR}/curl.env")" -eq 0 ]
}

# The writer turns allexport off itself, also when it is called on its
# own: under set -a no child of the write (a mktemp stand-in records its
# environment) gets the ticket, also when the names of its locals were
# exported before. The ticket reaches the writer as an argument only,
# never in an exported variable of the test.
@test "space_write_join_ticket: under set -a no child gets the ticket" {
  local ticket
  ticket=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  printf '%s' "${ticket}" > "${BATS_TEST_TMPDIR}/ticket"
  ENV_DIR="${BATS_TEST_TMPDIR}"
  export ENV_DIR
  mktemp() {
    env > "${ENV_DIR}/during.env"
    command mktemp "$@"
  }
  export -f mktemp
  _exported_write() {
    local t
    t=$(cat "${ENV_DIR}/ticket")
    # A local takes the export flag of an exported variable of the same
    # name: each local of the writer is exported before, empty.
    export token='' node_name='' dir='' priv='' path=''
    set -a
    kubehz::space_write_join_ticket worker-1 "${t}"
  }
  run _exported_write
  assert_success
  [ -s "${ENV_DIR}/during.env" ]
  [ "$(grep -c -F -- "${ticket#*.}" "${ENV_DIR}/during.env")" -eq 0 ]
  [ "$(cat "${output}")" = "${ticket}" ]
}

# The parts of the temp dir are read top-down, from / to the leaf (a stat
# stand-in logs each part it reads): a part that passes lets nobody else
# swap an entry in it, so each part that was checked stays the same up to
# the create. A bottom-up walk would let the owner of an ancestor that is
# not checked yet replace it after the parts below it passed. A refusal
# comes at the FIRST part that fails, and no part below it is read: with a
# parent and its leaf both writable by others, the message names the
# parent. The wanted order is built from the names of the path.
@test "space_join_tmp_dir: the parts are read top-down, and the first part that fails stops the walk" {
  local leaf real want="/" acc="" name parent
  local -a names
  mkdir -p "${BATS_TEST_TMPDIR}/td/a/b"
  chmod 700 "${BATS_TEST_TMPDIR}/td" "${BATS_TEST_TMPDIR}/td/a" "${BATS_TEST_TMPDIR}/td/a/b"
  STAT_LOG="${BATS_TEST_TMPDIR}/stat.log"
  export STAT_LOG
  stat() {
    printf '%s\n' "${@: -1}" >> "${STAT_LOG}"
    command stat "$@"
  }
  export -f stat
  leaf="${BATS_TEST_TMPDIR}/td/a/b"
  real=$(_real "${leaf}")
  IFS=/ read -r -a names <<< "${real#/}"
  for name in "${names[@]}"; do
    acc+="/${name}"
    want+=$'\n'"${acc}"
  done
  : > "${STAT_LOG}"
  TMPDIR="${leaf}" run kubehz::space_join_tmp_dir
  assert_success
  assert_output "${real}"
  [ "$(cat "${STAT_LOG}")" = "${want}" ]

  chmod 777 "${BATS_TEST_TMPDIR}/td/a" "${BATS_TEST_TMPDIR}/td/a/b"
  parent=$(_real "${BATS_TEST_TMPDIR}/td/a")
  : > "${STAT_LOG}"
  TMPDIR="${leaf}" run kubehz::space_join_tmp_dir
  assert_failure 2
  assert_output --partial "the temp dir for the join ticket is not safe: ${parent} is writable by others and has no sticky bit"
  [ "$(tail -n 1 "${STAT_LOG}")" = "${parent}" ]
  [ "$(grep -c -x -F -- "${real}" "${STAT_LOG}")" -eq 0 ]
}

# A command substitution strips every trailing newline, also those of a
# name. A TMPDIR whose name ends in a newline is checked and used under that
# name, not under the shorter name, which is another dir. Here the real dir
# is open to others and the shorter one is private: the check refuses the
# real one, and the writer makes nothing in either dir.
@test "space_join_tmp_dir: a TMPDIR whose name ends in a newline is checked under that name" {
  local base short long
  base=$(_real "${BATS_TEST_TMPDIR}")
  short="${base}/t" long="${base}/t"$'\n'
  mkdir -m 700 -- "${short}" "${long}"
  chmod 777 -- "${long}"
  TMPDIR="${long}" run kubehz::space_join_tmp_dir
  assert_failure 2
  assert_output --partial "the temp dir for the join ticket is not safe: ${long} is writable by others and has no sticky bit"
  TMPDIR="${long}" run kubehz::space_write_join_ticket worker-1 "$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)"
  assert_failure 1
  run find "${short}" "${long}" -mindepth 1
  assert_success
  assert_output ""
}

# The reverse: the real dir is private and the shorter one is open. The
# check passes, it prints the real name and a newline, and the ticket lands
# under the real name. The shorter dir stays empty.
@test "space_join_tmp_dir: a TMPDIR whose name ends in a newline gets the ticket under that name" {
  local base short long ticket path
  ticket=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  base=$(_real "${BATS_TEST_TMPDIR}")
  short="${base}/t" long="${base}/t"$'\n'
  mkdir -m 700 -- "${short}" "${long}"
  chmod 777 -- "${short}"
  # The x keeps the trailing newlines of the output.
  _tmp_dir_and_x() { TMPDIR="${long}" kubehz::space_join_tmp_dir && printf x; }
  run _tmp_dir_and_x
  assert_success
  [ "${output}" = "${long}"$'\n'x ]
  path=$(TMPDIR="${long}" kubehz::space_write_join_ticket worker-1 "${ticket}")
  [[ "${path}" == "${long}"/kubehz-join-*/kubehz-join-worker-1.token ]]
  [ "$(cat -- "${path}")" = "${ticket}" ]
  run find "${short}" -mindepth 1
  assert_success
  assert_output ""
}

# The physical path comes from pwd -P. A result that is empty or not
# absolute fails closed: no part is read, and the writer says that TMPDIR
# cannot be resolved and makes no dir.
@test "space_join_tmp_dir: a physical path that is empty or not absolute fails closed" {
  local out ticket
  ticket=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  for out in '' 'relative/dir'; do
    export PWD_OUT="${out}"
    pwd() { printf '%s\n' "${PWD_OUT}"; }
    TMPDIR="${BATS_TEST_TMPDIR}" run kubehz::space_join_tmp_dir
    assert_failure 1
    assert_output ""
    TMPDIR="${BATS_TEST_TMPDIR}" run kubehz::space_write_join_ticket worker-1 "${ticket}"
    unset -f pwd
    assert_failure 1
    assert_output "the temp dir (TMPDIR) cannot be resolved"
  done
}

# A readonly name makes a local fail. A readonly nameref of a caller on the
# name of a ticket local would then take the ticket into the variable it
# names (here an exported one, so a child would get it). The mint declares
# these locals before the request and stops when one fails: an error, no
# request (a refusal costs no live ticket), no child of the write, and the
# target of the nameref stays empty, also for a child after the mint.
@test "space_mint_join: a readonly nameref on a ticket name stops it before the mint" {
  local ticket name
  ticket=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  MINT_FILE="${BATS_TEST_TMPDIR}/mint.json"
  jq -nc --arg t "${ticket}" '{ok: true, data: {token: $t, expiresAt: "2026-08-07T20:00:00Z"}}' > "${MINT_FILE}"
  ENV_DIR="${BATS_TEST_TMPDIR}"
  export MINT_FILE ENV_DIR
  curl() {
    env > "${ENV_DIR}/curl.env"
    cat > /dev/null
    printf '%s\n201' "$(cat "${MINT_FILE}")"
  }
  mktemp() {
    env > "${ENV_DIR}/mktemp.env"
    command mktemp "$@"
  }
  export -f curl mktemp
  _nameref_mint() {
    export escaped=''
    declare -g -r -n "${1}=escaped"
    local rc=0
    kubehz::space_mint_join sp-123 worker-1 || rc=$?
    env > "${ENV_DIR}/after.env"
    printf '%s' "${escaped}" > "${ENV_DIR}/escaped.after"
    return "${rc}"
  }
  for name in token_json token expires; do
    rm -f -- "${ENV_DIR}/curl.env" "${ENV_DIR}/mktemp.env" "${ENV_DIR}/after.env" "${ENV_DIR}/escaped.after"
    run _nameref_mint "${name}"
    assert_failure 1
    assert_output --partial "kubehz::_space_mint_join: a local cannot be declared (a readonly name)"
    refute_output --partial "${ticket#*.}"
    [ ! -e "${ENV_DIR}/curl.env" ]
    [ ! -e "${ENV_DIR}/mktemp.env" ]
    [ -s "${ENV_DIR}/after.env" ]
    [ "$(grep -c -F -- "${ticket#*.}" "${ENV_DIR}/after.env")" -eq 0 ]
    [ -e "${ENV_DIR}/escaped.after" ]
    [ ! -s "${ENV_DIR}/escaped.after" ]
  done
}

# Under shopt localvar_inherit (BASHOPTS in the environment can turn it
# on), a local takes the attributes and the value of a variable of the
# same name in a caller scope. An integer one (declare -i) would print the
# ticket, the response or the API token in an arithmetic error. Each name
# of the api call (body, raw), of http::curl_config (opt, value, out) and
# of the mint (token_json, token, expires) is an integer local of the
# caller here: the mint goes through, the request carries the bearer, no
# ticket and no API token is printed or reaches a child, the file holds the
# ticket, and the integers of the caller keep their values.
@test "space_mint_join: under localvar_inherit, integers of a caller print no ticket" {
  local ticket f path
  ticket=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  MINT_FILE="${BATS_TEST_TMPDIR}/mint.json"
  jq -nc --arg t "${ticket}" '{ok: true, data: {token: $t, expiresAt: "2026-08-07T20:00:00Z"}}' > "${MINT_FILE}"
  ENV_DIR="${BATS_TEST_TMPDIR}"
  export MINT_FILE ENV_DIR
  curl() {
    env > "${ENV_DIR}/curl.env"
    cat > "${ENV_DIR}/curl.cfg"
    printf '%s\n201' "$(cat "${MINT_FILE}")"
  }
  mktemp() {
    env > "${ENV_DIR}/mktemp.env"
    command mktemp "$@"
  }
  export -f curl mktemp
  _inherit_mint() {
    export -n KUBEHZ_TOKEN
    shopt -s localvar_inherit
    local -i body=0 raw=0 opt=0 value=0 out=0 token_json=0 token=0 expires=0
    kubehz::space_mint_join sp-123 worker-1 || return
    env > "${ENV_DIR}/after.env"
    declare -p body raw opt value out token_json token expires > "${ENV_DIR}/caller.after"
  }
  run _inherit_mint
  assert_success
  assert_output --partial "(written to "
  refute_output --partial "${ticket#*.}"
  refute_output --partial "${KUBEHZ_TOKEN}"
  [ "$(cat "${ENV_DIR}/curl.cfg")" = "header = \"Authorization: Bearer ${KUBEHZ_TOKEN}\"" ]
  for f in curl mktemp after; do
    [ -s "${ENV_DIR}/${f}.env" ]
    [ "$(grep -c -F -- "${ticket#*.}" "${ENV_DIR}/${f}.env")" -eq 0 ]
    [ "$(grep -c -F -- "${KUBEHZ_TOKEN}" "${ENV_DIR}/${f}.env")" -eq 0 ]
  done
  [ "$(wc -l < "${ENV_DIR}/caller.after")" -eq 8 ]
  [ "$(grep -c -v -x -E 'declare -i [a-z_]+="0"' "${ENV_DIR}/caller.after")" -eq 0 ]
  path=$(sed -n 's/^    (written to \(.*\), mode 0600)$/\1/p' <<< "${output}")
  [ -n "${path}" ]
  [ "$(cat "${path}")" = "${ticket}" ]
}

# The writer on its own (kubehz::write_join_file, through the ticket
# wrapper): a readonly nameref of a caller on the name of any of its six
# locals stops it before the write (an error, rc 1, no child, no
# directory), and the target of the nameref stays empty.
@test "space_write_join_ticket: a readonly nameref on a local name stops it before the write" {
  local ticket name
  local -a dirs
  ticket=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  printf '%s' "${ticket}" > "${BATS_TEST_TMPDIR}/ticket"
  ENV_DIR="${BATS_TEST_TMPDIR}"
  export ENV_DIR
  mktemp() {
    env > "${ENV_DIR}/mktemp.env"
    command mktemp "$@"
  }
  export -f mktemp
  _nameref_write() {
    local t rc=0
    t=$(cat "${ENV_DIR}/ticket")
    export escaped=''
    declare -g -r -n "${1}=escaped"
    kubehz::space_write_join_ticket worker-1 "${t}" || rc=$?
    env > "${ENV_DIR}/after.env"
    printf '%s' "${escaped}" > "${ENV_DIR}/escaped.after"
    return "${rc}"
  }
  for name in node_name ext content dir priv path; do
    rm -f -- "${ENV_DIR}/mktemp.env" "${ENV_DIR}/after.env" "${ENV_DIR}/escaped.after"
    run _nameref_write "${name}"
    assert_failure 1
    assert_output --partial "kubehz::write_join_file: a local cannot be declared (a readonly name)"
    refute_output --partial "${ticket#*.}"
    [ ! -e "${ENV_DIR}/mktemp.env" ]
    [ -s "${ENV_DIR}/after.env" ]
    [ "$(grep -c -F -- "${ticket#*.}" "${ENV_DIR}/after.env")" -eq 0 ]
    [ -e "${ENV_DIR}/escaped.after" ]
    [ ! -s "${ENV_DIR}/escaped.after" ]
    dirs=("${TMPDIR}"/kubehz-join-*)
    [ ! -e "${dirs[0]}" ]
  done
}

# The writer on its own under localvar_inherit (kubehz::write_join_file,
# through the ticket wrapper), with each of its six names an integer local
# of the caller: the write goes through, no ticket is printed or reaches a
# child, and the integers keep their values.
@test "space_write_join_ticket: under localvar_inherit, integers of a caller print no ticket" {
  local ticket
  ticket=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  printf '%s' "${ticket}" > "${BATS_TEST_TMPDIR}/ticket"
  ENV_DIR="${BATS_TEST_TMPDIR}"
  export ENV_DIR
  mktemp() {
    env > "${ENV_DIR}/mktemp.env"
    command mktemp "$@"
  }
  export -f mktemp
  _inherit_write() {
    local t
    t=$(cat "${ENV_DIR}/ticket")
    shopt -s localvar_inherit
    local -i node_name=0 ext=0 content=0 dir=0 priv=0 path=0
    kubehz::space_write_join_ticket worker-1 "${t}" || return
    env > "${ENV_DIR}/after.env"
    declare -p node_name ext content dir priv path > "${ENV_DIR}/caller.after"
  }
  run _inherit_write
  assert_success
  refute_output --partial "${ticket#*.}"
  [ "$(cat "${output}")" = "${ticket}" ]
  [ -s "${ENV_DIR}/mktemp.env" ]
  [ "$(grep -c -F -- "${ticket#*.}" "${ENV_DIR}/mktemp.env")" -eq 0 ]
  [ "$(grep -c -F -- "${ticket#*.}" "${ENV_DIR}/after.env")" -eq 0 ]
  [ "$(wc -l < "${ENV_DIR}/caller.after")" -eq 6 ]
  [ "$(grep -c -v -x -E 'declare -i [a-z_]+="0"' "${ENV_DIR}/caller.after")" -eq 0 ]
}

# The api call: a readonly nameref of a caller on body or raw stops it
# before the request (no curl, no "unreachable" line), and the target of
# the nameref gets neither the request body nor the response. Both carry a
# canary built at runtime.
@test "space_api: a readonly nameref on body or raw stops it before the request" {
  local canary name
  canary="canary-$(printf '%s' body-of-the-request)"
  RESP_CANARY="canary-$(printf '%s' the-response)"
  OLD_BODY="canary-$(printf '%s' an-earlier-response)"
  ENV_DIR="${BATS_TEST_TMPDIR}"
  export ENV_DIR
  printf '{"ok":true,"data":{"note":"%s"}}' "${RESP_CANARY}" > "${ENV_DIR}/resp.json"
  curl() {
    env > "${ENV_DIR}/curl.env"
    cat > /dev/null
    printf '%s\n200' "$(cat "${ENV_DIR}/resp.json")"
  }
  export -f curl
  _nameref_api() {
    local rc=0
    export escaped=''
    declare -g -r -n "${1}=escaped"
    # The globals of an earlier call: the refusal must not leave them.
    KUBEHZ_SPACE_API_STATUS=500 KUBEHZ_SPACE_API_CURL_RC=7 KUBEHZ_SPACE_API_BODY="${OLD_BODY}"
    kubehz::space_api POST /api/spaces "{\"note\":\"${2}\"}" || rc=$?
    env > "${ENV_DIR}/after.env"
    printf '%s' "${escaped}" > "${ENV_DIR}/escaped.after"
    printf '%s|%s|%s' "${KUBEHZ_SPACE_API_STATUS-unset}" "${KUBEHZ_SPACE_API_CURL_RC-unset}" "${KUBEHZ_SPACE_API_BODY-unset}" > "${ENV_DIR}/globals.after"
    return "${rc}"
  }
  for name in body raw; do
    rm -f -- "${ENV_DIR}/curl.env" "${ENV_DIR}/after.env" "${ENV_DIR}/escaped.after"
    run _nameref_api "${name}" "${canary}"
    assert_failure 1
    assert_output --partial "kubehz::api_call: a local cannot be declared (a readonly name)"
    refute_output --partial "kubehz API unreachable"
    refute_output --partial "${canary}"
    refute_output --partial "${RESP_CANARY}"
    refute_output --partial "${OLD_BODY}"
    [ ! -e "${ENV_DIR}/curl.env" ]
    [ "$(grep -c -F -e "${canary}" -e "${RESP_CANARY}" "${ENV_DIR}/after.env")" -eq 0 ]
    [ -e "${ENV_DIR}/escaped.after" ]
    [ ! -s "${ENV_DIR}/escaped.after" ]
    [ "$(cat "${ENV_DIR}/globals.after")" = "||" ]
  done
}

# The api call under localvar_inherit, with body, raw, opt, value and out
# integer locals of the caller, and the response global an integer global:
# the call goes through, the request carries the bearer, nothing of the
# body, the response or the API token is printed, the response lands in
# KUBEHZ_SPACE_API_BODY, and the integers of the caller keep their values.
@test "space_api: under localvar_inherit, integers of a caller print no body and no response" {
  local canary
  canary="canary-$(printf '%s' body-of-the-request)"
  RESP_CANARY="canary-$(printf '%s' the-response)"
  ENV_DIR="${BATS_TEST_TMPDIR}"
  export ENV_DIR
  printf '{"ok":true,"data":{"note":"%s"}}' "${RESP_CANARY}" > "${ENV_DIR}/resp.json"
  curl() {
    env > "${ENV_DIR}/curl.env"
    cat > "${ENV_DIR}/curl.cfg"
    printf '%s\n200' "$(cat "${ENV_DIR}/resp.json")"
  }
  export -f curl
  _inherit_api() {
    export -n KUBEHZ_TOKEN
    declare -g -i KUBEHZ_SPACE_API_BODY=0
    shopt -s localvar_inherit
    local -i body=0 raw=0 opt=0 value=0 out=0
    kubehz::space_api POST /api/spaces "{\"note\":\"${1}\"}" || return
    printf '%s' "${KUBEHZ_SPACE_API_BODY}" > "${ENV_DIR}/body.after"
    declare -p body raw opt value out > "${ENV_DIR}/caller.after"
  }
  run _inherit_api "${canary}"
  assert_success
  refute_output --partial "${canary}"
  refute_output --partial "${RESP_CANARY}"
  refute_output --partial "${KUBEHZ_TOKEN}"
  [ "$(cat "${ENV_DIR}/curl.cfg")" = "header = \"Authorization: Bearer ${KUBEHZ_TOKEN}\"" ]
  [ "$(grep -c -F -e "${RESP_CANARY}" -e "${KUBEHZ_TOKEN}" "${ENV_DIR}/curl.env")" -eq 0 ]
  [ "$(jq -r .data.note "${ENV_DIR}/body.after")" = "${RESP_CANARY}" ]
  [ "$(wc -l < "${ENV_DIR}/caller.after")" -eq 5 ]
  [ "$(grep -c -v -x -E 'declare -i [a-z_]+="0"' "${ENV_DIR}/caller.after")" -eq 0 ]
}

# The response goes to KUBEHZ_SPACE_API_BODY. declare -g follows a nameref
# (a readonly one too): the response would go into the variable it names.
# A local of a caller with this name gets the response instead of the
# global: an integer one would print it in an arithmetic error, an
# exported one would give it to a child. The api call checks that the name
# is a plain, empty string before the request, and else stops: no curl,
# no response anywhere.
@test "space_api: the response name must be a plain variable" {
  local f
  RESP_CANARY="canary-$(printf '%s' the-response)"
  ENV_DIR="${BATS_TEST_TMPDIR}"
  export ENV_DIR
  printf '{"ok":true,"data":{"note":"%s"}}' "${RESP_CANARY}" > "${ENV_DIR}/resp.json"
  curl() {
    env > "${ENV_DIR}/curl.env"
    cat > /dev/null
    printf '%s\n200' "$(cat "${ENV_DIR}/resp.json")"
  }
  export -f curl
  _nameref_response() {
    local rc=0
    export escaped=''
    declare -g -r -n KUBEHZ_SPACE_API_BODY=escaped
    kubehz::space_api GET /api/spaces || rc=$?
    env > "${ENV_DIR}/after.env"
    printf '%s' "${escaped}" > "${ENV_DIR}/escaped.after"
    return "${rc}"
  }
  _integer_response() {
    local -i KUBEHZ_SPACE_API_BODY=0
    kubehz::space_api GET /api/spaces
  }
  _export_response() {
    local -x KUBEHZ_SPACE_API_BODY=''
    kubehz::space_api GET /api/spaces
  }
  for f in _nameref_response _integer_response _export_response; do
    rm -f -- "${ENV_DIR}/curl.env" "${ENV_DIR}/after.env" "${ENV_DIR}/escaped.after"
    run "${f}"
    assert_failure 1
    assert_output --partial "kubehz::api_call: KUBEHZ_SPACE_API_BODY is not a plain variable (a nameref, an integer or an export of the caller)"
    refute_output --partial "${RESP_CANARY}"
    [ ! -e "${ENV_DIR}/curl.env" ]
  done
  run _nameref_response
  [ "$(grep -c -F -- "${RESP_CANARY}" "${ENV_DIR}/after.env")" -eq 0 ]
  [ -e "${ENV_DIR}/escaped.after" ]
  [ ! -s "${ENV_DIR}/escaped.after" ]
}

# nocasematch would let an uppercase ticket through the shape check: the
# check turns it off and sets it back after. As the Go twin's joinTokenRe.
@test "space_mint_join: nocasematch does not widen the shape check" {
  local good bad
  good=$(printf '%s.%s' a1b2c3 d4e5f6g7h8i9j0k1)
  bad="${good^^}"
  _MINT_BODY=$(jq -nc --arg t "${bad}" '{ok: true, data: {token: $t, expiresAt: "soon"}}')
  export _MINT_BODY
  curl() {
    printf '%s\n201' "${_MINT_BODY}"
  }
  export -f curl
  _ncm_mint() {
    local rc=0
    shopt -s nocasematch
    kubehz::space_mint_join sp-123 worker-1 || rc=$?
    shopt -q nocasematch && echo "nocasematch is on again"
    return "${rc}"
  }
  run _ncm_mint
  assert_failure
  assert_output --partial "kubehz API returned a join ticket for 'worker-1' in a shape this CLI does not recognise; nothing was written"
  assert_output --partial "nocasematch is on again"
  refute_output --partial "${bad}"
  local dirs=("${TMPDIR}"/kubehz-join-*)
  [ ! -e "${dirs[0]}" ]
}

@test "provision_shared: a lost create race adopts via re-lookup" {
  yq_space_defaults
  CURL_STATE="${BATS_TEST_TMPDIR}/race"
  export CURL_STATE
  curl() {
    local method="GET" url=""
    while (( $# )); do
      case "$1" in
        -X) method="$2"; shift 2 ;;
        https://*) url="$1"; shift ;;
        -d) shift 2 ;;
        *) shift ;;
      esac
    done
    case "${method} ${url##*api.example.test}" in
      "GET /api/spaces")
        # First list: empty. After the racing 409: the winner's row.
        if [[ -f "${CURL_STATE}" ]]; then
          printf '{"ok":true,"data":[{"id":"sp-race","slug":"acme","status":"Active"}]}\n200'
        else
          printf '{"ok":true,"data":[]}\n200'
        fi ;;
      "POST /api/spaces")
        touch "${CURL_STATE}"
        printf '{"ok":false,"data":{"code":"CONFLICT","message":"slug exists"}}\n409' ;;
      "GET /api/spaces/sp-race")
        printf '{"ok":true,"data":{"id":"sp-race","status":"Active"}}\n200' ;;
      *)
        printf '{"ok":false}\n500' ;;
    esac
  }
  export -f curl

  run kubehz::provision_shared "acme.example.org" "/dev/null"
  assert_success
  assert_output --partial "Space 'acme' is Active (id: sp-race)"
}

@test "provision_shared: refuses to run without KUBEHZ_TOKEN" {
  yq_space_defaults
  unset KUBEHZ_TOKEN

  run kubehz::provision_shared "acme.example.org" "/dev/null"
  assert_failure
  assert_output --partial "KUBEHZ_TOKEN is required"
}

# ── destroy ──────────────────────────────────────────────

# kubehz::redirect_host over the cases of
# tests/fixtures/kubehz-redirect-host/cases.tsv: a Location, a tab, and the
# host that the message shows ("-": "an unknown address"), for a request
# to https://api.example.test/api/x. Also an authority of 260 and of 261
# bytes, and no Location. The Go twin reads the same file: TestRedirectHost.
@test "redirect_host: the host that a Location names, or none, as in the Go twin" {
  local loc want got n=0
  while IFS=$'\t' read -r loc want; do
    [[ "${want}" != - ]] || want=""
    n=$(( n + 1 ))
    got="$(kubehz::redirect_host "https://api.example.test/api/x" "${loc}")"
    [[ "${got}" == "${want}" ]] || { echo "redirect_host '${loc}' = '${got}', want '${want}'"; return 1; }
  done < "${_PROJECT_ROOT}/tests/fixtures/kubehz-redirect-host/cases.tsv"
  (( n >= 20 ))
  local long
  long="$(printf 'a%.0s' {1..260})"
  [[ "$(kubehz::redirect_host "https://api.example.test/x" "https://${long}/x")" == "${long}" ]]
  [[ -z "$(kubehz::redirect_host "https://api.example.test/x" "https://${long}a/x")" ]]
  [[ -z "$(kubehz::redirect_host "https://api.example.test/x" "")" ]]
}

# _redirect_curl <route> <code> <location>: a curl that replies to <route>
# ("<METHOD> <path>") with <code> and the Location <location>, the space
# list with no space (or the one of STUB_SPACE_ROW), the Space sp-123 as
# Active, and anything else with 500. It logs each request line to
# CURL_LOG.
_redirect_curl() {
  export STUB_ROUTE="$1" STUB_CODE="$2" STUB_LOC="$3" CURL_LOG="${BATS_TEST_TMPDIR}/curl.log"
  : > "${CURL_LOG}"
  curl() {
    local method="GET" url=""
    while (( $# )); do
      case "$1" in
        -X) method="$2"; shift 2 ;;
        https://*) url="$1"; shift ;;
        -d|-w|-H|-K) shift 2 ;;
        *) shift ;;
      esac
    done
    echo "${method} ${url##*api.example.test}" >> "${CURL_LOG}"
    case "${method} ${url##*api.example.test}" in
      "${STUB_ROUTE}")
        printf '\n%s\n%s' "${STUB_LOC}" "${STUB_CODE}" ;;
      "GET /api/spaces")
        printf '%s\n\n200' "{\"ok\":true,\"data\":[${STUB_SPACE_ROW:-}]}" ;;
      "POST /api/spaces")
        printf '%s\n\n201' '{"ok":true,"data":{"id":"sp-123","slug":"acme","status":"Pending"}}' ;;
      "GET /api/spaces/sp-123")
        printf '%s\n\n200' '{"ok":true,"data":{"id":"sp-123","status":"Active"}}' ;;
      *)
        printf '%s\n\n500' '{"ok":false}' ;;
    esac
  }
  export -f curl
}

# The create, the join ticket and the delete of a Space follow no redirect:
# a 3xx reply is refused with its status and the host that its Location
# names, and no request goes to the Location. The Go twin:
# TestSpaceLifecycleRefusesARedirect.
@test "space_ensure, space_mint_join and destroy_shared: a redirect is refused" {
  bats_require_minimum_version 1.5.0
  yq_space_defaults
  local help="  lo follows no redirect on a call to the api. Set spec.kubehz.apiUrl to the address that replies without a redirect."

  _redirect_curl "POST /api/spaces" 307 "https://other.example/api/spaces"
  kubehz::space_config "acme.example.org" "/dev/null"
  run --separate-stderr kubehz::space_ensure "acme.example.org" "/dev/null"
  assert_failure
  [[ "${stderr}" == *"[error] kubehz: the api replied to POST /api/spaces with HTTP 307, a redirect to other.example."$'\n'"${help}"* ]] || { echo "${stderr}"; return 1; }

  _redirect_curl "POST /api/spaces/sp-123/join-token" 302 "/moved"
  run --separate-stderr kubehz::space_mint_join sp-123 worker-1
  assert_failure
  [[ "${stderr}" == *"[error] kubehz: the api replied to POST /api/spaces/sp-123/join-token with HTTP 302, a redirect to api.example.test."$'\n'"${help}"* ]] || { echo "${stderr}"; return 1; }
  run grep -c moved "${CURL_LOG}"
  assert_output 0

  export STUB_SPACE_ROW='{"id":"sp-9","slug":"acme","status":"Active"}'
  _redirect_curl "DELETE /api/spaces/sp-9" 308 "/api/spaces/sp-9/"
  run --separate-stderr kubehz::destroy_shared "acme.example.org" "/dev/null"
  assert_failure
  [[ "${stderr}" == *"[error] kubehz: the api replied to DELETE /api/spaces/sp-9 with HTTP 308, a redirect to api.example.test."$'\n'"${help}"* ]] || { echo "${stderr}"; return 1; }
  [[ "${output}" != *removed* ]]
  unset STUB_SPACE_ROW
}

@test "destroy_shared: deletes the space found by slug" {
  yq_space_defaults
  curl() {
    local method="GET" url=""
    while (( $# )); do
      case "$1" in
        -X) method="$2"; shift 2 ;;
        https://*) url="$1"; shift ;;
        -d) shift 2 ;;
        *) shift ;;
      esac
    done
    case "${method} ${url##*api.example.test}" in
      "GET /api/spaces")
        printf '{"ok":true,"data":[{"id":"sp-9","slug":"acme","status":"Active"}]}\n200' ;;
      "DELETE /api/spaces/sp-9")
        printf '{"ok":true}\n200' ;;
      *)
        printf '{"ok":false}\n500' ;;
    esac
  }
  export -f curl

  run kubehz::destroy_shared "acme.example.org" "/dev/null"
  assert_success
  assert_output --partial "Space 'acme' removed (id: sp-9)"
}

@test "destroy_shared: absent space is a clean no-op" {
  yq_space_defaults
  curl() {
    printf '{"ok":true,"data":[]}\n200'
  }
  export -f curl

  run kubehz::destroy_shared "acme.example.org" "/dev/null"
  assert_success
  assert_output --partial "nothing to destroy"
}

# ── status ───────────────────────────────────────────────

@test "space_status: renders phase, the three numbers and the node table" {
  yq_space_defaults
  curl() {
    local method="GET" url=""
    while (( $# )); do
      case "$1" in
        -X) method="$2"; shift 2 ;;
        https://*) url="$1"; shift ;;
        -d) shift 2 ;;
        *) shift ;;
      esac
    done
    case "${method} ${url##*api.example.test}" in
      "GET /api/spaces")
        printf '{"ok":true,"data":[{"id":"sp-5","slug":"acme","status":"Active","maxNodes":2,"maxNamespaces":1,"maxObjectKiB":256}]}\n200' ;;
      "GET /api/spaces/sp-5/nodes")
        # The REAL route shape (kubehz-api nodes.get.ts): an OBJECT with
        # `nodes` (each {name,…} — not nodeName) and `usage` — the old
        # bare-array mock is exactly why the parsing bug survived its tests.
        printf '{"ok":true,"data":{"nodes":[{"name":"worker-1","status":"Ready","lane":"hcloud"}],"usage":{"nodes":1,"maxNodes":2}}}\n200' ;;
      *)
        printf '{"ok":false}\n500' ;;
    esac
  }
  export -f curl

  run kubehz::space_status "acme.example.org" "/dev/null"
  assert_success
  assert_output --partial "Phase:   Active"
  assert_output --partial "Limits:  nodes 2, namespaces 1, object cap 256 KiB"
  assert_output --partial "worker-1  Ready  hcloud"
}

# ── docs ↔ code: the hosting enum must not drift ─────────
# The public docs state the accepted values in three places (the guide's yaml
# example, its axis table, and the specs reference). A value the code accepts
# but the docs omit is an undiscoverable feature; a value the docs promise but
# the code rejects is a broken promise. `shared` was missing from the specs
# reference until P4.4 — exactly this drift, caught by reading rather than by
# a test. Now it is a test.

@test "docs: the documented hosting enum matches what validate_config accepts" {
  local guide="${_PROJECT_ROOT}/docs/guide/kubehz.md"
  local specs="${_PROJECT_ROOT}/docs/reference/specs.md"
  [ -f "${guide}" ] && [ -f "${specs}" ]

  # The values the CODE accepts, read from the case arm itself.
  local accepted
  accepted=$(grep -oE '^[[:space:]]+self\|hosted\|shared\)' "${_PROJECT_ROOT}/.lok8s/libs/kubehz/main" | tr -d ' )')
  [ "${accepted}" = "self|hosted|shared" ]

  # Each documented surface must name every accepted value.
  local value
  for value in self hosted shared; do
    grep -q "hosting: self | hosted | shared" "${specs}" \
      || { echo "specs.md yaml block does not list the full hosting enum" >&2; return 1; }
    grep -qE "\`${value}\`" "${guide}" \
      || { echo "guide does not document hosting value: ${value}" >&2; return 1; }
    grep -qE "\`${value}\`" "${specs}" \
      || { echo "specs reference does not document hosting value: ${value}" >&2; return 1; }
  done
}

@test "docs: the Kubehz driver kind is documented wherever the driver list is" {
  local specs="${_PROJECT_ROOT}/docs/reference/specs.md"
  # The kind exists as a driver on disk...
  [ -f "${_PROJECT_ROOT}/.lok8s/drivers/kubehz/main" ]
  # ...so both driver lists in the reference must name it, or a user reading
  # the spec cannot discover the one kind that hosting: shared requires.
  grep -q 'kind: Lo | KubeOne | Capi | Kkp | Kubehz' "${specs}"
  grep -qE '\| `kind` \| yes \|.*`Kubehz`' "${specs}"
}

# ── the auth contract ────────────────────────────────────

@test "space_api: every call carries the bearer token — a driver that drops auth must fail HERE" {
  # The other mocks in this file ignore -H entirely, so a regression that
  # stops sending Authorization would stay green everywhere else. This one
  # test pins the header contract for the whole client.
  # The bearer reaches curl in a config on stdin (-K -), never on argv:
  # curl_capture reads it the way curl does.
  source "${_PROJECT_ROOT}/tests/lib/curl_capture.sh"
  curl() {
    local auth_seen=""
    [[ " $* " != *"khz_test_token"* ]] || { printf '{"error":"bearer on argv"}\n400'; return 0; }
    curl_capture "$@"
    # EXACT bearer required: any-non-empty let a wrong variable
    # (e.g. HCLOUD_TOKEN) pass. The sentinel is pinned by the test env, and
    # the empty-token leg cannot match because ?* demands substance.
    [[ $'\n'"${CURL_HEADERS}" == *$'\n'"Authorization: Bearer khz_test_token"$'\n'* ]] && auth_seen=1
    if [[ -z "${auth_seen}" ]]; then
      printf '{"error":"no bearer"}\n401'
      return 0
    fi
    printf '{"ok":true,"data":{"id":"sp-auth"}}\n200'
  }
  export -f curl

  run kubehz::space_api GET "/api/spaces/sp-auth"
  [ "$status" -eq 0 ]
  # And the negative leg: an empty token env must not silently send
  # "Bearer " — the api answers 401 and space_api reports non-2xx (rc 2).
  local saved="${KUBEHZ_TOKEN}"
  KUBEHZ_TOKEN=""
  run kubehz::space_api GET "/api/spaces/sp-auth"
  [ "$status" -ne 0 ]
  KUBEHZ_TOKEN="${saved}"
}

@test "space_api: a curl failure is rc 1 with the unreachable line; space_api_call keeps the curl code and prints none" {
  bats_require_minimum_version 1.5.0
  curl() { echo "curl: (7) stub failure" >&2; return 7; }
  export -f curl

  run --separate-stderr kubehz::space_api GET "/api/spaces"
  [ "$status" -eq 1 ]
  [[ "${stderr}" == "curl: (7) stub failure"$'\n'"[error] kubehz API unreachable (GET /api/spaces)" ]]

  # The caller that tells "before the send" from "after it" (node::maintain)
  # reads the curl code and renders the failure itself.
  local rc=0
  kubehz::space_api_call POST "/api/spaces" '{}' 2>"${BATS_TEST_TMPDIR}/call.err" || rc=$?
  [ "${rc}" -eq 1 ]
  [ "${KUBEHZ_SPACE_API_CURL_RC}" = "7" ]
  [[ "$(cat "${BATS_TEST_TMPDIR}/call.err")" == "curl: (7) stub failure" ]]

  # The token check refuses before curl runs: no curl code, and space_api
  # adds no unreachable line to the check's own.
  KUBEHZ_TOKEN=$'khz_test_token\r' run --separate-stderr kubehz::space_api GET "/api/spaces"
  [ "$status" -eq 1 ]
  [[ "${stderr}" == *"must not contain a control character"* ]]
  [[ "${stderr}" != *"unreachable"* ]]
}

# The mint of a node join (mark-nul) bounds curl as the Go twin bounds the
# request: a connect ends after 30 s, the whole request after
# kubehz::space_api_mint_max_time (150 s). The other calls get no bound. A
# No call follows a redirect (no -L), a GET too.
@test "space_api_call: mark-nul gives curl --connect-timeout 30 and --max-time of the mint, the other calls none" {
  local argv="${BATS_TEST_TMPDIR}/curl.argv"
  curl() {
    printf '%s\n' "$@" > "${BATS_TEST_TMPDIR}/curl.argv"
    printf '{"ok":true}\n200'
  }
  export -f curl

  kubehz::space_api_call POST /api/clusters/cl-1234abcd/nodes/join-token '{}' mark-nul
  [ "$(head -n 9 "${argv}")" = "$(printf '%s\n' -q -K - --connect-timeout 30 --max-time 150 -sS -w)" ]
  [ "$(sed -n '10,12p' "${argv}")" = "$(printf '%s\n' '' '%header{location}' '%{http_code}')" ]

  # The bound comes from the function.
  kubehz::space_api_mint_max_time() { echo 7; }
  kubehz::space_api_call POST /api/clusters/cl-1234abcd/nodes/join-token '{}' mark-nul
  [ "$(sed -n '6,7p' "${argv}")" = "$(printf '%s\n' --max-time 7)" ]

  kubehz::space_api_call POST /api/spaces '{}'
  [ "$(head -n 5 "${argv}")" = "$(printf '%s\n' -q -K - -sS -w)" ]
  run grep -c -x -e --connect-timeout -e --max-time -e -L -- "${argv}"
  [ "${output}" = 0 ]

  kubehz::space_api_call GET /api/spaces
  [ "$(head -n 5 "${argv}")" = "$(printf '%s\n' -q -K - -sS -w)" ]
  run grep -c -x -e -L -- "${argv}"
  [ "${output}" = 0 ]
}

# ── mutation pins for the guards ─────────────────────────
# Each of these fails if its guard is deleted: the hosting check of
# validate_config, the 401 and 404 exits of space_wait_active, the parse
# refusal of space_config and the read guard of the driver. Before these
# tests, a change could delete all of those guards and the suite stayed green.

@test "validate_config: rejects access: registered with hosting: shared (a Space has no agent)" {
  export LOK8S_KUBEHZ_HOSTING="shared" LOK8S_KUBEHZ_ACCESS="registered" \
         LOK8S_KUBEHZ_API_URL="https://api.example.test" LOK8S_KUBEHZ_KIND="Kubehz"
  run kubehz::validate_config
  [ "$status" -ne 0 ]
  [[ "$output" == *"access: none"* ]]
}

# The wait for Active reads the phase from the reply of the route (200)
# only. A redirect whose body says Active is refused with the redirect line
# (the quiet call printed it to /dev/null), and a 500 whose body says Active
# is no Active: the wait ends at its time limit. The Go twin:
# TestSpaceWaitActiveNeedsTheReplyOfTheRoute.
@test "space_wait_active: the phase comes from a 200 only, and a redirect is refused" {
  bats_require_minimum_version 1.5.0
  export STUB_CODE=308
  curl() { printf '%s\n%s\n%s' '{"ok":true,"data":{"id":"sp-x","status":"Active"}}' "https://other.example/api/spaces/sp-x" "${STUB_CODE}"; }
  export -f curl
  run --separate-stderr kubehz::space_wait_active "sp-x" 60
  assert_failure
  assert_equal "${stderr}" "[error] kubehz: the api replied to GET /api/spaces/sp-x with HTTP 308, a redirect to other.example."$'\n'"  lo follows no redirect on a call to the api. Set spec.kubehz.apiUrl to the address that replies without a redirect."

  export STUB_CODE=500
  sleep() { :; }
  export -f sleep
  run --separate-stderr kubehz::space_wait_active "sp-x" 10
  assert_failure
  [[ "${stderr}" == *"Timed out waiting for space sp-x to become Active after 10s"* ]] || { echo "${stderr}"; return 1; }
}

# A Location can carry a secret in its query string. lo keeps no raw
# Location in a global: kubehz::space_api_call computes the host of the
# message under its own set +x and keeps only that, never exported. So
# under set -x no trace line holds the query, and a child gets neither the
# Location nor the host, also when the caller exported the name before (the
# Go twin keeps no such state).
@test "space_api_call: the raw Location of a redirect reaches no trace line and no child" {
  bats_require_minimum_version 1.5.0
  export STUB_MARK="qx7mark"
  curl() { printf '%s\n%s\n%s' '{"ok":true,"data":{"status":"Active"}}' "https://other.example/x?t=${STUB_MARK}" 308; }
  export -f curl
  export KUBEHZ_SPACE_API_REDIRECT_HOST=caller
  _traced() {
    local rc=0
    set -x
    kubehz::space_wait_active "sp-x" 60 || rc=$?
    set +x
    env > "${BATS_TEST_TMPDIR}/child.env"
    return "${rc}"
  }
  run --separate-stderr _traced
  assert_failure
  [[ "${stderr}" == *"a redirect to other.example."* ]] || { echo "${stderr}"; return 1; }
  [[ "${stderr}" == *"+ "* ]] || { echo "no trace line: ${stderr}"; return 1; }
  [[ "${stderr}" != *"${STUB_MARK}"* ]] || { echo "the trace holds the query of the Location"; return 1; }
  run grep -c -e "t=${STUB_MARK}" -e KUBEHZ_SPACE_API_REDIRECT_HOST "${BATS_TEST_TMPDIR}/child.env"
  assert_output 0
}

# kubehz::space_api_call is a wrapper of kubehz::api_call with the base of
# the active domain (LOK8S_KUBEHZ_API_URL). At its boundary the call is the
# same as before the core took a base: the URL, the globals and the codes of
# a 2xx, a reply that is no 2xx, a curl failure and a redirect.
@test "space_api_call: the URL, the globals and the codes at the base of the domain" {
  export LOK8S_KUBEHZ_API_URL="https://api.example.test" KUBEHZ_TOKEN="t" URLS="${BATS_TEST_TMPDIR}/urls"
  : > "${URLS}"
  curl() {
    local a url=""
    for a in "$@"; do [[ "${a}" != https://* ]] || url="${a}"; done
    printf '%s\n' "${url}" >> "${URLS}"
    case "${STUB}" in
      ok) printf '%s\n\n200' '{"ok":true}' ;;
      refused) printf '%s\n\n404' '{"ok":false}' ;;
      fail) return 7 ;;
      moved) printf '\n%s\n302' 'https://other.example/x' ;;
    esac
  }
  export -f curl
  local rc state
  _state() { state="${rc}|${KUBEHZ_SPACE_API_STATUS}|${KUBEHZ_SPACE_API_BODY}|${KUBEHZ_SPACE_API_CURL_RC}|${KUBEHZ_SPACE_API_REDIRECT_HOST}"; }
  export STUB=ok
  rc=0; kubehz::space_api_call GET /api/spaces/sp-1 || rc=$?; _state
  assert_equal "${state}" '0|200|{"ok":true}||'
  export STUB=refused
  rc=0; kubehz::space_api_call GET /api/spaces/sp-1 || rc=$?; _state
  assert_equal "${state}" '2|404|{"ok":false}||'
  export STUB=fail
  rc=0; kubehz::space_api_call GET /api/spaces/sp-1 || rc=$?; _state
  assert_equal "${state}" '1|||7|'
  export STUB=moved
  rc=0; kubehz::space_api_call GET /api/spaces/sp-1 2> "${BATS_TEST_TMPDIR}/err" || rc=$?; _state
  assert_equal "${state}" '1|302|||other.example'
  run cat "${BATS_TEST_TMPDIR}/err"
  assert_output "[error] kubehz: the api replied to GET /api/spaces/sp-1 with HTTP 302, a redirect to other.example.
  lo follows no redirect on a call to the api. Set spec.kubehz.apiUrl to the address that replies without a redirect."
  run cat "${URLS}"
  assert_output "$(printf 'https://api.example.test/api/spaces/sp-1\n%.0s' 1 2 3 4)"
}

# The wrapper holds the trace guard, as kubehz::api_call does: under a
# caller's set -x the trace holds the line of the caller, and no forward to
# kubehz::api_call with the base and the body.
@test "space_api_call: under a caller's set -x the trace holds the call of the caller only" {
  bats_require_minimum_version 1.5.0
  export LOK8S_KUBEHZ_API_URL="https://api.example.test" KUBEHZ_TOKEN="t"
  curl() { printf '%s\n\n200' '{"ok":true}'; }
  export -f curl
  _traced() {
    local rc=0
    set -x
    kubehz::space_api_call POST /api/spaces '{"name":"mark-7q"}' || rc=$?
    set +x
    return "${rc}"
  }
  run --separate-stderr _traced
  assert_success
  [ "$(grep -c -F 'mark-7q' <<<"${stderr}")" -eq 1 ] || { echo "${stderr}"; return 1; }
  [ "$(grep -c -F -e 'kubehz::api_call' -e 'https://api.example.test' <<<"${stderr}")" -eq 0 ] || { echo "${stderr}"; return 1; }
}

# The options of kubehz::api_call. --no-cred sends no bearer, --hcloud
# takes HCLOUD_TOKEN and names the Hetzner Cloud
# api in the refusal, --data-var puts the body of a variable into the curl
# config (never on argv), and --headers gives curl -D. A name that is no
# variable name, an option that is not one and two bodies are refused
# before curl runs.
@test "api_call: --no-cred, --hcloud, --data-var and --headers" {
  bats_require_minimum_version 1.5.0
  export KUBEHZ_TOKEN="khz-t" HCLOUD_TOKEN="hc-t" CFG="${BATS_TEST_TMPDIR}/cfg" ARGV="${BATS_TEST_TMPDIR}/argv"
  curl() {
    cat > "${CFG}"
    printf '%s\n' "$@" > "${ARGV}"
    case "${STUB}" in
      moved) printf '\n%s\n302' 'https://other.example/x' ;;
      *) printf '%s\n\n200' '{"ok":true}' ;;
    esac
  }
  export -f curl
  export STUB=ok
  kubehz::api_call --no-cred GET https://api.example.test /api/x
  run cat "${CFG}"
  assert_output ""
  kubehz::api_call GET https://api.example.test /api/x
  run cat "${CFG}"
  assert_output 'header = "Authorization: Bearer khz-t"'
  local secret='{"bindSecret":"b\"s"}'
  kubehz::api_call --data-var secret --headers "${BATS_TEST_TMPDIR}/h" POST https://api.example.test /api/x
  run cat "${CFG}"
  assert_output 'header = "Authorization: Bearer khz-t"
data-binary = "{\"bindSecret\":\"b\\\"s\"}"'
  run grep -c -F -e 'bindSecret' "${ARGV}"
  assert_output 0
  run grep -c -x -e '-D' -e "${BATS_TEST_TMPDIR}/h" -e 'Content-Type: application/json' "${ARGV}"
  assert_output 3
  # A variable of the caller with the name of a local of the core: the core
  # reads it before its own locals.
  local name body raw location
  for name in body raw location; do
    printf -v "${name}" '{"of":"%s"}' "${name}"
    kubehz::api_call --data-var "${name}" POST https://api.example.test /api/x
    run grep -c -F -x "data-binary = \"{\\\"of\\\":\\\"${name}\\\"}\"" "${CFG}"
    assert_output 1
  done
  export STUB=moved
  run --separate-stderr kubehz::api_call --hcloud GET https://api.hetzner.example /v1/ssh_keys
  assert_failure 1
  run cat "${CFG}"
  assert_output 'header = "Authorization: Bearer hc-t"'
  run --separate-stderr kubehz::api_call --hcloud GET https://api.hetzner.example /v1/ssh_keys
  assert_equal "${stderr}" "[error] kubehz: the Hetzner Cloud api replied to GET /v1/ssh_keys with HTTP 302, a redirect to other.example.
  lo follows no redirect on a call to the Hetzner Cloud api. Set HCLOUD_API_BASE to the address that replies without a redirect."
  : > "${ARGV}"
  local args
  for args in "--data-var bad-name" "--data-var 1x" "--nope"; do
    # shellcheck disable=SC2086  # each case is a list of words
    run --separate-stderr kubehz::api_call ${args} GET https://api.example.test /api/x
    assert_failure 1
    [[ "${stderr}" == "[error] kubehz::api_call: "* ]] || { echo "${args}: ${stderr}"; return 1; }
  done
  run --separate-stderr kubehz::api_call --headers
  assert_failure 1
  assert_equal "${stderr}" "[error] kubehz::api_call: --headers needs a value"
  run --separate-stderr kubehz::api_call --data-var secret POST https://api.example.test /api/x '{"a":1}'
  assert_failure 1
  assert_equal "${stderr}" "[error] kubehz::api_call: json_body and --data-var are two bodies: give one"
  [ ! -s "${ARGV}" ]
}

# The body of --data-var goes into no trace: under a caller's set -x the
# trace holds the line of the caller (with the name of the variable) and
# no value of it.
@test "api_call: under a caller's set -x no value of --data-var reaches the trace" {
  bats_require_minimum_version 1.5.0
  export KUBEHZ_TOKEN="t"
  curl() { cat > /dev/null; printf '%s\n\n200' '{"ok":true}'; }
  export -f curl
  _traced() {
    local rc=0 secret='{"bindSecret":"mark-3v"}'
    set -x
    kubehz::api_call --data-var secret POST https://api.example.test /api/clusters/register || rc=$?
    set +x
    return "${rc}"
  }
  run --separate-stderr _traced
  assert_success
  [ "$(grep -c -F 'mark-3v' <<<"${stderr}")" -eq 0 ] || { echo "${stderr}"; return 1; }
  [ "$(grep -c -F -e '--data-var secret' <<<"${stderr}")" -eq 1 ] || { echo "${stderr}"; return 1; }
}

@test "space_wait_active: fails fast on 401 instead of looping to timeout" {
  curl() { printf '{"error":"unauthorized"}\n401'; }
  export -f curl
  local start end
  start=$SECONDS
  run kubehz::space_wait_active "sp-x" 60
  end=$SECONDS
  [ "$status" -ne 0 ]
  [[ "$output" == *"refused the token"* ]]
  # fail-FAST: well under the 60s window (one poll, no 5s-loop grind)
  (( end - start < 15 ))
}

@test "space_wait_active: fails fast on 404 — the space vanished" {
  curl() { printf '{"error":"gone"}\n404'; }
  export -f curl
  run kubehz::space_wait_active "sp-x" 60
  [ "$status" -ne 0 ]
  [[ "$output" == *"vanished"* ]]
}

@test "space_config: a yq parse failure refuses, never defaults the slug" {
  # A broken yaml must not fall back to the domain label — destroy_shared
  # would target the WRONG space.
  local broken="${BATS_TEST_TMPDIR}/broken.yaml"
  printf '{{ not yaml' > "${broken}"
  run kubehz::space_config "acme.example" "${broken}"
  [ "$status" -ne 0 ]
}

@test "read_config guard: the driver refuses a broken cluster.lok8s.yaml with the READ error, not a hosting misdiagnosis" {
  local dom="brokenspec.example"
  mkdir -p "${PATH_CLUSTERS}/${dom}"
  printf '{{ not yaml' > "${PATH_CLUSTERS}/${dom}/cluster.lok8s.yaml"
  # source WITHOUT error suppression — a failed source made this test pass
  # on exit 127 ('command not found'), exercising nothing.
  source "${_PROJECT_ROOT}/.lok8s/drivers/kubehz/main"
  run driver::ensure_shared_config "${dom}"
  [ "$status" -ne 0 ]
  # The guard's whole point: the error must NOT be the empty-var misdiagnosis.
  # (The first version of this assert embedded a newline
  # that never matches anything — vacuously true, mutation survived.)
  [[ "$output" != *"invalid spec.kubehz.hosting:"* ]]
  rm -rf "${PATH_CLUSTERS}/${dom}"
}

@test "provision_shared: writes the space kubeconfig the api serves and names the context (D30)" {
  yq_space_spec
  curl() {
    local method="GET" url=""
    while (( $# )); do
      case "$1" in
        -X) method="$2"; shift 2 ;;
        https://*) url="$1"; shift ;;
        -d) shift 2 ;;
        *) shift ;;
      esac
    done
    case "${method} ${url##*api.example.test}" in
      "GET /api/spaces")
        printf '{"ok":true,"data":[]}\n200' ;;
      "POST /api/spaces")
        printf '{"ok":true,"data":{"id":"sp-123","slug":"acme","status":"Pending"}}\n201' ;;
      "GET /api/spaces/sp-123")
        printf '{"ok":true,"data":{"id":"sp-123","status":"Active"}}\n200' ;;
      "GET /api/spaces/sp-123/kubeconfig")
        # A body of more than one line: the empty line before the status is
        # the Location of the -w output (%header{location}), as curl prints it.
        printf 'apiVersion: v1\nkind: Config\ncurrent-context: kubehz-acme\n\n200' ;;
      "POST /api/spaces/sp-123/join-token")
        printf '{"ok":true,"data":{"token":"a1b2c3.d4e5f6g7h8i9j0k1","nodeName":"w","expiresAt":"2026-08-07T20:00:00Z"}}\n201' ;;
      *)
        printf '{"ok":false}\n500' ;;
    esac
  }
  export -f curl

  run kubehz::provision_shared "acme.example.org" "/dev/null"
  assert_success
  assert_output --partial "kubectl --context kubehz-acme -n acme get pods"
  assert_output --partial "Kubeconfig: ${PATH_BASE}/.kubeconfig/acme.example.org.yaml"
  run cat "${PATH_BASE}/.kubeconfig/acme.example.org.yaml"
  assert_output --partial "current-context: kubehz-acme"
  run stat -c '%a' "${PATH_BASE}/.kubeconfig/acme.example.org.yaml"
  assert_output "600"
}

@test "provision_shared: keeps the older access lines when the api has no kubeconfig for the space" {
  yq_space_spec
  curl() {
    local method="GET" url=""
    while (( $# )); do
      case "$1" in
        -X) method="$2"; shift 2 ;;
        https://*) url="$1"; shift ;;
        -d) shift 2 ;;
        *) shift ;;
      esac
    done
    case "${method} ${url##*api.example.test}" in
      "GET /api/spaces")
        printf '{"ok":true,"data":[]}\n200' ;;
      "POST /api/spaces")
        printf '{"ok":true,"data":{"id":"sp-123","slug":"acme","status":"Pending"}}\n201' ;;
      "GET /api/spaces/sp-123")
        printf '{"ok":true,"data":{"id":"sp-123","status":"Active"}}\n200' ;;
      "GET /api/spaces/sp-123/kubeconfig")
        printf '{"ok":false,"error":{"code":"SPACE_KUBECONFIG_NOT_READY"}}\n503' ;;
      "POST /api/spaces/sp-123/join-token")
        printf '{"ok":true,"data":{"token":"a1b2c3.d4e5f6g7h8i9j0k1","nodeName":"w","expiresAt":"2026-08-07T20:00:00Z"}}\n201' ;;
      *)
        printf '{"ok":false}\n500' ;;
    esac
  }
  export -f curl

  run kubehz::provision_shared "acme.example.org" "/dev/null"
  assert_success
  assert_output --partial "Access: sign in with your kubehz account (OIDC)"
  [ ! -e "${PATH_BASE}/.kubeconfig/acme.example.org.yaml" ]
}

@test "destroy_shared: removes the kubeconfig provision wrote (D30)" {
  yq_space_spec
  mkdir -p "${PATH_BASE}/.kubeconfig"
  printf 'apiVersion: v1\n' > "${PATH_BASE}/.kubeconfig/acme.example.org.yaml"
  curl() {
    local method="GET" url=""
    while (( $# )); do
      case "$1" in
        -X) method="$2"; shift 2 ;;
        https://*) url="$1"; shift ;;
        -d) shift 2 ;;
        *) shift ;;
      esac
    done
    case "${method} ${url##*api.example.test}" in
      "GET /api/spaces")
        printf '{"ok":true,"data":[{"id":"sp-123","slug":"acme","status":"Active"}]}\n200' ;;
      "DELETE /api/spaces/sp-123")
        printf '{"ok":true}\n200' ;;
      *)
        printf '{"ok":false}\n500' ;;
    esac
  }
  export -f curl

  run kubehz::destroy_shared "acme.example.org" "/dev/null"
  assert_success
  assert_output --partial "Space 'acme' removed (id: sp-123)"
  [ ! -e "${PATH_BASE}/.kubeconfig/acme.example.org.yaml" ]
}

# The production api call and mint run the real curl against a local server
# (tests/lib/http_stub.bash), with a config file of the user in each place
# curl looks for one: CURL_HOME, XDG_CONFIG_HOME, HOME. With -q first curl
# reads none of them: no trace of the bearer or of the answer is written,
# the answer is not sent to another file, and each request still carries
# the bearer. The control in each place: curl without -q reads the file
# there, so the test can fail. curl older than 7.73 does not look in
# XDG_CONFIG_HOME: that control is left out, with a note.
@test "space_api_call and space_mint_join: curl reads no config file of the user" {
  command -v python3 >/dev/null || skip "no python3"
  [[ -n "$(type -P curl)" ]] || skip "no curl"
  source "${_PROJECT_ROOT}/tests/lib/http_stub.bash"
  local hex var o e path rc controls=0
  hex=$(od -An -N11 -tx1 /dev/urandom | tr -d ' \n')
  export STUB_TICKET="${hex:0:6}.${hex:6:16}"
  STUB_BEARER="khzt-rc-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
  export STUB_BEARER KUBEHZ_TOKEN="${STUB_BEARER}"
  http_stub_start
  export LOK8S_KUBEHZ_API_URL="http://127.0.0.1:${STUB_PORT}"
  for var in CURL_HOME XDG_CONFIG_HOME HOME; do
    echo "# config file in ${var}"
    curlrc_dir "${var}"
    o="${RC_DIR}.stdout" e="${RC_DIR}.stderr" rc=0
    # The checks of the config file come first: a call that fails because
    # the file took its answer must still show the file as the cause.
    (
      curlrc_env "${var}"
      kubehz::space_api_call GET /api/spaces/sp-q &&
        printf '%s|%s' "${KUBEHZ_SPACE_API_STATUS}" "${KUBEHZ_SPACE_API_BODY}" > "${RC_DIR}.api" &&
        kubehz::space_mint_join sp-q worker-1
    ) > "${o}" 2> "${e}" || rc=$?
    [ ! -e "${RC_TRACE}" ]
    [ ! -e "${RC_OUT}" ]
    run grep -qF -e "${STUB_BEARER}" -e "${STUB_TICKET}" "${o}" "${e}"
    [ "${status}" -eq 1 ]
    [ "${rc}" -eq 0 ]
    [ "$(cat "${RC_DIR}.api")" = '200|{"ok":true,"data":{"id":"sp-q"}}' ]
    path=$(sed -n 's/^    (written to \(.*\), mode 0600)$/\1/p' "${o}")
    [ -n "${path}" ]
    [ "$(cat "${path}")" = "${STUB_TICKET}" ]
    if [[ "${var}" == XDG_CONFIG_HOME ]] && ! curl_reads_xdg; then
      echo "# no control for XDG_CONFIG_HOME: this curl is older than 7.73 and does not look there" >&3
    else
      curlrc_control "${var}" "${LOK8S_KUBEHZ_API_URL}/control"
      controls=$((controls + 1))
    fi
  done
  [ "$(grep -c '^GET /api/spaces/sp-q bearer$' "${STUB_LOG}")" -eq 3 ]
  [ "$(grep -c '^POST /api/spaces/sp-q/join-token bearer$' "${STUB_LOG}")" -eq 3 ]
  [ "$(grep -c '^GET /control none$' "${STUB_LOG}")" -eq "${controls}" ]
  [ "$(wc -l < "${STUB_LOG}")" -eq $((6 + controls)) ]
  http_stub_stop
}

# The production api call and mint over https, with SSLKEYLOGFILE set in
# the environment: curl must not append the TLS session keys to that file
# (the keys decrypt a captured exchange: the bearer and the ticket). The
# control first: this curl writes a key log for a request to the same
# server when the variable reaches it. A curl that writes none makes the
# test skip, because it could not fail. A control request that does not get
# to the stub fails the test. A readonly SSLKEYLOGFILE cannot be unset: one
# line names it, and the call stops before curl sends a request.
@test "space_api_call and space_mint_join: curl writes no TLS key log" {
  command -v python3 >/dev/null || skip "no python3"
  [[ -n "$(command -v openssl)" ]] || skip "no openssl: the https stub needs a self-signed certificate"
  [[ -n "$(type -P curl)" ]] || skip "no curl"
  source "${_PROJECT_ROOT}/tests/lib/http_stub.bash"
  local hex path rc=0 o="${BATS_TEST_TMPDIR}/kl.stdout" e="${BATS_TEST_TMPDIR}/kl.stderr"
  hex=$(od -An -N11 -tx1 /dev/urandom | tr -d ' \n')
  export STUB_TICKET="${hex:0:6}.${hex:6:16}"
  STUB_BEARER="khzt-kl-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
  export STUB_BEARER KUBEHZ_TOKEN="${STUB_BEARER}"
  stub_cert
  http_stub_start "${STUB_CERT}" "${STUB_KEY}"
  export CURL_CA_BUNDLE="${STUB_CERT}" LOK8S_KUBEHZ_API_URL="https://127.0.0.1:${STUB_PORT}"
  local kc=0
  keylog_control || kc=$?
  # 2: the control request did not get to the stub. That is a fault, not a skip.
  [ "${kc}" -ne 2 ]
  [ "${kc}" -eq 0 ] || skip "this curl writes no TLS key log (its TLS backend ignores SSLKEYLOGFILE), so the test cannot fail"
  export SSLKEYLOGFILE="${BATS_TEST_TMPDIR}/tls.keys"
  (
    kubehz::space_api_call GET /api/spaces/sp-q &&
      printf '%s|%s' "${KUBEHZ_SPACE_API_STATUS}" "${KUBEHZ_SPACE_API_BODY}" > "${BATS_TEST_TMPDIR}/kl.api" &&
      kubehz::space_mint_join sp-q worker-1
  ) > "${o}" 2> "${e}" || rc=$?
  [ ! -e "${SSLKEYLOGFILE}" ]
  [ "${rc}" -eq 0 ]
  [ "$(cat "${BATS_TEST_TMPDIR}/kl.api")" = '200|{"ok":true,"data":{"id":"sp-q"}}' ]
  path=$(sed -n 's/^    (written to \(.*\), mode 0600)$/\1/p' "${o}")
  [ -n "${path}" ]
  [ "$(cat "${path}")" = "${STUB_TICKET}" ]
  rc=0
  ( readonly SSLKEYLOGFILE && kubehz::space_api_call GET /api/spaces/sp-r ) > "${o}" 2> "${e}" || rc=$?
  [ "${rc}" -ne 0 ]
  grep -qF 'SSLKEYLOGFILE is readonly, so lo cannot clear it for curl: the request does not run' "${e}"
  [ ! -e "${SSLKEYLOGFILE}" ]
  [ "$(grep -c '^GET /api/spaces/sp-q bearer$' "${STUB_LOG}")" -eq 1 ]
  [ "$(grep -c '^POST /api/spaces/sp-q/join-token bearer$' "${STUB_LOG}")" -eq 1 ]
  [ "$(grep -c '^GET /control none$' "${STUB_LOG}")" -eq 1 ]
  [ "$(wc -l < "${STUB_LOG}")" -eq 3 ]
  http_stub_stop
}

# http::tls_log_vars_unset at the api call, with a curl stand-in that
# records which names of the TLS list (_HTTP_TLS_LOG_VARS of utils/http.sh)
# it gets (tls_spy_record: names, never a value): curl gets none of them,
# the call works, and the caller keeps each one. The record must hold the
# control, else an empty record would pass. Then each name is readonly in
# turn: one line names it, the stand-in does not run, and the call fails
# with 1 in KUBEHZ_SPACE_API_CURL_RC (the status of the helper). This test
# needs no GnuTLS or NSS curl, so it never skips.
@test "space_api_call: curl gets no TLS log or trace variable, and a readonly one stops the call" {
  source "${_PROJECT_ROOT}/tests/lib/http_stub.bash"
  local name r rc o="${BATS_TEST_TMPDIR}/tl.stdout" e="${BATS_TEST_TMPDIR}/tl.stderr"
  local -a names=("${_HTTP_TLS_LOG_VARS[@]}")
  (( ${#names[@]} >= 6 ))
  export CURL_ENV_LOG="${BATS_TEST_TMPDIR}/curl.env" TLS_SPY_NAMES="${names[*]}"
  curl() {
    tls_spy_record "${CURL_ENV_LOG}"
    command cat > /dev/null
    printf '{"ok":true,"data":{"id":"sp-t"}}\n200'
  }
  export -f curl tls_spy_record
  for name in "${names[@]}"; do
    export "${name}=${BATS_TEST_TMPDIR}/tls.${name}"
  done
  export TLS_ENV_CONTROL=on
  kubehz::space_api_call GET /api/spaces/sp-t > "${o}" 2> "${e}"
  [ "${KUBEHZ_SPACE_API_STATUS}" = 200 ]
  [ "${KUBEHZ_SPACE_API_BODY}" = '{"ok":true,"data":{"id":"sp-t"}}' ]
  [ ! -s "${e}" ]
  # The record: the marker and the control, no name of the list.
  [ "$(cat "${CURL_ENV_LOG}")" = $'record\ncontrol' ]
  for name in "${names[@]}"; do
    # The caller keeps each one, with its value, as an export.
    [[ "$(declare -p "${name}")" == "declare -x ${name}="* ]]
    [ "${!name}" = "${BATS_TEST_TMPDIR}/tls.${name}" ]
  done
  for name in "${names[@]}"; do
    rm -f -- "${CURL_ENV_LOG}" "${BATS_TEST_TMPDIR}/tl.rc"
    rc=0
    (
      readonly "${name}" || exit 9
      r=0
      kubehz::space_api_call GET /api/spaces/sp-ro || r=$?
      printf '%s|%s' "${r}" "${KUBEHZ_SPACE_API_CURL_RC-unset}" > "${BATS_TEST_TMPDIR}/tl.rc"
    ) > "${o}" 2> "${e}" || rc=$?
    [ "${rc}" -eq 0 ]
    [ "$(cat "${BATS_TEST_TMPDIR}/tl.rc")" = '1|1' ]
    grep -qF "${name} is readonly, so lo cannot clear it for curl: the request does not run" "${e}"
    [ "$(grep -c 'is readonly' "${e}")" -eq 1 ]
    [ ! -e "${CURL_ENV_LOG}" ]
  done
}

# A 3xx that curl got stays a redirect when curl fails after it (rc 18, a
# body that broke off): curl still wrote its -w lines, which end with the
# nonce of the call. Then the refusal alone (curl's own line goes, as in
# the Go twin), rc 1, the status, no curl code and no body. Anything else
# after a failure of curl stays one of the transport, with curl's own line:
# a 200, the 000 of a connect, the bytes of a body that end as the -w lines
# do but with no nonce or with another one, and no lines at all.
@test "api_call: a 3xx stays a redirect when curl fails after it, and nothing else does" {
  bats_require_minimum_version 1.5.0
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"
  source "${_PROJECT_ROOT}/tests/lib/curl_capture.sh"
  export KUBEHZ_TOKEN="test-token" STUB_REPLY STUB_RC STUB_TAIL
  local curl_line="curl: (18) end of response with 92 bytes missing"
  # STUB_TAIL: "nonce" (the nonce of the call), "forged" (another one), or
  # empty (none).
  curl() {
    printf '%s' "${STUB_REPLY}"
    case "${STUB_TAIL}" in
      nonce) printf '\n%s' "$(curl_w_nonce "$@")" ;;
      forged) printf '\n%s' "lo-0123456789abcdef0123456789abcdef" ;;
    esac
    (( STUB_RC == 0 )) || echo "curl: (18) end of response with 92 bytes missing" >&2
    return "${STUB_RC}"
  }
  export -f curl curl_w_nonce
  local err="${BATS_TEST_TMPDIR}/err" rc
  STUB_REPLY=$'{"ok":fa\nhttps://other.example/moved\n307' STUB_TAIL=nonce STUB_RC=18 rc=0
  kubehz::api_call GET https://api.example.test /api/x 2> "${err}" || rc=$?
  [ "${rc}" -eq 1 ]
  assert_equal "${KUBEHZ_SPACE_API_STATUS}|${KUBEHZ_SPACE_API_CURL_RC}|${KUBEHZ_SPACE_API_BODY}" "307||"
  assert_equal "$(cat "${err}")" "[error] kubehz: the api replied to GET /api/x with HTTP 307, a redirect to other.example.
  lo follows no redirect on a call to the api. Set spec.kubehz.apiUrl to the address that replies without a redirect."
  local reply tail
  for reply in $'{"ok":tr\n\n200|nonce' $'\n\n000|nonce' $'{"ok":fa\n\n307|' $'{"ok":fa\n\n307|forged' $'307|' '|'; do
    tail="${reply##*|}"
    STUB_REPLY="${reply%|*}" STUB_TAIL="${tail}" STUB_RC=18 rc=0
    kubehz::api_call GET https://api.example.test /api/x 2> "${err}" || rc=$?
    [ "${rc}" -eq 1 ]
    assert_equal "${KUBEHZ_SPACE_API_STATUS}|${KUBEHZ_SPACE_API_CURL_RC}|${KUBEHZ_SPACE_API_BODY}" "|18|"
    assert_equal "$(cat "${err}")" "${curl_line}"
  done
  # A 3xx with no failure: no body either. A stub with no nonce ends with
  # the status, and so does the real curl after its nonce.
  for tail in nonce ''; do
    STUB_REPLY=$'{"ok":false}\nhttps://other.example/moved\n302' STUB_TAIL="${tail}" STUB_RC=0 rc=0
    kubehz::api_call GET https://api.example.test /api/x 2> "${err}" || rc=$?
    [ "${rc}" -eq 1 ]
    assert_equal "${KUBEHZ_SPACE_API_STATUS}|${KUBEHZ_SPACE_API_CURL_RC}|${KUBEHZ_SPACE_API_BODY}" "302||"
    STUB_REPLY=$'{"ok":true}\n\n200' STUB_TAIL="${tail}" STUB_RC=0 rc=0
    kubehz::api_call GET https://api.example.test /api/x 2> "${err}" || rc=$?
    [ "${rc}" -eq 0 ]
    assert_equal "${KUBEHZ_SPACE_API_STATUS}|${KUBEHZ_SPACE_API_CURL_RC}|${KUBEHZ_SPACE_API_BODY}" '200||{"ok":true}'
    [ ! -s "${err}" ]
  done
}

# No child of kubehz::api_call gets a credential in its environment, also
# when the caller exported it; the bearer still reaches curl in its
# config, and the caller keeps its export.
@test "api_call: no child gets an exported credential in its environment, and the caller keeps its export" {
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"
  source "${_PROJECT_ROOT}/tests/lib/curl_capture.sh"
  export KUBEHZ_TOKEN="khzt_env_canary_1a" HCLOUD_TOKEN="hc_env_canary_2b" \
    KUBEHZ_AGENT_CLIENT_SECRET="agent_env_canary_3c" KUBEHZ_TOKEN_ACCESS="access_env_canary_4d"
  export ENV_DUMP="${BATS_TEST_TMPDIR}/env" CONFIGS="${BATS_TEST_TMPDIR}/configs"
  : > "${ENV_DUMP}"
  : > "${CONFIGS}"
  curl() {
    curl_capture "$@"
    printf '%s\n' "${CURL_HEADERS}" >> "${CONFIGS}"
    env >> "${ENV_DUMP}"
    printf '{}\n\n200'
  }
  export -f curl curl_capture curl_unquote argv_log
  kubehz::api_call GET https://api.example.test /api/x
  kubehz::api_call --hcloud GET https://hc.example.test /v1/ssh_keys
  [ -s "${ENV_DUMP}" ]
  run grep -c -e 'env_canary' "${ENV_DUMP}"
  assert_output 0
  run cat "${CONFIGS}"
  assert_output --partial "Authorization: Bearer khzt_env_canary_1a"
  assert_output --partial "Authorization: Bearer hc_env_canary_2b"
  run declare -p KUBEHZ_TOKEN HCLOUD_TOKEN
  assert_line 'declare -x KUBEHZ_TOKEN="khzt_env_canary_1a"'
  assert_line 'declare -x HCLOUD_TOKEN="hc_env_canary_2b"'
}

# No binding of a credential reaches a child: an exported global that a
# caller shadows with a local, or with an assignment for one call, stays
# out of the environment of curl too, and the bearer that the call uses is
# the visible one. A readonly binding stops the call before curl runs.
@test "api_call: a shadowed or one-call credential reaches no child either; a readonly one stops the call" {
  bats_require_minimum_version 1.5.0
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"
  source "${_PROJECT_ROOT}/tests/lib/curl_capture.sh"
  # The values first in plain names: a secret scanner flags a literal next
  # to a token name.
  local c_global="khzt_global_canary_5e" c_hglobal="hc_global_canary_6f" c_local="khzt_local_canary_7a"
  local c_hlocal="hc_local_canary_8b" c_temp="khzt_temp_canary_9c" c_ro="khzt_ro_canary_0d"
  export KUBEHZ_TOKEN="${c_global}" HCLOUD_TOKEN="${c_hglobal}"
  export ENV_DUMP="${BATS_TEST_TMPDIR}/env" CONFIGS="${BATS_TEST_TMPDIR}/configs"
  : > "${ENV_DUMP}"
  : > "${CONFIGS}"
  curl() {
    curl_capture "$@"
    printf '%s\n' "${CURL_HEADERS}" >> "${CONFIGS}"
    env >> "${ENV_DUMP}"
    printf '{}\n\n200'
  }
  export -f curl curl_capture curl_unquote argv_log
  _shadow_local() { local KUBEHZ_TOKEN="${c_local}"; kubehz::api_call GET https://api.example.test /api/x; }
  _shadow_local_export() { local -x HCLOUD_TOKEN="${c_hlocal}"; kubehz::api_call --hcloud GET https://hc.example.test /v1/ssh_keys; }
  _shadow_local
  _shadow_local_export
  KUBEHZ_TOKEN="${c_temp}" kubehz::api_call GET https://api.example.test /api/x
  [ -s "${ENV_DUMP}" ]
  run grep -c -e 'canary' "${ENV_DUMP}"
  assert_output 0
  run cat "${CONFIGS}"
  assert_line "Authorization: Bearer ${c_local}"
  assert_line "Authorization: Bearer ${c_hlocal}"
  assert_line "Authorization: Bearer ${c_temp}"
  : > "${CONFIGS}"
  _readonly_call() { local -r KUBEHZ_TOKEN="${c_ro}"; kubehz::api_call GET https://api.example.test /api/x; }
  run --separate-stderr _readonly_call
  [ "${status}" -eq 1 ]
  assert_equal "${stderr}" "[error] kubehz: the variable KUBEHZ_TOKEN is readonly, so lo cannot keep it from curl; no request was sent"
  [ ! -s "${CONFIGS}" ]
}

# The exact stderr of a 307 whose body breaks off (curl rc 18) at a caller:
# the two lines of the refusal, and not curl's own line (the Go twin prints
# nothing of that transfer).
@test "api_call: the stderr of a 307 whose body breaks off is the refusal alone" {
  bats_require_minimum_version 1.5.0
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"
  source "${_PROJECT_ROOT}/tests/lib/curl_capture.sh"
  export KUBEHZ_TOKEN="test-token"
  curl() {
    printf '%s\n%s\n307\n%s' '{"ok":fa' 'https://other.example/moved' "$(curl_w_nonce "$@")"
    echo "curl: (18) end of response with 92 bytes missing" >&2
    return 18
  }
  export -f curl curl_w_nonce
  run --separate-stderr kubehz::api_call GET https://api.example.test /api/x
  [ "${status}" -eq 1 ]
  assert_output ""
  assert_equal "${stderr}" "[error] kubehz: the api replied to GET /api/x with HTTP 307, a redirect to other.example.
  lo follows no redirect on a call to the api. Set spec.kubehz.apiUrl to the address that replies without a redirect."
}

# The credential loop holds under localvar_unset (bash 5.2 and later: an
# unset local in a previous scope would hide the binding below it), and
# with many bindings: up to 64 none reaches curl, and more stop the call
# with a line that names the cause. The caller keeps its option.
@test "api_call: the credential loop holds under localvar_unset and with many bindings" {
  bats_require_minimum_version 1.5.0
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"
  source "${_PROJECT_ROOT}/tests/lib/curl_capture.sh"
  # The values first in plain names: a secret scanner flags a literal next
  # to a token name.
  local c_global="khzt_lvu_canary_1f" c_local="khzt_lvu_local_2e"
  export KUBEHZ_TOKEN="${c_global}"
  export ENV_DUMP="${BATS_TEST_TMPDIR}/env" CONFIGS="${BATS_TEST_TMPDIR}/configs"
  : > "${ENV_DUMP}"
  : > "${CONFIGS}"
  curl() {
    curl_capture "$@"
    printf '%s\n' "${CURL_HEADERS}" >> "${CONFIGS}"
    env >> "${ENV_DUMP}"
    printf '{}\n\n200'
  }
  export -f curl curl_capture curl_unquote argv_log
  _shadow() { local KUBEHZ_TOKEN="${c_local}"; kubehz::api_call GET https://api.example.test /api/x; }
  if shopt -s localvar_unset 2>/dev/null; then
    _shadow
    shopt -q localvar_unset
    shopt -u localvar_unset
    # This call by itself: one request, with the bearer of the shadow.
    run cat "${CONFIGS}"
    assert_output "Authorization: Bearer ${c_local}"
    [ -s "${ENV_DUMP}" ]
    run grep -c -e 'lvu' "${ENV_DUMP}"
    assert_output 0
    : > "${CONFIGS}"
    : > "${ENV_DUMP}"
  fi
  _nest() {
    local KUBEHZ_TOKEN="${c_local}-${1}"
    if (( ${1} < NEST_DEPTH )); then _nest $(( ${1} + 1 )); else kubehz::api_call GET https://api.example.test /api/x; fi
  }
  NEST_DEPTH=40 _nest 1
  [ -s "${ENV_DUMP}" ]
  run grep -c -e 'lvu' "${ENV_DUMP}"
  assert_output 0
  run cat "${CONFIGS}"
  assert_line "Authorization: Bearer ${c_local}-40"
  : > "${CONFIGS}"
  NEST_DEPTH=70 run --separate-stderr _nest 1
  [ "${status}" -eq 1 ]
  assert_equal "${stderr}" "[error] kubehz: the variable KUBEHZ_TOKEN has more than 64 bindings, so lo cannot keep it from curl; no request was sent"
  [ ! -s "${CONFIGS}" ]
}

# nocasematch does not make a nonce of another case count: a 3xx after a
# failure of curl with the nonce in upper case is a failure of the
# transport. The caller has its option on again after the call.
@test "api_call: under nocasematch a nonce of another case does not count" {
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"
  source "${_PROJECT_ROOT}/tests/lib/curl_capture.sh"
  export KUBEHZ_TOKEN="test-token" STUB_UPPER
  curl() {
    local n
    n=$(curl_w_nonce "$@")
    [[ -z "${STUB_UPPER}" ]] || n="${n^^}"
    printf '%s\n%s\n307\n%s' '{"ok":fa' 'https://other.example/moved' "${n}"
    echo "curl: (18) end of response with 92 bytes missing" >&2
    return 18
  }
  export -f curl curl_w_nonce
  local err="${BATS_TEST_TMPDIR}/err" rc=0
  shopt -s nocasematch
  STUB_UPPER=1 kubehz::api_call GET https://api.example.test /api/x 2> "${err}" || rc=$?
  shopt -q nocasematch
  shopt -u nocasematch
  [ "${rc}" -eq 1 ]
  assert_equal "${KUBEHZ_SPACE_API_STATUS}|${KUBEHZ_SPACE_API_CURL_RC}" "|18"
  assert_equal "$(cat "${err}")" "curl: (18) end of response with 92 bytes missing"
  # The nonce as it came still counts, also under nocasematch.
  rc=0
  shopt -s nocasematch
  STUB_UPPER="" kubehz::api_call GET https://api.example.test /api/x 2> "${err}" || rc=$?
  shopt -u nocasematch
  [ "${rc}" -eq 1 ]
  assert_equal "${KUBEHZ_SPACE_API_STATUS}|${KUBEHZ_SPACE_API_CURL_RC}" "307|"
  assert_equal "$(cat "${err}")" "[error] kubehz: the api replied to GET /api/x with HTTP 307, a redirect to other.example.
  lo follows no redirect on a call to the api. Set spec.kubehz.apiUrl to the address that replies without a redirect."
}

# A NUL in a reply: no warning of bash on stderr (the Go twin prints none).
# A redirect prints the refusal alone, and another reply keeps its body
# without the NUL.
@test "api_call: a NUL in a reply prints no warning of bash" {
  bats_require_minimum_version 1.5.0
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"
  export KUBEHZ_TOKEN="test-token" STUB_STATUS
  curl() { printf '{"a":"x\0y"}\n%s\n%s' 'https://other.example/moved' "${STUB_STATUS}"; }
  export -f curl
  STUB_STATUS=307 run --separate-stderr kubehz::api_call GET https://api.example.test /api/x
  [ "${status}" -eq 1 ]
  assert_equal "${stderr}" "[error] kubehz: the api replied to GET /api/x with HTTP 307, a redirect to other.example.
  lo follows no redirect on a call to the api. Set spec.kubehz.apiUrl to the address that replies without a redirect."
  local err="${BATS_TEST_TMPDIR}/err"
  STUB_STATUS=200 kubehz::api_call GET https://api.example.test /api/x 2> "${err}"
  [ ! -s "${err}" ]
  assert_equal "${KUBEHZ_SPACE_API_BODY}" '{"a":"xy"}'
}

# Under localvar_inherit, an attribute of a variable of the caller reaches
# no local of the core: declare -l of name (the credential loop) and of
# raw and body, declare -u of decl. The token reaches no child, the body
# keeps its case, and the caller keeps its option.
@test "api_call: localvar_inherit gives no local of the core an attribute of the caller" {
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"
  source "${_PROJECT_ROOT}/tests/lib/curl_capture.sh"
  shopt -s localvar_inherit 2>/dev/null || skip "this bash has no localvar_inherit"
  shopt -u localvar_inherit
  local c_lvi="khzt_lvi_canary_3d"
  export KUBEHZ_TOKEN="${c_lvi}" ENV_DUMP="${BATS_TEST_TMPDIR}/env" CONFIGS="${BATS_TEST_TMPDIR}/configs"
  : > "${ENV_DUMP}"
  : > "${CONFIGS}"
  curl() {
    curl_capture "$@"
    printf '%s\n' "${CURL_HEADERS}" >> "${CONFIGS}"
    env >> "${ENV_DUMP}"
    printf '{"A":"Bc"}\n\n200'
  }
  export -f curl curl_capture curl_unquote argv_log
  _attributed() { local -l name raw body; local -u decl; kubehz::api_call GET https://api.example.test /api/x; }
  shopt -s localvar_inherit
  _attributed
  shopt -q localvar_inherit
  shopt -u localvar_inherit
  assert_equal "${KUBEHZ_SPACE_API_STATUS}|${KUBEHZ_SPACE_API_BODY}" '200|{"A":"Bc"}'
  [ -s "${ENV_DUMP}" ]
  run grep -c -e 'lvi' "${ENV_DUMP}"
  assert_output 0
  run cat "${CONFIGS}"
  assert_output "Authorization: Bearer ${c_lvi}"
}

# A readonly name of the caller does not stop the guard of the shell
# options: it keeps no variable, so the rc of the call comes back and the
# caller has its nocasematch on again.
@test "api_call: the option guard holds with a readonly name of the caller" {
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"
  export KUBEHZ_TOKEN="test-token"
  curl() { printf '{"m":"no"}\n\n403'; }
  export -f curl
  readonly _kac_ncm_rc=9
  local rc=0
  shopt -s nocasematch
  kubehz::api_call GET https://api.example.test /api/x 2>/dev/null || rc=$?
  shopt -q nocasematch
  shopt -u nocasematch
  [ "${rc}" -eq 2 ]
  assert_equal "${KUBEHZ_SPACE_API_STATUS}" "403"
}

# set -e under nocasematch: kubehz::api_call turns the option off before
# the core, so the e of set -e does not match the [TE] of the trace guard
# of kubehz::_api_call: the core runs once, not twice, with nocasematch
# off. A --data-var name of lo
# (_kac_*, _ko_*) is refused with no request.
@test "api_call: set -e under nocasematch runs no trace guard, and a name of lo is refused for --data-var" {
  bats_require_minimum_version 1.5.0
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"
  export KUBEHZ_TOKEN="test-token" FRAMES="${BATS_TEST_TMPDIR}/frames"
  : > "${FRAMES}"
  curl() {
    local f n=0
    for f in "${FUNCNAME[@]}"; do [[ "${f}" != kubehz::_api_call ]] || n=$(( n + 1 )); done
    # The frames of the core, and nocasematch as the call runs.
    if shopt -q nocasematch; then n+=" on"; else n+=" off"; fi
    printf '%s\n' "${n}" >> "${FRAMES}"
    printf '{}\n\n200'
  }
  export -f curl
  # Without the -E and -T of bats: only set -e, the case of the guard. A
  # capture for each call.
  (
    set +ET
    set -e
    shopt -s nocasematch
    kubehz::api_call GET https://api.example.test /api/x
  )
  run cat "${FRAMES}"
  assert_output '1 off'
  : > "${FRAMES}"
  (
    set +ET
    set -e
    kubehz::api_call GET https://api.example.test /api/x
  )
  run cat "${FRAMES}"
  assert_output '1 off'
  : > "${FRAMES}"
  local name
  for name in _kac_data _ko_rc KUBEHZ_SPACE_API_CURL_RC BASH_REMATCH; do
    run --separate-stderr kubehz::api_call --data-var "${name}" POST https://api.example.test /api/x
    [ "${status}" -eq 1 ]
    assert_equal "${stderr}" "[error] kubehz::api_call: --data-var takes a name of the caller, not one of lo (_kac_*, _ko_*, KUBEHZ_SPACE_API_*, BASH_REMATCH)"
  done
  [ ! -s "${FRAMES}" ]
}

# kubehz::credential_vars_unset by itself (the core turns the option off
# before it, too): under localvar_inherit, a declare -l name of the caller
# gives the loop no lowercase name, and the exported token goes.
@test "credential_vars_unset: under localvar_inherit its locals take no attribute of the caller" {
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"
  shopt -s localvar_inherit 2>/dev/null || skip "this bash has no localvar_inherit"
  shopt -u localvar_inherit
  local c_helper="khzt_lvi_helper_4c"
  export KUBEHZ_TOKEN="${c_helper}"
  _lowercase_caller() {
    local -l name
    shopt -s localvar_inherit
    ( kubehz::credential_vars_unset && /usr/bin/env | /usr/bin/grep -c "^KUBEHZ_TOKEN=" )
  }
  run _lowercase_caller
  assert_output 0
}

# A function of the caller named shopt, declare or unset does not run in
# the guard of the options or in the credential loop: the options come
# back, the call returns its rc, and the token reaches no child.
@test "api_call: functions of the caller named shopt, declare and unset do not run in the guard or the loop" {
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"
  local c_fn="khzt_fn_canary_5b"
  export KUBEHZ_TOKEN="${c_fn}" ENV_DUMP="${BATS_TEST_TMPDIR}/env" RAN="${BATS_TEST_TMPDIR}/ran"
  : > "${ENV_DUMP}"
  : > "${RAN}"
  curl() { env >> "${ENV_DUMP}"; printf '{"m":"no"}\n\n403'; }
  export -f curl
  shopt() { echo "shopt $*" >> "${RAN}"; builtin shopt "$@"; }
  declare() { echo "declare $*" >> "${RAN}"; builtin declare "$@"; }
  unset() { echo "unset $*" >> "${RAN}"; builtin unset "$@"; }
  builtin shopt -s nocasematch
  local rc=0
  kubehz::api_call GET https://api.example.test /api/x 2>/dev/null || rc=$?
  builtin shopt -q nocasematch
  builtin shopt -u nocasematch
  builtin unset -f shopt declare unset
  [ "${rc}" -eq 2 ]
  [ -s "${ENV_DUMP}" ]
  run grep -c -e 'fn_canary' "${ENV_DUMP}"
  assert_output 0
  # The calls of the guard (the two options) and of the loop (the names of
  # the credentials). Other code of lo calls these names too.
  run grep -E -c -e '^shopt -[pqsu] (nocasematch|localvar_inherit|localvar_unset)' \
    -e '^(declare -p|unset -[nv]) (KUBEHZ_TOKEN|HCLOUD_TOKEN|KUBEHZ_AGENT_CLIENT_SECRET|KUBEHZ_TOKEN_ACCESS)$' "${RAN}"
  assert_output 0
  [ -s "${RAN}" ]
}

# Runs kubehz::api_call under nocasematch (localvar_inherit off) and one
# trap of the caller that prints a command: DEBUG with set -T, or ERR
# with set -E. The core is a stub that returns 2: the row is of the guard
# of the options alone. The call is a plain statement, not in a || list
# or an if (bash fires no ERR there), and so is the subshell. Writes the
# rc and the state of nocasematch after the call to RESULT.
_option_guard_trap() {
  (
    set +eET
    trap - DEBUG RETURN ERR
    if [[ "${1}" == DEBUG ]]; then set -T; else set -E; fi
    # shellcheck disable=SC2064  # the path of the sentinel goes in now
    trap "echo 'touch ${SENTINEL}'" "${1}"
    shopt -u localvar_inherit 2>/dev/null
    shopt -s nocasematch
    kubehz::api_call GET https://api.example.test /api/x > /dev/null 2>&1
    rc=$?
    trap - DEBUG RETURN ERR
    if shopt -q nocasematch; then state=on; else state=off; fi
    printf '%s %s\n' "${rc}" "${state}" > "${RESULT}"
  ) > /dev/null
}

# A DEBUG trap (set -T) of the caller that prints a command: the guard of
# the options runs nothing that the trap prints (no subshell, no eval),
# the rc of the core comes back, and nocasematch is on again.
@test "api_call: a DEBUG trap of the caller runs nothing in the guard of the options" {
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"
  export SENTINEL="${BATS_TEST_TMPDIR}/sentinel" RESULT="${BATS_TEST_TMPDIR}/result"
  kubehz::_api_call() { return 2; }
  _option_guard_trap DEBUG
  run cat "${RESULT}"
  assert_output "2 on"
  [ ! -e "${SENTINEL}" ]
}

# An ERR trap (set -E) of the caller that prints a command, with
# localvar_inherit off: a check of an option that is off returns 1, and
# the guard makes each check in an if, where bash fires no ERR. The guard
# runs nothing that the trap prints, the rc of the core comes back, and
# nocasematch is on again.
@test "api_call: an ERR trap of the caller runs nothing in the guard of the options" {
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"
  export SENTINEL="${BATS_TEST_TMPDIR}/sentinel" RESULT="${BATS_TEST_TMPDIR}/result"
  kubehz::_api_call() { return 2; }
  _option_guard_trap ERR
  run cat "${RESULT}"
  assert_output "2 on"
  [ ! -e "${SENTINEL}" ]
}

# A nameref is no --data-var: it would read the variable that it names
# (here a local of the core). The refusal comes before any request.
@test "api_call: a nameref for --data-var is refused" {
  bats_require_minimum_version 1.5.0
  source "${_PROJECT_ROOT}/.lok8s/libs/kubehz/shared"
  export KUBEHZ_TOKEN="test-token" CALLS="${BATS_TEST_TMPDIR}/calls"
  : > "${CALLS}"
  curl() { echo call >> "${CALLS}"; printf '{}\n\n200'; }
  export -f curl
  _named() { local -n ref=_kac_api; kubehz::api_call --data-var ref POST https://api.example.test /api/x; }
  run --separate-stderr _named
  [ "${status}" -eq 1 ]
  assert_equal "${stderr}" "[error] kubehz::api_call: --data-var takes a variable, not a nameref"
  [ ! -s "${CALLS}" ]
}
