#!/usr/bin/env bats
# image_cache_test.bats: `lo image cache <svc>` reads a service entry as lo
# env reads it for its image swap. Both read the merged services text
# through its merge keys (<<) in the order of yaml.v2, as Tilt reads
# services.yaml (env::merge_read). A file that lo env refuses stops the
# cache in both modes, with the [error] line of lo env. These tests run the
# real yq. Go twins: internal/image/merge_test.go.

setup() {
  load "../test_helper"
  setup_tmpdir
  if ! command -v yq &>/dev/null; then
    skip "yq not available"
  fi
  export PATH_BASE="${BATS_TEST_TMPDIR}"

  import() { :; }
  export -f import
  :usage() { :; }
  export -f :usage
  # The arguments of image::cache: a service name, or --all.
  :args() {
    shift
    force=0
    all=0
    local a
    for a in "${@}"; do
      case "${a}" in
        --all) all=1 ;;
        *) service="${a}" ;;
      esac
    done
  }

  source "${_PROJECT_ROOT}/.lok8s/utils/verbose.sh"
  source "${_PROJECT_ROOT}/.lok8s/libs/env"
  source "${_PROJECT_ROOT}/.lok8s/libs/image"

  export DOMAIN_NAME="test.example"
  export LOK8S_REGISTRY_IP_CACHE="10.0.0.2"
  mkdir -p "${PATH_CLUSTERS}/test.example"
  echo "# placeholder" > "${PATH_CLUSTERS}/test.example/artifacts.yaml"
  build::artifacts() { :; }
  envsubst() { cat; }
  env::services() { cat "${BATS_TEST_TMPDIR}/merged.yaml"; }
  # The pull itself: print the arguments, run no docker.
  image::_cache_one() { printf 'cache_one %s\n' "${*}"; }
}

teardown() {
  teardown_tmpdir
}

# _cache_merge_fixture is the text of cacheMergeFixture in
# internal/image/merge_test.go. In each merge list, yaml.v2 reads the first
# map that has the key, and yq reads the last one: hidden has no pin for
# Tilt, pinned has one, own takes its registry from r1, and registry takes
# g1 (parallel 1, where g2 has the text many).
_cache_merge_fixture() {
  cat <<'YAML'
x-e: &e {image: ""}
x-p: &p {image: pin.example/app:1}
x-r1: &r1 {registry: {endpoint: one.example, branch: b1, tag: t1}}
x-r2: &r2 {registry: {endpoint: two.example, branch: b2, tag: t2}}
x-g1: &g1 {endpoint: g1.example, branch: gb1, tag: gt1, parallel: 1}
x-g2: &g2 {endpoint: g2.example, branch: gb2, tag: gt2, parallel: many}
registry: {<<: [*g1, *g2]}
defaults: {build: false}
services:
  hidden: {<<: [*e, *p]}
  pinned: {<<: [*p, *e]}
  own: {<<: [*r1, *r2]}
YAML
}

# lo env queues a ref for hidden and own, and writes the pin of pinned. The
# cache pulls the same ref for a service as lo env queues for it, refuses
# the pin of pinned, and reads registry.parallel as 1 for --all. It prints
# no warning of yq about the merge keys. Go twin:
# TestCacheReadsAServiceEntryAsLoEnv.
@test "image::cache reads a service entry through its merge keys as lo env does" {
  local queue="${PATH_CLUSTERS}/test.example/artifacts/.cache-queue"
  _cache_merge_fixture > "${BATS_TEST_TMPDIR}/merged.yaml"

  run env::kustomization --no-build
  assert_success
  assert_equal "$(cat "${queue}")" "$(printf '%s\t%s\t%s\t%s\n' \
    hidden g1.example/gb1/hidden:gt1 gb1 gt1 \
    own one.example/b1/own:t1 b1 t1)"

  local svc ref branch tag
  while IFS=$'\t' read -r svc ref branch tag; do
    run image::cache "${svc}"
    assert_success
    assert_output "cache_one ${svc} ${ref} ${branch} ${tag} 10.0.0.2 0 test.example"
  done < "${queue}"

  run image::cache pinned
  assert_failure
  assert_output --partial "[error] service 'pinned' has an explicit 'image:' pin"

  run image::cache --all
  assert_success
  assert_line "cache_one hidden g1.example/gb1/hidden:gt1 gb1 gt1 10.0.0.2 0 test.example"
  assert_line "cache_one own one.example/b1/own:t1 b1 t1 10.0.0.2 0 test.example"
  refute_output --partial "yaml-fix-merge-anchor-to-spec"
}

