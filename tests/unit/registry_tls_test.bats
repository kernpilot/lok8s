#!/usr/bin/env bats
# registry_tls_test.bats — unit tests for TLS registries (spec.registries.tls,
# default true). Covers config parsing, the .registries.json tls/port fields,
# query helpers, registry config http-block rendering, containerd certs.d output,
# the Secret-plugin-driven registry cert (SAN list + extraction), the untrusted-CA
# nudge, and image-lib TLS detection. No real docker calls: docker is
# stubbed; the Secret plugin is stubbed with a fake exec. The stub mints a
# real leaf with openssl (leaf.sh), as the checks of the cert in the volume
# read its names and its key through openssl.

setup() {
  load "../test_helper"
  setup_tmpdir

  export PATH_BASE="${BATS_TEST_TMPDIR}"

  import() { :; }
  export -f import

  source "${_PROJECT_ROOT}/.lok8s/utils/verbose.sh"
  # The registry TLS mint runs the no-mint check of libs/build (its import
  # is stubbed too).
  source "${_PROJECT_ROOT}/.lok8s/libs/build"

  mkdir -p "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev"
  mkdir -p "${BATS_TEST_TMPDIR}/.kubeconfig"
  mkdir -p "${BATS_TEST_TMPDIR}/.lok8s/drivers/lo/cluster/registry"
  mkdir -p "${BATS_TEST_TMPDIR}/.lok8s/drivers/lo/cluster/coredns"
  vendor_lo_utils

  echo 'kind: Cluster' > "${BATS_TEST_TMPDIR}/.lok8s/drivers/lo/cluster/config.yaml"
  echo '{}' > "${BATS_TEST_TMPDIR}/.lok8s/drivers/lo/cluster/coredns/corefile.yaml"
  echo '{}' > "${BATS_TEST_TMPDIR}/.lok8s/drivers/lo/cluster/coredns/expose.yaml"
  echo '[]' > "${BATS_TEST_TMPDIR}/.lok8s/drivers/lo/cluster/coredns/patch.json"

  # Copy the REAL registry config files so render tests exercise the
  # shipped http: blocks, not stubs.
  cp "${_PROJECT_ROOT}/.lok8s/drivers/lo/cluster/registry/build.yaml" \
     "${BATS_TEST_TMPDIR}/.lok8s/drivers/lo/cluster/registry/build.yaml"
  cp "${_PROJECT_ROOT}/.lok8s/drivers/lo/cluster/registry/cache.yaml" \
     "${BATS_TEST_TMPDIR}/.lok8s/drivers/lo/cluster/registry/cache.yaml"
  cp "${_PROJECT_ROOT}/.lok8s/drivers/lo/cluster/registry/mirror.yaml" \
     "${BATS_TEST_TMPDIR}/.lok8s/drivers/lo/cluster/registry/mirror.yaml"
  for r in io-docker io-quay io-k8s io-ghcr; do
    echo "version: 0.1" > "${BATS_TEST_TMPDIR}/.lok8s/drivers/lo/cluster/registry/${r}.yaml"
  done
}

teardown() {
  teardown_tmpdir
}

# A slot-50 TLS-enabled spec written into the per-test clusters dir.
_write_tls_spec() {
  local tls="${1:-true}"
  cat > "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml" <<YAML
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: test-tls
spec:
  cluster:
    domain: test.lok8s.dev
  network:
    name: lok8s
    cidr: "10.125.50.0/24"
  registries:
    tls: ${tls}
    shared:
      enabled: true
      network:
        name: lok8s-registries
        cidr: "10.125.200.0/24"
    mirrors:
      - name: io-docker
        url: https://registry-1.docker.io
  runtime: kind
  bootstrap: []
YAML
}

# ── Config knob: spec.registries.tls ─────────────────────

@test "tls: defaults to true when spec.registries.tls is absent" {
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${FIXTURES_DIR}/lo-cluster-shared.lok8s.yaml"
  [ "${LOK8S_REGISTRY_TLS}" = "true" ]
  [ "${LOK8S_REGISTRY_PORT}" = "443" ]
}

@test "tls: true is parsed and sets port 443" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  [ "${LOK8S_REGISTRY_TLS}" = "true" ]
  [ "${LOK8S_REGISTRY_PORT}" = "443" ]
}

@test "tls: false keeps port 80" {
  _write_tls_spec false
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  [ "${LOK8S_REGISTRY_TLS}" = "false" ]
  [ "${LOK8S_REGISTRY_PORT}" = "80" ]
}

@test "tls: non-boolean value is rejected" {
  cat > "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: test-bad-tls
spec:
  cluster:
    domain: test.lok8s.dev
  network:
    name: lok8s
    cidr: "10.125.50.0/24"
  registries:
    tls: "maybe"
    shared:
      enabled: true
      network:
        name: lok8s-registries
        cidr: "10.125.200.0/24"
    mirrors:
      - name: io-docker
        url: https://registry-1.docker.io
  runtime: kind
  bootstrap: []
YAML
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  run lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  assert_failure
  assert_output --partial "spec.registries.tls must be true or false"
}

# ── .registries.json fields + query helpers ──────────────

@test "json: tls and port recorded in .registries.json" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  run jq -r '.tls' "${LOK8S_REGISTRY_JSON}"
  assert_output "true"
  run jq -r '.port' "${LOK8S_REGISTRY_JSON}"
  assert_output "443"
}

@test "registry::is_tls reflects the JSON" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  run registry::is_tls
  assert_success

  _write_tls_spec false
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  run registry::is_tls
  assert_failure
}

@test "registry::port returns the configured port" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  run registry::port
  assert_output "443"
}

@test "registry::url uses https in TLS mode, http otherwise" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  run registry::url "10.125.50.101"
  assert_output "https://10.125.50.101"

  _write_tls_spec false
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  run registry::url "10.125.50.101"
  assert_output "http://10.125.50.101"
}

# ── Registry config http-block rendering ─────────────────

@test "render_registry_config: TLS mode emits :443 + tls block" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"

  local out
  out=$(lo::render_registry_config \
    "${BATS_TEST_TMPDIR}/.lok8s/drivers/lo/cluster/registry/build.yaml" "")
  echo "${out}" | grep -q "addr: :443"
  echo "${out}" | grep -q "certificate: /etc/registry/certs/tls.crt"
  echo "${out}" | grep -q "key: /etc/registry/certs/tls.key"
  # The original :80 listener must be gone.
  ! echo "${out}" | grep -q "addr: :80"
}

@test "render_registry_config: plain mode emits :80, no tls block" {
  _write_tls_spec false
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"

  local out
  out=$(lo::render_registry_config \
    "${BATS_TEST_TMPDIR}/.lok8s/drivers/lo/cluster/registry/build.yaml" "")
  echo "${out}" | grep -q "addr: :80"
  ! echo "${out}" | grep -q "tls:"
  ! echo "${out}" | grep -q "addr: :443"
}

@test "render_registry_config: mirror keeps proxy.remoteurl under TLS" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"

  local out
  out=$(lo::render_registry_config \
    "${BATS_TEST_TMPDIR}/.lok8s/drivers/lo/cluster/registry/mirror.yaml" \
    "https://registry-1.docker.io")
  echo "${out}" | grep -q "remoteurl: https://registry-1.docker.io"
  echo "${out}" | grep -q "addr: :443"
}

# ── containerd certs.d output ────────────────────────────

@test "write_certs_d: TLS mode emits https + ca reference, copies rootCA" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"

  # write_certs_d resolves the dev CA from CAROOT directly (binary-free).
  local fake_caroot="${BATS_TEST_TMPDIR}/caroot"
  mkdir -p "${fake_caroot}"
  echo "FAKE-CA" > "${fake_caroot}/rootCA.pem"
  export CAROOT="${fake_caroot}"

  export DOMAIN_NAME="test.lok8s.dev"
  lo::write_certs_d

  local certs_d="${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/.containerd/certs.d"
  # rootCA copied into the certs.d tree
  [ -f "${certs_d}/.ca/rootCA.pem" ]
  run cat "${certs_d}/.ca/rootCA.pem"
  assert_output "FAKE-CA"

  # build registry hostname entry: https + ca, no skip_verify
  run cat "${certs_d}/lok8s.local/hosts.toml"
  assert_output --partial 'server = "https://10.125.50.101"'
  assert_output --partial 'ca = "/etc/containerd/certs.d/.ca/rootCA.pem"'
  refute_output --partial "skip_verify"

  # direct IP entry also https + ca
  run cat "${certs_d}/10.125.50.101/hosts.toml"
  assert_output --partial 'server = "https://10.125.50.101"'
  assert_output --partial "ca ="
}

@test "write_certs_d: plain mode keeps http + skip_verify, no .ca dir" {
  _write_tls_spec false
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"

  export DOMAIN_NAME="test.lok8s.dev"
  lo::write_certs_d

  local certs_d="${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/.containerd/certs.d"
  [ ! -d "${certs_d}/.ca" ]
  run cat "${certs_d}/lok8s.local/hosts.toml"
  assert_output --partial 'server = "http://10.125.50.101"'
  assert_output --partial "skip_verify = true"
  refute_output --partial "ca ="
}

# ── registry cert via the Secret plugin ──────────────────

# Write a fake Secret-plugin exec into a plugin home and export KUSTOMIZE_PLUGIN_HOME.
# It captures the manifest on stdin (to assert cert.hosts) and emits a k8s Secret
# with dummy base64 tls.crt/tls.key — what lo::registries_tls_cert extracts.
# For --capabilities it counts the probe in plugin-probes and prints
# ${STUB_CAPS} (the no-mint check). A mint writes a real leaf for the
# cert.hosts of the manifest (leaf.sh) into ${BATS_TEST_TMPDIR}/plugin and
# emits it: each mint makes a new key. It writes into plugin-lock whether
# another run holds the lock of its PATH_SECRETS (held, free or none).
_stub_secret_plugin() {
  local plugin_home="${BATS_TEST_TMPDIR}/.kustomize"
  _write_leaf_script
  mkdir -p "${plugin_home}/secrets.lok8s.dev/v1/secret"
  cat > "${plugin_home}/secrets.lok8s.dev/v1/secret/Secret" <<STUB
#!/usr/bin/env bash
if [[ "\${1:-}" == --capabilities ]]; then
  echo probe >> "${BATS_TEST_TMPDIR}/plugin-probes"
  printf '%s' "\${STUB_CAPS-}"
  exit 0
fi
cat > "${BATS_TEST_TMPDIR}/plugin-manifest.yaml"
printf 'keys-only=%s\n' "\${LOK8S_INTERNAL_SECRETS_KEYS_ONLY-<unset>}" > "${BATS_TEST_TMPDIR}/plugin-env"
lockstate=none
if [[ -n "\${PATH_SECRETS:-}" ]] && exec {lfd}<"\${PATH_SECRETS}"; then
  if flock -n "\${lfd}"; then lockstate=free; else lockstate=held; fi
  exec {lfd}<&-
fi
echo "\${lockstate}" > "${BATS_TEST_TMPDIR}/plugin-lock"
# SWAP_IN_PLUGIN=<aside>: the scratch dir goes to <aside>, and another
# directory takes its place (see _swap_scratch).
if [[ -n "\${SWAP_IN_PLUGIN:-}" && -n "\${PATH_SECRETS:-}" ]]; then
  mv -- "\${PATH_SECRETS}" "\${SWAP_IN_PLUGIN}" && mkdir -- "\${PATH_SECRETS}" || exit 1
  for f in tls.crt tls.key .sans; do
    printf ATTACKER > "\${PATH_SECRETS}/\${f}" && chmod 0640 "\${PATH_SECRETS}/\${f}" || exit 1
  done
  printf '%s\n' "\${PATH_SECRETS}" > "\${SWAP_IN_PLUGIN}.path"
fi
mapfile -t hosts < <(yq -r '.cert.hosts[]' "${BATS_TEST_TMPDIR}/plugin-manifest.yaml")
"${BATS_TEST_TMPDIR}/leaf.sh" "${BATS_TEST_TMPDIR}/plugin" "\${hosts[@]}" || exit 1
printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: registries-tls\n  namespace: lok8s-system\ntype: kubernetes.io/tls\ndata:\n  tls.crt: %s\n  tls.key: %s\n' "\$(base64 -w0 < "${BATS_TEST_TMPDIR}/plugin/tls.crt")" "\$(base64 -w0 < "${BATS_TEST_TMPDIR}/plugin/tls.key")"
STUB
  chmod +x "${plugin_home}/secrets.lok8s.dev/v1/secret/Secret"
  export KUSTOMIZE_PLUGIN_HOME="${plugin_home}"
  # No PATH_SECRETS: the mint hands the plugin a scratch store of its own.
  unset PATH_SECRETS
}

# _write_leaf_script: ${BATS_TEST_TMPDIR}/leaf.sh <dir> <name>... writes a
# self-signed leaf with an EC key as <dir>/tls.crt and <dir>/tls.key. A
# name with a colon goes to openssl as it is (URI:x, DNS:x), a dotted quad
# is an IP address, each other name a DNS name. openssl is the one of the
# test PATH, found once here. LEAF_KEY picks the key type: p256 (the
# default), p384, p224, rsa, ed25519 or ed448 (Go: realLeafOf).
_write_leaf_script() {
  local openssl_bin
  openssl_bin="$(command -v openssl)" || { echo "the registry TLS tests need openssl" >&2; return 1; }
  cat > "${BATS_TEST_TMPDIR}/leaf.sh" <<LEAF
#!/usr/bin/env bash
set -euo pipefail
dir="\${1}"
shift
san=""
for name in "\$@"; do
  if [[ "\${name}" == *:* ]]; then san+="\${name},"
  elif [[ "\${name}" =~ ^[0-9]+([.][0-9]+){3}\$ ]]; then san+="IP:\${name},"
  else san+="DNS:\${name},"
  fi
done
case "\${LEAF_KEY:-p256}" in
  p256) key=(-newkey ec -pkeyopt ec_paramgen_curve:P-256) ;;
  p384) key=(-newkey ec -pkeyopt ec_paramgen_curve:P-384) ;;
  p224) key=(-newkey ec -pkeyopt ec_paramgen_curve:P-224) ;;
  rsa) key=(-newkey rsa:2048) ;;
  ed25519 | ed448) key=(-newkey "\${LEAF_KEY}") ;;
  *) echo "leaf.sh: no key type \${LEAF_KEY}" >&2; exit 1 ;;
esac
args=(req -x509 "\${key[@]}" -nodes -days 2 -subj /CN=registry
  -keyout "\${dir}/tls.key" -out "\${dir}/tls.crt")
[[ -z "\${san}" ]] || args+=(-addext "subjectAltName=\${san%,}")
mkdir -p "\${dir}"
"${openssl_bin}" "\${args[@]}" 2>/dev/null
LEAF
  chmod +x "${BATS_TEST_TMPDIR}/leaf.sh"
}

# _leaf <dir> <name>...: a real leaf for the names into <dir> (leaf.sh).
_leaf() { "${BATS_TEST_TMPDIR}/leaf.sh" "$@"; }

# _plugin_file <name>: what the stub plugin emitted at its last mint.
_plugin_file() { cat "${BATS_TEST_TMPDIR}/plugin/${1}"; }

