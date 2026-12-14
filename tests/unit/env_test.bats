#!/usr/bin/env bats
# env_test.bats — unit tests for .lok8s/libs/env

setup() {
  load "../test_helper"
  setup_tmpdir

  export PATH_BASE="${BATS_TEST_TMPDIR}"

  # Stub import and argsh builtins
  import() { :; }
  export -f import
  :usage() { :; }
  export -f :usage
  :args() { shift; }
  export -f :args

  source "${_PROJECT_ROOT}/.lok8s/utils/verbose.sh"
  source "${_PROJECT_ROOT}/.lok8s/libs/env"

  # Copy base services fixture
  cp "${FIXTURES_DIR}/services.yaml" "${BATS_TEST_TMPDIR}/services.yaml"
}

teardown() {
  teardown_tmpdir
}

# --- env::services ---

@test "env::services reads base services.yaml" {
  # Mock yq and envsubst
  yq() {
    if [[ "$1" == "eval-all" ]]; then
      cat
    else
      cat
    fi
  }
  export -f yq

  envsubst() { cat; }
  export -f envsubst

  run env::services
  assert_success
  assert_output --partial "registry:"
  assert_output --partial "services:"
}

@test "env::services merges config-specific override" {
  cp "${FIXTURES_DIR}/services.local.yaml" "${BATS_TEST_TMPDIR}/services.local.yaml"
  export LOK8S_SERVICE_CONFIG="local"

  yq() {
    if [[ "$1" == "eval-all" ]]; then
      cat
    else
      cat
    fi
  }
  export -f yq

  envsubst() { cat; }
  export -f envsubst

  run env::services
  assert_success
  # Should include both base and override content
  assert_output --partial "services:"
  assert_output --partial "---"
}

@test "env::services falls back to services.base.yaml" {
  rm -f "${BATS_TEST_TMPDIR}/services.yaml"
  cp "${FIXTURES_DIR}/services.yaml" "${BATS_TEST_TMPDIR}/services.base.yaml"

  yq() {
    if [[ "$1" == "eval-all" ]]; then
      cat
    else
      cat
    fi
  }
  export -f yq

  envsubst() { cat; }
  export -f envsubst

  run env::services
  assert_success
  assert_output --partial "services:"
}

@test "env::services returns empty config when no services file exists" {
  # env::services treats absent services.yaml as a valid "no services"
  # state — returns {} and exits 0. Projects without services (pure
  # infra clusters) need this path.
  rm -f "${BATS_TEST_TMPDIR}/services.yaml"
  rm -f "${BATS_TEST_TMPDIR}/services.base.yaml"

  run env::services
  assert_success
  assert_output --partial "{}"
}

@test "env::services merges services.default.yaml if present" {
  cat > "${BATS_TEST_TMPDIR}/services.default.yaml" <<'YAML'
services:
  default-svc:
    enabled: true
    build: false
YAML

  yq() {
    if [[ "$1" == "eval-all" ]]; then
      cat
    else
      cat
    fi
  }
  export -f yq

  envsubst() { cat; }
  export -f envsubst

  run env::services
  assert_success
  # Output should contain the separator and default content
  assert_output --partial "---"
}

# --- env::kustomization ---

@test "env::kustomization writes to .lok8s/<domain>/artifacts/kustomization.yaml" {
  # Mock all dependencies
  build::artifacts() { :; }
  export -f build::artifacts

  # Real yq is required — the function builds structured queries at runtime
  # that are hard to enumerate in a stub. If the host doesn't have yq,
  # the test simply skips.
  if ! command -v yq &>/dev/null; then
    skip "yq not available"
  fi

  export DOMAIN_NAME="test.example"

  # Seed the single domain artifact so env::kustomization references it.
  mkdir -p "${BATS_TEST_TMPDIR}/clusters/test.example"
  echo "# placeholder" > "${BATS_TEST_TMPDIR}/clusters/test.example/artifacts.yaml"

  # Merged services env: one service builds locally, one uses registry, one
  # pins an explicit image.
  env::services() {
    cat <<'YAML'
registry:
  endpoint: ghcr.io/myorg
  branch: test-project
  tag: latest
  prefix: lok8s.local
defaults:
  build: false
services:
  api:
    build: true
  worker:
    build: false
  pinned:
    image: ghcr.io/external/pinned:v1.2.3
YAML
  }
  export -f env::services

  envsubst() { cat; }
  export -f envsubst

  env::kustomization --no-build

  local out="${BATS_TEST_TMPDIR}/clusters/test.example/artifacts/kustomization.yaml"
  [ -f "${out}" ] || { echo "expected output at ${out}"; return 1; }

  run cat "${out}"
  assert_output --partial "apiVersion: kustomize.config.k8s.io/v1beta1"
  assert_output --partial "kind: Kustomization"
  # single domain artifact referenced as the sole resource (one level up)
  assert_output --partial "../artifacts.yaml"

  # worker: build=false → registry swap goes through the on-cluster
  # cache (lok8s.cache), not directly to the remote registry. The
  # remote ref is queued for `lo image cache` to pre-populate.
  assert_output --partial "name: lok8s.local/worker"
  assert_output --partial "newName: lok8s.cache/test-project/worker"
  assert_output --partial 'newTag: "latest"'

  # pinned: explicit image bypasses the cache
  assert_output --partial "name: lok8s.local/pinned"
  assert_output --partial "newName: ghcr.io/external/pinned"
  assert_output --partial 'newTag: "v1.2.3"'

  # api: build=true → must NOT appear (it builds locally, canonical ref is correct)
  refute_output --partial "name: lok8s.local/api"
}

