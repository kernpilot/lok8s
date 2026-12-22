#!/usr/bin/env bats
# kubeone_render_failure_test.bats — a failed manifest render must STOP the
# provision, not fall through it.
#
# Why this exists
# ---------------
# Issue #91: a `lo provision` (kubeone driver) worker re-join "exited 0 but never
# executed kubeone apply — the node was simply not joined, with nothing in the
# output indicating a failure."
#
# The mechanism is a bash trap, not a typo. `.lok8s/libs/provision` invokes the
# driver as `driver::provision "${domain}" || provision_rc=$?` (line 341), and
# testing a command's status **disables errexit for its entire call tree**. The
# `lo` driver documents exactly this and defends every risky call with an
# explicit `|| return 1`. The kubeone driver did not: `kubeone::generate_config`
# was called unguarded, and inside it the manifest render was a bare assignment.
# So a render failure left `rendered` empty and execution simply continued.
#
# Issue #91's first suggestion — route through `template::envsubst` — had already
# landed. Its second, "the driver should hard-fail when the config render errors,
# rather than continuing to a 0 exit", is the half this pins, and the issue calls
# it "arguably the worse half". A wrong manifest is loud eventually; a skipped
# apply that exits 0 is not.
#
# These tests run the render under the SAME errexit-suppressed context the real
# dispatch creates. Running them without that context would pass on the broken
# code, because errexit alone would have caught it — which is precisely why the
# bug survived: it is invisible unless you reproduce the caller.

setup() {
  load "../test_helper"
  setup_tmpdir
  export PATH_CLUSTERS="${BATS_TEST_TMPDIR}/clusters"
  export PATH_LOK8S="${_PROJECT_ROOT}/.lok8s"
  import() { :; }
  export -f import
  command -v yq &>/dev/null || skip "yq not available"
}

teardown() { teardown_tmpdir; }

_load_driver() {
  provider::detect() { echo "hetzner"; }
  addons::render() { echo "# stub addon"; }
  export -f provider::detect addons::render
  source "${_PROJECT_ROOT}/.lok8s/utils/template.sh"
  source "${_PROJECT_ROOT}/.lok8s/utils/oidc.sh"
  source "${_PROJECT_ROOT}/.lok8s/drivers/kubeone/config"
}

_cluster_yaml() {
  local f="${BATS_TEST_TMPDIR}/cluster.lok8s.yaml"
  mkdir -p "$(dirname "${f}")"
  cat > "${f}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: rendertest
spec:
  provider:
    name: hetzner
  kubernetes:
    version: "1.31.0"
  network:
    podSubnet: 10.244.0.0/16
    serviceSubnet: 10.96.0.0/12
YAML
  printf '%s' "${f}"
}

@test "generate_config FAILS when the manifest render fails" {
  _load_driver
  local cy; cy="$(_cluster_yaml)"

  # renvsubst rejecting the positional whitelist is what issue #91 reports; any
  # render failure has the same shape, so model it at the seam.
  template::envsubst() { return 1; }

  # THE CALLER'S CONTEXT: `|| rc=$?` is what libs/provision:341 does, and it
  # switches errexit off for everything below. Without this line the test would
  # pass on the broken code and prove nothing.
  local rc=0
  kubeone::generate_config "${cy}" hetzner "${BATS_TEST_TMPDIR}/work" || rc=$?

  [ "${rc}" -ne 0 ] || {
    echo "generate_config returned 0 despite the manifest render failing —" >&2
    echo "the provision continues and kubeone apply runs on (or skips) a manifest" >&2
    echo "nobody rendered. This is issue #91." >&2
    return 1
  }
}