# A file-backed fake docker for the cert volume: volumes are directories
# under ${FAKE_VOL}, `container create` binds a container to a volume,
# `cp` moves files in (`cp - <ctr>:/etc/registry/certs`, a tar stream on
# stdin, extracted entry by entry with its mode) and out (from a container,
# as a tar stream on stdout), `inspect` answers the Mounts template, `restart`
# succeeds. A copy into a container from a path on the host fails. Every
# argv is logged to ${DOCKER_LOG}, and each entry of a stream in to
# ${FAKE_VOL}/cp-entries as "<mode> <uid>/<gid> <name>". With
# FAIL_CP_INTO=<file>, the stream fails at that entry, after the entries
# before it (a store that stops halfway).
_stub_docker() {
  export FAKE_VOL="${BATS_TEST_TMPDIR}/fake-docker"
  export DOCKER_LOG="${BATS_TEST_TMPDIR}/docker.log"
  mkdir -p "${FAKE_VOL}/volumes" "${FAKE_VOL}/containers"
  : > "${DOCKER_LOG}"
  docker() {
    echo "docker ${*}" >> "${DOCKER_LOG}"
    local cmd="${1}"
    shift
    case "${cmd}" in
      volume)
        case "${1}" in
          inspect) [[ -d "${FAKE_VOL}/volumes/${!#}" ]] ;;
          create)  mkdir -p "${FAKE_VOL}/volumes/${!#}" ;;
          rm)      rm -rf "${FAKE_VOL}/volumes/${!#}" ;;
        esac
        ;;
      container)
        # container create --name N --volume V:/etc/registry/certs IMAGE
        local -a argv=("${@}")
        local i name="" vol=""
        for (( i = 0; i < ${#argv[@]}; i++ )); do
          case "${argv[${i}]}" in
            --name)   name="${argv[$(( i + 1 ))]}" ;;
            --volume) vol="${argv[$(( i + 1 ))]%%:*}" ;;
          esac
        done
        mkdir -p "${FAKE_VOL}/volumes/${vol}"
        printf 'created\n\nvolume|%s\n' "${vol}" > "${FAKE_VOL}/containers/${name}"
        ;;
      cp)
        local src="${1}" dst="${2}" ctr file vol
        if [[ "${dst}" == "-" ]]; then
          ctr="${src%%:*}"; file="${src##*/}"
          vol=$(sed -n 3p "${FAKE_VOL}/containers/${ctr}" 2>/dev/null); vol="${vol#volume|}"
          [[ -f "${FAKE_VOL}/volumes/${vol}/${file}" ]] || return 1
          tar -cf - -C "${FAKE_VOL}/volumes/${vol}" "${file}"
        elif [[ "${src}" == "-" && "${dst#*:}" == /etc/registry/certs ]]; then
          local stream="${FAKE_VOL}/cp-stream.tar" mode owner size day time
          ctr="${dst%%:*}"
          vol=$(sed -n 3p "${FAKE_VOL}/containers/${ctr}" 2>/dev/null); vol="${vol#volume|}"
          [[ -d "${FAKE_VOL}/volumes/${vol}" ]] || return 1
          cat > "${stream}"
          while read -r mode owner size day time file; do
            echo "${mode} ${owner} ${file}" >> "${FAKE_VOL}/cp-entries"
            if [[ -n "${FAIL_CP_INTO:-}" && "${file}" == "${FAIL_CP_INTO}" ]]; then
              echo "Error response from daemon: no space left on device" >&2
              return 1
            fi
            tar -xpf "${stream}" -C "${FAKE_VOL}/volumes/${vol}" -- "${file}" || return 1
          done < <(tar --numeric-owner -tvf "${stream}")
        else
          echo "fake docker: lo copies into a container from a tar stream only: cp ${*}" >&2
          return 1
        fi
        ;;
      rm)      rm -f "${FAKE_VOL}/containers/${!#}" ;;
      restart) [[ -f "${FAKE_VOL}/containers/${!#}" ]] ;;
      inspect)
        local fmt="" target
        if [[ "${1}" == "-f" ]]; then fmt="${2}"; shift 2; fi
        target="${1}"
        [[ -f "${FAKE_VOL}/containers/${target}" ]] || return 1
        if [[ "${fmt}" == *"State.Status"* ]]; then
          sed -n 1p "${FAKE_VOL}/containers/${target}"
        elif [[ "${fmt}" == *"config-hash"* ]]; then
          sed -n 2p "${FAKE_VOL}/containers/${target}"
        elif [[ "${fmt}" == *".Mounts"* ]]; then
          local mount; mount=$(sed -n 3p "${FAKE_VOL}/containers/${target}")
          case "${mount}" in
            "volume|"*) echo "/etc/registry/certs|volume|${mount#volume|}|/var/lib/docker/volumes/${mount#volume|}/_data" ;;
            "bind|"*)   echo "/etc/registry/certs|bind||${mount#bind|}" ;;
          esac
        fi
        ;;
      run)
        local -a argv=("${@}")
        local i name="" mount="" hash=""
        for (( i = 0; i < ${#argv[@]}; i++ )); do
          case "${argv[${i}]}" in
            --name)   name="${argv[$(( i + 1 ))]}" ;;
            --label)  hash="${argv[$(( i + 1 ))]#lok8s.dev/config-hash=}" ;;
            --volume) [[ "${argv[$(( i + 1 ))]}" == *:/etc/registry/certs:* ]] && mount="volume|${argv[$(( i + 1 ))]%%:*}" ;;
          esac
        done
        printf 'running\n%s\n%s\n' "${hash}" "${mount}" > "${FAKE_VOL}/containers/${name}"
        ;;
    esac
  }
  export -f docker
}

# _vol_file <vol> <file> — the content of a fake volume entry.
_vol_file() { cat "${FAKE_VOL}/volumes/${1}/${2}"; }

# _armed <step>: 0 once, when ${BATS_TEST_TMPDIR}/armed names <step>. The
# file is empty after that. The wrappers of the scratch dir tests run in
# subshells too, so the state is a file.
_armed() {
  [[ "$(cat "${BATS_TEST_TMPDIR}/armed" 2>/dev/null)" == "${1}" ]] || return 1
  : > "${BATS_TEST_TMPDIR}/armed"
}

# _swap_scratch <aside>: the scratch dir of the run goes to <aside>, and a
# new directory takes its place, with tls.crt, tls.key and .sans that hold
# ATTACKER (mode 0640). Its path goes to <aside>.path.
_swap_scratch() {
  local s f
  s=$(compgen -G "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/.registry-tls-tmp.*") || return 1
  mv -- "${s}" "${1}" && mkdir -- "${s}" || return 1
  for f in tls.crt tls.key .sans; do
    printf ATTACKER > "${s}/${f}" && command chmod 0640 "${s}/${f}" || return 1
  done
  printf '%s\n' "${s}" > "${1}.path"
}

# _assert_swapped <case> <pathfile>: the run stopped at the scratch dir
# that changed (its path is in <pathfile>), and lo wrote, changed and
# removed nothing in the directory in its place.
_assert_swapped() {
  local domain_dir="${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev" s f
  assert_failure
  s=$(cat "${2}")
  assert_line "error: registry TLS: the scratch directory ${s} is not the directory that lo made, so lo stops. Next: check ${domain_dir}"
  assert_line "[warn] registry TLS: the scratch directory ${s} is not the directory that lo checked, so lo does not remove it. Next: check ${domain_dir}"
  for f in tls.crt tls.key .sans; do
    [ "$(cat "${s}/${f}")" = ATTACKER ] || { echo "${1}: lo wrote ${f} into the directory in the place of its scratch dir"; false; }
    [ "$(stat -c %a "${s}/${f}")" = 640 ] || { echo "${1}: lo changed the mode of ${f} in that directory"; false; }
  done
  [ "$(grep -c -F 'docker cp - ' "${DOCKER_LOG}")" -eq 0 ] || { echo "${1}: lo stored files"; false; }
}

# _pem <kind> <body> — the PEM block the stubs emit (the read-out accepts
# only a PEM CERTIFICATE / PEM block pair).
_pem() { printf -- '-----BEGIN %s-----\n%s\n-----END %s-----\n' "${1}" "$(printf '%s' "${2}" | base64)" "${1}"; }

@test "registries_tls_cert: mints into the volume through the io container, scratch store gone" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker

  run lo::registries_tls_cert test.lok8s.dev
  assert_success

  # The pair and the SAN set landed in the volume, nothing under .secrets.
  run _vol_file lok8s-registry-tls tls.crt
  assert_output "$(_plugin_file tls.crt)"
  run _vol_file lok8s-registry-tls tls.key
  assert_output "$(_plugin_file tls.key)"
  # The SAN set names only the local registry hosts: per entry the hostname
  # of a framework registry, then its IP. The mirror adds its IP only, not
  # its upstream domain. Go twin: TestRegistryTLSSANsNameOnlyTheLocalHosts.
  run _vol_file lok8s-registry-tls .sans
  assert_output $'lok8s.local\n10.125.50.101\nlok8s.cache\n10.125.50.102\n10.125.200.2'
  [ ! -e "${BATS_TEST_TMPDIR}/.secrets" ]

  # SANs handed to the plugin as cert.hosts: the same local hosts.
  run cat "${BATS_TEST_TMPDIR}/plugin-manifest.yaml"
  assert_output --partial "lok8s.local"
  assert_output --partial "lok8s.cache"
  assert_output --partial "10.125.50.101"
  assert_output --partial "10.125.50.102"
  refute_output --partial "docker.io"

  # The docker sequence, in order: inspect (absent), create the volume,
  # check the registry image (local in this stub: no pull), populate the
  # volume through the throwaway container, remove that container.
  run cat "${DOCKER_LOG}"
  assert_line --index 0 "docker volume inspect -f {{.Name}} lok8s-registry-tls"
  assert_line --index 1 "docker volume create lok8s-registry-tls"
  assert_line --index 2 "docker rm -f lok8s-registry-tls-io"
  assert_line --index 3 "docker image inspect -f {{.Id}} registry:2.8.3"
  assert_line --index 4 "docker container create --name lok8s-registry-tls-io --volume lok8s-registry-tls:/etc/registry/certs registry:2.8.3"
  assert_line --index 5 "docker cp - lok8s-registry-tls-io:/etc/registry/certs"
  assert_line --index 6 "docker rm -f lok8s-registry-tls-io"
  # One tar stream: the three files in this order, the owner 0:0, the key
  # 0600.
  run cat "${FAKE_VOL}/cp-entries"
  assert_output $'-rw-r--r-- 0/0 tls.crt\n-rw------- 0/0 tls.key\n-rw-r--r-- 0/0 .sans'
  [ "$(grep -c -F .registry-tls-tmp. "${DOCKER_LOG}")" -eq 0 ]
  # The scratch store under the domain dir is gone.
  run bash -c "ls -d '${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev'/.registry-tls-tmp.* 2>/dev/null"
  assert_output ""
}

# The mint writes real material, never a keys-only run: the Secret plugin's
# keys-only setting, exported as 1, reaches the plugin as 0 (Go: mintChildEnv).
@test "registries_tls_cert: the mint pins the Secret plugin's keys-only setting to 0" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  export LOK8S_INTERNAL_SECRETS_KEYS_ONLY=1 LOK8S_SECRETS_DISABLE=1

  run lo::registries_tls_cert test.lok8s.dev
  assert_success
  run cat "${BATS_TEST_TMPDIR}/plugin-env"
  assert_output "keys-only=0"
}

# With LOK8S_SECRETS_NO_MINT set, the mint refuses a Secret plugin without
# the no-mint run before it runs the plugin: an older plugin ignores the
# switch and mints (the leaf, and a CA in CAROOT when there is none). Go:
# TestRegistriesTLSMintChecksTheNoMintPlugin.
@test "lo::registry_tls_mint with no-mint refuses a Secret plugin without the no-mint run" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  export LOK8S_SECRETS_NO_MINT=1
  local caps
  for caps in $'dry-run\nkeys-only\n' ""; do
    rm -f "${BATS_TEST_TMPDIR}/plugin-probes"
    STUB_CAPS="${caps}" run lo::registries_tls_cert test.lok8s.dev
    assert_failure
    assert_output "[error] the Secret plugin .kustomize/secrets.lok8s.dev/v1/secret/Secret does not have the no-mint run (LOK8S_SECRETS_NO_MINT is set, and an older plugin ignores it and generates values): run 'lo toolchain install' to install the plugin of this lo"
    [ "$(cat "${BATS_TEST_TMPDIR}/plugin-probes")" = "probe" ]
    [ ! -e "${BATS_TEST_TMPDIR}/plugin-manifest.yaml" ] || { echo "the plugin minted"; return 1; }
    [ ! -e "${FAKE_VOL}/volumes/lok8s-registry-tls" ] || { echo "the volume was created"; return 1; }
  done
  # A plugin with the no-mint run mints.
  STUB_CAPS=$'dry-run\nkeys-only\nno-mint\n' run lo::registries_tls_cert test.lok8s.dev
  assert_success
  [ -s "${BATS_TEST_TMPDIR}/plugin-manifest.yaml" ]
}

# With the switch off, the mint does not probe the plugin. Go:
# TestRegistriesTLSMintNoMintOffDoesNotProbe.
@test "lo::registry_tls_mint with no-mint off does not probe the Secret plugin" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  export LOK8S_SECRETS_NO_MINT=false
  run lo::registries_tls_cert test.lok8s.dev
  assert_success
  [ ! -e "${BATS_TEST_TMPDIR}/plugin-probes" ] || { echo "the plugin was probed"; return 1; }
  [ -s "${BATS_TEST_TMPDIR}/plugin-manifest.yaml" ]
}

@test "registries_tls_cert: re-mint is skipped when the SAN set is unchanged; the key goes to openssl only" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker

  run lo::registries_tls_cert test.lok8s.dev
  assert_success
  rm -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml"   # detector: did the plugin run again?
  : > "${DOCKER_LOG}"

  run lo::registries_tls_cert test.lok8s.dev         # second call, same SANs
  assert_success
  [ ! -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml" ] # plugin NOT re-invoked
  run cat "${DOCKER_LOG}"
  refute_output --partial "docker volume create"
  assert_output --partial "docker cp lok8s-registry-tls-io:/etc/registry/certs/tls.crt -"
  assert_output --partial "docker cp lok8s-registry-tls-io:/etc/registry/certs/tls.key -"   # through a pipe to openssl
  assert_output --partial "docker cp lok8s-registry-tls-io:/etc/registry/certs/.sans -"
  [[ "${LO_REGISTRY_TLS_READ_CRT:-}" != *"PRIVATE KEY"* ]]
}

@test "registries_tls_cert: a volume with tls.crt but no tls.key re-mints; registries refuse it" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker

  lo::registries_tls_cert test.lok8s.dev
  rm -f "${FAKE_VOL}/volumes/lok8s-registry-tls/tls.key"
  LO_REGISTRY_TLS_CRT=""
  run lo::registries test.lok8s.dev "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  assert_failure
  assert_output --partial "holds no complete tls.crt + tls.key pair"

  rm -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml"
  : > "${DOCKER_LOG}"
  run lo::registries_tls_cert test.lok8s.dev
  assert_success
  [ -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml" ]          # re-minted
  [ -f "${FAKE_VOL}/volumes/lok8s-registry-tls/tls.key" ]
  run cat "${DOCKER_LOG}"
  refute_output --partial "docker volume create"
}