@test "env::kustomization emits empty images block when no swaps needed" {
  build::artifacts() { :; }
  export -f build::artifacts

  if ! command -v yq &>/dev/null; then
    skip "yq not available"
  fi

  export DOMAIN_NAME="lok8s.dev"

  mkdir -p "${BATS_TEST_TMPDIR}/clusters/lok8s.dev"
  echo "# placeholder" > "${BATS_TEST_TMPDIR}/clusters/lok8s.dev/artifacts.yaml"

  # All services build locally — no swaps should be emitted
  env::services() {
    cat <<'YAML'
registry:
  endpoint: ghcr.io/myorg
  branch: test-project
  tag: latest
  prefix: lok8s.local
defaults:
  build: true
services:
  api: {}
  web: {}
YAML
  }
  export -f env::services

  envsubst() { cat; }
  export -f envsubst

  env::kustomization --no-build

  local out="${BATS_TEST_TMPDIR}/clusters/lok8s.dev/artifacts/kustomization.yaml"
  [ -f "${out}" ] || { echo "expected output at ${out}"; return 1; }

  run cat "${out}"
  assert_output --partial "resources:"
  assert_output --partial "../artifacts.yaml"
  refute_output --partial "name: lok8s.local"
}

# _images_setup <merged>: env::kustomization reads <merged> as the merged
# services config, with one domain artifact.
_images_setup() {
  local merged="${1}"
  build::artifacts() { :; }
  export -f build::artifacts
  if ! command -v yq &>/dev/null; then
    skip "yq not available"
  fi
  export DOMAIN_NAME="test.example"
  mkdir -p "${BATS_TEST_TMPDIR}/clusters/test.example"
  echo "# placeholder" > "${BATS_TEST_TMPDIR}/clusters/test.example/artifacts.yaml"
  printf '%s\n' "${merged}" > "${BATS_TEST_TMPDIR}/merged.yaml"
  env::services() { cat "${BATS_TEST_TMPDIR}/merged.yaml"; }
  export -f env::services
  envsubst() { cat; }
  export -f envsubst
}

# lo env reads enabled and build as Tilt does: Starlark truthiness of the
# YAML 1.1 decode for enabled (_SPEC_YAML11_FALSY), a boolean of YAML 1.1 for
# build (_SPEC_YAML11_BOOL). The rows are the text of enabledBuildFixture
# (internal/env/env_test.go). defaults.build is Off, so each service that
# runs and does not build gets an image swap.
@test "env::kustomization reads enabled and build as Tilt does" {
  _images_setup "$(cat <<'YAML'
registry:
  endpoint: r.example
  branch: b
  tag: t
defaults:
  build: Off
services:
  run-absent: {}
  run-true: {enabled: true}
  run-yes: {enabled: yes}
  run-quoted-false: {enabled: "false"}
  run-str-zero: {enabled: !!str 0}
  run-one: {enabled: 1}
  run-text: {enabled: x}
  run-list: {enabled: [x]}
  run-map: {enabled: &m {a: 1}}
  run-alias-map: {enabled: *m}
  run-bang-zero: {enabled: ! 0}
  run-bang-false: {enabled: ! false}
  skip-false: {enabled: &f false}
  skip-no: {enabled: no}
  skip-off: {enabled: Off}
  skip-null: {enabled: ~}
  skip-empty:
    enabled:
  skip-zero: {enabled: 0}
  skip-zero-float: {enabled: 0.0}
  skip-zero-hex: {enabled: 0x0}
  skip-zero-underscore: {enabled: 0_0}
  skip-zero-dot: {enabled: .0_0}
  skip-quoted-empty: {enabled: ""}
  skip-list: {enabled: &el []}
  skip-map: {enabled: {}}
  skip-int-tag: {enabled: !!int "0"}
  skip-alias: {enabled: *f}
  skip-alias-list: {enabled: *el}
  skip-n: &skip {enabled: n}
  skip-entry-alias: *skip
  skip-bang-empty: {enabled: ! ""}
  skip-bang-none:
    enabled: !
  build-yes: {build: yes}
  build-on: {build: On}
  build-bool-tag: {build: !!bool "yes"}
  build-y: {build: &y Y}
  build-alias: {build: *y}
  swap-build-no: {build: no}
  swap-build-quoted: {build: "true"}
  swap-build-maybe: {build: maybe}
  swap-build-bang: {build: ! true}
YAML
)"

  env::kustomization --no-build

  local out="${BATS_TEST_TMPDIR}/clusters/test.example/artifacts/kustomization.yaml" svc
  for svc in run-absent run-true run-yes run-quoted-false run-str-zero run-one run-text run-list run-map run-alias-map run-bang-zero run-bang-false swap-build-no swap-build-quoted swap-build-maybe swap-build-bang; do
    grep -qxF "  - name: lok8s.local/${svc}" "${out}" || { echo "no image swap of ${svc}"; cat "${out}"; return 1; }
  done
  for svc in skip-false skip-no skip-off skip-null skip-empty skip-zero skip-zero-float skip-zero-hex skip-zero-underscore skip-zero-dot skip-quoted-empty skip-list skip-map skip-int-tag skip-alias skip-alias-list skip-n skip-entry-alias skip-bang-empty skip-bang-none build-yes build-on build-bool-tag build-y build-alias; do
    ! grep -qxF "  - name: lok8s.local/${svc}" "${out}" || { echo "an image swap of ${svc}"; cat "${out}"; return 1; }
  done
}

