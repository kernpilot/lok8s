#!/usr/bin/env bats
# provision_test.bats — unit tests for .lok8s/libs/provision

setup() {
  load "../test_helper"
  setup_tmpdir

  # Create a fake .lok8s domain structure in tmpdir
  export PATH_BASE="${BATS_TEST_TMPDIR}"
  mkdir -p "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev"
  mkdir -p "${BATS_TEST_TMPDIR}/.lok8s/drivers/lo"

  # Copy Lo fixture as cluster spec
  cp "${FIXTURES_DIR}/lo-cluster.lok8s.yaml" \
    "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"

  # Stub import since we're not in argsh
  import() { :; }
  export -f import

  # Stub kubehz hooks (libs/provision calls them; tested separately)
  kubehz::read_config() { :; }
  kubehz::validate_config() { return 0; }
  kubehz::register_cluster() { :; }
  export -f kubehz::read_config kubehz::validate_config kubehz::register_cluster
  export LOK8S_KUBEHZ_ACCESS="none"

  # Stub bootstrap::apply (tested separately in bootstrap_test.bats)
  bootstrap::apply() { :; }
  export -f bootstrap::apply
}

teardown() {
  teardown_tmpdir
}

# --- provision::resolve_spec ---

@test "provision::resolve_spec resolves cluster.lok8s.yaml" {
  source "${_PROJECT_ROOT}/.lok8s/libs/provision"

  provision::resolve_spec "test.lok8s.dev"
  [ "${LOK8S_SPEC_KIND}" = "cluster" ]
  [ -n "${LOK8S_SPEC_FILE}" ]
  [[ "${LOK8S_SPEC_FILE}" == *"cluster.lok8s.yaml" ]]
}

@test "provision::resolve_spec resolves deploy.lok8s.yaml" {
  # Remove cluster spec and add deploy spec
  rm -f "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  cp "${FIXTURES_DIR}/deploy-domain.lok8s.yaml" \
    "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/deploy.lok8s.yaml"

  source "${_PROJECT_ROOT}/.lok8s/libs/provision"

  provision::resolve_spec "test.lok8s.dev"
  [ "${LOK8S_SPEC_KIND}" = "deploy" ]
  [[ "${LOK8S_SPEC_FILE}" == *"deploy.lok8s.yaml" ]]
}

@test "provision::resolve_spec fails for missing domain" {
  source "${_PROJECT_ROOT}/.lok8s/libs/provision"

  run provision::resolve_spec "nonexistent.domain"
  assert_failure
}

# --- provision::dispatch ---

@test "provision::dispatch reads .kind from cluster spec and sources kind script" {
  # Mock yq to return "Lo" as the kind
  yq() {
    _kind_read_reply "Lo" "$@" && return
    case "$1" in
      -r)
        case "$2" in
          '.spec.gitops.provider // ""') echo "" ;;
          *) echo "" ;;
        esac
        ;;
      *) echo "" ;;
    esac
  }
  export -f yq

  # Create a fake kind script that implements the contract
  cat > "${BATS_TEST_TMPDIR}/.lok8s/drivers/lo/main" <<'SCRIPT'
driver::provision() {
  echo "provision_called: $1 $2"
}
SCRIPT

  source "${_PROJECT_ROOT}/.lok8s/libs/provision"

  run provision::dispatch "test.lok8s.dev"
  assert_success
  assert_output --partial "provision_called"
}

@test "provision::dispatch fails for deploy domains" {
  rm -f "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  cp "${FIXTURES_DIR}/deploy-domain.lok8s.yaml" \
    "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/deploy.lok8s.yaml"

  source "${_PROJECT_ROOT}/.lok8s/libs/provision"

  run provision::dispatch "test.lok8s.dev"
  assert_failure
  assert_output --partial "Cannot provision a deployment domain"
}

