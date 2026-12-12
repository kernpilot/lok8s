#!/usr/bin/env bats
# lint_test.bats — unit tests for libs/lint

setup() {
  load "../test_helper"
  setup_tmpdir
  # The secrets library is sourced below: HOME under the temp dir, and no
  # LOK8S_* or sops identity variable.
  isolate_secrets_home

  export PATH_BASE="${BATS_TEST_TMPDIR}"
  # PIN the flat store rather than letting it default to ${PATH_BASE}/.secrets.
  # secrets::check_flat_shadows resolves `PATH_SECRETS:-${PATH_BASE}/.secrets`,
  # so an AMBIENT PATH_SECRETS — which every shell in the kubehz sandbox exports,
  # pointing at the real repo — silently redirected the check away from this
  # test's fixture and the flat-store-shadow test failed for reasons that had
  # nothing to do with the code. A test that depends on a
  # variable being absent passes or fails according to who runs it.
  export PATH_SECRETS="${BATS_TEST_TMPDIR}/.secrets"

  import() { :; }
  export -f import
  :usage() { :; };  export -f :usage
  :args()  { shift; }; export -f :args

  source "${_PROJECT_ROOT}/.lok8s/utils/verbose.sh"
  source "${_PROJECT_ROOT}/.lok8s/libs/lint"
  # lint::bootstrap delegates entry resolution/parsing to bootstrap::_resolve_entries
  # + bootstrap::_parse_entry (the same functions `lo bootstrap` uses), which the
  # `lo` entrypoint loads before lint: source them here too. libs/bootstrap
  # imports ^libs/addons, whose form and read checks its reads need.
  source "${_PROJECT_ROOT}/.lok8s/libs/addons"
  source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap"
  # lint::secrets calls secrets::* helpers (check_unencrypted / check_flat_shadows),
  # which the `lo` entrypoint loads in production — source them here too.
  source "${_PROJECT_ROOT}/.lok8s/libs/secrets"
  # lint::dns_search calls dnssearch::check (and it yqbound::run), which lint
  # imports (a no-op under the stubbed import above) — source them here too.
  source "${_PROJECT_ROOT}/.lok8s/utils/yqbound.sh"
  source "${_PROJECT_ROOT}/.lok8s/utils/dnssearch.sh"

  # Create a minimal domain structure
  local domain_dir="${BATS_TEST_TMPDIR}/clusters/test-domain"
  mkdir -p "${domain_dir}/targets/crds"
  mkdir -p "${domain_dir}/targets/networking"
  mkdir -p "${domain_dir}/targets/platform"

  cat > "${domain_dir}/cluster.lok8s.yaml" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: test
spec:
  bootstrap: []
YAML

  # Add kustomization.yaml + resource files to each target
  cat > "${domain_dir}/targets/crds/kustomization.yaml" <<'YAML'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - test-crd.yaml
YAML
  cat > "${domain_dir}/targets/crds/test-crd.yaml" <<'YAML'
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: widgets.test.lok8s.dev
  labels:
    lok8s.dev/type: system
spec:
  group: test.lok8s.dev
  names:
    kind: Widget
    plural: widgets
  scope: Namespaced
  versions:
    - name: v1
      served: true
      storage: true
YAML

  cat > "${domain_dir}/targets/networking/kustomization.yaml" <<'YAML'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - namespace.yaml
YAML
  cat > "${domain_dir}/targets/networking/namespace.yaml" <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: networking
  labels:
    lok8s.dev/type: system
YAML

  cat > "${domain_dir}/targets/platform/kustomization.yaml" <<'YAML'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - deployment.yaml
YAML
  cat > "${domain_dir}/targets/platform/deployment.yaml" <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: test-app
  namespace: default
  labels:
    lok8s.dev/type: platform
spec:
  replicas: 1
  selector:
    matchLabels:
      app: test-app
  template:
    metadata:
      labels:
        app: test-app
    spec:
      containers:
        - name: app
          image: nginx:latest
YAML
}

teardown() {
  teardown_secrets_home
}

# The read of the bootstrap entries (bootstrap::_resolve_entries) puts three
# flags before the query: yq --yaml-fix-merge-anchor-to-spec -o=json -I=0
# '<query>' <file>. Each yq mock below
# answers it with this helper first: the number of the entries, 0 (the
# fixtures have no entry), and no entry line. lint counts a failed read of the
# entries as an error, so a mock that gives this read an empty answer fails
# the lint run. The helper returns 1 for any other call.
_mock_yq_entries_read() {
  [[ "${1-}" == "--yaml-fix-merge-anchor-to-spec" && "${2-}" == "-o=json" && "${3-}" == "-I=0" \
     && "${4-}" == '([.spec.bootstrap[]?] | length), .spec.bootstrap[]?' ]] || return 1
  echo "0"
}
export -f _mock_yq_entries_read

# Each yq mock below also answers the read of the kind of
# domain::spec_driver first, with _kind_read_reply (tests/test_helper.bash).
# Its arm '.kind // ""' stays: lint::schema in libs/lint reads the kind
# itself with that program (yq --yaml-fix-merge-anchor-to-spec -r
# '.kind // ""'), to report a missing kind.

# Helper: create a yq mock that dispatches on the query argument.
# yq is called as: yq -r '<query>' <file>
# So $1=-r, $2=<query>, $3=<file>. The field reads of lint::schema put the
# merge flag first (yq --yaml-fix-merge-anchor-to-spec -r ...): each mock
# drops it before it reads the query.
_mock_yq_valid() {
  yq() {
    _kind_read_reply "Lo" "$@" && return
    _mock_yq_entries_read "$@" && return 0
    [[ "${1-}" != --yaml-fix-merge-anchor-to-spec ]] || shift
    local query="$2"
    local file="$3"
    case "${query}" in
      '.kind // ""') echo "Lo" ;;
      '.apiVersion // ""') echo "cluster.lok8s.dev/v1beta1" ;;
      '.metadata.name // ""') echo "test" ;;
      '.spec.kind // .kind // ""') echo "Lo" ;;
      '.spec.bootstrap[]?') ;;
      '.spec | has("bootstrap")') echo "true" ;;
      '.resources[]?')
        case "${file}" in
          *crds*) echo "test-crd.yaml" ;;
          *networking*) echo "namespace.yaml" ;;
          *platform*) echo "deployment.yaml" ;;
        esac
        ;;
      '.metadata.labels | keys | map(select(test("^lok8s\\.dev/"))) | length')
        echo "1"
        ;;
      *) echo "" ;;
    esac
  }
  export -f yq
  # The version reader sends its own yq queries (explode, kind, tag), which
  # this mock does not answer. Its own tests cover it
  # (lo_node_version_test.bats). Here the spec has no version.
  spec::kind_node_version() { :; }
  # So does the form check of the entries (addons::_form_problem). The
  # lint::bootstrap tests below run it with real yq, and
  # bootstrap_test.bats covers it.
  bootstrap::_spec_form_error() { :; }
}

# --- lint tests: spec existence ---

@test "lint catches missing cluster spec" {
  mkdir -p "${BATS_TEST_TMPDIR}/clusters/bad-domain"

  run lint::all "bad-domain"
  assert_failure
  assert_output --partial "Missing cluster.lok8s.yaml or deploy.lok8s.yaml"
}

# Note: syncWave-validation tests were removed post-refactor. The mocked
# schema/kustomization tests below return "true" for the `.spec | has("bootstrap")`
# probe, so bootstrap::_resolve_entries honors the fixture's explicit
# `bootstrap: []` (opt-out) and lint::bootstrap resolves nothing — those tests
# don't exercise bootstrap. Real spec.bootstrap resolution (scalar + map form)
# is covered by the real-yq tests immediately below.

# --- lint tests: spec.bootstrap resolution (real yq) ---
#
# These call lint::bootstrap directly with REAL yq (no per-test mock) so the
# shared bootstrap::_resolve_entries / _parse_entry path is exercised end to
# end. Regression guard: the map form (`- ccm: {wait: true, dependsOn: [...]}`)
# must NOT be shattered into bogus per-line addon names.