@test "a failed render leaves NO kubeone.yaml behind to be applied" {
  # Returning non-zero is not sufficient on its own: if a half-written manifest
  # is left on disk, a later step (or a rerun with --bootstrap) can still pick it
  # up. The absence of the artifact is the property that can only mean one thing.
  _load_driver
  local cy; cy="$(_cluster_yaml)"
  local work="${BATS_TEST_TMPDIR}/work"

  template::envsubst() { return 1; }
  local rc=0
  kubeone::generate_config "${cy}" hetzner "${work}" || rc=$?
  [ "${rc}" -ne 0 ]

  [ ! -s "${work}/kubeone.yaml" ] || {
    echo "a non-empty ${work}/kubeone.yaml exists after a FAILED render:" >&2
    sed 's/^/    /' "${work}/kubeone.yaml" >&2
    return 1
  }
}

@test "the happy path still renders a usable manifest" {
  # Guards against 'fixing' the above by making generate_config always fail.
  _load_driver
  command -v jq &>/dev/null || skip "jq not available (template::envsubst native path)"
  local cy; cy="$(_cluster_yaml)"
  local work="${BATS_TEST_TMPDIR}/work-ok"

  local rc=0
  kubeone::generate_config "${cy}" hetzner "${work}" || rc=$?
  [ "${rc}" -eq 0 ] || { echo "happy path regressed (rc=${rc})" >&2; return 1; }
  [ -s "${work}/kubeone.yaml" ]
  grep -q 'kind: KubeOneCluster' "${work}/kubeone.yaml"
  # …and the render actually substituted, rather than leaving the placeholders.
  ! grep -q '\${CLUSTER_NAME}' "${work}/kubeone.yaml"
}

# _pools_yaml [<extra worker lines>]: a cluster spec with the worker pool
# pool-a, and the lines under spec.workers that the caller adds.
_pools_yaml() {
  local f; f="$(_cluster_yaml)"
  printf '%s\n' '  workers:' '    pool-a:' '      replicas: 2' '      type: cx22' >> "${f}"
  [[ -z "${1:-}" ]] || printf '%s\n' "${1}" >> "${f}"
  printf '%s' "${f}"
}

@test "the worker pools of the spec reach the manifest" {
  _load_driver
  command -v jq &>/dev/null || skip "jq not available (template::envsubst native path)"
  local cy; cy="$(_pools_yaml)"
  run kubeone::generate_config "${cy}" hetzner "${BATS_TEST_TMPDIR}/work"
  assert_success
  [ "$(yq -r '.dynamicWorkers[0].name' "${BATS_TEST_TMPDIR}/work/kubeone.yaml")" = pool-a ]
  [ "$(yq -r '.dynamicWorkers[0].replicas' "${BATS_TEST_TMPDIR}/work/kubeone.yaml")" = 2 ]
}

@test "a read of the worker pools that fails, ends early or repeats a name stops the render" {
  _load_driver
  command -v jq &>/dev/null || skip "jq not available (template::envsubst native path)"
  local cy case needle mode dir="${BATS_TEST_TMPDIR}/stubyq" saved_path="${PATH}"
  # pool-a and pool-ab: a list cut after its first name, or that gives it
  # twice, still names a pool of the spec each time.
  cy="$(_pools_yaml '    pool-ab:
      replicas: 1
      type: cx22')"
  for case in 'keys | length:fail' 'keys | .[]:fail' 'keys | length:empty' 'keys | length:word' \
    'keys | length:octal' 'keys | length:okfail' 'keys | .[]:empty' 'keys | .[]:first' 'keys | .[]:twice' \
    'keys | .[]:cut' 'keys | .[]:okfail' 'kind:fail' 'kind:okfail'; do
    needle=".spec.workers // {} | ${case%:*}" mode="${case##*:}"
    yq_stub "${dir}" "${needle}" "${mode}"
    rm -rf "${BATS_TEST_TMPDIR}/work"
    PATH="${dir}:${saved_path}"
    run kubeone::generate_config "${cy}" hetzner "${BATS_TEST_TMPDIR}/work"
    PATH="${saved_path}"
    assert_failure
    assert_output --partial "[error] cannot read the worker pools (spec.workers) of ${cy}"
    [ ! -s "${BATS_TEST_TMPDIR}/work/kubeone.yaml" ] || { echo "a manifest after ${case}" >&2; return 1; }
  done
}
@test "an empty worker pool name stops the render, also as the last pool" {
  _load_driver
  command -v jq &>/dev/null || skip "jq not available (template::envsubst native path)"
  local cy
  cy="$(_pools_yaml '    "":
      replicas: 1
      type: cx22')"
  run kubeone::generate_config "${cy}" hetzner "${BATS_TEST_TMPDIR}/work"
  assert_failure
  assert_output --partial "[error] Invalid worker pool name:  (must be alphanumeric with hyphens)"
  [ ! -s "${BATS_TEST_TMPDIR}/work/kubeone.yaml" ]
}

