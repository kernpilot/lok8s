#!/usr/bin/env bats
# kubeone_provider_test.bats: the provider of a KubeOne spec. Only the
# manifest reads it: kubeone::generate_config reads it through
# provider::detect (the real one from utils/provider.sh here, not a stub)
# before the render, and a spec with no provider stops there.
# kubeone::extract_vars, and with it driver::export, does not read it, so a
# hosted spec with no provider section exports its variables.
# Go twin: GenerateConfig, ExtractVars and detectProvider
# (internal/driver/kubeone/config.go, vars.go).

setup() {
  load "../test_helper"
  setup_tmpdir

  export PATH_CLUSTERS="${BATS_TEST_TMPDIR}/clusters"
  export PATH_LOK8S="${_PROJECT_ROOT}/.lok8s"

  import() { :; }
  export -f import
  # verbose.sh (error/debug/warn) already loaded by test_helper.

  if ! command -v yq &>/dev/null; then skip "yq not available"; fi
}

teardown() {
  teardown_tmpdir
}

_load_kubeone_config() {
  # `import` is stubbed in setup, so source what the imports of config
  # would provide for extract_vars and generate_config: template
  # (template::envsubst), oidc (oidc::load_spec) and provider
  # (provider::detect).
  source "${_PROJECT_ROOT}/.lok8s/utils/template.sh"
  source "${_PROJECT_ROOT}/.lok8s/utils/oidc.sh"
  source "${_PROJECT_ROOT}/.lok8s/utils/provider.sh"
  source "${_PROJECT_ROOT}/.lok8s/drivers/kubeone/config"
}

# _kubeone_spec <provider name|none> [spec lines]: a minimal KubeOne spec,
# with spec.provider.name or with no provider at all, and then the spec
# lines (each with its indent and newline) at the end of spec.
_kubeone_spec() {
  local path="${BATS_TEST_TMPDIR}/kubeone-cluster.yaml"
  cat >"${path}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata:
  name: ko-test
spec:
  kubernetes:
    version: "v1.35.5"
YAML
  if [[ "${1}" != none ]]; then
    printf '  provider:\n    name: %s\n' "${1}" >>"${path}"
  fi
  printf '%s' "${2:-}" >>"${path}"
  echo "${path}"
}

@test "kubeone::extract_vars does not read the provider" {
  _load_kubeone_config
  unset CLOUD_PROVIDER ADDONS_PATH
  local spec; spec=$(_kubeone_spec hetzner)
  kubeone::extract_vars "${spec}"
  [ -z "${CLOUD_PROVIDER+set}" ]
  [ "${ADDONS_PATH}" = "./addons" ]
}

# The shape of tests/fixtures/kubehz-hosted.lok8s.yaml: kubehz runs the
# control plane, and the spec has no provider, hcloud or aws section.
@test "kubeone::extract_vars exports the variables of a hosted spec with no provider" {
  _load_kubeone_config
  unset CLOUD_PROVIDER CLUSTER_NAME LOK8S_SPEC_CLUSTER_DOMAIN ADDONS_PATH
  local spec="${BATS_TEST_TMPDIR}/hosted.yaml" rc=0
  cp "${_PROJECT_ROOT}/tests/fixtures/kubehz-hosted.lok8s.yaml" "${spec}"
  # Under `||`, as in the callers (driver::export under the `|| return 1` of
  # the dispatch).
  kubeone::extract_vars "${spec}" 2>"${BATS_TEST_TMPDIR}/err" || rc=$?
  [ "${rc}" -eq 0 ]
  [ ! -s "${BATS_TEST_TMPDIR}/err" ]
  [ -z "${CLOUD_PROVIDER+set}" ]
  [ "${CLUSTER_NAME}" = "hosted-test" ]
  [ "${LOK8S_SPEC_CLUSTER_DOMAIN}" = "hosted.kubehz.dev" ]
  [ "${ADDONS_PATH}" = "./addons" ]
}

@test "kubeone::generate_config puts spec.provider.name into the manifest" {
  _load_kubeone_config
  command -v jq &>/dev/null || skip "jq not available (template::envsubst native path)"
  unset CLOUD_PROVIDER
  local spec work="${BATS_TEST_TMPDIR}/work" rc=0
  spec=$(_kubeone_spec hetzner)
  kubeone::generate_config "${spec}" hetzner "${work}" || rc=$?
  [ "${rc}" -eq 0 ]
  [ "$(yq -r '.cloudProvider | has("hetzner")' "${work}/kubeone.yaml")" = "true" ]
}

@test "kubeone::generate_config: a spec with no provider returns 1 at the error line of provider::detect, before the render" {
  _load_kubeone_config
  unset CLOUD_PROVIDER
  local spec work="${BATS_TEST_TMPDIR}/work" rc=0
  spec=$(_kubeone_spec none)
  # Under `||`, as in the callers (driver::provision): errexit does not
  # stop the function, only its own check.
  kubeone::generate_config "${spec}" "" "${work}" 2>"${BATS_TEST_TMPDIR}/err" || rc=$?
  [ "${rc}" -eq 1 ]
  grep -qF "No provider found in cluster spec: ${spec}" "${BATS_TEST_TMPDIR}/err"
  [ -z "${CLOUD_PROVIDER:-}" ]
  [ ! -e "${work}/kubeone.yaml" ]
}