@test "registries_tls_cert: an empty, truncated or non-PEM entry in the volume counts as missing and re-mints" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  local vol="${FAKE_VOL}/volumes/lok8s-registry-tls" case
  for case in "tls.crt:" "tls.crt:garbage, not a certificate" "tls.crt:$(_pem 'PRIVATE KEY' X)" "tls.key:" "tls.key:garbage"; do
    lo::registries_tls_cert test.lok8s.dev
    printf '%s' "${case#*:}" > "${vol}/${case%%:*}"
    LO_REGISTRY_TLS_CRT=""
    run lo::registry_tls_read lok8s-registry-tls
    [ "${status}" -eq 1 ] || { echo "case ${case%%:*}: read-out accepted the damaged pair (rc ${status})"; false; }
    run lo::registries test.lok8s.dev "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
    assert_failure
    assert_output --partial "holds no complete tls.crt + tls.key pair"
    rm -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml"
    run lo::registries_tls_cert test.lok8s.dev
    assert_success
    [ -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml" ] || { echo "case ${case%%:*}: no re-mint"; false; }
    run _vol_file lok8s-registry-tls tls.crt
    assert_output "$(_plugin_file tls.crt)"
  done
}

@test "registries_tls_cert: a docker failure on the read-out is surfaced, not reported as 'no cert'" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  lo::registries_tls_cert test.lok8s.dev
  LO_REGISTRY_TLS_CRT=""
  _real_docker=$(declare -f docker)
  docker() {
    if [[ "${1}" == "container" && "${2}" == "create" ]]; then
      echo "Error response from daemon: no such image: registry:2.8.3" >&2
      return 1
    fi
    eval "${_real_docker/docker ()/_inner_docker ()}"
    _inner_docker "$@"
  }

  run lo::registries_tls_cert test.lok8s.dev
  assert_failure
  assert_output --partial "error: docker container create lok8s-registry-tls-io (volume lok8s-registry-tls) failed: Error response from daemon: no such image"
  run lo::registries test.lok8s.dev "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  assert_failure
  assert_output --partial "docker container create"
  refute_output --partial "holds no complete"
}

# The defect: docker prints the implicit-pull notice first and the cause
# after it. The report names the cause (the Go
# TestRegistriesTLSCertReportsTheCauseOfAFailedCreate).
@test "registries_tls_cert: a failed io-container create names the cause, not the implicit-pull notice" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  eval "_inner_docker() $(declare -f docker | tail -n +2)"
  docker() {
    if [[ "${1}" == "container" && "${2}" == "create" ]]; then
      echo "docker ${*}" >> "${DOCKER_LOG}"
      printf '%s\n' "Unable to find image 'registry:2.8.3' locally" \
        'Error response from daemon: Get "https://registry-1.docker.io/v2/": dial tcp: lookup registry-1.docker.io: i/o timeout' >&2
      return 125
    fi
    _inner_docker "$@"
  }

  run lo::registries_tls_cert test.lok8s.dev
  assert_failure
  assert_line 'error: docker container create lok8s-registry-tls-io (volume lok8s-registry-tls) failed: Error response from daemon: Get "https://registry-1.docker.io/v2/": dial tcp: lookup registry-1.docker.io: i/o timeout'
}

# The prod path on a fresh host: the image is not local, the pull fails
# twice, the third pull succeeds, then the io container is created.
@test "registries_tls_cert: the registry image is pulled with retries before the io container" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  eval "_inner_docker() $(declare -f docker | tail -n +2)"
  : > "${BATS_TEST_TMPDIR}/pulls"
  docker() {
    case "${1} ${2:-}" in
      "image inspect") echo "docker ${*}" >> "${DOCKER_LOG}"; return 1 ;;
      "pull "*)
        echo "docker ${*}" >> "${DOCKER_LOG}"
        echo x >> "${BATS_TEST_TMPDIR}/pulls"
        (( $(wc -l < "${BATS_TEST_TMPDIR}/pulls") > 2 )) && return 0
        echo "Error response from daemon: net/http: TLS handshake timeout" >&2
        return 1
        ;;
    esac
    _inner_docker "$@"
  }
  sleep() { echo "${1}" >> "${BATS_TEST_TMPDIR}/sleeps"; }

  run lo::registries_tls_cert test.lok8s.dev
  assert_success
  assert_line "[warn] docker pull registry:2.8.3 failed (attempt 2 of 4): Error response from daemon: net/http: TLS handshake timeout. Retrying in 5s."
  run cat "${BATS_TEST_TMPDIR}/sleeps"
  assert_output "$(printf '2\n5')"
  # The last pull comes right before the io container create.
  run grep -B1 '^docker container create ' "${DOCKER_LOG}"
  assert_line --index 0 "docker pull registry:2.8.3"
  run _vol_file lok8s-registry-tls tls.crt
  assert_output "$(_plugin_file tls.crt)"
}

@test "registries_tls_cert: a pull that fails every attempt stops the mint before the io container" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  eval "_inner_docker() $(declare -f docker | tail -n +2)"
  docker() {
    case "${1} ${2:-}" in
      "image inspect") echo "docker ${*}" >> "${DOCKER_LOG}"; return 1 ;;
      "pull "*)
        echo "docker ${*}" >> "${DOCKER_LOG}"
        echo "Error response from daemon: net/http: TLS handshake timeout" >&2
        return 1
        ;;
    esac
    _inner_docker "$@"
  }
  sleep() { :; }

  run lo::registries_tls_cert test.lok8s.dev
  assert_failure
  assert_line "error: docker pull registry:2.8.3 failed after 4 attempts: Error response from daemon: net/http: TLS handshake timeout"
  run grep -c '^docker container create ' "${DOCKER_LOG}"
  assert_output "0"
}

# The same table as the Go TestDockerErrSummary: both implementations print
# the same bytes.
@test "docker_err_summary: keeps the last lines that name the cause, masks URL credentials" {
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  local cause='Error response from daemon: Get "https://registry-1.docker.io/v2/": dial tcp: lookup registry-1.docker.io: i/o timeout'
  run lo::docker_err_summary ""
  assert_output ""
  run lo::docker_err_summary "${cause}"$'\n'
  assert_output "${cause}"
  run lo::docker_err_summary "Unable to find image 'registry:2.8.3' locally"$'\n'"docker: ${cause}"$'\n\n'"Run 'docker run --help' for more information"$'\n'
  assert_output "docker: ${cause}"
  run lo::docker_err_summary $'docker: Error response from daemon: Conflict.\nSee \'docker run --help\'.\n'
  assert_output "docker: Error response from daemon: Conflict."
  run lo::docker_err_summary $'one\ntwo  \r\n\t\nthree\nfour\n'
  assert_output "two | three | four"
  run lo::docker_err_summary 'Error response from daemon: Get "https://robot:s3cret@registry.example/v2/": proxyconnect tcp: http://u:p@proxy:3128 refused'
  assert_output 'Error response from daemon: Get "https://***@registry.example/v2/": proxyconnect tcp: http://***@proxy:3128 refused'
  run lo::docker_err_summary 'Get "https://u:p@ss@proxy.example:3128/v2/": EOF'
  assert_output 'Get "https://***@proxy.example:3128/v2/": EOF'
  run lo::docker_err_summary '"https://u:p@h","x@y"'
  assert_output '"https://***@y"'
  run lo::docker_err_summary 'Get "https://registry-1.docker.io/v2/": EOF and user@host'
  assert_output 'Get "https://registry-1.docker.io/v2/": EOF and user@host'
}

# The Go twin works on bytes. Under a UTF-8 locale the bash summary still
# must: invalid UTF-8 and U+2003 in a userinfo are masked, a trailing U+2003
# is not white space (the Go TestDockerErrSummary row).
@test "docker_err_summary: works on bytes under a UTF-8 locale" {
  locale -a 2>/dev/null | grep -qiE '^c\.utf-?8$' || skip "no C.UTF-8 locale on this host"
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  LC_ALL=C.UTF-8 run lo::docker_err_summary $'https://u:\xff\xfe@h/ https://u:p\u2003x@h/ end\u2003 \n'
  assert_success
  assert_output $'https://***@h/ https://***@h/ end\u2003'
}

# A mint killed mid-way leaves its scratch dir (with the key in it)
# behind; every mint sweeps the old ones first. A scratch dir younger than
# one hour can belong to a run that is still on: it stays. An old one whose
# lock another run holds stays too: age is not abandonment. Go twin:
# TestRegistriesTLSMintSweepsStaleScratchDirs.
@test "registries_tls_cert: old .registry-tls-tmp.* dirs are swept before the mint, and a young or a locked one stays" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  local stale="${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/.registry-tls-tmp.abandoned"
  local live="${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/.registry-tls-tmp.live"
  mkdir -p "${stale}" "${live}"
  printf 'OLDKEY' > "${stale}/tls.key"
  printf 'LIVEKEY' > "${live}/tls.key"
  touch -d '2 hours ago' "${stale}"
  # An old scratch dir of a run that is still on: that run holds its lock.
  local held="${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/.registry-tls-tmp.held" hfd
  mkdir -p "${held}"
  printf 'HELDKEY' > "${held}/tls.key"
  touch -d '2 hours ago' "${held}"
  exec {hfd}<"${held}"
  flock -n "${hfd}"

  run lo::registries_tls_cert test.lok8s.dev
  exec {hfd}<&-
  assert_success
  [ ! -e "${stale}" ]
  [ -f "${live}/tls.key" ] || { echo "the sweep removed a scratch dir younger than one hour"; false; }
  [ -f "${held}/tls.key" ] || { echo "the sweep removed an old scratch dir whose lock another run holds"; false; }
  run bash -c "ls -d '${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev'/.registry-tls-tmp.* 2>/dev/null"
  assert_output "${held}"$'\n'"${live}"
}

# The mint holds the lock of its scratch dir while the plugin runs, so the
# sweep of another run does not remove it, also after one hour. Go twin:
# TestRegistriesTLSMintLocksItsScratchDir.
@test "registries_tls_cert: the mint holds the lock of its scratch dir" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker

  run lo::registries_tls_cert test.lok8s.dev
  assert_success
  run cat "${BATS_TEST_TMPDIR}/plugin-lock"
  assert_output held
}

@test "registries_tls_cert: a changed SAN set re-mints without recreating the volume" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker

  run lo::registries_tls_cert test.lok8s.dev
  assert_success
  echo "lok8s.local" > "${FAKE_VOL}/volumes/lok8s-registry-tls/.sans"   # minted for another set
  rm -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml"
  : > "${DOCKER_LOG}"

  run lo::registries_tls_cert test.lok8s.dev
  assert_success
  [ -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml" ]
  run cat "${DOCKER_LOG}"
  refute_output --partial "docker volume create"
}

@test "registries_tls_cert: no-op when TLS disabled" {
  _write_tls_spec false
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_docker

  run lo::registries_tls_cert test.lok8s.dev
  assert_success
  run cat "${DOCKER_LOG}"
  assert_output ""
}

@test "registries_tls_cert: fails fast when the Secret plugin is missing" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_docker
  export KUSTOMIZE_PLUGIN_HOME="${BATS_TEST_TMPDIR}/.kustomize-empty"

  run lo::registries_tls_cert test.lok8s.dev
  assert_failure
  assert_output --partial "Secret plugin is not built"
  [ ! -d "${FAKE_VOL}/volumes/lok8s-registry-tls" ]
}

