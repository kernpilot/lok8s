#!/usr/bin/env bats
# kubeone_host_keys_test.bats — the pinned ssh host keys of the KubeOne
# driver (drivers/kubeone/config, kubeone::_host_keys_*).
#
# KubeOne accepts any host key of a node unless the manifest gives one
# (hosts[].sshHostPublicKey). _append_inventory writes the pin of each host
# from clusters/<domain>/host-keys.yaml and stops on a host with no pin,
# before the inventory is written. Two opt-outs (--trust-host-key,
# --accept-new-host-keys of lo provision and lo recover, in
# LOK8S_TRUST_HOST_KEYS / LOK8S_ACCEPT_NEW_HOST_KEYS) read a key from a host
# with no pin and record it. The cleanup session of the driver
# (kubeone::_clean_reinstalled_workers) checks each host against the pins.
#
# ssh, ssh-keyscan and ssh-keygen are stubs (functions) that log their argv:
# nothing reaches a host. Uses the real jq/yq/envsubst from `argsh test`.

setup() {
  load "../test_helper"
  setup_tmpdir

  command -v jq &>/dev/null || skip "jq required"
  command -v yq &>/dev/null || skip "yq required"
  command -v envsubst &>/dev/null || skip "envsubst required"

  import() { :; }; export -f import
  :usage() { :; }; export -f :usage
  :args() { shift; }; export -f :args

  source "${_PROJECT_ROOT}/.lok8s/drivers/kubeone/config"
  source "${_PROJECT_ROOT}/.lok8s/drivers/kubeone/main"
  load_host_key_fixtures
  stub_ssh_keygen

  SSH_KEY="${BATS_TEST_TMPDIR}/id_test"
  touch "${SSH_KEY}"
  DOMAIN_DIR="${BATS_TEST_TMPDIR}/clusters/test.dev"
  PINS="${DOMAIN_DIR}/host-keys.yaml"
  MANIFEST="${DOMAIN_DIR}/.kubeone/kubeone.yaml"
  mkdir -p "${MANIFEST%/*}"
  SEED="${BATS_TEST_TMPDIR}/seed.yaml"
  # No cloudProvider.hetzner: the networkID and addons edits are skipped.
  printf 'apiVersion: kubeone.k8c.io/v1beta2\nkind: KubeOneCluster\ncloudProvider:\n  none: {}\n' > "${SEED}"
  cp "${SEED}" "${MANIFEST}"

  DESCRIPTOR="${BATS_TEST_TMPDIR}/hetzner.json"
  cat > "${DESCRIPTOR}" <<'JSON'
{ "cluster_name": "prod",
  "server": [ { "name": "cp-0" }, { "name": "worker-0", "#cloud.root": "true" } ] }
JSON
  _PO_JSON=$(jq -n --arg key "${SSH_KEY}" \
    '{api: {endpoint: "198.51.100.1", privateEndpoint: "", port: 6443},
      access: [{id: "default", type: "ssh", user: "root", port: 22, privateKey: $key, publicKey: ""}],
      nodes: [
        {name: "cp-0", role: "control-plane", public_ip: "203.0.113.1", private_ip: "10.0.0.1", ssh_user: "root", ssh_port: 22, labels: {}},
        {name: "worker-0", role: "worker", public_ip: "203.0.113.2", private_ip: "10.0.0.2", ssh_user: "root", ssh_port: 2222, labels: {}}
      ],
      network: {id: "", name: "", cidr: ""}}')
  provider::output() { echo "${_PO_JSON}"; }

  # ssh-keyscan: the key of each address from SCAN (none: no answer).
  declare -gA SCAN=()
  KEYSCAN_LOG="${BATS_TEST_TMPDIR}/keyscan.log"
  : > "${KEYSCAN_LOG}"
  ssh-keyscan() {
    printf '%s\n' "$*" >> "${KEYSCAN_LOG}"
    local addr="${!#}"
    [[ -n "${SCAN[${addr}]:-}" ]] || return 1
    printf '%s ecdsa-sha2-nistp256 %s\n' "${addr}" "${SCAN[${addr}]}"
  }
  export KUBEONE_HOST_KEY_SCAN_TRIES=1 KUBEONE_HOST_KEY_SCAN_INTERVAL=0
  unset LOK8S_TRUST_HOST_KEYS LOK8S_ACCEPT_NEW_HOST_KEYS
}

teardown() { teardown_tmpdir; }

# _pins_with <name> <value>: the pin file with worker-0 = EC2 and the pin
# <value> of <name> as it is, written by the bash writer.
_pins_with() {
  kubeone::_host_keys_text "$(jq -n --arg n "${1}" --arg v "${2}" --arg w "ecdsa-sha2-nistp256 ${EC2}" '{"worker-0": $w} + {($n): $v}')" > "${PINS}"
}

# _manifest_unchanged: the run wrote no inventory.
_manifest_unchanged() {
  cmp -s "${SEED}" "${MANIFEST}" || { echo "the manifest changed:" >&2; cat "${MANIFEST}" >&2; return 1; }
}

# ── pins in the render ───────────────────────────────────

@test "each host gets sshHostPublicKey = field 2 of its pin, and nothing else changes" {
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2
  run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_success
  run yq -r '.controlPlane.hosts[0].sshHostPublicKey' "${MANIFEST}"
  assert_output "${EC1}"
  run yq -r '.staticWorkers.hosts[0].sshHostPublicKey' "${MANIFEST}"
  assert_output "${EC2}"
  cp "${MANIFEST}" "${BATS_TEST_TMPDIR}/with.yaml"
  [ ! -s "${KEYSCAN_LOG}" ] || { echo "a pinned run read a key from a host" >&2; return 1; }

  # The same render with the pin line cut out of the template is the
  # render without pins: the pin line is the only change.
  local src cut
  src="$(declare -f _append_inventory)"
  cut="${src//'\n      sshHostPublicKey: \($pins[.name] | @json)'/}"
  [[ "${cut}" != "${src}" ]] || { echo "the pin line is not in the template" >&2; return 1; }
  eval "${cut}"
  cp "${SEED}" "${MANIFEST}"
  # The render without pins is appended, and the check of the host list
  # then refuses it: no host may go to KubeOne without its pin.
  run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_failure
  assert_output --partial "[error] kubeone inventory: in ${MANIFEST}, cp-0, worker-0 has no key or another key than its pin (sshHostPublicKey). lo stops before it changes kubeone.yaml."
  run diff <(grep -v '^      sshHostPublicKey: ' "${BATS_TEST_TMPDIR}/with.yaml") "${MANIFEST}"
  assert_success
  run grep -c '^      sshHostPublicKey: "' "${BATS_TEST_TMPDIR}/with.yaml"
  assert_output "2"
}

@test "a host with no pin stops the run before the inventory, and the message names the host, the file and the remedies" {
  write_host_keys "${PINS}" cp-0=EC1
  run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_failure
  assert_output --partial "[error] kubeone inventory: no pinned host key for worker-0 in ${PINS}."
  assert_output --partial "On a running cluster: lo kubeone host-keys capture --domain test.dev."
  assert_output --partial "lo provision --trust-host-key worker-0=SHA256:<fingerprint> (the fingerprint from the console of the provider)"
  assert_output --partial "For the first provision of a new cluster: lo provision --accept-new-host-keys."
  _manifest_unchanged
  [ ! -s "${KEYSCAN_LOG}" ]
}

@test "no pin file: every host is named, and nothing is written" {
  run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_failure
  assert_output --partial "no pinned host key for cp-0, worker-0 in ${PINS}."
  _manifest_unchanged
  [ ! -e "${PINS}" ]
}

@test "a pin that is not the ECDSA P-256 key stops the run and names the host" {
  local value
  for value in "ssh-ed25519 ${ED25519}" "ecdsa-sha2-nistp384 ${P384}" \
               "ecdsa-sha2-nistp256 ${EC1} root@cp-0" "${EC1}" "ecdsa-sha2-nistp256 ${ED25519}" \
               "ecdsa-sha2-nistp256 ${BAD}" "ecdsa-sha2-nistp256 ${EC1:0:100}"; do
    _pins_with cp-0 "${value}"
    cp "${SEED}" "${MANIFEST}"
    run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
    assert_failure
    assert_output --partial "kubeone inventory: the key of cp-0 in ${PINS}"
    _manifest_unchanged
  done
  # The type names the reason.
  _pins_with cp-0 "ssh-ed25519 ${ED25519}"
  run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_output --partial "has the type ssh-ed25519. KubeOne reads the ECDSA P-256 key of a host first"
}

@test "the problems of a pin: the messages of the table that the Go test reads too" {
  local label value msg n=0
  while IFS=$'\t' read -r label value msg; do
    [[ -n "${label}" && "${label}" != \#* ]] || continue
    n=$(( n + 1 ))
    value="${value//@EC1_CUT@/${EC1:0:100}}"
    value="${value//@EC1@/${EC1}}"
    value="${value//@ED25519@/${ED25519}}"
    value="${value//@P384@/${P384}}"
    value="${value//@BAD@/${BAD}}"
    msg="${msg//@NAME@/cp-0}"
    msg="${msg//@SOURCE@/${PINS}}"
    run kubeone::_host_key_parse cp-0 "${value}" "${PINS}"
    [[ "${status}" -ne 0 && "${output}" == "[error] kubeone inventory: ${msg}" ]] || {
      echo "${label}: rc ${status}, output: ${output}" >&2
      echo "want: [error] kubeone inventory: ${msg}" >&2
      return 1
    }
  done < "${_PROJECT_ROOT}/internal/driver/kubeone/testdata/host-key-problems.tsv"
  (( n >= 9 ))
}

@test "a pin of a host that is not in the descriptor is a warning, not a stop" {
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2 retired-1=EC3
  run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_success
  assert_output --partial "[warn] kubeone inventory: ${PINS} pins retired-1, which is not a host of the descriptor (a retired host?)."
}

@test "a pin file that is not a HostKeys document stops the run" {
  printf 'apiVersion: v1\nkind: ConfigMap\n' > "${PINS}"
  run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_failure
  assert_output --partial "kubeone inventory: ${PINS} is not a HostKeys file"
  _manifest_unchanged
}

# ── the strict form of the pin file ─────────────────────
# internal/driver/kubeone/testdata/host-keys-strict holds the cases of both
# readers (Go: TestReadHostKeysStrictForm): each file of reject/ is refused
# with the rule and the line of its .reason file, each file of accept/ reads
# as its .json file.

@test "the strict form: each refused case of the shared fixtures names its rule and its line" {
  local dir="${_PROJECT_ROOT}/internal/driver/kubeone/testdata/host-keys-strict/reject" f reason n=0
  for f in "${dir}"/*.yaml; do
    reason="$(cat "${f%.yaml}.reason")"
    run kubeone::_host_keys_read "${f}"
    [[ "${status}" == 1 ]] || { echo "${f##*/}: rc ${status}: ${output}" >&2; return 1; }
    [[ "${output}" == *"kubeone inventory: ${f} is not a HostKeys file: ${reason}. ${_KUBEONE_HOST_KEYS_FORM}"* ]] \
      || { echo "${f##*/}: ${output}" >&2; return 1; }
    n=$((n + 1))
  done
  (( n >= 27 )) || { echo "only ${n} cases" >&2; return 1; }
}

@test "the strict form: each accepted case of the shared fixtures reads as its JSON" {
  local dir="${_PROJECT_ROOT}/internal/driver/kubeone/testdata/host-keys-strict/accept" f n=0
  for f in "${dir}"/*.yaml; do
    run kubeone::_host_keys_read "${f}"
    [[ "${status}" == 0 ]] || { echo "${f##*/}: rc ${status}: ${output}" >&2; return 1; }
    [[ "$(jq -cS . <<<"${output}")" == "$(cat "${f%.yaml}.json")" ]] || { echo "${f##*/}: ${output}" >&2; return 1; }
    n=$((n + 1))
  done
  (( n >= 5 )) || { echo "only ${n} cases" >&2; return 1; }
}