@test "provision::dispatch fails for unknown kind" {
  yq() {
    _kind_read_reply "UnknownKind" "$@" && return
    case "$2" in
      *) echo "" ;;
    esac
  }
  export -f yq

  source "${_PROJECT_ROOT}/.lok8s/libs/provision"

  run provision::dispatch "test.lok8s.dev"
  assert_failure
  assert_output --partial "Unknown cluster kind"
}

@test "provision::dispatch fails when kind script missing driver::provision" {
  yq() {
    _kind_read_reply "Lo" "$@" && return
    case "$2" in
      *) echo "" ;;
    esac
  }
  export -f yq

  # Create a kind script that does NOT implement driver::provision
  cat > "${BATS_TEST_TMPDIR}/.lok8s/drivers/lo/main" <<'SCRIPT'
# Missing driver::provision on purpose
driver::helper() { echo "helper"; }
SCRIPT

  source "${_PROJECT_ROOT}/.lok8s/libs/provision"

  run provision::dispatch "test.lok8s.dev"
  assert_failure
  assert_output --partial "Driver contract violation"
}

@test "provision::dispatch --bootstrap skips driver::provision but runs driver::export + bootstrap::apply" {
  yq() {
    _kind_read_reply "Lo" "$@" && return
    case "$2" in
      .metadata.name*) echo "test-cluster" ;;
      *) echo "" ;;
    esac
  }
  export -f yq

  # An existing kubeconfig so the --bootstrap guard passes
  mkdir -p "${BATS_TEST_TMPDIR}/.kubeconfig"
  touch "${BATS_TEST_TMPDIR}/.kubeconfig/test-cluster.yaml"

  cat > "${BATS_TEST_TMPDIR}/.lok8s/drivers/lo/main" <<'SCRIPT'
driver::provision() { echo "provision_called"; }
driver::export() { echo "export_called"; kind=kubeone; }
SCRIPT

  # Marker for bootstrap::apply (setup stubs it to a no-op). It gets the
  # kind of provision::read_kind and does not read it again. driver::export
  # sets the local kind of provision::dispatch: the apply gets the read-only
  # copy, not that local.
  bootstrap::apply() { echo "bootstrap_applied: $1 kind=${4-none}"; }
  export -f bootstrap::apply

  source "${_PROJECT_ROOT}/.lok8s/libs/provision"

  # bootstrap_only passed as the 2nd dispatch arg (the -b flag, provision-scoped)
  run provision::dispatch "test.lok8s.dev" 1
  assert_success
  assert_output --partial "export_called"
  assert_output --partial "bootstrap_applied: test.lok8s.dev kind=lo"
  [[ "${output}" != *"provision_called"* ]]
}

@test "provision::dispatch (#312): a failed registration stops before the bootstrap and names lo provision --bootstrap" {
  yq() {
    _kind_read_reply "Lo" "$@" && return
    case "$2" in
      .metadata.name*) echo "test-cluster" ;;
      *) echo "" ;;
    esac
  }
  export -f yq
  mkdir -p "${BATS_TEST_TMPDIR}/.kubeconfig"
  touch "${BATS_TEST_TMPDIR}/.kubeconfig/test-cluster.yaml"
  cat > "${BATS_TEST_TMPDIR}/.lok8s/drivers/lo/main" <<'SCRIPT'
driver::provision() { :; }
driver::export() { :; }
SCRIPT
  # The platform stayed unavailable: register_cluster returns 1.
  kubehz::register_cluster() { echo "register_next: $3"; return 1; }
  bootstrap::apply() { echo "bootstrap_applied: $1"; }
  export -f kubehz::register_cluster bootstrap::apply
  export LOK8S_KUBEHZ_ACCESS=registered

  source "${_PROJECT_ROOT}/.lok8s/libs/provision"
  run provision::dispatch "test.lok8s.dev" 1
  assert_failure
  assert_output --partial "register_next: lo provision --bootstrap --domain test.lok8s.dev"
  refute_output --partial "bootstrap_applied"
}