# defaults.build is a boolean of YAML 1.1 too: yes builds each service that
# has no build of its own. Go twin: TestKustomizationReadsDefaultsBuildAsTilt.
@test "env::kustomization reads defaults.build as Tilt does" {
  _images_setup "$(cat <<'YAML'
registry:
  endpoint: r.example
  branch: b
  tag: t
defaults:
  build: yes
services:
  built: {}
  swapped: {build: n}
YAML
)"

  env::kustomization --no-build

  run cat "${BATS_TEST_TMPDIR}/clusters/test.example/artifacts/kustomization.yaml"
  assert_output --partial "  - name: lok8s.local/swapped"
  refute_output --partial "lok8s.local/built"
}

# --- env::generate_patches ---

# _patches_setup <services-yaml>: env::services answers <services-yaml>; the
# domain artifact holds two objects of `web` and one of `api`.
_patches_setup() {
  build::artifacts() { :; }
  export -f build::artifacts
  if ! command -v yq &>/dev/null; then
    skip "yq not available"
  fi
  export DOMAIN_NAME="test.example"
  mkdir -p "${BATS_TEST_TMPDIR}/clusters/test.example"
  cat > "${BATS_TEST_TMPDIR}/clusters/test.example/artifacts.yaml" <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web.app
  namespace: ns1
  labels:
    lok8s.dev/name: web
---
apiVersion: v1
kind: Service
metadata:
  name: web
  labels:
    lok8s.dev/name: web
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: api
  labels:
    lok8s.dev/name: api
YAML
  printf '%s\n' "${1}" > "${BATS_TEST_TMPDIR}/services.merged.yaml"
  env::services() { cat "${BATS_TEST_TMPDIR}/services.merged.yaml"; }
  export -f env::services
  envsubst() { cat; }
  export -f envsubst
}

@test "env::kustomization emits a service's patches, label-scoped with dots escaped" {
  _patches_setup "$(cat <<'YAML'
services:
  web:
    patches:
      - target: {name: web.app, kind: Deployment, group: apps}
        patch: |
          - op: add
            path: /metadata/annotations
            value: {patched: "yes"}
  api:
    enabled: false
    patches:
      - target: {kind: Deployment, name: not-checked}
        patch: x
YAML
)"

  env::kustomization --no-build

  run cat "${BATS_TEST_TMPDIR}/clusters/test.example/artifacts/kustomization.yaml"
  assert_success
  assert_output --partial "$(cat <<'YAML'
patches:
  - target:
      group: 'apps'
      kind: 'Deployment'
      name: 'web\.app'
      labelSelector: 'lok8s.dev/name=web'
    patch: |2-
      - op: add
        path: /metadata/annotations
        value: {patched: "yes"}
YAML
)"
  refute_output --partial "not-checked"
}