@test "the bash writer quotes each name: 123, 1e3, true, yes, on and null read back as strings" {
  local pins
  pins="$(jq -n --arg v "ecdsa-sha2-nistp256 ${EC1}" '{"123": $v, "1e3": $v, "true": $v, "yes": $v, "on": $v, "null": $v, "cp-0": $v}')"
  kubeone::_host_keys_text "${pins}" > "${PINS}"
  run grep -c -E '^  "(123|1e3|true|yes|on|null|cp-0)": "ecdsa-sha2-nistp256 ' "${PINS}"
  assert_output "7"
  run kubeone::_host_keys_read "${PINS}"
  assert_success
  [[ "$(jq -cS . <<<"${output}")" == "$(jq -cS . <<<"${pins}")" ]]
}

@test "the bash writer refuses a pin with a quote, a backslash or a control character" {
  local bad
  for bad in $'x"\n  "cp-0": "y' 'x\y' $'x\ty'; do
    run kubeone::_host_keys_text "$(jq -n --arg v "${bad}" '{"retired-1": $v}')"
    assert_failure
    assert_output --partial "kubeone inventory: lo does not write the pin of retired-1"
  done
}

@test "a retired pin that holds a line of its own stops the run, and the pin file stays as it was" {
  # The escaped line end in the pin of retired-1 would be a second line for
  # cp-0 if a writer copied it. The reader refuses the file before any
  # merge, also with --accept-new-host-keys.
  {
    printf 'apiVersion: lok8s.dev/v1alpha1\nkind: HostKeys\nhosts:\n'
    printf '  "cp-0": "ecdsa-sha2-nistp256 %s"\n' "${EC1}"
    printf '  "retired-1": "x\\n  \\"cp-0\\": \\"ecdsa-sha2-nistp256 %s"\n' "${EC3}"
  } > "${PINS}"
  cp "${PINS}" "${BATS_TEST_TMPDIR}/before.yaml"
  SCAN[203.0.113.2]="${EC2}"
  LOK8S_ACCEPT_NEW_HOST_KEYS=1 run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_failure
  assert_output --partial "kubeone inventory: ${PINS} is not a HostKeys file: line 5: the pin of retired-1 holds a quote, a backslash or a control character."
  cmp "${PINS}" "${BATS_TEST_TMPDIR}/before.yaml"
  _manifest_unchanged
  [ ! -s "${KEYSCAN_LOG}" ]
}

@test "the bash writer makes the bytes of the golden (the Go writer compares with the same file)" {
  run kubeone::_host_keys_text "$(jq -n --arg a "ecdsa-sha2-nistp256 ${EC2}" --arg b "ecdsa-sha2-nistp256 ${EC1}" '{"worker-0": $a, "cp-0": $b}')"
  assert_success
  diff <(printf '%s\n' "${output}") "${_PROJECT_ROOT}/internal/driver/kubeone/testdata/host-keys.golden.yaml"
}

# ── each kubeone call reads the pins of host-keys.yaml ──
# kubeone::_stage_run writes the pin of each host into the copy that
# kubeone reads (kubeone::_render_pins), for apply, reset and status. The
# kubeone stub logs its argv and keeps the manifest that it read.

# _pinned_setup: a manifest with cp-0 (no pin in it) and worker-0 (a stale
# pin, EC3), and a kubeone stub.
_pinned_setup() {
  cat > "${MANIFEST}" <<YAML
apiVersion: kubeone.k8c.io/v1beta2
kind: KubeOneCluster
controlPlane:
  hosts:
    - publicAddress: "203.0.113.1"
      hostname: "cp-0"
staticWorkers:
  hosts:
    - publicAddress: "203.0.113.2"
      hostname: "worker-0"
      sshHostPublicKey: "${EC3}"
YAML
  KUBEONE_LOG="${BATS_TEST_TMPDIR}/kubeone.log"
  KUBEONE_READ="${BATS_TEST_TMPDIR}/kubeone-read.yaml"
  : > "${KUBEONE_LOG}"
  rm -f "${KUBEONE_READ}"
  kubeone() {
    printf '%s\n' "$*" >> "${KUBEONE_LOG}"
    local prev="" a
    for a in "$@"; do
      [[ "${prev}" != --manifest ]] || cp -- "${a}" "${KUBEONE_READ}"
      prev="${a}"
    done
    echo "all components healthy"
  }
}

# _stage_apply <work_dir>: the copy of an apply (kubeone::_stage_run, in a
# subshell as in kubeone::apply), printed; the copy is removed after.
_stage_apply() {
  (
    _kubeone_run="" _kubeone_copy=""
    trap '[[ -z "${_kubeone_run}" ]] || rm -rf -- "${_kubeone_run}"; [[ -z "${_kubeone_copy}" ]] || rm -f -- "${_kubeone_copy}"' EXIT
    kubeone::_stage_run "${1}" apply || exit 1
    cat -- "${_kubeone_copy}"
  )
}

# _run_left: the run directories and copies that the call left.
_run_left() { find "${MANIFEST%/*}" -maxdepth 1 -name '.kubeone-run-*' | wc -l; }

@test "reset and status: kubeone reads a copy with the pins of host-keys.yaml, not the pins of kubeone.yaml" {
  _pinned_setup
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2
  cp "${MANIFEST}" "${BATS_TEST_TMPDIR}/manifest.before"
  run kubeone::reset "${MANIFEST%/*}"
  assert_success
  run cat "${KUBEONE_LOG}"
  assert_output --regexp "^reset --manifest ${MANIFEST%/*}/\.kubeone-run-[A-Za-z0-9]+\.yaml --auto-approve$"
  [ "$(yq -r '.controlPlane.hosts[0].sshHostPublicKey' "${KUBEONE_READ}")" = "${EC1}" ]
  [ "$(yq -r '.staticWorkers.hosts[0].sshHostPublicKey' "${KUBEONE_READ}")" = "${EC2}" ]
  cmp "${MANIFEST}" "${BATS_TEST_TMPDIR}/manifest.before"
  [ "$(_run_left)" = 0 ]

  : > "${KUBEONE_LOG}"
  run kubeone::status "${MANIFEST%/*}"
  assert_success
  assert_output "Healthy"
  run cat "${KUBEONE_LOG}"
  assert_output --regexp "^status --manifest ${MANIFEST%/*}/\.kubeone-run-[A-Za-z0-9]+\.yaml$"
  [ "$(yq -r '.staticWorkers.hosts[0].sshHostPublicKey' "${KUBEONE_READ}")" = "${EC2}" ]
  [ "$(_run_left)" = 0 ]
}

@test "the render of the pins stops when its read of the hosts or its edit fails: kubeone never gets a host without its pin" {
  _pinned_setup
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2
  # A jq that fails on the read of the host list of the render.
  jq() {
    [[ "$*" != *"[.ht, .h, .bt, .b, .kt, .k]"* ]] || return 5
    command jq "$@"
  }
  run _stage_apply "${MANIFEST%/*}"
  assert_failure
  assert_output "[error] kubeone: cannot read the hosts of ${MANIFEST} (jq), so lo runs no kubeone apply."
  run kubeone::reset "${MANIFEST%/*}"
  assert_failure
  [ ! -s "${KUBEONE_LOG}" ]
  [ "$(_run_left)" = 0 ]
  unset -f jq
  # A yq whose edit of the pins passes and changes nothing: the read after
  # the render finds the hosts without their pins.
  yq() {
    if [[ "$*" == *"env(KUBEONE_PINS)"* ]]; then
      cat
      return 0
    fi
    command yq "$@"
  }
  run _stage_apply "${MANIFEST%/*}"
  assert_failure
  assert_output "[error] kubeone: in the manifest copy of ${MANIFEST}, cp-0, worker-0 has no pin as its key (sshHostPublicKey), so lo runs no kubeone apply."
  run kubeone::status "${MANIFEST%/*}"
  assert_failure
  [ ! -s "${KUBEONE_LOG}" ]
  [ "$(_run_left)" = 0 ]
}

@test "the render of the pins stops on a host with no name or an empty name after the edit" {
  _pinned_setup
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2
  local host
  # The empty name first: the join of the names made it an empty list.
  for host in '{publicAddress: "203.0.113.1", hostname: ""}' '{publicAddress: "203.0.113.1"}'; do
    # A yq whose edit of the pins passes and gives one host with no name
    # or an empty name, and no pin.
    EDIT_HOST="${host}"
    yq() {
      if [[ "$*" == *"env(KUBEONE_PINS)"* ]]; then
        cat > /dev/null
        printf 'apiVersion: kubeone.k8c.io/v1beta2\nkind: KubeOneCluster\ncontrolPlane: {hosts: [%s]}\n' "${EDIT_HOST}"
        return 0
      fi
      command yq "$@"
    }
    run _stage_apply "${MANIFEST%/*}"
    assert_failure
    assert_output "[error] kubeone: in the manifest copy of ${MANIFEST}, <unnamed> has no pin as its key (sshHostPublicKey), so lo runs no kubeone apply."
    unset -f yq
  done
  [ ! -s "${KUBEONE_LOG}" ]
  [ "$(_run_left)" = 0 ]
}

@test "the render of the pins stops on an edit that gives two documents, the last one pinned" {
  _pinned_setup
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2
  # A yq whose edit gives a first document with a host with an empty name
  # and no pin, and a second document with each host pinned.
  yq() {
    if [[ "$*" == *"env(KUBEONE_PINS)"* ]]; then
      cat > /dev/null
      printf 'controlPlane: {hosts: [{hostname: ""}]}\n---\napiVersion: kubeone.k8c.io/v1beta2\nkind: KubeOneCluster\ncontrolPlane: {hosts: [{hostname: cp-0, sshHostPublicKey: "%s"}]}\nstaticWorkers: {hosts: [{hostname: worker-0, sshHostPublicKey: "%s"}]}\n' "${EC1}" "${EC2}"
      return 0
    fi
    command yq "$@"
  }
  run _stage_apply "${MANIFEST%/*}"
  assert_failure
  assert_output "[error] kubeone: the manifest copy of ${MANIFEST} is not one YAML document, so lo runs no kubeone apply."
  run kubeone::reset "${MANIFEST%/*}"
  assert_failure
  [ ! -s "${KUBEONE_LOG}" ]
  [ "$(_run_left)" = 0 ]
}

@test "reset and status: a host with no pin in host-keys.yaml stops the call, and kubeone does not run" {
  # worker-0 has a stale pin in kubeone.yaml (as after lo kubeone host-keys
  # forget): it does not count.
  _pinned_setup
  write_host_keys "${PINS}" cp-0=EC1
  local verb
  for verb in reset status; do
    : > "${KUBEONE_LOG}"
    run "kubeone::${verb}" "${MANIFEST%/*}"
    assert_failure
    assert_output --partial "[error] kubeone: no pinned host key for worker-0 in ${PINS}, so lo runs no kubeone ${verb}. On a running cluster: lo kubeone host-keys capture --domain test.dev."
    refute_output --partial "Healthy"
    [ ! -s "${KUBEONE_LOG}" ]
    [ "$(_run_left)" = 0 ]
  done
  # No pin file at all: the same stop.
  rm -f "${PINS}"
  run kubeone::reset "${MANIFEST%/*}"
  assert_failure
  assert_output --partial "no pinned host key for cp-0, worker-0 in ${PINS}"
  [ ! -s "${KUBEONE_LOG}" ]
}

