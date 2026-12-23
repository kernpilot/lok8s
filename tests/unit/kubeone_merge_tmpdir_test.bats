#!/usr/bin/env bats
# kubeone_merge_tmpdir_test.bats — the merges into the rendered KubeOne
# manifest (drivers/kubeone/config, kubeone::_yq_edit) leave no copy of the
# manifest behind, and a trace of the registry merge shows no credential.
#
# Some yq releases (v4.54.1 is one) write `yq -i` through a temp file in
# TMPDIR and keep it when the last write fails: a copy of the manifest, and
# after the registry merge that copy holds the registry credentials. yq
# v4.54.3 puts its temp file beside the target (.yq-inplace-*) and refuses
# a read-only target before it makes one. Each failed-write case points
# TMPDIR at a fresh directory and requires it to be empty after the call,
# and the directory of the manifest to hold only the expected files, so a
# leftover of either kind fails the case. The control case shows which of
# the two the yq on PATH does. The audit-log merge has the same case in
# kubeone_audit_log_test.bats.
#
# The credentials are fixtures. No case prints the content of a file or a
# trace: a leftover is shown by its name and mode only, and a credential
# check prints no value. Uses the real yq provided by `argsh test`.

setup() {
  load "../test_helper"
  setup_tmpdir

  import() { :; }
  export -f import

  if ! command -v yq &>/dev/null; then skip "yq not available"; fi
  # A read-only file in a read-only directory makes the write fail. Root
  # writes it anyway.
  [[ "$(id -u)" != 0 ]] || skip "root writes a read-only file"

  provider::detect() { echo "hetzner"; }
  export -f provider::detect
  source "${_PROJECT_ROOT}/.lok8s/utils/template.sh"
  source "${_PROJECT_ROOT}/.lok8s/utils/oidc.sh"
  source "${_PROJECT_ROOT}/.lok8s/drivers/kubeone/config"

  TMPD="${BATS_TEST_TMPDIR}/tmpdir"
  RO="${BATS_TEST_TMPDIR}/ro"
  RW="${BATS_TEST_TMPDIR}/rw"
  M="${RO}/m.yaml"
  mkdir -p "${TMPD}" "${RO}" "${RW}"
  printf 'features: {}\n' > "${M}"
  printf 'features: {}\n' > "${RW}/m.yaml"

  export LOK8S_SPEC_OIDC_ISSUER="https://id.example.com"
  export LOK8S_SPEC_OIDC_CLIENTID="kubectl"
  export LOK8S_SPEC_OIDC_USERNAMECLAIM="sub"
  export LOK8S_SPEC_OIDC_USERNAMEPREFIX="oidc:"
  export LOK8S_SPEC_OIDC_GROUPSCLAIM="groups"
  export LOK8S_SPEC_OIDC_GROUPSPREFIX="oidc:"
}

teardown() {
  # A failed case can stop before it gives the write access back.
  [[ ! -d "${RO:-}" ]] || chmod -R u+w "${RO}"
  teardown_tmpdir
}

# _read_only: the manifest and its directory can no longer be written.
_read_only() {
  chmod 400 "${M}"
  chmod 500 "${RO}"
}

# _writable: give the write access back (before the assertions, so that
# teardown can remove the directory).
_writable() {
  chmod 700 "${RO}"
  chmod 600 "${M}"
}

# _assert_tmpdir_empty: nothing is left in the fresh TMPDIR of the case.
_assert_tmpdir_empty() {
  local left
  left=$(find "${TMPD}" -mindepth 1 -printf '%P (mode %m)\n')
  [ -z "${left}" ] || { echo "left in TMPDIR: ${left}" >&2; return 1; }
}

# _assert_only <dir> <entry>...: the directory holds exactly these entries
# (paths relative to it). Only the names are shown.
_assert_only() {
  local dir="${1}" want got
  shift
  want=$(printf '%s\n' "$@" | sort)
  got=$(find "${dir}" -mindepth 1 -printf '%P\n' | sort)
  [ "${got}" = "${want}" ] || { echo "entries of ${dir}: ${got//$'\n'/ } (want: ${want//$'\n'/ })" >&2; return 1; }
}

# _fake_yq <dir> <script body>: a yq on PATH in front of the real one.
_fake_yq() {
  local dir="${1}" real; real=$(command -v yq)
  mkdir -p "${dir}"
  printf '#!/usr/bin/env bash\nREAL_YQ=%q\n%s\n' "${real}" "${2}" > "${dir}/yq"
  chmod +x "${dir}/yq"
}

# _registry_fixture <n>: a per-domain store with the fixture credentials
# fixture-user-<i> and fixture-password-<i> for the hosts
# registry<i>.example.com, and the cluster spec CY that names them.
_registry_fixture() {
  local n="${1}" i store="${PATH_CLUSTERS}/ko.cloud/secrets"
  export DOMAIN_NAME="ko.cloud"
  CY="${PATH_CLUSTERS}/ko.cloud/cluster.lok8s.yaml"
  mkdir -p "${store}"
  printf '%s\n' 'apiVersion: cluster.lok8s.dev/v1beta1' 'kind: KubeOne' 'metadata:' '  name: ko-test' \
    'spec:' '  registries:' > "${CY}"
  for (( i = 1; i <= n; i++ )); do
    printf 'fixture-user-%s' "${i}" > "${store}/Secret.fixture-pull-${i}.provisioning.username"
    printf 'fixture-password-%s' "${i}" > "${store}/Secret.fixture-pull-${i}.provisioning.password"
    printf '%s\n' "    registry${i}.example.com:" '      auth:' '        secretRef:' "          name: fixture-pull-${i}" >> "${CY}"
  done
}

# _assert_credentials_written <manifest> <n>: the merge wrote the fixture
# credentials of the n hosts. No value is printed.
_assert_credentials_written() {
  local m="${1}" n="${2}" i base
  for (( i = 1; i <= n; i++ )); do
    base=".containerRuntime.containerd.registries.\"registry${i}.example.com\".auth"
    [[ "$(yq -r "${base}.username" "${m}")" == "fixture-user-${i}" ]] \
      || { echo "the merge did not write the username of registry${i}" >&2; return 1; }
    [[ "$(yq -r "${base}.password" "${m}")" == "fixture-password-${i}" ]] \
      || { echo "the merge did not write the password of registry${i}" >&2; return 1; }
  done
}

# _assert_no_credential_in_output: neither fixture credential is in the
# output (stdout and stderr) of the run. The output is not printed.
_assert_no_credential_in_output() {
  [[ "${output}" != *fixture-user* ]] || { echo "a fixture username is in the output" >&2; return 1; }
  [[ "${output}" != *fixture-password* ]] || { echo "a fixture password is in the output" >&2; return 1; }
}