# A valid legacy pair (the key of its certificate, which names exactly the
# SAN set) goes into the volume. The volume then holds a valid leaf, so the
# same run removes the legacy files. Go twin:
# TestRegistriesTLSCertImportsTheLegacyDirectory.
@test "registries_tls_cert: imports a valid legacy .secrets/tls/registries pair once, then removes it, one [warn]" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  local legacy="${BATS_TEST_TMPDIR}/.secrets/tls/registries" saved="${BATS_TEST_TMPDIR}/saved"
  local -a sans=()
  mapfile -t sans < <(lo::registry_tls_sans)
  _leaf "${legacy}" "${sans[@]}"
  lo::registry_tls_sans > "${legacy}/.sans"
  cp -r "${legacy}" "${saved}"
  # The mode of the scratch tls.key at the volume create, before the store
  # sets the modes of the stream.
  eval "_inner_docker() $(declare -f docker | tail -n +2)"
  docker() {
    if [[ "${*}" == "volume create lok8s-registry-tls" ]]; then
      stat -c %a "${BATS_TEST_TMPDIR}"/clusters/test.lok8s.dev/.registry-tls-tmp.*/tls.key > "${BATS_TEST_TMPDIR}/scratch-key-mode"
    fi
    _inner_docker "$@"
  }

  run lo::registries_tls_cert test.lok8s.dev
  assert_success
  [ ! -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml" ]   # nothing minted
  [ "$(cat "${BATS_TEST_TMPDIR}/scratch-key-mode")" = 600 ]   # the import writes the scratch key 0600
  run _vol_file lok8s-registry-tls tls.crt
  assert_output "$(cat "${saved}/tls.crt")"
  run _vol_file lok8s-registry-tls tls.key
  assert_output "$(cat "${saved}/tls.key")"
  [ ! -e "${legacy}/tls.key" ]                            # the same run removed them
  [ ! -e "${legacy}/tls.crt" ]
  [ -d "${legacy}" ]
  run lo::registries_tls_cert test.lok8s.dev
  assert_success
  [ ! -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml" ]
  refute_output --partial "[warn]"                        # the [warn] came once, at the import
  # The import gives the bytes that it checked to one docker cp as a tar
  # stream from a scratch dir under the domain dir, and no docker argv
  # names the legacy directory.
  local scratch="${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/.registry-tls-tmp."
  run cat "${FAKE_VOL}/cp-entries"
  assert_output $'-rw-r--r-- 0/0 tls.crt\n-rw------- 0/0 tls.key\n-rw-r--r-- 0/0 .sans'
  [ "$(grep -c 'docker volume create lok8s-registry-tls' "${DOCKER_LOG}")" -eq 1 ]
  [ "$(grep -c -F "${legacy}" "${DOCKER_LOG}")" -eq 0 ]
  [ -z "$(compgen -G "${scratch}*")" ]                    # the scratch dir is gone
  [ "$(stat -c %a "${FAKE_VOL}/volumes/lok8s-registry-tls/tls.key")" = 600 ]   # the stream gives the key the mode 0600
}

@test "registries_tls_cert: an incomplete legacy pair is warned about once and a fresh cert minted" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  local legacy="${BATS_TEST_TMPDIR}/.secrets/tls/registries"
  mkdir -p "${legacy}"
  _pem CERTIFICATE LEGACYCRT > "${legacy}/tls.crt"

  run lo::registries_tls_cert test.lok8s.dev
  assert_success
  assert_output --partial "registry TLS: the legacy directory ${legacy} holds an incomplete pair (tls.crt or tls.key is missing). Minting a fresh certificate."
  [ "$(grep -c '\[warn\]' <<<"${output}")" -eq 1 ]
  refute_output --partial "registry TLS cert imported from"
  [ -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml" ]
  run _vol_file lok8s-registry-tls tls.crt
  assert_output "$(_plugin_file tls.crt)"
  [ ! -e "${legacy}/tls.crt" ]   # the mint removed it
  [ ! -L "${legacy}/tls.crt" ]
}

# The removal takes tls.key, then tls.crt. A linked file loses its link,
# and its target stays. Go twin:
# TestRegistriesTLSCertImportRetiresTheLegacyPairALinkNotItsTarget.
@test "registries_tls_cert: the import removes the legacy pair in the same run, a link and not its target" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  local legacy="${BATS_TEST_TMPDIR}/.secrets/tls/registries" target="${BATS_TEST_TMPDIR}/elsewhere/key.pem"
  local -a sans=()
  mapfile -t sans < <(lo::registry_tls_sans)
  _leaf "${legacy}" "${sans[@]}"
  mkdir -p "${target%/*}"
  mv "${legacy}/tls.key" "${target}"
  ln -s "${target}" "${legacy}/tls.key"
  lo::registry_tls_sans > "${legacy}/.sans"

  run lo::registries_tls_cert test.lok8s.dev
  assert_success
  [ ! -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml" ]   # the import, no mint
  run _vol_file lok8s-registry-tls tls.key
  assert_output "$(cat "${target}")"                       # the bytes of the target went into the volume
  [ ! -e "${legacy}/tls.key" ]
  [ ! -L "${legacy}/tls.key" ]
  [ ! -e "${legacy}/tls.crt" ]
  [ -d "${legacy}" ]
  [ -f "${target}" ]
}

# A legacy file that lo cannot remove fails the mint loudly. tls.key goes
# first, so a tls.key that is a directory keeps tls.crt in place. The
# directory is empty: rm -f refuses it, as the Go twin does. The next run
# finds a valid leaf in the volume and removes the rest without a mint.
# Go twin: TestRegistriesTLSCertFailsWhenALegacyFileStays.
@test "registries_tls_cert: a legacy file that lo cannot remove fails the mint, tls.key first, and the next run removes the rest" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  local legacy="${BATS_TEST_TMPDIR}/.secrets/tls/registries"
  mkdir -p "${legacy}/tls.key"
  _pem CERTIFICATE LEGACYCRT > "${legacy}/tls.crt"

  run lo::registries_tls_cert test.lok8s.dev
  assert_failure
  [ -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml" ]   # the mint ran first
  assert_line "error: registry TLS: lo cannot remove the legacy file ${legacy}/tls.key. Next: remove it by hand"
  [ -f "${legacy}/tls.crt" ]

  rmdir "${legacy}/tls.key"
  rm -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml"
  run lo::registries_tls_cert test.lok8s.dev
  assert_success
  [ ! -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml" ]   # up to date: no mint
  [ ! -e "${legacy}/tls.crt" ]
}

@test "registries_tls_cert: the import warns once with the legacy dir and the recreate command" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  local legacy="${BATS_TEST_TMPDIR}/.secrets/tls/registries"
  local -a sans=()
  mapfile -t sans < <(lo::registry_tls_sans)
  _leaf "${legacy}" "${sans[@]}"
  lo::registry_tls_sans > "${legacy}/.sans"

  run lo::registries_tls_cert test.lok8s.dev
  assert_success
  assert_output --partial "[warn]"
  assert_output --partial "registry TLS cert imported from ${legacy} into volume lok8s-registry-tls. The running registry containers still mount ${legacy}. Next: lo registry down && lo registry up"
  [ "$(grep -c '\[warn\]' <<<"${output}")" -eq 1 ]
}

# The volume check reads the names of the certificate itself, not only the
# .sans file: a certificate that names another host, a name of another
# kind, or not every host is minted again, although its .sans matches.
# Go twin: TestRegistriesTLSCertRemintsACertificateThatNamesOtherHosts.
@test "registries_tls_cert: a certificate in the volume that does not name exactly the SAN set is minted again, although its .sans matches" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  local vol="${FAKE_VOL}/volumes/lok8s-registry-tls" odd="${BATS_TEST_TMPDIR}/odd" case
  local -a sans=()
  mapfile -t sans < <(lo::registry_tls_sans)
  run lo::registries_tls_cert test.lok8s.dev
  assert_success
  for case in docker.io URI:spiffe://registry.lok8s.local fewer; do
    if [[ "${case}" == fewer ]]; then
      _leaf "${odd}" "${sans[@]:1}"
    else
      _leaf "${odd}" "${sans[@]}" "${case}"
    fi
    cp "${odd}/tls.crt" "${odd}/tls.key" "${vol}/"
    rm -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml"
    run lo::registries_tls_cert test.lok8s.dev
    assert_success
    assert_output --partial "[warn] registry TLS: the certificate in volume lok8s-registry-tls does not name exactly the registry hosts. Minting a fresh certificate."
    [ -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml" ] || { echo "case ${case}: no mint"; false; }
    run _vol_file lok8s-registry-tls tls.crt
    assert_output "$(_plugin_file tls.crt)"
  done
}

# The import checks the legacy pair as the volume check does. A pair whose
# certificate also names the upstream domain of a mirror (an earlier
# release), or whose key is another, is not imported: the run mints, and
# the legacy files go. Go twin:
# TestRegistriesTLSCertDoesNotImportAnInvalidLegacyPair.
@test "registries_tls_cert: a legacy pair that names an upstream domain, or whose key is another, is not imported and goes" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  local legacy="${BATS_TEST_TMPDIR}/.secrets/tls/registries" case
  local -a sans=()
  mapfile -t sans < <(lo::registry_tls_sans)
  for case in upstream key; do
    rm -rf "${FAKE_VOL}/volumes/lok8s-registry-tls" "${BATS_TEST_TMPDIR}/plugin-manifest.yaml"
    : > "${DOCKER_LOG}"
    if [[ "${case}" == upstream ]]; then
      _leaf "${legacy}" "${sans[@]}" docker.io
    else
      _leaf "${legacy}" "${sans[@]}"
      _leaf "${BATS_TEST_TMPDIR}/other" "${sans[@]}"
      cp "${BATS_TEST_TMPDIR}/other/tls.key" "${legacy}/tls.key"
    fi
    lo::registry_tls_sans > "${legacy}/.sans"
    run lo::registries_tls_cert test.lok8s.dev
    assert_success
    assert_line "[warn] registry TLS: the legacy directory ${legacy} holds no valid pair for the registry hosts. Minting a fresh certificate."
    [ -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml" ] || { echo "case ${case}: no mint"; false; }
    refute_output --partial "registry TLS cert imported from"
    [ ! -e "${legacy}/tls.key" ]
    [ ! -e "${legacy}/tls.crt" ]
  done
}

# A store that stops after tls.crt leaves the old key next to the new
# certificate. The volume check requires the key of the certificate, so the
# next run mints again, also when the names and the .sans match. Go twin:
# TestRegistriesTLSCertRemintsAfterAStoreThatStoppedHalfway.
@test "registries_tls_cert: a store that stopped after tls.crt is minted again on the next run" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  local vol="${FAKE_VOL}/volumes/lok8s-registry-tls" odd="${BATS_TEST_TMPDIR}/odd"
  local -a sans=()
  mapfile -t sans < <(lo::registry_tls_sans)
  run lo::registries_tls_cert test.lok8s.dev
  assert_success
  _leaf "${odd}" "${sans[@]}" docker.io
  cp "${odd}/tls.crt" "${odd}/tls.key" "${vol}/"   # the names do not match: the next run mints

  FAIL_CP_INTO=tls.key run lo::registries_tls_cert test.lok8s.dev
  assert_failure
  assert_line --partial "error: docker cp into volume lok8s-registry-tls failed: Error response from daemon: no space left on device"
  run _vol_file lok8s-registry-tls tls.crt
  assert_output "$(_plugin_file tls.crt)"           # the new certificate
  run _vol_file lok8s-registry-tls tls.key
  assert_output "$(cat "${odd}/tls.key")"           # next to the old key
  run _vol_file lok8s-registry-tls .sans
  assert_output "$(lo::registry_tls_sans)"

  rm -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml"
  run lo::registries_tls_cert test.lok8s.dev
  assert_success
  [ -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml" ]
  run _vol_file lok8s-registry-tls tls.key
  assert_output "$(_plugin_file tls.key)"
}

# Only a missing entry counts as "not there". A directory on the legacy
# path that lo cannot search fails the run, and the files stay. Go twin:
# TestRegistriesTLSCertFailsOnALegacyDirectoryThatLoCannotSearch.
@test "registries_tls_cert: a legacy directory that lo cannot search fails, and its files stay" {
  [[ "$(id -u)" -ne 0 ]] || skip "root searches a dir without the search permission"
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  run lo::registries_tls_cert test.lok8s.dev   # a valid leaf in the volume
  assert_success
  local legacy="${BATS_TEST_TMPDIR}/.secrets/tls/registries" dir
  mkdir -p "${legacy}"
  _pem CERTIFICATE LEGACYCRT > "${legacy}/tls.crt"
  _pem "PRIVATE KEY" LEGACYKEY > "${legacy}/tls.key"
  for dir in "${legacy}" "${BATS_TEST_TMPDIR}/.secrets/tls"; do
    chmod 0600 "${dir}"
    run lo::registries_tls_cert test.lok8s.dev
    chmod 0700 "${dir}"
    assert_failure
    assert_line "error: registry TLS: lo cannot read the legacy directory ${dir}. Next: fix its permissions, or remove it by hand"
    [ -f "${legacy}/tls.key" ]
    [ -f "${legacy}/tls.crt" ]
  done
}

# lo removes no legacy file through a link on the path below the project:
# the link could lead out of it. A link that leads to nothing fails too,
# and a link to a directory without the pair passes. Go twin:
# TestRegistriesTLSCertRefusesALinkOnTheLegacyPath.
@test "registries_tls_cert: lo removes no legacy file through a linked directory on the path" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  run lo::registries_tls_cert test.lok8s.dev   # a valid leaf in the volume
  assert_success
  local outside="${BATS_TEST_TMPDIR}/outside" secrets="${BATS_TEST_TMPDIR}/.secrets"
  mkdir -p "${outside}/tls/registries" "${outside}/empty"
  _pem CERTIFICATE LEGACYCRT > "${outside}/tls/registries/tls.crt"
  _pem "PRIVATE KEY" LEGACYKEY > "${outside}/tls/registries/tls.key"

  ln -s "${outside}" "${secrets}"
  run lo::registries_tls_cert test.lok8s.dev
  assert_failure
  assert_line "error: registry TLS: lo does not remove the legacy file ${secrets}/tls/registries/tls.key through the symbolic link ${secrets}. Next: remove the file by hand"
  rm "${secrets}"
  mkdir "${secrets}"
  ln -s "${outside}/tls" "${secrets}/tls"
  run lo::registries_tls_cert test.lok8s.dev
  assert_failure
  assert_line "error: registry TLS: lo does not remove the legacy file ${secrets}/tls/registries/tls.key through the symbolic link ${secrets}/tls. Next: remove the file by hand"
  [ -f "${outside}/tls/registries/tls.key" ]
  [ -f "${outside}/tls/registries/tls.crt" ]

  rm "${secrets}/tls"
  ln -s "${BATS_TEST_TMPDIR}/missing" "${secrets}/tls"
  run lo::registries_tls_cert test.lok8s.dev
  assert_failure
  assert_line "error: registry TLS: the symbolic link ${secrets}/tls leads to no directory that lo can read. Next: fix the link, or remove it"
  rm "${secrets}/tls"
  ln -s "${outside}/empty" "${secrets}/tls"
  run lo::registries_tls_cert test.lok8s.dev
  assert_success
}

# _spliced_key <priv> <pub> <out>: an EC key with the private half of the
# key <priv> and the public half of the key <pub> (the last 65 bytes of the
# DER form are the public point of a P-256 key).
_spliced_key() {
  local d="${BATS_TEST_TMPDIR}/splice" n
  mkdir -p "${d}"
  openssl ec -in "${1}" -outform DER -out "${d}/priv.der" 2>/dev/null || return 1
  openssl ec -in "${2}" -outform DER -out "${d}/pub.der" 2>/dev/null || return 1
  n=$(wc -c < "${d}/priv.der")
  { head -c $(( n - 65 )) "${d}/priv.der"; tail -c 65 "${d}/pub.der"; } > "${d}/key.der"
  openssl ec -inform DER -in "${d}/key.der" -out "${3}" 2>/dev/null
}

# _empty_pass_key <key> <out>: the key <key> as a traditional PEM EC key,
# encrypted with AES-256-CBC and an empty passphrase, with the header line
# "Proc-Type:  4,ENCRYPTED" (two spaces), which openssl reads too. openssl
# writes no key with an empty passphrase in this form, so the helper
# encrypts the DER form itself. The PEM form makes the AES key with
# EVP_BytesToKey (MD5) from the passphrase and the first 8 bytes of the IV.
_empty_pass_key() {
  local d="${BATS_TEST_TMPDIR}/encrypt" iv=00112233445566778899AABBCCDDEEFF k label="EC PRIVATE KEY"
  mkdir -p "${d}"
  openssl ec -in "${1}" -outform DER -out "${d}/key.der" 2>/dev/null || return 1
  k=$(openssl enc -aes-256-cbc -md md5 -S "${iv:0:16}" -pass pass: -P 2>/dev/null | sed -n 's/^key=//p')
  [[ "${#k}" -eq 64 ]] || return 1
  openssl enc -aes-256-cbc -K "${k}" -iv "${iv}" -in "${d}/key.der" -out "${d}/key.enc" || return 1
  {
    echo "-----BEGIN ${label}-----"
    echo 'Proc-Type:  4,ENCRYPTED'
    echo "DEK-Info: AES-256-CBC,${iv}"
    echo
    openssl base64 -in "${d}/key.enc"
    echo "-----END ${label}-----"
  } > "${2}"
}

