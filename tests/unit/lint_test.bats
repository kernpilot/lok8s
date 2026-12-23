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
  # lint::_merge_guard counts merge reads with the parts of the version
  # reader (spec::_kver_reads, _SPEC_KVER_*), and lint::_yq takes its
  # limits: source spec.sh too.
  source "${_PROJECT_ROOT}/.lok8s/utils/spec.sh"
  # The yq mocks of these tests are shell functions. lint::_yq starts yq
  # through yqbound::run, with exec, which finds only a program on PATH. So
  # while a test has a yq mock, lint::_yq reads through the mock; without
  # one, the function of libs/lint runs.
  eval "_lint_yq_real() $(declare -f lint::_yq | tail -n +2)"
  lint::_yq() {
    if declare -F yq >/dev/null; then
      local _ly_var="${1}" _ly_file="${2}"
      shift 3
      printf -v "${_ly_var}" '%s' "$(yq --yaml-fix-merge-anchor-to-spec "${@}" "${_ly_file}")"
      return 0
    fi
    _lint_yq_real "${@}"
  }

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

# lint::schema reads each field with the merge rule of the YAML spec: a
# field that only a merge key holds (in spec or in the root mapping) is
# there, and gives no error or warning. Go twin:
# TestSchemaReadsFieldsThroughAMergeKey (internal/lint).
@test "lint::schema reads its fields through a merge key" {
  local domain_dir="${PATH_CLUSTERS}/m.dev" src errs warn
  local -a rows=(
    'apiVersion: lok8s.dev/v1\nmetadata:\n  name: m\nspec:\n  <<: {kind: kind}\n' 1 ''
    'apiVersion: lok8s.dev/v1\nmetadata:\n  name: m\nspec:\n  <<: [{x: 1}, {kind: kind}]\n' 1 ''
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

# lint::schema and lint::clusterref read each field with yq's `//`, which
# takes a boolean false (false, False, FALSE, a tagged !!bool no) as no
# value: such a field is missing, and spec.kind: false falls back to kind.
# A quoted "false" is a value. spec.clusterRef: false is a scalar on the
# path of
# lint::clusterref, so lint::_merge_guard refuses it, as each scalar there.
# Go twins: TestSchemaReadsABooleanFalseAsAMissingField and
# TestClusterRefReadsABooleanFalseAsYqDoes (internal/lint).
@test "lint::schema and lint::clusterref read a boolean false as a missing field" {
  bats_require_minimum_version 1.5.0
  local dir="${PATH_CLUSTERS}/f.dev" ref="${PATH_CLUSTERS}/a.dev" src errs want
  mkdir -p "${dir}" "${ref}"
  local -a rows=(
    'kind: Lo\napiVersion: false\nmetadata: {name: false}\nspec: {}\n' 2
    $'[error]   Missing required field: apiVersion\n[error]   Missing required field: metadata.name'
    'kind: FALSE\napiVersion: lok8s.dev/v1\nmetadata: {name: m}\nspec: {}\n' 1
    $'[error]   Missing required field: kind\n[warn]   Missing spec.kind (cluster runtime type)'
    'apiVersion: lok8s.dev/v1\nmetadata: {name: m}\nspec: {kind: false}\n' 1
    $'[error]   Missing required field: kind\n[warn]   Missing spec.kind (cluster runtime type)'
    'kind: Lo\napiVersion: lok8s.dev/v1\nmetadata: {name: m}\nspec: {kind: False}\n' 0 ''
    'kind: Lo\napiVersion: "false"\nmetadata: {name: "false"}\nspec: {}\n' 0 ''
  )
  while (( ${#rows[@]} > 0 )); do
    src="${rows[0]}" errs="${rows[1]}" want="${rows[2]}"
    rows=("${rows[@]:3}")
    printf '%b' "${src}" > "${dir}/cluster.lok8s.yaml"
    run --separate-stderr lint::schema "${dir}" "${dir}/cluster.lok8s.yaml"
    [ "${status}" -eq "${errs}" ] || { echo "${src}: rc ${status}, want ${errs}: ${stderr}"; return 1; }
    [ "${stderr}" = "${want}" ] || { echo "${src}: stderr ${stderr}"; return 1; }
  done
  rows=(
    'spec:\n  clusterRef: false\n' 1 "[error]   spec.clusterRef in ${ref}/deploy.lok8s.yaml is a scalar, not a map, so lo lint does not check spec.clusterRef. Write spec.clusterRef as a YAML map."
    'spec:\n  clusterRef: {domain: False}\n' 0 ''
    'spec:\n  clusterRef: {domain: "false"}\n' 1 "[error]   clusterRef.domain 'false' not found in .lok8s/"
  )
  while (( ${#rows[@]} > 0 )); do
    src="${rows[0]}" errs="${rows[1]}" want="${rows[2]}"
    rows=("${rows[@]:3}")
    printf 'apiVersion: cluster.lok8s.dev/v1beta1\nkind: Deploy\nmetadata:\n  name: a\n%b' "${src}" > "${ref}/deploy.lok8s.yaml"
    run --separate-stderr lint::clusterref "${ref}" "${ref}/deploy.lok8s.yaml"
    [ "${status}" -eq "${errs}" ] || { echo "${src}: rc ${status}, want ${errs}: ${stderr}"; return 1; }
    [ "${stderr}" = "${want}" ] || { echo "${src}: stderr ${stderr}"; return 1; }
  done
}

# _merge_chain <n>: a spec part with a doubling chain of merge keys. The map
# a<n> merges a<n-1> twice, so a path read of a key in a map that merges
# a<n> costs 2^(n+1) map reads. n = 13 is 16384 reads, more than the limit
# of 10000. Go twin: mergeChain (internal/lint).
_merge_chain() {
  local i
  printf 'a0: &a0 {x: 1}\n'
  for (( i = 1; i <= ${1}; i++ )); do
    printf 'a%d: &a%d {<<: [*a%d, *a%d]}\n' "${i}" "${i}" "$(( i - 1 ))" "$(( i - 1 ))"
  done
}

# _merge_rows_run <function> <dir> <row>...: runs <function> <dir>
# <dir>/<file>.lok8s.yaml for each row of three fields: the file name
# (cluster or deploy), the spec (printf %b), and the whole stderr that the
# row expects, with FILE for the path of the spec file. An expected stderr
# is one error line and status 1, an empty one is status 0. The stderr must
# be equal to it: so no yq error and no Go runtime dump of yq reach it.
_merge_rows_run() {
  local fn="${1}" dir="${2}" file src want
  shift 2
  mkdir -p "${dir}"
  while (( $# > 0 )); do
    file="${1}" src="${2}" want="${3}"
    shift 3
    rm -f "${dir}/cluster.lok8s.yaml" "${dir}/deploy.lok8s.yaml"
    printf '%b' "${src}" > "${dir}/${file}.lok8s.yaml"
    want="${want//FILE/${dir}/${file}.lok8s.yaml}"
    run --separate-stderr "${fn}" "${dir}" "${dir}/${file}.lok8s.yaml"
    [ "${status}" -eq "$([[ -n "${want}" ]] && echo 1 || echo 0)" ] || { echo "${src}: rc ${status}: ${stderr}"; return 1; }
    [ "${stderr}" = "${want}" ] || { echo "${src}: stderr [${stderr}], want [${want}]"; return 1; }
    [ -z "${output}" ] || { echo "${src}: stdout [${output}]"; return 1; }
  done
}

# The merge keys of a map that a read of lint::schema goes through (the
# root, metadata, and spec of a cluster spec) are checked first
# (lint::_merge_guard): a cycle, or more than 10000 map reads, is one error
# line, and lint::schema checks no field. On a cycle, yq would recurse until
# it runs out of memory, and print a Go stack dump. A cycle that no read goes
# through (spec.kubernetes) is not an error of lint::schema. A merge list
# counts as yq reads it: from its last item, up to the first item that is not
# a map, so yq reads `[*m, 5]` (no map) and recurses on `[5, *m]`. An alias
# of metadata or spec counts as the map that it names, and its merge keys
# are counted before a read goes into that map: a chain of 25 maps behind
# an alias is the error of the map reads, not 2^25 map reads and the time
# limit. Go twin: TestSchemaRefusesTheMergeKeysOnItsPath (internal/lint).
@test "lint::schema refuses the merge keys on its path that yq cannot read" {
  local head='kind: Lo\napiVersion: lok8s.dev/v1\n'
  local all='kind, apiVersion, metadata.name and spec.kind'
  local cycle='[error]   the merge keys (<<) in FILE form a cycle, so lo lint does not check '
  local reads='[error]   the merge keys (<<) in FILE need more than 10000 map reads, so lo lint does not check '
  _merge_rows_run lint::schema "${PATH_CLUSTERS}/m.dev" \
    cluster 'apiVersion: lok8s.dev/v1\nmetadata:\n  name: m\nspec: &s\n  <<: *s\n' "${cycle}${all}. Remove the cycle." \
    cluster "${head}"'metadata: &m\n  <<: *m\n  name: m\nspec: {}\n' "${cycle}${all}. Remove the cycle." \
    cluster "${head}"'x: &x {<<: *x, name: m}\nmetadata: *x\nspec: {}\n' "${cycle}${all}. Remove the cycle." \
    cluster "${head}"'metadata: &m\n  <<: [*m, 5]\n  name: m\nspec: {}\n' '' \
    cluster "${head}"'metadata: &m\n  <<: [5, *m]\n  name: m\nspec: {}\n' "${cycle}${all}. Remove the cycle." \
    deploy "${head}"'metadata: &m\n  <<: *m\n  name: m\n' "${cycle}kind, apiVersion and metadata.name. Remove the cycle." \
    cluster "${head}metadata: {name: m}\n$(_merge_chain 13)\nspec:\n  <<: *a13\n" "${reads}${all}. Merge fewer maps." \
    cluster "${head}metadata: {name: m}\n$(_merge_chain 12)\nspec:\n  <<: *a12\n" '' \
    cluster "${head}metadata: {name: m}\n$(_merge_chain 25)\nspec: *a25\n" "${reads}${all}. Merge fewer maps." \
    cluster "${head}"'metadata: {name: m}\nspec:\n  kubernetes: &k\n    <<: *k\n' '' \
    deploy "${head}"'metadata: {name: m}\nspec: &s\n  <<: *s\n' ''
}

# A merge list of 100 aliases on the path of lint::schema: the merge graph
# finds the last item of a list that is not a map once for each list, so
# lint::_merge_guard reads the spec in the time limit (_SPEC_KVER_TIMEOUT,
# 10 s). A query that read the items after each item again took 20 s for
# this list.
@test "lint::schema reads a merge list of 100 aliases in the time limit" {
  local i maps="" list=""
  for (( i = 0; i < 100; i++ )); do
    maps+="a${i}: &a${i} {k${i}: ${i}}\n"
    list+="${list:+, }*a${i}"
  done
  _merge_rows_run lint::schema "${PATH_CLUSTERS}/l.dev" \
    cluster "kind: Lo\napiVersion: lok8s.dev/v1\n${maps}metadata:\n  <<: [${list}]\n  name: l\nspec: {}\n" ''
}

# lint::clusterref checks the merge keys of the maps that its reads go
# through (the root, spec, spec.clusterRef) first, as lint::schema does,
# also of a map that an alias names. Go twin:
# TestClusterRefRefusesTheMergeKeysOnItsPath (internal/lint).
@test "lint::clusterref refuses the merge keys on its path that yq cannot read" {
  local head='apiVersion: cluster.lok8s.dev/v1beta1\nkind: Deploy\nmetadata:\n  name: a\n'
  local cycle='[error]   the merge keys (<<) in FILE form a cycle, so lo lint does not check spec.clusterRef. Remove the cycle.'
  local reads='[error]   the merge keys (<<) in FILE need more than 10000 map reads, so lo lint does not check spec.clusterRef. Merge fewer maps.'
  mkdir -p "${PATH_CLUSTERS}/r.dev"
  printf 'kind: Lo\n' > "${PATH_CLUSTERS}/r.dev/cluster.lok8s.yaml"
  _merge_rows_run lint::clusterref "${PATH_CLUSTERS}/a.dev" \
    deploy "${head}"'spec: &s\n  <<: *s\n  clusterRef: {domain: r.dev}\n' "${cycle}" \
    deploy "${head}"'spec:\n  clusterRef: &c\n    <<: *c\n    domain: r.dev\n' "${cycle}" \
    deploy "${head}"'s: &s {<<: *s, clusterRef: {domain: r.dev}}\nspec: *s\n' "${cycle}" \
    deploy "${head}"'c: &c {<<: *c, domain: r.dev}\nspec: {clusterRef: *c}\n' "${cycle}" \
    deploy "${head}$(_merge_chain 13)\nspec:\n  clusterRef:\n    <<: *a13\n    domain: r.dev\n" "${reads}" \
    deploy "${head}"'x: &x\n  <<: *x\nspec:\n  clusterRef: {domain: r.dev}\n' ''
}

# A map on the path of lint::schema or lint::clusterref (the document,
# metadata, spec, spec.clusterRef) that is a list or a scalar, not null, is
# one error line (lint::_merge_guard), and the rule checks no field: yq
# cannot index a list, and a scalar holds no field. An alias counts as the
# node that it names. A null map is a missing one. The stderr holds no yq
# error. One file holds a merge key off the path (y), so that the merge
# graph is not empty. Go twins: TestSchemaRefusesAHopThatIsNotAMap and
# TestClusterRefRefusesAHopThatIsNotAMap (internal/lint).
@test "lint::schema and lint::clusterref refuse a map on their path that is a list or a scalar" {
  local head='kind: Lo\napiVersion: lok8s.dev/v1\n'
  local dep='apiVersion: cluster.lok8s.dev/v1beta1\nkind: Deploy\nmetadata:\n  name: a\n'
  local all='not a map, so lo lint does not check kind, apiVersion, metadata.name and spec.kind.'
  local ref='not a map, so lo lint does not check spec.clusterRef.'
  _merge_rows_run lint::schema "${PATH_CLUSTERS}/s.dev" \
    cluster '- kind: Lo\n' "[error]   the document in FILE is a list, ${all} Write the document as a YAML map." \
    cluster 'x\n' "[error]   the document in FILE is a scalar, ${all} Write the document as a YAML map." \
    cluster "${head}"'metadata: [a]\nspec: {}\n' "[error]   metadata in FILE is a list, ${all} Write metadata as a YAML map." \
    cluster "${head}"'metadata: {name: s}\nspec: [a]\n' "[error]   spec in FILE is a list, ${all} Write spec as a YAML map." \
    cluster "${head}"'metadata: {name: s}\nspec: x\n' "[error]   spec in FILE is a scalar, ${all} Write spec as a YAML map." \
    cluster "${head}"'metadata: {name: s}\nspec: 5\n' "[error]   spec in FILE is a scalar, ${all} Write spec as a YAML map." \
    cluster "${head}"'l: &l [a]\nmetadata: {name: s}\nspec: *l\n' "[error]   spec in FILE is a list, ${all} Write spec as a YAML map." \
    cluster "${head}"'metadata: {name: s}\nspec: ~\n' '' \
    deploy "${head}"'metadata: {name: s}\nspec: [a]\n' '' \
    deploy '- kind: Deploy\n' "[error]   the document in FILE is a list, not a map, so lo lint does not check kind, apiVersion and metadata.name. Write the document as a YAML map."
  _merge_rows_run lint::clusterref "${PATH_CLUSTERS}/a.dev" \
    deploy '- kind: Deploy\n' "[error]   the document in FILE is a list, ${ref} Write the document as a YAML map." \
    deploy "${dep}"'spec: {clusterRef: x}\n' "[error]   spec.clusterRef in FILE is a scalar, ${ref} Write spec.clusterRef as a YAML map." \
    deploy "${dep}"'spec: {clusterRef: [a]}\n' "[error]   spec.clusterRef in FILE is a list, ${ref} Write spec.clusterRef as a YAML map." \
    deploy "${dep}"'x: &x {a: 1}\ny: {<<: *x}\nspec: [a]\n' "[error]   spec in FILE is a list, ${ref} Write spec as a YAML map." \
    deploy "${dep}"'spec: x\n' "[error]   spec in FILE is a scalar, ${ref} Write spec as a YAML map." \
    deploy "${dep}"'spec: {clusterRef: ~}\n' '[error]   Missing required field: spec.clusterRef'
}

# A hop that is an alias is the node that the YAML parser resolved, also
# when its anchor is in an earlier entry of a key written twice: yq keeps
# only the last entry there, so a walk with `...` does not find that anchor,
# and _SPEC_HOP_NODE reads a copy of the node (explode). The same holds when
# the earlier entry holds a later anchor of the same name as an anchor
# that the walk finds (x): the shape is of the later anchor. The rows with the
# merge key off the path (y, z) read each hop on its own, the others read
# all hops in one yq call. Go twins: TestSchemaRefusesAHopThatIsNotAMap and
# TestClusterRefRefusesAHopThatIsNotAMap (internal/lint).
@test "lint::schema and lint::clusterref read an alias whose anchor is in an earlier entry of a key written twice" {
  local head='kind: Lo\napiVersion: lok8s.dev/v1\n'
  local dep='apiVersion: cluster.lok8s.dev/v1beta1\nkind: Deploy\nmetadata:\n  name: a\n'
  local all='not a map, so lo lint does not check kind, apiVersion, metadata.name and spec.kind.'
  local ref='not a map, so lo lint does not check spec.clusterRef.'
  local off='y: &y {k: 1}\nz: {<<: *y}\n'
  _merge_rows_run lint::schema "${PATH_CLUSTERS}/s.dev" \
    cluster "${head}"'a: &m [x]\na: 1\nmetadata: *m\nspec: {}\n' "[error]   metadata in FILE is a list, ${all} Write metadata as a YAML map." \
    cluster "${head}"'a: &s x\na: 1\nmetadata: {name: s}\nspec: *s\n' "[error]   spec in FILE is a scalar, ${all} Write spec as a YAML map." \
    cluster "${head}"'a: &s {kind: Lo}\na: 1\nmetadata: {name: s}\nspec: *s\n' '' \
    cluster "${head}"'a: &s ~\na: 1\nmetadata: {name: s}\nspec: *s\n' '' \
    cluster "${head}${off}"'a: &m [x]\na: 1\nmetadata: *m\nspec: {}\n' "[error]   metadata in FILE is a list, ${all} Write metadata as a YAML map." \
    cluster "${head}${off}"'a: &s x\na: 1\nmetadata: {name: s}\nspec: *s\n' "[error]   spec in FILE is a scalar, ${all} Write spec as a YAML map." \
    cluster "${head}${off}"'a: &s {kind: Lo}\na: 1\nmetadata: {name: s}\nspec: *s\n' '' \
    cluster "${head}"'x: &m [x]\na: &m {name: s}\na: 1\nmetadata: *m\nspec: {kind: Lo}\n' '' \
    cluster "${head}"'x: &m {name: s}\na: &m [x]\na: 1\nmetadata: *m\nspec: {}\n' "[error]   metadata in FILE is a list, ${all} Write metadata as a YAML map." \
    cluster "${head}${off}"'x: &m [x]\na: &m {name: s}\na: 1\nmetadata: *m\nspec: {kind: Lo}\n' '' \
    cluster "${head}${off}"'x: &m {name: s}\na: &m [x]\na: 1\nmetadata: *m\nspec: {}\n' "[error]   metadata in FILE is a list, ${all} Write metadata as a YAML map."
  _merge_rows_run lint::clusterref "${PATH_CLUSTERS}/a.dev" \
    deploy "${dep}"'a: &r [x]\na: 1\nspec: {clusterRef: *r}\n' "[error]   spec.clusterRef in FILE is a list, ${ref} Write spec.clusterRef as a YAML map." \
    deploy "${dep}${off}"'a: &r [x]\na: 1\nspec: {clusterRef: *r}\n' "[error]   spec.clusterRef in FILE is a list, ${ref} Write spec.clusterRef as a YAML map." \
    deploy "${dep}${off}"'a: &s {clusterRef: [x]}\na: 1\nspec: *s\n' "[error]   spec.clusterRef in FILE is a list, ${ref} Write spec.clusterRef as a YAML map." \
    deploy "${dep}"'x: &r [x]\na: &r {domain: nope.dev}\na: 1\nspec: {clusterRef: *r}\n' "[error]   clusterRef.domain 'nope.dev' not found in .lok8s/" \
    deploy "${dep}"'x: &r {domain: nope.dev}\na: &r [x]\na: 1\nspec: {clusterRef: *r}\n' "[error]   spec.clusterRef in FILE is a list, ${ref} Write spec.clusterRef as a YAML map." \
    deploy "${dep}${off}"'x: &r [x]\na: &r {domain: nope.dev}\na: 1\nspec: {clusterRef: *r}\n' "[error]   clusterRef.domain 'nope.dev' not found in .lok8s/" \
    deploy "${dep}${off}"'x: &r {domain: nope.dev}\na: &r [x]\na: 1\nspec: {clusterRef: *r}\n' "[error]   spec.clusterRef in FILE is a list, ${ref} Write spec.clusterRef as a YAML map."
}

# lint::_merge_guard reads the shape of all hops in one yq call when the
# merge graph is empty, and each hop on its own read when it is not (the
# check of the merge keys of a parent comes before the read of its child).
# Each row checks the status, the number of yq calls and the whole stderr.
# The last row has a merge cycle in an earlier entry of a key written twice.
# The merge graph does not hold it, and the guard reads no key of metadata,
# so its read ends with no error. A later read of metadata.name goes through
# the cycle and stops at the limits of lint::_yq, as before the guard.
@test "lint::_merge_guard reads all hops in one yq call when the merge graph is empty" {
  local f="${PATH_CLUSTERS}/g.dev/cluster.lok8s.yaml" calls_file="${BATS_TEST_TMPDIR}/calls"
  mkdir -p "${PATH_CLUSTERS}/g.dev"
  eval "$(declare -f lint::_yq | sed '1s/^lint::_yq /_lint_yq_counted /')"
  lint::_yq() { echo x >> "${calls_file}"; _lint_yq_counted "${@}"; }
  local src want_calls want_rc want
  local list="[error]   spec in ${f} is a list, not a map, so lo lint does not check kind and spec.kind. Write spec as a YAML map."
  local cycle="[error]   the merge keys (<<) in ${f} form a cycle, so lo lint does not check kind and spec.kind. Remove the cycle."
  local -a rows=(
    'kind: Lo\nmetadata: {name: s}\nspec: {kind: Lo}\n' 2 0 ''
    'kind: Lo\nm: &m {name: s}\nmetadata: *m\nspec: [a]\n' 2 1 "${list}"
    'kind: Lo\nmetadata: {name: s}\n' 2 0 ''
    'kind: Lo\nb: &b {kind: Lo}\nmetadata: {name: s}\nspec: {<<: *b}\n' 4 0 ''
    'kind: Lo\nb: &b {kind: Lo}\nmetadata: {name: s}\nspec: [{<<: *b}]\n' 4 1 "${list}"
    'kind: Lo\nx: &x {<<: *x, name: s}\nmetadata: *x\nspec: {kind: Lo}\n' 3 1 "${cycle}"
    'kind: Lo\nx: &x {<<: *x, name: s}\nx: 1\nmetadata: *x\nspec: {kind: Lo}\n' 2 0 ''
  )
  while (( ${#rows[@]} > 0 )); do
    src="${rows[0]}" want_calls="${rows[1]}" want_rc="${rows[2]}" want="${rows[3]}"
    rows=("${rows[@]:4}")
    printf '%b' "${src}" > "${f}"
    : > "${calls_file}"
    run --separate-stderr lint::_merge_guard "${f}" "kind and spec.kind" . .metadata .spec
    [ "${status}" -eq "${want_rc}" ] || { echo "${src}: rc ${status}: ${stderr}"; return 1; }
    [ "$(wc -l < "${calls_file}")" -eq "${want_calls}" ] || { echo "${src}: $(wc -l < "${calls_file}") yq calls, want ${want_calls}"; return 1; }
    [ "${stderr}" = "${want}" ] || { echo "${src}: stderr [${stderr}], want [${want}]"; return 1; }
  done
}

# _SPEC_ALIAS_NODE (utils/spec.sh) on its own, with and without
# --yaml-fix-merge-anchor-to-spec. A map or a list is the node at its anchor
# (kind, tag, line:column). A scalar target is named by kind and tag only.
# An alias of a null gives no node. All rows run on the yq of the tests
# (v4.54.3): the rows without the flag do not show how a yq before v4.47.1
# reads the query (utils/dnssearch.sh reads without the flag on such a yq).
# The check for an `if` holds the query to the syntax of yq v4.53.3.
@test "_SPEC_ALIAS_NODE is the node that the alias names, also in an earlier entry of a key written twice" {
  local f="${BATS_TEST_TMPDIR}/alias.yaml" src want got flag
  local q=".spec | ${_SPEC_ALIAS_NODE} | kind + \" \" + tag + \" \" + ${_SPEC_KVER_ID}"
  # yq v4.53.3 has no if.
  [[ "${_SPEC_ALIAS_NODE}" != *'if '* ]] || { echo "the query has an if"; return 1; }
  local -a rows=(
    'a: &s {network: {x: 1}}\na: 1\nspec: *s\n' 'map !!map 1:4'
    'a: &s [x]\na: 1\nspec: *s\n' 'seq !!seq 1:4'
    'a: &s {}\na: 1\nspec: *s\n' 'map !!map 1:4'
    'a: &s []\na: 1\nspec: *s\n' 'seq !!seq 1:4'
    'a: &s ~\na: 1\nspec: *s\n' ''
    'a: &s null\na: 1\nspec: *s\n' ''
    'a: &s x\na: 1\nspec: *s\n' 'scalar !!str'
    'a: &s 5\na: 1\nspec: *s\n' 'scalar !!int'
    'a: &s false\nspec: *s\n' 'scalar !!bool'
    'b: &b {x: 1}\nc: &s {<<: *b}\nspec: *s\n' 'map !!map 2:4'
    'b: &b {x: 1}\nd: &d {z: 1}\nc: &s {<<: [*b, *d]}\nspec: *s\n' 'map !!map 3:4'
    'b: &b {0: [x]}\nc: &s {<<: *b}\nspec: *s\n' 'map !!map 2:4'
    'a: &a {x: 1}\nb: &b {y: 1}\nc: &s {<<: *a, <<: *b}\nspec: *s\n' 'map !!map 3:4'
    'c: &s {<<: {}}\nspec: *s\n' 'map !!map 1:4'
    'a: &s {"<<": 1}\nspec: *s\n' 'map !!map 1:4'
    'a: &s !foo {k: v}\nspec: *s\n' 'map !foo 1:4'
    'a: &s !foo [x]\nspec: *s\n' 'seq !foo 1:4'
    'a: &s [x]\nspec: *s\nb: &s {k: v}\n' 'seq !!seq 1:4'
    'a: &s {k: v}\nb: &s [x]\nspec: *s\n' 'seq !!seq 2:4'
    'spec: {k: v}\n' 'map !!map 1:7'
    'spec: [x]\n' 'seq !!seq 1:7'
    'spec: x\n' 'scalar !!str 1:7'
    'spec: ~\n' 'scalar !!null 1:7'
  )
  while (( ${#rows[@]} > 0 )); do
    src="${rows[0]}" want="${rows[1]}"
    rows=("${rows[@]:2}")
    printf '%b' "${src}" > "${f}"
    for flag in --yaml-fix-merge-anchor-to-spec ''; do
      got="$(yq ${flag:+"${flag}"} -r "${q}" "${f}" 2> "${BATS_TEST_TMPDIR}/err")" \
        || { echo "${src} [${flag}]: yq failed: $(cat "${BATS_TEST_TMPDIR}/err")"; return 1; }
      [[ "${want}" == *:* ]] || got="${got% *}"
      [ "${got}" = "${want}" ] || { echo "${src} [${flag}]: [${got}], want [${want}]"; return 1; }
    done
  done
}

# lint::_yq reads through yqbound::run with the limits of the version reader
# (10 s, 256 MiB). A read that hits a limit (status 2 or 3) or that fails in
# another way (status 4 and up, for example no yq) is one error line, and
# the rule checks no field. A yq error (status 1) is an empty value. The
# value has no trailing newline, as a read with $( ) gives.
@test "lint::_yq refuses a read that yqbound::run stops" {
  local f="${PATH_CLUSTERS}/q.dev/cluster.lok8s.yaml" v
  mkdir -p "${PATH_CLUSTERS}/q.dev"
  printf 'kind: Lo\n' > "${f}"
  v=x
  lint::_yq v "${f}" kind -r '.kind'
  [ "${v}" = Lo ] || fail "real yq: value [${v}]"
  yqbound::run() { printf 'Lo\n\n'; return "${YQB_RC}"; }
  local limit="[error]   failed to read ${f} in 10 s with 256 MiB, so lo lint does not check kind. Simplify the spec file."
  local other="[error]   failed to read ${f}, so lo lint does not check kind. Make sure that yq runs, then run lo lint again."
  local rc want
  for rc in 2 3 4 127; do
    want="${limit}"
    (( rc < 4 )) || want="${other}"
    YQB_RC="${rc}" run --separate-stderr lint::_yq v "${f}" kind -r '.kind'
    [ "${status}" -eq 1 ] || fail "rc ${rc}: status ${status}"
    [ "${stderr}" = "${want}" ] || fail "rc ${rc}: stderr [${stderr}]"
    [ -z "${output}" ] || fail "rc ${rc}: stdout [${output}]"
  done
  v=x
  YQB_RC=1 lint::_yq v "${f}" kind -r '.kind' 2>"${BATS_TEST_TMPDIR}/err"
  [ -z "${v}" ] || fail "rc 1: value [${v}]"
  [ ! -s "${BATS_TEST_TMPDIR}/err" ] || fail "rc 1: stderr $(cat "${BATS_TEST_TMPDIR}/err")"
  YQB_RC=0 lint::_yq v "${f}" kind -r '.kind' 2>"${BATS_TEST_TMPDIR}/err"
  [ "${v}" = Lo ] || fail "rc 0: value [${v}]"
  [ ! -s "${BATS_TEST_TMPDIR}/err" ] || fail "rc 0: stderr $(cat "${BATS_TEST_TMPDIR}/err")"
}

# An interrupt of lo while yq runs (yqbound::run gives 130, 131 or 143)
# ends lo with that status: lint::_yq prints no line, and its caller does
# not go on. A return would count the interrupt as one lint error, and lo
# lint would read the next field.
@test "lint::_yq ends lo with the status of an interrupt" {
  local f="${PATH_CLUSTERS}/q.dev/cluster.lok8s.yaml" rc
  mkdir -p "${PATH_CLUSTERS}/q.dev"
  printf 'kind: Lo\n' > "${f}"
  yqbound::run() { return "${YQB_RC}"; }
  _read_then_go_on() { local v; lint::_yq v "${f}" kind -r '.kind'; echo "went on"; }
  for rc in 130 131 143; do
    YQB_RC="${rc}" run --separate-stderr _read_then_go_on
    [ "${status}" -eq "${rc}" ] || fail "rc ${rc}: status ${status}, stdout [${output}], stderr [${stderr}]"
    [ -z "${output}" ] || fail "rc ${rc}: stdout [${output}]"
    [ -z "${stderr}" ] || fail "rc ${rc}: stderr [${stderr}]"
  done
}

# A read of lint::schema or lint::clusterref that yqbound::run stops is one
# error line, and the rule checks no field after it. The status counts the
# errors before that read too. The stand-in of yqbound::run gives "x" for
# each read, nothing for the read that matches YQB_EMPTY (a missing field),
# and status 3 (the memory cap) for the read that matches YQB_STOP ("_"
# stands for a space). The reads of lint::_merge_guard give nothing (no
# merge key).
@test "lint::schema and lint::clusterref stop at a read that yqbound::run stops" {
  yqbound::run() {
    [[ -z "${YQB_STOP}" || "${*}" != *"${YQB_STOP}"* ]] || return 3
    [[ "${*}" == *' // ""' ]] || return 0
    [[ -n "${YQB_EMPTY}" && "${*}" == *"${YQB_EMPTY}"* ]] || echo x
  }
  local c="${PATH_CLUSTERS}/s.dev" d="${PATH_CLUSTERS}/t.dev"
  mkdir -p "${c}" "${d}" "${PATH_CLUSTERS}/x"
  printf 'kind: Lo\n' > "${c}/cluster.lok8s.yaml"
  printf 'kind: Deploy\n' > "${d}/deploy.lok8s.yaml"
  printf 'kind: Lo\n' > "${PATH_CLUSTERS}/x/cluster.lok8s.yaml"
  local limit="[error]   failed to read FILE in 10 s with 256 MiB, so lo lint does not check"
  local all="kind, apiVersion, metadata.name and spec.kind. Simplify the spec file."
  local ref="spec.clusterRef. Simplify the spec file."
  local fn dir file empty stop st want
  while read -r fn dir file empty stop st want; do
    want="${want//FILE/${dir}/${file}}"
    [[ "${empty}" != - ]] || empty=""
    YQB_EMPTY="${empty//_/ }" YQB_STOP="${stop//_/ }" run --separate-stderr "${fn}" "${dir}" "${dir}/${file}"
    [ "${status}" -eq "${st}" ] || fail "${fn} ${stop}: status ${status}, stderr [${stderr}]"
    [ "${stderr}" = "$(printf '%b' "${want}")" ] || fail "${fn} ${stop}: stderr [${stderr}]"
  done <<EOF
lint::schema ${c} cluster.lok8s.yaml - -r_.kind_// 1 ${limit} ${all}
lint::schema ${c} cluster.lok8s.yaml -r_.kind_// -r_.apiVersion 2 [error]   Missing required field: kind\n${limit} ${all}
lint::schema ${c} cluster.lok8s.yaml - -r_.metadata.name 1 ${limit} ${all}
lint::schema ${c} cluster.lok8s.yaml -r_.metadata.name -r_.spec.kind 2 [error]   Missing required field: metadata.name\n${limit} ${all}
lint::clusterref ${d} deploy.lok8s.yaml - -r_.spec.clusterRef_// 1 ${limit} ${ref}
lint::clusterref ${d} deploy.lok8s.yaml - -r_.spec.clusterRef.domain 1 ${limit} ${ref}
EOF
}

# A merge key in spec: the read of spec.kind uses the merge rule of the YAML
# spec (--yaml-fix-merge-anchor-to-spec), so an own spec.kind: null wins over
# the merge key after it, and the warning comes (the file has no kind, so
# there is no fallback). Without the flag, yq gave the merged text. yq prints
# no warning of its own. Go twin: TestSchemaOwnSpecKindNextToAMergeKey
# (internal/lint).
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

# An entry that gives values to a target with no chart.yaml is one error, with
# the line of the parse (bootstrap::_parse_entry). An empty map gives no values
# and no error. A legacy map on an addon that is not there is the error of a
# missing entry. Lint prints these two lines and no other. The Go twin:
# TestBootstrapValuesOnNonChartTarget.
@test "lint::bootstrap rejects values on a target without chart.yaml" {
  local domain_dir="${PATH_CLUSTERS}/flatvals"
  mkdir -p "${domain_dir}/targets/raw"
  printf 'apiVersion: kustomize.config.k8s.io/v1beta1\nkind: Kustomization\n' > "${domain_dir}/targets/raw/kustomization.yaml"
  cat > "${domain_dir}/cluster.lok8s.yaml" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: flatvals
spec:
  bootstrap:
    - ./targets/raw: {a: 1}
    - ./targets/raw: {}
    - nope: {x: 1}
YAML

  bats_require_minimum_version 1.5.0
  run --separate-stderr lint::bootstrap "${domain_dir}" "${domain_dir}/cluster.lok8s.yaml"
  assert_failure 2
  assert_output ""
  assert_equal "${stderr}" "[error] bootstrap: './targets/raw' sets chart values (the map of the entry) but is not a chart addon (no chart.yaml under ${domain_dir}/./targets/raw); chart values are helm-only: lo stacks values only into chart.yaml, so the render would drop them. First check why the folder has no chart.yaml (for example, a git checkout that is not complete). If the addon has no chart.yaml, remove the values from the entry. To apply those settings, configure the renderer of the addon or patch its manifests
[error]   spec.bootstrap entry not found: {\"nope\":{\"x\":1}} (resolved to ${PATH_LOK8S}/addons/nope)"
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