# A service that the Tiltfile skips gets no patches, with enabled read as
# Tilt reads it (env::_disabled): `no` and 0 skip the service, so their
# patches are not checked, and the quoted "false" is text, so the service
# runs and gets its patch. Go twin: TestKustomizationPatchesReadEnabledAsTilt.
@test "env::kustomization emits no patches of a service that Tilt skips" {
  _patches_setup "$(cat <<'YAML'
services:
  web:
    enabled: "false"
    patches:
      - target: {name: web.app, kind: Deployment, group: apps}
        patch: |
          - op: add
            path: /metadata/annotations
            value: {patched: "yes"}
  api:
    enabled: no
    patches:
      - target: {kind: Deployment, name: not-checked}
        patch: x
  db:
    enabled: 0
    patches:
      - target: {kind: Deployment, name: not-checked}
        patch: x
YAML
)"

  env::kustomization --no-build

  run cat "${BATS_TEST_TMPDIR}/clusters/test.example/artifacts/kustomization.yaml"
  assert_success
  assert_output --partial "$(printf '%s\n%s' "      name: 'web\\.app'" "      labelSelector: 'lok8s.dev/name=web'")"
  refute_output --partial "not-checked"
}

# Tilt reads a services block that is an alias as the map that it names,
# and it stops on a list with entries (env::merge_read). yq keys fails on
# an alias, and gives the indexes of a list. These tests run the real yq.
# Go twins: TestKustomizationReadsAnAliasServicesBlock and
# TestKustomizationStopsOnAListBeforeAnyPatch
# (internal/env/patches_test.go).
@test "env::kustomization reads a services block that is an alias" {
  _patches_setup "$(cat <<'YAML'
registry:
  endpoint: r.example
defaults:
  build: false
metadata:
  s: &s
    web:
      patches:
        - target: {name: web.app, kind: Deployment, group: apps}
          patch: |
            - op: add
              path: /metadata/annotations
              value: {patched: "yes"}
    api: {}
services: *s
YAML
)"

  env::kustomization --no-build

  run cat "${BATS_TEST_TMPDIR}/clusters/test.example/artifacts/kustomization.yaml"
  assert_success
  assert_output --partial "  - name: lok8s.local/web"
  assert_output --partial "  - name: lok8s.local/api"
  assert_output --partial "      labelSelector: 'lok8s.dev/name=web'"
}

@test "env::kustomization stops on a services list before any patch" {
  _patches_setup "$(cat <<'YAML'
registry:
  endpoint: r.example
defaults:
  build: false
services:
  - web: {}
YAML
)"

  run env::kustomization --no-build
  assert_failure
  assert_output "[error] cannot read the merged services config: the services block is a list, and Tilt reads it as a map. Write each service as a key of the services map."
  [[ ! -e "${BATS_TEST_TMPDIR}/clusters/test.example/artifacts/kustomization.yaml" ]]
}

# Tilt reads services.yaml with yaml.v2: a key after << wins, a key before <<
# loses, the first map of a merge list wins, a merge in a merged map counts,
# an inline merge map counts, and a quoted "<<" is a plain key. lo env reads
# the merge keys of registry, defaults and each entry in that order
# (spec::merge_order), and prints no warning of yq about them. These tests
# run the real yq. Go twins: internal/env/merge_test.go.
_merge_fixture() {
  cat <<'YAML'
metadata:
  reg: &reg {endpoint: r.example, branch: main, tag: t1}
  def: &def {build: false}
  off: &off {enabled: false, image: off.example/app:0}
  p1: &p1 {image: one.example/app:1}
  p2: &p2 {image: two.example/app:2}
  n: &n {<<: *p2, enabled: true}
registry: {<<: *reg}
defaults: {<<: *def}
services:
  after: {<<: *off, enabled: true}
  before: {enabled: true, <<: *off}
  list: {<<: [*p1, *p2]}
  nested: {<<: *n}
  inline: {<<: {image: in.example/app:3}}
  inlist: {<<: [{image: il.example/app:4}, *p2]}
  quoted: {"<<": *p1}
  bang: {<<: *off, enabled: ! 0}
YAML
}

# _doubling_chain <n>: a<n> merges a<n-1> twice, down to a0: 2^(n+1)-1 map
# reads for yq, which reads a merged map again for each merge key.
_doubling_chain() {
  local i
  echo "a0: &a0 {x: 1}"
  for (( i = 1; i <= ${1}; i++ )); do
    echo "a${i}: &a${i} {<<: [*a$(( i - 1 )), *a$(( i - 1 ))]}"
  done
  echo "services:"
  echo "  app: {<<: *a${1}}"
}

@test "env::kustomization reads merge keys as Tilt does" {
  _images_setup "$(_merge_fixture)"

  run env::kustomization --no-build
  assert_success
  refute_output --partial "yaml-fix-merge-anchor-to-spec"

  run cat "${BATS_TEST_TMPDIR}/clusters/test.example/artifacts/kustomization.yaml"
  assert_success
  local row svc name tag
  for row in "after off.example/app 0" "list one.example/app 1" "nested two.example/app 2" \
    "inline in.example/app 3" "inlist il.example/app 4" "quoted lok8s.cache/main/quoted t1" \
    "bang off.example/app 0"; do
    read -r svc name tag <<< "${row}"
    assert_output --partial "$(printf '  - name: lok8s.local/%s\n    newName: %s\n    newTag: "%s"' "${svc}" "${name}" "${tag}")"
  done
  refute_output --partial "lok8s.local/before"

  run cat "${BATS_TEST_TMPDIR}/clusters/test.example/artifacts/.cache-queue"
  assert_output "$(printf 'quoted\tr.example/main/quoted:t1\tmain\tt1')"
}