# A key with encryption, also with an empty passphrase, and a key whose
# public half is the one of the certificate but whose private half is
# another key, are no pair: openssl pkey -check finds the second. The
# encrypted keys: a PKCS#8 key (BEGIN ENCRYPTED PRIVATE KEY), and a
# traditional EC key whose Proc-Type header has two spaces after the colon.
# All in the legacy directory (no import) and in the volume (a fresh mint).
# Go twins: TestRegistriesTLSCertRefusesAKeyWithThePublicHalfOfTheCertificate
# (the key with two halves), and TestRegistryTLSKeyForm (the encrypted
# forms: the key form of Go refuses them as the awk of bash does).
@test "registries_tls_cert: an encrypted key, or a key with the public half of the certificate only, is no pair" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  local legacy="${BATS_TEST_TMPDIR}/.secrets/tls/registries" vol="${FAKE_VOL}/volumes/lok8s-registry-tls"
  local a="${BATS_TEST_TMPDIR}/a" b="${BATS_TEST_TMPDIR}/b" case crt key
  local -a sans=()
  mapfile -t sans < <(lo::registry_tls_sans)
  _leaf "${a}" "${sans[@]}"
  _leaf "${b}" "${sans[@]}"
  openssl pkey -in "${a}/tls.key" -aes256 -passout pass: -out "${a}/enc.key"
  grep -q '^-----BEGIN ENCRYPTED PRIVATE KEY-----' "${a}/enc.key"
  _empty_pass_key "${a}/tls.key" "${a}/header.key"
  # openssl reads that key with the empty passphrase: only the form check
  # of lo refuses it.
  openssl pkey -passin pass: -check -noout < "${a}/header.key" > /dev/null
  _spliced_key "${a}/tls.key" "${b}/tls.key" "${a}/halves.key"
  # The spliced key prints the public key of b: only -check tells it apart.
  [ "$(openssl pkey -pubout < "${a}/halves.key")" = "$(openssl x509 -noout -pubkey < "${b}/tls.crt")" ]

  for case in encrypted header halves; do
    crt="${a}/tls.crt" key="${a}/${case/encrypted/enc}.key"
    [[ "${case}" != halves ]] || crt="${b}/tls.crt"
    rm -rf "${vol}" "${BATS_TEST_TMPDIR}/plugin-manifest.yaml"
    mkdir -p "${legacy}"
    cp "${crt}" "${legacy}/tls.crt"
    cp "${key}" "${legacy}/tls.key"
    lo::registry_tls_sans > "${legacy}/.sans"
    run lo::registries_tls_cert test.lok8s.dev
    assert_success
    assert_output --partial "[warn] registry TLS: the legacy directory ${legacy} holds no valid pair for the registry hosts. Minting a fresh certificate."
    [ -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml" ] || { echo "case ${case}: no mint after the legacy pair"; false; }
    [ ! -e "${legacy}/tls.key" ]

    cp "${crt}" "${vol}/tls.crt"
    cp "${key}" "${vol}/tls.key"
    rm -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml"
    run lo::registries_tls_cert test.lok8s.dev
    assert_success
    [ -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml" ] || { echo "case ${case}: no mint after the pair in the volume"; false; }
    run _vol_file lok8s-registry-tls tls.key
    assert_output "$(_plugin_file tls.key)"
  done
}

# bash has no openat: the removal goes into the directory that the walk
# checked with cd -P. It removes nothing when the cwd is another directory
# (its device and inode), or when pwd -P names a directory out of the
# project. A stat stub turns .secrets/tls into a link after the walk, at
# the probe of tls.key: to a directory out of the project, with a relative
# path to one inside it, and to the same directory, moved out of the
# project (only the check of pwd -P stops that one). Go twin: the three
# cases with a link of
# TestRegistriesTLSCertStopsWhenTheLegacyPathChangesDuringTheRemoval.
@test "registries_tls_cert: a link that takes the place of a directory on the legacy path during the removal stops it" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  run lo::registries_tls_cert test.lok8s.dev   # a valid leaf in the volume
  assert_success
  local legacy="${BATS_TEST_TMPDIR}/.secrets/tls/registries" tls="${BATS_TEST_TMPDIR}/.secrets/tls" target
  local outside="${BATS_FILE_TMPDIR}/outside-${BATS_TEST_NUMBER}" inside="${BATS_TEST_TMPDIR}/inside"
  local away="${BATS_FILE_TMPDIR}/away-${BATS_TEST_NUMBER}" moved
  mkdir -p "${legacy}" "${outside}/tls/registries" "${inside}/tls/registries" "${away}" "${BATS_TEST_TMPDIR}/bin"
  for target in "${legacy}" "${outside}/tls/registries" "${inside}/tls/registries"; do
    _pem CERTIFICATE LEGACYCRT > "${target}/tls.crt"
    _pem "PRIVATE KEY" LEGACYKEY > "${target}/tls.key"
  done
  cat > "${BATS_TEST_TMPDIR}/bin/stat" <<STUB
#!/usr/bin/env bash
for a in "\$@"; do last="\${a}"; done
if [[ "\${last}" == "${legacy}/tls.key" && ! -e "${BATS_TEST_TMPDIR}/swapped" ]]; then
  : > "${BATS_TEST_TMPDIR}/swapped"
  mv "${tls}" "\$(cat "${BATS_TEST_TMPDIR}/move-to")" && ln -s "\$(cat "${BATS_TEST_TMPDIR}/swap-to")" "${tls}"
fi
exec "$(command -v stat)" "\$@"
STUB
  chmod +x "${BATS_TEST_TMPDIR}/bin/stat"
  local path_before="${PATH}"
  PATH="${BATS_TEST_TMPDIR}/bin:${PATH}"

  for target in "${outside}/tls" "${inside}/tls" "${away}/tls"; do
    moved="${tls}.moved"
    case "${target}" in
      "${inside}/tls") printf '%s' ../inside/tls > "${BATS_TEST_TMPDIR}/swap-to" ;;
      "${away}/tls") moved="${target}"; printf '%s' "${target}" > "${BATS_TEST_TMPDIR}/swap-to" ;;
      *) printf '%s' "${target}" > "${BATS_TEST_TMPDIR}/swap-to" ;;
    esac
    printf '%s' "${moved}" > "${BATS_TEST_TMPDIR}/move-to"
    rm -f "${BATS_TEST_TMPDIR}/swapped"
    run lo::registries_tls_cert test.lok8s.dev
    [ -L "${tls}" ] || { echo "the stub did not swap ${tls}"; false; }
    [ -f "${target}/registries/tls.key" ]
    [ -f "${target}/registries/tls.crt" ]
    rm "${tls}"
    mv "${moved}" "${tls}"
    assert_failure
    assert_line "error: registry TLS: lo cannot remove the legacy file ${legacy}/tls.key. Next: remove it by hand"
    [ -f "${legacy}/tls.key" ]
    [ -f "${legacy}/tls.crt" ]
  done
  PATH="${path_before}"
  run lo::registries_tls_cert test.lok8s.dev   # no change during the run: the files go
  assert_success
  [ ! -e "${legacy}/tls.key" ]
  [ ! -e "${legacy}/tls.crt" ]
}

# Another directory that takes the place of the legacy directory after the
# walk, at the same path: pwd -P names the expected directory, but the
# device and inode of the cwd are not the ones of the walk, so lo removes
# nothing. A stat stub swaps the directory at the probe of tls.key. Go twin:
# the case "another directory at the same path" of
# TestRegistriesTLSCertStopsWhenTheLegacyPathChangesDuringTheRemoval.
@test "registries_tls_cert: another directory in the place of the legacy directory during the removal stops it" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  run lo::registries_tls_cert test.lok8s.dev   # a valid leaf in the volume
  assert_success
  local legacy="${BATS_TEST_TMPDIR}/.secrets/tls/registries"
  mkdir -p "${legacy}" "${BATS_TEST_TMPDIR}/bin"
  _pem CERTIFICATE LEGACYCRT > "${legacy}/tls.crt"
  _pem "PRIVATE KEY" LEGACYKEY > "${legacy}/tls.key"
  cat > "${BATS_TEST_TMPDIR}/bin/stat" <<STUB
#!/usr/bin/env bash
for a in "\$@"; do last="\${a}"; done
if [[ "\${last}" == "${legacy}/tls.key" && ! -e "${legacy}.moved" ]]; then
  mv "${legacy}" "${legacy}.moved" && mkdir "${legacy}" && cp "${legacy}.moved/tls.key" "${legacy}.moved/tls.crt" "${legacy}/"
fi
exec "$(command -v stat)" "\$@"
STUB
  chmod +x "${BATS_TEST_TMPDIR}/bin/stat"
  local path_before="${PATH}"
  PATH="${BATS_TEST_TMPDIR}/bin:${PATH}"
  run lo::registries_tls_cert test.lok8s.dev
  PATH="${path_before}"
  [ -d "${legacy}.moved" ] || { echo "the stub did not swap ${legacy}"; false; }
  assert_failure
  assert_line "error: registry TLS: lo cannot remove the legacy file ${legacy}/tls.key. Next: remove it by hand"
  [ -f "${legacy}/tls.key" ]
  [ -f "${legacy}/tls.crt" ]
  [ -f "${legacy}.moved/tls.key" ]
  [ -f "${legacy}.moved/tls.crt" ]
  rm -r "${legacy}"
  mv "${legacy}.moved" "${legacy}"
  run lo::registries_tls_cert test.lok8s.dev   # no change during the run: the files go
  assert_success
  [ ! -e "${legacy}/tls.key" ]
  [ ! -e "${legacy}/tls.crt" ]
}

# The type of each entry on the legacy path comes from the stat that found
# it, not from a second lookup. A stat stub makes .secrets/tls unsearchable
# right after the stat of the legacy directory: the stat of tls.key then
# fails, and the run stops. A second lookup there (test -d) reads "not a
# directory" and passes with the files kept. Go takes the type from the
# same os.Lstat.
@test "registries_tls_cert: a lookup on the legacy path that fails after its stat stops the run" {
  [[ "$(id -u)" -ne 0 ]] || skip "root searches a dir without the search permission"
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  run lo::registries_tls_cert test.lok8s.dev   # a valid leaf in the volume
  assert_success
  local legacy="${BATS_TEST_TMPDIR}/.secrets/tls/registries" tls="${BATS_TEST_TMPDIR}/.secrets/tls"
  mkdir -p "${legacy}" "${BATS_TEST_TMPDIR}/bin"
  _pem CERTIFICATE LEGACYCRT > "${legacy}/tls.crt"
  _pem "PRIVATE KEY" LEGACYKEY > "${legacy}/tls.key"
  cat > "${BATS_TEST_TMPDIR}/bin/stat" <<STUB
#!/usr/bin/env bash
for a in "\$@"; do last="\${a}"; done
if [[ "\${last}" == "${legacy}" && ! -e "${BATS_TEST_TMPDIR}/locked" ]]; then
  : > "${BATS_TEST_TMPDIR}/locked"
  "$(command -v stat)" "\$@"
  rc=\$?
  chmod 0600 "${tls}"
  exit "\${rc}"
fi
exec "$(command -v stat)" "\$@"
STUB
  chmod +x "${BATS_TEST_TMPDIR}/bin/stat"
  local path_before="${PATH}"
  PATH="${BATS_TEST_TMPDIR}/bin:${PATH}"
  run lo::registries_tls_cert test.lok8s.dev
  PATH="${path_before}"
  chmod 0700 "${tls}"
  [ -e "${BATS_TEST_TMPDIR}/locked" ] || { echo "the stub did not run"; false; }
  assert_failure
  assert_line "error: registry TLS: lo cannot read the legacy directory ${legacy}. Next: fix its permissions, or remove it by hand"
  [ -f "${legacy}/tls.key" ]
  [ -f "${legacy}/tls.crt" ]
}

# The import reads no legacy file through a link on the legacy path: the
# run stops before it writes anything, and the files stay. Go twin:
# TestRegistriesTLSCertImportReadsNoFileThroughALinkOnThePath.
@test "registries_tls_cert: the import reads no legacy file through a linked directory on the path" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  local outside="${BATS_FILE_TMPDIR}/secrets-${BATS_TEST_NUMBER}" secrets="${BATS_TEST_TMPDIR}/.secrets"
  local -a sans=()
  mapfile -t sans < <(lo::registry_tls_sans)
  _leaf "${outside}/tls/registries" "${sans[@]}"
  ln -s "${outside}" "${secrets}"

  run lo::registries_tls_cert test.lok8s.dev
  assert_failure
  assert_line "error: registry TLS: lo does not read the legacy pair in ${secrets}/tls/registries through the symbolic link ${secrets}. Next: remove the legacy files by hand"
  [ ! -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml" ]
  run grep -c 'docker volume create' "${DOCKER_LOG}"
  assert_output "0"
  [ -f "${outside}/tls/registries/tls.crt" ]
  [ -f "${outside}/tls/registries/tls.key" ]
}

# A legacy file that links out of the project is not read: one [warn], a
# fresh mint, and the removal takes the link, not its target. Go twin:
# TestRegistriesTLSCertDoesNotImportAFileLinkOutOfTheProject.
@test "registries_tls_cert: a legacy file that links out of the project is not imported" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  local legacy="${BATS_TEST_TMPDIR}/.secrets/tls/registries" target="${BATS_FILE_TMPDIR}/key-${BATS_TEST_NUMBER}.pem"
  local -a sans=()
  mapfile -t sans < <(lo::registry_tls_sans)
  _leaf "${legacy}" "${sans[@]}"
  mv "${legacy}/tls.key" "${target}"
  ln -s "${target}" "${legacy}/tls.key"

  run lo::registries_tls_cert test.lok8s.dev
  assert_success
  assert_line "[warn] registry TLS: the legacy file ${legacy}/tls.key is a symbolic link out of the project, which lo does not read. Minting a fresh certificate."
  [ "$(grep -c '\[warn\]' <<<"${output}")" -eq 1 ]
  refute_output --partial "registry TLS cert imported from"
  [ -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml" ]
  run _vol_file lok8s-registry-tls tls.key
  assert_output "$(_plugin_file tls.key)"
  [ ! -e "${legacy}/tls.key" ]
  [ ! -L "${legacy}/tls.key" ]
  [ -f "${target}" ]
}

# The import stores the bytes that it checked: a legacy file that changes
# after the check does not reach the volume. The docker stub changes
# tls.crt and tls.key at the volume create of the store. Go twin:
# TestRegistriesTLSCertImportStoresTheBytesThatItChecked.
@test "registries_tls_cert: the import stores the bytes that it checked" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  local legacy="${BATS_TEST_TMPDIR}/.secrets/tls/registries" saved="${BATS_TEST_TMPDIR}/saved"
  local -a sans=()
  mapfile -t sans < <(lo::registry_tls_sans)
  _leaf "${legacy}" "${sans[@]}"
  lo::registry_tls_sans > "${legacy}/.sans"
  cp -r "${legacy}" "${saved}"
  eval "_inner_docker() $(declare -f docker | tail -n +2)"
  docker() {
    if [[ "${*}" == "volume create lok8s-registry-tls" ]]; then
      _pem CERTIFICATE CHANGEDCRT > "${legacy}/tls.crt"
      _pem "PRIVATE KEY" CHANGEDKEY > "${legacy}/tls.key"
      : > "${BATS_TEST_TMPDIR}/changed"
    fi
    _inner_docker "$@"
  }

  run lo::registries_tls_cert test.lok8s.dev
  assert_success
  [ -e "${BATS_TEST_TMPDIR}/changed" ] || { echo "the stub did not change the files"; false; }
  assert_output --partial "registry TLS cert imported from ${legacy} into volume lok8s-registry-tls."
  [ ! -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml" ]
  run _vol_file lok8s-registry-tls tls.crt
  assert_output "$(cat "${saved}/tls.crt")"
  run _vol_file lok8s-registry-tls tls.key
  assert_output "$(cat "${saved}/tls.key")"
}

# A legacy file whose link changes after the open is not imported: the open
# file and the end of the links are not the same file. tls.key links to
# the key of the certificate, and a realpath stub points the link at
# another file after the open. Go twin:
# TestRegistriesTLSCertImportStopsWhenALegacyFileChangesAfterTheOpen.
@test "registries_tls_cert: a legacy file that changes between the open and the check is not imported" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  local legacy="${BATS_TEST_TMPDIR}/.secrets/tls/registries" first="${BATS_TEST_TMPDIR}/keys/key.pem"
  local decoy="${BATS_TEST_TMPDIR}/decoy.pem"
  local -a sans=()
  mapfile -t sans < <(lo::registry_tls_sans)
  _leaf "${legacy}" "${sans[@]}"
  mkdir -p "${BATS_TEST_TMPDIR}/keys"
  mv "${legacy}/tls.key" "${first}"
  ln -s "${first}" "${legacy}/tls.key"
  _pem "PRIVATE KEY" DECOY > "${decoy}"
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  cat > "${BATS_TEST_TMPDIR}/bin/realpath" <<STUB
#!/usr/bin/env bash
for a in "\$@"; do last="\${a}"; done
if [[ "\${last}" == tls.key && ! -e "${BATS_TEST_TMPDIR}/swapped" ]]; then
  : > "${BATS_TEST_TMPDIR}/swapped"
  ln -sfn "${decoy}" tls.key
