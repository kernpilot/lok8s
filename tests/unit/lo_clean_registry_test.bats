#!/usr/bin/env bats
# lo_clean_registry_test.bats: the registry step of `lo clean`.
#
# main::clean cleans the registries only for a domain of the Lo driver. For
# every other domain it skips them and prints a warning. The tests below run
# the REAL main::clean, extracted from .lok8s/lo, with its side effects
# replaced by recorders. Go twins: TestCleanVolumesAndRegistriesOnLoDomain
# and TestCleanSkipsRegistriesOffLoDomains (internal/cli/cmd_down_test.go).

setup() {
  load "../test_helper"
  setup_tmpdir
  command -v yq &>/dev/null || skip "yq not available"

  # main::clean reads `domain` and `cluster` from main's dynamic scope.
  # shellcheck disable=SC2034
  domain="clean.dev"
  # shellcheck disable=SC2034
  cluster="clean-test"
  mkdir -p "${PATH_CLUSTERS}/${domain}"
  ACTED="${BATS_TEST_TMPDIR}/acted.log"
  : > "${ACTED}"

  # :args sets the flags of main::clean: no --all.
  :args() { all=0; }
  main::down() { echo "down" >> "${ACTED}"; }
  docker() { echo "docker $*" >> "${ACTED}"; }
  registry::clean() { echo "registry-clean" >> "${ACTED}"; }

  eval "$(sed -n '/^main::clean()/,/^}/p' "${_PROJECT_ROOT}/.lok8s/lo")"
}

teardown() { teardown_tmpdir; }

_write_spec() {
  printf 'kind: %s\nmetadata:\n  name: clean\n' "${1}" > "${PATH_CLUSTERS}/${domain}/cluster.lok8s.yaml"
}

# The word ps goes in through %s: the ps sentinel (lo_node_version_test.bats) reads "ps -aq" as a call.
printf -v _leftover '(leftover registries: docker rm -f $(docker %s -aq --filter name=-registry-))' ps

@test "the real main::clean is under test, not a copy of it" {
  declare -f main::clean >/dev/null || {
    echo "could not extract main::clean from .lok8s/lo: the sed in setup() is stale" >&2
    return 1
  }
  local body
  body="$(declare -f main::clean)"
  [[ "${body}" == *registry::clean* && "${body}" == *domain::driver* ]] || {
    echo "the extracted main::clean does not read the driver or clean the registries" >&2
    return 1
  }
}

@test "a domain of the Lo driver cleans the registries" {
  _write_spec Lo
  run main::clean
  assert_success
  assert_output ""
  grep -qx "registry-clean" "${ACTED}"
}

@test "a domain of another driver skips the registries and says so" {
  _write_spec KubeOne
  run main::clean
  assert_success
  assert_output --regexp "^\[warn\] skipping registry cleanup "
  assert_output --partial " domain '${domain}' is not a Lo cluster ${_leftover}"
  refute_output --partial "failed to read the kind"
  run grep -c "registry-clean" "${ACTED}"
  assert_output "0"
}

# No kind (domain::driver rc 1) is not a read that fails: the registries
# stay, and the warning says that the domain is not a Lo cluster. The rows
# are three forms of rc 1: no spec file, a cluster spec with no kind, and a
# cluster spec with a kind that is not a bare driver name.
@test "a domain with no kind skips the registries and says so" {
  local spec="${PATH_CLUSTERS}/${domain}/cluster.lok8s.yaml" body
  for body in none $'metadata:\n  name: clean' $'kind: Lo-x\nmetadata:\n  name: clean'; do
    rm -f "${spec}"
    [[ "${body}" == none ]] || printf '%s\n' "${body}" > "${spec}"
    : > "${ACTED}"
    run domain::driver "${domain}"
    [[ "${status}" == 1 ]] || { echo "${body}: domain::driver rc ${status}, want 1" >&2; return 1; }
    run main::clean
    assert_success
    assert_output --regexp "^\[warn\] skipping registry cleanup "
    assert_output --partial " domain '${domain}' is not a Lo cluster ${_leftover}"
    refute_output --partial "failed to read the kind"
    run grep -c "registry-clean" "${ACTED}"
    assert_output "0"
  done
}

# When the read of the kind fails or ends early (domain::driver rc 3), the
# driver is not known. The registries stay, and the warning names the spec
# file, not "not a Lo cluster". Bash only: the Go twin reads the spec in
# memory.
@test "a read of the kind that fails or ends early skips the registries and names the spec file" {
  _write_spec Lo
  local mode want
  for mode in fail cut; do
    want=kind
    [[ "${mode}" != fail ]] || want="kind parse"
    : > "${ACTED}"
    _kind_read_stub "${mode}"
    run main::clean
    unset -f yq
    assert_success
    assert_output "[warn] skipping registry cleanup: failed to read the kind of ${PATH_CLUSTERS}/${domain}/cluster.lok8s.yaml ${_leftover}"
    assert_equal "$(_kind_stub_calls)" "${want}"
    run grep -c "registry-clean" "${ACTED}"
    assert_output "0"
  done
}