@test "a worker pool name with a line end stops the render, also when each part names a pool" {
  _load_driver
  command -v jq &>/dev/null || skip "jq not available (template::envsubst native path)"
  local cy
  # Each line of "pool-a\npool-b" is a valid name of a pool of the spec, so
  # only the count of the names stops it.
  cy="$(_pools_yaml '    pool-b:
      replicas: 1
      type: cx22
    "pool-a\npool-b":
      replicas: 1
      type: cx22')"
  run kubeone::generate_config "${cy}" hetzner "${BATS_TEST_TMPDIR}/work"
  assert_failure
  assert_output --partial "[error] cannot read the worker pools (spec.workers) of ${cy}"
  [ ! -s "${BATS_TEST_TMPDIR}/work/kubeone.yaml" ]
}

@test "a worker pool name with a NUL stops the render: bash would read it as a valid name" {
  _load_driver
  command -v jq &>/dev/null || skip "jq not available (template::envsubst native path)"
  local cy
  cy="$(_pools_yaml '    "pool-b\0":
      replicas: 1
      type: cx22')"
  run kubeone::generate_config "${cy}" hetzner "${BATS_TEST_TMPDIR}/work"
  assert_failure
  assert_output --partial "[error] cannot read the worker pools (spec.workers) of ${cy}"
  [ ! -s "${BATS_TEST_TMPDIR}/work/kubeone.yaml" ]
}

@test "an aliased spec.workers stops the render: yq's keys does not follow the alias" {
  _load_driver
  command -v jq &>/dev/null || skip "jq not available (template::envsubst native path)"
  local cy
  cy="$(_cluster_yaml)"
  printf '%s\n' 'pools: &pools {blue: {type: cx22}}' > "${cy}.tmp"
  cat "${cy}" >> "${cy}.tmp"
  printf '%s\n' '  workers: *pools' >> "${cy}.tmp"
  mv "${cy}.tmp" "${cy}"
  # The file parses, and spec.workers is the alias: not a parse error.
  [ "$(yq -r '.spec.workers | kind' "${cy}")" = alias ]
  run kubeone::generate_config "${cy}" hetzner "${BATS_TEST_TMPDIR}/work"
  assert_failure
  assert_output --partial "[error] cannot read the worker pools (spec.workers) of ${cy}"
  [ ! -s "${BATS_TEST_TMPDIR}/work/kubeone.yaml" ]
}

@test "a spec.workers that is a list or a text stops the render: a list read as the pools 0 and 1" {
  _load_driver
  command -v jq &>/dev/null || skip "jq not available (template::envsubst native path)"
  local cy value
  for value in '[pool-a, pool-b]' 'pool-a'; do
    cy="$(_cluster_yaml)"
    printf '  workers: %s\n' "${value}" >> "${cy}"
    run kubeone::generate_config "${cy}" hetzner "${BATS_TEST_TMPDIR}/work"
    assert_failure
    assert_output --partial "[error] cannot read the worker pools (spec.workers) of ${cy}"
    [ ! -s "${BATS_TEST_TMPDIR}/work/kubeone.yaml" ]
  done
}