fi
exec "$(command -v realpath)" "\$@"
STUB
  chmod +x "${BATS_TEST_TMPDIR}/bin/realpath"
  local path_before="${PATH}"
  PATH="${BATS_TEST_TMPDIR}/bin:${PATH}"
  run lo::registries_tls_cert test.lok8s.dev
  PATH="${path_before}"
  [ -e "${BATS_TEST_TMPDIR}/swapped" ] || { echo "the stub did not run"; false; }
  assert_success
  assert_line "[warn] registry TLS: the legacy directory ${legacy} holds no valid pair for the registry hosts. Minting a fresh certificate."
  refute_output --partial "registry TLS cert imported from"
  [ -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml" ]
  run _vol_file lok8s-registry-tls tls.key
  assert_output "$(_plugin_file tls.key)"
}

# The import reads through the directory that the walk checked: another
# directory at the legacy path, after the walk, stops the run before it
# writes anything. A stat stub moves the legacy directory away right after
# its stat in the walk, and puts the same valid pair at its path. Go twin:
# TestRegistriesTLSCertImportStopsWhenTheLegacyDirectoryChanges.
@test "registries_tls_cert: another directory in the place of the legacy directory during the import stops it" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  local legacy="${BATS_TEST_TMPDIR}/.secrets/tls/registries"
  local -a sans=()
  mapfile -t sans < <(lo::registry_tls_sans)
  _leaf "${legacy}" "${sans[@]}"
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  cat > "${BATS_TEST_TMPDIR}/bin/stat" <<STUB
#!/usr/bin/env bash
for a in "\$@"; do last="\${a}"; done
if [[ "\${last}" == "${legacy}" && ! -e "${legacy}.moved" ]]; then
  "$(command -v stat)" "\$@"
  rc=\$?
  mv "${legacy}" "${legacy}.moved" && mkdir "${legacy}" && cp "${legacy}.moved/tls.key" "${legacy}.moved/tls.crt" "${legacy}/"
  exit "\${rc}"
fi
exec "$(command -v stat)" "\$@"
STUB
  chmod +x "${BATS_TEST_TMPDIR}/bin/stat"
  local path_before="${PATH}"
  PATH="${BATS_TEST_TMPDIR}/bin:${PATH}"
  run lo::registries_tls_cert test.lok8s.dev
  PATH="${path_before}"
  [ -d "${legacy}.moved" ] || { echo "the stub did not swap ${legacy}"; false; }
  assert_failure
  assert_line "error: registry TLS: lo cannot read the legacy directory ${legacy}. Next: fix its permissions, or remove it by hand"
  [ ! -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml" ]
  run grep -c 'docker volume create' "${DOCKER_LOG}"
  assert_output "0"
  [ -f "${legacy}/tls.key" ]
  [ -f "${legacy}/tls.crt" ]
  [ -f "${legacy}.moved/tls.key" ]
  [ -f "${legacy}.moved/tls.crt" ]
}

# A legacy key in another form than the one that lo reads is no pair, in
# both trees: a CR at each line end, a blank line or text after the END
# line, and an EC PARAMETERS block before the key. One [warn], and a mint.
# The same key without a change is imported. Go twin:
# TestRegistriesTLSCertDoesNotImportAKeyInAnotherForm.
@test "registries_tls_cert: a legacy key in another form than the one that lo reads is not imported" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  local legacy="${BATS_TEST_TMPDIR}/.secrets/tls/registries" key="${BATS_TEST_TMPDIR}/key.pem" case
  local -a sans=()
  mapfile -t sans < <(lo::registry_tls_sans)
  for case in plain crlf blank text params; do
    rm -rf "${FAKE_VOL}/volumes/lok8s-registry-tls" "${BATS_TEST_TMPDIR}/plugin-manifest.yaml"
    _leaf "${legacy}" "${sans[@]}"
    mv "${legacy}/tls.key" "${key}"
    case "${case}" in
      plain) cp "${key}" "${legacy}/tls.key" ;;
      crlf) sed 's/$/\r/' "${key}" > "${legacy}/tls.key" ;;
      blank) { cat "${key}"; echo; } > "${legacy}/tls.key" ;;
      text) { cat "${key}"; echo '# the dev key'; } > "${legacy}/tls.key" ;;
      params) { printf -- '-----BEGIN EC PARAMETERS-----\nBggqhkjOPQMBBw==\n-----END EC PARAMETERS-----\n'; cat "${key}"; } > "${legacy}/tls.key" ;;
    esac
    run lo::registries_tls_cert test.lok8s.dev
    assert_success
    if [[ "${case}" == plain ]]; then
      assert_output --partial "registry TLS cert imported from ${legacy} into volume lok8s-registry-tls."
      continue
    fi
    assert_line "[warn] registry TLS: the legacy directory ${legacy} holds no valid pair for the registry hosts. Minting a fresh certificate."
    refute_output --partial "registry TLS cert imported from"
    [ -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml" ] || { echo "case ${case}: no mint"; false; }
  done
}

# lo reads no legacy file through a link that leads out of the project,
# also when the link is a directory in the project: tls.key links to
# .secrets/real/tls.key, and .secrets/real links to a directory out of the
# project. One [warn], and a mint. Go twin:
# TestRegistriesTLSCertDoesNotReadThroughALinkedDirectoryOutOfTheProject.
@test "registries_tls_cert: a legacy file is not read through a linked directory that leads out of the project" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  local legacy="${BATS_TEST_TMPDIR}/.secrets/tls/registries" outside="${BATS_FILE_TMPDIR}/real-${BATS_TEST_NUMBER}"
  local -a sans=()
  mapfile -t sans < <(lo::registry_tls_sans)
  _leaf "${legacy}" "${sans[@]}"
  mkdir -p "${outside}"
  mv "${legacy}/tls.key" "${outside}/tls.key"
  ln -s "${outside}" "${BATS_TEST_TMPDIR}/.secrets/real"
  ln -s ../../real/tls.key "${legacy}/tls.key"

  run lo::registries_tls_cert test.lok8s.dev
  assert_success
  assert_line "[warn] registry TLS: the legacy file ${legacy}/tls.key is a symbolic link out of the project, which lo does not read. Minting a fresh certificate."
  [ "$(grep -c '\[warn\]' <<<"${output}")" -eq 1 ]
  refute_output --partial "registry TLS cert imported from"
  [ -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml" ]
  run _vol_file lok8s-registry-tls tls.key
  assert_output "$(_plugin_file tls.key)"
  [ -f "${outside}/tls.key" ]
}

# lo writes no scratch dir through a symbolic link: a linked domain dir, or
# a linked clusters dir, stops the run with the error line before it
# writes anything. Go twin: TestRegistriesTLSCertRefusesALinkOnTheScratchPath.
@test "registries_tls_cert: a link on the path to the domain dir stops the run" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  local domain_dir="${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev" linked link moved
  for linked in domain clusters; do
    link="${domain_dir}"
    [[ "${linked}" == domain ]] || link="${BATS_TEST_TMPDIR}/clusters"
    moved="${BATS_FILE_TMPDIR}/moved-${BATS_TEST_NUMBER}-${linked}"
    mv "${link}" "${moved}"
    ln -s "${moved}" "${link}"

    run lo::registries_tls_cert test.lok8s.dev
    assert_failure
    assert_line "error: registry TLS: lo does not make its scratch directory in ${domain_dir} through the symbolic link ${link}. Next: replace the link with a directory"
    [ ! -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml" ]
    run grep -c 'docker volume create' "${DOCKER_LOG}"
    assert_output "0"
    run bash -c "ls -d '${moved}'/.registry-tls-tmp.* '${moved}'/*/.registry-tls-tmp.* 2>/dev/null"
    assert_output ""

    rm -- "${link}"
    mv "${moved}" "${link}"
  done
}

# A scratch dir that lo cannot remove is a [warn] that names it: it can
# hold a private key. The docker stub takes the write permission of the
# domain dir at the volume create of the mint. Go twin:
# TestRegistriesTLSCertWarnsAboutAScratchDirThatStays.
@test "registries_tls_cert: a scratch dir that lo cannot remove is a warning" {
  [[ "$(id -u)" -ne 0 ]] || skip "root removes the scratch dir without the write permission"
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  local domain_dir="${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev"
  local -a left=()
  eval "_inner_docker() $(declare -f docker | tail -n +2)"
  docker() {
    [[ "${*}" != "volume create lok8s-registry-tls" ]] || chmod 0555 "${domain_dir}"
    _inner_docker "$@"
  }

  run lo::registries_tls_cert test.lok8s.dev
  chmod 0755 "${domain_dir}"
  mapfile -t left < <(compgen -G "${domain_dir}/.registry-tls-tmp.*")
  [ "${#left[@]}" -eq 1 ] || { echo "want the one scratch dir that stays, got: ${left[*]}"; false; }
  assert_line "[warn] registry TLS: lo cannot remove the scratch directory ${left[0]}, which can hold a private key. Next: remove it by hand"
}

# A .. in a link text that comes after a link goes up from the target of
# that link, as the kernel resolves the path. Here tls.key -> sub/../key.pem,
# and sub is a link to a directory elsewhere in the project. The kernel
# reads the key next to the target of sub; a lexical clean would read the
# decoy in the legacy directory, which is not the key of the certificate.
# Go twin: TestRegistriesTLSCertResolvesADotDotAfterALinkAsTheKernelDoes.
@test "registries_tls_cert: a .. after a link in a legacy link text resolves as the kernel does" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  local legacy="${BATS_TEST_TMPDIR}/.secrets/tls/registries" other="${BATS_TEST_TMPDIR}/.secrets/other"
  local decoy="${BATS_TEST_TMPDIR}/decoy"
  local -a sans=()
  mapfile -t sans < <(lo::registry_tls_sans)
  _leaf "${legacy}" "${sans[@]}"
  _leaf "${decoy}" "${sans[@]}"
  lo::registry_tls_sans > "${legacy}/.sans"
  mkdir -p "${other}/deep"
  mv "${legacy}/tls.key" "${other}/key.pem"
  cp "${decoy}/tls.key" "${legacy}/key.pem"
  ln -s ../../other/deep "${legacy}/sub"
  ln -s sub/../key.pem "${legacy}/tls.key"

  run lo::registries_tls_cert test.lok8s.dev
  assert_success
  [ ! -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml" ]   # imported, nothing minted
  run _vol_file lok8s-registry-tls tls.key
  assert_output "$(cat "${other}/key.pem")"
}

# A legacy file with a byte that PEM text does not hold is not imported:
# the key check drops the 0x01 bytes for the read of the volume, and the
# import stores the bytes that it checks. One [warn], and a mint. Go twin:
# TestRegistriesTLSCertDoesNotImportAByteOutsidePEMText.
@test "registries_tls_cert: a legacy file with a byte outside PEM text is not imported" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  local legacy="${BATS_TEST_TMPDIR}/.secrets/tls/registries" key="${BATS_TEST_TMPDIR}/key.pem" case
  local -a sans=()
  mapfile -t sans < <(lo::registry_tls_sans)
  for case in plain key-line key-end crt-end; do
    rm -rf "${FAKE_VOL}/volumes/lok8s-registry-tls" "${BATS_TEST_TMPDIR}/plugin-manifest.yaml"
    _leaf "${legacy}" "${sans[@]}"
    lo::registry_tls_sans > "${legacy}/.sans"
    mv "${legacy}/tls.key" "${key}"
    case "${case}" in
      plain) cp "${key}" "${legacy}/tls.key" ;;
      key-line) awk 'NR <= 2 { printf "%s\001\n", $0; next } { print }' "${key}" > "${legacy}/tls.key" ;;
      key-end) { cat "${key}"; printf '\001'; } > "${legacy}/tls.key" ;;
      crt-end) cp "${key}" "${legacy}/tls.key"; printf '\001' >> "${legacy}/tls.crt" ;;
    esac
    run lo::registries_tls_cert test.lok8s.dev
    assert_success
    if [[ "${case}" == plain ]]; then
      assert_output --partial "registry TLS cert imported from ${legacy} into volume lok8s-registry-tls."
      continue
    fi
    assert_line "[warn] registry TLS: the legacy directory ${legacy} holds no valid pair for the registry hosts. Minting a fresh certificate."
    refute_output --partial "registry TLS cert imported from"
    [ -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml" ] || { echo "case ${case}: no mint"; false; }
    run _vol_file lok8s-registry-tls tls.key
    assert_output "$(_plugin_file tls.key)"
  done
}

# lo takes the key types that Go's tls.X509KeyPair loads, without P-224:
# RSA, ECDSA on P-256, P-384 or P-521, and Ed25519. A legacy pair with a
# P-224 or an Ed448 key is no pair: one [warn], and a mint. Go twin:
# TestRegistriesTLSCertImportsTheKeyTypesThatGoLoads.
@test "registries_tls_cert: the import takes the key types that Go loads" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  local legacy="${BATS_TEST_TMPDIR}/.secrets/tls/registries" kind
  local -a sans=()
  mapfile -t sans < <(lo::registry_tls_sans)
  for kind in rsa p384 ed25519 p224 ed448; do
    rm -rf "${FAKE_VOL}/volumes/lok8s-registry-tls" "${BATS_TEST_TMPDIR}/plugin-manifest.yaml"
    LEAF_KEY="${kind}" _leaf "${legacy}" "${sans[@]}"
    lo::registry_tls_sans > "${legacy}/.sans"
    cp "${legacy}/tls.key" "${BATS_TEST_TMPDIR}/key.pem"
    run lo::registries_tls_cert test.lok8s.dev
    assert_success
    case "${kind}" in
      rsa | p384 | ed25519)
        assert_output --partial "registry TLS cert imported from ${legacy} into volume lok8s-registry-tls."
        [ ! -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml" ] || { echo "case ${kind}: a mint"; false; }
        run _vol_file lok8s-registry-tls tls.key
        assert_output "$(cat "${BATS_TEST_TMPDIR}/key.pem")"
        ;;
      *)
        assert_line "[warn] registry TLS: the legacy directory ${legacy} holds no valid pair for the registry hosts. Minting a fresh certificate."
        refute_output --partial "registry TLS cert imported from"
        [ -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml" ] || { echo "case ${kind}: no mint"; false; }
        ;;
    esac
  done
}