# The region of an AWS pool is `.spec.aws.region // "eu-central-1"`, read
# with --yaml-fix-merge-anchor-to-spec: a key of spec.aws wins over a merged
# key, and the first merged map wins. The pool reads of utils/spec.sh are
# stubbed here, and the region read is the real one. Go twin:
# TestAWSRegionReadsAsYq (internal/driver/kubeone/vars_test.go).
@test "kubeone::generate_config reads the AWS region through a merge key" {
  _load_kubeone_config
  command -v jq &>/dev/null || skip "jq not available (template::envsubst native path)"
  spec::pool_count() { echo 1; }
  spec::pool_names() { echo general; }
  spec::validate_pool_name() { return 0; }
  spec::pool_field() {
    case "${3}" in
      replicas) echo 1 ;;
      type) echo t3.large ;;
      *) echo "${4:-}" ;;
    esac
  }
  local rows=(
    "a merged region@@  r: &r {region: eu-north-1}\n  aws:\n    <<: *r\n@@eu-north-1"
    "a local region, then a merged region@@  r: &r {region: eu-north-1}\n  aws:\n    region: eu-west-1\n    <<: *r\n@@eu-west-1"
    "a merge list of two regions@@  a: &a {region: eu-north-1}\n  b: &b {region: eu-west-1}\n  aws:\n    <<: [*a, *b]\n@@eu-north-1"
  )
  local row name lines want spec work rc
  for row in "${rows[@]}"; do
    name="${row%%@@*}" row="${row#*@@}"
    lines="${row%%@@*}" want="${row#*@@}"
    spec=$(_kubeone_spec aws "$(printf '%b' "${lines}")
")
    work="${BATS_TEST_TMPDIR}/work-${want}"
    rc=0
    kubeone::generate_config "${spec}" aws "${work}" 2>"${BATS_TEST_TMPDIR}/err" || rc=$?
    [[ "${rc}" -eq 0 ]] || { echo "${name}: rc ${rc}: $(cat "${BATS_TEST_TMPDIR}/err")"; return 1; }
    grep -qx "      region: \"${want}\"" "${work}/kubeone.yaml" \
      || { echo "${name}: want region ${want}: $(grep 'region:' "${work}/kubeone.yaml")"; return 1; }
  done
}

# provider::detect reads spec.provider.name with `// ""`: name: false is no
# name. With no name, it reads spec.hcloud and spec.aws with `yq -e`: false
# and a null are no value, False and an alias are one. A merge key (<<) has
# the rule of --yaml-fix-merge-anchor-to-spec: a key of the map wins over a
# merged key, and the first merged map wins. lo provision loads the
# provider plugin from spec.provider.name, which wins here, so the
# inference from spec.hcloud and spec.aws runs only in this table. Go twin:
# TestDetectProviderReadsTheLegacyProviderAsYqDashE
# (internal/driver/kubeone/vars_test.go), with the same rows.
@test "kubeone::detect_provider reads spec.hcloud and spec.aws as yq -e does" {
  _load_kubeone_config
  local rows=(
    "hcloud false@@  hcloud: false\n@@"
    "hcloud null@@  hcloud: null\n@@"
    "hcloud False@@  hcloud: False\n@@hetzner"
    "hcloud an empty map@@  hcloud: {}\n@@hetzner"
    "hcloud an alias of false@@  extra: &f false\n  hcloud: *f\n@@hetzner"
    "hcloud false, aws a map@@  hcloud: false\n  aws: {region: x}\n@@aws"
    "aws false@@  aws: false\n@@"
    "aws FALSE@@  aws: FALSE\n@@aws"
    "name false@@  provider:\n    name: false\n@@"
    "name false, hcloud an empty map@@  provider:\n    name: false\n  hcloud: {}\n@@hetzner"
    "name a tagged no@@  provider:\n    name: !!bool no\n@@"
    "a merged name@@  p: &p {name: hetzner}\n  provider:\n    <<: *p\n@@hetzner"
    "a local name, then a merged name@@  p: &p {name: hetzner}\n  provider:\n    name: aws\n    <<: *p\n@@aws"
    "a local hcloud false, then a merged map@@  m: &m {hcloud: {}}\n  hcloud: false\n  <<: *m\n@@"
    "a merge list, the first map with hcloud false@@  a: &a {hcloud: false}\n  b: &b {hcloud: {}}\n  <<: [*a, *b]\n@@"
  )
  local row name lines want spec rc got
  for row in "${rows[@]}"; do
    name="${row%%@@*}" row="${row#*@@}"
    lines="${row%%@@*}" want="${row#*@@}"
    spec=$(_kubeone_spec none "$(printf '%b' "${lines}")
")
    rc=0
    got=$(kubeone::detect_provider "${spec}" 2>"${BATS_TEST_TMPDIR}/err") || rc=$?
    if [[ -z "${want}" ]]; then
      [[ "${rc}" -eq 1 ]] && grep -qF "No provider found in cluster spec: ${spec}" "${BATS_TEST_TMPDIR}/err" \
        || { echo "${name}: rc ${rc}, stderr: $(cat "${BATS_TEST_TMPDIR}/err")"; return 1; }
    else
      [[ "${rc}" -eq 0 && "${got}" == "${want}" ]] \
        || { echo "${name}: rc ${rc}, provider '${got}', want ${want}"; return 1; }
    fi
    # The reads take the merge key with the flag, so yq prints no warning
    # line about the merge order.
    if grep -q 'merge' "${BATS_TEST_TMPDIR}/err"; then
      echo "${name}: a yq merge line on stderr: $(cat "${BATS_TEST_TMPDIR}/err")"
      return 1
    fi
  done
}