# Regression: a map-form entry (wait/dependsOn/values) must resolve as ONE addon,
# not shatter into per-line names. lint only checks the addon dir exists — the
# semantics of wait/dependsOn/values are _parse_entry's job (bootstrap_test.bats).
@test "lint::bootstrap accepts a map-form entry without shattering it" {
  local domain_dir="${PATH_CLUSTERS}/mapform"
  mkdir -p "${domain_dir}" \
    "${PATH_LOK8S}/addons/cilium" \
    "${PATH_LOK8S}/addons/cert-manager" \
    "${PATH_LOK8S}/addons/ccm"
  # ccm carries `values:`, which _parse_entry only permits on a chart addon
  # (one with a chart.yaml) — the real ccm addon is exactly that.
  cat > "${PATH_LOK8S}/addons/ccm/chart.yaml" <<'YAML'
apiVersion: khelm.mgoltzsche.github.com/v2
kind: ChartRenderer
metadata:
  name: ccm
YAML

  cat > "${domain_dir}/cluster.lok8s.yaml" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: mapform
spec:
  bootstrap:
    - cilium
    - cert-manager
    - ccm:
        wait: true
        dependsOn: [cert-manager]
        values:
          env:
            ROBOT_ENABLED: { value: "true" }
YAML

  run lint::bootstrap "${domain_dir}" "${domain_dir}/cluster.lok8s.yaml"
  assert_success
  refute_output --partial "not found"
}

# A merge key in spec: the read of spec.kind uses the merge rule of the YAML
# spec (--yaml-fix-merge-anchor-to-spec), so an own spec.kind: null wins over
# the merge key after it, and the warning comes (the file has no kind, so
# there is no fallback). Without the flag, yq gave the merged text. yq prints
# no warning of its own. Go twin: TestSchemaOwnSpecKindNextToAMergeKey
# (internal/lint).
# lint::schema reads each field with the merge rule of the YAML spec: a
# field that only a merge key holds (in spec or in the root mapping) is
# there, and gives no error or warning. A merge cycle on the path makes the
# read fail, and gives the warning. Go twin:
# TestSchemaReadsFieldsThroughAMergeKey (internal/lint).
@test "lint::schema reads its fields through a merge key" {
  local domain_dir="${PATH_CLUSTERS}/m.dev" src errs warn
  local -a rows=(
    'apiVersion: lok8s.dev/v1\nmetadata:\n  name: m\nspec:\n  <<: {kind: kind}\n' 1 ''
    'apiVersion: lok8s.dev/v1\nmetadata:\n  name: m\nspec:\n  <<: [{x: 1}, {kind: kind}]\n' 1 ''
    'apiVersion: lok8s.dev/v1\nmetadata:\n  name: m\nspec: &s\n  <<: *s\n' 1 warn
    '<<: {kind: Lo, apiVersion: lok8s.dev/v1, metadata: {name: m}}\nspec: {}\n' 0 ''
    '<<: {kind: Lo, apiVersion: x}\napiVersion: lok8s.dev/v1\nmetadata:\n  <<: {name: m}\n' 0 ''
  )
  mkdir -p "${domain_dir}"
  while (( ${#rows[@]} > 0 )); do
    src="${rows[0]}" errs="${rows[1]}" warn="${rows[2]}"
    rows=("${rows[@]:3}")
    printf '%b' "${src}" > "${domain_dir}/cluster.lok8s.yaml"
    run lint::schema "${domain_dir}" "${domain_dir}/cluster.lok8s.yaml"
    [ "${status}" -eq "${errs}" ] || { echo "${src}: rc ${status}, want ${errs}: ${output}"; return 1; }
    refute_output --partial "WARN"
    if [[ -n "${warn}" ]]; then
      assert_output --partial "Missing spec.kind (cluster runtime type)"
    else
      refute_output --partial "Missing spec.kind"
    fi
  done
}

# lint::clusterref reads spec.clusterRef and its domain with the merge rule
# of the YAML spec: a clusterRef that only a merge key holds is there, and
# its domain is checked. yq prints no warning. Go twin:
# TestClusterRefThroughAMergeKey (internal/lint).
@test "lint::clusterref reads spec.clusterRef through a merge key" {
  local dir="${PATH_CLUSTERS}/a.dev" src want
  mkdir -p "${PATH_CLUSTERS}/r.dev" "${dir}"
  printf 'kind: Lo\n' > "${PATH_CLUSTERS}/r.dev/cluster.lok8s.yaml"
  local -a rows=(
    'spec:\n  <<: {clusterRef: {domain: r.dev}}\n' ''
    'spec:\n  clusterRef:\n    <<: {domain: r.dev}\n' ''
    'spec:\n  <<: {clusterRef: {domain: nope.dev}}\n' "[error]   clusterRef.domain 'nope.dev' not found in .lok8s/"
    'spec:\n  clusterRef:\n    <<: {domain: nope.dev}\n' "[error]   clusterRef.domain 'nope.dev' not found in .lok8s/"
  )
  while (( ${#rows[@]} > 0 )); do
    src="${rows[0]}" want="${rows[1]}"
    rows=("${rows[@]:2}")
    printf 'apiVersion: cluster.lok8s.dev/v1beta1\nkind: Deploy\nmetadata:\n  name: a\n%b' "${src}" > "${dir}/deploy.lok8s.yaml"
    run --separate-stderr lint::clusterref "${dir}" "${dir}/deploy.lok8s.yaml"
    [ "${status}" -eq "$([[ -n "${want}" ]] && echo 1 || echo 0)" ] || { echo "${src}: rc ${status}: ${stderr}"; return 1; }
    [ "${stderr}" = "${want}" ] || { echo "${src}: stderr ${stderr}"; return 1; }
  done
}

@test "lint::schema reads an own spec.kind next to a merge key, and yq prints no warning" {
  local domain_dir="${PATH_CLUSTERS}/mergekind"
  mkdir -p "${domain_dir}"
  printf 'apiVersion: lok8s.dev/v1\nmetadata:\n  name: mergekind\nspec:\n  kind: null\n  <<: {kind: kind}\n' \
    > "${domain_dir}/cluster.lok8s.yaml"
  run lint::schema "${domain_dir}" "${domain_dir}/cluster.lok8s.yaml"
  [ "${status}" -eq 1 ]
  assert_output --partial "Missing required field: kind"
  assert_output --partial "Missing spec.kind (cluster runtime type)"
  refute_output --partial "level=WARN"
  printf 'apiVersion: lok8s.dev/v1\nkind: Lo\nmetadata:\n  name: mergekind\nspec:\n  <<: {x: 1}\n  <<: {y: 2}\n  kind: kind\n' \
    > "${domain_dir}/cluster.lok8s.yaml"
  run lint::schema "${domain_dir}" "${domain_dir}/cluster.lok8s.yaml"
  assert_success
  refute_output --partial "Missing spec.kind"
  refute_output --partial "level=WARN"
}

@test "lint::bootstrap rejects an unknown addon name" {
  local domain_dir="${PATH_CLUSTERS}/badboot"
  mkdir -p "${domain_dir}" "${PATH_LOK8S}/addons/cilium"

  cat > "${domain_dir}/cluster.lok8s.yaml" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: badboot
spec:
  bootstrap:
    - cilium
    - nonexistent-addon
YAML

  run lint::bootstrap "${domain_dir}" "${domain_dir}/cluster.lok8s.yaml"
  assert_failure
  assert_output --partial "nonexistent-addon"
  assert_output --partial "not found"
}

# The read of the entries stops on a form that the apply paths refuse: a
# plain .nan value, a merge key on the path to spec.bootstrap (also when spec
# holds only the merge key), and a key twice. bootstrap::_resolve_entries
# prints the error of the form check, and lint counts it as one error (the
# Go twin: TestBootstrapFailedEntryReadIsOneError).
@test "lint::bootstrap counts a failed read of the entries as one error" {
  local domain_dir="${PATH_CLUSTERS}/nanboot" c spec_body problem
  mkdir -p "${domain_dir}" "${PATH_LOK8S}/addons/cilium"
  for c in nan merge twice; do
    case "${c}" in
      nan)   spec_body=$'spec:\n  bootstrap:\n    - cilium: {values: {a: .nan}}'; problem="a plain .nan or .inf value" ;;
      merge) spec_body=$'spec:\n  <<: {bootstrap: [cert-manager]}'; problem="a merge key (<<)" ;;
      twice) spec_body=$'a: 1\na: 2\nspec:\n  bootstrap: [cilium]'; problem="YAML that lo cannot read" ;;
    esac
    printf 'apiVersion: cluster.lok8s.dev/v1beta1\nkind: Lo\nmetadata:\n  name: nanboot\n%s\n' "${spec_body}" \
      > "${domain_dir}/cluster.lok8s.yaml"

    run lint::bootstrap "${domain_dir}" "${domain_dir}/cluster.lok8s.yaml"
    assert_failure 1
    assert_output "[error] bootstrap: ${domain_dir}/cluster.lok8s.yaml holds ${problem}, which lo does not stack"
  done
}

@test "lint::bootstrap rejects a malformed multi-key entry" {
  local domain_dir="${PATH_CLUSTERS}/malformed"
  mkdir -p "${domain_dir}" "${PATH_LOK8S}/addons/cilium"

  cat > "${domain_dir}/cluster.lok8s.yaml" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: malformed
spec:
  bootstrap:
    - {ccm: {}, extra: {}}
YAML

  run lint::bootstrap "${domain_dir}" "${domain_dir}/cluster.lok8s.yaml"
  assert_failure
  assert_output --partial "single-key map"
}

@test "lint passes for valid domain" {
  _mock_yq_valid

  run lint::all "test-domain"
  assert_success
  assert_output --partial "OK"
}

@test "lint handles domain with deploy spec" {
  local domain_dir="${BATS_TEST_TMPDIR}/clusters/deploy-domain"
  mkdir -p "${domain_dir}/targets/crds"
  mkdir -p "${domain_dir}/targets/platform"

  cp "${FIXTURES_DIR}/deploy-domain.lok8s.yaml" \
    "${domain_dir}/deploy.lok8s.yaml"

  cat > "${domain_dir}/targets/crds/kustomization.yaml" <<'YAML'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - crd.yaml
YAML
  cat > "${domain_dir}/targets/crds/crd.yaml" <<'YAML'
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: test
  labels:
    lok8s.dev/type: system
YAML

  cat > "${domain_dir}/targets/platform/kustomization.yaml" <<'YAML'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - app.yaml
YAML
  cat > "${domain_dir}/targets/platform/app.yaml" <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: app
  labels:
    lok8s.dev/type: platform
YAML

  yq() {
    _kind_read_reply "Deploy" "$@" && return
    _mock_yq_entries_read "$@" && return 0
    [[ "${1-}" != --yaml-fix-merge-anchor-to-spec ]] || shift
    local query="$2"
    local file="$3"
    case "${query}" in
      '.kind // ""') echo "Deploy" ;;
      '.apiVersion // ""') echo "cluster.lok8s.dev/v1beta1" ;;
      '.metadata.name // ""') echo "staging-apps" ;;
      '.spec.clusterRef // ""') echo "domain: test.lok8s.dev" ;;
      '.resources[]?')
        case "${file}" in
          *crds*) echo "crd.yaml" ;;
          *platform*) echo "app.yaml" ;;
        esac
        ;;
      '.metadata.labels | keys | map(select(test("^lok8s\\.dev/"))) | length') echo "1" ;;
      *) echo "" ;;
    esac
  }
  export -f yq
  spec::kind_node_version() { :; }  # see _mock_yq_valid
  bootstrap::_spec_form_error() { :; }  # see _mock_yq_valid

  run lint::all "deploy-domain"
  assert_success
  assert_output --partial "OK"
}