@test "provision::dispatch --bootstrap fails when the cluster is not provisioned" {
  yq() {
    _kind_read_reply "Lo" "$@" && return
    case "$2" in
      .metadata.name*) echo "test-cluster" ;;
      *) echo "" ;;
    esac
  }
  export -f yq

  cat > "${BATS_TEST_TMPDIR}/.lok8s/drivers/lo/main" <<'SCRIPT'
driver::provision() { echo "provision_called"; }
SCRIPT

  source "${_PROJECT_ROOT}/.lok8s/libs/provision"

  # No .kubeconfig/test-cluster.yaml → the guard fails before any provision
  run provision::dispatch "test.lok8s.dev" 1
  assert_failure
  assert_output --partial "existing cluster"
  [[ "${output}" != *"provision_called"* ]]
}

# --- provision::dispatch_destroy ---

@test "provision::dispatch_destroy calls driver::destroy" {
  yq() {
    _kind_read_reply "Lo" "$@" && return
    case "$2" in
      *) echo "" ;;
    esac
  }
  export -f yq

  cat > "${BATS_TEST_TMPDIR}/.lok8s/drivers/lo/main" <<'SCRIPT'
driver::destroy() {
  echo "destroy_called: $1 $2"
}
SCRIPT

  source "${_PROJECT_ROOT}/.lok8s/libs/provision"

  run provision::dispatch_destroy "test.lok8s.dev"
  assert_success
  assert_output --partial "destroy_called"
}

@test "provision::dispatch_destroy fails for deploy domains" {
  rm -f "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  cp "${FIXTURES_DIR}/deploy-domain.lok8s.yaml" \
    "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/deploy.lok8s.yaml"

  source "${_PROJECT_ROOT}/.lok8s/libs/provision"

  run provision::dispatch_destroy "test.lok8s.dev"
  assert_failure
  assert_output --partial "Cannot destroy a deployment domain"
}

# --- provision::dispatch_status ---

@test "provision::dispatch_status calls driver::status" {
  yq() {
    _kind_read_reply "Lo" "$@" && return
    case "$2" in
      *) echo "" ;;
    esac
  }
  export -f yq

  cat > "${BATS_TEST_TMPDIR}/.lok8s/drivers/lo/main" <<'SCRIPT'
driver::status() {
  echo "Running"
}
SCRIPT

  source "${_PROJECT_ROOT}/.lok8s/libs/provision"

  run provision::dispatch_status "test.lok8s.dev"
  assert_success
  assert_output "Running"
}

# --- ClusterRef chain resolution ---

@test "provision::dispatch_status follows clusterRef for deploy domains" {
  # Create deploy domain that references the cluster domain
  local deploy_dir="${BATS_TEST_TMPDIR}/clusters/staging.lok8s.dev"
  mkdir -p "${deploy_dir}"

  cp "${FIXTURES_DIR}/deploy-domain.lok8s.yaml" "${deploy_dir}/deploy.lok8s.yaml"

  yq() {
    _kind_read_reply "Lo" "$@" && return
    case "$1" in
      -r)
        case "$2" in
          '.spec.clusterRef.domain // ""') echo "test.lok8s.dev" ;;
          *) echo "" ;;
        esac
        ;;
      *) echo "" ;;
    esac
  }
  export -f yq

  cat > "${BATS_TEST_TMPDIR}/.lok8s/drivers/lo/main" <<'SCRIPT'
driver::status() {
  echo "Running"
}
SCRIPT

  source "${_PROJECT_ROOT}/.lok8s/libs/provision"

  # dispatch_status on the deploy domain should follow clusterRef to test.lok8s.dev
  run provision::dispatch_status "staging.lok8s.dev"
  assert_success
  assert_output "Running"
}