# registry.parallel comes through its merge keys too. The first map of
# the merge list wins, so the cache stops on the text many, as Tilt does,
# for a service and for --all. yq alone reads 2. Go twin:
# TestCacheReadsRegistryParallelThroughItsMergeKeys.
@test "image::cache reads registry.parallel through its merge keys" {
  local mode
  printf '%s\n' 'registry: {<<: [{parallel: many}, {parallel: 2}]}' 'services:' '  app: {}' > "${BATS_TEST_TMPDIR}/merged.yaml"
  for mode in app --all; do
    run image::cache "${mode}"
    assert_failure
    assert_output "[error] registry.parallel must be a non-negative integer, got: many"
  done
}

# The merge keys that lo env refuses stop the cache with the same line, for
# a service and for --all, before any pull. Go twin:
# TestCacheStopsOnTheMergeKeysThatLoEnvRefuses.
@test "image::cache stops on the merge keys that lo env refuses, in both modes" {
  local -a texts=(
    $'services:\n  app: {<<: 1}'
    $'k: &k\n  <<: *k\nservices:\n  app: {}'
    $'services:\n  app: {<<: [&a {image: a.example/x:1}, {build: false}]}'
  )
  local -a want=(
    "[error] cannot read the merged services config: a merge key (<<) has a value that is not a map, an alias of a map or a list of maps. Correct the merge key."
    "[error] cannot read the merged services config: the merge keys (<<) form a cycle. Remove the cycle."
    "[error] cannot read the merged services config: a merge list (<<: [...]) defines the anchor &a, and lo does not read an anchor in a merge list. Define the anchor outside the merge list."
  )
  local i mode
  for i in 0 1 2; do
    printf '%s\n' "${texts[i]}" > "${BATS_TEST_TMPDIR}/merged.yaml"
    for mode in app --all; do
      run image::cache "${mode}"
      assert_failure
      assert_output "${want[i]}"
    done
  done
}

# A merged text that yq cannot parse skips the checks, as in lo env.
# envsubst can make such a text after the yq merge: `tag: $X` with X='a: b'
# gives `tag: a: b`. lo runs with set -e, so the first read of the text
# (registry.parallel) ends the bash, with the parse error of yq, before any
# pull. The binary stops on that text with the line of lo env (a Go-only
# row of the deviations catalogue in docs/reference/go-migration.md).
@test "image::cache stops at its first read of a merged text that yq cannot parse" {
  command -v envsubst &>/dev/null || skip "envsubst not available"
  # The real env::services and envsubst: the yq merge, then envsubst.
  source "${_PROJECT_ROOT}/.lok8s/libs/env"
  unset -f envsubst
  printf '%s\n' 'registry:' '  tag: $LOK8S_TEST_TAG' 'services:' '  app: {}' > "${BATS_TEST_TMPDIR}/services.yaml"
  export LOK8S_TEST_TAG='a: b'
  local rc mode
  for mode in app --all; do
    set +e
    ( set -e; image::cache "${mode}"; echo "went on" ) > "${BATS_TEST_TMPDIR}/out" 2>&1
    rc=$?
    set -e
    [ "${rc}" -ne 0 ] || { cat "${BATS_TEST_TMPDIR}/out"; return 1; }
    grep -qF 'mapping values are not allowed' "${BATS_TEST_TMPDIR}/out" || { cat "${BATS_TEST_TMPDIR}/out"; return 1; }
    ! grep -qE 'cache_one|went on|cannot read the merged services config' "${BATS_TEST_TMPDIR}/out" || { cat "${BATS_TEST_TMPDIR}/out"; return 1; }
  done
}
