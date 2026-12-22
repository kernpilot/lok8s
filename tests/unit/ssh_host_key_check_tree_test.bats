#!/usr/bin/env bats
# ssh_host_key_check_tree_test.bats — no ssh session of lok8s turns the
# host key check off. A session to a node with StrictHostKeyChecking=no
# and UserKnownHostsFile=/dev/null takes any key, so a machine that takes
# over the address of a node gets the session. The sessions of the KubeOne
# driver check each host against its pin (kubeone::_known_hosts).
#
# The scan reads the code that lo runs: the bash tree (.lok8s/) and its
# canonical mirror (internal/assets/lok8s/), and the Go code under cmd/,
# internal/, kustomize/ (built into lo) and ai/ (not the tests). It finds
# StrictHostKeyChecking with no, off or accept-new, UserKnownHostsFile with
# /dev/null or none (each also in quotes, in the -o form and in the config
# form), and InsecureIgnoreHostKey of golang.org/x/crypto/ssh. A comment
# line does not count.
#
# Three sessions of the Hetzner provider still connect without a check, and
# are listed below, each line with the function that holds it and its text.
# Each one reaches a host in the Hetzner rescue system, which makes new host
# keys at each boot, so no file pin can hold its key, or a cloud VM right
# after its rebuild, which has a new key too. They are named here, so that
# the list stays exact: a new site fails the test (also one in the same
# function or on the same line as a listed one), and so does a site that
# goes away while its entry stays.

setup() {
  load "../test_helper"
  setup_tmpdir
}

teardown() { teardown_tmpdir; }

# _UNCHECKED_AWK: the lines of a file that turn the host key check off, each
# as "<function>: <line without its indent>". <function> is the bash
# function or the Go func that holds the line ("-" outside one). q is a
# single quote. A space at the end of the line lets the last character
# class match at the end of the line too.
_UNCHECKED_AWK='
BEGIN {
  strict = "stricthostkeychecking[[:space:]=]+[" q "\"]?(no|off|accept-new)[^[:alnum:]-]"
  known = "userknownhostsfile[[:space:]=]+[" q "\"]?(/dev/null|none)[^[:alnum:]_/-]"
  fn = "-"
}
/^[A-Za-z_][A-Za-z0-9_:.-]*[[:space:]]*\(\)/ { fn = $0; sub(/[[:space:]]*\(\).*/, "", fn) }
/^function[[:space:]]+[A-Za-z_]/ { fn = $2; sub(/\(.*/, "", fn) }
/^func[[:space:]]/ { fn = $0; sub(/^func[[:space:]]+(\([^)]*\)[[:space:]]*)?/, "", fn); sub(/[[:space:](\[].*/, "", fn) }
/^[[:space:]]*(#|\/\/)/ { next }
{
  l = tolower($0) " "
  if (l ~ strict || l ~ known || l ~ /insecureignorehostkey/) {
    t = $0; sub(/^[[:space:]]+/, "", t); sub(/[[:space:]]+$/, "", t)
    print fn ": " t
  }
}'

# _unchecked_lines <file>: the sites of <file> (_UNCHECKED_AWK).
_unchecked_lines() {
  [[ -f "${1}" ]] || return 0
  awk -v q="'" "${_UNCHECKED_AWK}" "${1}"
}

@test "no session of lok8s turns the ssh host key check off" {
  # Pending: the rescue-system sessions of the Hetzner provider (see the
  # header). <path below the tree>: <function>: <line>, once per line.
  local allowed
  allowed="$(printf '%s\n' \
    'providers/hetzner/main: provider::rebuild: -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null' \
    'providers/hetzner/main: hetzner::_doctor_checks: -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)' \
    'providers/hetzner/utils/resources.sh: hetzner::server: -o StrictHostKeyChecking=no' \
    'providers/hetzner/utils/resources.sh: hetzner::server: -o UserKnownHostsFile=/dev/null' | LC_ALL=C sort)"
  local -a found=()
  local tree file rel lines sites
  for tree in .lok8s internal/assets/lok8s; do
    sites=""
    while IFS= read -r -d '' file; do
      rel="${file#"${_PROJECT_ROOT}/${tree}/"}"
      lines="$(_unchecked_lines "${file}")"
      [[ -n "${lines}" ]] || continue
      sites+="$(sed "s|^|${rel}: |" <<<"${lines}")"$'\n'
    done < <(find "${_PROJECT_ROOT}/${tree}" -type f -print0)
    sites="$(printf '%s' "${sites}" | LC_ALL=C sort)"
    if [[ "${sites}" != "${allowed}" ]]; then
      found+=("${tree}: the sites differ from the list (< listed, > found):" "$(diff <(printf '%s\n' "${allowed}") <(printf '%s\n' "${sites}"))")
    fi
  done
  while IFS= read -r -d '' file; do
    lines="$(_unchecked_lines "${file}")"
    [[ -z "${lines}" ]] || found+=("${file#"${_PROJECT_ROOT}/"}:" "${lines}")
  done < <(find "${_PROJECT_ROOT}/cmd" "${_PROJECT_ROOT}/internal" "${_PROJECT_ROOT}/kustomize" "${_PROJECT_ROOT}/ai" -type f -name '*.go' ! -name '*_test.go' ! -path '*/testdata/*' -print0)
  if (( ${#found[@]} )); then
    printf '%s\n' "${found[@]}" >&2
    return 1
  fi
}

# Anti-vacuity: the scan finds the forms it must find, names the function
# of each line, and skips comments and the checked forms.
@test "the scan finds each form that turns the check off, with its function, and skips a comment" {
  local f="${BATS_TEST_TMPDIR}/scan.sh"
  printf '%s\n' \
    'ssh -o StrictHostKeyChecking=no host' \
    'pkg::fn() {' \
    '  StrictHostKeyChecking no' \
    '  StrictHostKeyChecking off' \
    '  ssh -o StrictHostKeyChecking=accept-new host' \
    "  ssh -o 'StrictHostKeyChecking=\"no\"' host" \
    '  ssh -o "UserKnownHostsFile=/dev/null" host' \
    '  ssh -oUserKnownHostsFile=none host' \
    '  # never StrictHostKeyChecking=no here' \
    '	// never UserKnownHostsFile=/dev/null here' \
    '  ssh -o StrictHostKeyChecking=yes -o StrictHostKeyChecking=no-such host' \
    '  ssh -o UserKnownHostsFile=/dev/nullx -o GlobalKnownHostsFile=/dev/null host' \
    '}' \
    'func (c *client) Dial(addr string) error {' \
    '	cfg := &ssh.ClientConfig{HostKeyCallback: ssh.InsecureIgnoreHostKey()}' \
    '	// ssh.InsecureIgnoreHostKey() in a comment' \
    '}' \
    'func plain() string { return "StrictHostKeyChecking=no" }' > "${f}"
  run _unchecked_lines "${f}"
  assert_output "-: ssh -o StrictHostKeyChecking=no host
pkg::fn: StrictHostKeyChecking no
pkg::fn: StrictHostKeyChecking off
pkg::fn: ssh -o StrictHostKeyChecking=accept-new host
pkg::fn: ssh -o 'StrictHostKeyChecking=\"no\"' host
pkg::fn: ssh -o \"UserKnownHostsFile=/dev/null\" host
pkg::fn: ssh -oUserKnownHostsFile=none host
Dial: cfg := &ssh.ClientConfig{HostKeyCallback: ssh.InsecureIgnoreHostKey()}
plain: func plain() string { return \"StrictHostKeyChecking=no\" }"
}