@test "provision::dispatch_status fails for deploy domain without clusterRef" {
  local deploy_dir="${BATS_TEST_TMPDIR}/clusters/orphan.lok8s.dev"
  mkdir -p "${deploy_dir}"

  cat > "${deploy_dir}/deploy.lok8s.yaml" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Deploy
metadata:
  name: orphan-apps
spec: {}
YAML

  yq() {
    case "$2" in
      '.spec.clusterRef.domain // ""') echo "" ;;
      *) echo "" ;;
    esac
  }
  export -f yq

  source "${_PROJECT_ROOT}/.lok8s/libs/provision"

  run provision::dispatch_status "orphan.lok8s.dev"
  assert_failure
  assert_output --partial "missing spec.clusterRef.domain"
}

@test "provision::resolve_spec prefers cluster.lok8s.yaml over deploy.lok8s.yaml" {
  # Create both spec files
  cp "${FIXTURES_DIR}/deploy-domain.lok8s.yaml" \
    "${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/deploy.lok8s.yaml"

  source "${_PROJECT_ROOT}/.lok8s/libs/provision"

  provision::resolve_spec "test.lok8s.dev"
  [ "${LOK8S_SPEC_KIND}" = "cluster" ]
  [[ "${LOK8S_SPEC_FILE}" == *"cluster.lok8s.yaml" ]]
}

@test "provision::dispatch invokes driver::post_provision when defined" {
  # driver::bootstrap was removed — bootstrap is now framework-level
  # (libs/bootstrap). The remaining optional hook is driver::post_provision.
  yq() {
    _kind_read_reply "Lo" "$@" && return
    case "$1" in
      -r)
        case "$2" in
          '.spec.gitops.provider // ""') echo "" ;;
          *) echo "" ;;
        esac
        ;;
      *) echo "" ;;
    esac
  }
  export -f yq

  cat > "${BATS_TEST_TMPDIR}/.lok8s/drivers/lo/main" <<'SCRIPT'
driver::provision() {
  echo "provisioned"
}
driver::post_provision() {
  echo "post_provisioned"
}
SCRIPT

  source "${_PROJECT_ROOT}/.lok8s/libs/provision"

  run provision::dispatch "test.lok8s.dev"
  assert_success
  assert_output --partial "post_provisioned"
}

@test "provision::dispatch triggers gitops bootstrap when configured" {
  local gitops_called=""

  yq() {
    _kind_read_reply "Lo" "$@" && return
    case "$1" in
      -r)
        case "$2" in
          '.spec.gitops.provider // ""') echo "flux" ;;
          *) echo "" ;;
        esac
        ;;
      *) echo "" ;;
    esac
  }
  export -f yq

  cat > "${BATS_TEST_TMPDIR}/.lok8s/drivers/lo/main" <<'SCRIPT'
driver::provision() {
  echo "provisioned"
}
SCRIPT

  source "${_PROJECT_ROOT}/.lok8s/libs/provision"

  gitops::bootstrap() { gitops_called="$1:$2"; }
  export -f gitops::bootstrap

  provision::dispatch "test.lok8s.dev"

  [ "${gitops_called}" = "test.lok8s.dev:flux" ]
}

# --- provision::resolve_clusterref ---

@test "provision::resolve_clusterref resolves valid clusterRef" {
  # Create a deploy domain referencing the cluster domain
  local deploy_dir="${BATS_TEST_TMPDIR}/clusters/staging.lok8s.dev"
  mkdir -p "${deploy_dir}"
  cp "${FIXTURES_DIR}/deploy-domain.lok8s.yaml" "${deploy_dir}/deploy.lok8s.yaml"

  yq() {
    case "$2" in
      '.spec.clusterRef.domain // ""') echo "test.lok8s.dev" ;;
      *) echo "" ;;
    esac
  }
  export -f yq

  source "${_PROJECT_ROOT}/.lok8s/libs/provision"

  run provision::resolve_clusterref "staging.lok8s.dev"
  assert_success
  assert_output "test.lok8s.dev"
}

@test "provision::resolve_clusterref fails for non-deploy domain" {
  source "${_PROJECT_ROOT}/.lok8s/libs/provision"

  # test.lok8s.dev has cluster.lok8s.yaml, not deploy.lok8s.yaml
  run provision::resolve_clusterref "test.lok8s.dev"
  assert_failure
  assert_output --partial "No deploy.lok8s.yaml"
}