# _alias_fixture: the text of aliasFixture in internal/env/alias_test.go.
# Each value at the end of a read path is an alias (*name), except the
# list of the tag of maps.
_alias_fixture() {
  cat <<'YAML'
metadata:
  pre: &pre px.local
  end: &end r.example
  br: &br b1
  tag: &tag t1
  par: &par 3
  pin: &pin pin.example/web:2
  none: &none ""
  own: &own o.example
  map: &map {a: 1}
  nul: &nul ~
registry: {prefix: *pre, endpoint: *end, branch: *br, tag: *tag, parallel: *par}
defaults: {build: false}
services:
  web: {image: *pin}
  api: {image: *none}
  own: {registry: {endpoint: *own, tag: *br}}
  maps: {registry: {endpoint: *map, branch: *nul, tag: [x]}}
YAML
}

# An alias at the end of a read path reads as the value that it names, as
# Tilt reads it (env::read_text): yq -r prints the alias itself as *name.
# The prefix, the global registry, the pin of web, the empty pin of api
# (no pin) and the registry of own come from aliases. A map or a list in a
# text field, also an alias of one, and an alias of a null give the
# default: maps takes the global registry. Go twin:
# TestKustomizationReadsAnAliasAsItsValue.
@test "env::kustomization reads an alias as the value that it names" {
  _images_setup "$(_alias_fixture)"

  run env::kustomization --no-build
  assert_success

  run cat "${BATS_TEST_TMPDIR}/clusters/test.example/artifacts/kustomization.yaml"
  assert_success
  local row svc name tag
  for row in "web pin.example/web 2" "api lok8s.cache/b1/api t1" "own lok8s.cache/b1/own b1" \
    "maps lok8s.cache/b1/maps t1"; do
    read -r svc name tag <<< "${row}"
    assert_output --partial "$(printf '  - name: px.local/%s\n    newName: %s\n    newTag: "%s"' "${svc}" "${name}" "${tag}")"
  done

  run cat "${BATS_TEST_TMPDIR}/clusters/test.example/artifacts/.cache-queue"
  assert_output "$(printf '%s\t%s\t%s\t%s\n' api r.example/b1/api:t1 b1 t1 \
    own o.example/b1/own:b1 b1 b1 maps r.example/b1/maps:t1 b1 t1)"
}

# _text_fixture: the text of textFixture in internal/env/text_test.go and
# of _cache_text_fixture in tests/unit/image_cache_test.bats. Each text
# field of web and api holds a boolean false (False, FALSE, !!bool no) or
# a block that ends with line breaks.
_text_fixture() {
  cat <<'YAML'
registry:
  prefix: False
  endpoint: |
    r.example
  branch: b1
  tag: t1
defaults: {build: false}
services:
  web: {image: False}
  api:
    registry:
      endpoint: |+
        e.example

      branch: FALSE
      tag: !!bool no
YAML
}

# lo env reads each text as the binary reads it (env.ReadText): the // of
# yq gives the default for a boolean false, and $(...) drops the line
# breaks at the end of a block. So the prefix is lok8s.local, web has no
# pin, api takes the branch and the tag of the registry, and each queue
# line is one line. Go twin: TestKustomizationReadsATextAsTheBashDoes.
@test "env::kustomization reads a false text as missing and drops the line breaks at its end" {
  _images_setup "$(_text_fixture)"

  run env::kustomization --no-build
  assert_success

  run cat "${BATS_TEST_TMPDIR}/clusters/test.example/artifacts/kustomization.yaml"
  assert_success
  local svc
  for svc in web api; do
    assert_output --partial "$(printf '  - name: lok8s.local/%s\n    newName: lok8s.cache/b1/%s\n    newTag: "t1"' "${svc}" "${svc}")"
  done
  refute_output --partial "alse"
  refute_output --partial "ALSE"

  run cat "${BATS_TEST_TMPDIR}/clusters/test.example/artifacts/.cache-queue"
  assert_output "$(printf '%s\t%s\t%s\t%s\n' web r.example/b1/web:t1 b1 t1 api e.example/b1/api:t1 b1 t1)"
}