@test "control: under the same setup, a raw yq -i leaves its copy in TMPDIR, or this yq refuses the read-only manifest first" {
  # The premise of the failed-write cases: with this setup, the yq on PATH
  # keeps its temp file in TMPDIR when the write of a read-only manifest in
  # a read-only directory fails. Without it, an empty TMPDIR would prove
  # nothing. Whether a file stays depends on the yq release, not on the
  # filesystems: the same result comes with TMPDIR and the manifest on one
  # filesystem and on two. yq v4.54.1 writes through TMPDIR, fails at the
  # rename and at the copy into the manifest, and keeps the temp file. yq
  # v4.54.3 refuses the read-only file before it makes a temp file, and it
  # makes its temp file beside the target, never in TMPDIR. With such a
  # yq, the case checks the refusal and that nothing is left, then skips:
  # this yq cannot show the premise. The fake yq of the inventory cases
  # (kubeone_inventory_test.bats) shows it with every yq.
  _read_only
  TMPDIR="${TMPD}" run yq -i '.features.x = 1' "${M}"
  _writable
  [ "${status}" -ne 0 ] || { echo "yq -i did not fail" >&2; return 1; }
  local -a left=()
  mapfile -t left < <(find "${TMPD}" -mindepth 1 -printf '%P\n')
  if (( ${#left[@]} == 0 )); then
    assert_output --partial "cannot write in place to read-only file"
    _assert_only "${RO}" m.yaml
    skip "this yq refuses a read-only file before it makes a temp file (yq v4.54.3 does), so it leaves no copy in TMPDIR to show"
  fi
  [ "${#left[@]}" -eq 1 ] || { echo "want 1 file in TMPDIR, got ${#left[@]}: ${left[*]}" >&2; return 1; }
  [[ "${left[0]}" =~ ^temp[0-9]+$ ]] || { echo "unexpected name in TMPDIR: ${left[0]}" >&2; return 1; }
}

@test "a failed write of features.openidConnect leaves TMPDIR as it was" {
  _read_only
  TMPDIR="${TMPD}" run kubeone::_inject_oidc "${M}"
  _writable
  assert_failure
  assert_output --partial "OIDC: failed to inject features.openidConnect"
  _assert_tmpdir_empty
  _assert_only "${RO}" m.yaml
}

@test "a failed write of the OIDC caFile leaves TMPDIR as it was" {
  export LOK8S_SPEC_OIDC_CABUNDLE="fixture-ca"
  # On a manifest that can be written, the merge sets caFile to the CA file
  # beside the manifest, and that file holds the bundle.
  TMPDIR="${TMPD}" run kubeone::_inject_oidc "${RW}/m.yaml"
  assert_success
  run yq -r '.features.openidConnect.config.caFile' "${RW}/m.yaml"
  assert_output "${RW}/.oidc/oidc-ca.pem"
  [ "$(cat "${RW}/.oidc/oidc-ca.pem")" = "fixture-ca" ] || { echo "the CA file does not hold the bundle" >&2; return 1; }
  _assert_only "${RW}" m.yaml .oidc .oidc/oidc-ca.pem
  _assert_tmpdir_empty

  # The features write succeeds. This yq makes the manifest and its
  # directory read-only just before the caFile write, so only that write
  # fails. The manifest is the last argument.
  _fake_yq "${BATS_TEST_TMPDIR}/fakeyq" 'for a in "$@"; do f="${a}"; done
if [[ "$*" == *caFile* ]]; then chmod 400 "${f}"; chmod 500 "${f%/*}"; fi
exec "${REAL_YQ}" "$@"'
  local saved_path="${PATH}"
  PATH="${BATS_TEST_TMPDIR}/fakeyq:${PATH}"
  TMPDIR="${TMPD}" run kubeone::_inject_oidc "${M}"
  PATH="${saved_path}"
  _writable
  assert_failure
  assert_output --partial "OIDC: failed to set caFile"
  refute_output --partial "OIDC: failed to inject features.openidConnect"
  _assert_tmpdir_empty
  _assert_only "${RO}" m.yaml .oidc .oidc/oidc-ca.pem
}

@test "a failed write of the registry credentials leaves TMPDIR as it was" {
  _registry_fixture 1
  # Anti-vacuity: on a manifest that can be written, the same merge writes
  # the fixture credentials.
  TMPDIR="${TMPD}" run kubeone::_inject_registry_auth "${RW}/m.yaml" "${CY}"
  [ "${status}" -eq 0 ] || { echo "the merge failed: status ${status}" >&2; return 1; }
  _assert_credentials_written "${RW}/m.yaml" 1
  _assert_only "${RW}" m.yaml
  _assert_tmpdir_empty

  _read_only
  TMPDIR="${TMPD}" run kubeone::_inject_registry_auth "${M}" "${CY}"
  _writable
  assert_failure
  assert_output --partial "registry auth: failed to inject 'registry1.example.com'"
  _assert_tmpdir_empty
  _assert_only "${RO}" m.yaml
}

@test "a read of spec.registries that fails, ends early or repeats a row stops the merge: it is not an anonymous pull" {
  local case needle mode dir="${BATS_TEST_TMPDIR}/stubyq" saved_path="${PATH}"
  for case in 'select(tag:fail' 'to_entries:fail' 'select(tag:empty' 'select(tag:word' 'select(tag:octal' \
    'select(tag:okfail' 'select(tag:byte' 'to_entries:empty' 'to_entries:first' 'to_entries:twice' 'to_entries:cut' \
    'to_entries:okfail'; do
    needle="${case%:*}" mode="${case##*:}"
    _registry_fixture 2
    printf 'features: {}\n' > "${RW}/m.yaml"
    yq_stub "${dir}" "${needle}" "${mode}"
    PATH="${dir}:${saved_path}"
    TMPDIR="${TMPD}" run kubeone::_inject_registry_auth "${RW}/m.yaml" "${CY}"
    PATH="${saved_path}"
    assert_failure
    assert_output "[error] registry auth: cannot read spec.registries of ${CY}"
    [ "$(yq -r '.containerRuntime' "${RW}/m.yaml")" = null ] || { echo "credentials written after ${case}" >&2; return 1; }
  done
}

@test "a registry entry with a NUL, and a spec.registries that is not a mapping, stop the merge" {
  _registry_fixture 1
  printf '%s\n' '    "registry1\0x.example.com":' '      auth:' '        secretRef:' '          name: fixture-pull-1' >> "${CY}"
  TMPDIR="${TMPD}" run kubeone::_inject_registry_auth "${RW}/m.yaml" "${CY}"
  assert_failure
  assert_output "[error] registry auth: cannot read spec.registries of ${CY}"

  # A list under spec: a YAML file that parses, so that the check of the
  # mapping refuses it, not the parser.
  _registry_fixture 0
  printf '%s\n' '    - registry1.example.com' >> "${CY}"
  [ "$(yq -r '.spec.registries | tag' "${CY}")" = '!!seq' ]
  TMPDIR="${TMPD}" run kubeone::_inject_registry_auth "${RW}/m.yaml" "${CY}"
  assert_failure
  assert_output "[error] registry auth: cannot read spec.registries of ${CY}"
}

@test "an alias in spec.registries: a value is read as its anchor, and a NUL in it, or an alias host, stops the merge" {
  # An alias to a clean value: the merge reads the value, as Go does.
  _registry_fixture 1
  printf '%s\n' 'pull: &pull fixture-pull-1' > "${CY}.tmp"
  sed 's/name: fixture-pull-1/name: *pull/' "${CY}" >> "${CY}.tmp"
  mv "${CY}.tmp" "${CY}"
  TMPDIR="${TMPD}" run kubeone::_inject_registry_auth "${RW}/m.yaml" "${CY}"
  assert_success
  _assert_credentials_written "${RW}/m.yaml" 1

  # An alias to a value with a NUL: before the value was resolved, the check
  # saw the alias, and bash read the NUL away (pull).
  local store="${PATH_CLUSTERS}/ko.cloud/secrets"
  printf 'fixture-user-1' > "${store}/Secret.pull.provisioning.username"
  printf 'fixture-password-1' > "${store}/Secret.pull.provisioning.password"
  printf 'features: {}\n' > "${RW}/m.yaml"
  _registry_fixture 1
  printf '%s\n' 'p: &p "pu\0ll"' > "${CY}.tmp"
  sed 's/name: fixture-pull-1/name: *p/' "${CY}" >> "${CY}.tmp"
  mv "${CY}.tmp" "${CY}"
  TMPDIR="${TMPD}" run kubeone::_inject_registry_auth "${RW}/m.yaml" "${CY}"
  assert_failure
  assert_output "[error] registry auth: cannot read spec.registries of ${CY}"
  [ "$(yq -r '.containerRuntime' "${RW}/m.yaml")" = null ]

  # An alias as the host.
  _registry_fixture 1
  printf '%s\n' 'h: &h "registry1.example.com"' > "${CY}.tmp"
  sed 's/^    registry1.example.com:/    *h :/' "${CY}" >> "${CY}.tmp"
  mv "${CY}.tmp" "${CY}"
  TMPDIR="${TMPD}" run kubeone::_inject_registry_auth "${RW}/m.yaml" "${CY}"
  assert_failure
  assert_output "[error] registry auth: cannot read spec.registries of ${CY}"
}

@test "an aliased spec.registries stops the merge: yq's tag does not follow the alias" {
  _registry_fixture 0
  printf '%s\n' 'regs: &regs {registry1.example.com: {auth: {secretRef: {name: fixture-pull-1}}}}' > "${CY}.tmp"
  sed 's/^  registries:$/  registries: *regs/' "${CY}" >> "${CY}.tmp"
  mv "${CY}.tmp" "${CY}"
  # The file parses, and spec.registries is the alias: not a parse error.
  [ "$(yq -r '.spec.registries | kind' "${CY}")" = alias ]
  TMPDIR="${TMPD}" run kubeone::_inject_registry_auth "${RW}/m.yaml" "${CY}"
  assert_failure
  assert_output "[error] registry auth: cannot read spec.registries of ${CY}"
}

@test "a registry count cut short that agrees with the rows the merge could read stops the merge" {
  # Ten registries: one that the merge reads, and nine with a line end in
  # the host, which the read of the rows leaves out. A count of 1 (of 10,
  # no line end) agreed with the one row: the merge wrote it and dropped
  # the nine.
  local i dir="${BATS_TEST_TMPDIR}/stubyq" saved_path="${PATH}"
  _registry_fixture 1
  for (( i = 1; i <= 9; i++ )); do
    printf '    "bad%s\\n.example.com":\n      auth:\n        secretRef:\n          name: fixture-pull-1\n' "${i}" >> "${CY}"
  done
  printf 'features: {}\n' > "${RW}/m.yaml"
  yq_stub "${dir}" 'select(tag' byte
  PATH="${dir}:${saved_path}"
  TMPDIR="${TMPD}" run kubeone::_inject_registry_auth "${RW}/m.yaml" "${CY}"
  PATH="${saved_path}"
  assert_failure
  assert_output "[error] registry auth: cannot read spec.registries of ${CY}"
  [ "$(yq -r '.containerRuntime' "${RW}/m.yaml")" = null ]
}

@test "a registry with no secret name is skipped: its namespace does not become the name" {
  _registry_fixture 1
  printf '%s\n' '    noauth.example.com:' '      auth: {}' >> "${CY}"
  TMPDIR="${TMPD}" run kubeone::_inject_registry_auth "${RW}/m.yaml" "${CY}"
  assert_success
  refute_output --partial "noauth.example.com"
  _assert_credentials_written "${RW}/m.yaml" 1
}

@test "the merge reads a long list of registries when no temp file can be written" {
  # A here-string of this size needs a temp file. When it cannot get one, a
  # loop over it does not run, with no error, and the merge returned 0 for
  # 2500 registries that it never read.
  local n=2500 i
  _registry_fixture 0
  for (( i = 1; i <= n; i++ )); do
    printf '    registry%s.example.com:\n      auth:\n        secretRef:\n          name: missing-pull-%s\n' "${i}" "${i}"
  done >> "${CY}"
  TMPDIR="${TMPD}" run no_temp_files kubeone::_inject_registry_auth "${RW}/m.yaml" "${CY}"
  assert_failure
  assert_output --partial "registry auth: ${n} registry(ies) declared in spec.registries but none could be configured"
}

# The trace cases run the merge in a child bash that sources the driver,
# then turns tracing on (utils/keysonly.sh: the two guard lines).

@test "a registry merge under set -x shows neither credential in its trace" {
  _registry_fixture 2
  run bash -c 'import() { :; }
source "$3/utils/verbose.sh"; source "$3/drivers/kubeone/config"
set -x
kubeone::_inject_registry_auth "$1" "$2"' bash "${RW}/m.yaml" "${CY}" "${_PROJECT_ROOT}/.lok8s"
  [ "${status}" -eq 0 ] || { echo "the merge failed: status ${status}" >&2; return 1; }
  # Anti-vacuity: the trace ran, and the merge wrote the values.
  [[ "${output}" == *kubeone::_inject_registry_auth* ]] || { echo "no trace of the call" >&2; return 1; }
  _assert_credentials_written "${RW}/m.yaml" 2
  _assert_no_credential_in_output
}

@test "a registry merge under set -T with a RETURN trap that turns tracing on shows neither credential" {
  # Two registries: the RETURN trap of a function that the merge calls for
  # the first one (debug, kubeone::_yq_edit) would turn tracing on again
  # before the merge reads the second one. The first guard line clears the
  # trap.
  _registry_fixture 2
  run bash -c 'import() { :; }
source "$3/utils/verbose.sh"; source "$3/drivers/kubeone/config"
set -x; set -T; trap "set -x" RETURN
kubeone::_inject_registry_auth "$1" "$2"' bash "${RW}/m.yaml" "${CY}" "${_PROJECT_ROOT}/.lok8s"
  [ "${status}" -eq 0 ] || { echo "the merge failed: status ${status}" >&2; return 1; }
  [[ "${output}" == *kubeone::_inject_registry_auth* ]] || { echo "no trace of the call" >&2; return 1; }
  _assert_credentials_written "${RW}/m.yaml" 2
  _assert_no_credential_in_output
}

@test "kubeone::_yq_edit under set -T with a DEBUG trap that turns tracing on shows no credential of the manifest" {
  # The manifest already holds the credentials, as after the registry
  # merge. A DEBUG trap runs before each command of the function: without
  # the first guard line, it would trace the captured manifest.
  printf '%s\n' 'containerRuntime:' '  containerd:' '    registries:' '      registry1.example.com:' \
    '        auth:' '          username: fixture-user-1' '          password: fixture-password-1' > "${RW}/m.yaml"
  run bash -c 'import() { :; }
source "$2/utils/verbose.sh"; source "$2/drivers/kubeone/config"
set -x; set -T; trap "set -x" DEBUG
kubeone::_yq_edit "$1" ".features.x = 1"' bash "${RW}/m.yaml" "${_PROJECT_ROOT}/.lok8s"
  [ "${status}" -eq 0 ] || { echo "the edit failed: status ${status}" >&2; return 1; }
  [[ "${output}" == *kubeone::_yq_edit* ]] || { echo "no trace of the call" >&2; return 1; }
  [[ "$(yq -r '.features.x' "${RW}/m.yaml")" == 1 ]] || { echo "the edit was not written" >&2; return 1; }
  _assert_credentials_written "${RW}/m.yaml" 1
  _assert_no_credential_in_output
}

@test "during the registry merge only yq gets RUSER and RPASS, not the rm of a signal trap" {
  # The render's signal trap (kubeone::_temp_traps) runs rm. A yq stub sends
  # TERM to the shell of the merge while it runs the registry write, so the
  # trap fires during the call. Both stubs log only whether RUSER and RPASS
  # are in their environment, never a value.
  _registry_fixture 1
  local stubs="${BATS_TEST_TMPDIR}/stubs" work="${RW}/.kubeone.yaml.work"
  export ENV_LOG="${BATS_TEST_TMPDIR}/env.log"
  REAL_YQ=$(command -v yq)
  REAL_RM=$(command -v rm)
  [[ -n "${REAL_YQ}" && -n "${REAL_RM}" ]] || { echo "no yq or rm" >&2; return 1; }
  export REAL_YQ REAL_RM
  cp "${RW}/m.yaml" "${work}"
  mkdir -p "${stubs}"
  cat > "${stubs}/rm" <<'SH'
#!/usr/bin/env bash
[[ -n "${REAL_RM:-}" ]] || exit 3
u=absent; p=absent
[[ -z "${RUSER+x}" ]] || u=present
[[ -z "${RPASS+x}" ]] || p=present
printf 'rm: RUSER %s, RPASS %s\n' "${u}" "${p}" >> "${ENV_LOG}"
exec "${REAL_RM}" "$@"
SH
  cat > "${stubs}/yq" <<'SH'
#!/usr/bin/env bash
[[ -n "${REAL_YQ:-}" ]] || exit 3
if [[ "$*" == *'strenv(RUSER)'* ]]; then
  u=absent; p=absent
  [[ -z "${RUSER+x}" ]] || u=present
  [[ -z "${RPASS+x}" ]] || p=present
  printf 'yq: RUSER %s, RPASS %s\n' "${u}" "${p}" >> "${ENV_LOG}"
  kill -TERM "${MERGE_PID}"
fi
exec "${REAL_YQ}" "$@"
SH
  chmod +x "${stubs}/rm" "${stubs}/yq"
  local saved_path="${PATH}"
  PATH="${stubs}:${PATH}"
  run bash -c 'import() { :; }
source "$3/utils/verbose.sh"; source "$3/drivers/kubeone/config"
export MERGE_PID=$$
kubeone::_temp_traps "$1"
kubeone::_inject_registry_auth "$1" "$2"
echo "the merge returned $?"' bash "${work}" "${CY}" "${_PROJECT_ROOT}/.lok8s"
  PATH="${saved_path}"
  # The trap ran (rm, then the TERM ends the shell) during the call.
  [ "${status}" -eq 143 ] || { echo "status ${status}, want 143 (TERM)" >&2; return 1; }
  refute_output --partial "the merge returned"
  [ ! -e "${work}" ] || { echo "the trap did not remove the temp manifest" >&2; return 1; }
  _assert_no_credential_in_output
  run cat "${ENV_LOG}"
  assert_output "yq: RUSER present, RPASS present
rm: RUSER absent, RPASS absent"
}

@test "kubeone::_yq_edit keeps a block scalar that ends in blank lines byte for byte" {
  # A keep (|+) block scalar keeps its final blank lines as part of its
  # value. A plain $(...) capture would drop the final newlines of the file.
  # The edit changes another key, so the case also shows the write. The
  # reference is the output of yq -i, the form that the helper replaces; it
  # is the input with only that key changed (yq does not normalise this
  # input), and the case checks that too.
  printf 'a: |+\n  line one\n\n\nb: 1\nc: |+\n  last\n\n\n' > "${RW}/m.yaml"
  printf 'a: |+\n  line one\n\n\nb: 2\nc: |+\n  last\n\n\n' > "${RW}/want.yaml"
  cp "${RW}/m.yaml" "${RW}/ref.yaml"
  TMPDIR="${TMPD}" yq -i '.b = 2' "${RW}/ref.yaml"
  cmp "${RW}/ref.yaml" "${RW}/want.yaml" || { echo "yq -i changed more than b" >&2; return 1; }
  TMPDIR="${TMPD}" run kubeone::_yq_edit "${RW}/m.yaml" '.b = 2'
  assert_success
  cmp "${RW}/m.yaml" "${RW}/ref.yaml"
  _assert_tmpdir_empty
}

# _yq_log_stub: a yq on PATH (YQ_STUBS) in front of the real one that logs
# each run to YQ_LOG, then runs the real yq.
_yq_log_stub() {
  YQ_STUBS="${BATS_TEST_TMPDIR}/yqlog"
  export YQ_LOG="${BATS_TEST_TMPDIR}/yq.log"
  REAL_YQ=$(command -v yq)
  [[ -n "${REAL_YQ}" ]] || { echo "no yq" >&2; return 1; }
  export REAL_YQ
  mkdir -p "${YQ_STUBS}"
  cat > "${YQ_STUBS}/yq" <<'SH'
#!/usr/bin/env bash
[[ -n "${REAL_YQ:-}" ]] || exit 3
echo "yq ran" >> "${YQ_LOG}"
exec "${REAL_YQ}" "$@"
SH
  chmod +x "${YQ_STUBS}/yq"
}

# _assert_name_refused <name> [<message part>]: kubeone::_yq_edit with
# <name> after the expression returns 1 with <message part> (by default the
# message of a name that is not a variable name), runs no yq and leaves the
# file as it was.
_assert_name_refused() {
  local saved_path="${PATH}"
  : > "${YQ_LOG}"
  cp "${RW}/m.yaml" "${BATS_TEST_TMPDIR}/m.before"
  PATH="${YQ_STUBS}:${saved_path}"
  run kubeone::_yq_edit "${RW}/m.yaml" '.x = 1' "${1}"
  PATH="${saved_path}"
  [ "${status}" -eq 1 ] || { echo "name '${1}': status ${status}, want 1" >&2; return 1; }
  assert_output --partial "${2:-kubeone::_yq_edit: an argument after the expression is not a variable name}"
  [ ! -s "${YQ_LOG}" ] || { echo "name '${1}': yq ran" >&2; return 1; }
  cmp "${RW}/m.yaml" "${BATS_TEST_TMPDIR}/m.before" || { echo "name '${1}': the file changed" >&2; return 1; }
}

@test "kubeone::_yq_edit refuses an argument that is not a variable name, and runs no yq" {
  _yq_log_stub
  _assert_name_refused 'A-B'
  _assert_name_refused '1X'
  _assert_name_refused ''
  # Anti-vacuity: a variable name of the caller, not exported, reaches yq.
  local FIXTURE_X=7
  : > "${YQ_LOG}"
  local saved_path="${PATH}"
  PATH="${YQ_STUBS}:${saved_path}"
  run kubeone::_yq_edit "${RW}/m.yaml" '.x = strenv(FIXTURE_X)' FIXTURE_X
  PATH="${saved_path}"
  assert_success
  [ -s "${YQ_LOG}" ] || { echo "the stub logged no yq run" >&2; return 1; }
  run yq -r '.x' "${RW}/m.yaml"
  assert_output "7"
}

@test "kubeone::_yq_edit refuses a name of its own (_ye_), and runs no yq" {
  # Its own variables start with _ye_: such a name would export the helper's
  # variable instead of the caller's.
  _yq_log_stub
  _assert_name_refused '_ye_file'
}

@test "kubeone::_yq_replace gives the caller's INT, TERM and HUP traps back, on success and on failure" {
  run bash -c 'import() { :; }
source "$2/utils/verbose.sh"; source "$2/drivers/kubeone/config"
trap "echo caller-int" INT; trap "echo caller-term" TERM; trap "echo caller-hup" HUP
before=$(trap -p INT TERM HUP)
[[ -n "${before}" ]] || echo "no caller traps"
kubeone::_yq_replace "$1" ".x = 1"; echo "success rc=$?"
if [[ "$(trap -p INT TERM HUP)" == "${before}" ]]; then echo "traps after success: same"; else echo "traps after success: changed"; fi
kubeone::_yq_replace "$1" ".x = ("; echo "failure rc=$?"
if [[ "$(trap -p INT TERM HUP)" == "${before}" ]]; then echo "traps after failure: same"; else echo "traps after failure: changed"; fi' \
    bash "${RW}/m.yaml" "${_PROJECT_ROOT}/.lok8s"
  assert_success
  refute_output --partial "no caller traps"
  assert_output --partial "success rc=0"
  assert_output --partial "traps after success: same"
  assert_output --partial "failure rc=1"
  assert_output --partial "traps after failure: same"
  # The success wrote the edit, the failure left the file, and no temp file
  # is left beside it.
  run yq -r '.x' "${RW}/m.yaml"
  assert_output "1"
  _assert_only "${RW}" m.yaml
}

@test "kubeone::_yq_replace refuses a third argument, and runs no yq" {
  # kubeone::_yq_replace passes no names to kubeone::_yq_edit. A name as a
  # third argument would not be exported, and yq would write an empty
  # strenv(). The call is refused before it makes its temp file.
  _yq_log_stub
  : > "${YQ_LOG}"
  cp "${RW}/m.yaml" "${BATS_TEST_TMPDIR}/m.before"
  local saved_path="${PATH}" FIXTURE_X=7
  PATH="${YQ_STUBS}:${saved_path}"
  run kubeone::_yq_replace "${RW}/m.yaml" '.x = strenv(FIXTURE_X)' FIXTURE_X
  PATH="${saved_path}"
  [ "${status}" -eq 1 ] || { echo "status ${status}, want 1" >&2; return 1; }
  assert_output --partial "kubeone::_yq_replace: it takes two arguments (<file> <yq expression>), not 3"
  [ ! -s "${YQ_LOG}" ] || { echo "yq ran" >&2; return 1; }
  cmp "${RW}/m.yaml" "${BATS_TEST_TMPDIR}/m.before" || { echo "the file changed" >&2; return 1; }
  _assert_only "${RW}" m.yaml
  # Anti-vacuity: with two arguments the same call reaches yq and writes.
  PATH="${YQ_STUBS}:${saved_path}"
  run kubeone::_yq_replace "${RW}/m.yaml" '.x = 7'
  PATH="${saved_path}"
  assert_success
  [ -s "${YQ_LOG}" ] || { echo "the stub logged no yq run" >&2; return 1; }
  run yq -r '.x' "${RW}/m.yaml"
  assert_output "7"
}

@test "kubeone::_yq_edit stops before yq runs when the export of a name fails" {
  # The names pass the checks, then the subshell of yq exports them. After
  # a failed export, yq would get an empty strenv() for the name. In the
  # child bash a function named export makes the export fail: outside of
  # POSIX mode, bash finds a function before a builtin of the same name.
  # After `unset -f export` the same call goes through.
  _yq_log_stub
  : > "${YQ_LOG}"
  local saved_path="${PATH}"
  PATH="${YQ_STUBS}:${saved_path}"
  run bash -c 'import() { :; }
source "$2/utils/verbose.sh"; source "$2/drivers/kubeone/config"
export() { return 1; }
FIXTURE_X=7
kubeone::_yq_edit "$1" ".x = strenv(FIXTURE_X)" FIXTURE_X
echo "the edit with a failed export returned $?"
if [[ -s "${YQ_LOG}" ]]; then echo "yq ran"; fi
unset -f export
kubeone::_yq_edit "$1" ".x = strenv(FIXTURE_X)" FIXTURE_X
echo "the edit returned $?"' bash "${RW}/m.yaml" "${_PROJECT_ROOT}/.lok8s"
  PATH="${saved_path}"
  assert_success
  assert_output "the edit with a failed export returned 1
the edit returned 0"
  [ "$(wc -l < "${YQ_LOG}")" -eq 1 ] || { echo "want 1 yq run, got $(wc -l < "${YQ_LOG}")" >&2; return 1; }
  run yq -r '.x' "${RW}/m.yaml"
  assert_output "7"
}

@test "kubeone::_yq_edit refuses a name of the trace guard (_ko_) and a nameref, and runs no yq" {
  _yq_log_stub
  # The trace guard declares _ko_ locals: such a name would export the
  # guard's variable instead of the caller's.
  _assert_name_refused '_ko_rc'
  # A nameref passes the name pattern, but the export follows it to the
  # variable that it names, here one of the helper's own.
  local -n fixture_ref=_ye_file
  _assert_name_refused 'fixture_ref' "kubeone::_yq_edit: a nameref named fixture_ref is visible in the caller's scope (declare -pn lists it)"
  # An unset nameref (no target yet) is refused as well; `[[ -R name ]]`
  # is false for it.
  local -n fixture_unset_ref
  _assert_name_refused 'fixture_unset_ref' "kubeone::_yq_edit: a nameref named fixture_unset_ref is visible in the caller's scope (declare -pn lists it)"
  # Anti-vacuity of the anchors: a plain variable whose name is the start
  # of a nameref's name is not a nameref. It passes and reaches yq.
  local FIXTURE_P=8
  local -n FIXTURE_P_ref=FIXTURE_P
  : > "${YQ_LOG}"
  local saved_path="${PATH}"
  PATH="${YQ_STUBS}:${saved_path}"
  run kubeone::_yq_edit "${RW}/m.yaml" '.x = strenv(FIXTURE_P)' FIXTURE_P
  PATH="${saved_path}"
  assert_success
  [ -s "${YQ_LOG}" ] || { echo "the stub logged no yq run" >&2; return 1; }
  run yq -r '.x' "${RW}/m.yaml"
  assert_output "8"
}

# _count_stubs <dir> <yq pattern>: stubs of cat, yq and rm in <dir>. Each
# logs to ENV_LOG how many lines of its environment hold a fixture
# credential and how many hold a placeholder (RUSER, RPASS, username,
# password or _ye_out set to "placeholder"). No value is logged. The cat
# stub logs only the reads of a .username or .password file. When its
# arguments hold <yq pattern>, the yq stub logs and sends TERM to MERGE_PID,
# so the trap of the shell runs rm during the call.
_count_stubs() {
  local dir="${1}"
  export ENV_LOG="${BATS_TEST_TMPDIR}/env.log" YQ_PATTERN="${2}"
  REAL_YQ=$(command -v yq)
  REAL_RM=$(command -v rm)
  REAL_CAT=$(command -v cat)
  [[ -n "${REAL_YQ}" && -n "${REAL_RM}" && -n "${REAL_CAT}" ]] || { echo "no yq, rm or cat" >&2; return 1; }
  export REAL_YQ REAL_RM REAL_CAT COUNT_SH="${dir}/count.sh"
  mkdir -p "${dir}"
  cat > "${dir}/count.sh" <<'SH'
_count() {
  local f p
  f=$(/usr/bin/env | /usr/bin/grep -cE 'fixture-(user|password)-')
  p=$(/usr/bin/env | /usr/bin/grep -cE '^(RUSER|RPASS|username|password|_ye_out)=placeholder$')
  printf '%s: fixture lines %s, placeholders %s\n' "${1}" "${f}" "${p}" >> "${ENV_LOG}"
}
SH
  cat > "${dir}/cat" <<'SH'
#!/usr/bin/env bash
[[ -n "${REAL_CAT:-}" ]] || exit 3
source "${COUNT_SH}"
case "${1:-}" in
  *.username) _count "cat username" ;;
  *.password) _count "cat password" ;;
esac
exec "${REAL_CAT}" "$@"
SH
  cat > "${dir}/yq" <<'SH'
#!/usr/bin/env bash
[[ -n "${REAL_YQ:-}" ]] || exit 3
if [[ "$*" == *"${YQ_PATTERN}"* ]]; then
  source "${COUNT_SH}"
  _count yq
  kill -TERM "${MERGE_PID}"
fi
exec "${REAL_YQ}" "$@"
SH
  cat > "${dir}/rm" <<'SH'
#!/usr/bin/env bash
[[ -n "${REAL_RM:-}" ]] || exit 3
source "${COUNT_SH}"
_count rm
exec "${REAL_RM}" "$@"
SH
  chmod +x "${dir}/cat" "${dir}/yq" "${dir}/rm"
}

@test "the registry merge gives no credential to the cat of the password or to the rm of a signal trap, also with exported names and set -a" {
  # A plain `local` keeps the export attribute of a variable of the caller,
  # and under set -a each assignment exports. The caller here exports
  # placeholders for RUSER, RPASS, username, password and _ye_out, then
  # turns set -a on. A TERM arrives at the registry write (see _count_stubs).
  _registry_fixture 1
  local stubs="${BATS_TEST_TMPDIR}/stubs" work="${RW}/.kubeone.yaml.work"
  _count_stubs "${stubs}" 'strenv(RUSER)'
  cp "${RW}/m.yaml" "${work}"
  local saved_path="${PATH}"
  PATH="${stubs}:${PATH}"
  run bash -c 'import() { :; }
source "$3/utils/verbose.sh"; source "$3/drivers/kubeone/config"
export RUSER=placeholder RPASS=placeholder username=placeholder password=placeholder _ye_out=placeholder
export MERGE_PID=$$
set -a
kubeone::_temp_traps "$1"
kubeone::_inject_registry_auth "$1" "$2"
echo "the merge returned $?"' bash "${work}" "${CY}" "${_PROJECT_ROOT}/.lok8s"
  PATH="${saved_path}"
  [ "${status}" -eq 143 ] || { echo "status ${status}, want 143 (TERM)" >&2; return 1; }
  refute_output --partial "the merge returned"
  [ ! -e "${work}" ] || { echo "the trap did not remove the temp manifest" >&2; return 1; }
  _assert_no_credential_in_output
  # yq has the two credentials (RUSER, RPASS); every other child sees only
  # the placeholders of the caller.
  run cat "${ENV_LOG}"
  assert_output "cat username: fixture lines 0, placeholders 5
cat password: fixture lines 0, placeholders 5
yq: fixture lines 2, placeholders 3
rm: fixture lines 0, placeholders 5"
}

@test "kubeone::_yq_edit gives the manifest that it holds to no child of a signal trap, also with _ye_out exported and set -a" {
  # The manifest holds the fixture credentials. The caller exports a
  # placeholder _ye_out and turns set -a on. The TERM from the yq stub runs
  # the trap after the capture of yq's output, while _ye_out holds the
  # edited manifest.
  local stubs="${BATS_TEST_TMPDIR}/stubs" work="${RW}/.kubeone.yaml.work"
  _count_stubs "${stubs}" '.x = 1'
  printf 'auth:\n  username: fixture-user-1\n  password: fixture-password-1\n' > "${work}"
  local saved_path="${PATH}"
  PATH="${stubs}:${PATH}"
  run bash -c 'import() { :; }
source "$2/utils/verbose.sh"; source "$2/drivers/kubeone/config"
export _ye_out=placeholder
export MERGE_PID=$$
set -a
kubeone::_temp_traps "$1"
kubeone::_yq_edit "$1" ".x = 1"
echo "the edit returned $?"' bash "${work}" "${_PROJECT_ROOT}/.lok8s"
  PATH="${saved_path}"
  [ "${status}" -eq 143 ] || { echo "status ${status}, want 143 (TERM)" >&2; return 1; }
  refute_output --partial "the edit returned"
  [ ! -e "${work}" ] || { echo "the trap did not remove the temp manifest" >&2; return 1; }
  _assert_no_credential_in_output
  run cat "${ENV_LOG}"
  assert_output "yq: fixture lines 0, placeholders 1
rm: fixture lines 0, placeholders 1"
}

@test "kubeone::_yq_edit returns non-zero when yq succeeds but the write back fails" {
  # This yq runs the real one, then makes the file read-only, so the write
  # of the result back into the file fails (setup skips root, which writes
  # a read-only file). It records the exit status of the real yq.
  export YQ_RC="${BATS_TEST_TMPDIR}/yq.rc"
  cp "${RW}/m.yaml" "${BATS_TEST_TMPDIR}/m.before"
  _fake_yq "${BATS_TEST_TMPDIR}/wbfail" '"${REAL_YQ}" "$@"; rc=$?
for F in "$@"; do :; done
chmod 400 "${F}"
printf "%s\n" "${rc}" > "${YQ_RC}"
exit "${rc}"'
  local saved_path="${PATH}" st
  PATH="${BATS_TEST_TMPDIR}/wbfail:${saved_path}"
  run kubeone::_yq_edit "${RW}/m.yaml" '.x = 1'
  PATH="${saved_path}"
  st="${status}"
  chmod 600 "${RW}/m.yaml"
  [ "${st}" -ne 0 ] || { echo "status 0 after a failed write" >&2; return 1; }
  run cat "${YQ_RC}"
  assert_output "0"
  cmp "${RW}/m.yaml" "${BATS_TEST_TMPDIR}/m.before" || { echo "the file changed" >&2; return 1; }
}

@test "kubeone::_yq_edit: no declare call of its nameref check names an argument" {
  # A child shell wraps the declare builtin in a function that logs its
  # arguments (flags and names only), then calls kubeone::_yq_edit with the
  # name of a variable that holds a fixture credential. The nameref check
  # calls declare only as `declare -pn` (no names), never as
  # `declare -p <name>`, which would print the value of the variable.
  export DECL_LOG="${BATS_TEST_TMPDIR}/declare.log"
  run bash -c 'import() { :; }
source "$2/utils/verbose.sh"; source "$2/drivers/kubeone/config"
declare() { printf "%s\n" "$*" >> "${DECL_LOG}"; builtin declare "$@"; }
f() { local +x FIXTURE_PW=fixture-password-1; kubeone::_yq_edit "$1" ".auth.password = strenv(FIXTURE_PW)" FIXTURE_PW; }
f "$1"
echo "the edit returned $?"' bash "${RW}/m.yaml" "${_PROJECT_ROOT}/.lok8s"
  assert_success
  assert_output "the edit returned 0"
  run yq -r '.auth.password == "fixture-password-1"' "${RW}/m.yaml"
  assert_output "true"
  # The check ran, through the wrapper, and no call named the argument.
  run cat "${DECL_LOG}"
  assert_output "-pn"
}

@test "the registry merge stops when the caller has a readonly nameref named username, and writes nothing through it" {
  # `local +x username` fails over a readonly nameref of the caller. An
  # assignment after that would write the username through the reference
  # into the exported variable that it names (TARGET), so the cat of the
  # password would get it. The stubs of _count_stubs log each cat of a
  # credential file and the yq of the registry write.
  _registry_fixture 1
  local stubs="${BATS_TEST_TMPDIR}/stubs" work="${RW}/.kubeone.yaml.work"
  _count_stubs "${stubs}" 'strenv(RUSER)'
  cp "${RW}/m.yaml" "${work}"
  local saved_path="${PATH}"
  PATH="${stubs}:${PATH}"
  run bash -c 'import() { :; }
source "$3/utils/verbose.sh"; source "$3/drivers/kubeone/config"
export TARGET=placeholder
declare -nr username=TARGET
kubeone::_inject_registry_auth "$1" "$2"
echo "the merge returned $?"
if [[ "${TARGET}" == placeholder ]]; then echo "TARGET kept"; else echo "TARGET changed"; fi' bash "${work}" "${CY}" "${_PROJECT_ROOT}/.lok8s"
  PATH="${saved_path}"
  assert_success
  assert_output --partial "kubeone::_inject_registry_auth: a local cannot be declared (a readonly name)"
  assert_output --partial "the merge returned 1"
  assert_output --partial "TARGET kept"
  _assert_no_credential_in_output
  [ ! -s "${ENV_LOG}" ] || { echo "a cat of a credential or the yq of the write ran ($(wc -l < "${ENV_LOG}") lines logged)" >&2; return 1; }
  cmp "${work}" "${RW}/m.yaml" || { echo "the manifest changed" >&2; return 1; }
}

@test "kubeone::_yq_edit stops when the caller has a readonly nameref named _ye_out, and runs no yq" {
  # `local +x ... _ye_out` fails over a readonly nameref of the caller. The
  # capture of yq's output would then go through the reference into the
  # exported TARGET: the manifest, with its credentials.
  local stubs="${BATS_TEST_TMPDIR}/stubs" work="${RW}/.kubeone.yaml.work"
  _count_stubs "${stubs}" '.x = 1'
  printf 'auth:\n  username: fixture-user-1\n  password: fixture-password-1\n' > "${work}"
  cp "${work}" "${BATS_TEST_TMPDIR}/work.before"
  local saved_path="${PATH}"
  PATH="${stubs}:${PATH}"
  run bash -c 'import() { :; }
source "$2/utils/verbose.sh"; source "$2/drivers/kubeone/config"
export TARGET=placeholder
declare -nr _ye_out=TARGET
kubeone::_yq_edit "$1" ".x = 1"
echo "the edit returned $?"
if [[ "${TARGET}" == placeholder ]]; then echo "TARGET kept"; else echo "TARGET changed"; fi' bash "${work}" "${_PROJECT_ROOT}/.lok8s"
  PATH="${saved_path}"
  assert_success
  assert_output --partial "kubeone::_yq_edit: a local cannot be declared (a readonly name)"
  assert_output --partial "the edit returned 1"
  assert_output --partial "TARGET kept"
  _assert_no_credential_in_output
  [ ! -s "${ENV_LOG}" ] || { echo "yq ran ($(wc -l < "${ENV_LOG}") lines logged)" >&2; return 1; }
  cmp "${work}" "${BATS_TEST_TMPDIR}/work.before" || { echo "the manifest changed" >&2; return 1; }
}

@test "after a registry merge that succeeds, the caller keeps set -a and its exported names with their values" {
  # No signal: the call returns. Both functions turn allexport off with
  # `local -`, so it is on again after the return, and their locals
  # (local +x) leave the caller's exported variables as they were.
  _registry_fixture 1
  local work="${RW}/.kubeone.yaml.work"
  cp "${RW}/m.yaml" "${work}"
  run bash -c 'import() { :; }
source "$3/utils/verbose.sh"; source "$3/drivers/kubeone/config"
export RUSER=placeholder RPASS=placeholder username=placeholder password=placeholder _ye_out=placeholder
set -a
kubeone::_inject_registry_auth "$1" "$2"
echo "the merge returned $?"
if [[ $- == *a* ]]; then echo "allexport: on"; else echo "allexport: off"; fi
for n in RUSER RPASS username password _ye_out; do
  if [[ "$(declare -p "${n}" 2>/dev/null)" == "declare -x ${n}="* ]]; then x=exported; else x="not exported"; fi
  if [[ "${!n-}" == placeholder ]]; then v=placeholder; else v="another value"; fi
  echo "${n}: ${x}, ${v}"
done' bash "${work}" "${CY}" "${_PROJECT_ROOT}/.lok8s"
  assert_success
  _assert_no_credential_in_output
  assert_output "the merge returned 0
allexport: on
RUSER: exported, placeholder
RPASS: exported, placeholder
username: exported, placeholder
password: exported, placeholder
_ye_out: exported, placeholder"
  _assert_credentials_written "${work}" 1
}

# _registry_password <value>: the fixture password of registry1.example.com
# (after _registry_fixture 1) is now <value>.
_registry_password() {
  printf '%s' "${1}" > "${PATH_CLUSTERS}/ko.cloud/secrets/Secret.fixture-pull-1.provisioning.password"
}

# _written <field> <value>: "true" when the registry merge wrote <value> as
# registry1.example.com's auth.<field>. No value is printed.
_written() {
  yq -r ".containerRuntime.containerd.registries.\"registry1.example.com\".auth.${1} == \"${2}\"" "${work}"
}

# _need_localvar_inherit: skip the case when this bash has no
# `shopt localvar_inherit` (bash 5.0 and later have it).
_need_localvar_inherit() {
  bash -c 'shopt -s localvar_inherit' 2>/dev/null || skip "this bash has no shopt localvar_inherit"
}

@test "the registry merge keeps the password out of an arithmetic error under localvar_inherit and a caller's declare -i" {
  # With localvar_inherit (BASHOPTS can turn it on), a local inherits the
  # attributes of the caller's variable of the same name: with -i, the
  # assignment of the password is arithmetic, and the error quotes it.
  # The fixture password holds a ':' so that the arithmetic fails.
  _need_localvar_inherit
  _registry_fixture 1
  _registry_password 'fixture-password-1:x'
  local work="${RW}/.kubeone.yaml.work"
  cp "${RW}/m.yaml" "${work}"
  run bash -c 'import() { :; }
source "$3/utils/verbose.sh"; source "$3/drivers/kubeone/config"
shopt -s localvar_inherit
declare -i password=0
kubeone::_inject_registry_auth "$1" "$2"
echo "the merge returned $?"' bash "${work}" "${CY}" "${_PROJECT_ROOT}/.lok8s"
  _assert_no_credential_in_output
  assert_success
  assert_output "the merge returned 0"
  run _written password 'fixture-password-1:x'
  assert_output "true"
  run _written username 'fixture-user-1'
  assert_output "true"
}

@test "kubeone::_yq_edit keeps the manifest out of an arithmetic error under localvar_inherit and a caller's declare -i _ye_out" {
  _need_localvar_inherit
  local work="${RW}/.kubeone.yaml.work"
  printf 'auth:\n  username: fixture-user-1\n  password: fixture-password-1\n' > "${work}"
  run bash -c 'import() { :; }
source "$2/utils/verbose.sh"; source "$2/drivers/kubeone/config"
shopt -s localvar_inherit
declare -i _ye_out=0
kubeone::_yq_edit "$1" ".x = 1"
echo "the edit returned $?"' bash "${work}" "${_PROJECT_ROOT}/.lok8s"
  _assert_no_credential_in_output
  [[ "${output}" != *auth* ]] || { echo "manifest text is in the output" >&2; return 1; }
  assert_success
  assert_output "the edit returned 0"
  run yq -r '.x == 1 and .auth.username == "fixture-user-1" and .auth.password == "fixture-password-1"' "${work}"
  assert_output "true"
}

@test "the registry merge writes the credentials unchanged under localvar_inherit and a caller's declare -u and -l" {
  # With localvar_inherit, a caller's -u or -l would change the case of
  # the username, the password or the captured manifest, without an error.
  # Two runs: the names that are -u in the first run are -l in the second.
  # Both credentials hold upper and lower case letters.
  _need_localvar_inherit
  _registry_fixture 1
  _registry_password 'fixture-Password-1'
  printf '%s' 'fixture-User-1' > "${PATH_CLUSTERS}/ko.cloud/secrets/Secret.fixture-pull-1.provisioning.username"
  local work="${RW}/.kubeone.yaml.work" upper lower
  for upper in 'username _ye_out' 'password'; do
    lower='password'
    [[ "${upper}" == 'password' ]] && lower='username _ye_out'
    cp "${RW}/m.yaml" "${work}"
    run bash -c 'import() { :; }
source "$3/utils/verbose.sh"; source "$3/drivers/kubeone/config"
shopt -s localvar_inherit
declare -u $4
declare -l $5
kubeone::_inject_registry_auth "$1" "$2"
echo "the merge returned $?"' bash "${work}" "${CY}" "${_PROJECT_ROOT}/.lok8s" "${upper}" "${lower}"
    [[ "${output}" != *[Ff][Ii][Xx][Tt][Uu][Rr][Ee]* ]] || { echo "a fixture credential is in the output" >&2; return 1; }
    assert_success
    assert_output "the merge returned 0"
    run _written username 'fixture-User-1'
    assert_output "true"
    run _written password 'fixture-Password-1'
    assert_output "true"
  done
}

# _registry_stops <message part> <declare arguments> <shell options>: the
# registry merge in a child bash, with `declare <declare arguments>` in the
# caller (no declare when empty). With "localvar_inherit" in <shell options>
# the child turns that shopt on; with "no-compgen" it turns the compgen
# builtin off (`enable -n compgen`), as in a bash without programmable
# completion. The merge must return 1 with <message part>, before a cat of
# a credential file and before the yq of the write (the stubs of
# _count_stubs log both), and leave the manifest as it was (sha256).
_registry_stops() {
  _registry_fixture 1
  local stubs="${BATS_TEST_TMPDIR}/stubs" work="${RW}/.kubeone.yaml.work" before
  _count_stubs "${stubs}" 'strenv(RUSER)'
  cp "${RW}/m.yaml" "${work}"
  before=$(sha256sum < "${work}")
  local saved_path="${PATH}"
  PATH="${stubs}:${PATH}"
  run bash -c 'import() { :; }
source "$3/utils/verbose.sh"; source "$3/drivers/kubeone/config"
[[ $5 != *localvar_inherit* ]] || shopt -s localvar_inherit
[[ $5 != *no-compgen* ]] || enable -n compgen
[[ -z $4 ]] || declare $4
kubeone::_inject_registry_auth "$1" "$2"
echo "the merge returned $?"' bash "${work}" "${CY}" "${_PROJECT_ROOT}/.lok8s" "${2}" "${3}"
  PATH="${saved_path}"
  assert_success
  assert_output --partial "${1}"
  assert_output --partial "the merge returned 1"
  _assert_no_credential_in_output
  [ ! -s "${ENV_LOG}" ] || { echo "a cat of a credential or the yq of the write ran ($(wc -l < "${ENV_LOG}") lines logged)" >&2; return 1; }
  [[ "$(sha256sum < "${work}")" == "${before}" ]] || { echo "the manifest changed" >&2; return 1; }
}

# _registry_array_case <declare arguments> <name> [<shell options>]: the
# registry merge stops (_registry_stops) because compgen -A arrayvar lists
# an array named <name>, the first of username, password, RUSER and RPASS
# that is an array. <shell options> is "localvar_inherit" when omitted. The
# scan sees only that an array of that name is in scope, not why, so the
# message names no cause (no localvar_inherit).
_registry_array_case() {
  local opts="${3-localvar_inherit}"
  [[ "${opts}" != *localvar_inherit* ]] || _need_localvar_inherit
  _registry_stops "kubeone::_inject_registry_auth: an array named ${2} is visible in the caller's scope (compgen -A arrayvar lists it)" "${1}" "${opts}"
  refute_output --partial "localvar_inherit"
}

@test "the registry merge stops before it reads a credential when the caller has indexed arrays RUSER and RPASS under localvar_inherit" {
  _registry_array_case '-a RUSER RPASS' RUSER
}

@test "the registry merge stops before it reads a credential when the caller has associative arrays RUSER and RPASS under localvar_inherit" {
  _registry_array_case '-A RUSER RPASS' RUSER
}

@test "the registry merge stops before it reads a credential when the caller has arrays username and password under localvar_inherit" {
  _registry_array_case '-a username password' username
}

# One name a case: only that name is an array of the caller, so each empty
# value on the local line of the registry merge has its own case. The
# caller's array is declared and never assigned. compgen -A arrayvar lists
# only a set array, so a local that takes such an array is listed only
# after its empty value. A caller's array assigned with no element (=())
# is listed with or without the empty value; the last case checks that
# the merge refuses it too.
@test "the registry merge stops before it reads a credential when only username is an indexed array of the caller, never assigned, under localvar_inherit" {
  _registry_array_case '-a username' username
}

@test "the registry merge stops before it reads a credential when only password is an indexed array of the caller, never assigned, under localvar_inherit" {
  _registry_array_case '-a password' password
}

@test "the registry merge stops before it reads a credential when only RUSER is an indexed array of the caller, never assigned, under localvar_inherit" {
  _registry_array_case '-a RUSER' RUSER
}

@test "the registry merge stops before it reads a credential when only RPASS is an indexed array of the caller, never assigned, under localvar_inherit" {
  _registry_array_case '-a RPASS' RPASS
}

@test "the registry merge stops before it reads a credential when only RPASS is an associative array of the caller, never assigned, under localvar_inherit" {
  _registry_array_case '-A RPASS' RPASS
}

@test "the registry merge stops before it reads a credential when RUSER is an indexed array of the caller with no element (=()) under localvar_inherit" {
  _registry_array_case '-a RUSER=()' RUSER
}

@test "the registry merge stops before it reads a credential when a plain local RUSER hides a set array RUSER of the caller (no localvar_inherit)" {
  # Without localvar_inherit the local RUSER is a plain variable, but
  # compgen -A arrayvar also lists the caller's array that it hides. The
  # merge stops (fail closed), and the message says what the scan saw.
  _registry_array_case '-a RUSER=(x)' RUSER ''
}

@test "the registry merge stops before it reads a credential in a bash without compgen" {
  # Without compgen the arrays in scope cannot be listed, so the merge
  # cannot check its names and stops (fail closed).
  _registry_stops "kubeone::_inject_registry_auth: the arrays in scope cannot be listed (compgen -A arrayvar failed" '' no-compgen
}

@test "kubeone::_yq_edit refuses an array as a name argument, and runs no yq" {
  # Bash exports no array, so yq would get an empty strenv() for it.
  _yq_log_stub
  local -a FIXTURE_LIST=(x)
  local -A FIXTURE_MAP=([k]=x)
  _assert_name_refused 'FIXTURE_LIST' "kubeone::_yq_edit: an array named FIXTURE_LIST is visible in the caller's scope (compgen -A arrayvar lists it)"
  _assert_name_refused 'FIXTURE_MAP' "kubeone::_yq_edit: an array named FIXTURE_MAP is visible in the caller's scope (compgen -A arrayvar lists it)"
  # Anti-vacuity of the whole-name match: arrays whose names start or end
  # with the name of a scalar do not make the scalar refused. It reaches yq.
  local FIXTURE_S=9
  local -a FIXTURE_SS=(x) XFIXTURE_S=(y)
  : > "${YQ_LOG}"
  local saved_path="${PATH}"
  PATH="${YQ_STUBS}:${saved_path}"
  run kubeone::_yq_edit "${RW}/m.yaml" '.x = strenv(FIXTURE_S)' FIXTURE_S
  PATH="${saved_path}"
  assert_success
  [ -s "${YQ_LOG}" ] || { echo "the stub logged no yq run" >&2; return 1; }
  run yq -r '.x' "${RW}/m.yaml"
  assert_output "9"
}

@test "kubeone::_yq_edit and kubeone::_yq_replace edit without names in a bash without compgen, and stop with a name" {
  # A bash without programmable completion has no compgen builtin. The
  # child bash turns the builtin off with `enable -n compgen`; then a call
  # of compgen fails with "command not found" (127), as in such a bash. The
  # inventory edits (kubeone::_yq_replace) and the audit-log and OIDC
  # merges pass no names, so they need no compgen. A name cannot be
  # checked without it: that call stops before yq runs (fail closed).
  _yq_log_stub
  : > "${YQ_LOG}"
  local saved_path="${PATH}"
  PATH="${YQ_STUBS}:${saved_path}"
  run bash -c 'import() { :; }
source "$2/utils/verbose.sh"; source "$2/drivers/kubeone/config"
enable -n compgen || echo "enable -n compgen failed"
if compgen -A arrayvar >/dev/null 2>&1; then echo "compgen still runs"; fi
kubeone::_yq_edit "$1" ".x = 1"
echo "the edit without names returned $?"
kubeone::_yq_replace "$1" ".y = 2"
echo "the replace returned $?"
FIXTURE_N=3
kubeone::_yq_edit "$1" ".z = strenv(FIXTURE_N)" FIXTURE_N
echo "the edit with a name returned $?"' bash "${RW}/m.yaml" "${_PROJECT_ROOT}/.lok8s"
  PATH="${saved_path}"
  assert_success
  refute_output --partial "enable -n compgen failed"
  refute_output --partial "compgen still runs"
  assert_output --partial "the edit without names returned 0"
  assert_output --partial "the replace returned 0"
  assert_output --partial "kubeone::_yq_edit: the arrays in scope cannot be listed (compgen -A arrayvar failed"
  assert_output --partial "the edit with a name returned 1"
  # yq ran for the two edits without names only.
  [ "$(wc -l < "${YQ_LOG}")" -eq 2 ] || { echo "want 2 yq runs, got $(wc -l < "${YQ_LOG}")" >&2; return 1; }
  run yq -r '[.x, .y, (.z // "unset")] | join(",")' "${RW}/m.yaml"
  assert_output "1,2,unset"
  _assert_only "${RW}" m.yaml
}

@test "the registry merge goes through when the caller has arrays whose names hold a checked name, and a scalar RUSER" {
  # The array check matches whole names: RUSERS, XRUSER, usernames and
  # xpassword are not RUSER, username or password.
  _registry_fixture 1
  local work="${RW}/.kubeone.yaml.work"
  cp "${RW}/m.yaml" "${work}"
  run bash -c 'import() { :; }
source "$3/utils/verbose.sh"; source "$3/drivers/kubeone/config"
declare -a RUSERS=(x) XRUSER=(y) usernames=(z) xpassword=(w)
RUSER=placeholder
kubeone::_inject_registry_auth "$1" "$2"
echo "the merge returned $?"' bash "${work}" "${CY}" "${_PROJECT_ROOT}/.lok8s"
  _assert_no_credential_in_output
  assert_success
  assert_output "the merge returned 0"
  _assert_credentials_written "${work}" 1
}

@test "under localvar_inherit, the registry merge leaves the target of a caller's nameref RUSER as it was" {
  # The empty initial values of the locals (username='' password=''
  # RUSER='' RPASS='') must not write through a nameref of the caller.
  # Bash does not give a local the nameref attribute of the caller's
  # variable.
  _need_localvar_inherit
  _registry_fixture 1
  local work="${RW}/.kubeone.yaml.work"
  cp "${RW}/m.yaml" "${work}"
  run bash -c 'import() { :; }
source "$3/utils/verbose.sh"; source "$3/drivers/kubeone/config"
shopt -s localvar_inherit
target=keep
declare -n RUSER=target
kubeone::_inject_registry_auth "$1" "$2"
echo "the merge returned $?"
echo "target: ${target}"' bash "${work}" "${CY}" "${_PROJECT_ROOT}/.lok8s"
  _assert_no_credential_in_output
  assert_success
  assert_output "the merge returned 0
target: keep"
  _assert_credentials_written "${work}" 1
}
