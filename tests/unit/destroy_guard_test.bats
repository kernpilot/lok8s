#!/usr/bin/env bats
# destroy_guard_test.bats — the cluster_name guard of `lo destroy`
# (provision::_destroy_guard, Go twin: internal/provision/destroy_guard.go).
#
# A provider with the provider::destroy_plan hook finds its resources by the
# cluster_name: the hetzner provider deletes the resources in the token's
# project that carry lok8s.dev/cluster=<cluster_name> and the owner mark of
# the domain. A domain copied from another one that kept the cluster_name
# and the token labels its resources the same way; only the mark keeps the
# two apart.
# The guard refuses a cluster_name that another domain uses, prints the
# plan, and needs the cluster_name: typed on a terminal, or --confirm-cluster
# (`confirm_cluster`, dynamic scoping from main::destroy). --force does not
# skip it.
#
# The real provision lib and utils/provider.sh run: provider::read_name,
# write_config and load source a mock provider from the project's .lok8s
# tree. The mock answers the plan in the provider::destroy_plan format.

setup() {
  load "../test_helper"
  setup_tmpdir

  import() { :; }
  export -f import

  source "${_PROJECT_ROOT}/.lok8s/utils/verbose.sh"
  source "${_PROJECT_ROOT}/.lok8s/utils/provider.sh"
  source "${_PROJECT_ROOT}/.lok8s/libs/provision"

  export LOK8S_REMOTE=1
  CALLS="${BATS_TEST_TMPDIR}/calls.log"
  export CALLS
  : > "${CALLS}"

  # The mock provider: the contract, plus the destroy_plan hook (PLAN).
  mkdir -p "${PATH_LOK8S}/providers/mock" "${PATH_LOK8S}/drivers/kubeone"
  cat > "${PATH_LOK8S}/providers/mock/main" <<'SH'
provider::validate() { return 0; }
provider::credential_data() { return 0; }
provider::provision() { return 0; }
provider::destroy() { echo "PROVIDER-DESTROY-RAN" >> "${CALLS}"; }
provider::output() { printf '{}\n'; }
provider::destroy_plan() {
  echo "plan:${1##*/}:${2}" >> "${CALLS}"
  [[ -z "${PLAN_FAIL:-}" ]] || { error "cannot determine cluster name for destroy"; return 1; }
  printf '%b' "${PLAN-cluster\tprod-a\nload-balancer\t11\tapi-lb\nserver\t42\tcp-0\n}"
}
SH
  # The driver records the confirmed plan its provider::destroy would read.
  cat > "${PATH_LOK8S}/drivers/kubeone/main" <<'SH'
driver::destroy() {
  echo "DRIVER-DESTROY-RAN" >> "${CALLS}"
  echo "plan-env:${LOK8S_DESTROY_PLAN//$'\t'/ }" >> "${CALLS}"
}
SH
  mkdir -p "${PATH_LOK8S}/drivers/capi"
  cp "${PATH_LOK8S}/drivers/kubeone/main" "${PATH_LOK8S}/drivers/capi/main"

  _domain test.prod prod-a
  kubehz::read_config() { :; }
  kubehz::deregister_cluster() { echo "DEREGISTERED" >> "${CALLS}"; }
  LOK8S_KUBEHZ_ACCESS="agent"
}

teardown() { teardown_tmpdir; }

# _domain <domain> <cluster_name>: a KubeOne domain on the mock provider,
# its cluster_name in hetzner.json (configRef), as the hetzner skill writes.
_domain() {
  mkdir -p "${PATH_CLUSTERS}/${1}"
  cat > "${PATH_CLUSTERS}/${1}/cluster.lok8s.yaml" <<YAML
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata:
  name: ${1%%.*}
spec:
  kubernetes:
    version: "v1.35.5"
  provider:
    name: mock
    configRef: hetzner.json
YAML
  printf '{"cluster_name": "%s"}\n' "${2}" > "${PATH_CLUSTERS}/${1}/hetzner.json"
}

_assume_tty()    { provision::_interactive() { return 0; }; }
_assume_no_tty() { provision::_interactive() { return 1; }; }

_nothing_ran() {
  run cat "${CALLS}"
  refute_output --partial "DEREGISTERED"
  refute_output --partial "DRIVER-DESTROY-RAN"
}

@test "destroy guard: a cluster_name another domain uses is refused, even with --force and --confirm-cluster" {
  _assume_no_tty
  _domain copy.prod prod-a
  local force=1 confirm_cluster=prod-a
  run provision::dispatch_destroy test.prod < /dev/null
  [ "${status}" -eq 3 ]
  assert_output --partial "cluster_name 'prod-a' of 'test.prod' is also the cluster_name of: copy.prod. The provider deletes only the resources with this cluster_name and the owner mark of 'test.prod'. The resources of those domains have the same cluster label, so only the mark keeps them apart: a resource of another domain with a wrong mark would be deleted."
  refute_output --partial "deletes every resource"
  assert_output --partial "Nothing was deleted. Give each domain its own cluster_name, then run lo destroy again."
  _nothing_ran
}

# The list of the other domains is the only input of this message that can
# still hold a backslash (the name check refuses one in the cluster_name): a
# directory under clusters/ with the text "\e[2J" in its name is shown as
# text, with no ESC byte.
@test "destroy guard: another domain whose directory name has a backslash is shown as text" {
  _assume_no_tty
  _domain 'copy\e[2J.prod' prod-a
  local confirm_cluster=prod-a
  run provision::dispatch_destroy test.prod < /dev/null
  [ "${status}" -eq 3 ]
  assert_output --partial "[error] cluster_name 'prod-a' of 'test.prod' is also the cluster_name of: copy\e[2J.prod. The provider deletes only"
  _refute_esc
  _nothing_ran
}

# The cluster_name scan and the merge key.
# A merge key (<<) or an alias key on the path to a cluster_name stops the
# scan (provision::_cluster_name_users returns 2 and prints the domains; Go
# twin: domain.MergeKeyError, the same inputs in clustername_test.go): the
# name it brings in is not one value. A merge key or an alias key off the
# path, an alias value and an anchor read as before.

