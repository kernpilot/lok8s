#!/usr/bin/env bats
# kubeone_provider_test.bats: kubeone::extract_vars and the provider of the
# spec. extract_vars reads the provider through provider::detect (the real
# one from utils/provider.sh here, not a stub). A spec with no provider
# stops extract_vars at the error line of provider::detect, so
# driver::export fails and lo bootstrap and lo provision --bootstrap stop.
# Go twin: detectProvider and ExtractVars (internal/driver/kubeone/vars.go).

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
  # would provide for extract_vars: oidc (oidc::load_spec) and provider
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

@test "kubeone::extract_vars: spec.provider.name gives CLOUD_PROVIDER" {
  _load_kubeone_config
  unset CLOUD_PROVIDER ADDONS_PATH
  local spec; spec=$(_kubeone_spec hetzner)
  kubeone::extract_vars "${spec}"
  [ "${CLOUD_PROVIDER}" = "hetzner" ]
  [ "${ADDONS_PATH}" = "./addons" ]
}

@test "kubeone::extract_vars: a spec with no provider returns 1 at the error line of provider::detect, and reads nothing after it" {
  _load_kubeone_config
  unset CLOUD_PROVIDER SSH_USER SSH_PORT ADDONS_ENABLED ADDONS_PATH
  local spec rc=0
  spec=$(_kubeone_spec none)
  # Under `||`, as in the callers (driver::export under the `|| return 1` of
  # the dispatch): errexit does not stop the function, only its own check.
  kubeone::extract_vars "${spec}" 2>"${BATS_TEST_TMPDIR}/err" || rc=$?
  [ "${rc}" -eq 1 ]
  grep -qF "No provider found in cluster spec: ${spec}" "${BATS_TEST_TMPDIR}/err"
  [ -z "${CLOUD_PROVIDER:-}" ]
  [ -z "${SSH_USER:-}" ]
  [ -z "${SSH_PORT:-}" ]
  [ -z "${ADDONS_ENABLED:-}" ]
  [ -z "${ADDONS_PATH:-}" ]
}

# provider::detect reads spec.provider.name with `// ""`: name: false is no
# name. With no name, it reads spec.hcloud and spec.aws with `yq -e`: false
# and a null are no value, False and an alias are one. Go twin:
# TestExportReadsTheLegacyProviderAsYqDashE
# (internal/driver/kubeone/vars_test.go), with the same rows.
@test "kubeone::extract_vars reads spec.hcloud and spec.aws as yq -e does" {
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
  )
  local row name lines want spec rc
  for row in "${rows[@]}"; do
    name="${row%%@@*}" row="${row#*@@}"
    lines="${row%%@@*}" want="${row#*@@}"
    unset CLOUD_PROVIDER
    spec=$(_kubeone_spec none "$(printf '%b' "${lines}")
")
    rc=0
    kubeone::extract_vars "${spec}" 2>"${BATS_TEST_TMPDIR}/err" || rc=$?
    if [[ -z "${want}" ]]; then
      [[ "${rc}" -eq 1 ]] && grep -qF "No provider found in cluster spec: ${spec}" "${BATS_TEST_TMPDIR}/err" \
        || { echo "${name}: rc ${rc}, stderr: $(cat "${BATS_TEST_TMPDIR}/err")"; return 1; }
    else
      [[ "${rc}" -eq 0 && "${CLOUD_PROVIDER:-}" == "${want}" ]] \
        || { echo "${name}: rc ${rc}, CLOUD_PROVIDER '${CLOUD_PROVIDER:-}', want ${want}"; return 1; }
    fi
  done
}