# The bash tree cannot hold its scratch dir open across its steps as Go
# does. Before each step that writes, changes or removes in the scratch
# dir, it checks that the path still names the directory that it made
# (device and inode). A directory that takes the place of the scratch dir
# stops the run at the next step: lo writes, changes and removes nothing in
# that directory, and it stores nothing. The cases swap the dir before the
# plugin run, in the plugin run, at the write of tls.crt and of tls.key, at
# the volume create and after the modes. Each case has its own fake docker
# state. Go twin of the removal:
# TestRegistriesTLSMintDoesNotRemoveADirThatTookThePlaceOfItsScratchDir.
@test "registries_tls_cert: a scratch dir that changes stops the store, and lo removes no other directory" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  local arm="${BATS_TEST_TMPDIR}/armed" step aside s
  eval "_inner_docker() $(declare -f docker | tail -n +2)"
  jq() {
    if [[ "${*}" == "-s -c ." ]] && _armed jq; then _swap_scratch "${aside}"; fi
    command jq "$@"
  }
  base64() {
    if [[ "${1}" == -d ]]; then
      if _armed base64-crt; then
        _swap_scratch "${aside}"
      elif _armed base64-key; then
        echo base64-key-now > "${arm}"
      elif _armed base64-key-now; then
        _swap_scratch "${aside}"
      fi
    fi
    command base64 "$@"
  }
  docker() {
    if [[ "${*}" == "volume create lok8s-registry-tls" ]] && _armed docker; then _swap_scratch "${aside}"; fi
    _inner_docker "$@"
  }
  chmod() {
    command chmod "$@" || return
    if [[ "${!#}" == */.sans ]] && _armed chmod; then _swap_scratch "${aside}"; fi
  }
  for step in jq plugin base64-crt base64-key docker chmod; do
    aside="${BATS_TEST_TMPDIR}/aside-${step}"
    export FAKE_VOL="${BATS_TEST_TMPDIR}/fake-docker-${step}" DOCKER_LOG="${BATS_TEST_TMPDIR}/docker-${step}.log"
    mkdir -p "${FAKE_VOL}/volumes" "${FAKE_VOL}/containers"
    : > "${DOCKER_LOG}"
    if [[ "${step}" == plugin ]]; then
      export SWAP_IN_PLUGIN="${aside}"
    else
      echo "${step}" > "${arm}"
    fi
    : > "${BATS_TEST_TMPDIR}/plugin-manifest.yaml"

    run lo::registries_tls_cert test.lok8s.dev
    unset SWAP_IN_PLUGIN
    [ -f "${aside}.path" ] || { echo "${step}: the case swapped nothing"; false; }
    _assert_swapped "${step}" "${aside}.path"
    if [[ "${step}" == jq ]]; then
      [ ! -s "${BATS_TEST_TMPDIR}/plugin-manifest.yaml" ] || { echo "the plugin ran in the directory in the place of the scratch dir"; false; }
    fi
    s=$(cat "${aside}.path")
    mv -- "${s}" "${aside}.left"   # out of the domain dir, for the next case
  done
}

# The store takes regular files only. A link in the scratch dir stops it
# before lo changes the mode of the file at the end of the link, and lo
# stores nothing.
@test "registries_tls_cert: a link in the scratch dir stops the store, and lo changes nothing through it" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  local domain_dir="${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev" outside="${BATS_TEST_TMPDIR}/outside" s
  printf OUTSIDE > "${outside}"
  chmod 0640 "${outside}"
  eval "_inner_docker() $(declare -f docker | tail -n +2)"
  docker() {
    if [[ "${*}" == "volume create lok8s-registry-tls" ]]; then
      s=$(compgen -G "${domain_dir}/.registry-tls-tmp.*")
      ln -sf -- "${outside}" "${s}/.sans"
      printf '%s\n' "${s}" > "${BATS_TEST_TMPDIR}/linked"
    fi
    _inner_docker "$@"
  }

  run lo::registries_tls_cert test.lok8s.dev
  assert_failure
  s=$(cat "${BATS_TEST_TMPDIR}/linked")
  assert_line "error: registry TLS: the scratch file ${s}/.sans is no regular file, so lo stops. Next: check ${domain_dir}"
  [ "$(stat -c %a "${outside}")" = 640 ] || { echo "lo changed the mode of the file at the end of the link"; false; }
  [ "$(cat "${outside}")" = OUTSIDE ]
  [ "$(grep -c -F 'docker cp - ' "${DOCKER_LOG}")" -eq 0 ]
  [ -z "$(compgen -G "${domain_dir}/.registry-tls-tmp.*")" ]   # lo removed its own scratch dir
}

# The import copies the legacy files into its scratch dir. A directory that
# takes the place of the scratch dir before a copy stops the import: lo
# writes no legacy byte into that directory, removes nothing there, stores
# nothing and keeps the legacy files.
@test "registries_tls_cert: a scratch dir that changes during the import copy stops the import" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  local legacy="${BATS_TEST_TMPDIR}/.secrets/tls/registries" aside="${BATS_TEST_TMPDIR}/aside"
  local -a sans=()
  mapfile -t sans < <(lo::registry_tls_sans)
  _leaf "${legacy}" "${sans[@]}"
  lo::registry_tls_sans > "${legacy}/.sans"
  realpath() {
    if _armed realpath; then _swap_scratch "${aside}"; fi
    command realpath "$@"
  }
  echo realpath > "${BATS_TEST_TMPDIR}/armed"

  run lo::registries_tls_cert test.lok8s.dev
  _assert_swapped import "${aside}.path"
  [ ! -f "${BATS_TEST_TMPDIR}/plugin-manifest.yaml" ]   # no mint after the stop
  [ -f "${legacy}/tls.crt" ] && [ -f "${legacy}/tls.key" ]
}

# The sweep removes only the scratch dir that it aged. After the lock, the
# directory open on the locked descriptor must be the one that find aged
# (device and inode), and still older than one hour. Go twin:
# TestRegistriesTLSMintSweepsOnlyTheScratchDirThatItAged.
@test "registries_tls_cert: the sweep removes only the scratch dir that it aged and locked" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  local domain_dir="${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev" arm="${BATS_TEST_TMPDIR}/armed" hfd
  local a="${domain_dir}/.registry-tls-tmp.aged" b="${BATS_TEST_TMPDIR}/other-old"
  # An entry made in the aged dir after find read it: only the age differs.
  mkdir -p "${a}"
  printf OLDKEY > "${a}/tls.key"
  touch -d '2 hours ago' "${a}"
  find() {
    command find "$@"
    local rc=$?
    if [[ "${*}" == *-mmin* ]] && _armed find-entry; then printf keep > "${a}/keep"; fi
    return "${rc}"
  }
  echo find-entry > "${arm}"
  run lo::registries_tls_cert test.lok8s.dev
  assert_success
  [ -f "${a}/keep" ] || { echo "the sweep removed a scratch dir that got an entry after find aged it"; false; }
  mv -- "${a}" "${BATS_TEST_TMPDIR}/aged-entry"

  # A run holds the aged dir. Between find and the open, a link to another
  # old dir takes its place, and the aged dir comes back after the lock. The
  # lock is then on the other dir, so lo must not remove the aged dir. A new
  # fake docker state, so that this run mints (and sweeps) again.
  export FAKE_VOL="${BATS_TEST_TMPDIR}/fake-docker-held" DOCKER_LOG="${BATS_TEST_TMPDIR}/docker-held.log"
  mkdir -p "${FAKE_VOL}/volumes" "${FAKE_VOL}/containers"
  : > "${DOCKER_LOG}"
  mkdir -p "${a}" "${b}"
  printf HELDKEY > "${a}/tls.key"
  touch -d '2 hours ago' "${a}" "${b}"
  exec {hfd}<"${a}"
  command flock -n "${hfd}"
  find() {
    command find "$@"
    local rc=$?
    if [[ "${*}" == *-mmin* ]] && _armed find-link; then
      mv -- "${a}" "${a}.away" && ln -s -- "${b}" "${a}" && echo flock-back > "${arm}"
    fi
    return "${rc}"
  }
  flock() {
    command flock "$@" || return
    if _armed flock-back; then
      unlink -- "${a}" && mv -- "${a}.away" "${a}" && : > "${BATS_TEST_TMPDIR}/swapped-back"
    fi
  }
  echo find-link > "${arm}"
  run lo::registries_tls_cert test.lok8s.dev
  exec {hfd}<&-
  assert_success
  [ -f "${a}/tls.key" ] || { echo "the sweep removed a scratch dir that another run holds, after a lock on another dir"; false; }
  [ -f "${BATS_TEST_TMPDIR}/swapped-back" ] || { echo "the case did not run"; false; }
  [ -d "${b}" ]
}

# _plant <name> <target>: a link to <target> at <name> in the scratch dir of
# the run. Its path goes to ${BATS_TEST_TMPDIR}/planted.
_plant() {
  local s
  s=$(compgen -G "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/.registry-tls-tmp.*") || return 1
  ln -s -- "${2}" "${s}/${1}" && printf '%s\n' "${s}/${1}" > "${BATS_TEST_TMPDIR}/planted"
}

# _import_pair: a valid legacy pair with its .sans.
_import_pair() {
  local legacy="${BATS_TEST_TMPDIR}/.secrets/tls/registries"
  local -a sans=()
  mapfile -t sans < <(lo::registry_tls_sans)
  _leaf "${legacy}" "${sans[@]}"
  lo::registry_tls_sans > "${legacy}/.sans"
}

# Each write into the scratch dir makes a new file only. A file or a link
# that is at the name before the write stops the run: lo writes nothing
# through the link, and stores nothing. The cases put a link to a file out
# of the scratch dir at tls.crt and tls.key of the mint (at the decode of
# the file), a link to no file at .sans of the mint, and a link at tls.key
# of the import (at the second copy). Go writes no scratch file.
@test "registries_tls_cert: a link at a scratch file before its write stops the run" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  local domain_dir="${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev" arm="${BATS_TEST_TMPDIR}/armed"
  local outside="${BATS_TEST_TMPDIR}/outside" c name target f
  base64() {
    if [[ "${1}" == -d ]]; then
      if _armed crt; then
        _plant tls.crt "${outside}"
      elif _armed key; then
        echo key-now > "${arm}"
      elif _armed key-now; then
        _plant tls.key "${outside}"
      elif _armed sans; then
        echo sans-now > "${arm}"
      elif _armed sans-now; then
        _plant .sans "${BATS_TEST_TMPDIR}/no-such-file"
      fi
    fi
    command base64 "$@"
  }
  realpath() {
    if _armed import-key; then
      echo import-key-now > "${arm}"
    elif _armed import-key-now; then
      _plant tls.key "${outside}"
    fi
    command realpath "$@"
  }
  for c in crt:tls.crt key:tls.key sans:.sans import-key:tls.key; do
    name="${c#*:}" c="${c%%:*}"
    export FAKE_VOL="${BATS_TEST_TMPDIR}/fake-docker-${c}" DOCKER_LOG="${BATS_TEST_TMPDIR}/docker-${c}.log"
    mkdir -p "${FAKE_VOL}/volumes" "${FAKE_VOL}/containers"
    : > "${DOCKER_LOG}"
    printf OUTSIDE > "${outside}"
    chmod 0640 "${outside}"
    rm -f -- "${BATS_TEST_TMPDIR}/planted"
    [[ "${c}" != import-* ]] || _import_pair
    echo "${c}" > "${arm}"

    run lo::registries_tls_cert test.lok8s.dev
    assert_failure
    [ -f "${BATS_TEST_TMPDIR}/planted" ] || { echo "${c}: the case planted nothing"; false; }
    f=$(cat "${BATS_TEST_TMPDIR}/planted")
    [ "${f##*/}" = "${name}" ]
    assert_line "error: registry TLS: the scratch file ${f} is there before lo writes it, so lo stops. Next: check ${domain_dir}"
    [ "$(cat "${outside}")" = OUTSIDE ] || { echo "${c}: lo wrote through the link"; false; }
    [ "$(stat -c %a "${outside}")" = 640 ] || { echo "${c}: lo changed the mode of the file at the end of the link"; false; }
    [ ! -e "${BATS_TEST_TMPDIR}/no-such-file" ] || { echo "${c}: lo made the file at the end of the link"; false; }
    [ "$(grep -c -F 'docker cp - ' "${DOCKER_LOG}")" -eq 0 ] || { echo "${c}: lo stored files"; false; }
    [ -z "$(compgen -G "${domain_dir}/.registry-tls-tmp.*")" ] || { echo "${c}: lo left its scratch dir"; false; }
  done
}

# The check before a write cannot hold the name: a link can take its place
# after the check. bash writes under set -C (noclobber), so it opens the
# new file with O_CREAT|O_EXCL, and the open fails on the link. The cases
# put the link at tls.key of the mint and at tls.crt of the import, in a
# stub of the check (lo::registry_tls_absent) that then passes.
@test "registries_tls_cert: a link that takes the place of a scratch file after its check fails the write" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  local domain_dir="${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev" arm="${BATS_TEST_TMPDIR}/armed"
  local outside="${BATS_TEST_TMPDIR}/outside" c name f
  eval "_inner_absent() $(declare -f lo::registry_tls_absent | tail -n +2)"
  lo::registry_tls_absent() {
    if [[ "${1}" == */"$(cat "${BATS_TEST_TMPDIR}/at" 2>/dev/null)" ]] && _armed absent; then
      ln -s -- "${outside}" "${1}" && printf '%s\n' "${1}" > "${BATS_TEST_TMPDIR}/planted"
      return 0
    fi
    _inner_absent "$@"
  }
  for c in mint:tls.key import:tls.crt; do
    name="${c#*:}" c="${c%%:*}"
    export FAKE_VOL="${BATS_TEST_TMPDIR}/fake-docker-${c}" DOCKER_LOG="${BATS_TEST_TMPDIR}/docker-${c}.log"
    mkdir -p "${FAKE_VOL}/volumes" "${FAKE_VOL}/containers"
    : > "${DOCKER_LOG}"
    printf OUTSIDE > "${outside}"
    chmod 0640 "${outside}"
    rm -f -- "${BATS_TEST_TMPDIR}/planted"
    [[ "${c}" != import ]] || _import_pair
    echo "${name}" > "${BATS_TEST_TMPDIR}/at"
    echo absent > "${arm}"

    run lo::registries_tls_cert test.lok8s.dev
    assert_failure
    [ -f "${BATS_TEST_TMPDIR}/planted" ] || { echo "${c}: the case planted nothing"; false; }
    f=$(cat "${BATS_TEST_TMPDIR}/planted")
    assert_line "error: registry TLS: lo cannot write the new scratch file ${f}, so lo stops. Next: check ${domain_dir}"
    [ "$(cat "${outside}")" = OUTSIDE ] || { echo "${c}: lo wrote through the link"; false; }
    [ "$(stat -c %a "${outside}")" = 640 ]
    [ "$(grep -c -F 'docker cp - ' "${DOCKER_LOG}")" -eq 0 ] || { echo "${c}: lo stored files"; false; }
  done
}

@test "registries: every container mounts the volume read-only; a new cert recreates them" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker
  export LOK8S_NONINTERACTIVE=1

  lo::registries_tls_cert test.lok8s.dev
  run lo::registries test.lok8s.dev "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  assert_success
  run grep -c -- '^docker run .* --volume lok8s-registry-tls:/etc/registry/certs:ro ' "${DOCKER_LOG}"
  assert_output "3"
  run grep -c -- '^docker run .*\.secrets' "${DOCKER_LOG}"
  assert_output "0"

  # A different cert changes the config hash: the running containers are
  # recreated. Each mint of the stub makes a new leaf.
  echo stale > "${FAKE_VOL}/volumes/lok8s-registry-tls/.sans"
  lo::registries_tls_cert test.lok8s.dev
  run lo::registries test.lok8s.dev "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  assert_success
  assert_output --partial "registry/lok8s-registry-build configured"
}