# --- lint tests: schema validation ---

@test "lint catches missing apiVersion" {
  yq() {
    _kind_read_reply "Lo" "$@" && return
    _mock_yq_entries_read "$@" && return 0
    [[ "${1-}" != --yaml-fix-merge-anchor-to-spec ]] || shift
    local query="$2"
    local file="$3"
    case "${query}" in
      '.kind // ""') echo "Lo" ;;
      '.apiVersion // ""') echo "" ;;
      '.metadata.name // ""') echo "test" ;;
      '.spec.kind // .kind // ""') echo "Lo" ;;
      '.spec.bootstrap[]?') ;;
      '.spec | has("bootstrap")') echo "true" ;;
      '.resources[]?')
        case "${file}" in
          *crds*) echo "test-crd.yaml" ;;
          *networking*) echo "namespace.yaml" ;;
          *platform*) echo "deployment.yaml" ;;
        esac
        ;;
      '.metadata.labels | keys | map(select(test("^lok8s\\.dev/"))) | length') echo "1" ;;
      *) echo "" ;;
    esac
  }
  export -f yq
  spec::kind_node_version() { :; }  # see _mock_yq_valid
  bootstrap::_spec_form_error() { :; }  # see _mock_yq_valid

  run lint::all "test-domain"
  assert_failure
  assert_output --partial "Missing required field: apiVersion"
}

@test "a FAILING lint does not also print OK" {
  # lint::all printed "  OK" UNCONDITIONALLY, before the error check:
  #
  #     lint::labels …; lint::secrets …
  #     echo "  OK"
  #     (( errors == 0 )) || { error "${errors} validation error(s)"; return 1; }
  #
  # so a failing domain produced "  OK" and then "N validation error(s)". The
  # exit code was right, but the human-readable output said the opposite of the
  # verdict — and this repo's own history is a list of green signals that meant
  # nothing. An operator scanning a multi-domain `lo lint` sees the OK per
  # domain; the summary error is one line at the very end.
  yq() {
    _kind_read_reply "Lo" "$@" && return
    _mock_yq_entries_read "$@" && return 0
    [[ "${1-}" != --yaml-fix-merge-anchor-to-spec ]] || shift
    local query="$2"
    local file="$3"
    case "${query}" in
      '.kind // ""') echo "Lo" ;;
      '.apiVersion // ""') echo "" ;;
      '.metadata.name // ""') echo "test" ;;
      '.spec.kind // .kind // ""') echo "Lo" ;;
      '.spec.bootstrap[]?') ;;
      '.spec | has("bootstrap")') echo "true" ;;
      '.resources[]?')
        case "${file}" in
          *crds*) echo "test-crd.yaml" ;;
          *networking*) echo "namespace.yaml" ;;
          *platform*) echo "deployment.yaml" ;;
        esac
        ;;
      '.metadata.labels | keys | map(select(test("^lok8s\\.dev/"))) | length') echo "1" ;;
      *) echo "" ;;
    esac
  }
  export -f yq
  spec::kind_node_version() { :; }  # see _mock_yq_valid
  bootstrap::_spec_form_error() { :; }  # see _mock_yq_valid

  run lint::all "test-domain"
  assert_failure
  refute_line "  OK"
}

@test "lint catches missing kind" {
  yq() {
    _kind_read_reply "" "$@" && return
    _mock_yq_entries_read "$@" && return 0
    [[ "${1-}" != --yaml-fix-merge-anchor-to-spec ]] || shift
    local query="$2"
    local file="$3"
    case "${query}" in
      '.kind // ""') echo "" ;;
      '.apiVersion // ""') echo "cluster.lok8s.dev/v1beta1" ;;
      '.metadata.name // ""') echo "test" ;;
      '.spec.kind // .kind // ""') echo "" ;;
      '.spec.bootstrap[]?') ;;
      '.spec | has("bootstrap")') echo "true" ;;
      '.resources[]?')
        case "${file}" in
          *crds*) echo "test-crd.yaml" ;;
          *networking*) echo "namespace.yaml" ;;
          *platform*) echo "deployment.yaml" ;;
        esac
        ;;
      '.metadata.labels | keys | map(select(test("^lok8s\\.dev/"))) | length') echo "1" ;;
      *) echo "" ;;
    esac
  }
  export -f yq
  spec::kind_node_version() { :; }  # see _mock_yq_valid
  bootstrap::_spec_form_error() { :; }  # see _mock_yq_valid

  run lint::all "test-domain"
  assert_failure
  assert_output --partial "Missing required field: kind"
}