# The $(...) around env::read_text drops only the line breaks at the end of
# a text: a space at either end and a carriage return stay, as in the
# binary. Go twin: the space and carriage return cases of TestReadText.
@test "env::read_text keeps a space at either end and a carriage return" {
  if ! command -v yq &>/dev/null; then
    skip "yq not available"
  fi
  local row src want got n=0
  local -a rows=(
    'v: "r.example "@@r.example '
    'v: " r.example"@@ r.example'
    $'v: |\n  r.example  @@r.example  '
    'v: "r.example\r"@@'$'r.example\r'
    'v: "r.example\r\n"@@'$'r.example\r'
  )
  for row in "${rows[@]}"; do
    src="${row%%@@*}"
    want="${row#*@@}"
    got="$(env::read_text "${src}" '.v' def)"
    [ "${got}" = "${want}" ] || { printf 'text %q: got %q, want %q\n' "${src}" "${got}" "${want}"; return 1; }
    n=$(( n + 1 ))
  done
  [ "${n}" -eq 5 ]
}

@test "env::kustomization keeps a warning of lo and drops the merge warning of yq" {
  _images_setup "$(cat <<'YAML'
registry:
  endpoint: ""
metadata:
  b: &b {build: false}
services:
  web: {<<: *b}
YAML
)"

  run env::kustomization --no-build
  assert_success
  assert_output --partial "warn: service 'web' has build:false but no registry.endpoint configured"
  refute_output --partial "yaml-fix-merge-anchor-to-spec"
}

@test "env::kustomization stops on merge keys that Tilt refuses or that cost too many reads" {
  local -a texts=(
    $'services:\n  app: {<<: 1}'
    $'l: &l [{x: 1}]\nservices:\n  app: {<<: *l}'
    $'k: &k\n  <<: *k\nservices:\n  app: {}'
    "$(_doubling_chain 13)"
  )
  local -a want=(
    "[error] cannot read the merged services config: a merge key (<<) has a value that is not a map, an alias of a map or a list of maps. Correct the merge key."
    "[error] cannot read the merged services config: a merge key (<<) has a value that is not a map, an alias of a map or a list of maps. Correct the merge key."
    "[error] cannot read the merged services config: the merge keys (<<) form a cycle. Remove the cycle."
    "[error] cannot read the merged services config: the merge keys (<<) of a map need more than 10000 map reads. Merge fewer maps."
  )
  local i
  for i in 0 1 2 3; do
    _images_setup "${texts[i]}"
    rm -rf "${BATS_TEST_TMPDIR}/clusters/test.example/artifacts"
    run env::kustomization --no-build
    assert_failure
    assert_output --partial "${want[i]}"
    refute_output --partial "yaml-fix-merge-anchor-to-spec"
    [[ ! -e "${BATS_TEST_TMPDIR}/clusters/test.example/artifacts/kustomization.yaml" ]]
  done
}

# Tilt reads the services block as a map: it stops on a list with entries,
# also through an alias or a merge key. lo env stops there too, with one
# [error] line, and writes no overlay (env::merge_read). An empty list reads
# as no services, as in Tilt. Go twin: TestKustomizationStopsOnAServicesList.
@test "env::kustomization stops on a services block that is a list" {
  local text
  for text in $'services:\n  - app' $'metadata: {l: &l [{app: {}}]}\nservices: *l' $'metadata: {b: &b {services: [app]}}\n<<: *b'; do
    _images_setup "${text}"
    rm -rf "${BATS_TEST_TMPDIR}/clusters/test.example/artifacts"
    run env::kustomization --no-build
    assert_failure
    assert_output "[error] cannot read the merged services config: the services block is a list, and Tilt reads it as a map. Write each service as a key of the services map."
    [[ ! -e "${BATS_TEST_TMPDIR}/clusters/test.example/artifacts/kustomization.yaml" ]]
  done

  _images_setup 'services: []'
  run env::kustomization --no-build
  assert_success
  [[ -f "${BATS_TEST_TMPDIR}/clusters/test.example/artifacts/kustomization.yaml" ]]
}