@test "registries: fails without a cert in the volume, starts nothing" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_docker

  run lo::registries test.lok8s.dev "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  assert_failure
  assert_output --partial "volume lok8s-registry-tls holds no complete tls.crt + tls.key pair. Next: lo up"
  run grep -c '^docker run ' "${DOCKER_LOG}"
  assert_output "0"
}

@test "cleanup_registries: removes the cert volume with the data volumes" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  _stub_secret_plugin
  _stub_docker

  lo::registries_tls_cert test.lok8s.dev
  [ -d "${FAKE_VOL}/volumes/lok8s-registry-tls" ]
  lo::cleanup_registries test-tls
  [ ! -d "${FAKE_VOL}/volumes/lok8s-registry-tls" ]
}

# ── lo registry tls status | renew ───────────────────────

# The registry lib on top of the driver utils, with the domain the leaves
# inherit from main::registry.
_source_registry_lib() {
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  domain::require_driver() { :; }
  # libs/registry sources its deps from ${PATH_LOK8S}: the real tree.
  export PATH_LOK8S="${_PROJECT_ROOT}/.lok8s"
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/libs/registry"
  export DOMAIN_NAME=test.lok8s.dev
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  export LOK8S_NONINTERACTIVE=1
}

@test "tls status: no volume yet" {
  _write_tls_spec true
  _source_registry_lib
  _stub_docker

  run tls::status
  assert_success
  assert_line --index 0 "registry TLS  on"
  assert_line --index 1 "volume        lok8s-registry-tls"
  assert_line --index 2 "certificate   none. The volume does not exist. Next: lo up"
  assert_line --index 3 "containers"
  assert_line --index 4 "  lok8s-registry-build         absent"
}

@test "tls status: plain mode" {
  _write_tls_spec false
  _source_registry_lib
  _stub_docker

  run tls::status
  assert_success
  assert_output "registry TLS  off (spec.registries.tls: false in test.lok8s.dev)"
}

@test "tls status: a real leaf prints its dates, SANs and every container's mount" {
  command -v openssl >/dev/null 2>&1 || skip "openssl not installed"
  _write_tls_spec true
  _source_registry_lib
  _stub_secret_plugin
  _stub_docker
  # A self-signed leaf with the registry SANs stands in for the plugin's.
  local leaf="${BATS_TEST_TMPDIR}/leaf"
  openssl req -x509 -newkey rsa:2048 -nodes -keyout "${leaf}.key" -out "${leaf}.crt" -days 2 \
    -subj "/CN=lok8s.local" \
    -addext "subjectAltName=DNS:lok8s.local,DNS:lok8s.cache,IP:10.125.50.101" >/dev/null 2>&1
  local plugin="${KUSTOMIZE_PLUGIN_HOME}/secrets.lok8s.dev/v1/secret/Secret"
  cat > "${plugin}" <<STUB
#!/usr/bin/env bash
cat > "${BATS_TEST_TMPDIR}/plugin-manifest.yaml"
printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: registries-tls\n  namespace: lok8s-system\ntype: kubernetes.io/tls\ndata:\n  tls.crt: %s\n  tls.key: %s\n' "\$(base64 -w0 '${leaf}.crt')" "\$(base64 -w0 '${leaf}.key')"
STUB
  lo::registries_tls_cert test.lok8s.dev
  lo::registries test.lok8s.dev "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml" >/dev/null
  # One container of the set still runs with the pre-v0.4.0 bind mount.
  printf 'running\n\nbind|/home/me/proj/.secrets/tls/registries\n' > "${FAKE_VOL}/containers/lok8s-registry-cache"

  run tls::status
  assert_success
  assert_line --regexp '^not before    20[0-9]{2}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$'
  assert_line --regexp '^not after     20[0-9]{2}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$'
  assert_line "sans          lok8s.local lok8s.cache 10.125.50.101"
  assert_line "  lok8s-registry-build         volume lok8s-registry-tls"
  assert_line "  lok8s-registry-cache         bind /home/me/proj/.secrets/tls/registries (legacy). Next: lo registry down && lo registry up"
  assert_line "  lok8s-registry-io-docker     volume lok8s-registry-tls"
  refute_output --partial "san set       stale"

  echo "lok8s.local" > "${FAKE_VOL}/volumes/lok8s-registry-tls/.sans"
  run tls::status
  assert_line "san set       stale. The registries changed since the mint. Next: lo registry tls renew"
}

@test "tls status: the dates print the same through the BSD date fallback (no -d, -j -f)" {
  command -v openssl >/dev/null 2>&1 || skip "openssl not installed"
  _write_tls_spec true
  _source_registry_lib
  _stub_secret_plugin
  _stub_docker
  local leaf="${BATS_TEST_TMPDIR}/leaf"
  openssl req -x509 -newkey rsa:2048 -nodes -keyout "${leaf}.key" -out "${leaf}.crt" -days 2 \
    -subj "/CN=lok8s.local" -addext "subjectAltName=DNS:lok8s.local" >/dev/null 2>&1
  local plugin="${KUSTOMIZE_PLUGIN_HOME}/secrets.lok8s.dev/v1/secret/Secret"
  cat > "${plugin}" <<STUB
#!/usr/bin/env bash
cat > "${BATS_TEST_TMPDIR}/plugin-manifest.yaml"
printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: registries-tls\n  namespace: lok8s-system\ntype: kubernetes.io/tls\ndata:\n  tls.crt: %s\n  tls.key: %s\n' "\$(base64 -w0 '${leaf}.crt')" "\$(base64 -w0 '${leaf}.key')"
STUB
  lo::registries_tls_cert test.lok8s.dev

  run tls::status
  assert_success
  local gnu_before gnu_after
  gnu_before=$(grep '^not before' <<<"${output}")
  gnu_after=$(grep '^not after' <<<"${output}")
  [[ "${gnu_before}" =~ ^not\ before\ +20[0-9]{2}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$ ]]

  # A BSD-shaped date: `-d`/`-ud` fail, `-j -f FMT INPUT +OUT` succeeds
  # (answered by the real GNU date on the same input, so the stub proves the
  # fallback branch is taken and prints the same string).
  date() {
    case "${1}" in
      -d|-ud|-u) return 1 ;;
      -j)
        # The fallback must hand BSD date openssl's exact shape and the
        # matching format string; anything else fails loudly.
        if [[ "${2}" != "-f" || "${3}" != '%b %e %H:%M:%S %Y %Z' ]]; then
          echo "date stub: unexpected -j arguments: ${*}" >&2
          return 99
        fi
        if [[ ! "${4}" =~ ^[A-Z][a-z]{2}\ [\ 0-9][0-9]\ [0-9]{2}:[0-9]{2}:[0-9]{2}\ [0-9]{4}\ GMT$ ]]; then
          echo "date stub: input is not openssl's 'Mon [ d]d HH:MM:SS YYYY GMT' shape: '${4}'" >&2
          return 99
        fi
        command date -ud "${4}" "${5}"
        ;;
      *) command date "$@" ;;
    esac
  }
  export -f date
  run tls::status
  assert_success
  assert_line "${gnu_before}"
  assert_line "${gnu_after}"
  # A single-digit day is space-padded by openssl (`Sep  4 …`); the same
  # stub takes it through the fallback branch.
  run _tls_rfc3339 "Sep  4 15:00:00 2026 GMT"
  assert_success
  assert_output "2026-09-04T15:00:00Z"
  run _tls_rfc3339 "2026-09-04"   # not openssl's shape: the stub refuses, the helper echoes the input
  assert_output "2026-09-04"
  unset -f date
}

@test "tls renew: re-mints into the volume and restarts only the existing containers" {
  _write_tls_spec true
  _source_registry_lib
  _stub_secret_plugin
  _stub_docker

  lo::registries_tls_cert test.lok8s.dev
  lo::registries test.lok8s.dev "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml" >/dev/null
  rm -f "${FAKE_VOL}/containers/lok8s-registry-io-docker"   # one container of the set is absent
  local before
  before="$(_vol_file lok8s-registry-tls tls.crt)"
  : > "${DOCKER_LOG}"

  run tls::renew
  assert_success
  assert_line --index 0 "registry TLS renewed: volume lok8s-registry-tls, 5 SANs"
  assert_line --index 1 "restarted lok8s-registry-build"
  assert_line --index 2 "restarted lok8s-registry-cache"
  assert_line --index 3 "Next: run 'lo up' in each cluster that uses the set. It picks the certificate up there."
  refute_output --partial "restarted lok8s-registry-io-docker"
  run _vol_file lok8s-registry-tls tls.crt
  assert_output "$(_plugin_file tls.crt)"
  [ "${output}" != "${before}" ]
  run cat "${DOCKER_LOG}"
  refute_output --partial "docker volume create"
  assert_output --partial "docker restart lok8s-registry-build"
  refute_output --partial "docker restart lok8s-registry-io-docker"
}

# Renew removes a legacy pair, as each mint does, and does not restart a
# container that bind-mounts the legacy directory: a restart would not find
# the pair. A [warn] names the recreate command.
# Go twin: TestRegistryTLSRenewKeepsALegacyMountAndRetiresThePair.
@test "tls renew: a container with the legacy mount is not restarted, and the legacy pair goes" {
  _write_tls_spec true
  _source_registry_lib
  _stub_secret_plugin
  _stub_docker

  lo::registries_tls_cert test.lok8s.dev
  lo::registries test.lok8s.dev "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml" >/dev/null
  local legacy="${BATS_TEST_TMPDIR}/.secrets/tls/registries"
  mkdir -p "${legacy}"
  _pem CERTIFICATE LEGACYCRT > "${legacy}/tls.crt"
  _pem "PRIVATE KEY" LEGACYKEY > "${legacy}/tls.key"
  printf 'running\n\nbind|%s\n' "${legacy}" > "${FAKE_VOL}/containers/lok8s-registry-cache"
  : > "${DOCKER_LOG}"

  run tls::renew
  assert_success
  assert_output --partial "registry TLS: lok8s-registry-cache mounts the legacy directory ${legacy} and keeps the old certificate. Next: lo registry down && lo registry up"
  [ "$(grep -c '\[warn\]' <<<"${output}")" -eq 1 ]
  assert_line "restarted lok8s-registry-build"
  refute_output --partial "restarted lok8s-registry-cache"
  [ ! -e "${legacy}/tls.key" ]
  [ ! -e "${legacy}/tls.crt" ]
  run cat "${DOCKER_LOG}"
  assert_output --partial "docker restart lok8s-registry-build"
  refute_output --partial "docker restart lok8s-registry-cache"
}

@test "tls renew: refuses in plain mode" {
  _write_tls_spec false
  _source_registry_lib
  _stub_docker

  run tls::renew
  assert_failure
  assert_output "error: spec.registries.tls is false in test.lok8s.dev. There is no certificate to renew."
  run cat "${DOCKER_LOG}"
  assert_output ""
}

# ── untrusted-CA nudge ───────────────────────────────────

@test "registries_tls_nudge: warns to run lo trust when the CA is untrusted" {
  command -v openssl >/dev/null || skip "openssl not available"
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"

  export CAROOT="${BATS_TEST_TMPDIR}/empty-caroot"   # no rootCA.pem → untrusted
  mkdir -p "${CAROOT}"

  run lo::registries_tls_nudge
  assert_success   # non-fatal
  assert_output --partial "lo trust"
}

@test "registries_tls_nudge: silent when TLS disabled" {
  _write_tls_spec false
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"

  run lo::registries_tls_nudge
  assert_success
  [ -z "${output}" ]
}

# ── image lib TLS detection ──────────────────────────────

@test "image::_registry_tls reads the active cluster JSON" {
  _write_tls_spec true
  source "${_PROJECT_ROOT}/.lok8s/drivers/lo/main"
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"

  # Source the image lib's helper in isolation.
  ARGSH_SOURCE="" source "${_PROJECT_ROOT}/.lok8s/libs/image" 2>/dev/null || true

  run image::_registry_tls
  assert_success

  _write_tls_spec false
  lo::read_network_config "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  run image::_registry_tls
  assert_failure
}

@test "image::_registry_tls follows --domain, not DOMAIN_NAME (issue #89)" {
  # image::list / image::cache resolve their own `domain` (a `--domain X` sets
  # it), but this helper keyed off DOMAIN_NAME alone. A `lo image list
  # --domain X` therefore paired X's cache IP with the OTHER domain's TLS
  # scheme and every request failed.
  mkdir -p "${PATH_CLUSTERS}/tls.lok8s.dev" "${PATH_CLUSTERS}/plain.lok8s.dev"
  printf '{"tls":true,"registries":[]}\n'  > "${PATH_CLUSTERS}/tls.lok8s.dev/.registries.json"
  printf '{"tls":false,"registries":[]}\n' > "${PATH_CLUSTERS}/plain.lok8s.dev/.registries.json"

  ARGSH_SOURCE="" source "${_PROJECT_ROOT}/.lok8s/libs/image" 2>/dev/null || true
  unset LOK8S_REGISTRY_JSON

  # The two disagree on purpose: env says plain, the resolved domain says TLS.
  export DOMAIN_NAME="plain.lok8s.dev"
  local domain="tls.lok8s.dev"

  run image::_registry_tls
  assert_success

  # And the explicit argument wins over both.
  run image::_registry_tls "plain.lok8s.dev"
  assert_failure

  # With no domain in scope it still falls back to the env, for Tilt's local().
  unset domain
  run image::_registry_tls
  assert_failure
}

@test "image::_cache_one PASSES its domain to the TLS check" {
  # The optional [domain] parameter added for issue #89 was dead at both
  # production call sites: the behaviour rode entirely on a dynamically scoped
  # `domain` that image::_cache_one never declared, and _cache_one runs in a
  # background subshell under `--all`. It takes the domain explicitly now, and
  # this is what says so.
  mkdir -p "${PATH_CLUSTERS}/tls.lok8s.dev" "${PATH_CLUSTERS}/plain.lok8s.dev"
  printf '{"tls":true,"registries":[]}\n'  > "${PATH_CLUSTERS}/tls.lok8s.dev/.registries.json"
  printf '{"tls":false,"registries":[]}\n' > "${PATH_CLUSTERS}/plain.lok8s.dev/.registries.json"

  ARGSH_SOURCE="" source "${_PROJECT_ROOT}/.lok8s/libs/image" 2>/dev/null || true
  unset LOK8S_REGISTRY_JSON
  # Everything ambient says "plain" — only the argument says "tls".
  export DOMAIN_NAME="plain.lok8s.dev"

  local log="${BATS_TEST_TMPDIR}/docker.log"
  docker() { echo "$*" >> "${log}"; return 0; }

  image::_cache_one svc registry.example/svc:1 branch 1 10.0.0.1 0 tls.lok8s.dev
  run cat "${log}"
  assert_output --partial "manifest inspect"
  refute_output --partial "--insecure"

  : > "${log}"
  image::_cache_one svc registry.example/svc:1 branch 1 10.0.0.1 0 plain.lok8s.dev
  run cat "${log}"
  assert_output --partial "--insecure"
}