@test "lint catches missing metadata.name" {
  yq() {
    _kind_read_reply "Lo" "$@" && return
    _mock_yq_entries_read "$@" && return 0
    [[ "${1-}" != --yaml-fix-merge-anchor-to-spec ]] || shift
    local query="$2"
    local file="$3"
    case "${query}" in
      '.kind // ""') echo "Lo" ;;
      '.apiVersion // ""') echo "cluster.lok8s.dev/v1beta1" ;;
      '.metadata.name // ""') echo "" ;;
      '.spec.kind // .kind // ""') echo "Lo" ;;
      '.spec.bootstrap[]?') ;;
      '.spec | has("bootstrap")') echo "true" ;;
      '.resources[]?')
        case "${file}" in
          *crds*) echo "test-crd.yaml" ;;
          *networking*) echo "namespace.yaml" ;;
          *platform*) echo "deployment.yaml" ;;
        esac
        ;;
      '.metadata.labels | keys | map(select(test("^lok8s\\.dev/"))) | length') echo "1" ;;
      *) echo "" ;;
    esac
  }
  export -f yq
  spec::kind_node_version() { :; }  # see _mock_yq_valid
  bootstrap::_spec_form_error() { :; }  # see _mock_yq_valid

  run lint::all "test-domain"
  assert_failure
  assert_output --partial "Missing required field: metadata.name"
}

@test "lint catches missing clusterRef in deploy spec" {
  local domain_dir="${BATS_TEST_TMPDIR}/clusters/deploy-no-ref"
  mkdir -p "${domain_dir}/targets/platform"

  cat > "${domain_dir}/deploy.lok8s.yaml" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Deploy
metadata:
  name: bad-deploy
spec:
YAML

  cat > "${domain_dir}/targets/platform/kustomization.yaml" <<'YAML'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - app.yaml
YAML
  cat > "${domain_dir}/targets/platform/app.yaml" <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: app
  labels:
    lok8s.dev/type: platform
YAML

  yq() {
    _kind_read_reply "Deploy" "$@" && return
    _mock_yq_entries_read "$@" && return 0
    [[ "${1-}" != --yaml-fix-merge-anchor-to-spec ]] || shift
    local query="$2"
    local file="$3"
    case "${query}" in
      '.kind // ""') echo "Deploy" ;;
      '.apiVersion // ""') echo "cluster.lok8s.dev/v1beta1" ;;
      '.metadata.name // ""') echo "bad-deploy" ;;
      '.spec.clusterRef // ""') echo "" ;;
      '.resources[]?') echo "app.yaml" ;;
      '.metadata.labels | keys | map(select(test("^lok8s\\.dev/"))) | length') echo "1" ;;
      *) echo "" ;;
    esac
  }
  export -f yq
  spec::kind_node_version() { :; }  # see _mock_yq_valid
  bootstrap::_spec_form_error() { :; }  # see _mock_yq_valid

  run lint::all "deploy-no-ref"
  assert_failure
  assert_output --partial "Missing required field: spec.clusterRef"
}

# --- lint tests: kustomization.yaml reference validation ---

@test "lint catches missing kustomization.yaml in target" {
  rm -f "${BATS_TEST_TMPDIR}/clusters/test-domain/targets/platform/kustomization.yaml"

  yq() {
    _kind_read_reply "Lo" "$@" && return
    _mock_yq_entries_read "$@" && return 0
    [[ "${1-}" != --yaml-fix-merge-anchor-to-spec ]] || shift
    local query="$2"
    local file="$3"
    case "${query}" in
      '.kind // ""') echo "Lo" ;;
      '.apiVersion // ""') echo "cluster.lok8s.dev/v1beta1" ;;
      '.metadata.name // ""') echo "test" ;;
      '.spec.kind // .kind // ""') echo "Lo" ;;
      '.spec.bootstrap[]?') ;;
      '.spec | has("bootstrap")') echo "true" ;;
      '.resources[]?')
        case "${file}" in
          *crds*) echo "test-crd.yaml" ;;
          *networking*) echo "namespace.yaml" ;;
          *) echo "" ;;
        esac
        ;;
      '.metadata.labels | keys | map(select(test("^lok8s\\.dev/"))) | length') echo "1" ;;
      *) echo "" ;;
    esac
  }
  export -f yq
  spec::kind_node_version() { :; }  # see _mock_yq_valid
  bootstrap::_spec_form_error() { :; }  # see _mock_yq_valid

  run lint::all "test-domain"
  assert_success
  assert_output --partial "Target platform/ missing kustomization.yaml"
}

@test "lint catches kustomization.yaml referencing missing file" {
  cat > "${BATS_TEST_TMPDIR}/clusters/test-domain/targets/platform/kustomization.yaml" <<'YAML'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - deployment.yaml
  - nonexistent.yaml
YAML

  yq() {
    _kind_read_reply "Lo" "$@" && return
    _mock_yq_entries_read "$@" && return 0
    [[ "${1-}" != --yaml-fix-merge-anchor-to-spec ]] || shift
    local query="$2"
    local file="$3"
    case "${query}" in
      '.kind // ""') echo "Lo" ;;
      '.apiVersion // ""') echo "cluster.lok8s.dev/v1beta1" ;;
      '.metadata.name // ""') echo "test" ;;
      '.spec.kind // .kind // ""') echo "Lo" ;;
      '.spec.bootstrap[]?') ;;
      '.spec | has("bootstrap")') echo "true" ;;
      '.resources[]?')
        case "${file}" in
          *platform*)
            echo "deployment.yaml"
            echo "nonexistent.yaml"
            ;;
          *crds*) echo "test-crd.yaml" ;;
          *networking*) echo "namespace.yaml" ;;
        esac
        ;;
      '.metadata.labels | keys | map(select(test("^lok8s\\.dev/"))) | length') echo "1" ;;
      *) echo "" ;;
    esac
  }
  export -f yq
  spec::kind_node_version() { :; }  # see _mock_yq_valid
  bootstrap::_spec_form_error() { :; }  # see _mock_yq_valid

  run lint::all "test-domain"
  assert_failure
  assert_output --partial "Target platform/: kustomization.yaml references missing path: nonexistent.yaml"
}

@test "lint accepts directory and URL resource references" {
  mkdir -p "${BATS_TEST_TMPDIR}/clusters/.targets/shared-base"
  cat > "${BATS_TEST_TMPDIR}/clusters/test-domain/targets/platform/kustomization.yaml" <<'YAML'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - ../../../.targets/shared-base
  - https://github.com/org/repo//manifests?ref=v1.0.0
YAML

  yq() {
    _kind_read_reply "Lo" "$@" && return
    _mock_yq_entries_read "$@" && return 0
    [[ "${1-}" != --yaml-fix-merge-anchor-to-spec ]] || shift
    local query="$2"
    local file="$3"
    case "${query}" in
      '.kind // ""') echo "Lo" ;;
      '.apiVersion // ""') echo "cluster.lok8s.dev/v1beta1" ;;
      '.metadata.name // ""') echo "test" ;;
      '.spec.kind // .kind // ""') echo "Lo" ;;
      '.spec.bootstrap[]?') ;;
      '.spec | has("bootstrap")') echo "true" ;;
      '.resources[]?')
        case "${file}" in
          *platform*)
            echo "../../../.targets/shared-base"
            echo "https://github.com/org/repo//manifests?ref=v1.0.0"
            ;;
          *crds*) echo "test-crd.yaml" ;;
          *networking*) echo "namespace.yaml" ;;
        esac
        ;;
      '.metadata.labels | keys | map(select(test("^lok8s\\.dev/"))) | length') echo "1" ;;
      *) echo "" ;;
    esac
  }
  export -f yq
  spec::kind_node_version() { :; }  # see _mock_yq_valid
  bootstrap::_spec_form_error() { :; }  # see _mock_yq_valid

  run lint::all "test-domain"
  assert_success
}

