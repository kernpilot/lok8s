#!/usr/bin/env bats
# capi_test.bats — unit tests for .lok8s/drivers/capi/generate

setup() {
  load "../test_helper"
  setup_tmpdir

  export PATH_BASE="${BATS_TEST_TMPDIR}"

  import() { :; }
  export -f import

  source "${_PROJECT_ROOT}/.lok8s/utils/verbose.sh"
  source "${_PROJECT_ROOT}/.lok8s/utils/template.sh"
  source "${_PROJECT_ROOT}/.lok8s/utils/credentials.sh"
  source "${_PROJECT_ROOT}/.lok8s/utils/provider.sh"
  source "${_PROJECT_ROOT}/.lok8s/utils/kapply.sh"
  source "${_PROJECT_ROOT}/.lok8s/drivers/capi/generate"

  # Copy CAPI templates to tmpdir (needed by capi::generate)
  mkdir -p "${BATS_TEST_TMPDIR}/.lok8s/drivers/capi/cluster"
  cp -r "${_PROJECT_ROOT}/.lok8s/drivers/capi/cluster/"* \
    "${BATS_TEST_TMPDIR}/.lok8s/drivers/capi/cluster/"

  # Create Hetzner cluster spec fixture
  cp "${FIXTURES_DIR}/capi-cluster.lok8s.yaml" \
    "${BATS_TEST_TMPDIR}/hetzner-cluster.lok8s.yaml"

  # Create an AWS cluster spec fixture (inline)
  cat > "${BATS_TEST_TMPDIR}/aws-cluster.lok8s.yaml" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Capi
metadata:
  name: test-aws
spec:
  kubernetes:
    version: "v1.31.10"
  cluster:
    domain: aws.lok8s.dev
    namespace: default
  aws:
    region: eu-central-1
    sshKeyName: test-aws-key
  controlPlane:
    replicas: 1
    type: t3.large
  workers:
    general:
      replicas: 2
      type: t3.xlarge
YAML

  # Copy full AWS fixture too
  if [[ -f "${FIXTURES_DIR}/aws-cluster.lok8s.yaml" ]]; then
    cp "${FIXTURES_DIR}/aws-cluster.lok8s.yaml" \
      "${BATS_TEST_TMPDIR}/aws-cluster-full.lok8s.yaml"
  fi
}

teardown() {
  teardown_tmpdir
}

# --- capi::detect_provider ---

@test "capi::detect_provider returns hetzner for hcloud spec" {
  if ! command -v yq &>/dev/null; then
    yq() {
      if [[ "$1" == "-e" && "$2" == ".spec.hcloud" ]]; then
        return 0
      fi
      return 1
    }
    export -f yq
  fi

  run capi::detect_provider "${BATS_TEST_TMPDIR}/hetzner-cluster.lok8s.yaml"
  assert_success
  assert_output "hetzner"
}

@test "capi::detect_provider returns aws for aws spec" {
  if ! command -v yq &>/dev/null; then
    yq() {
      if [[ "$1" == "-e" && "$2" == ".spec.hcloud" ]]; then
        return 1
      fi
      if [[ "$1" == "-e" && "$2" == ".spec.aws" ]]; then
        return 0
      fi
      return 1
    }
    export -f yq
  fi

  run capi::detect_provider "${BATS_TEST_TMPDIR}/aws-cluster.lok8s.yaml"
  assert_success
  assert_output "aws"
}

@test "capi::detect_provider fails for unknown provider" {
  cat > "${BATS_TEST_TMPDIR}/unknown-cluster.yaml" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Capi
metadata:
  name: test-unknown
spec:
  kubernetes:
    version: "v1.31.10"
  cluster:
    domain: unknown.lok8s.dev
YAML

  if ! command -v yq &>/dev/null; then
    yq() { return 1; }
    export -f yq
  fi

  run capi::detect_provider "${BATS_TEST_TMPDIR}/unknown-cluster.yaml"
  assert_failure
  assert_output --partial "No provider found in cluster spec"
}

# --- capi::generate ---