@test "apply, reset and status: a host with a bastion is refused (not supported with pins yet)" {
  _pinned_setup
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2
  yq -i '.staticWorkers.hosts[0].bastion = "198.51.100.9"' "${MANIFEST}"
  local verb
  for verb in reset status; do
    run "kubeone::${verb}" "${MANIFEST%/*}"
    assert_failure
    assert_output --partial "[error] kubeone: worker-0 has a bastion host in ${MANIFEST}. A bastion host is not supported with pinned host keys yet, so lo runs no kubeone ${verb}."
  done
  run _stage_apply "${MANIFEST%/*}"
  assert_failure
  assert_output --partial "so lo runs no kubeone apply."
  [ ! -s "${KUBEONE_LOG}" ]
}

@test "apply, reset and status: a host list of an older lok8s (output.json) stops the call" {
  _pinned_setup
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2
  printf '{}\n' > "${MANIFEST%/*}/output.json"
  local verb
  for verb in reset status; do
    run "kubeone::${verb}" "${MANIFEST%/*}"
    assert_failure
    assert_output --partial "[error] kubeone: ${MANIFEST%/*}/output.json is a host list from an older lok8s, and its hosts have no pinned host key, so lo runs no kubeone ${verb}."
  done
  run _stage_apply "${MANIFEST%/*}"
  assert_failure
  assert_output --partial "so lo runs no kubeone apply. lo provision writes the hosts into kubeone.yaml with their pins and removes output.json."
  [ ! -s "${KUBEONE_LOG}" ]
}

@test "the apply copy: the pins of host-keys.yaml, and the bytes of kubeone.yaml when each host has its pin" {
  _pinned_setup
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2
  # kubeone.yaml without the pin of cp-0 and with a stale one of worker-0.
  run _stage_apply "${MANIFEST%/*}"
  assert_success
  [ "$(yq -r '.controlPlane.hosts[0].sshHostPublicKey' <<<"${output}")" = "${EC1}" ]
  [ "$(yq -r '.staticWorkers.hosts[0].sshHostPublicKey' <<<"${output}")" = "${EC2}" ]
  # Each host has its pin: the copy holds the bytes of kubeone.yaml.
  yq -i ".controlPlane.hosts[0].sshHostPublicKey = \"${EC1}\" | .staticWorkers.hosts[0].sshHostPublicKey = \"${EC2}\"" "${MANIFEST}"
  printf '# a comment that a yq edit would keep, as is\n' >> "${MANIFEST}"
  run _stage_apply "${MANIFEST%/*}"
  assert_success
  diff <(printf '%s\n' "${output}") "${MANIFEST}"
  [ "$(_run_left)" = 0 ]
}

# ── --trust-host-key ─────────────────────────────────────

@test "--trust-host-key: a key with the given fingerprint is recorded and rendered" {
  write_host_keys "${PINS}" cp-0=EC1
  SCAN[203.0.113.2]="${EC2}"
  LOK8S_TRUST_HOST_KEYS="worker-0=${EC2_FP}" run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_success
  assert_output --partial "kubeone inventory: worker-0 ${EC2_FP}"
  assert_output --partial "lo wrote the host keys above to ${PINS}. Compare each fingerprint with the console of its host, then commit host-keys.yaml."
  diff "${PINS}" "${_PROJECT_ROOT}/internal/driver/kubeone/testdata/host-keys.golden.yaml"
  run yq -r '.staticWorkers.hosts[0].sshHostPublicKey' "${MANIFEST}"
  assert_output "${EC2}"
  # Only the host without a pin was read, on its own port, ECDSA only.
  run cat "${KEYSCAN_LOG}"
  assert_output "-T 10 -t ecdsa -p 2222 -- 203.0.113.2"
}

@test "--trust-host-key: another fingerprint stops the run and writes nothing" {
  write_host_keys "${PINS}" cp-0=EC1
  cp "${PINS}" "${BATS_TEST_TMPDIR}/pins.before"
  SCAN[203.0.113.2]="${EC3}"
  LOK8S_TRUST_HOST_KEYS="worker-0=${EC2_FP}" run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_failure
  assert_output --partial "kubeone inventory: worker-0 at 203.0.113.2:2222 shows a host key with the fingerprint ${EC3_FP}, not ${EC2_FP}."
  assert_output --partial "lo wrote nothing."
  cmp "${PINS}" "${BATS_TEST_TMPDIR}/pins.before"
  _manifest_unchanged
}

@test "--trust-host-key never replaces a pin of another key, and reads no host for it" {
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC3
  cp "${PINS}" "${BATS_TEST_TMPDIR}/pins.before"
  SCAN[203.0.113.2]="${EC2}"
  LOK8S_TRUST_HOST_KEYS="worker-0=${EC2_FP}" run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_failure
  assert_output --partial "--trust-host-key worker-0=${EC2_FP}: ${PINS} pins another key for worker-0 (${EC3_FP}). lo does not replace a pin."
  cmp "${PINS}" "${BATS_TEST_TMPDIR}/pins.before"
  [ ! -s "${KEYSCAN_LOG}" ]
  _manifest_unchanged
  # The fingerprint of the pin itself is no change: no read, success.
  LOK8S_TRUST_HOST_KEYS="worker-0=${EC3_FP}" run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_success
  [ ! -s "${KEYSCAN_LOG}" ]
}

@test "--trust-host-key: a name that is not a host, a name twice, a bad value and a host that does not answer stop the run" {
  write_host_keys "${PINS}" cp-0=EC1
  LOK8S_TRUST_HOST_KEYS="nope=${EC2_FP}" run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_failure
  assert_output --partial "--trust-host-key names nope, which is not a host of the descriptor."
  LOK8S_TRUST_HOST_KEYS=$'worker-0='"${EC2_FP}"$'\nworker-0='"${EC2_FP}" run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_failure
  assert_output --partial "--trust-host-key names worker-0 twice."
  LOK8S_TRUST_HOST_KEYS="worker-0=SHA256:short" run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_failure
  assert_output --partial "a --trust-host-key value is not <name>=SHA256:<fingerprint>."
  LOK8S_TRUST_HOST_KEYS="worker-0=${EC2_FP}" run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_failure
  assert_output --partial "cannot read the ECDSA host key of worker-0 at 203.0.113.2:2222 (ssh-keyscan)."
  _manifest_unchanged
  run yq -r '.hosts | keys | join(",")' "${PINS}"
  assert_output "cp-0"
}

# ── --accept-new-host-keys ───────────────────────────────

@test "--accept-new-host-keys records only the hosts with no pin, with a warning each" {
  write_host_keys "${PINS}" cp-0=EC1
  SCAN[203.0.113.1]="${EC1}"
  SCAN[203.0.113.2]="${EC2}"
  LOK8S_ACCEPT_NEW_HOST_KEYS=1 run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_success
  assert_output --partial "[warn] kubeone inventory: --accept-new-host-keys trusts the host key of worker-0 on first use, with no check (${EC2_FP})."
  refute_output --partial "trusts the host key of cp-0"
  diff "${PINS}" "${_PROJECT_ROOT}/internal/driver/kubeone/testdata/host-keys.golden.yaml"
  # The pinned host was read too, to compare its key.
  run cat "${KEYSCAN_LOG}"
  assert_line "-T 10 -t ecdsa -p 22 -- 203.0.113.1"
  assert_line "-T 10 -t ecdsa -p 2222 -- 203.0.113.2"
}

@test "--accept-new-host-keys: a pinned host that shows another key stops the run" {
  write_host_keys "${PINS}" cp-0=EC1
  cp "${PINS}" "${BATS_TEST_TMPDIR}/pins.before"
  SCAN[203.0.113.1]="${EC3}"
  SCAN[203.0.113.2]="${EC2}"
  LOK8S_ACCEPT_NEW_HOST_KEYS=1 run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_failure
  assert_output --partial "kubeone inventory: cp-0 at 203.0.113.1:22 shows another host key (${EC3_FP}) than its pin in ${PINS} (${EC1_FP})."
  cmp "${PINS}" "${BATS_TEST_TMPDIR}/pins.before"
  _manifest_unchanged
}

@test "--accept-new-host-keys is refused when each host has a pin" {
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2
  LOK8S_ACCEPT_NEW_HOST_KEYS=1 run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_failure
  assert_output --partial "--accept-new-host-keys: ${PINS} pins a key for each host, so there is no new host key to accept."
  [ ! -s "${KEYSCAN_LOG}" ]
  _manifest_unchanged
}

@test "a host with Ed25519 host keys only is refused with the reason, and lo writes nothing" {
  write_host_keys "${PINS}" cp-0=EC1
  cp "${PINS}" "${BATS_TEST_TMPDIR}/pins.before"
  # cp-0 shows its pinned key. worker-0 shows no ECDSA key (no SCAN entry),
  # and an Ed25519 key.
  SCAN[203.0.113.1]="${EC1}"
  eval "$(declare -f ssh-keyscan | sed '1s/^ssh-keyscan/_scan_first/')"
  ssh-keyscan() {
    if [[ " $* " == *" -t ed25519 "* ]]; then
      printf '%s\n' "$*" >> "${KEYSCAN_LOG}"
      printf '%s ssh-ed25519 %s\n' "${!#}" "${ED25519}"
      return 0
    fi
    _scan_first "$@"
  }
  LOK8S_ACCEPT_NEW_HOST_KEYS=1 run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_failure
  assert_output --partial "kubeone inventory: worker-0 at 203.0.113.2:2222 shows an Ed25519 host key and no ECDSA P-256 host key. lo pins the ECDSA P-256 host key only, the key that KubeOne asks a host for."
  assert_output --partial "lo wrote nothing."
  run cat "${KEYSCAN_LOG}"
  assert_output --partial "-T 10 -t ecdsa -p 2222 -- 203.0.113.2
-T 10 -t ed25519 -p 2222 -- 203.0.113.2"
  cmp "${PINS}" "${BATS_TEST_TMPDIR}/pins.before"
  _manifest_unchanged
}

@test "only the value 1 accepts new keys" {
  write_host_keys "${PINS}" cp-0=EC1
  SCAN[203.0.113.2]="${EC2}"
  local v
  for v in yes true 0 ""; do
    LOK8S_ACCEPT_NEW_HOST_KEYS="${v}" run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
    assert_failure
    assert_output --partial "no pinned host key for worker-0"
  done
}

# ── the known_hosts file of the lok8s sessions ───────────

@test "kubeone::_known_hosts: one line per pinned host, [address]:port off port 22, no pattern from the manifest" {
  cat > "${MANIFEST}" <<YAML
controlPlane:
  hosts:
    - publicAddress: "203.0.113.1"
      sshPort: 22
      sshHostPublicKey: "${EC1}"
    - publicAddress: "CP-1.Example.Com"
      sshHostPublicKey: "${EC3}"
    - publicAddress: "*"
      sshHostPublicKey: "${EC3}"
    - publicAddress: "203.0.113.9"
staticWorkers:
  hosts:
    - publicAddress: "203.0.113.2"
      sshPort: 2222
      sshHostPublicKey: "${EC2}"
    - publicAddress: "203.0.113.3,203.0.113.4"
      sshHostPublicKey: "${EC2}"
    - publicAddress: "203.0.113.5"
      sshHostPublicKey: "ssh-ed25519 ${ED25519}"
YAML
  run kubeone::_known_hosts "${MANIFEST}"
  assert_success
  assert_output "203.0.113.1 ecdsa-sha2-nistp256 ${EC1}
cp-1.example.com ecdsa-sha2-nistp256 ${EC3}
[203.0.113.2]:2222 ecdsa-sha2-nistp256 ${EC2}"
}

# ── the manifest is staged until the pin check passed ───
# kubeone::_build_manifest generates the manifest and its inventory in a
# staging file of the run (kubeone.staging.<random>), under the lock of the
# build (.kubeone/.manifest.lock), and replaces kubeone.yaml (and removes
# the legacy output.json) only when both passed. generate_config is a stub
# that writes the seed under the name that it gets.