# Tilt also stops on a services block that is a null or a single value,
# also through an alias or a merge key: it iterates the block. lo env stops
# there too, with one [error] line, writes no overlay, and leaves the cache
# queue of an earlier run as it is (env::merge_read). A file without the key services and an empty map hold
# no service, as in Tilt. Go twin:
# TestKustomizationStopsOnANullOrSingleValueServicesBlock.
@test "env::kustomization stops on a services block that is null or a single value" {
  local text
  local -a texts=(
    $'registry: {endpoint: r.example}\nservices:'
    'services: ~'
    'services: web'
    'services: ""'
    'services: 1'
    'services: false'
    $'metadata: {s: &s web}\nservices: *s'
    $'metadata: {n: &n ~}\nservices: *n'
    $'metadata: {b: &b {services: web}}\n<<: *b'
    '<<: {services: ~}'
    $'metadata: {b: &b {services: ~}}\n<<: [*b]'
  )
  local queue="${BATS_TEST_TMPDIR}/clusters/test.example/artifacts/.cache-queue" seeded
  seeded="$(printf '%s\t%s\t%s\t%s' app q.example/b/app:t b t)"
  for text in "${texts[@]}"; do
    _images_setup "${text}"
    rm -rf "${BATS_TEST_TMPDIR}/clusters/test.example/artifacts"
    # A queue of an earlier run: the stop leaves it as it is.
    mkdir -p "${queue%/*}"
    printf '%s\n' "${seeded}" > "${queue}"
    run env::kustomization --no-build
    assert_failure
    assert_output "[error] cannot read the merged services config: the services block is null or a single value, and Tilt reads it as a map. Write each service as a key of the services map."
    [[ ! -e "${BATS_TEST_TMPDIR}/clusters/test.example/artifacts/kustomization.yaml" ]]
    assert_equal "$(cat "${queue}")" "${seeded}"
  done

  for text in 'registry: {endpoint: r.example}' 'services: {}'; do
    _images_setup "${text}"
    rm -rf "${BATS_TEST_TMPDIR}/clusters/test.example/artifacts"
    run env::kustomization --no-build
    assert_success
    [[ -f "${BATS_TEST_TMPDIR}/clusters/test.example/artifacts/kustomization.yaml" ]]
  done
}

# An anchor that a merge list defines: spec::merge_order would move it, so
# lo stops, with the anchor in the line, although Tilt reads the file. In
# the first text, yq could not parse the reversed copy, and the bash wrote
# an overlay without image swaps. In the second, api would read the other
# &a. The third text names the first of its two anchors. Go twin:
# TestKustomizationStopsOnAnAnchorInAMergeList (internal/env).
@test "env::kustomization stops on an anchor that a merge list defines" {
  local -a texts=(
    $'services:\n  web: {<<: [&a {image: a.example/x:1}, {<<: *a, build: false}]}\n  api: {image: api.example/y:2}'
    $'services:\n  web: {<<: [&a {image: one.example/x:1}, &a {image: two.example/x:2}]}\n  api: {<<: *a}'
    $'services:\n  web: {<<: [{image: &i one.example/x:1}, &b {build: false}]}'
  )
  local -a anchors=(a a i)
  local i
  for i in 0 1 2; do
    _images_setup "${texts[i]}"
    rm -rf "${BATS_TEST_TMPDIR}/clusters/test.example/artifacts"
    run env::kustomization --no-build
    assert_failure
    assert_output "[error] cannot read the merged services config: a merge list (<<: [...]) defines the anchor &${anchors[i]}, and lo does not read an anchor in a merge list. Define the anchor outside the merge list."
    [[ ! -e "${BATS_TEST_TMPDIR}/clusters/test.example/artifacts/kustomization.yaml" ]]
  done
}

# A merged text that yq cannot parse skips the checks and the reverse of
# the merge keys (env::merge_read). envsubst can make such a text after
# the yq merge: `tag: $X` with X='a: b' gives `tag: a: b`. Then the first
# read of env::kustomization (registry.prefix) fails, and lo stops there
# with the parse error of yq and writes no overlay, because lo runs with
# set -e. bats `run` turns set -e off, so the call runs in a subshell with
# set -e. The binary stops on that text with its own [error] line (a
# Go-only row of the deviations catalogue in docs/reference/go-migration.md).
# Go twin: TestKustomizationStopsOnUnreadableServices.
@test "env::kustomization stops at its first read of a merged text that yq cannot parse" {
  _images_setup ""
  command -v envsubst &>/dev/null || skip "envsubst not available"
  # The real env::services and envsubst: the yq merge, then envsubst.
  source "${_PROJECT_ROOT}/.lok8s/libs/env"
  unset -f envsubst
  printf '%s\n' 'registry:' '  tag: $LOK8S_TEST_TAG' 'services:' '  app: {}' > "${BATS_TEST_TMPDIR}/services.yaml"
  export LOK8S_TEST_TAG='a: b'

  local rc
  set +e
  ( set -e; env::kustomization --no-build; echo "went on" ) > "${BATS_TEST_TMPDIR}/out" 2>&1
  rc=$?
  set -e
  run cat "${BATS_TEST_TMPDIR}/out"
  [ "${rc}" -ne 0 ]
  assert_output --partial "mapping values are not allowed"
  refute_output --partial "went on"
  refute_output --partial "cannot read the merged services config"
  [[ ! -e "${BATS_TEST_TMPDIR}/clusters/test.example/artifacts/kustomization.yaml" ]]
}