@test "capi::generate produces CAPI Cluster resource for hetzner" {
  if ! command -v yq &>/dev/null; then
    skip "yq required for capi::generate test"
  fi
  command -v envsubst || skip "envsubst not available"

  run capi::generate "${BATS_TEST_TMPDIR}/hetzner-cluster.lok8s.yaml" "hetzner"
  assert_success
  assert_output --partial "kind: Cluster"
  assert_output --partial "kind: KubeadmControlPlane"
  assert_output --partial "kind: HetznerCluster"
}

@test "capi::generate includes worker machine deployments" {
  if ! command -v yq &>/dev/null; then
    skip "yq required"
  fi
  command -v envsubst || skip "envsubst not available"

  run capi::generate "${BATS_TEST_TMPDIR}/hetzner-cluster.lok8s.yaml" "hetzner"
  assert_success
  assert_output --partial "kind: MachineDeployment"
}

@test "capi::generate fails for missing template directory" {
  rm -rf "${BATS_TEST_TMPDIR}/.lok8s/drivers/capi/cluster"

  if ! command -v yq &>/dev/null; then
    yq() {
      case "$2" in
        '.metadata.name') echo "test-production" ;;
        '.spec.cluster.namespace // "default"') echo "default" ;;
        '.spec.cluster.domain') echo "prod.lok8s.dev" ;;
        '.spec.kubernetes.version') echo "v1.31.10" ;;
        '.spec.controlPlane.replicas // 1') echo "3" ;;
        '.spec.credentials.secretName // (.metadata.name + "-credentials")') echo "test-creds" ;;
        '.spec.hcloud.region') echo "fsn1" ;;
        '.spec.hcloud.sshKeyName') echo "test-key" ;;
        *) echo "" ;;
      esac
    }
    export -f yq
  fi

  run capi::generate "${BATS_TEST_TMPDIR}/hetzner-cluster.lok8s.yaml" "hetzner"
  assert_failure
  assert_output --partial "CAPI template directory not found"
}

@test "capi::generate fails for unsupported provider" {
  if ! command -v yq &>/dev/null; then
    yq() {
      case "$2" in
        '.metadata.name') echo "test" ;;
        *) echo "" ;;
      esac
    }
    export -f yq
  fi

  run capi::generate "${BATS_TEST_TMPDIR}/hetzner-cluster.lok8s.yaml" "gcp"
  assert_failure
  assert_output --partial "not supported yet"
}

# --- capi::ensure_credentials ---

@test "capi::ensure_credentials creates hetzner secret" {
  kubectl() { echo "kubectl $*"; }
  export -f kubectl

  if ! command -v yq &>/dev/null; then
    yq() {
      case "$2" in
        '.spec.credentials.secretName // (.metadata.name + "-credentials")') echo "test-creds" ;;
        '.spec.cluster.namespace // "default"') echo "default" ;;
        *) echo "" ;;
      esac
    }
    export -f yq
  fi

  export HCLOUD_TOKEN="test-token"

  run capi::ensure_credentials \
    "${BATS_TEST_TMPDIR}/hetzner-cluster.lok8s.yaml" \
    "hetzner" \
    "/tmp/kubeconfig.yaml"
  assert_success
}

@test "capi::ensure_credentials fails for unsupported provider" {
  if ! command -v yq &>/dev/null; then
    yq() {
      case "$2" in
        '.spec.credentials.secretName // (.metadata.name + "-credentials")') echo "test-creds" ;;
        '.spec.cluster.namespace // "default"') echo "default" ;;
        *) echo "" ;;
      esac
    }
    export -f yq
  fi

  run capi::ensure_credentials \
    "${BATS_TEST_TMPDIR}/hetzner-cluster.lok8s.yaml" \
    "gcp" \
    "/tmp/kubeconfig.yaml"
  assert_failure
  assert_output --partial "unknown provider"
}

# --- capi::wait_ready ---

@test "capi::wait_ready returns when cluster is Provisioned" {
  kubectl() {
    echo "Provisioned"
  }
  export -f kubectl

  run capi::wait_ready "/tmp/kubeconfig.yaml" "test-cluster" 5
  assert_success
}

@test "capi::wait_ready fails on timeout" {
  kubectl() { echo "Pending"; }
  export -f kubectl

  # Use very short timeout (1 second) with a sleep override
  sleep() { :; }
  export -f sleep

  run capi::wait_ready "/tmp/kubeconfig.yaml" "test-cluster" 1
  assert_failure
  assert_output --partial "Timed out"
}