@test "provision::resolve_clusterref fails for missing clusterRef" {
  local deploy_dir="${BATS_TEST_TMPDIR}/clusters/orphan.lok8s.dev"
  mkdir -p "${deploy_dir}"
  cat > "${deploy_dir}/deploy.lok8s.yaml" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Deploy
metadata:
  name: orphan
spec: {}
YAML

  yq() {
    case "$2" in
      '.spec.clusterRef.domain // ""') echo "" ;;
      *) echo "" ;;
    esac
  }
  export -f yq

  source "${_PROJECT_ROOT}/.lok8s/libs/provision"

  run provision::resolve_clusterref "orphan.lok8s.dev"
  assert_failure
  assert_output --partial "missing spec.clusterRef.domain"
}

@test "provision::resolve_clusterref fails when referenced domain missing" {
  local deploy_dir="${BATS_TEST_TMPDIR}/clusters/bad-ref.lok8s.dev"
  mkdir -p "${deploy_dir}"
  cat > "${deploy_dir}/deploy.lok8s.yaml" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Deploy
metadata:
  name: bad-ref
spec:
  clusterRef:
    domain: nonexistent.lok8s.dev
YAML

  yq() {
    case "$2" in
      '.spec.clusterRef.domain // ""') echo "nonexistent.lok8s.dev" ;;
      *) echo "" ;;
    esac
  }
  export -f yq

  source "${_PROJECT_ROOT}/.lok8s/libs/provision"

  run provision::resolve_clusterref "bad-ref.lok8s.dev"
  assert_failure
  assert_output --partial "clusterRef domain not found"
}

# --- _resolve_kubeconfig_for_domain ---

@test "_resolve_kubeconfig_for_domain falls back to <cluster metadata.name>.yaml" {
  # Regression (Fix B): a deploy domain resolves KUBECONFIG for its referenced
  # cluster. The canonical name is secret.<refDomain>.yaml, but a provisioned
  # cluster's kubeconfig is written as <metadata.name>.yaml (e.g. a domain
  # `example.com` provisions under metadata.name `my-cluster` -> my-cluster.yaml).
  # Without the fallback,
  # KUBECONFIG points at a non-existent secret.<refDomain>.yaml and deploy fails.
  local deploy_dir="${BATS_TEST_TMPDIR}/clusters/staging.lok8s.dev"
  mkdir -p "${deploy_dir}"
  cp "${FIXTURES_DIR}/deploy-domain.lok8s.yaml" "${deploy_dir}/deploy.lok8s.yaml"

  # Only the <metadata.name> kubeconfig exists; the canonical secret.<domain> does not.
  mkdir -p "${BATS_TEST_TMPDIR}/.kubeconfig"
  : > "${BATS_TEST_TMPDIR}/.kubeconfig/test-cluster.yaml"

  yq() {
    case "$2" in
      '.spec.clusterRef.domain // ""') echo "test.lok8s.dev" ;;
      '.metadata.name // ""') echo "test-cluster" ;;
      *) echo "" ;;
    esac
  }
  export -f yq

  source "${_PROJECT_ROOT}/.lok8s/libs/provision"

  domain="staging.lok8s.dev"
  cluster_override=""
  _resolve_kubeconfig_for_domain
  [ "${KUBECONFIG}" = "${BATS_TEST_TMPDIR}/.kubeconfig/test-cluster.yaml" ]
}