# _scan_case <want> <file>=<content>...: the files under clusters/o.cloud of
# a clusters dir of its own (printf %b content), then the scan for the name
# prod from self.cloud, whose own merge key is not part of the scan. <want>
# is "merge" (rc 2 and the output o.cloud) or the users (rc 0).
_scan_case() {
  local want="${1}" kv
  shift
  _SCAN_N=$(( ${_SCAN_N:-0} + 1 ))
  local PATH_CLUSTERS="${BATS_TEST_TMPDIR}/scan${_SCAN_N}"
  mkdir -p "${PATH_CLUSTERS}/self.cloud"
  printf 'base: &b {cluster_name: prod}\n<<: *b\n' > "${PATH_CLUSTERS}/self.cloud/hetzner.json"
  for kv in "$@"; do
    mkdir -p "$(dirname "${PATH_CLUSTERS}/o.cloud/${kv%%=*}")"
    printf '%b' "${kv#*=}" > "${PATH_CLUSTERS}/o.cloud/${kv%%=*}"
  done
  run provision::_cluster_name_users self.cloud prod
  if [[ "${want}" == merge ]]; then
    [[ "${status}" -eq 2 && "${output}" == "o.cloud" ]] \
      || { echo "case ${_SCAN_N} ($*): status ${status}, output '${output}', want 2 and o.cloud"; return 1; }
  else
    [[ "${status}" -eq 0 && "${output}" == "${want}" ]] \
      || { echo "case ${_SCAN_N} ($*): status ${status}, output '${output}', want 0 and '${want}'"; return 1; }
  fi
}

_SPEC='apiVersion: cluster.lok8s.dev/v1beta1\nkind: KubeOne\nmetadata:\n  name: m\nspec:\n  provider:\n    name: hetzner\n'

@test "cluster_name scan: a merge key or an alias key on the path stops the scan (rc 2, the domain)" {
  # brings cluster_name into hetzner.json (a YAML body: yq reads it on stdin)
  _scan_case merge 'hetzner.json=base: &b {cluster_name: prod}\n<<: *b\n'
  # into a configRef file
  _scan_case merge "cluster.lok8s.yaml=${_SPEC}    configRef: desc.yaml\n" 'desc.yaml=base: &b {cluster_name: prod}\n<<: *b\n'
  # next to its own cluster_name
  _scan_case merge 'hetzner.json=base: &b {cluster_name: prod}\ncluster_name: other\n<<: *b\n'
  # a merge list
  _scan_case merge 'hetzner.json=a: &a {cluster_name: one}\nb: &b {cluster_name: prod}\n<<: [*a, *b]\n'
  # in the inline config, spec.provider, spec, the top of the spec
  _scan_case merge "cluster.lok8s.yaml=${_SPEC}    config:\n      <<: {cluster_name: prod}\n"
  _scan_case merge 'cluster.lok8s.yaml=base: &b {config: {cluster_name: prod}}\nspec:\n  provider:\n    <<: *b\n    name: hetzner\n'
  _scan_case merge 'cluster.lok8s.yaml=base: &b {provider: {config: {cluster_name: prod}}}\nspec:\n  <<: *b\n'
  _scan_case merge 'cluster.lok8s.yaml=base: &b {spec: {provider: {config: {cluster_name: prod}}}}\n<<: *b\n'
  # on the path through an alias
  _scan_case merge 'cluster.lok8s.yaml=p: &p\n  config: {<<: {cluster_name: prod}}\nspec:\n  provider: *p\n'
  # in the mapping that an alias on the path names, not below it
  _scan_case merge 'cluster.lok8s.yaml=b: &b {cluster_name: prod, <<: {cluster_name: other}}\nspec:\n  provider:\n    config: *b\n'
  _scan_case merge 'cluster.lok8s.yaml=p: &p\n  config: {cluster_name: prod}\n  <<: {config: {cluster_name: other}}\nspec:\n  provider: *p\n'
  # an anchor name used twice: the alias names the last one before it
  _scan_case merge 'cluster.lok8s.yaml=b: &b {cluster_name: other}\nb2: &b {cluster_name: prod, <<: {x: 1}}\nspec:\n  provider:\n    config: *b\n'
  # an anchor name used again after the alias: the alias names the one before it
  _scan_case merge 'cluster.lok8s.yaml=b: &b {cluster_name: prod, <<: {x: 1}}\nspec:\n  provider:\n    config: *b\nlater: &b {cluster_name: other}\n'
  # an anchor on a complex key (a mapping as a key): `...` visits the keys
  _scan_case merge 'cluster.lok8s.yaml=? &m {<<: {cluster_name: prod}}\n: x\nspec:\n  provider:\n    config: *m\n'
  # an anchor on a value, then on a key: the alias names the key
  _scan_case merge 'cluster.lok8s.yaml=a: &m {x: 1}\n? &m {<<: {cluster_name: prod}}\n: y\nspec: {provider: {config: *m}}\n'
  # an anchor and its alias on one line: the column decides
  _scan_case merge 'cluster.lok8s.yaml={a: &s {<<: {cluster_name: prod}}, spec: {provider: {config: *s}}}\n'
  # a key with the explicit tag !!merge
  _scan_case merge 'hetzner.json=x: {cluster_name: other}\n!!merge base: {cluster_name: prod}\n'
  # an alias key that names a plain or a quoted <<
  _scan_case merge 'cluster.lok8s.yaml=x: &k <<\nspec:\n  provider:\n    config:\n      *k : {cluster_name: prod}\n'
  _scan_case merge "cluster.lok8s.yaml=x: &k '<<'\nspec:\n  provider:\n    config:\n      *k : {cluster_name: prod}\n"
  # an alias key, whatever it names (DOMAIN_YQ_IS_MERGE). yq skips the
  # earlier key m of the first case, so it cannot see the "<<" that the
  # alias names.
  _scan_case merge 'hetzner.json=m: &m "<<"\n*m : {cluster_name: prod}\n'
  _scan_case merge 'hetzner.json=k: &m other\n*m : x\ncluster_name: prod\n'
  _scan_case merge 'hetzner.json=x: &cluster_name other\n*cluster_name : prod\n'
  _scan_case merge 'cluster.lok8s.yaml=x: &spec other\n*spec : {provider: {config: {cluster_name: prod}}}\n'
  _scan_case merge "cluster.lok8s.yaml=${_SPEC}    config:\n      x: &cluster_name other\n      *cluster_name : prod\n"
  # in a mapping with its own tag
  _scan_case merge "cluster.lok8s.yaml=${_SPEC}    config: !cfg {<<: {cluster_name: prod}}\n"
  # a quoted << key (the rule of recover::_config_name)
  _scan_case merge 'hetzner.json={"<<": {"cluster_name": "prod"}, "cluster_name": "other"}'
  # a << key with the tag !!null (yq's == is false for it, tostring is not)
  _scan_case merge 'hetzner.json=!!null "<<": {cluster_name: prod}\ncluster_name: other\n'
  # on the path without a cluster_name
  _scan_case merge 'hetzner.json=base: &b {token: x}\n<<: *b\ncluster_name: other\n'
}

