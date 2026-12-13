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

# _kubeone_spec <provider name|none>: a minimal KubeOne spec, with
# spec.provider.name or with no provider at all.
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