# --- lint tests: label convention ---

@test "lint warns about missing lok8s.dev labels" {
  cat > "${BATS_TEST_TMPDIR}/clusters/test-domain/targets/platform/deployment.yaml" <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: unlabeled-app
  namespace: default
spec:
  replicas: 1
YAML

  yq() {
    _kind_read_reply "Lo" "$@" && return
    _mock_yq_entries_read "$@" && return 0
    [[ "${1-}" != --yaml-fix-merge-anchor-to-spec ]] || shift
    local query="$2"
    local file="$3"
    case "${query}" in
      '.kind // ""') echo "Lo" ;;
      '.apiVersion // ""') echo "cluster.lok8s.dev/v1beta1" ;;
      '.metadata.name // ""') echo "test" ;;
      '.spec.kind // .kind // ""') echo "Lo" ;;
      '.spec.bootstrap[]?') ;;
      '.spec | has("bootstrap")') echo "true" ;;
      '.resources[]?')
        case "${file}" in
          *crds*) echo "test-crd.yaml" ;;
          *networking*) echo "namespace.yaml" ;;
          *platform*) echo "deployment.yaml" ;;
        esac
        ;;
      '.metadata.labels | keys | map(select(test("^lok8s\\.dev/"))) | length')
        case "${file}" in
          *platform/deployment*) echo "0" ;;
          *) echo "1" ;;
        esac
        ;;
      *) echo "" ;;
    esac
  }
  export -f yq
  spec::kind_node_version() { :; }  # see _mock_yq_valid
  bootstrap::_spec_form_error() { :; }  # see _mock_yq_valid

  run lint::all "test-domain"
  assert_success
  assert_output --partial "platform/deployment.yaml: missing lok8s.dev/* label"
}

# --- lint tests: unencrypted secrets ---

@test "lint warns about unencrypted secrets" {
  local secrets_dir="${BATS_TEST_TMPDIR}/clusters/test-domain/secrets"
  mkdir -p "${secrets_dir}"

  cat > "${secrets_dir}/db-password.yaml" <<'YAML'
apiVersion: v1
kind: Secret
metadata:
  name: db-password
type: Opaque
data:
  password: dGVzdA==
YAML

  _mock_yq_valid

  run lint::all "test-domain"
  assert_success
  assert_output --partial "secrets/db-password.yaml: appears unencrypted (contains data/stringData)"
}

@test "lint skips encrypted secret files" {
  local secrets_dir="${BATS_TEST_TMPDIR}/clusters/test-domain/secrets"
  mkdir -p "${secrets_dir}"

  echo "ENCRYPTED_CONTENT" > "${secrets_dir}/db-password.yaml.enc"
  echo "ENCRYPTED_CONTENT" > "${secrets_dir}/api-key.yaml.age"

  _mock_yq_valid

  run lint::all "test-domain"
  assert_success
  refute_output --partial "appears unencrypted"
}

@test "lint warns about stringData secrets" {
  local secrets_dir="${BATS_TEST_TMPDIR}/clusters/test-domain/secrets"
  mkdir -p "${secrets_dir}"

  cat > "${secrets_dir}/api-key.yaml" <<'YAML'
apiVersion: v1
kind: Secret
metadata:
  name: api-key
type: Opaque
stringData:
  key: super-secret-value
YAML

  _mock_yq_valid

  run lint::all "test-domain"
  assert_success
  assert_output --partial "secrets/api-key.yaml: appears unencrypted (contains data/stringData)"
}

# --- lint tests: clusterRef domain validation ---

@test "lint catches clusterRef pointing to nonexistent domain" {
  local domain_dir="${BATS_TEST_TMPDIR}/clusters/deploy-bad-ref"
  mkdir -p "${domain_dir}/targets/platform"

  cat > "${domain_dir}/deploy.lok8s.yaml" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Deploy
metadata:
  name: bad-ref
spec:
  clusterRef:
    domain: nonexistent.lok8s.dev
YAML

  cat > "${domain_dir}/targets/platform/kustomization.yaml" <<'YAML'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - app.yaml
YAML
  cat > "${domain_dir}/targets/platform/app.yaml" <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: app
  labels:
    lok8s.dev/type: platform
YAML

  yq() {
    _kind_read_reply "Deploy" "$@" && return
    _mock_yq_entries_read "$@" && return 0
    [[ "${1-}" != --yaml-fix-merge-anchor-to-spec ]] || shift
    local query="$2"
    local file="$3"
    case "${query}" in
      '.kind // ""') echo "Deploy" ;;
      '.apiVersion // ""') echo "cluster.lok8s.dev/v1beta1" ;;
      '.metadata.name // ""') echo "bad-ref" ;;
      '.spec.clusterRef // ""') echo "domain: nonexistent.lok8s.dev" ;;
      '.spec.clusterRef.domain // ""') echo "nonexistent.lok8s.dev" ;;
      '.resources[]?') echo "app.yaml" ;;
      '.metadata.labels | keys | map(select(test("^lok8s\\.dev/"))) | length') echo "1" ;;
      *) echo "" ;;
    esac
  }
  export -f yq
  spec::kind_node_version() { :; }  # see _mock_yq_valid
  bootstrap::_spec_form_error() { :; }  # see _mock_yq_valid

  run lint::all "deploy-bad-ref"
  assert_failure
  assert_output --partial "clusterRef.domain 'nonexistent.lok8s.dev' not found"
}

@test "lint catches clusterRef pointing to domain without cluster spec" {
  # Create a deploy-only domain as the target
  local ref_dir="${BATS_TEST_TMPDIR}/clusters/other.lok8s.dev"
  mkdir -p "${ref_dir}"
  cat > "${ref_dir}/deploy.lok8s.yaml" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Deploy
metadata:
  name: other
YAML

  local domain_dir="${BATS_TEST_TMPDIR}/clusters/deploy-wrong-ref"
  mkdir -p "${domain_dir}/targets/platform"

  cat > "${domain_dir}/deploy.lok8s.yaml" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Deploy
metadata:
  name: wrong-ref
spec:
  clusterRef:
    domain: other.lok8s.dev
YAML

  cat > "${domain_dir}/targets/platform/kustomization.yaml" <<'YAML'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - app.yaml
YAML
  cat > "${domain_dir}/targets/platform/app.yaml" <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: app
  labels:
    lok8s.dev/type: platform
YAML

  yq() {
    _kind_read_reply "Deploy" "$@" && return
    _mock_yq_entries_read "$@" && return 0
    [[ "${1-}" != --yaml-fix-merge-anchor-to-spec ]] || shift
    local query="$2"
    local file="$3"
    case "${query}" in
      '.kind // ""') echo "Deploy" ;;
      '.apiVersion // ""') echo "cluster.lok8s.dev/v1beta1" ;;
      '.metadata.name // ""') echo "wrong-ref" ;;
      '.spec.clusterRef // ""') echo "domain: other.lok8s.dev" ;;
      '.spec.clusterRef.domain // ""') echo "other.lok8s.dev" ;;
      '.resources[]?') echo "app.yaml" ;;
      '.metadata.labels | keys | map(select(test("^lok8s\\.dev/"))) | length') echo "1" ;;
      *) echo "" ;;
    esac
  }
  export -f yq
  spec::kind_node_version() { :; }  # see _mock_yq_valid
  bootstrap::_spec_form_error() { :; }  # see _mock_yq_valid

  run lint::all "deploy-wrong-ref"
  assert_failure
  assert_output --partial "clusterRef.domain 'other.lok8s.dev' has no cluster.lok8s.yaml"
}