@test "cluster_name scan: a merge key or an alias key off the path, an alias value and an anchor read as before" {
  # a merge key in the metadata: the provider scan reads on
  _scan_case "" 'cluster.lok8s.yaml=base: &b {name: prod}\nmetadata:\n  <<: *b\nspec:\n  provider:\n    config: {cluster_name: other}\n'
  # an alias key off the path
  _scan_case o.cloud 'hetzner.json=x: &k a\nserver: {*k : 1}\ncluster_name: prod\n'
  _scan_case o.cloud 'hetzner.json=base: &b {type: cx22}\nserver: {<<: *b}\ncluster_name: prod\n' \
    'cluster.lok8s.yaml=base: &b {domain: o.cloud}\nspec:\n  cluster: {<<: *b}\n  provider:\n    name: hetzner\n    configRef: hetzner.json\n'
  _scan_case o.cloud "cluster.lok8s.yaml=base: &b {cluster_name: &n prod}\nalso: *n\n${_SPEC}    config: *b\n"
  _scan_case "" "cluster.lok8s.yaml=base: &b {cluster_name: other}\n${_SPEC}    config: *b\n"
  # a hetzner.json with a YAML body counts, as the provider reads it
  _scan_case o.cloud 'hetzner.json=cluster_name: prod\n'
  # only the first document counts (the Go twin reads the first one)
  _scan_case "" 'hetzner.json=cluster_name: other\n---\n<<: {cluster_name: prod}\n'
  # an anchor name used twice: the merge key is in the mapping that the alias does not name
  _scan_case o.cloud 'cluster.lok8s.yaml=b: &b {cluster_name: other, <<: {x: 1}}\nb2: &b {cluster_name: prod}\nspec:\n  provider:\n    config: *b\n'
  # an anchor on a key, then on a value: the alias names the value
  _scan_case "" 'cluster.lok8s.yaml=? &m {<<: {cluster_name: prod}}\n: y\na: &m {x: 1}\nspec: {provider: {config: *m}}\n'
  # an anchor on a scalar key after a mapping anchor of that name: the alias names the scalar
  _scan_case "" 'cluster.lok8s.yaml=base: &b {<<: {cluster_name: prod}}\n&b k: v\nspec: {provider: {config: *b}}\n'
}

# A key name twice in one mapping (not valid YAML, but yq and yaml.v3 read
# it): the last entry counts, as for the provider (yq), in both
# implementations. An alias on the path of the spec, in a spec with a key
# name twice in one mapping (DOMAIN_YQ_REPEATED), stops the scan:
# DOMAIN_YQ_DEREF finds the mapping of an alias with `...`, which skips the
# earlier entries of such a name. Go twin: the same rows in
# clustername_test.go.
@test "cluster_name scan: a key name twice reads its last entry, and an alias on the path in a spec with a key name twice stops the scan" {
  # the last entry of a repeated cluster_name counts
  _scan_case o.cloud 'hetzner.json={"cluster_name": "x", "cluster_name": "prod"}'
  _scan_case "" 'hetzner.json=cluster_name: prod\ncluster_name: x\n'
  # a key name twice on the path of the spec: the last mapping counts
  _scan_case o.cloud "cluster.lok8s.yaml=${_SPEC}    config: {cluster_name: x}\n    config: {cluster_name: prod}\n"
  _scan_case o.cloud 'cluster.lok8s.yaml=spec: {provider: {config: {cluster_name: x}}}\nspec: {provider: {config: {cluster_name: prod}}}\n'
  # a key name twice and no alias on the path: read as before
  _scan_case o.cloud "cluster.lok8s.yaml=x: 1\nx: 2\n${_SPEC}    config: {cluster_name: prod}\n"
  # an anchor in an entry that a later key of its name hides: yq finds no
  # anchor with `...`, so the bash rule saw no merge key and no mapping
  _scan_case merge 'cluster.lok8s.yaml=other:\n  m: &s\n    <<: {provider: {config: {cluster_name: prod}}}\n  m: 1\nspec: *s\n'
  _scan_case merge 'cluster.lok8s.yaml=other:\n  m: &s {provider: {config: {cluster_name: other}}}\n  m: 1\nspec: *s\n'
  # an anchor name used twice, the second one hidden: `...` finds the first
  _scan_case merge 'cluster.lok8s.yaml=a: &c {cluster_name: other}\no:\n  m: &c {cluster_name: prod}\n  m: 1\nspec:\n  provider:\n    config: *c\n'
  # the key name twice in another mapping, in a list item, in a mapping as a key
  _scan_case merge 'cluster.lok8s.yaml=p: &p {config: {cluster_name: prod}}\nx: {k: 1, k: 2}\nspec:\n  provider: *p\n'
  _scan_case merge 'cluster.lok8s.yaml=c: &c {cluster_name: prod}\nq: [{z: 1, z: 2}]\nspec:\n  provider:\n    config: *c\n'
  _scan_case merge 'cluster.lok8s.yaml=c: &c {cluster_name: prod}\n? {k: 1, k: 2}\n: v\nspec:\n  provider:\n    config: *c\n'
  # the key names of yq: 1 and "1" are one name, ~ and null are two
  _scan_case merge 'cluster.lok8s.yaml=c: &c {cluster_name: prod}\n1: a\n"1": b\nspec: {provider: {config: *c}}\n'
  _scan_case o.cloud 'cluster.lok8s.yaml=c: &c {cluster_name: prod}\n~: a\nnull: b\nspec: {provider: {config: *c}}\n'
  # only the first document counts
  _scan_case o.cloud 'cluster.lok8s.yaml=c: &c {cluster_name: prod}\nspec: {provider: {config: *c}}\n---\nx: 1\nx: 2\n'
}

@test "cluster_name scan: the names of the first document count, a second document does not hide them" {
  _scan_case o.cloud 'hetzner.json=cluster_name: prod\n---\ncluster_name: x\n'
  _scan_case o.cloud "cluster.lok8s.yaml=${_SPEC}    config: {cluster_name: prod}\n---\nspec: {provider: {config: {cluster_name: x}}}\n"
  _scan_case o.cloud "cluster.lok8s.yaml=${_SPEC}    configRef: desc.yaml\n---\nspec: {provider: {configRef: other.yaml}}\n" 'desc.yaml=cluster_name: prod\n'
  # A second document that does not parse: yq prints the configRef of the
  # first one and exits 1; the Go twin reads the first one (yaml.v3).
  _scan_case o.cloud "cluster.lok8s.yaml=${_SPEC}    configRef: desc.yaml\n---\nb: [\n" 'desc.yaml=cluster_name: prod\n'
}

