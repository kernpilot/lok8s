#!/usr/bin/env bats
# ssh_host_key_check_tree_test.bats — no ssh session of lok8s turns the
# host key check off. A session to a node with StrictHostKeyChecking=no
# and UserKnownHostsFile=/dev/null takes any key, so a machine that takes
# over the address of a node gets the session. The sessions of the KubeOne
# driver check each host against its pin (kubeone::_known_hosts).
#
# The scan reads the code that lo runs: the bash tree (.lok8s/) and its
# canonical mirror (internal/assets/lok8s/), and the Go code under cmd/ and
# internal/ (not the tests). A comment line does not count.
#
# Three sessions of the Hetzner provider still connect without a check, and
# are listed below with their count of lines. Each one reaches a host in the
# Hetzner rescue system, which makes new host keys at each boot, so no file
# pin can hold its key, or a cloud VM right after its rebuild, which has a
# new key too. They are named here, so that the list stays exact: a new
# site fails the test, and so does a site that goes away while its entry
# stays.

setup() {
  load "../test_helper"
  setup_tmpdir
}

teardown() { teardown_tmpdir; }

# _unchecked_lines <file>: the lines that turn the host key check off,
# comments left out.
_unchecked_lines() {
  grep -nEi '(StrictHostKeyChecking[[:space:]=]+no([^[:alnum:]-]|$)|UserKnownHostsFile[[:space:]=]+/dev/null)' "${1}" 2>/dev/null |
    grep -vE '^[0-9]+:[[:space:]]*(#|//)' || true
}

@test "no session of lok8s turns the ssh host key check off" {
  # Pending: the rescue-system sessions of the Hetzner provider (see the
  # header). <path below the tree>=<number of lines>.
  local -A allowed=(
    [providers/hetzner/main]=2
    [providers/hetzner/utils/resources.sh]=2
  )
  local -a found=()
  local tree file rel lines n
  for tree in .lok8s internal/assets/lok8s; do
    while IFS= read -r -d '' file; do
      rel="${file#"${_PROJECT_ROOT}/${tree}/"}"
      lines="$(_unchecked_lines "${file}")"
      [[ -n "${lines}" ]] || continue
      n="$(grep -c '' <<<"${lines}")"
      if [[ "${allowed[${rel}]:-}" != "${n}" ]]; then
        found+=("${tree}/${rel}: ${n} line(s), allowed ${allowed[${rel}]:-0}:" "${lines}")
      fi
    done < <(find "${_PROJECT_ROOT}/${tree}" -type f -print0)
    for rel in "${!allowed[@]}"; do
      lines="$(_unchecked_lines "${_PROJECT_ROOT}/${tree}/${rel}")"
      [[ -n "${lines}" ]] || found+=("${tree}/${rel}: listed as allowed, but it has no such line: remove its entry")
    done
  done
  while IFS= read -r -d '' file; do
    lines="$(_unchecked_lines "${file}")"
    [[ -z "${lines}" ]] || found+=("${file#"${_PROJECT_ROOT}/"}:" "${lines}")
  done < <(find "${_PROJECT_ROOT}/cmd" "${_PROJECT_ROOT}/internal" -type f -name '*.go' ! -name '*_test.go' ! -path '*/testdata/*' -print0)
  if (( ${#found[@]} )); then
    printf '%s\n' "${found[@]}" >&2
    return 1
  fi
}

# Anti-vacuity: the scan finds the forms it must find, and skips comments.
@test "the scan finds -o StrictHostKeyChecking=no, the config form and /dev/null, and skips a comment" {
  local f="${BATS_TEST_TMPDIR}/scan.sh"
  printf '%s\n' \
    'ssh -o StrictHostKeyChecking=no host' \
    '  StrictHostKeyChecking no' \
    'ssh -o "UserKnownHostsFile=/dev/null" host' \
    '  # never StrictHostKeyChecking=no here' \
    '	// never UserKnownHostsFile=/dev/null here' \
    'ssh -o StrictHostKeyChecking=yes -o StrictHostKeyChecking=accept-new host' \
    'ssh -o StrictHostKeyChecking=no-such host' > "${f}"
  run _unchecked_lines "${f}"
  assert_output "1:ssh -o StrictHostKeyChecking=no host
2:  StrictHostKeyChecking no
3:ssh -o \"UserKnownHostsFile=/dev/null\" host"
}