# _old_inventory: kubeone.yaml of a cluster with a complete inventory
# (hosts, no pins) and the legacy host list of an older lok8s.
_old_inventory() {
  cat > "${MANIFEST}" <<'YAML'
apiVersion: kubeone.k8c.io/v1beta2
kind: KubeOneCluster
controlPlane:
  hosts:
    - publicAddress: "203.0.113.1"
      hostname: "cp-0"
staticWorkers:
  hosts:
    - publicAddress: "203.0.113.2"
      hostname: "worker-0"
YAML
  printf '{"hosts": "legacy"}\n' > "${MANIFEST%/*}/output.json"
  cp "${MANIFEST}" "${BATS_TEST_TMPDIR}/manifest.before"
  kubeone::generate_config() { cp -- "${SEED}" "${3}/${4:-kubeone.yaml}"; }
}

# _staged: the staging files in the work dir, one per line (also those of a
# build without the lock, kubeone.unlocked.*).
_staged() {
  find "${MANIFEST%/*}" -maxdepth 1 \( -name 'kubeone.staging.*' -o -name 'kubeone.unlocked.*' \) | sort
}

# _build: one build of the test cluster.
_build() {
  kubeone::_build_manifest "${BATS_TEST_TMPDIR}/cluster.yaml" "" "${MANIFEST%/*}" "${DESCRIPTOR}"
}