@test "lint passes for deploy domain with valid clusterRef" {
  # Create a valid cluster domain as the reference target
  local ref_dir="${BATS_TEST_TMPDIR}/clusters/prod.lok8s.dev"
  mkdir -p "${ref_dir}"
  cat > "${ref_dir}/cluster.lok8s.yaml" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: prod
YAML

  local domain_dir="${BATS_TEST_TMPDIR}/clusters/deploy-valid-ref"
  mkdir -p "${domain_dir}/targets/platform"

  cat > "${domain_dir}/deploy.lok8s.yaml" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Deploy
metadata:
  name: valid-ref
spec:
  clusterRef:
    domain: prod.lok8s.dev
YAML

  cat > "${domain_dir}/targets/platform/kustomization.yaml" <<'YAML'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - app.yaml
YAML
  cat > "${domain_dir}/targets/platform/app.yaml" <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: app
  labels:
    lok8s.dev/type: platform
YAML

  yq() {
    _kind_read_reply "Deploy" "$@" && return
    _mock_yq_entries_read "$@" && return 0
    [[ "${1-}" != --yaml-fix-merge-anchor-to-spec ]] || shift
    local query="$2"
    local file="$3"
    case "${query}" in
      '.kind // ""') echo "Deploy" ;;
      '.apiVersion // ""') echo "cluster.lok8s.dev/v1beta1" ;;
      '.metadata.name // ""') echo "valid-ref" ;;
      '.spec.clusterRef // ""') echo "domain: prod.lok8s.dev" ;;
      '.spec.clusterRef.domain // ""') echo "prod.lok8s.dev" ;;
      '.resources[]?') echo "app.yaml" ;;
      '.metadata.labels | keys | map(select(test("^lok8s\\.dev/"))) | length') echo "1" ;;
      *) echo "" ;;
    esac
  }
  export -f yq
  spec::kind_node_version() { :; }  # see _mock_yq_valid
  bootstrap::_spec_form_error() { :; }  # see _mock_yq_valid

  run lint::all "deploy-valid-ref"
  assert_success
  assert_output --partial "OK"
}

# --- lint tests: deprecated flat-store shadows ---

@test "lint warns about a flat-store shadow of a per-domain secret" {
  local secrets_dir="${BATS_TEST_TMPDIR}/clusters/test-domain/secrets"
  local flat="${BATS_TEST_TMPDIR}/.secrets"
  mkdir -p "${secrets_dir}" "${flat}"
  # Same Secret.* in BOTH the per-domain store and the flat store = a shadow.
  printf 'same' > "${secrets_dir}/Secret.app.default.TOKEN"
  printf 'same' > "${flat}/Secret.app.default.TOKEN"

  _mock_yq_valid

  # Warnings-only: lint still succeeds, but the shadow is reported.
  run lint::all "test-domain"
  assert_success
  assert_output --partial "Flat-store shadow: Secret.app.default.TOKEN"
}

@test "lint::secrets stays zero-exit under set -euo pipefail when a finding exists" {
  # lo runs `set -euo pipefail`; the warnings-only check pipes (check_unencrypted
  # / check_flat_shadows) must not let a check's `return 1` (on a finding) abort
  # the lint via pipefail+errexit. Regression for the `|| true` on those pipes.
  local dom="${BATS_TEST_TMPDIR}/clusters/test-domain"
  local flat="${BATS_TEST_TMPDIR}/.secrets"
  mkdir -p "${dom}/secrets" "${flat}"
  printf 'same' > "${dom}/secrets/Secret.app.default.TOKEN"
  printf 'same' > "${flat}/Secret.app.default.TOKEN"
  # domain="" lets check_unencrypted's secrets::path resolve the flat store
  # without needing PATH_CLUSTERS; both checks then fire (a finding -> return 1).
  _ls() ( set -euo pipefail; domain=""; lint::secrets "$1" )
  run _ls "${dom}"
  assert_success
}

# --- lint tests: spec.kubernetes.version (Lo) ---
# `lo lint` reports the version that `lo provision` refuses (the one reader,
# spec::kind_node_version). An unset version is valid: kind then uses its
# default node image. Go twin: TestKubernetesVersion in internal/lint.

_kver_spec() {  # <dir> <kind> [version line]
  mkdir -p "${1}"
  {
    printf 'apiVersion: cluster.lok8s.dev/v1beta1\nkind: %s\nmetadata:\n  name: kver\nspec:\n  bootstrap: []\n' "${2}"
    if [[ -n "${3:-}" ]]; then printf '  kubernetes:\n    %s\n' "${3}"; fi
  } > "${1}/cluster.lok8s.yaml"
}

# A read of the kind that fails on a spec that parses (domain::spec_driver
# rc 3) means that the check cannot run: an error, never a pass. No kind
# (rc 1) means that the check does not apply: a pass. The Go twin reads the
# spec in memory and has no such read.
@test "lint: the checks that read the kind fail on a read of the kind that failed, and pass on no kind" {
  local d="${PATH_CLUSTERS}/kver" check rc
  _kver_spec "${d}" Lo 'version: v1.31.4'
  for rc in 3 1; do
    eval "domain::spec_driver() { return ${rc}; }"
    for check in kubernetes_version dns_search bootstrap; do
      if [[ "${check}" == dns_search ]]; then
        run lint::dns_search "${d}/cluster.lok8s.yaml"
      else
        run "lint::${check}" "${d}" "${d}/cluster.lok8s.yaml"
      fi
      if [[ "${rc}" == 3 ]]; then
        [[ "${status}" == 1 && "${output}" == *"failed to read the kind of ${d}/cluster.lok8s.yaml, so lo lint does not check "*". Make sure that yq runs, then run lo lint again."* ]] \
          || { echo "${check}, spec_driver rc 3: rc ${status}, want 1 and the error; output: ${output}"; return 1; }
      else
        [[ "${status}" == 0 && -z "${output}" ]] \
          || { echo "${check}, spec_driver rc 1: rc ${status}, want 0 and no output; output: ${output}"; return 1; }
      fi
    done
  done
}

@test "lint::kubernetes_version reports a Lo version that is not an image tag" {
  local d="${PATH_CLUSTERS}/kver"
  _kver_spec "${d}" Lo 'version: kindest/node:v1.31.4'
  run lint::kubernetes_version "${d}" "${d}/cluster.lok8s.yaml"
  assert_failure
  assert_output --partial "  spec.kubernetes.version 'kindest/node:v1.31.4' is not a valid image tag. Set a kindest/node image tag, for example v1.31.4. To use the default node image of kind, remove the key."
}

@test "lint::kubernetes_version reports a Lo spec.kubernetes that cannot be read" {
  local d="${PATH_CLUSTERS}/kver"
  mkdir -p "${d}"
  printf 'apiVersion: cluster.lok8s.dev/v1beta1\nkind: Lo\nmetadata:\n  name: kver\nspec:\n  kubernetes: []\n' > "${d}/cluster.lok8s.yaml"
  run lint::kubernetes_version "${d}" "${d}/cluster.lok8s.yaml"
  assert_failure
  assert_output --partial "  spec.kubernetes.version cannot be read: spec.kubernetes is a list, not a map. Write spec.kubernetes as a YAML map."
}

@test "lint::kubernetes_version resolves a merge key" {
  local d="${PATH_CLUSTERS}/kver"
  mkdir -p "${d}"
  printf 'x: &v {version: kindest/node:v1.31.4}\nkind: Lo\nmetadata:\n  name: kver\nspec:\n  kubernetes:\n    <<: *v\n' > "${d}/cluster.lok8s.yaml"
  run lint::kubernetes_version "${d}" "${d}/cluster.lok8s.yaml"
  assert_failure
  assert_output --partial "  spec.kubernetes.version 'kindest/node:v1.31.4' is not a valid image tag. "
}

@test "lint::kubernetes_version accepts an unset, a null-string, a valid and a custom Lo version" {
  local d="${PATH_CLUSTERS}/kver" line
  for line in "" 'version: "null"' "version: v1.35.0" "version: latest" "version: v1.31.0-custom"; do
    _kver_spec "${d}" Lo "${line}"
    run lint::kubernetes_version "${d}" "${d}/cluster.lok8s.yaml"
    assert_success
    assert_output ""
  done
}