# --- AWS provider ---
# capi::generate is scoped to hetzner-hcloud (the shared control-plane/worker
# templates install the kubeadm stack via Hetzner-flavored cloud-init, so they
# are not reusable for AWS). Generation cleanly errors for non-hetzner providers;
# credential handling (capi::ensure_credentials) still supports AWS.

@test "capi::generate fails for aws (only hetzner generation is supported)" {
  if ! command -v yq &>/dev/null; then
    skip "yq required"
  fi

  run capi::generate "${BATS_TEST_TMPDIR}/aws-cluster.lok8s.yaml" "aws"
  assert_failure
  assert_output --partial "not supported yet"
}

@test "capi::ensure_credentials creates aws secret" {
  kubectl() { echo "kubectl $*"; }
  export -f kubectl

  if ! command -v yq &>/dev/null; then
    yq() {
      case "$2" in
        '.spec.credentials.secretName // (.metadata.name + "-credentials")') echo "test-aws-creds" ;;
        '.spec.cluster.namespace // "default"') echo "default" ;;
        *) echo "" ;;
      esac
    }
    export -f yq
  fi

  export AWS_ACCESS_KEY_ID="AKIAIOSFODNN7EXAMPLE"
  export AWS_SECRET_ACCESS_KEY="wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"
  export AWS_REGION="eu-central-1"

  run capi::ensure_credentials \
    "${BATS_TEST_TMPDIR}/aws-cluster.lok8s.yaml" \
    "aws" \
    "/tmp/kubeconfig.yaml"
  assert_success
}

@test "capi::ensure_credentials fails without AWS_ACCESS_KEY_ID" {
  if ! command -v yq &>/dev/null; then
    yq() {
      case "$2" in
        '.spec.credentials.secretName // (.metadata.name + "-credentials")') echo "test-creds" ;;
        '.spec.cluster.namespace // "default"') echo "default" ;;
        *) echo "" ;;
      esac
    }
    export -f yq
  fi

  unset AWS_ACCESS_KEY_ID 2>/dev/null || true
  unset AWS_SECRET_ACCESS_KEY 2>/dev/null || true
  unset AWS_REGION 2>/dev/null || true

  run capi::ensure_credentials \
    "${BATS_TEST_TMPDIR}/aws-cluster.lok8s.yaml" \
    "aws" \
    "/tmp/kubeconfig.yaml"
  assert_failure
  assert_output --partial "AWS_ACCESS_KEY_ID"
}

# --- Conditional hrobot rendering ---
# The rewritten generator targets hcloud only; bare-metal (hrobot) rendering was
# dropped, so the hcloud output must never contain a bare-metal template.

@test "capi::generate does not render hrobot template (hcloud only)" {
  if ! command -v yq &>/dev/null; then
    skip "yq required"
  fi
  command -v envsubst || skip "envsubst not available"

  run capi::generate "${BATS_TEST_TMPDIR}/hetzner-cluster.lok8s.yaml" "hetzner"
  assert_success
  refute_output --partial "HetznerBareMetalMachineTemplate"
}

# --- template-variable containment ---

@test "capi::generate leaves no template variable in the caller's environment" {
  command -v yq &>/dev/null || skip "yq required"
  command -v envsubst >/dev/null || skip "envsubst not available"

  # The variables have to be EXPORTED for envsubst's child process, but they
  # must not outlive the call: CLUSTER_NAME and K8S_VERSION are also read by
  # the kubeone driver, and a leaked value renders the wrong cluster on the
  # next call in the same `lo` process.
  local v
  for v in "${CAPI_TEMPLATE_VARS[@]}"; do unset "${v}"; done

  # Called DIRECTLY with a FILE redirect. Neither `run` nor `$( … )` works here:
  # both put the call in a subshell, so an environment leak is discarded before
  # the assertions can see it. Two drafts of this test passed against a
  # deliberately leaking mutant for exactly that reason.
  local out_file="${BATS_TEST_TMPDIR}/generated.yaml"
  capi::generate "${BATS_TEST_TMPDIR}/hetzner-cluster.lok8s.yaml" "hetzner" > "${out_file}"
  local out; out="$(cat "${out_file}")"
  # Positive control: the render really did use them, so an "all unset" result
  # below cannot mean "nothing happened".
  [[ "${out}" == *"name: test-production"* ]] || {
    echo "the render produced nothing recognisable:" >&2
    echo "${out}" >&2
    return 1
  }

  local -a leaked=()
  for v in "${CAPI_TEMPLATE_VARS[@]}"; do
    [[ -z "${!v+set}" ]] || leaked+=("${v}=${!v}")
  done
  [ "${#leaked[@]}" -eq 0 ] || {
    echo "capi::generate exported these into the caller:" >&2
    printf '  %s\n' "${leaked[@]}" >&2
    return 1
  }
}