# A merge key in the services block adds the services of its map, as Tilt
# reads the block (spec::merge_keys): web comes from the merge key, before
# api, and no service is named <<. Go twin:
# TestKustomizationReadsTheServicesOfAMergeKey.
@test "env::kustomization reads the services of a merge key in the services block" {
  _images_setup "$(cat <<'YAML'
metadata:
  s: &s {web: {image: w.example/web:1}}
services:
  <<: *s
  api: {image: a.example/api:2}
YAML
)"

  run env::kustomization --no-build
  assert_success
  refute_output --partial "yaml-fix-merge-anchor-to-spec"

  run cat "${BATS_TEST_TMPDIR}/clusters/test.example/artifacts/kustomization.yaml"
  assert_success
  assert_output --partial "$(printf '%s\n' '  - name: lok8s.local/web' '    newName: w.example/web' '    newTag: "1"' \
    '  - name: lok8s.local/api' '    newName: a.example/api' '    newTag: "2"')"
  refute_output --partial "lok8s.local/<<"
}

# The reverse of the merge lists is only for the reads of env::kustomization:
# `lo env services` prints the merged text with each list in its order, as
# Tilt merges it. Go twin: TestServicesKeepsTheOrderOfAMergeList.
@test "env::services keeps the order of a merge list" {
  if ! command -v yq &>/dev/null; then
    skip "yq not available"
  fi
  envsubst() { cat; }
  export -f envsubst
  printf '%s\n' 'metadata:' '  p1: &p1 {image: one.example/app:1}' '  p2: &p2 {image: two.example/app:2}' \
    'services:' '  list: {<<: [*p1, *p2]}' > "${BATS_TEST_TMPDIR}/services.yaml"

  run env::services
  assert_success
  assert_output "$(printf '%s\n' 'metadata:' '  p1: &p1' '    image: one.example/app:1' '  p2: &p2' \
    '    image: two.example/app:2' 'services:' '  list:' '    <<: [*p1, *p2]')"
}

# A service that a merge key in the services block adds gets its patches,
# as Tilt reads the block (spec::merge_keys in env::generate_patches). Go
# twin: TestKustomizationReadsThePatchesOfAServiceOfAMergeKey.
@test "env::kustomization reads the patches of a service of a merge key in the services block" {
  _patches_setup "$(cat <<'YAML'
metadata:
  s: &s
    web:
      patches:
        - target: {name: web.app, kind: Deployment, group: apps}
          patch: |
            - op: add
              path: /metadata/annotations
              value: {patched: "yes"}
services:
  <<: *s
YAML
)"

  env::kustomization --no-build

  run cat "${BATS_TEST_TMPDIR}/clusters/test.example/artifacts/kustomization.yaml"
  assert_success
  assert_output --partial "      labelSelector: 'lok8s.dev/name=web'"
  refute_output --partial "<<"
}

@test "env::kustomization reads the patches of a merge key" {
  _patches_setup "$(cat <<'YAML'
metadata:
  pw: &pw
    patches:
      - target: {name: web.app, kind: Deployment, group: apps}
        patch: |
          - op: add
            path: /metadata/annotations
            value: {patched: "yes"}
services:
  web: {<<: *pw}
YAML
)"

  env::kustomization --no-build

  run cat "${BATS_TEST_TMPDIR}/clusters/test.example/artifacts/kustomization.yaml"
  assert_success
  assert_output --partial "      labelSelector: 'lok8s.dev/name=web'"
}

@test "env::kustomization fails on a patch that matches none of its service's objects" {
  _patches_setup "$(cat <<'YAML'
services:
  web:
    patches:
      - target: {kind: Deployment, name: api}
        patch: x
YAML
)"

  run env::kustomization --no-build
  assert_failure
  assert_output --partial "services.web.patches[0]: target Deployment/api matches no object labelled lok8s.dev/name=web in the test.example artifacts"
  [ ! -e "${BATS_TEST_TMPDIR}/clusters/test.example/artifacts/kustomization.yaml" ]
  [ ! -e "${BATS_TEST_TMPDIR}/clusters/test.example/artifacts/.cache-queue" ]
}

@test "env::kustomization rejects a target field it cannot match exactly" {
  _patches_setup "$(cat <<'YAML'
services:
  web:
    patches:
      - target: {kind: Deployment, name: "web.*"}
        patch: x
YAML
)"

  run env::kustomization --no-build
  assert_failure
  assert_output --partial "services.web.patches[0].target.name must match [A-Za-z0-9.:-]+"
}

@test "env::generate_patches ignores a services value that is not a mapping" {
  if ! command -v yq &>/dev/null; then
    skip "yq not available"
  fi
  run env::generate_patches $'services: web\n' "${BATS_TEST_TMPDIR}/none.yaml" test.example
  assert_success
  assert_output ""
  run env::generate_patches $'services:\n  web: just-a-string\n' "${BATS_TEST_TMPDIR}/none.yaml" test.example
  assert_success
  assert_output ""
}