@test "the first provision after the pins: a host with no pin keeps kubeone.yaml and output.json, and the staging file of the run holds the render" {
  _old_inventory
  run _build
  assert_failure
  assert_output --partial "[error] kubeone inventory: no pinned host key for cp-0, worker-0 in ${PINS}."
  local staged
  staged="$(_staged)"
  [[ "${staged}" =~ /kubeone\.staging\.[A-Za-z0-9]{8}$ ]] || { echo "staging files: ${staged}" >&2; return 1; }
  assert_output --partial "[error] kubeone: lo provision stopped before it changed ${MANIFEST}: the manifest and the host list of the cluster stay as they were. The manifest of this run, without its inventory, is ${staged}."
  cmp "${MANIFEST}" "${BATS_TEST_TMPDIR}/manifest.before"
  [ "$(cat "${MANIFEST%/*}/output.json")" = '{"hosts": "legacy"}' ]
  cmp "${staged}" "${SEED}"
  [ "$(stat -c %a "${staged}")" = 600 ]
}

@test "after a capture, the provision replaces kubeone.yaml with the pinned inventory and removes output.json" {
  _old_inventory
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2
  run _build
  assert_success
  run yq -r '.controlPlane.hosts[0].sshHostPublicKey' "${MANIFEST}"
  assert_output "${EC1}"
  [ ! -e "${MANIFEST%/*}/output.json" ]
  run _staged
  assert_output ""
}

@test "a legacy host list that cannot go stops the build after kubeone.yaml is in place" {
  _old_inventory
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2
  rm -f -- "${MANIFEST%/*}/output.json"
  mkdir -p "${MANIFEST%/*}/output.json"
  : > "${MANIFEST%/*}/output.json/kept"
  run _build
  assert_failure
  assert_output --partial "[error] kubeone: cannot remove the legacy host list ${MANIFEST%/*}/output.json, so lo runs no kubeone apply. Remove it, then run lo provision again."
  run yq -r '.controlPlane.hosts[0].sshHostPublicKey' "${MANIFEST}"
  assert_output "${EC1}"
}

@test "a render that fails keeps kubeone.yaml and output.json, and leaves no staging file" {
  _old_inventory
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2
  kubeone::generate_config() { return 1; }
  run _build
  assert_failure
  cmp "${MANIFEST}" "${BATS_TEST_TMPDIR}/manifest.before"
  [ -e "${MANIFEST%/*}/output.json" ]
  run _staged
  assert_output ""
}

@test "runs that stop one after the other keep only the staging file of the last run" {
  _old_inventory
  local first second
  run _build
  assert_failure
  first="$(_staged)"
  run _build
  assert_failure
  second="$(_staged)"
  [[ -n "${second}" && "${second}" != *$'\n'* && "${second}" != "${first}" ]] || { echo "first: ${first}, then: ${second}" >&2; return 1; }
  assert_output --partial "The manifest of this run, without its inventory, is ${second}."
  # A render that fails after them removes the last one too: no staging file
  # is older than the last run.
  kubeone::generate_config() { return 1; }
  run _build
  assert_failure
  run _staged
  assert_output ""
  cmp "${MANIFEST}" "${BATS_TEST_TMPDIR}/manifest.before"
}

@test "a second build while one holds the lock of the build stops, and the first publishes only its own staging file" {
  _old_inventory
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2
  local log="${BATS_TEST_TMPDIR}/second.log"
  # The first build runs the second from its inventory step, with no wait.
  eval "_first_inventory() $(declare -f _append_inventory | tail -n +2)"
  _append_inventory() {
    local mine
    mine="$(_staged)"
    LO_HOST_KEYS_LOCK_WAIT=0 _build > "${log}" 2>&1 && echo "the second build passed" >> "${log}"
    [[ "$(_staged)" == "${mine}" ]] || echo "the second build changed the staging files: $(_staged)" >> "${log}"
    _first_inventory "$@"
  }
  run _build
  assert_success
  run cat "${log}"
  assert_output "[error] kubeone: another lo run holds ${MANIFEST%/*}/.manifest.lock, the lock of ${MANIFEST}: when it ends, run again. lo changed nothing."
  run yq -r '.controlPlane.hosts[0].sshHostPublicKey' "${MANIFEST}"
  assert_output "${EC1}"
  run _staged
  assert_output ""
}

# _path_without_flock: a bin dir with a link to each command of PATH but
# flock, for a run that has no flock command.
_path_without_flock() {
  local nobin="${BATS_TEST_TMPDIR}/noflock" dir f
  mkdir -p "${nobin}"
  local IFS=:
  for dir in ${PATH}; do
    [[ -d "${dir}" ]] || continue
    for f in "${dir}"/*; do
      [[ -x "${f}" && ! -d "${f}" && "${f##*/}" != flock && ! -e "${nobin}/${f##*/}" ]] || continue
      ln -s "${f}" "${nobin}/${f##*/}"
    done
  done
  printf '%s' "${nobin}"
}

@test "without flock the build warns, builds without the lock and removes no staging file of an earlier run" {
  _old_inventory
  local nobin earlier="${MANIFEST%/*}/kubeone.staging.EARLIER1"
  nobin="$(_path_without_flock)"
  PATH="${nobin}" run type -P flock
  assert_failure
  printf 'the render of an earlier run\n' > "${earlier}"
  # A run that stops: its staging file and the earlier one stay.
  PATH="${nobin}" run _build
  assert_failure
  assert_output --partial "[warn] kubeone: flock is not installed (the package util-linux on Linux, the formula flock of Homebrew on macOS), so lo builds ${MANIFEST} without its lock ${MANIFEST%/*}/.manifest.lock: a second lo run of this domain at the same time is not stopped. The staging file of this run is ${MANIFEST%/*}/kubeone.unlocked.<random>, and no run removes it."
  assert_output --partial "[error] kubeone inventory: no pinned host key for cp-0, worker-0 in ${PINS}."
  run _staged
  [ "${#lines[@]}" -eq 2 ]
  assert_line "${earlier}"
  assert_line --regexp "^${MANIFEST%/*}/kubeone\.unlocked\.[A-Za-z0-9]{8}$"
  cmp "${MANIFEST}" "${BATS_TEST_TMPDIR}/manifest.before"
  # A run that passes publishes its own staging file; the earlier one stays.
  local unlocked
  unlocked="$(find "${MANIFEST%/*}" -maxdepth 1 -name 'kubeone.unlocked.*')"
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2
  PATH="${nobin}" run _build
  assert_success
  assert_output --partial "[warn] kubeone: flock is not installed"
  run yq -r '.controlPlane.hosts[0].sshHostPublicKey' "${MANIFEST}"
  assert_output "${EC1}"
  [ ! -e "${MANIFEST%/*}/.manifest.lock" ]
  run _staged
  [ "${#lines[@]}" -eq 2 ]
  assert_line "${earlier}"
  # A build with the lock then removes the staging files of earlier runs
  # with the lock (kubeone.staging.*), never the file of a build without it.
  run _build
  assert_success
  [ -e "${unlocked}" ]
  [ ! -e "${earlier}" ]
}

@test "a lock path that is not a regular file stops the build before the render" {
  _old_inventory
  kubeone::generate_config() { echo "the render ran" >&2; return 1; }
  mkdir "${MANIFEST%/*}/.manifest.lock"
  run _build
  assert_failure
  assert_output "[error] kubeone: ${MANIFEST%/*}/.manifest.lock is not a regular file (a link, a directory, a FIFO, a socket or a device). Remove it, then run again. lo changed nothing."
  cmp "${MANIFEST}" "${BATS_TEST_TMPDIR}/manifest.before"
}

@test "driver::provision builds the manifest through the staging file" {
  # The provision calls kubeone::_build_manifest, not generate_config and
  # _append_inventory on kubeone.yaml.
  local body
  body="$(declare -f driver::provision)"
  [[ "${body}" == *'kubeone::_build_manifest "${cluster_yaml}" "${PROVIDER_NAME:-}" "${work_dir}" "${PROVIDER_CONFIG_FILE}"'* ]]
  [[ "${body}" != *'_append_inventory'* && "${body}" != *'kubeone::generate_config'* && "${body}" != *'output.json'* ]]
}

# ── a render that fails in part ──────────────────────────
# The callers run _append_inventory under `if !` or `||`, so errexit does
# not stop a failed jq there: each render step checks its own result, and
# the host list of the manifest must be the host list of the run
# (kubeone::_check_inventory) before kubeone.yaml changes.

@test "a control-plane render that fails stops the run, also when the worker render passes" {
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2
  # Labels that are not a map: the label part of the template fails in jq.
  _PO_JSON="$(jq -c '.nodes[0].labels = "not a map"' <<<"${_PO_JSON}")"
  run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_failure
  assert_output --partial "[error] kubeone inventory: cannot render the control-plane hosts from the provider output (jq). No host inventory was written."
  _manifest_unchanged
  # Through the build: kubeone.yaml stays as it was.
  _old_inventory
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2
  run _build
  assert_failure
  cmp "${MANIFEST}" "${BATS_TEST_TMPDIR}/manifest.before"
}

@test "a worker render that fails stops the run" {
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2
  _PO_JSON="$(jq -c '.nodes[1].labels = "not a map"' <<<"${_PO_JSON}")"
  run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_failure
  assert_output --partial "[error] kubeone inventory: cannot render the worker hosts from the provider output (jq). No host inventory was written."
  _manifest_unchanged
}

@test "a render that lists a host twice is not published: the host list must be the hosts of the run" {
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2
  _old_inventory
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2
  # A jq that prints the control-plane hosts twice and passes.
  jq() {
    if [[ "$*" == *sshHostPublicKey*control-plane* || "$*" == *control-plane*sshHostPublicKey* ]]; then
      local out
      out="$(command jq "$@")" || return
      printf '%s\n%s\n' "${out}" "${out}"
      return
    fi
    command jq "$@"
  }
  run _build
  assert_failure
  assert_output --partial "[error] kubeone inventory: the host list of "
  assert_output --partial " (control planes cp-0, cp-0; workers worker-0) is not the host list of this run (control planes cp-0; workers worker-0). lo stops before it changes kubeone.yaml."
  cmp "${MANIFEST}" "${BATS_TEST_TMPDIR}/manifest.before"
}

@test "an append that fails stops the run" {
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2
  chmod 0444 "${MANIFEST}"
  if [[ -w "${MANIFEST}" ]]; then
    chmod 0644 "${MANIFEST}"
    skip "the user of the test writes a read-only file (root)"
  fi
  run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  chmod 0644 "${MANIFEST}"
  assert_failure
  assert_output --partial "[error] kubeone inventory: cannot append the host inventory to ${MANIFEST}. Check the free disk space and the permissions of ${MANIFEST%/*}, then run lo provision again."
  _manifest_unchanged
}

@test "a read of the cloud provider of the manifest that fails stops the run" {
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2
  yq() {
    [[ "$*" != *'has("hetzner")'* ]] || return 1
    command yq "$@"
  }
  run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_failure
  assert_output --partial "[error] kubeone inventory: cannot read the network of the provider output (jq) or the cloud provider of ${MANIFEST} (yq). Run lo provision again."
}

# _check_doc <control plane hosts> <worker hosts>: a KubeOne manifest with
# these host lists (YAML flow). _k <name>: a host with the pin of the test.
_check_doc() {
  printf 'apiVersion: kubeone.k8c.io/v1beta2\nkind: KubeOneCluster\ncontrolPlane: {hosts: [%s]}\nstaticWorkers: {hosts: [%s]}\n' "${1}" "${2}"
}
_k() { printf '{hostname: %s, sshHostPublicKey: "K-%s"}' "${1}" "${1}"; }

@test "_check_inventory: the host list of the manifest, by role, must be the host list of the provider output" {
  local out pins m="${BATS_TEST_TMPDIR}/check.yaml"
  out="$(jq -c '{nodes: [{name: "cp-0", role: "control-plane"}, {name: "cp-1", role: "control-plane"}, {name: "worker-0", role: "worker"}]}' <<<'{}')"
  pins='{"cp-0": "K-cp-0", "cp-1": "K-cp-1", "worker-0": "K-worker-0"}'
  _check_doc "$(_k cp-1), $(_k cp-0)" "$(_k worker-0)" > "${m}"
  run kubeone::_check_inventory "${m}" "${out}" "${pins}"
  assert_success
  assert_output ""
  local bad
  for bad in \
    "$(_k cp-0)||$(_k worker-0)||control planes cp-0; workers worker-0" \
    "||$(_k worker-0)||control planes ; workers worker-0" \
    "$(_k cp-0), $(_k cp-1), $(_k worker-0)||||control planes cp-0, cp-1, worker-0; workers " \
    "$(_k cp-0), $(_k cp-1)||$(_k worker-0), $(_k worker-0)||control planes cp-0, cp-1; workers worker-0, worker-0" \
    "$(_k cp-0), $(_k cp-1), $(_k cp-2)||$(_k worker-0)||control planes cp-0, cp-1, cp-2; workers worker-0"; do
    local cp="${bad%%||*}" rest="${bad#*||}"
    _check_doc "${cp}" "${rest%%||*}" > "${m}"
    run kubeone::_check_inventory "${m}" "${out}" "${pins}"
    assert_failure
    assert_output "[error] kubeone inventory: the host list of ${m} (${rest#*||}) is not the host list of this run (control planes cp-0, cp-1; workers worker-0). lo stops before it changes kubeone.yaml."
  done
  printf 'controlPlane: [unclosed\n' > "${m}"
  run kubeone::_check_inventory "${m}" "${out}" "${pins}"
  assert_failure
  assert_output --partial "[error] kubeone inventory: cannot read the host list of ${m}. lo stops before it changes kubeone.yaml."
}

@test "_check_inventory: each host must have its pin as its key, in a KubeOne manifest" {
  local out pins m="${BATS_TEST_TMPDIR}/check.yaml" worker
  out="$(jq -c '{nodes: [{name: "cp-0", role: "control-plane"}, {name: "worker-0", role: "worker"}]}' <<<'{}')"
  pins='{"cp-0": "K-cp-0", "worker-0": "K-worker-0"}'
  for worker in '{hostname: worker-0}' '{hostname: worker-0, sshHostPublicKey: null}' \
    '{hostname: worker-0, sshHostPublicKey: ""}' '{hostname: worker-0, sshHostPublicKey: "K-cp-0"}' \
    '{hostname: worker-0, sshHostPublicKey: [K-worker-0]}'; do
    _check_doc "$(_k cp-0)" "${worker}" > "${m}"
    run kubeone::_check_inventory "${m}" "${out}" "${pins}"
    assert_failure
    assert_output "[error] kubeone inventory: in ${m}, worker-0 has no key or another key than its pin (sshHostPublicKey). lo stops before it changes kubeone.yaml."
  done
  # Two hosts without their pins are both named.
  _check_doc '{hostname: cp-0}' '{hostname: worker-0}' > "${m}"
  run kubeone::_check_inventory "${m}" "${out}" "${pins}"
  assert_output "[error] kubeone inventory: in ${m}, cp-0, worker-0 has no key or another key than its pin (sshHostPublicKey). lo stops before it changes kubeone.yaml."
  # A manifest with the hosts and the pins, but not a KubeOne manifest (the
  # inventory alone, when the render was gone).
  local doc
  for doc in 'kind: KubeOneCluster' 'apiVersion: kubeone.k8c.io/v1beta2' 'apiVersion: v1
kind: KubeOneCluster' ''; do
    { [[ -z "${doc}" ]] || printf '%s\n' "${doc}"; printf 'controlPlane: {hosts: [%s]}\nstaticWorkers: {hosts: [%s]}\n' "$(_k cp-0)" "$(_k worker-0)"; } > "${m}"
    run kubeone::_check_inventory "${m}" "${out}" "${pins}"
    assert_failure
    assert_output "[error] kubeone inventory: ${m} is not a KubeOne manifest (kind KubeOneCluster, apiVersion kubeone.k8c.io/...). lo stops before it changes kubeone.yaml."
  done
}

@test "a node list that does not read stops the inventory before the pin check" {
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2
  # A jq that fails on each read of the node list (jq -c .nodes, also
  # inline in an argument) and on nothing else.
  jq() {
    [[ "$*" != *"-c .nodes"* ]] || return 5
    command jq "$@"
  }
  run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_failure
  assert_output --partial "[error] kubeone inventory: cannot read the node list of the provider output (jq). No host inventory was written."
  _manifest_unchanged
  unset -f jq
  # The pin check refuses a node list it cannot read, also when it gets one.
  run kubeone::_host_keys_resolve "${MANIFEST}" 'not json'
  assert_failure
  assert_output --partial "[error] kubeone inventory: cannot read the hosts of the run (jq), so lo checks no pin. No host inventory was written."
  run kubeone::_host_keys_resolve "${MANIFEST}" '[]'
  assert_failure
  assert_output --partial "[error] kubeone inventory: cannot read the hosts of the run (jq), so lo checks no pin."
}

@test "an append to a render that another run removed is refused" {
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2
  : > "${MANIFEST}"
  run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_failure
  assert_output --partial "[error] kubeone inventory: the manifest ${MANIFEST} is missing or empty, so lo appends no host inventory to it. Run lo provision again."
  [ ! -s "${MANIFEST}" ]
}

# ── the host key check before a rebuild ──────────────────
# kubeone::host_keys_preflight <spec> <descriptor> <pins>: lo recover runs
# it before its consent and its rebuild, so a run that the inventory would
# refuse for a reason that needs no host stops before the machines are
# reset. It reads the server names in the environment of the inventory
# (kubehz::read_config, kubeone::manifest_env).

# _preflight_env: the spec of the domain and the functions that the
# environment of the inventory needs (libs/kubehz is a stub: a spec that is
# not hosted).
_preflight_env() {
  SPEC="${DOMAIN_DIR}/cluster.lok8s.yaml"
  printf 'kind: KubeOne\nmetadata:\n  name: prod\nspec:\n  provider:\n    name: hetzner\n' > "${SPEC}"
  # shellcheck source=/dev/null
  source "${_PROJECT_ROOT}/.lok8s/utils/oidc.sh"
  # shellcheck source=/dev/null
  source "${_PROJECT_ROOT}/.lok8s/utils/provider.sh"
  kubehz::read_config() { LOK8S_KUBEHZ_HOSTING="${HOSTING_MODE:-}"; }
}

# _preflight: the check of the domain (run: a subshell, so the variables
# that it exports stay there). A test sets the flags as assignments before
# the call.
_preflight() {
  run kubeone::host_keys_preflight "${SPEC}" "${DESCRIPTOR}" "${PINS}"
}

@test "host_keys_preflight: each host with a pin, a --trust-host-key or --accept-new-host-keys passes" {
  _preflight_env
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2
  _preflight
  assert_success
  assert_output ""
  write_host_keys "${PINS}" cp-0=EC1
  LOK8S_TRUST_HOST_KEYS="cp-0=${EC1_FP}
worker-0=${EC2_FP}" _preflight
  assert_success
  assert_output ""
  LOK8S_ACCEPT_NEW_HOST_KEYS=1 _preflight
  assert_success
  # No pin file: each host needs a flag.
  rm -f "${PINS}"
  LOK8S_TRUST_HOST_KEYS="cp-0=${EC1_FP}
worker-0=${EC2_FP}" _preflight
  assert_success
  LOK8S_ACCEPT_NEW_HOST_KEYS=1 _preflight
  assert_success
}

@test "host_keys_preflight: a cluster with no pins and no flag is refused, with the remedies of lo recover" {
  _preflight_env
  rm -f "${PINS}"
  _preflight
  assert_failure
  assert_output "[error] kubeone inventory: no pinned host key for cp-0, worker-0 in ${PINS}. On a running cluster: lo kubeone host-keys capture --domain test.dev. For a host that is not in the cluster: lo recover --trust-host-key cp-0=SHA256:<fingerprint> (the fingerprint from the console of the provider). For the first provision of a new cluster: lo recover --accept-new-host-keys."
  # One host with no pin and no flag is enough.
  write_host_keys "${PINS}" cp-0=EC1
  _preflight
  assert_failure
  assert_output --partial "[error] kubeone inventory: no pinned host key for worker-0 in ${PINS}."
}

@test "host_keys_preflight: a pin that does not parse is refused, also with no --trust-host-key for that host" {
  _preflight_env
  _pins_with cp-0 "ecdsa-sha2-nistp256 ${BAD}"
  _preflight
  assert_failure
  assert_output "[error] kubeone inventory: the key of cp-0 in ${PINS} is not an ECDSA P-256 key that ssh-keygen can read."
  # The inventory refuses the same pin with the same message.
  run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_failure
  assert_output --partial "[error] kubeone inventory: the key of cp-0 in ${PINS} is not an ECDSA P-256 key that ssh-keygen can read."
}

@test "an empty pin is a pin that does not parse, never a host with no pin: the preflight, the inventory and the render" {
  _preflight_env
  _pins_with cp-0 ""
  local want="[error] kubeone inventory: the key of cp-0 in ${PINS} is not \"ecdsa-sha2-nistp256 <base64>\": the first two fields of /etc/ssh/ssh_host_ecdsa_key.pub, without the comment."
  # The check of lo recover, with each flag and with none.
  LOK8S_ACCEPT_NEW_HOST_KEYS=1 _preflight
  assert_failure
  assert_output "${want}"
  LOK8S_TRUST_HOST_KEYS="cp-0=${EC1_FP}" _preflight
  assert_failure
  assert_output "${want}"
  _preflight
  assert_failure
  assert_output "${want}"
  # The inventory stops before it reads a key of a host.
  SCAN[203.0.113.1]="${EC1}"
  LOK8S_ACCEPT_NEW_HOST_KEYS=1 run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_failure
  assert_output --partial "${want}"
  [ ! -s "${KEYSCAN_LOG}" ]
  _manifest_unchanged
  # The render of the pins for a kubeone call names the pin, as Go does.
  local text
  text="$(cat "${SEED}")
controlPlane:
  hosts:
    - publicAddress: \"203.0.113.1\"
      hostname: \"cp-0\""
  run kubeone::_render_pins text "${MANIFEST%/*}" apply
  assert_failure
  assert_output --partial "[error] kubeone inventory: the key of cp-0 in ${PINS} is not \"ecdsa-sha2-nistp256 <base64>\""
  refute_output --partial "no pinned host key"
}

@test "_host_keys_pin: an empty pin is there, a name with no pin is not" {
  run kubeone::_host_keys_pin '{"cp-0": "", "w": "x"}' cp-0
  assert_success
  assert_output ""
  run kubeone::_host_keys_pin '{"cp-0": "", "w": "x"}' w
  assert_success
  assert_output "x"
  run kubeone::_host_keys_pin '{"cp-0": ""}' worker-0
  assert_failure 1
  run kubeone::_host_keys_pin 'not json' cp-0
  assert_failure 2
}

@test "host_keys_preflight: --accept-new-host-keys when each host has a pin is refused" {
  _preflight_env
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2
  LOK8S_ACCEPT_NEW_HOST_KEYS=1 _preflight
  assert_failure
  assert_output "[error] kubeone inventory: --accept-new-host-keys: ${PINS} pins a key for each host, so there is no new host key to accept. Run lo recover without the flag."
}

@test "host_keys_preflight: a descriptor that declares no server is refused" {
  _preflight_env
  local servers
  for servers in '"server": []' '"other": 1'; do
    printf '{ "cluster_name": "prod", %s }\n' "${servers}" > "${DESCRIPTOR}"
    LOK8S_ACCEPT_NEW_HOST_KEYS=1 _preflight
    assert_failure
    assert_output "[error] kubeone inventory: descriptor ${DESCRIPTOR} declares no server[], so lo refuses to build a host inventory from label discovery alone."
  done
}

@test "host_keys_preflight: a --trust-host-key name that is not a server of the descriptor is refused" {
  _preflight_env
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2
  LOK8S_TRUST_HOST_KEYS="wroker-0=${EC2_FP}" _preflight
  assert_failure
  assert_output "[error] kubeone inventory: --trust-host-key names wroker-0, which is not a host of the descriptor."
}

@test "host_keys_preflight: a descriptor that declares a name twice is refused, also with no --trust-host-key" {
  _preflight_env
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2
  jq '.server += [{"name": "worker-0"}]' "${DESCRIPTOR}" > "${DESCRIPTOR}.new" && mv "${DESCRIPTOR}.new" "${DESCRIPTOR}"
  _preflight
  assert_failure
  assert_output "[error] kubeone inventory: the descriptor declares worker-0 twice, so lo cannot tell which host has which pin. Give each server its own name."
}

@test "host_keys_preflight: a pin file that does not read is refused" {
  _preflight_env
  printf 'apiVersion: lok8s.dev/v1alpha1\nkind: HostKeys\nhosts:\n  "cp-0": "a"\n  "cp-0": "b"\n' > "${PINS}"
  _preflight
  assert_failure
  assert_output --partial "is not a HostKeys file: line 5: the host cp-0 appears twice."
}

@test "host_keys_preflight: a fingerprint of a pinned host with another key is refused" {
  _preflight_env
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2
  LOK8S_TRUST_HOST_KEYS="cp-0=${EC2_FP}" _preflight
  assert_failure
  assert_output "[error] kubeone inventory: --trust-host-key cp-0=${EC2_FP}: ${PINS} pins another key for cp-0 (${EC1_FP}). lo does not replace a pin. If the host was rebuilt, remove its line from ${PINS} first."
}

@test "host_keys_preflight: a descriptor that is neither JSON nor YAML is refused" {
  _preflight_env
  printf '{ not: [json\n' > "${DESCRIPTOR}"
  _preflight
  assert_failure
  assert_output --partial "is neither valid JSON nor valid YAML"
}

@test "host_keys_preflight: the server names expand as in the inventory, with the name of the spec, not an inherited CLUSTER_NAME" {
  _preflight_env
  # shellcheck disable=SC2016 # the descriptor holds ${CLUSTER_NAME} as text
  printf '{ "cluster_name": "x", "server": [ { "name": "${CLUSTER_NAME}-0" }, { "name": "${CLUSTER_NAME}-w" } ] }\n' > "${DESCRIPTOR}"
  # Without the environment of the inventory, the inherited value wins.
  CLUSTER_NAME=cp run kubeone::declared_hosts "${DESCRIPTOR}"
  assert_output '["cp-0","cp-w"]'
  # The check reads the names of the spec (metadata.name prod), as
  # kubeone::generate_config exports them before the inventory.
  write_host_keys "${PINS}" prod-0=EC1 prod-w=EC2
  CLUSTER_NAME=cp _preflight
  assert_success
  CLUSTER_NAME=cp LOK8S_TRUST_HOST_KEYS="cp-0=${EC1_FP}" _preflight
  assert_failure
  assert_output "[error] kubeone inventory: --trust-host-key names cp-0, which is not a host of the descriptor."
}

@test "names that the inventory expands otherwise than the check of lo recover stop the inventory before any key or write" {
  _preflight_env
  # shellcheck disable=SC2016 # the descriptor holds ${SSH_USER} as text
  printf '{ "cluster_name": "x", "server": [ { "name": "${SSH_USER}-0" }, { "name": "${SSH_USER}-w" } ] }\n' > "${DESCRIPTOR}"
  write_host_keys "${PINS}" cp-0=EC1 cp-w=EC2
  # The check before the rebuild: the provider output gives the ssh user
  # cp (kubeone::extract_vars reads it), so the names are cp-0 and cp-w.
  _PO_JSON="$(jq -c '.access[0].user = "cp"' <<<"${_PO_JSON}")"
  PROVIDER_CONFIG_FILE="${DESCRIPTOR}" _preflight
  assert_success
  # The inventory after the rebuild: the provider output changed (user
  # prod, so prod-0 and prod-w), with no pin for those names.
  _PO_JSON="$(jq -c '.access[0].user = "prod" | .nodes[0].name = "prod-0" | .nodes[1].name = "prod-w"' <<<"${_PO_JSON}")"
  SCAN[203.0.113.1]="${EC1}"
  SCAN[203.0.113.2]="${EC2}"
  SSH_USER=prod run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_failure
  assert_output --partial "[error] kubeone inventory: no pinned host key for prod-0, prod-w in ${PINS}."
  [ ! -s "${KEYSCAN_LOG}" ]
  _manifest_unchanged
  # A --trust-host-key name of the check is no host of the inventory.
  SSH_USER=prod LOK8S_TRUST_HOST_KEYS="cp-0=${EC1_FP}" run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_failure
  assert_output --partial "[error] kubeone inventory: --trust-host-key names cp-0, which is not a host of the descriptor."
  _manifest_unchanged
}

@test "host_keys_preflight: a read of the server names that fails stops the check" {
  _preflight_env
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2
  jq() {
    [[ "$*" != "-r .[]" ]] || return 5
    command jq "$@"
  }
  _preflight
  assert_failure
  assert_output "[error] kubeone inventory: cannot read the server names of the descriptor ${DESCRIPTOR} (jq)."
  LOK8S_ACCEPT_NEW_HOST_KEYS=1 _preflight
  assert_failure
  assert_output "[error] kubeone inventory: cannot read the server names of the descriptor ${DESCRIPTOR} (jq)."
}

@test "host_keys_preflight: an expansion of the descriptor that fails stops the check, also when it printed a part that parses" {
  _preflight_env
  write_host_keys "${PINS}" cp-0=EC1
  # An envsubst that prints the descriptor without worker-0 and fails.
  envsubst() {
    printf '{ "cluster_name": "prod", "server": [ { "name": "cp-0" } ] }\n'
    return 1
  }
  _preflight
  assert_failure
  assert_output "[error] kubeone inventory: cannot expand the variables of the descriptor ${DESCRIPTOR} (envsubst). Check the file, then run again."
}

@test "host_keys_preflight: a server with no name, an empty name or a name that is not a server name stops the check" {
  _preflight_env
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2
  local server
  for server in '{ "#cloud.root": "true" }' '{ "name": "" }' '{ "name": null }' '{ "name": 7 }' '{ "name": "a b" }' '{ "name": "w\nx" }'; do
    printf '{ "cluster_name": "prod", "server": [ { "name": "cp-0" }, { "name": "worker-0" }, %s ] }\n' "${server}" > "${DESCRIPTOR}"
    _preflight
    assert_failure
    assert_output "[error] kubeone inventory: a server of the descriptor ${DESCRIPTOR} has no name, or a name that is not a server name (letters, digits, '.', '_' and '-'), so it cannot have a pin."
  done
  # The capture reads the names with no such check (the Go bridge).
  run kubeone::declared_hosts "${DESCRIPTOR}"
  assert_success
}

@test "host_keys_preflight: a server name with a line end at its end stops the check, in the descriptor and out of JSON" {
  _preflight_env
  write_host_keys "${PINS}" cp-0=EC1
  printf '{"server":[{"name":"cp-0\\n"}]}\n' > "${DESCRIPTOR}"
  _preflight
  assert_failure
  assert_output "[error] kubeone inventory: a server of the descriptor ${DESCRIPTOR} has no name, or a name that is not a server name (letters, digits, '.', '_' and '-'), so it cannot have a pin."
  # The names out of JSON: the same name, past the read of the descriptor.
  kubeone::_declared_names() { printf '%s\n' '["cp-0\n"]'; }
  _preflight
  assert_failure
  assert_output "[error] kubeone inventory: cannot read the server names of the descriptor ${DESCRIPTOR} (jq)."
}

@test "host_keys_preflight: the names leave JSON checked: an empty last name or a short array stops the check" {
  _preflight_env
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2
  local names
  for names in '["cp-0",""]' '["cp-0","worker-0",""]' '["cp-0",7]' '["cp-0","a\nb"]'; do
    NAMES_JSON="${names}"
    kubeone::_declared_names() { printf '%s\n' "${NAMES_JSON}"; }
    _preflight
    assert_failure
    assert_output "[error] kubeone inventory: cannot read the server names of the descriptor ${DESCRIPTOR} (jq)."
  done
}

@test "host_keys_preflight: a hosted cluster has no inventory and passes" {
  _preflight_env
  rm -f "${PINS}"
  HOSTING_MODE=hosted _preflight
  assert_success
  assert_output ""
  HOSTING_MODE= _preflight
  assert_failure
}

# ── the lock of the pin file ─────────────────────────────

@test "provider output that lists a host twice stops the run before any read of a key" {
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2
  _PO_JSON="$(jq -c '.nodes += [.nodes[1] | .public_ip = "203.0.113.3"]' <<<"${_PO_JSON}")"
  LOK8S_ACCEPT_NEW_HOST_KEYS=1 run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_failure
  assert_output --partial "kubeone inventory: the provider output lists worker-0 twice (two machines with one server name), so lo cannot tell which host has which pin."
  [ ! -s "${KEYSCAN_LOG}" ]
  _manifest_unchanged
}

@test "a descriptor that declares a host twice stops the run, also when the provider output lists it once" {
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2
  jq '.server += [{"name": "worker-0"}]' "${DESCRIPTOR}" > "${DESCRIPTOR}.new" && mv "${DESCRIPTOR}.new" "${DESCRIPTOR}"
  run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_failure
  assert_output --partial "kubeone inventory: the descriptor declares worker-0 twice, so lo cannot tell which host has which pin. Give each server its own name."
  [ ! -s "${KEYSCAN_LOG}" ]
  _manifest_unchanged
}

@test "a retired pin that does not parse stays as it is when the run records a new pin (one rule with the Go capture)" {
  jq -n --arg a "ecdsa-sha2-nistp256 ${EC1}" --arg r "ecdsa-sha2-nistp256 ${BAD}" '{"cp-0": $a, "retired-1": $r}' > "${BATS_TEST_TMPDIR}/pins.json"
  kubeone::_host_keys_text "$(cat "${BATS_TEST_TMPDIR}/pins.json")" > "${PINS}"
  SCAN[203.0.113.2]="${EC2}"
  LOK8S_TRUST_HOST_KEYS="worker-0=${EC2_FP}" run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_success
  run kubeone::_host_keys_read "${PINS}"
  assert_output "$(jq -c -n --arg a "ecdsa-sha2-nistp256 ${EC1}" --arg r "ecdsa-sha2-nistp256 ${BAD}" --arg w "ecdsa-sha2-nistp256 ${EC2}" '{"cp-0": $a, "retired-1": $r, "worker-0": $w}')"
}

@test "the lock wait: 0 is flock -n (Homebrew's flock refuses -w 0), a positive wait is -w" {
  write_host_keys "${PINS}" cp-0=EC1
  SCAN[203.0.113.2]="${EC2}"
  # A flock that logs its argv and takes the lock.
  local stub="${BATS_TEST_TMPDIR}/flockbin"
  mkdir -p "${stub}"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s"\n' "${BATS_TEST_TMPDIR}/flock.log" > "${stub}/flock"
  chmod +x "${stub}/flock"
  local wait want
  for wait in 0 5; do
    : > "${BATS_TEST_TMPDIR}/flock.log"
    write_host_keys "${PINS}" cp-0=EC1
    hash -r
    PATH="${stub}:${PATH}" LO_HOST_KEYS_LOCK_WAIT="${wait}" LOK8S_TRUST_HOST_KEYS="worker-0=${EC2_FP}" run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
    assert_success
    want="-w 5 -E 99 9"
    [[ "${wait}" != 0 ]] || want="-n -E 99 9"
    run cat "${BATS_TEST_TMPDIR}/flock.log"
    assert_output "${want}"
  done
  hash -r
}

@test "a pin that another run writes during the key read stays, and the new pin is added" {
  command -v flock >/dev/null 2>&1 || skip "flock required"
  write_host_keys "${PINS}" cp-0=EC1
  SCAN[203.0.113.2]="${EC2}"
  # Another run (lo kubeone host-keys capture) pins other-1 while this run
  # reads the key of worker-0.
  eval "$(declare -f ssh-keyscan | sed '1s/^ssh-keyscan/_scan_first/')"
  ssh-keyscan() { write_host_keys "${PINS}" cp-0=EC1 other-1=EC3; _scan_first "$@"; }
  LOK8S_TRUST_HOST_KEYS="worker-0=${EC2_FP}" run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_success
  run kubeone::_host_keys_read "${PINS}"
  assert_output "$(jq -c -n --arg a "ecdsa-sha2-nistp256 ${EC1}" --arg b "ecdsa-sha2-nistp256 ${EC2}" --arg c "ecdsa-sha2-nistp256 ${EC3}" '{"cp-0": $a, "other-1": $c, "worker-0": $b}')"
}

@test "a host that another run pins with another key during the key read stops the write" {
  command -v flock >/dev/null 2>&1 || skip "flock required"
  write_host_keys "${PINS}" cp-0=EC1
  SCAN[203.0.113.2]="${EC2}"
  eval "$(declare -f ssh-keyscan | sed '1s/^ssh-keyscan/_scan_first/')"
  ssh-keyscan() { write_host_keys "${PINS}" cp-0=EC1 worker-0=EC3; _scan_first "$@"; }
  LOK8S_TRUST_HOST_KEYS="worker-0=${EC2_FP}" run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_failure
  assert_output --partial "kubeone inventory: another lo run pinned another key for worker-0 in ${PINS} after this run read the file. lo does not replace a pin, and wrote nothing."
  refute_output --partial "kubeone inventory: worker-0 ${EC2_FP}"
  run kubeone::_host_keys_read "${PINS}"
  assert_output "$(jq -c -n --arg a "ecdsa-sha2-nistp256 ${EC1}" --arg c "ecdsa-sha2-nistp256 ${EC3}" '{"cp-0": $a, "worker-0": $c}')"
  _manifest_unchanged
}

@test "a lock that another run holds stops the write, and the run writes when the lock is free" {
  command -v flock >/dev/null 2>&1 || skip "flock required"
  write_host_keys "${PINS}" cp-0=EC1
  cp "${PINS}" "${BATS_TEST_TMPDIR}/pins.before"
  SCAN[203.0.113.2]="${EC2}"
  local hold
  exec {hold}>>"${DOMAIN_DIR}/.host-keys.lock"
  flock -n "${hold}"
  LO_HOST_KEYS_LOCK_WAIT=0 LOK8S_TRUST_HOST_KEYS="worker-0=${EC2_FP}" run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  exec {hold}>&-
  assert_failure
  assert_output --partial "kubeone inventory: another lo run holds ${DOMAIN_DIR}/.host-keys.lock, the lock of ${PINS}: when it ends, run again. lo wrote nothing."
  cmp "${PINS}" "${BATS_TEST_TMPDIR}/pins.before"
  _manifest_unchanged
  LO_HOST_KEYS_LOCK_WAIT=0 LOK8S_TRUST_HOST_KEYS="worker-0=${EC2_FP}" run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_success
  diff "${PINS}" "${_PROJECT_ROOT}/internal/driver/kubeone/testdata/host-keys.golden.yaml"
}

@test "without flock, or with a lock path that is not a regular file, lo writes no pin" {
  write_host_keys "${PINS}" cp-0=EC1
  cp "${PINS}" "${BATS_TEST_TMPDIR}/pins.before"
  SCAN[203.0.113.2]="${EC2}"
  hash -p /nonexistent/flock flock
  LOK8S_TRUST_HOST_KEYS="worker-0=${EC2_FP}" run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  hash -d flock
  assert_failure
  assert_output --partial "kubeone inventory: lo locks ${DOMAIN_DIR}/.host-keys.lock before it writes ${PINS}, and flock is not installed (the package util-linux on Linux, the formula flock of Homebrew on macOS). lo wrote nothing."
  cmp "${PINS}" "${BATS_TEST_TMPDIR}/pins.before"
  _manifest_unchanged
  command -v flock >/dev/null 2>&1 || skip "flock required"
  ln -s "${BATS_TEST_TMPDIR}/elsewhere" "${DOMAIN_DIR}/.host-keys.lock"
  LOK8S_TRUST_HOST_KEYS="worker-0=${EC2_FP}" run _append_inventory "${DESCRIPTOR}" "${MANIFEST}"
  assert_failure
  assert_output --partial "kubeone inventory: ${DOMAIN_DIR}/.host-keys.lock is not a regular file (a link, a directory, a FIFO, a socket or a device)."
  [ ! -e "${BATS_TEST_TMPDIR}/elsewhere" ]
  cmp "${PINS}" "${BATS_TEST_TMPDIR}/pins.before"
}

# ── kubeone::_clean_reinstalled_workers ──────────────────

_clean_setup() {
  cat > "${MANIFEST}" <<YAML
controlPlane:
  hosts:
    - publicAddress: "203.0.113.1"
      sshPort: 22
      sshPrivateKeyFile: "${SSH_KEY}"
      sshHostPublicKey: "${EC1}"
      hostname: "cp-0"
staticWorkers:
  hosts:
    - publicAddress: "203.0.113.2"
      sshPort: 2222
      sshPrivateKeyFile: "${SSH_KEY}"
      sshHostPublicKey: "${EC2}"
      hostname: "worker-0"
YAML
  write_host_keys "${PINS}" cp-0=EC1 worker-0=EC2
  SSH_LOG="${BATS_TEST_TMPDIR}/ssh.log"
  KH_LOG="${BATS_TEST_TMPDIR}/known_hosts.log"
  : > "${SSH_LOG}"
  : > "${KH_LOG}"
  TMPD="${BATS_TEST_TMPDIR}/tmpdir"
  mkdir -p "${TMPD}"
  # ssh: log the argv and the known_hosts file it got; a host in
  # SSH_BAD_KEY fails the host key check as ssh does; the worker is
  # reinstalled and its Node is NotReady.
  ssh() {
    printf '%s\n' "$*" >> "${SSH_LOG}"
    local a kh="" host=""
    for a in "$@"; do
      [[ "${a}" != UserKnownHostsFile=* ]] || kh="${a#UserKnownHostsFile=}"
      [[ "${a}" != root@* ]] || host="${a#root@}"
    done
    [[ -z "${kh}" ]] || cat "${kh}" >> "${KH_LOG}"
    if [[ " ${SSH_BAD_KEY:-} " == *" ${host} "* ]]; then
      echo "Host key for ${host} has changed and you have requested strict checking." >&2
      echo "Host key verification failed." >&2
      return 255
    fi
    # SSH_GET and SSH_DELETE: notfound is a Node that is not there (kubectl
    # exits 0 with --ignore-not-found, else 1 with NotFound), fail is an
    # error, and mixed is a warning that holds NotFound before an error;
    # SSH_PROBE=unreachable: the worker probe cannot connect.
    case "${!#}" in
      *"kubelet.conf"*)
        if [[ "${SSH_PROBE:-}" == unreachable ]]; then
          echo "ssh: connect to host ${host} port 2222: Connection refused" >&2
          return 255
        fi ;;
      *"get node"*)
        case "${SSH_GET:-}" in
          notfound)
            [[ "${!#}" == *" --ignore-not-found "* ]] && return 0
            echo 'Error from server (NotFound): nodes "worker-0" not found' >&2; return 1 ;;
          fail) echo 'error: You must be logged in to the server (Unauthorized)' >&2; return 1 ;;
          mixed)
            echo 'E1222 memcache.go:265] couldn'"'"'t get resource list for metrics.k8s.io/v1beta1: the server could not find the requested resource (NotFound)' >&2
            echo 'error: You must be logged in to the server (Unauthorized)' >&2; return 1 ;;
        esac
        echo "False" ;;
      *"delete node"*)
        case "${SSH_DELETE:-}" in
          notfound)
            [[ "${!#}" == *" --ignore-not-found "* ]] && return 0
            echo 'Error from server (NotFound): nodes "worker-0" not found' >&2; return 1 ;;
          fail) echo 'Error from server (Forbidden): nodes "worker-0" is forbidden' >&2; return 1 ;;
          mixed)
            echo 'Warning: the server could not find the requested resource (NotFound) in its discovery' >&2
            echo 'Error from server (Forbidden): nodes "worker-0" is forbidden' >&2; return 1 ;;
        esac ;;
    esac
    return 0
  }
}

# Every ssh call of the cleanup checks the host key against the pins.
_assert_strict_sessions() {
  local line n=0
  while IFS= read -r line; do
    n=$(( n + 1 ))
    [[ "${line}" == "-F none "* ]] || { echo "ssh call that reads an ssh_config: ${line}" >&2; return 1; }
    for opt in ForwardAgent=no StrictHostKeyChecking=yes "UserKnownHostsFile=${TMPD}/lok8s-known-hosts." GlobalKnownHostsFile=/dev/null \
               HostKeyAlgorithms=ecdsa-sha2-nistp256 VerifyHostKeyDNS=no UpdateHostKeys=no ControlMaster=no ControlPath=none \
               NoHostAuthenticationForLocalhost=no; do
      [[ "${line}" == *"-o ${opt}"* ]] || { echo "ssh call without ${opt}: ${line}" >&2; return 1; }
    done
    [[ "${line}" != *StrictHostKeyChecking=no* && "${line}" != *UserKnownHostsFile=/dev/null* ]] || { echo "unchecked ssh call: ${line}" >&2; return 1; }
  done < "${SSH_LOG}"
  (( n > 0 )) || { echo "no ssh call" >&2; return 1; }
}

@test "_clean_reinstalled_workers: each session uses the pins of the run, and the known_hosts file is gone after it" {
  _clean_setup
  TMPDIR="${TMPD}" run kubeone::_clean_reinstalled_workers "${MANIFEST%/*}"
  assert_success
  assert_output --partial "kubeone: worker-0 reinstalled (no kubelet) but a stale False-Ready node exists"
  _assert_strict_sessions
  run grep -c -- "-p 2222 root@203.0.113.2 test ! -e /etc/kubernetes/kubelet.conf" "${SSH_LOG}"
  assert_output "1"
  run grep -c "delete node worker-0" "${SSH_LOG}"
  assert_output "1"
  run sort -u "${KH_LOG}"
  assert_output "203.0.113.1 ecdsa-sha2-nistp256 ${EC1}
[203.0.113.2]:2222 ecdsa-sha2-nistp256 ${EC2}"
  run find "${TMPD}" -mindepth 1
  assert_output ""
}

@test "_clean_reinstalled_workers: a worker with another key keeps its Node, and the run stops with the refresh step" {
  _clean_setup
  SSH_BAD_KEY="203.0.113.2" TMPDIR="${TMPD}" run kubeone::_clean_reinstalled_workers "${MANIFEST%/*}"
  assert_failure
  assert_output --partial "kubeone: worker-0 (203.0.113.2) does not show its pinned host key in ${PINS}, so its Node object stays."
  assert_output --partial "run lo provision --trust-host-key worker-0=SHA256:<fingerprint>"
  _assert_strict_sessions
  run grep -c "delete node" "${SSH_LOG}"
  assert_output "0"
  run find "${TMPD}" -mindepth 1
  assert_output ""
}

@test "_clean_reinstalled_workers: a control plane with another key stops before any worker" {
  _clean_setup
  SSH_BAD_KEY="203.0.113.1" TMPDIR="${TMPD}" run kubeone::_clean_reinstalled_workers "${MANIFEST%/*}"
  assert_failure
  assert_output --partial "kubeone: the control plane cp-0 (203.0.113.1) does not show its pinned host key in ${PINS}, so lo removes no stale worker node."
  run wc -l < "${SSH_LOG}"
  assert_output "1"
  run find "${TMPD}" -mindepth 1
  assert_output ""
}

@test "_clean_reinstalled_workers: the sessions trust the pins of host-keys.yaml, not the pins of kubeone.yaml" {
  _clean_setup
  # kubeone.yaml has stale pins (EC3 for both hosts, as after lo kubeone
  # host-keys forget and a new capture); host-keys.yaml counts.
  yq -i ".controlPlane.hosts[0].sshHostPublicKey = \"${EC3}\" | .staticWorkers.hosts[0].sshHostPublicKey = \"${EC3}\"" "${MANIFEST}"
  TMPDIR="${TMPD}" run kubeone::_clean_reinstalled_workers "${MANIFEST%/*}"
  assert_success
  _assert_strict_sessions
  run sort -u "${KH_LOG}"
  assert_output "203.0.113.1 ecdsa-sha2-nistp256 ${EC1}
[203.0.113.2]:2222 ecdsa-sha2-nistp256 ${EC2}"
}

@test "_clean_reinstalled_workers: a host with no pin in host-keys.yaml stops it before any ssh call" {
  _clean_setup
  write_host_keys "${PINS}" cp-0=EC1
  TMPDIR="${TMPD}" run kubeone::_clean_reinstalled_workers "${MANIFEST%/*}"
  assert_failure
  assert_output --partial "kubeone: no pinned host key for worker-0 in ${PINS}, so lo runs no kubeone apply."
  [ ! -s "${SSH_LOG}" ]
  run find "${TMPD}" -mindepth 1
  assert_output ""
}

@test "kubeone::apply: a cleanup that fails stops the apply before the Robot naming and the addon render" {
  STEPS="${BATS_TEST_TMPDIR}/steps.log"
  : > "${STEPS}"
  kubeone::_clean_reinstalled_workers() { echo clean >> "${STEPS}"; return 1; }
  kubeone::_name_robot_workers() { echo name >> "${STEPS}"; }
  kubeone::render_addons() { echo render >> "${STEPS}"; }
  kubeone() { echo kubeone >> "${STEPS}"; }
  run kubeone::apply "${MANIFEST%/*}"
  assert_failure
  run cat "${STEPS}"
  assert_output "clean"
}

@test "_clean_reinstalled_workers: a Node that is not there is nothing to clean: the read and the delete run with --ignore-not-found" {
  _clean_setup
  SSH_GET=notfound TMPDIR="${TMPD}" run kubeone::_clean_reinstalled_workers "${MANIFEST%/*}"
  assert_success
  assert_output ""
  run grep -c " get node worker-0 --ignore-not-found -o jsonpath=" "${SSH_LOG}"
  assert_output "1"
  run grep -c "delete node" "${SSH_LOG}"
  assert_output "0"
  : > "${SSH_LOG}"
  SSH_DELETE=notfound TMPDIR="${TMPD}" run kubeone::_clean_reinstalled_workers "${MANIFEST%/*}"
  assert_success
  run grep -c " delete node worker-0 --ignore-not-found --timeout=20s" "${SSH_LOG}"
  assert_output "1"
}

@test "_clean_reinstalled_workers: a NotFound in a warning next to an error does not hide the error" {
  _clean_setup
  SSH_GET=mixed TMPDIR="${TMPD}" run kubeone::_clean_reinstalled_workers "${MANIFEST%/*}"
  assert_failure
  assert_output --partial "[error] kubeone: cannot read the Node worker-0 on the control plane cp-0 (203.0.113.1): ssh or kubectl exited 1"
  assert_output --partial "  error: You must be logged in to the server (Unauthorized)"
  run grep -c "delete node" "${SSH_LOG}"
  assert_output "0"
  SSH_DELETE=mixed TMPDIR="${TMPD}" run kubeone::_clean_reinstalled_workers "${MANIFEST%/*}"
  assert_failure
  assert_output --partial "[error] kubeone: cannot delete the stale Node worker-0 on the control plane cp-0 (203.0.113.1): ssh or kubectl exited 1. kubeone apply would stop on it."
  assert_output --partial "  Error from server (Forbidden): nodes \"worker-0\" is forbidden"
}

@test "_clean_reinstalled_workers: a worker that ssh cannot reach gets a warning, and the cleanup goes on" {
  _clean_setup
  SSH_PROBE=unreachable TMPDIR="${TMPD}" run kubeone::_clean_reinstalled_workers "${MANIFEST%/*}"
  assert_success
  assert_output --partial "[warn] kubeone: lo could not tell whether worker-0 (203.0.113.2) was reinstalled (ssh exited 255), so a stale Node object of it may stay."
  run grep -c -E "get node|delete node" "${SSH_LOG}"
  assert_output "0"
}

@test "_clean_reinstalled_workers: a read of the Node or a delete that fails stops it with the message of kubectl" {
  _clean_setup
  SSH_GET=fail TMPDIR="${TMPD}" run kubeone::_clean_reinstalled_workers "${MANIFEST%/*}"
  assert_failure
  assert_output --partial "[error] kubeone: cannot read the Node worker-0 on the control plane cp-0 (203.0.113.1): ssh or kubectl exited 1, so lo does not know whether its stale Node object must go. Its message:"
  assert_output --partial "  error: You must be logged in to the server (Unauthorized)"
  run grep -c "delete node" "${SSH_LOG}"
  assert_output "0"
  SSH_DELETE=fail TMPDIR="${TMPD}" run kubeone::_clean_reinstalled_workers "${MANIFEST%/*}"
  assert_failure
  assert_output --partial "[error] kubeone: cannot delete the stale Node worker-0 on the control plane cp-0 (203.0.113.1): ssh or kubectl exited 1. kubeone apply would stop on it."
  assert_output --partial "  Error from server (Forbidden): nodes \"worker-0\" is forbidden"
  run find "${TMPD}" -mindepth 1
  assert_output ""
}

@test "kubeone::apply: a failed read or delete of a stale Node stops the pre-apply sequence before the Robot naming" {
  _clean_setup
  STEPS="${BATS_TEST_TMPDIR}/steps.log"
  kubeone::_name_robot_workers() { echo name >> "${STEPS}"; }
  kubeone::render_addons() { echo render >> "${STEPS}"; }
  kubeone() { echo kubeone >> "${STEPS}"; }
  local knob diag deletes
  for knob in SSH_GET SSH_DELETE; do
    : > "${STEPS}"
    : > "${SSH_LOG}"
    case "${knob}" in
      SSH_GET) diag="[error] kubeone: cannot read the Node worker-0 on the control plane cp-0 (203.0.113.1): ssh or kubectl exited 1" deletes=0 ;;
      SSH_DELETE) diag="[error] kubeone: cannot delete the stale Node worker-0 on the control plane cp-0 (203.0.113.1): ssh or kubectl exited 1" deletes=1 ;;
    esac
    export "${knob}=fail"
    TMPDIR="${TMPD}" run kubeone::apply "${MANIFEST%/*}"
    unset "${knob}"
    assert_failure
    assert_output --partial "${diag}"
    [ ! -s "${STEPS}" ] || { echo "a step ran after the failed cleanup:" >&2; cat "${STEPS}" >&2; return 1; }
    run grep -c " get node worker-0 --ignore-not-found " "${SSH_LOG}"
    assert_output "1"
    run grep -c " delete node worker-0 --ignore-not-found " "${SSH_LOG}"
    assert_output "${deletes}"
  done
}

@test "_clean_reinstalled_workers: a TMPDIR that ssh would read as config syntax is refused" {
  _clean_setup
  mkdir -p "${BATS_TEST_TMPDIR}/odd dir"
  TMPDIR="${BATS_TEST_TMPDIR}/odd dir" run kubeone::_clean_reinstalled_workers "${MANIFEST%/*}"
  assert_failure
  assert_output --partial "has a character that ssh reads as config syntax"
  [ ! -s "${SSH_LOG}" ]
  run find "${BATS_TEST_TMPDIR}/odd dir" -mindepth 1
  assert_output ""
}

# ── the entrypoints ──────────────────────────────────────

@test "provision::trust_host_keys checks each value and each name once" {
  # shellcheck source=/dev/null
  source "${_PROJECT_ROOT}/.lok8s/libs/provision"
  run provision::trust_host_keys "cp-0=${EC1_FP}" "worker-0=${EC2_FP}"
  assert_success
  assert_output "cp-0=${EC1_FP}
worker-0=${EC2_FP}"
  run provision::trust_host_keys
  assert_success
  assert_output ""
  local bad
  for bad in "cp-0" "cp-0=${EC1_FP#SHA256:}" "cp-0=SHA256:short" "../cp=${EC1_FP}" "cp-0=${EC1_FP} " "-x=${EC1_FP}"; do
    run provision::trust_host_keys "${bad}"
    assert_failure
    assert_output "[error] --trust-host-key takes <name>=SHA256:<fingerprint>: the server name of a host of the descriptor, and the SHA256 fingerprint of its ECDSA host key (SHA256: and 43 base64 characters, as ssh-keygen -l prints it)."
  done
  run provision::trust_host_keys "cp-0=${EC1_FP}" "cp-0=${EC2_FP}"
  assert_failure
  assert_output "[error] --trust-host-key names cp-0 twice."
}

@test "the entrypoint unsets both opt-out names before it loads anything" {
  local unset_line import_line
  unset_line=$(grep -n '^unset LOK8S_TRUST_HOST_KEYS LOK8S_ACCEPT_NEW_HOST_KEYS$' "${_PROJECT_ROOT}/.lok8s/lo" | cut -d: -f1)
  import_line=$(grep -n '^import ' "${_PROJECT_ROOT}/.lok8s/lo" | head -1 | cut -d: -f1)
  [[ -n "${unset_line}" && -n "${import_line}" ]] && (( unset_line < import_line ))
}