@test "lint::kubernetes_version leaves other drivers alone" {
  local d="${PATH_CLUSTERS}/kver"
  _kver_spec "${d}" KubeOne 'version: {minor: 31}'
  run lint::kubernetes_version "${d}" "${d}/cluster.lok8s.yaml"
  assert_success
}

@test "lint::all counts a Lo version that is not an image tag and prints no OK" {
  local d="${PATH_CLUSTERS}/kver"
  _kver_spec "${d}" Lo 'version: kindest/node:v1.31.4'
  run lint::all kver
  assert_failure
  assert_output --partial "spec.kubernetes.version 'kindest/node:v1.31.4' is not a valid image tag."
  refute_output --partial "  OK"
}

# --- lint::all: one YAML document ---
# Go twin: TestRunRefusesASecondDocument.
@test "lint::all refuses a spec file with a second document and runs no other check" {
  local d="${PATH_CLUSTERS}/twodoc"
  mkdir -p "${d}"
  printf 'apiVersion: cluster.lok8s.dev/v1beta1\nkind: Lo\nmetadata:\n  name: a\nspec:\n  bootstrap: []\n---\n' > "${d}/cluster.lok8s.yaml"
  run lint::all twodoc
  assert_failure
  assert_output --partial "  ${d}/cluster.lok8s.yaml holds more than one YAML document. Remove line 7 (a '---' line after the spec)."
  assert_output --partial "1 validation error(s)"
  refute_output --partial "  OK"
}

# --- spec.network.dnsSearch (lint::dns_search; Go twin: Linter.dnsSearch) ---

@test "lint::dns_search fails a list that the Lo driver rejects, one error per problem" {
  local spec="${BATS_TEST_TMPDIR}/clusters/test-domain/cluster.lok8s.yaml"
  printf 'apiVersion: cluster.lok8s.dev/v1beta1\nkind: Lo\nmetadata:\n  name: d\nspec:\n  network:\n    dnsSearch: [corp.example.com, corp_example, ""]\n' > "${spec}"
  run lint::dns_search "${spec}"
  [ "${status}" -eq 2 ]
  assert_output "[error]   spec.network.dnsSearch[1] has a character that is not valid in a DNS name: 'corp_example'. Use only letters, digits, hyphens and dots.
[error]   spec.network.dnsSearch[2] is empty. Write a DNS name, or remove the entry."
}

@test "lint::dns_search passes a valid list, a missing key and the spec of another driver" {
  local spec="${BATS_TEST_TMPDIR}/clusters/test-domain/cluster.lok8s.yaml" body
  for body in 'kind: Lo\nspec:\n  network:\n    dnsSearch: [Corp.Example.com., example.ts.net]\n' \
    'kind: Lo\nspec:\n  network:\n    name: n\n' \
    'kind: KubeOne\nspec:\n  network:\n    dnsSearch: [corp_example]\n'; do
    # shellcheck disable=SC2059 # the bodies carry \n escapes on purpose
    printf "${body}" > "${spec}"
    run lint::dns_search "${spec}"
    assert_success
    assert_output ""
  done
}

@test "lint::all counts the dnsSearch problems into the verdict" {
  local spec="${BATS_TEST_TMPDIR}/clusters/test-domain/cluster.lok8s.yaml"
  printf 'apiVersion: cluster.lok8s.dev/v1beta1\nkind: Lo\nmetadata:\n  name: test\nspec:\n  bootstrap: []\n  network:\n    dnsSearch: [-bad.example]\n' > "${spec}"
  run lint::all "test-domain"
  assert_failure
  assert_output --partial "[error]   spec.network.dnsSearch[0] has a label that starts or ends with a hyphen: '-bad.example'. Remove that hyphen."
  assert_output --partial "[error] 1 validation error(s)"
}

@test "lint::dns_search prints a backslash in a rejected value as it is (no echo -e escape)" {
  local spec="${BATS_TEST_TMPDIR}/clusters/test-domain/cluster.lok8s.yaml"
  printf '%s\n' 'kind: Lo' 'spec:' '  network:' "    dnsSearch: ['a\\nb.example']" > "${spec}"
  run lint::dns_search "${spec}"
  [ "${status}" -eq 1 ]
  assert_output "[error]   spec.network.dnsSearch[0] has a character that is not valid in a DNS name: 'a\\nb.example'. Use only letters, digits, hyphens and dots."
}

# --- a read of the kind that fails or ends early ---
# lint::kubernetes_version, lint::dns_search and lint::bootstrap read the
# kind with domain::spec_driver. A read that fails or ends early (rc 3) is
# one error in each rule, and the line names what the rule did not check:
# lo lint is a gate, so a pass must mean that each rule ran. Bash only: the
# Go twin reads the spec in memory.

# _kind_read_fails_case <what> <rule> [arg...]: runs the rule with the read
# of the kind stubbed to fail and to end early: rc 1 and one error line that
# names <what>.
_kind_read_fails_case() {
  local what="${1}" mode want
  shift
  local spec="${BATS_TEST_TMPDIR}/clusters/test-domain/cluster.lok8s.yaml"
  for mode in fail cut; do
    want=kind
    [[ "${mode}" != fail ]] || want="kind parse"
    _kind_read_stub "${mode}"
    run "$@"
    unset -f yq
    assert_failure 1
    assert_output "[error]   failed to read the kind of ${spec}, so lo lint does not check ${what}. Make sure that yq runs, then run lo lint again."
    assert_equal "$(_kind_stub_calls)" "${want}"
  done
}

@test "lint::kubernetes_version reports a read of the kind that fails or ends early" {
  local d="${BATS_TEST_TMPDIR}/clusters/test-domain"
  _kind_read_fails_case spec.kubernetes.version lint::kubernetes_version "${d}" "${d}/cluster.lok8s.yaml"
}

@test "lint::dns_search reports a read of the kind that fails or ends early" {
  local d="${BATS_TEST_TMPDIR}/clusters/test-domain"
  _kind_read_fails_case spec.network.dnsSearch lint::dns_search "${d}/cluster.lok8s.yaml"
}

@test "lint::bootstrap reports a read of the kind that fails or ends early" {
  local d="${BATS_TEST_TMPDIR}/clusters/test-domain"
  _kind_read_fails_case spec.bootstrap lint::bootstrap "${d}" "${d}/cluster.lok8s.yaml"
}

# In lint::all, one read of the kind that fails or ends early is one error:
# lint::all reads the kind once, and does not run the field check of kind and
# the three rules. lint::schema does not report the field kind as missing.
@test "lint::all counts a read of the kind that fails as one error and prints no OK" {
  local spec="${BATS_TEST_TMPDIR}/clusters/test-domain/cluster.lok8s.yaml" mode want
  local line="[error]   failed to read the kind of ${spec}, so lo lint does not check kind, spec.kubernetes.version, spec.network.dnsSearch and spec.bootstrap. Make sure that yq runs, then run lo lint again."
  for mode in fail cut; do
    want=kind
    [[ "${mode}" != fail ]] || want="kind parse"
    _kind_read_stub "${mode}"
    run lint::all "test-domain"
    unset -f yq
    assert_failure
    assert_line "${line}"
    [[ "$(grep -c 'failed to read the kind' <<<"${output}")" == 1 ]] || { echo "${mode}: more than one line for the read"; return 1; }
    refute_output --partial "Missing required field: kind"
    assert_output --partial "[error] 1 validation error(s)"
    refute_output --partial "  OK"
    assert_equal "$(_kind_stub_calls)" "${want}"
  done
}