@test "_resolve_kubeconfig_for_domain prefers canonical secret.<domain>.yaml when present" {
  local deploy_dir="${BATS_TEST_TMPDIR}/clusters/staging.lok8s.dev"
  mkdir -p "${deploy_dir}"
  cp "${FIXTURES_DIR}/deploy-domain.lok8s.yaml" "${deploy_dir}/deploy.lok8s.yaml"

  # Both exist: the canonical secret.<domain> must win over the fallback.
  mkdir -p "${BATS_TEST_TMPDIR}/.kubeconfig"
  : > "${BATS_TEST_TMPDIR}/.kubeconfig/secret.test.lok8s.dev.yaml"
  : > "${BATS_TEST_TMPDIR}/.kubeconfig/test-cluster.yaml"

  yq() {
    case "$2" in
      '.spec.clusterRef.domain // ""') echo "test.lok8s.dev" ;;
      '.metadata.name // ""') echo "test-cluster" ;;
      *) echo "" ;;
    esac
  }
  export -f yq

  source "${_PROJECT_ROOT}/.lok8s/libs/provision"

  domain="staging.lok8s.dev"
  cluster_override=""
  _resolve_kubeconfig_for_domain
  [ "${KUBECONFIG}" = "${BATS_TEST_TMPDIR}/.kubeconfig/secret.test.lok8s.dev.yaml" ]
}

# --- provision::load_provider_creds ---

@test "provision::load_provider_creds returns 0 when robot creds absent (set -e regression)" {
  source "${_PROJECT_ROOT}/.lok8s/libs/provision"
  export PATH_CLUSTERS="${BATS_TEST_TMPDIR}/clusters"
  unset HCLOUD_TOKEN HROBOT_USER HROBOT_PASSWORD ROBOT_USER ROBOT_PASSWORD

  # Pre-fix, the trailing `[[ -n HROBOT_PASSWORD ]] && export` made the function
  # return 1 with no creds, aborting dispatch/recover under set -e.
  run provision::load_provider_creds "test.lok8s.dev"
  [ "$status" -eq 0 ]
}

@test "provision::load_provider_creds loads creds from the per-domain store" {
  source "${_PROJECT_ROOT}/.lok8s/libs/provision"
  export PATH_CLUSTERS="${BATS_TEST_TMPDIR}/clusters"
  local secd="${PATH_CLUSTERS}/test.lok8s.dev/secrets"
  mkdir -p "${secd}"
  printf 'tok-123' > "${secd}/Secret.hetzner.provisioning.HCLOUD_TOKEN"
  printf 'rob-usr' > "${secd}/Secret.hetzner.provisioning.HROBOT_USER"
  printf 'rob-pwd' > "${secd}/Secret.hetzner.provisioning.HROBOT_PASSWORD"
  unset HCLOUD_TOKEN HROBOT_USER HROBOT_PASSWORD ROBOT_USER ROBOT_PASSWORD

  provision::load_provider_creds "test.lok8s.dev"
  [ "${HCLOUD_TOKEN}" = "tok-123" ]
  [ "${ROBOT_USER}" = "rob-usr" ]
  [ "${HETZNER_ROBOT_USER}" = "rob-usr" ]
  [ "${ROBOT_PASSWORD}" = "rob-pwd" ]
  [ "${HETZNER_ROBOT_PASSWORD}" = "rob-pwd" ]
}

@test "provision::load_provider_creds does not clobber preset env" {
  source "${_PROJECT_ROOT}/.lok8s/libs/provision"
  export PATH_CLUSTERS="${BATS_TEST_TMPDIR}/clusters"
  local secd="${PATH_CLUSTERS}/test.lok8s.dev/secrets"
  mkdir -p "${secd}"
  printf 'store-token' > "${secd}/Secret.hetzner.provisioning.HCLOUD_TOKEN"
  export HCLOUD_TOKEN="env-token"
  unset HROBOT_USER HROBOT_PASSWORD ROBOT_USER ROBOT_PASSWORD

  provision::load_provider_creds "test.lok8s.dev"
  [ "${HCLOUD_TOKEN}" = "env-token" ]
}

# --- provision::read_kind: one YAML document ---
# A cluster spec file with more than one YAML document stops the dispatch
# before the driver is chosen (domain::spec_check): the Go readers decode the
# first document and the bash readers every document, so the file reads as two
# different specs. Go twin: TestReadKindRefusesASecondDocument.