@test "the envsubst whitelist is DERIVED from the variable list" {
  # The drift gate. The whitelist and the export set were two hand-kept copies;
  # a variable in one and not the other ships its ${PLACEHOLDER} verbatim into
  # an applied manifest.
  local want=""
  local v
  for v in "${CAPI_TEMPLATE_VARS[@]}"; do want+="\${${v}} "; done
  want="${want% }"
  [ "$(capi::_allowed_vars)" = "${want}" ]

  # And no hardcoded list survives in the source.
  local hits
  hits=$(grep -n 'allowed_vars=.\${CLUSTER_NAME}' \
    "${_PROJECT_ROOT}/.lok8s/drivers/capi/generate" || true)
  [ -z "${hits}" ] || {
    echo "a literal envsubst whitelist is back:" >&2
    echo "${hits}" >&2
    echo "Build it from CAPI_TEMPLATE_VARS instead." >&2
    return 1
  }
}

# _capi_rendered_templates — the template files capi::generate actually feeds to
# envsubst, read out of the driver source rather than restated here (restating
# them would be a third copy of the same fact). capi::generate names each one as
# "${core}/x.yaml" or "${prov}/y.yaml"; `prov` is the provider subdirectory it
# picks, and it supports exactly one provider.
_capi_rendered_templates() {
  local src="${_PROJECT_ROOT}/.lok8s/drivers/capi/generate"
  local root="${_PROJECT_ROOT}/.lok8s/drivers/capi/cluster"
  local provider
  provider=$(grep -oE 'prov="\$\{tmpl_dir\}/providers/[a-z0-9]+"' "${src}" \
    | head -1 | sed -E 's|.*/providers/([a-z0-9]+)"$|\1|')
  [[ -n "${provider}" ]] || return 1
  grep -oE '\$\{(core|prov)\}/[A-Za-z0-9._-]+\.yaml' "${src}" \
    | sed -e "s|\${core}|${root}/core|" \
          -e "s|\${prov}|${root}/providers/${provider}|" \
    | LC_ALL=C sort -u
}