# A kind that is not a bare driver name is one error in lint::all, with the
# line of the Go twin (Linter.kindMalformed), and the three rules of the
# driver do not run on it: the bad spec.kubernetes.version gives no line.
# The Go twin is TestRunReportsAMalformedKind.
@test "lint::all reports a kind that is not a bare driver name as one error" {
  local spec="${BATS_TEST_TMPDIR}/clusters/test-domain/cluster.lok8s.yaml" before
  local line="[error]   the kind of ${spec} is not a bare driver name, so lo lint does not check spec.kubernetes.version, spec.network.dnsSearch and spec.bootstrap. Write kind once, not as an alias, and give it a driver name with no tag, for example kind: Lo. If the top mapping has a merge key (<<) or a key that is an alias (*name), remove it. Then run lo lint again."
  for before in 'kind: Lo-x' 'kind: [Lo]' $'base: &b {x: 1}\n<<: *b\nkind: Lo' $'base: &b x\n*b : 1\nkind: Lo' 'kind: !x Lo'; do
    printf '%s\napiVersion: cluster.lok8s.dev/v1beta1\nmetadata:\n  name: test\nspec:\n  kubernetes:\n    version: kindest/node:v1.31.4\n  bootstrap: []\n' "${before}" > "${spec}"
    run lint::all "test-domain"
    assert_failure
    assert_line "${line}"
    [[ "$(grep -c 'is not a bare driver name' <<<"${output}")" == 1 ]] || { echo "${before}: not one line for the kind"; return 1; }
    refute_output --partial "spec.kubernetes.version 'kindest"
    assert_output --partial "[error] 1 validation error(s)"
    refute_output --partial "  OK"
  done
}

# The kind of a deploy spec selects no driver, so lint::all does not
# report it as a kind that is not a bare driver name (as lint::bootstrap
# does not read it). A deploy spec with such a kind passes with no kind
# line. The Go twin is TestRunGivesNoKindLineForADeploySpec.
@test "lint::all gives no kind line for a deploy spec with a kind that is not a bare driver name" {
  local domain_dir="${BATS_TEST_TMPDIR}/clusters/deploy-kind" before
  mkdir -p "${domain_dir}"
  for before in 'kind: Lo-x' 'kind: !x Deploy' $'base: &b {x: 1}\n<<: *b\nkind: Deploy'; do
    printf '%s\napiVersion: cluster.lok8s.dev/v1beta1\nmetadata:\n  name: deploy-kind\nspec:\n  clusterRef:\n    domain: test-domain\n' "${before}" > "${domain_dir}/deploy.lok8s.yaml"
    run lint::all "deploy-kind"
    assert_success
    refute_output --partial "is not a bare driver name"
    assert_output --partial "  OK"
  done
}

# When the kind read of domain::spec_driver fails, lint::all gives
# kind-unread to lint::schema, and lint::schema does not read the field kind.
# The test before this one cannot see that read: the real yq answers it with
# the kind of the fixture. Here the stub fails the field read too and writes
# a line to FIELD_KIND_LOG for each call, so a lint::schema that reads the
# field prints "Missing required field: kind" and leaves a line in the log.
@test "lint::all does not read the field kind when the read of the kind fails" {
  FIELD_KIND_LOG="${BATS_TEST_TMPDIR}/field-kind.log"
  : > "${FIELD_KIND_LOG}"
  yq() {
    local _a
    for _a in "$@"; do
      if [[ "${_a}" == '.kind // ""' ]]; then
        echo field >> "${FIELD_KIND_LOG}"
        return 1
      fi
      [[ "${_a}" != *"${KIND_READ_TEXT}"* ]] || return 1
    done
    command yq "$@"
  }
  run lint::all "test-domain"
  unset -f yq
  assert_failure
  refute_output --partial "Missing required field: kind"
  assert_output --partial "[error] 1 validation error(s)"
  assert_equal "$(cat "${FIELD_KIND_LOG}")" ""
}

# --- lint tests: the kubectl range of system-upgrade-controller (real yq) ---
#
# The lint cases of the shared fixtures of the doctor check
# (tests/fixtures/doctor-suc-kubectl, the cases with a lint-want file; the Go
# twin is TestBootstrapSUCKubectlCases in internal/lint): a minor out of the
# range of the kubectl image is a warning with the doctor line, never an
# error, and every other case prints nothing.

# _suc_lint_case <name> — lint::bootstrap on the spec of the shared case.
_suc_lint_case() {
  bats_require_minimum_version 1.5.0
  local case_dir="${_PROJECT_ROOT}/tests/fixtures/doctor-suc-kubectl/cases/${1}"
  [[ -f "${case_dir}/lint-want" ]] || fail "no lint case ${1}"
  local domain_dir="${PATH_CLUSTERS}/suc.example"
  mkdir -p "${domain_dir}" "${PATH_LOK8S}/addons/cilium" "${PATH_LOK8S}/addons/system-upgrade-controller"
  cp "${case_dir}/cluster.lok8s.yaml" "${domain_dir}/"
  run --separate-stderr lint::bootstrap "${domain_dir}" "${domain_dir}/cluster.lok8s.yaml"
  assert_success
  assert_output ""
  assert_equal "${stderr}" "$(cat "${case_dir}/lint-want")"
}

@test "lint::bootstrap suc: 1.31 is below the range and warns" { _suc_lint_case v1.31; }
@test "lint::bootstrap suc: 1.32 is below the range and warns" { _suc_lint_case v1.32; }
@test "lint::bootstrap suc: 1.33 is below the range and warns" { _suc_lint_case v1.33; }
@test "lint::bootstrap suc: 1.34 is the first minor of the range" { _suc_lint_case v1.34; }
@test "lint::bootstrap suc: 1.35 without a v passes on KubeOne" { _suc_lint_case v1.35; }
@test "lint::bootstrap suc: 1.37 is in the range" { _suc_lint_case v1.37; }
@test "lint::bootstrap suc: 1.38 is the last minor of the range" { _suc_lint_case v1.38; }
@test "lint::bootstrap suc: 1.39 is above the range and warns" { _suc_lint_case v1.39; }
@test "lint::bootstrap suc: a version with a digest passes" { _suc_lint_case digest; }
@test "lint::bootstrap suc: the addon as a map entry counts" { _suc_lint_case map-entry; }
@test "lint::bootstrap suc: a Lo cluster without a version prints nothing" { _suc_lint_case unset; }
@test "lint::bootstrap suc: a KubeOne cluster without a version prints nothing" { _suc_lint_case unset-kubeone; }
@test "lint::bootstrap suc: a spec.bootstrap without the addon prints nothing" { _suc_lint_case no-entry; }
@test "lint::bootstrap suc: a version that is not vX.Y or vX.Y.Z prints nothing" { _suc_lint_case not-a-version; }
@test "lint::bootstrap suc: a version that cannot be read prints nothing here" { _suc_lint_case unreadable; }
@test "lint::bootstrap suc: a pre-release tag prints nothing" { _suc_lint_case rc; }
@test "lint::bootstrap suc: a YAML float such as 1.30 is read as written and warns" { _suc_lint_case yaml-float; }
@test "lint::bootstrap suc: a capital V prints nothing" { _suc_lint_case capital-v; }
@test "lint::bootstrap suc: a minor with a leading zero prints nothing" { _suc_lint_case leading-zero; }
@test "lint::bootstrap suc: a short digest prints nothing" { _suc_lint_case short-digest; }
@test "lint::bootstrap suc: major 2 is outside the range and warns" { _suc_lint_case major-2; }
@test "lint::bootstrap suc: a version with a leading space prints nothing" { _suc_lint_case whitespace; }
@test "lint::bootstrap suc: the addon with a trailing slash counts" { _suc_lint_case trailing-slash; }
@test "lint::bootstrap suc: the addon with a trailing /. counts" { _suc_lint_case trailing-dot; }

@test "lint::bootstrap suc: every shared lint case has a bats test" {
  local dir name missing=""
  for dir in "${_PROJECT_ROOT}"/tests/fixtures/doctor-suc-kubectl/cases/*/; do
    [[ -f "${dir}/lint-want" ]] || continue
    name="$(basename "${dir}")"
    grep -qE "\{ _suc_lint_case ${name//./\\.}; \}\$" "${BATS_TEST_FILENAME}" || missing+=" ${name}"
  done
  [[ -z "${missing}" ]] || fail "lint cases without a bats test:${missing}"
}