@test "provision::read_kind refuses a spec file with a second document" {
  source "${_PROJECT_ROOT}/.lok8s/libs/provision"
  local spec="${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml" src want
  while IFS='|' read -r src want; do
    printf '%b' "${src}" > "${spec}"
    run provision::read_kind "${spec}"
    assert_failure
    assert_output "[error] ${spec} ${want}"
  done <<'CASES'
kind: Lo\nspec: {}\n---\n|holds more than one YAML document. Remove line 3 (a '---' line after the spec).
---\n---\nkind: Lo\n|holds an empty YAML document before the spec. Remove line 2 (a '---' line).
kind: Lo\n---\nkind: KubeOne\n|holds more than one YAML document. Remove lines 2 to 3 (the '---' at line 2 and everything after it).
CASES
}

@test "provision::read_kind reads one document, also after a ---" {
  source "${_PROJECT_ROOT}/.lok8s/libs/provision"
  local spec="${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml"
  printf -- '---\nkind: Lo\n' > "${spec}"
  run provision::read_kind "${spec}"
  assert_success
  assert_output "lo"
}

# A read of the kind that fails or ends early (domain::spec_driver rc 3) is
# its own error, not "no .kind": the spec has a kind that lo did not read.
# rc 3, so that lo down can give the right advice.
@test "provision::read_kind names a read of the kind that fails or ends early" {
  command -v yq &>/dev/null || skip "yq not available"
  source "${_PROJECT_ROOT}/.lok8s/libs/provision"
  local spec="${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml" mode want
  printf 'kind: Lo\n' > "${spec}"
  for mode in fail cut; do
    want=kind
    [[ "${mode}" != fail ]] || want="kind parse"
    _kind_read_stub "${mode}"
    run provision::read_kind "${spec}"
    unset -f yq
    [[ "${status}" == 3 ]] || { echo "${mode}: rc ${status}, want 3; output: ${output}"; return 1; }
    assert_output "[error] failed to read the kind of ${spec}"
    [[ "$(_kind_stub_calls)" == "${want}" ]] || { echo "${mode}: the stub answered '$(_kind_stub_calls)', want '${want}'"; return 1; }
  done
}

# --- the one-document rule, command by command ---
# provision, destroy and status resolve the spec with provision::resolve_spec,
# deploy and the build kubeconfig follow a clusterRef with
# provision::resolve_clusterref: each stops before the driver, with one
# [error] line that names the lines to remove. Go twins:
# TestDispatchRefusesASecondDocument, TestResolveClusterRefRefusesASecondDocument.

@test "provision::dispatch, dispatch_destroy and dispatch_status refuse a spec file with a second document" {
  local spec="${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml" call
  printf -- '---\n' >> "${spec}"
  cat > "${BATS_TEST_TMPDIR}/.lok8s/drivers/lo/main" <<'SCRIPT'
driver::provision() { echo "DRIVER"; }
driver::destroy() { echo "DRIVER"; }
driver::status() { echo "DRIVER"; }
driver::export() { echo "DRIVER"; }
SCRIPT
  source "${_PROJECT_ROOT}/.lok8s/libs/provision"
  for call in "provision::dispatch test.lok8s.dev" "provision::dispatch test.lok8s.dev 1" \
              "provision::dispatch_destroy test.lok8s.dev" "provision::dispatch_status test.lok8s.dev"; do
    # shellcheck disable=SC2086  # the function name and its arguments
    run ${call}
    assert_failure
    assert_output "[error] ${spec} holds more than one YAML document. Remove line 16 (a '---' line after the spec)."
  done
}