# Every ${VAR} placeholder in those templates. The cloud-init's own variables
# are written UNBRACED ($ARCH, $RUNC, $CONTAINERD, $KUBERNETES_VERSION) exactly
# so envsubst's whitelist can pass them through, which is what makes the braced
# form a reliable marker for "a lok8s template variable".
_capi_template_placeholders() {
  local -a tpls=()
  mapfile -t tpls < <(_capi_rendered_templates)
  [[ ${#tpls[@]} -gt 0 ]] || return 1
  grep -hoE '\$\{[A-Z_][A-Z0-9_]*\}' "${tpls[@]}" \
    | tr -d '${}' | LC_ALL=C sort -u
}

@test "the rendered CAPI templates are discoverable from the driver source" {
  # ANTI-VACUITY for the two gates below: both compare a list against a set
  # derived from these files, and both pass trivially if the set is empty.
  local -a tpls=()
  mapfile -t tpls < <(_capi_rendered_templates)
  [ "${#tpls[@]}" -ge 7 ] || {
    echo "found only ${#tpls[@]} rendered template(s) in the driver source —" >&2
    echo "the extraction in _capi_rendered_templates is stale." >&2
    printf '  %s\n' "${tpls[@]+"${tpls[@]}"}" >&2
    return 1
  }
  local t
  for t in "${tpls[@]}"; do
    [ -f "${t}" ] || { echo "extracted a path that is not a template: ${t}" >&2; return 1; }
  done

  local -a phs=()
  mapfile -t phs < <(_capi_template_placeholders)
  [ "${#phs[@]}" -ge 10 ] || {
    echo "only ${#phs[@]} placeholder(s) across ${#tpls[@]} templates — the" >&2
    echo "placeholder sweep is broken." >&2
    return 1
  }
}

@test "every placeholder in a rendered CAPI template is in CAPI_TEMPLATE_VARS" {
  # THE gate the list's own comment promised and never had. A placeholder that
  # is not on the whitelist is not substituted, so its literal ${NAME} is
  # applied to the management cluster — which is the exact failure the list
  # exists to prevent, and nothing compared the two.
  local -a untracked=()
  local ph v found
  while IFS= read -r ph; do
    [[ -n "${ph}" ]] || continue
    found=0
    for v in "${CAPI_TEMPLATE_VARS[@]}"; do
      [[ "${v}" == "${ph}" ]] && { found=1; break; }
    done
    (( found )) || untracked+=("${ph}")
  done < <(_capi_template_placeholders)

  [ "${#untracked[@]}" -eq 0 ] || {
    echo "these placeholders are rendered but not in CAPI_TEMPLATE_VARS:" >&2
    printf '  ${%s}\n' "${untracked[@]}" >&2
    echo "envsubst will not substitute them — the literal text is applied." >&2
    return 1
  }
}

@test "every CAPI_TEMPLATE_VARS entry is used by a rendered template" {
  # The other direction. A name left behind after a template drops it is
  # exported for nothing and reads as a live contract to the next author.
  local placeholders; placeholders="$(_capi_template_placeholders)"
  local -a dead=()
  local v
  for v in "${CAPI_TEMPLATE_VARS[@]}"; do
    grep -qxF -- "${v}" <<< "${placeholders}" || dead+=("${v}")
  done

  [ "${#dead[@]}" -eq 0 ] || {
    echo "these CAPI_TEMPLATE_VARS entries appear in no rendered template:" >&2
    printf '  %s\n' "${dead[@]}" >&2
    return 1
  }
}

@test "capi::generate FAILS on a bad pool name instead of emitting a partial stream" {
  # libs/provision calls the driver as `driver::provision || rc=$?`, which
  # disables errexit below it, so the unguarded `rendered=$(…)` let a failed
  # render flow on as a control plane with no workers.
  command -v yq &>/dev/null || skip "yq required"
  command -v envsubst >/dev/null || skip "envsubst not available"

  local spec="${BATS_TEST_TMPDIR}/bad-pool.lok8s.yaml"
  cp "${BATS_TEST_TMPDIR}/hetzner-cluster.lok8s.yaml" "${spec}"
  yq -i '.spec.workers = {"-nope": {"replicas": 1, "type": "cax11"}}' "${spec}"

  run capi::generate "${spec}" "hetzner"
  assert_failure
  refute_output --partial "kind: Cluster"
}

# _capi_pools <yq expression>: a copy of the hetzner spec with its
# spec.workers set by the expression. Prints the path.
_capi_pools() {
  local spec="${BATS_TEST_TMPDIR}/pools.lok8s.yaml"
  cp "${BATS_TEST_TMPDIR}/hetzner-cluster.lok8s.yaml" "${spec}"
  yq -i "${1}" "${spec}"
  printf '%s' "${spec}"
}

@test "capi::generate stops when a read of the worker pools fails, ends early or repeats a name: no stream without its workers" {
  command -v yq &>/dev/null || skip "yq required"
  command -v envsubst >/dev/null || skip "envsubst not available"
  local spec case dir="${BATS_TEST_TMPDIR}/stubyq" saved_path="${PATH}"
  # general and general-b: a list cut after its first name, or that gives it
  # twice, still names a pool of the spec each time.
  spec="$(_capi_pools '.spec.workers = {"general": {"replicas": 1, "type": "cax11"}, "general-b": {"replicas": 1, "type": "cax11"}}')"
  for case in 'kind:fail' 'kind:empty' 'kind:word' 'kind:okfail' 'keys | length:fail' 'keys | length:empty' \
    'keys | length:word' 'keys | length:octal' 'keys | length:okfail' 'keys | length:byte' 'keys | .[]:fail' \
    'keys | .[]:empty' 'keys | .[]:first' 'keys | .[]:twice' 'keys | .[]:cut' 'keys | .[]:okfail'; do
    yq_stub "${dir}" ".spec.workers // {} | ${case%:*}" "${case##*:}"
    PATH="${dir}:${saved_path}"
    run capi::generate "${spec}" "hetzner"
    PATH="${saved_path}"
    assert_failure
    assert_output --partial "[error] cannot read the worker pools (spec.workers) of ${spec}"
    refute_output --partial "kind:"
  done
}

@test "capi::generate skips an empty pool name, also as the last pool, as the Go driver does" {
  command -v yq &>/dev/null || skip "yq required"
  command -v envsubst >/dev/null || skip "envsubst not available"
  local spec
  spec="$(_capi_pools '.spec.workers = {"general": {"replicas": 1, "type": "cax11"}, "": {"replicas": 1, "type": "cax11"}}')"
  run capi::generate "${spec}" "hetzner"
  assert_success
  [ "$(grep -c '^kind: MachineDeployment' <<<"${output}")" = 1 ]
}

@test "capi::generate stops on a spec.workers it cannot read whole: a line end, a NUL, one name text twice, a list, a text, an alias" {
  command -v yq &>/dev/null || skip "yq required"
  command -v envsubst >/dev/null || skip "envsubst not available"
  local spec="${BATS_TEST_TMPDIR}/pools.lok8s.yaml" case
  for case in 'add:    "general\\npool-b": {type: cax11}\n    pool-b: {type: cax11}' 'add:    "pool-b\\0": {type: cax11}' \
    'add:    1: {type: cax11}\n    "1": {type: cax11}' 'set:[general]' 'set:general' 'alias:'; do
    _workers_case "${BATS_TEST_TMPDIR}/hetzner-cluster.lok8s.yaml" "${spec}" "${case}"
    run capi::generate "${spec}" "hetzner"
    assert_failure
    assert_output --partial "[error] cannot read the worker pools (spec.workers) of ${spec}"
    refute_output --partial "kind:"
  done
}

# MGMT_CANARY stands for a value of the manifest that kubectl quotes on its
# stdout, MGMT_ERR_CANARY for one on its stderr. Both are made up.
MGMT_CANARY=zq7MgmtCanary6pLn
MGMT_ERR_CANARY=zq7MgmtStderrCanary1cVy

# _leaking_kubectl: a kubectl stub. Each apply reads its manifest from stdin
# when it applies "-f -", and prints one object line and the canaries on its
# stdout and stderr. A dry-run create prints a Secret. Every other call
# succeeds.
_leaking_kubectl() {
  kubectl() {
    case " $* " in
      *" create "*)
        [[ " $* " != *" --from-env-file=/dev/stdin "* ]] || cat > /dev/null
        echo "kind: Secret" ;;
      *" apply "*)
        [[ " $* " != *" -f - "* ]] || cat > /dev/null
        printf 'secret/x configured\nInvalid value: "%s"\n' "${MGMT_CANARY}"
        printf 'Warning: the value "%s" is deprecated\n' "${MGMT_ERR_CANARY}" >&2 ;;
    esac
    return 0
  }
  export -f kubectl
  export MGMT_CANARY MGMT_ERR_CANARY
}

@test "private: capi::ensure_credentials keeps the kubectl output of the Secret apply private" {
  # The Go twin: TestKubectlApplyOutputStaysPrivate/credentials.
  command -v yq &>/dev/null || skip "yq required"
  _leaking_kubectl
  export HCLOUD_TOKEN="test-token"
  run capi::ensure_credentials "${BATS_TEST_TMPDIR}/hetzner-cluster.lok8s.yaml" hetzner /tmp/kubeconfig.yaml
  assert_success
  refute_output --partial "${MGMT_CANARY}"
  refute_output --partial "${MGMT_ERR_CANARY}"
  assert_line '✓ the credentials Secret · 1 resource'
  LO_SHOW_SENSITIVE_OUTPUT=1 run capi::ensure_credentials "${BATS_TEST_TMPDIR}/hetzner-cluster.lok8s.yaml" hetzner /tmp/kubeconfig.yaml
  assert_success
  assert_output --partial "${MGMT_CANARY}"
  assert_output --partial "${MGMT_ERR_CANARY}"
}