# Go twin: TestClusterNameUsersFailWhenTheClustersDirCannotBeRead.
@test "cluster_name scan: a clusters dir that the scan cannot list fails the scan (rc 1, the dir)" {
  [[ "$(id -u)" -ne 0 ]] || skip "root reads a dir without the read permission"
  local PATH_CLUSTERS="${BATS_TEST_TMPDIR}/locked"
  mkdir -p "${PATH_CLUSTERS}/o.cloud"
  printf '{"cluster_name": "prod"}\n' > "${PATH_CLUSTERS}/o.cloud/hetzner.json"
  chmod 0300 "${PATH_CLUSTERS}"
  run provision::_cluster_name_users self.cloud prod
  chmod 0755 "${PATH_CLUSTERS}"
  [ "${status}" -eq 1 ]
  [ "${output}" = "${PATH_CLUSTERS}" ]
}

# Go twin: TestClusterNameUsersFailWhenTheClustersPathIsAFile (no chmod, so
# root runs it too) and TestClusterNameUsersWithoutClustersDir.
@test "cluster_name scan: a clusters path that is not a dir fails the scan, no clusters dir is no domain" {
  local PATH_CLUSTERS="${BATS_TEST_TMPDIR}/file"
  printf 'not a dir\n' > "${PATH_CLUSTERS}"
  run provision::_cluster_name_users self.cloud prod
  [ "${status}" -eq 1 ]
  [ "${output}" = "${PATH_CLUSTERS}" ]
  PATH_CLUSTERS="${BATS_TEST_TMPDIR}/nope"
  run provision::_cluster_name_users self.cloud prod
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

# Go twin: TestClusterNameUsersFailWhenADirCannotBeSearched. A dir that the
# scan lists but cannot search (read, no search permission) fails the scan
# with that dir: the clusters dir, the dir of a domain, a dir on the way to
# the configRef file. The domain itself is never read, and a provider file
# behind a link into a dir that cannot be searched is no file.
@test "cluster_name scan: a dir that the scan cannot search fails the scan (rc 1, the dir)" {
  [[ "$(id -u)" -ne 0 ]] || skip "root searches a dir without the search permission"
  local PATH_CLUSTERS="${BATS_TEST_TMPDIR}/rclusters"
  mkdir -p "${PATH_CLUSTERS}/o.cloud"
  printf '{"cluster_name": "other"}\n' > "${PATH_CLUSTERS}/o.cloud/hetzner.json"
  chmod 0400 "${PATH_CLUSTERS}"
  run provision::_cluster_name_users self.cloud prod
  chmod 0755 "${PATH_CLUSTERS}"
  [ "${status}" -eq 1 ]
  [ "${output}" = "${PATH_CLUSTERS}" ]

  PATH_CLUSTERS="${BATS_TEST_TMPDIR}/rself"
  mkdir -p "${PATH_CLUSTERS}/self.cloud"
  printf '{"cluster_name": "prod"}\n' > "${PATH_CLUSTERS}/self.cloud/hetzner.json"
  chmod 0400 "${PATH_CLUSTERS}"
  run provision::_cluster_name_users self.cloud prod
  chmod 0755 "${PATH_CLUSTERS}"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]

  PATH_CLUSTERS="${BATS_TEST_TMPDIR}/rdomain"
  mkdir -p "${PATH_CLUSTERS}/o.cloud"
  printf '{"cluster_name": "other"}\n' > "${PATH_CLUSTERS}/o.cloud/hetzner.json"
  chmod 0400 "${PATH_CLUSTERS}/o.cloud"
  run provision::_cluster_name_users self.cloud prod
  chmod 0755 "${PATH_CLUSTERS}/o.cloud"
  [ "${status}" -eq 1 ]
  [ "${output}" = "${PATH_CLUSTERS}/o.cloud" ]

  PATH_CLUSTERS="${BATS_TEST_TMPDIR}/rref"
  mkdir -p "${PATH_CLUSTERS}/o.cloud/infra"
  printf 'spec:\n  provider:\n    configRef: infra/desc.yaml\n' > "${PATH_CLUSTERS}/o.cloud/cluster.lok8s.yaml"
  printf 'cluster_name: other\n' > "${PATH_CLUSTERS}/o.cloud/infra/desc.yaml"
  chmod 0400 "${PATH_CLUSTERS}/o.cloud/infra"
  run provision::_cluster_name_users self.cloud prod
  chmod 0755 "${PATH_CLUSTERS}/o.cloud/infra"
  [ "${status}" -eq 1 ]
  [ "${output}" = "${PATH_CLUSTERS}/o.cloud/infra" ]

  PATH_CLUSTERS="${BATS_TEST_TMPDIR}/rlink/clusters"
  mkdir -p "${PATH_CLUSTERS}/o.cloud" "${BATS_TEST_TMPDIR}/rlink/locked"
  printf '{"cluster_name": "prod"}\n' > "${BATS_TEST_TMPDIR}/rlink/locked/x.json"
  ln -s "${BATS_TEST_TMPDIR}/rlink/locked/x.json" "${PATH_CLUSTERS}/o.cloud/hetzner.json"
  chmod 0400 "${BATS_TEST_TMPDIR}/rlink/locked"
  run provision::_cluster_name_users self.cloud prod
  chmod 0755 "${BATS_TEST_TMPDIR}/rlink/locked"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

# Go twin: TestClusterNameUsersSkipALinkToNothing.
@test "cluster_name scan: an entry that is a link to nothing or a link loop is no domain" {
  local PATH_CLUSTERS="${BATS_TEST_TMPDIR}/links"
  mkdir -p "${PATH_CLUSTERS}/o.cloud"
  printf '{"cluster_name": "prod"}\n' > "${PATH_CLUSTERS}/o.cloud/hetzner.json"
  ln -s nowhere "${PATH_CLUSTERS}/gone.cloud"
  ln -s loop.cloud "${PATH_CLUSTERS}/loop.cloud"
  run provision::_cluster_name_users self.cloud prod
  [ "${status}" -eq 0 ]
  [ "${output}" = o.cloud ]
}

# Go twin: TestClusterNameUsersReadAnUnreadableFileAsNoName.
@test "cluster_name scan: a provider file that cannot be read reads as no name, with no error text" {
  [[ "$(id -u)" -ne 0 ]] || skip "root reads a file without the read permission"
  local PATH_CLUSTERS="${BATS_TEST_TMPDIR}/unreadable"
  mkdir -p "${PATH_CLUSTERS}/o.cloud"
  printf '{"cluster_name": "prod"}\n' > "${PATH_CLUSTERS}/o.cloud/hetzner.json"
  chmod 0000 "${PATH_CLUSTERS}/o.cloud/hetzner.json"
  run provision::_cluster_name_users self.cloud prod
  chmod 0644 "${PATH_CLUSTERS}/o.cloud/hetzner.json"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "destroy guard: a merge key in the provider config of another domain is refused, even with --force and --confirm-cluster" {
  _assume_no_tty
  mkdir -p "${PATH_CLUSTERS}/merge.prod"
  printf 'base: &b {cluster_name: prod-a}\n<<: *b\n' > "${PATH_CLUSTERS}/merge.prod/hetzner.json"
  local force=1 confirm_cluster=prod-a
  run provision::dispatch_destroy test.prod < /dev/null
  [ "${status}" -eq 3 ]
  assert_output --partial "[error] a domain has a merge key (<<) or an alias key on the path to the cluster_name of its provider config, or an alias on that path in a file that has a key twice in one mapping: merge.prod. The provider can take the cluster_name from the merged mapping, from an alias key, or from a mapping that a key twice hides from the scan of lo, so lo destroy cannot compare it with the cluster_name 'prod-a' of 'test.prod'. Nothing was deleted. Write cluster_name as a literal key, without a merge key or an alias key on its path, in the provider config and the cluster.lok8s.yaml of that domain. For an alias on that path in cluster.lok8s.yaml (spec, spec.provider, spec.provider.config), remove the alias, or write each key of that file once. Then run lo destroy again."
  refute_output --partial "is also the cluster_name of"
  _nothing_ran
}

# A clusters dir that the scan cannot list (no read permission): the scan
# returns 1 and the guard refuses, with --force too (Go twin:
# TestDestroyGuardRefusesWhenTheClustersDirCannotBeRead).
@test "destroy guard: an unreadable clusters dir stops the destroy" {
  [[ "$(id -u)" -ne 0 ]] || skip "root reads a dir without the read permission"
  _assume_no_tty
  local force=1 confirm_cluster=prod-a
  chmod 0300 "${PATH_CLUSTERS}"
  run provision::dispatch_destroy test.prod < /dev/null
  chmod 0755 "${PATH_CLUSTERS}"
  [ "${status}" -eq 3 ]
  assert_output --partial "[error] could not check if another domain has the cluster_name 'prod-a' of 'test.prod': lo cannot read the directory ${PATH_CLUSTERS}. Nothing was deleted. Make ${PATH_CLUSTERS} a directory that you can read and search, then run lo destroy again."
  _nothing_ran
}

@test "destroy guard: an inline config and a configRef of another name count too" {
  _assume_no_tty
  mkdir -p "${PATH_CLUSTERS}/inline.prod" "${PATH_CLUSTERS}/ref.prod/infra"
  printf 'kind: KubeOne\nmetadata:\n  name: inline\nspec:\n  provider:\n    name: mock\n    config:\n      cluster_name: prod-a\n' \
    > "${PATH_CLUSTERS}/inline.prod/cluster.lok8s.yaml"
  printf 'kind: KubeOne\nmetadata:\n  name: ref\nspec:\n  provider:\n    name: mock\n    configRef: infra/desc.yaml\n' \
    > "${PATH_CLUSTERS}/ref.prod/cluster.lok8s.yaml"
  printf 'cluster_name: prod-a\n' > "${PATH_CLUSTERS}/ref.prod/infra/desc.yaml"
  local confirm_cluster=prod-a
  run provision::dispatch_destroy test.prod < /dev/null
  [ "${status}" -eq 3 ]
  assert_output --partial "is also the cluster_name of: inline.prod, ref.prod."
  _nothing_ran
}

@test "destroy guard: the plan is listed, and off a terminal --force alone is refused" {
  _assume_no_tty
  local force=1
  run provision::dispatch_destroy test.prod < /dev/null
  [ "${status}" -eq 3 ]
  assert_output --partial $'destroy deletes these resources of cluster_name \033[1mprod-a\033[0m:\n    load-balancer api-lb (11)\n    server cp-0 (42)\n'
  assert_output --partial "there is no terminal to ask for the cluster_name of 'test.prod'. Nothing was deleted. To confirm, run: lo destroy --domain test.prod -r --confirm-cluster prod-a"
  refute_output --partial "type yes to continue"
  _nothing_ran
}

# A name in the plan comes from the provider's API. The plan shows it
# through verbose::shown_names: each control character (C0, DEL, C1), each
# backslash and each bidi or zero-width character is '?', and a multibyte
# name stays. The confirmed plan that the driver gets stays as the provider
# gave it. The Go twin is TestDestroyGuardShowsEachNameOfThePlanSafely.
@test "destroy guard: the plan shows each name safely, and the confirmed plan stays as the provider gave it" {
  _assume_no_tty
  local confirm_cluster=prod-a
  PLAN='cluster\tprod-a\nserver\t70\tö-測試\nserver\t71\ta\x7fb\xc2\x85c\nserver\t72\t\\\nserver\t73\tx\xe2\x80\xaey\xe2\x80\x8bz\nserver\t74\te\x1b[31mvil\n'
  export PLAN
  run provision::dispatch_destroy test.prod < /dev/null
  assert_success
  assert_output --partial $'destroy deletes these resources of cluster_name \033[1mprod-a\033[0m:\n    server ö-測試 (70)\n    server a?b?c (71)\n    server ? (72)\n    server x?y?z (73)\n    server e?[31mvil (74)'
  refute_output --partial $'\x1b[31m'
  refute_output --partial $'\xe2\x80\xae'
  run cat "${CALLS}"
  assert_output --partial $'plan-env:cluster prod-a\nserver 70 ö-測試\nserver 71 a\x7fb\xc2\x85c\nserver 72 \\\nserver 73 x\xe2\x80\xaey\xe2\x80\x8bz\nserver 74 e\x1b[31mvil'
}

# The kind and the id of a plan line come from the provider too (a
# third-party provider can give any text), so the plan shows them through
# verbose::shown_names as well. A last row without a name shows an empty
# name. The confirmed plan stays as the provider gave it. The Go twin is
# TestDestroyGuardShowsEachKindAndIDSafely.
@test "destroy guard: the plan shows each kind and id safely too" {
  _assume_no_tty
  local confirm_cluster=prod-a
  PLAN='cluster\tprod-a\nser\x1b[2Kver\t7\xe2\x80\xae6\tcp-0\nnetwork\t9\n'
  export PLAN
  run provision::dispatch_destroy test.prod < /dev/null
  assert_success
  assert_output --partial $'cluster_name \033[1mprod-a\033[0m:\n    ser?[2Kver cp-0 (7?6)\n    network  (9)'
  refute_output --partial $'\x1b[2K'
  refute_output --partial $'\xe2\x80\xae'
  run cat "${CALLS}"
  assert_output --partial $'plan-env:cluster prod-a\nser\x1b[2Kver 7\xe2\x80\xae6 cp-0\nnetwork 9'
}

# bash reads a plan line with `IFS=$'\t' read -r kind id name`: the name
# keeps the tabs in it, so two tabs in a row show as two '?'. The Go twin
# reads the line the same way (TestDestroyGuardShowsANameWithTwoTabsAsBashReadsIt).
@test "destroy guard: a name with two tabs in a row shows two '?'" {
  _assume_no_tty
  local confirm_cluster=prod-a
  PLAN='cluster\tprod-a\n\tserver\t\t75\t\ta\t\tb\t\n'
  export PLAN
  run provision::dispatch_destroy test.prod < /dev/null
  assert_success
  assert_output --partial $'cluster_name \033[1mprod-a\033[0m:\n    server a??b (75)'
}

# A jq that fails stops the plan display: nothing runs.
@test "destroy guard: a plan whose names cannot be shown stops the destroy" {
  _assume_no_tty
  local confirm_cluster=prod-a
  verbose::shown_names() { return 5; }
  run provision::dispatch_destroy test.prod < /dev/null
  [ "${status}" -eq 1 ]
  assert_output --partial "could not show the names of the destroy plan of 'test.prod'. Nothing was deleted. Check that jq runs, then run lo destroy again."
  _nothing_ran
}

@test "destroy guard: a --confirm-cluster that does not match is refused" {
  _assume_no_tty
  local confirm_cluster=prod-b
  run provision::dispatch_destroy test.prod < /dev/null
  [ "${status}" -eq 3 ]
  assert_output --partial "--confirm-cluster 'prod-b' does not match the cluster_name 'prod-a' of 'test.prod'. Nothing was deleted."
  _nothing_ran
}

@test "destroy guard: the matching --confirm-cluster runs the destroy, and the yes-prompt is not asked" {
  _assume_no_tty
  local confirm_cluster=prod-a
  run provision::dispatch_destroy test.prod < /dev/null
  assert_success
  refute_output --partial "type yes to continue"
  refute_output --partial "[error]"
  run cat "${CALLS}"
  assert_output "plan:hetzner.json:${PATH_CLUSTERS}/test.prod/.kubeone
DEREGISTERED
DRIVER-DESTROY-RAN
plan-env:cluster prod-a
load-balancer 11 api-lb
server 42 cp-0"
}

@test "destroy guard: on a terminal the typed cluster_name runs the destroy, yes does not" {
  _assume_tty
  run provision::dispatch_destroy test.prod <<< "prod-a"
  assert_success
  assert_output --partial "type the cluster_name (prod-a) to delete these resources: "
  run grep -c DRIVER-DESTROY-RAN "${CALLS}"
  assert_output "1"

  : > "${CALLS}"
  run provision::dispatch_destroy test.prod <<< "yes"
  [ "${status}" -eq 3 ]
  assert_output --partial "the answer is not the cluster_name 'prod-a'. Nothing was deleted."
  _nothing_ran

  # A last line without a newline, with spaces and a CR, counts (Go twin:
  # Dispatcher.readAnswer).
  : > "${CALLS}"
  run provision::dispatch_destroy test.prod < <(printf ' prod-a\r')
  assert_success
  run grep -c DRIVER-DESTROY-RAN "${CALLS}"
  assert_output "1"
}

@test "destroy guard: a failed plan stops the destroy" {
  _assume_no_tty
  export PLAN_FAIL=1
  local confirm_cluster=prod-a
  run provision::dispatch_destroy test.prod < /dev/null
  [ "${status}" -eq 1 ]
  assert_output --partial "cannot determine cluster name for destroy"
  _nothing_ran
}

# A hook that fails leaves no plan file. A mktemp that fails stops the
# destroy before the hook runs, and says what failed.
@test "destroy guard: a failed plan leaves no plan file, and a failed mktemp stops the destroy" {
  _assume_no_tty
  local confirm_cluster=prod-a
  export TMPDIR="${BATS_TEST_TMPDIR}/tmp"
  mkdir -p "${TMPDIR}"
  export PLAN_FAIL=1
  run provision::dispatch_destroy test.prod < /dev/null
  [ "${status}" -eq 1 ]
  assert_output --partial "cannot determine cluster name for destroy"
  _nothing_ran
  run find "${TMPDIR}" -mindepth 1
  assert_output ""

  unset PLAN_FAIL
  export TMPDIR="${BATS_TEST_TMPDIR}/missing"
  : > "${CALLS}"
  run provision::dispatch_destroy test.prod < /dev/null
  [ "${status}" -eq 1 ]
  assert_output --partial "[error] could not make a temporary file for the destroy plan of 'test.prod' (mktemp failed in TMPDIR '${TMPDIR}'). Nothing was deleted. Set TMPDIR to a directory that you can write to, then run lo destroy again."
  run grep -c '^plan:' "${CALLS}"
  assert_output "0"
  _nothing_ran
}

@test "destroy guard: a plan without a cluster line is refused" {
  _assume_no_tty
  export PLAN=$'server\t42\tcp-0\n'
  local confirm_cluster=prod-a
  run provision::dispatch_destroy test.prod < /dev/null
  [ "${status}" -eq 3 ]
  assert_output --partial "the provider gave no cluster_name for 'test.prod'. Nothing was deleted."
  _nothing_ran
}

# _assert_names_refused <field> <name> [<field> <name> ...]: for each pair, a
# plan whose cluster line has <field> (as printf %b reads it) names <name>,
# and the guard refuses it (rc 3) before any message shows the name: with
# the matching --confirm-cluster, off a terminal, and on a terminal with the
# name typed. Nothing runs.
_assert_names_refused() {
  local want="the destroy plan of 'test.prod' names a cluster_name with a character that a message cannot show as it is (a control, separator, bidi or invisible character, a backslash, U+FFFD, or a byte that is not UTF-8). Nothing was deleted. Correct the cluster_name in the provider config or the destroy_plan hook of the provider, then run lo destroy again."
  local name confirm_cluster
  while (( $# )); do
    PLAN="cluster\t${1}\nserver\t42\tcp-0\n"
    export PLAN
    name="${2}"
    shift 2

    _assume_no_tty
    confirm_cluster="${name}"
    : > "${CALLS}"
    run provision::dispatch_destroy test.prod < /dev/null
    [ "${status}" -eq 3 ]
    assert_output --partial "${want}"
    refute_output --partial "${name}"
    refute_output --partial "destroy deletes these resources"
    _nothing_ran

    confirm_cluster=""
    : > "${CALLS}"
    run provision::dispatch_destroy test.prod < /dev/null
    [ "${status}" -eq 3 ]
    assert_output --partial "${want}"
    refute_output --partial "${name}"
    refute_output --partial "there is no terminal"
    _nothing_ran

    _assume_tty
    : > "${CALLS}"
    run provision::dispatch_destroy test.prod <<< "${name}"
    [ "${status}" -eq 3 ]
    assert_output --partial "${want}"
    refute_output --partial "${name}"
    refute_output --partial "type the cluster_name"
    _nothing_ran
  done
}

# The cluster_name is shown in the guard's messages and typed as the
# answer, so a shown form must be the name itself. A name with a code point
# of the jq def unshown is refused before any message shows it. The Go twin
# is TestDestroyGuardRefusesAClusterNameThatCannotBeShown.
@test "destroy guard: a cluster_name with a character that cannot be shown is refused before it is shown" {
  # <the cluster field of the plan line, as printf %b reads it> <the name>
  _assert_names_refused \
    'prod\x1b[2J-a'         $'prod\e[2J-a' \
    'prod\xe2\x80\xae-a'    $'prod\xe2\x80\xae-a' \
    'prod\xe2\x80\x8b-a'    $'prod\xe2\x80\x8b-a' \
    'prod\t\t-a'            $'prod\t-a' \
    'prod-a\r'              $'prod-a\r' \
    'prod\xc2\x85-a'        $'prod\xc2\x85-a' \
    'prod\xf3\xa0\x81\x81a' $'prod\xf3\xa0\x81\x81a'
}

# A backslash: a backslash sequence ("\e[2J") must not reach the terminal
# as an ESC on any print path. The Go twin is
# TestDestroyGuardRefusesAClusterNameWithABackslash.
@test "destroy guard: a cluster_name with a backslash is refused" {
  _assert_names_refused \
    'prod\\e[2J-a' 'prod\e[2J-a' \
    'a\\b'         'a\b' \
    'prod\\'       'prod\'
}

# A byte that is not UTF-8: jq reads each such sequence as U+FFFD, and the
# guard refuses U+FFFD. The Go twin is
# TestDestroyGuardRefusesAClusterNameThatIsNotUTF8.
@test "destroy guard: a cluster_name that is not UTF-8 is refused" {
  _assert_names_refused \
    'prod\xff-a'             $'prod\xff-a' \
    'prod\xe2\x80-a'         $'prod\xe2\x80-a' \
    'prod\xc0\x80-a'         $'prod\xc0\x80-a' \
    'prod\xed\xa0\x80-a'     $'prod\xed\xa0\x80-a' \
    'prod\xf4\x90\x80\x80-a' $'prod\xf4\x90\x80\x80-a' \
    'prod\xf0\x9f\x98-a'     $'prod\xf0\x9f\x98-a'
}

# U+FFFD itself (the UTF-8 bytes EF BF BD): jq cannot tell it from a byte
# that is not UTF-8, so both twins refuse it. The Go twin is
# TestDestroyGuardRefusesAClusterNameWithUFFFD.
@test "destroy guard: a cluster_name with U+FFFD is refused" {
  _assert_names_refused \
    'prod\xef\xbf\xbd-a' $'prod\xef\xbf\xbd-a' \
    '\xef\xbf\xbd'       $'\xef\xbf\xbd'
}

# _refute_esc: the output holds no ESC byte besides the fixed colour codes
# of the guard header (bold yellow, dim, bold, reset), which go on the
# header line only. The same codes on any other line stay, so a value that
# becomes one of them fails the check.
_refute_esc() {
  local line
  while IFS= read -r line; do
    if [[ "${line}" == *"destroy deletes these resources of cluster_name"* ]]; then
      line="${line//$'\e[1;33m'/}"
      line="${line//$'\e[0m'/}"
      line="${line//$'\e[2m'/}"
      line="${line//$'\e[1m'/}"
    fi
    [[ "${line}" != *$'\e'* ]] || { printf 'an ESC byte in the output line:\n%q\n' "${line}" >&2; return 1; }
  done <<< "${output}"
}

# The messages that carry the cluster_name or the --confirm-cluster value
# print with printf '%s': a --confirm-cluster value with the text "\e[2J"
# is shown as text. The guard does not show the
# typed answer: a typed "\e[2J" gives the wrong-answer error, and neither the
# text nor an ESC byte (besides the colour codes of the header) is in the
# output. The Go twin is TestDestroyGuardShowsABackslashSequenceAsText.
@test "destroy guard: a backslash sequence in --confirm-cluster or in the answer stays text" {
  _assume_no_tty
  local confirm_cluster='\e[2J'
  run provision::dispatch_destroy test.prod < /dev/null
  [ "${status}" -eq 3 ]
  assert_output --partial "[error] --confirm-cluster '\e[2J' does not match the cluster_name 'prod-a' of 'test.prod'. Nothing was deleted."
  _refute_esc
  _nothing_ran

  _assume_tty
  confirm_cluster=""
  : > "${CALLS}"
  run provision::dispatch_destroy test.prod <<< '\e[2J'
  [ "${status}" -eq 3 ]
  assert_output --partial "[error] the answer is not the cluster_name 'prod-a'. Nothing was deleted."
  _refute_esc
  refute_output --partial '\e[2J'
  _nothing_ran
}

# A jq that fails stops the check of the cluster_name: nothing runs.
@test "destroy guard: a cluster_name that jq cannot check stops the destroy" {
  _assume_no_tty
  local confirm_cluster=prod-a
  jq() { [[ "${*}" != *'any(unshown'* ]] || return 5; command jq "${@}"; }
  run provision::dispatch_destroy test.prod < /dev/null
  [ "${status}" -eq 1 ]
  assert_output --partial "could not check the cluster_name of the destroy plan of 'test.prod'. Nothing was deleted. Check that jq runs, then run lo destroy again."
  refute_output --partial "destroy deletes these resources"
  _nothing_ran
}

# A NUL byte in the plan: a command substitution drops it with only a
# warning, so the plan would change on its way to the provider ("4<NUL>2"
# would become the id 42). The guard reads the plan through a file and
# refuses it before anything is shown, also with the matching
# --confirm-cluster. The file is removed. The Go twin is
# TestDestroyGuardRefusesAPlanWithANulByte.
@test "destroy guard: a plan with a NUL byte is refused, and nothing is deleted" {
  _assume_no_tty
  local confirm_cluster=prod-a plan
  export TMPDIR="${BATS_TEST_TMPDIR}/tmp"
  mkdir -p "${TMPDIR}"
  for plan in \
    'cluster\tprod-a\nserver\t4\x002\tcp-0\n' \
    'cluster\tprod-a\nserver\t42\tcp\x00-0\n' \
    'cluster\tprod\x00-a\nserver\t42\tcp-0\n' \
    '\x00'; do
    export PLAN="${plan}"
    : > "${CALLS}"
    run provision::dispatch_destroy test.prod < /dev/null
    [ "${status}" -eq 3 ]
    assert_output --partial "the destroy plan of 'test.prod' has a NUL byte, and the confirmed plan cannot carry it to the provider. Nothing was deleted. Correct the destroy_plan hook of the provider, then run lo destroy again."
    refute_output --partial "destroy deletes these resources"
    refute_output --partial "ignored null byte"
    _nothing_ran
    run find "${TMPDIR}" -mindepth 1
    assert_output ""
  done

  # A plan without a NUL byte runs, and its file is removed too.
  unset PLAN
  : > "${CALLS}"
  run provision::dispatch_destroy test.prod < /dev/null
  assert_success
  run grep -c DRIVER-DESTROY-RAN "${CALLS}"
  assert_output "1"
  run find "${TMPDIR}" -mindepth 1
  assert_output ""
}

@test "destroy guard: a provider without the hook keeps the yes-prompt" {
  _assume_tty
  sed -i '/^provider::destroy_plan()/,/^}/d' "${PATH_LOK8S}/providers/mock/main"
  run provision::dispatch_destroy test.prod <<< "yes"
  assert_success
  assert_output --partial "type yes to continue"
  refute_output --partial "type the cluster_name"
  run grep -c DRIVER-DESTROY-RAN "${CALLS}"
  assert_output "1"
}

# Without -r no provider is loaded and no guard runs: --confirm-cluster must
# not let the destroy run as if it were confirmed.
@test "destroy guard: --confirm-cluster without -r is refused, and nothing runs" {
  _assume_no_tty
  unset LOK8S_REMOTE
  local force=1 confirm_cluster=prod-a
  run provision::dispatch_destroy test.prod < /dev/null
  [ "${status}" -eq 1 ]
  assert_output --partial "--confirm-cluster 'prod-a' is set, but the destroy of 'test.prod' checks no cluster_name: it runs without -r (--remote), so no provider is loaded. Nothing was deleted. Add -r for a provider cluster, or remove --confirm-cluster."
  _nothing_ran

  # Without --confirm-cluster the forced destroy runs as before.
  confirm_cluster=""
  run provision::dispatch_destroy test.prod < /dev/null
  assert_success
  run grep -c DRIVER-DESTROY-RAN "${CALLS}"
  assert_output "1"
}

# The refusal of --confirm-cluster on a destroy that checks no cluster_name
# prints with printf '%s', as the guard does: a value with the text "\e[2J"
# is shown as text, with no ESC byte (Go: ui.ErrorTo in DispatchDestroy).
@test "destroy guard: a backslash sequence in --confirm-cluster stays text when no guard runs" {
  _assume_no_tty
  unset LOK8S_REMOTE
  local force=1 confirm_cluster='\e[2J'
  run provision::dispatch_destroy test.prod < /dev/null
  [ "${status}" -eq 1 ]
  assert_output --partial "[error] --confirm-cluster '\e[2J' is set, but the destroy of 'test.prod' checks no cluster_name: it runs without -r (--remote), so no provider is loaded. Nothing was deleted."
  _refute_esc
  _nothing_ran
}

@test "destroy guard: a hosted KubeOne cluster and a capi cluster get no plan, and --confirm-cluster is refused" {
  _assume_tty
  yq -i '.spec.kubehz = {"hosting": "hosted", "apiUrl": "https://api.example.com"}' "${PATH_CLUSTERS}/test.prod/cluster.lok8s.yaml"
  run provision::dispatch_destroy test.prod <<< "yes"
  assert_success
  assert_output --partial "type yes to continue"
  refute_output --partial "destroy deletes these resources"
  run grep -c '^plan:' "${CALLS}"
  assert_output "0"
  local confirm_cluster=prod-a
  run provision::dispatch_destroy test.prod < /dev/null
  [ "${status}" -eq 1 ]
  assert_output --partial "checks no cluster_name: a hosted cluster is destroyed through the kubehz API, not the provider."

  confirm_cluster=""
  _domain capi.prod prod-c
  yq -i '.kind = "Capi"' "${PATH_CLUSTERS}/capi.prod/cluster.lok8s.yaml"
  : > "${CALLS}"
  run provision::dispatch_destroy capi.prod <<< "yes"
  assert_success
  refute_output --partial "destroy deletes these resources"
  confirm_cluster=prod-c
  run provision::dispatch_destroy capi.prod < /dev/null
  [ "${status}" -eq 1 ]
  assert_output --partial "checks no cluster_name: the capi driver does not destroy through the provider."
}

# An inherited LOK8S_DESTROY_PLAN must never reach a destroy that the guard
# did not confirm (Go twin: TestDestroyGuardClearsAnInheritedPlan).
@test "destroy guard: an inherited plan is cleared on a guard-less destroy" {
  _assume_no_tty
  unset LOK8S_REMOTE
  export LOK8S_DESTROY_PLAN=$'cluster\tprod-a\nserver\t42\tcp-0'
  local force=1
  run provision::dispatch_destroy test.prod < /dev/null
  assert_success
  run grep '^plan-env:' "${CALLS}"
  assert_output "plan-env:"
}