@test "provision::dispatch_status and resolve_clusterref refuse a deploy spec, or the cluster spec that it names, with a second document" {
  local deploy="${BATS_TEST_TMPDIR}/clusters/staging.lok8s.dev/deploy.lok8s.yaml"
  local cluster="${BATS_TEST_TMPDIR}/clusters/test.lok8s.dev/cluster.lok8s.yaml" broken want
  mkdir -p "${deploy%/*}"
  cat > "${BATS_TEST_TMPDIR}/.lok8s/drivers/lo/main" <<'SCRIPT'
driver::status() { echo "DRIVER"; }
SCRIPT
  source "${_PROJECT_ROOT}/.lok8s/libs/provision"
  for broken in "${deploy}" "${cluster}"; do
    cp "${FIXTURES_DIR}/deploy-domain.lok8s.yaml" "${deploy}"
    cp "${FIXTURES_DIR}/lo-cluster.lok8s.yaml" "${cluster}"
    printf -- '---\n' >> "${broken}"
    want="[error] ${broken} holds more than one YAML document. Remove line $(wc -l < "${broken}") (a '---' line after the spec)."
    run provision::dispatch_status staging.lok8s.dev
    assert_failure
    assert_output "${want}"
    run provision::resolve_clusterref staging.lok8s.dev
    assert_failure
    assert_output "${want}"
  done
}

# --- --bootstrap --dry-run: a read-only dispatch ---

@test "provision::dispatch --bootstrap --dry-run skips the gate and every writer" {
  yq() {
    _kind_read_reply "KubeOne" "$@" && return
    case "$2" in
      .metadata.name*) echo "test-cluster" ;;
      .spec.gitops.provider*) echo "flux" ;;
      *) echo "" ;;
    esac
  }
  export -f yq
  mkdir -p "${BATS_TEST_TMPDIR}/.kubeconfig" "${BATS_TEST_TMPDIR}/.lok8s/drivers/kubeone"
  touch "${BATS_TEST_TMPDIR}/.kubeconfig/test-cluster.yaml"
  cat > "${BATS_TEST_TMPDIR}/.lok8s/drivers/kubeone/main" <<'SCRIPT'
driver::provision() { echo "provision_called"; }
driver::export() { echo "export_called"; }
SCRIPT
  bootstrap::apply() { echo "bootstrap_applied: $1"; }
  inventory::publish() { echo "inventory_published"; }
  gitops::bootstrap() { echo "gitops_called"; }
  kubehz::register_cluster() { echo "registered"; }
  export -f bootstrap::apply inventory::publish gitops::bootstrap kubehz::register_cluster
  export LOK8S_KUBEHZ_ACCESS=registered

  source "${_PROJECT_ROOT}/.lok8s/libs/provision"
  # No terminal: the gate would refuse (rc 3) if it ran.
  provision::_interactive() { return 1; }

  local bootstrap_dry_run=1
  run provision::dispatch "test.lok8s.dev" 1
  assert_success
  assert_output --partial "export_called"
  assert_output --partial "bootstrap_applied: test.lok8s.dev"
  refute_output --partial "real infrastructure"
  refute_output --partial "provision_called"
  refute_output --partial "registered"
  refute_output --partial "inventory_published"
  refute_output --partial "gitops_called"

  # Without --bootstrap the mode is inert: the gate still refuses.
  run provision::dispatch "test.lok8s.dev" 0
  [ "${status}" -eq 3 ]
  assert_output --partial "refusing to reconcile"
}

@test "provision::dispatch propagates a dry run's exit code (2 = an entry failed)" {
  yq() {
    _kind_read_reply "Lo" "$@" && return
    case "$2" in
      .metadata.name*) echo "test-cluster" ;;
      *) echo "" ;;
    esac
  }
  export -f yq
  mkdir -p "${BATS_TEST_TMPDIR}/.kubeconfig"
  touch "${BATS_TEST_TMPDIR}/.kubeconfig/test-cluster.yaml"
  cat > "${BATS_TEST_TMPDIR}/.lok8s/drivers/lo/main" <<'SCRIPT'
driver::provision() { echo "provision_called"; }
SCRIPT
  bootstrap::apply() { return 2; }
  export -f bootstrap::apply
  source "${_PROJECT_ROOT}/.lok8s/libs/provision"
  local bootstrap_dry_run=1
  run provision::dispatch "test.lok8s.dev" 1
  [ "${status}" -eq 2 ]
}
