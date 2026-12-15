#!/usr/bin/env bats
# lint_services_test.bats — unit tests for the services.yaml + lok8s.yaml
# schema validation and Tilt/label drift checks added to libs/lint.
#
# These exercise lint::services / lint::lok8s_yaml / lint::drift directly.
# They run the real yq on scratch files: lint reads services.yaml and each
# lok8s.yaml through their merge keys (<<) with yq expressions that a mock
# cannot answer.
# grep runs over the tmpdir.

setup() {
  load "../test_helper"
  setup_tmpdir

  export PATH_BASE="${BATS_TEST_TMPDIR}"

  import() { :; }
  export -f import

  source "${_PROJECT_ROOT}/.lok8s/utils/verbose.sh"
  source "${_PROJECT_ROOT}/.lok8s/libs/lint"
}

teardown() {
  teardown_tmpdir
}

# --- lok8s.yaml: top-level schema ------------------------------------------

@test "lok8s.yaml with unknown 'kind' key is flagged with allowed-keys hint" {
  local f="${BATS_TEST_TMPDIR}/lok8s.yaml"
  cat > "${f}" <<'YAML'
kind: App
build:
  context: .
YAML

  run lint::lok8s_yaml "kubehz-core" "${f}"
  assert_failure
  assert_output --partial "lok8s.yaml (kubehz-core): unknown key 'kind' — allowed: build, ports, links, workloads, tilt, components"
}

@test "valid bare lok8s.yaml passes" {
  local f="${BATS_TEST_TMPDIR}/lok8s.yaml"
  cat > "${f}" <<'YAML'
build:
  context: .
  dockerfile: lok8s.Dockerfile
ports:
  - from: 3000
    to: 3000
YAML

  run lint::lok8s_yaml "api" "${f}"
  assert_success
  assert_output ""
}

@test "valid components lok8s.yaml passes" {
  local f="${BATS_TEST_TMPDIR}/lok8s.yaml"
  cat > "${f}" <<'YAML'
components:
  - name: api
    build:
      context: .
  - name: operator
    build:
      context: ./operator
YAML

  run lint::lok8s_yaml "kubehz-core" "${f}"
  assert_success
  assert_output ""
}

@test "lok8s.yaml with both build and components is flagged (mutually exclusive)" {
  local f="${BATS_TEST_TMPDIR}/lok8s.yaml"
  cat > "${f}" <<'YAML'
build:
  context: .
components:
  - name: api
    build:
      context: .
YAML

  run lint::lok8s_yaml "kubehz-core" "${f}"
  assert_failure
  assert_output --partial "'build' and 'components' are mutually exclusive"
}

@test "lok8s.yaml with neither build nor components is flagged" {
  local f="${BATS_TEST_TMPDIR}/lok8s.yaml"
  cat > "${f}" <<'YAML'
ports:
  - from: 80
    to: 80
YAML

  run lint::lok8s_yaml "foo" "${f}"
  assert_failure
  assert_output --partial "lok8s.yaml (foo): 'build' is required (or use 'components')"
}

@test "components entry missing required name is flagged" {
  local f="${BATS_TEST_TMPDIR}/lok8s.yaml"
  cat > "${f}" <<'YAML'
components:
  - build:
      context: .
YAML

  run lint::lok8s_yaml "kubehz-core" "${f}"
  assert_failure
  assert_output --partial "components[0] is missing required 'name'"
}

@test "components entry missing required build is flagged" {
  local f="${BATS_TEST_TMPDIR}/lok8s.yaml"
  cat > "${f}" <<'YAML'
components:
  - name: api
YAML

  run lint::lok8s_yaml "kubehz-core" "${f}"
  assert_failure
  assert_output --partial "components[api] is missing required 'build'"
}

# --- services.yaml: top-level schema + per-service entries ------------------

@test "services.yaml with unknown top-level key is flagged" {
  cat > "${BATS_TEST_TMPDIR}/services.yaml" <<'YAML'
spec:
  foo: bar
services: {}
YAML

  run lint::services
  assert_failure
  assert_output --partial "services.yaml: unknown top-level key 'spec' — allowed: apiVersion, kind, metadata, registry, defaults, services"
}

@test "services.yaml image+registry on a service is flagged (mutually exclusive)" {
  cat > "${BATS_TEST_TMPDIR}/services.yaml" <<'YAML'
services:
  api:
    image: ghcr.io/org/api:latest
    registry:
      endpoint: ghcr.io/org
YAML

  run lint::services
  assert_failure
  assert_output --partial "services.api: 'image' and 'registry' are mutually exclusive"
}

@test "services.yaml validates per-service lok8s.yaml at resolved path" {
  # services.yaml points api at ./src/api; the lok8s.yaml there has a bad key.
  mkdir -p "${BATS_TEST_TMPDIR}/src/api"
  cat > "${BATS_TEST_TMPDIR}/services.yaml" <<'YAML'
services:
  api:
    path: ./src/api
YAML
  cat > "${BATS_TEST_TMPDIR}/src/api/lok8s.yaml" <<'YAML'
kind: Service
build:
  context: .
YAML

  run lint::services
  assert_failure
  assert_output --partial "lok8s.yaml (api): unknown key 'kind' — allowed: build, ports, links, workloads, tilt, components"
}

@test "lint::services returns 0 when no services.yaml present" {
  run lint::services
  assert_success
  assert_output ""
}

# --- drift checks -----------------------------------------------------------

@test "drift (a): root Tiltfile with docker_build alongside populated services.yaml warns" {
  cat > "${BATS_TEST_TMPDIR}/services.yaml" <<'YAML'
services:
  api:
    path: ./api
YAML
  cat > "${BATS_TEST_TMPDIR}/Tiltfile" <<'TILT'
docker_build('lok8s.local/api', 'api')
k8s_yaml('api/deploy.yaml')
TILT

  run lint::drift
  assert_success
  assert_output --partial "Tiltfile: contains docker_build()/k8s_yaml() while services.yaml declares 1 service(s)"
  assert_output --partial "load('./.lok8s/tilt/Tiltfile','lok8s'); lok8s()"
}

@test "drift (a): thin 2-line Tiltfile does NOT warn" {
  cat > "${BATS_TEST_TMPDIR}/services.yaml" <<'YAML'
services:
  api:
    path: ./api
YAML
  cat > "${BATS_TEST_TMPDIR}/Tiltfile" <<'TILT'
load('./.lok8s/tilt/Tiltfile', 'lok8s')
lok8s()
TILT

  run lint::drift
  assert_success
  refute_output --partial "prefer the 2-line form"
}

@test "drift (b): per-service path with its own Tiltfile warns" {
  mkdir -p "${BATS_TEST_TMPDIR}/api"
  cat > "${BATS_TEST_TMPDIR}/services.yaml" <<'YAML'
services:
  api:
    path: ./api
YAML
  cat > "${BATS_TEST_TMPDIR}/api/Tiltfile" <<'TILT'
# redundant per-submodule Tiltfile
TILT

  run lint::drift
  assert_success
  assert_output --partial "./api/Tiltfile is redundant"
}

# yq keeps the tag ! of `path: ! false`, so its `//` reads the path false,
# as Tilt does (yaml.v2 reads the scalar as text). This test runs the real
# yq. Go twin: TestDriftReadsATaggedPathAsTilt
# (internal/lint/services_test.go).
@test "drift (b): reads a path with the tag ! as Tilt does" {
  cat > "${BATS_TEST_TMPDIR}/services.yaml" <<'YAML'
services:
  app:
    path: ! false
YAML
  mkdir -p "${BATS_TEST_TMPDIR}/false" "${BATS_TEST_TMPDIR}/app"
  printf '# redundant\n' > "${BATS_TEST_TMPDIR}/false/Tiltfile"
  printf '# redundant\n' > "${BATS_TEST_TMPDIR}/app/Tiltfile"

  run lint::drift
  assert_success
  assert_output --partial "app: false/Tiltfile is redundant"
  refute_output --partial "./app/Tiltfile"
}

# A services block that is an alias reads as the map that it names, as
# Tilt reads it: yq keys fails on an alias. A services block that is a
# list holds no service (keys of a list gives its indexes). These tests
# run the real yq. Go twin: TestDriftReadsTheServicesBlockAsTilt
# (internal/lint/services_test.go).
@test "drift reads a services block that is an alias" {
  cat > "${BATS_TEST_TMPDIR}/services.yaml" <<'YAML'
x: &s
  web: {}
services: *s
YAML
  printf "docker_build('x', '.')\n" > "${BATS_TEST_TMPDIR}/Tiltfile"
  mkdir -p "${BATS_TEST_TMPDIR}/web"
  printf '# redundant\n' > "${BATS_TEST_TMPDIR}/web/Tiltfile"

  run lint::drift
  assert_success
  assert_output --partial "services.yaml declares 1 service(s)"
  assert_output --partial "web: ./web/Tiltfile is redundant"
}

@test "drift reads no service of a services list" {
  printf 'services:\n  - build: yes\n' > "${BATS_TEST_TMPDIR}/services.yaml"
  printf "docker_build('x', '.')\n" > "${BATS_TEST_TMPDIR}/Tiltfile"
  mkdir -p "${BATS_TEST_TMPDIR}/0"
  printf '# redundant\n' > "${BATS_TEST_TMPDIR}/0/Tiltfile"

  run lint::drift
  assert_success
  refute_output --partial "declares"
  refute_output --partial "./0/Tiltfile"
}

@test "drift (c): deploy manifests missing lok8s.dev/name label warn" {
  mkdir -p "${BATS_TEST_TMPDIR}/api/deploy"
  cat > "${BATS_TEST_TMPDIR}/services.yaml" <<'YAML'
services:
  api:
    path: ./api
YAML
  cat > "${BATS_TEST_TMPDIR}/api/deploy/deployment.yaml" <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: api
spec:
  replicas: 1
YAML

  run lint::drift
  assert_success
  assert_output --partial "no 'lok8s.dev/name: api' label found in ./api/deploy"
}

@test "drift (c): deploy manifests WITH lok8s.dev/name label do not warn" {
  mkdir -p "${BATS_TEST_TMPDIR}/api/deploy"
  cat > "${BATS_TEST_TMPDIR}/services.yaml" <<'YAML'
services:
  api:
    path: ./api
YAML
  cat > "${BATS_TEST_TMPDIR}/api/deploy/deployment.yaml" <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: api
  labels:
    lok8s.dev/name: api
spec:
  replicas: 1
YAML

  run lint::drift
  assert_success
  refute_output --partial "will silently drop"
}

@test "drift (c): components service checks per-component labels (no false positive)" {
  mkdir -p "${BATS_TEST_TMPDIR}/core/deploy/api" "${BATS_TEST_TMPDIR}/core/deploy/operator"
  cat > "${BATS_TEST_TMPDIR}/services.yaml" <<'YAML'
services:
  kubehz-core:
    path: ./core
YAML
  cat > "${BATS_TEST_TMPDIR}/core/lok8s.yaml" <<'YAML'
components:
  - name: kubehz-api
    build: { context: ., dockerfile: Dockerfile.api }
  - name: kubehz-operator
    build: { context: ., dockerfile: Dockerfile.operator }
YAML
  printf 'metadata:\n  labels:\n    lok8s.dev/name: kubehz-api\n' > "${BATS_TEST_TMPDIR}/core/deploy/api/d.yaml"
  printf 'metadata:\n  labels:\n    lok8s.dev/name: kubehz-operator\n' > "${BATS_TEST_TMPDIR}/core/deploy/operator/d.yaml"

  run lint::drift
  assert_success
  refute_output --partial "silently drop"
}

@test "drift (c): components service warns for the component whose label is missing" {
  mkdir -p "${BATS_TEST_TMPDIR}/core/deploy/api"
  cat > "${BATS_TEST_TMPDIR}/services.yaml" <<'YAML'
services:
  kubehz-core:
    path: ./core
YAML
  cat > "${BATS_TEST_TMPDIR}/core/lok8s.yaml" <<'YAML'
components:
  - name: kubehz-api
    build: { context: ., dockerfile: Dockerfile.api }
  - name: kubehz-operator
    build: { context: ., dockerfile: Dockerfile.operator }
YAML
  printf 'metadata:\n  labels:\n    lok8s.dev/name: kubehz-api\n' > "${BATS_TEST_TMPDIR}/core/deploy/api/d.yaml"

  run lint::drift
  assert_success
  assert_output --partial "no 'lok8s.dev/name: kubehz-operator' label found"
  refute_output --partial "lok8s.dev/name: kubehz-api' label found"
}

# lint::lok8s_yaml reads the fields of a component with yq's `//`, so a
# boolean false is no value: a component with name: false and build: False
# misses both. A quoted "false" is text, so the second component passes.
# defaults.dockerfile and the path of a service are text fields that the
# Tiltfile reads (lint::_text_field): a boolean false there is an error of
# its own, and the path still resolves to ./<name>. The real yq reads the
# files. Go twin: TestServicesReadABooleanFalseAsYqDoes (internal/lint).
@test "lint::services and lint::lok8s_yaml read a boolean false as yq's // does" {
  bats_require_minimum_version 1.5.0
  mkdir -p "${BATS_TEST_TMPDIR}/app"
  printf 'defaults:\n  dockerfile: false\nservices:\n  app:\n    path: false\n' > "${BATS_TEST_TMPDIR}/services.yaml"
  printf 'components:\n  - name: false\n    build: False\n  - name: "false"\n    build: "false"\n' > "${BATS_TEST_TMPDIR}/app/lok8s.yaml"

  run --separate-stderr lint::services
  assert_failure
  [ "${stderr}" = "[error]   services.yaml: defaults.dockerfile must be 'service' or 'production', got 'false'
[error]   services.yaml: services.app.path must be a non-empty string, got 'false'
[error]   lok8s.yaml (app): components[0] is missing required 'name'
[error]   lok8s.yaml (app): components[0] is missing required 'build'
[error]   4 services.yaml/lok8s.yaml validation error(s)" ] || { echo "stderr: ${stderr}"; return 1; }
}

# defaults.dockerfile and services.<name>.path, when the key is there, must
# be text that the Tiltfile can use: dockerfile service or production, a
# path that is not empty. Each other value is one error that names the
# value as yq -r prints it, or "a map" or "a list". The real yq reads the
# files. Go twin: TestServicesTextFields (internal/lint).
@test "lint::services checks defaults.dockerfile and the path of a service as text" {
  bats_require_minimum_version 1.5.0
  local count="[error]   1 services.yaml/lok8s.yaml validation error(s)"
  local df="[error]   services.yaml: defaults.dockerfile must be 'service' or 'production', got"
  local path="[error]   services.yaml: services.app.path must be a non-empty string, got"
  local -a rows=(
    $'defaults:\n  dockerfile: service\n@@'
    $'defaults:\n  dockerfile: "production"\n@@'
    $'defaults:\n  dockerfile: false\n@@'"${df} 'false'"
    $'defaults:\n  dockerfile: False\n@@'"${df} 'False'"
    $'defaults:\n  dockerfile: true\n@@'"${df} 'true'"
    $'defaults:\n  dockerfile: null\n@@'"${df} 'null'"
    $'defaults:\n  dockerfile: ~\n@@'"${df} '~'"
    $'defaults:\n  dockerfile:\n@@'"${df} ''"
    $'defaults:\n  dockerfile: "false"\n@@'"${df} 'false'"
    $'defaults:\n  dockerfile: 1\n@@'"${df} '1'"
    $'defaults:\n  dockerfile: {a: 1}\n@@'"${df} a map"
    $'defaults:\n  dockerfile: [service]\n@@'"${df} a list"
    $'defaults:\n  dockerfile: ! [service]\n@@'"${df} a list"
    $'registry:\n  endpoint: &b service\ndefaults:\n  dockerfile: *b\n@@'"${df} '*b'"
    $'defaults:\n  dockerfile: ! service\n@@'
    $'defaults:\n  dockerfile: ! 1\n@@'"${df} '1'"
    $'defaults:\n  dockerfile: |\n    service\n@@'"${df} 'service"$'\n'"'"
    $'defaults:\n  build: true\n@@'
    $'services:\n  app:\n    path: ./src/app\n@@'
    $'services:\n  app:\n    path: "false"\n@@'
    $'services:\n  app:\n    path: false\n@@'"${path} 'false'"
    $'services:\n  app:\n    path: null\n@@'"${path} 'null'"
    $'services:\n  app:\n    path: ""\n@@'"${path} ''"
    $'services:\n  app:\n    path: 1\n@@'"${path} '1'"
    $'services:\n  app:\n    path: yes\n@@'"${path} 'yes'"
    $'services:\n  app:\n    path: Off\n@@'"${path} 'Off'"
    $'services:\n  app:\n    path: "yes"\n@@'
    $'services:\n  app:\n    path: {a: 1}\n@@'"${path} a map"
    $'services:\n  app:\n    path: ! [./src]\n@@'"${path} a list"
    $'services:\n  app:\n    path: ! ./src\n@@'
    $'services:\n  app:\n    path: ! 1\n@@'
    $'services:\n  app:\n    path: ! "1"\n@@'
    $'services:\n  app:\n    path: ! yes\n@@'
    $'services:\n  app:\n    build: true\n@@'
  )
  local row yaml want
  for row in "${rows[@]}"; do
    yaml="${row%%@@*}" want="${row#*@@}"
    printf '%s' "${yaml}" > "${BATS_TEST_TMPDIR}/services.yaml"
    run --separate-stderr lint::services
    if [[ -z "${want}" ]]; then
      [ "${status}" -eq 0 ] && [ -z "${stderr}" ] \
        || { printf 'services.yaml:\n%s\nstatus %s, stderr: %s\n' "${yaml}" "${status}" "${stderr}"; return 1; }
    else
      [ "${status}" -eq 1 ] && [ "${stderr}" = "${want}"$'\n'"${count}" ] \
        || { printf 'services.yaml:\n%s\nstatus %s, stderr: %s\n' "${yaml}" "${status}" "${stderr}"; return 1; }
    fi
  done
}

# services.<name>.dockerfile, when the key is there, must be the text
# service or production, as defaults.dockerfile: the Tiltfile refuses each
# other value. The error names the value as yq -r prints it, or "a map" or
# "a list". The error of defaults.dockerfile comes first, then the errors of
# each service in the order of the file. The real yq reads the files. Go
# twin: TestServicesDockerfileText (internal/lint).
@test "lint::services checks the dockerfile of a service as text" {
  bats_require_minimum_version 1.5.0
  local count="[error]   1 services.yaml/lok8s.yaml validation error(s)"
  local df="[error]   services.yaml: services.app.dockerfile must be 'service' or 'production', got"
  local -a rows=(
    $'services:\n  app:\n    dockerfile: service\n@@'
    $'services:\n  app:\n    dockerfile: "production"\n@@'
    $'services:\n  app:\n    dockerfile: prod\n@@'"${df} 'prod'"$'\n'"${count}"
    $'services:\n  app:\n    dockerfile: Dockerfile\n@@'"${df} 'Dockerfile'"$'\n'"${count}"
    $'services:\n  app:\n    dockerfile: false\n@@'"${df} 'false'"$'\n'"${count}"
    $'services:\n  app:\n    dockerfile: True\n@@'"${df} 'True'"$'\n'"${count}"
    $'services:\n  app:\n    dockerfile: null\n@@'"${df} 'null'"$'\n'"${count}"
    $'services:\n  app:\n    dockerfile: ~\n@@'"${df} '~'"$'\n'"${count}"
    $'services:\n  app:\n    dockerfile:\n@@'"${df} ''"$'\n'"${count}"
    $'services:\n  app:\n    dockerfile: ""\n@@'"${df} ''"$'\n'"${count}"
    $'services:\n  app:\n    dockerfile: 1\n@@'"${df} '1'"$'\n'"${count}"
    $'services:\n  app:\n    dockerfile: {a: 1}\n@@'"${df} a map"$'\n'"${count}"
    $'services:\n  app:\n    dockerfile: [service]\n@@'"${df} a list"$'\n'"${count}"
    $'services:\n  app:\n    path: &p service\n    dockerfile: *p\n@@'"${df} '*p'"$'\n'"${count}"
    $'services:\n  app:\n    dockerfile: ! production\n@@'
    $'services:\n  app:\n    dockerfile: |\n      service\n@@'"${df} 'service"$'\n'"'"$'\n'"${count}"
    $'services:\n  app:\n    build: true\n@@'
    $'defaults:\n  dockerfile: dev\nservices:\n  b:\n    dockerfile: false\n  a:\n    dockerfile: production\n  c:\n    dockerfile: x\n@@'"[error]   services.yaml: defaults.dockerfile must be 'service' or 'production', got 'dev'
[error]   services.yaml: services.b.dockerfile must be 'service' or 'production', got 'false'
[error]   services.yaml: services.c.dockerfile must be 'service' or 'production', got 'x'
[error]   3 services.yaml/lok8s.yaml validation error(s)"
    $'services:\n  app:\n    path: ""\n    dockerfile: prod\n@@'"${df} 'prod'
[error]   services.yaml: services.app.path must be a non-empty string, got ''
[error]   2 services.yaml/lok8s.yaml validation error(s)"
    $'services:\n  a: &e\n    dockerfile: prod\n    path: ""\n  b: *e\n@@'"[error]   services.yaml: services.a.dockerfile must be 'service' or 'production', got 'prod'
[error]   services.yaml: services.a.path must be a non-empty string, got ''
[error]   services.yaml: services.b.dockerfile must be 'service' or 'production', got 'prod'
[error]   services.yaml: services.b.path must be a non-empty string, got ''
[error]   4 services.yaml/lok8s.yaml validation error(s)"
    $'services:\n  a: &d\n    dockerfile: prod\ndefaults: *d\n@@'"[error]   services.yaml: defaults.dockerfile must be 'service' or 'production', got 'prod'
[error]   services.yaml: services.a.dockerfile must be 'service' or 'production', got 'prod'
[error]   2 services.yaml/lok8s.yaml validation error(s)"
  )
  local row yaml want
  for row in "${rows[@]}"; do
    yaml="${row%%@@*}" want="${row#*@@}"
    printf '%s' "${yaml}" > "${BATS_TEST_TMPDIR}/services.yaml"
    run --separate-stderr lint::services
    if [[ -z "${want}" ]]; then
      [ "${status}" -eq 0 ] && [ -z "${stderr}" ] \
        || { printf 'services.yaml:\n%s\nstatus %s, stderr: %s\n' "${yaml}" "${status}" "${stderr}"; return 1; }
    else
      [ "${status}" -eq 1 ] && [ "${stderr}" = "${want}" ] \
        || { printf 'services.yaml:\n%s\nstatus %s, stderr: %s\n' "${yaml}" "${status}" "${stderr}"; return 1; }
    fi
  done
}

# A merge key (<<) in a service entry gives the entry the keys of its map,
# as the Tiltfile reads them: lint checks the dockerfile that the merge key
# gives, and names no key <<. Go twin:
# TestServicesChecksTheDockerfileOfAMergeKey (internal/lint).
@test "lint::services checks the dockerfile that a merge key gives" {
  printf 'services:\n  a:\n    watch:\n      - &x {dockerfile: prod}\n  b:\n    <<: *x\n' \
    > "${BATS_TEST_TMPDIR}/services.yaml"
  run lint::services
  assert_failure
  assert_output --partial "services.yaml: services.b.dockerfile must be 'service' or 'production', got 'prod'"
  refute_output --partial "services.b.<<"
  assert_output --partial "[error]   1 services.yaml/lok8s.yaml validation error(s)"
}

# The types of services.yaml that the Tiltfile checks. registry, defaults,
# services and each entry are maps, registry.parallel is an integer in
# digits, build is a bool as Tilt reads it (YAML 1.1: also a plain yes, on,
# n or Off), watch is a list, the registry of an entry is a
# map, and image is text that is not empty. Each other value is one error
# that names the value as yq -r prints it, or "a map" or "a list". A map or
# a list can be an alias of one, but an alias of a scalar is an error. lint
# checks no key of a block or an entry that is not a map. The real yq reads
# the files. Go twin: TestServicesKinds (internal/lint).
@test "lint::services checks the types that the Tiltfile checks" {
  bats_require_minimum_version 1.5.0
  local -a rows=(
    $'registry:\n  parallel: 4\n@@'
    $'registry:\n  parallel: 0\n@@'
    $'registry:\n  parallel: !!int "7"\n@@'
    $'registry:\n  parallel: ! 5\n@@'$'[error]   services.yaml: registry.parallel must be a non-negative integer in digits, got \'5\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'registry:\n  parallel: -1\n@@'$'[error]   services.yaml: registry.parallel must be a non-negative integer in digits, got \'-1\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'registry:\n  parallel: 0x10\n@@'$'[error]   services.yaml: registry.parallel must be a non-negative integer in digits, got \'0x10\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'registry:\n  parallel: +3\n@@'$'[error]   services.yaml: registry.parallel must be a non-negative integer in digits, got \'+3\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'registry:\n  parallel: "2"\n@@'$'[error]   services.yaml: registry.parallel must be a non-negative integer in digits, got \'2\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'registry:\n  parallel: 1.0\n@@'$'[error]   services.yaml: registry.parallel must be a non-negative integer in digits, got \'1.0\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'registry:\n  parallel:\n@@'$'[error]   services.yaml: registry.parallel must be a non-negative integer in digits, got \'\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'registry:\n  parallel: [1]\n@@'$'[error]   services.yaml: registry.parallel must be a non-negative integer in digits, got a list\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'registry:\n  endpoint: &n 2\n  parallel: *n\n@@'$'[error]   services.yaml: registry.parallel must be a non-negative integer in digits, got \'*n\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'defaults:\n  build: true\n@@'
    $'defaults:\n  build: False\n@@'
    $'defaults:\n  build: yes\n@@'
    $'defaults:\n  build: maybe\n@@'$'[error]   services.yaml: defaults.build must be a bool, got \'maybe\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'defaults:\n  build: "true"\n@@'$'[error]   services.yaml: defaults.build must be a bool, got \'true\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'defaults:\n  build: ~\n@@'$'[error]   services.yaml: defaults.build must be a bool, got \'~\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'defaults:\n  build: ! true\n@@'$'[error]   services.yaml: defaults.build must be a bool, got \'true\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'defaults:\n  build: ! "true"\n@@'$'[error]   services.yaml: defaults.build must be a bool, got \'true\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'defaults:\n  build: ! yes\n@@'$'[error]   services.yaml: defaults.build must be a bool, got \'yes\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'registry:\n  endpoint: &b true\ndefaults:\n  build: *b\n@@'$'[error]   services.yaml: defaults.build must be a bool, got \'*b\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'registry: [a]\n@@'$'[error]   services.yaml: registry must be a mapping, got a list\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'defaults:\n@@'$'[error]   services.yaml: defaults must be a mapping, got \'\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'services: app\n@@'$'[error]   services.yaml: services must be a mapping, got \'app\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'services:\n  - build: maybe\n@@'$'[error]   services.yaml: services must be a mapping, got a list\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'services: {}\n@@'
    $'defaults: &d {}\nservices: *d\n@@'
    $'registry:\n  endpoint: &s\n    app:\n      build: maybe\n      watch: src\nservices: *s\n@@'$'[error]   services.yaml: services.app.watch must be a list, got \'src\'\n[error]   services.yaml: services.app.build must be a bool, got \'maybe\'\n[error]   2 services.yaml/lok8s.yaml validation error(s)'
    $'services:\n  app: x\n@@'$'[error]   services.yaml: services.app must be a mapping, got \'x\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'services:\n  app:\n@@'$'[error]   services.yaml: services.app must be a mapping, got \'\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'services:\n  app: [image, registry]\n@@'$'[error]   services.yaml: services.app must be a mapping, got a list\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'services:\n  app: {}\n@@'
    $'services:\n  app: ! {path: ./app}\n@@'
    $'services:\n  app:\n    watch: [a, b]\n@@'
    $'services:\n  app:\n    watch: []\n@@'
    $'services:\n  app:\n    watch: ! [a]\n@@'
    $'services:\n  base:\n    watch: &w [a]\n  app:\n    watch: *w\n@@'
    $'services:\n  app:\n    watch: src\n@@'$'[error]   services.yaml: services.app.watch must be a list, got \'src\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'services:\n  app:\n    watch:\n@@'$'[error]   services.yaml: services.app.watch must be a list, got \'\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'services:\n  app:\n    watch: {a: 1}\n@@'$'[error]   services.yaml: services.app.watch must be a list, got a map\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'services:\n  base:\n    registry: &m {tag: v1}\n  app:\n    watch: *m\n@@'$'[error]   services.yaml: services.app.watch must be a list, got \'*m\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'services:\n  app:\n    build: false\n@@'
    $'services:\n  app:\n    build: TRUE\n@@'
    $'services:\n  app:\n    build: "false"\n@@'$'[error]   services.yaml: services.app.build must be a bool, got \'false\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'services:\n  app:\n    build: no\n@@'
    $'services:\n  app:\n    build: on\n@@'
    $'services:\n  app:\n    build: Off\n@@'
    $'services:\n  app:\n    build: Y\n@@'
    $'services:\n  app:\n    build: n\n@@'
    $'services:\n  app:\n    build: ! true\n@@'$'[error]   services.yaml: services.app.build must be a bool, got \'true\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'services:\n  app:\n    build: !!bool yes\n@@'
    $'services:\n  app:\n    build: !!bool maybe\n@@'$'[error]   services.yaml: services.app.build must be a bool, got \'maybe\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'services:\n  app:\n    build: !!str on\n@@'$'[error]   services.yaml: services.app.build must be a bool, got \'on\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'services:\n  app:\n    build: 1\n@@'$'[error]   services.yaml: services.app.build must be a bool, got \'1\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'services:\n  app:\n    registry:\n      tag: v1\n@@'
    $'services:\n  app:\n    registry: ghcr.io\n@@'$'[error]   services.yaml: services.app.registry must be a mapping, got \'ghcr.io\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'services:\n  app:\n    registry: [endpoint]\n@@'$'[error]   services.yaml: services.app.registry must be a mapping, got a list\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'services:\n  app:\n    image: nginx:1.27\n@@'
    $'services:\n  app:\n    image: ! nginx\n@@'
    $'services:\n  app:\n    image: ""\n@@'$'[error]   services.yaml: services.app.image must be a non-empty string, got \'\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'services:\n  app:\n    image:\n@@'$'[error]   services.yaml: services.app.image must be a non-empty string, got \'\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'services:\n  app:\n    image: 1\n@@'$'[error]   services.yaml: services.app.image must be a non-empty string, got \'1\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'services:\n  app:\n    image: ! 1\n@@'
    $'services:\n  app:\n    image: yes\n@@'$'[error]   services.yaml: services.app.image must be a non-empty string, got \'yes\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'services:\n  app:\n    image: y\n@@'$'[error]   services.yaml: services.app.image must be a non-empty string, got \'y\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'services:\n  app:\n    image: Off\n@@'$'[error]   services.yaml: services.app.image must be a non-empty string, got \'Off\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'services:\n  app:\n    image: "yes"\n@@'
    $'services:\n  app:\n    image: ! yes\n@@'
    $'services:\n  app:\n    image: ! true\n@@'
    $'services:\n  app:\n    image: {a: 1}\n@@'$'[error]   services.yaml: services.app.image must be a non-empty string, got a map\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'services:\n  app:\n    path: &i nginx\n    image: *i\n@@'$'[error]   services.yaml: services.app.image must be a non-empty string, got \'*i\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'services:\n  a: &e\n    watch: src\n    build: maybe\n    image: ""\n  b: *e\n@@'$'[error]   services.yaml: services.a.watch must be a list, got \'src\'\n[error]   services.yaml: services.a.build must be a bool, got \'maybe\'\n[error]   services.yaml: services.a.image must be a non-empty string, got \'\'\n[error]   services.yaml: services.b.watch must be a list, got \'src\'\n[error]   services.yaml: services.b.build must be a bool, got \'maybe\'\n[error]   services.yaml: services.b.image must be a non-empty string, got \'\'\n[error]   6 services.yaml/lok8s.yaml validation error(s)'
    $'services:\n  a: &e\n    registry: [x]\n  b: *e\n@@'$'[error]   services.yaml: services.a.registry must be a mapping, got a list\n[error]   services.yaml: services.b.registry must be a mapping, got a list\n[error]   2 services.yaml/lok8s.yaml validation error(s)'
    $'services:\n  a: &d\n    build: "yes"\ndefaults: *d\n@@'$'[error]   services.yaml: defaults.build must be a bool, got \'yes\'\n[error]   services.yaml: services.a.build must be a bool, got \'yes\'\n[error]   2 services.yaml/lok8s.yaml validation error(s)'
    $'services:\n  a:\n    watch:\n      - &r {parallel: -1}\nregistry: *r\n@@'$'[error]   services.yaml: registry.parallel must be a non-negative integer in digits, got \'-1\'\n[error]   1 services.yaml/lok8s.yaml validation error(s)'
    $'registry: [x]\ndefaults:\n  build: "yes"\nservices:\n  b: x\n  a:\n    image: ""\n    build: 1\n    watch: w\n    dockerfile: prod\n    path: ""\n@@'$'[error]   services.yaml: registry must be a mapping, got a list\n[error]   services.yaml: defaults.build must be a bool, got \'yes\'\n[error]   services.yaml: services.b must be a mapping, got \'x\'\n[error]   services.yaml: services.a.dockerfile must be \'service\' or \'production\', got \'prod\'\n[error]   services.yaml: services.a.watch must be a list, got \'w\'\n[error]   services.yaml: services.a.build must be a bool, got \'1\'\n[error]   services.yaml: services.a.image must be a non-empty string, got \'\'\n[error]   services.yaml: services.a.path must be a non-empty string, got \'\'\n[error]   8 services.yaml/lok8s.yaml validation error(s)'
  )
  local row yaml want
  for row in "${rows[@]}"; do
    yaml="${row%%@@*}" want="${row#*@@}"
    printf '%s' "${yaml}" > "${BATS_TEST_TMPDIR}/services.yaml"
    run --separate-stderr lint::services
    if [[ -z "${want}" ]]; then
      [ "${status}" -eq 0 ] && [ -z "${stderr}" ] \
        || { printf 'services.yaml:\n%s\nstatus %s, stderr: %s\n' "${yaml}" "${status}" "${stderr}"; return 1; }
    else
      [ "${status}" -eq 1 ] && [ "${stderr}" = "${want}" ] \
        || { printf 'services.yaml:\n%s\nstatus %s, stderr: %s\n' "${yaml}" "${status}" "${stderr}"; return 1; }
    fi
  done
}

# lint reads the keys of a block, an entry and the registry of an entry
# that is an alias as the keys of the map that it names, as Go does. A
# merge key (<<) gives the keys of its map, also to an entry that is an
# alias of the entry with the merge key. Go twin:
# TestServicesReadsTheKeysOfAnAlias (internal/lint).
@test "lint::services reads the keys of an alias" {
  bats_require_minimum_version 1.5.0
  printf 'services:\n  a: &e\n    watch:\n      - &r {endpoint: x, bad: 1}\n    nope: 1\n    registry: &sr {tag: v1, odd: 2}\n  b: *e\n  c:\n    registry: *sr\n  m: &m\n    <<: *e\n  n: *m\nregistry: *r\n' \
    > "${BATS_TEST_TMPDIR}/services.yaml"

  run --separate-stderr lint::services
  assert_failure
  local k rest="${stderr}"
  for k in registry.bad services.a.nope services.a.registry.odd services.b.nope \
    services.b.registry.odd services.c.registry.odd services.m.nope services.m.registry.odd \
    services.n.nope services.n.registry.odd; do
    [[ "${rest}" == *"[error]   services.yaml: unknown key '${k}' "* ]] \
      || { printf 'no unknown key %s in the order, stderr:\n%s\n' "${k}" "${stderr}"; return 1; }
    rest="${rest#*"[error]   services.yaml: unknown key '${k}' "}"
  done
  [ "$(grep -c '^\[error\]' <<< "${stderr}")" -eq 11 ] || { echo "stderr: ${stderr}"; return 1; }
  [[ "${stderr}" == *$'\n[error]   10 services.yaml/lok8s.yaml validation error(s)' ]] || { echo "stderr: ${stderr}"; return 1; }
}

# lint reads services.yaml through its merge keys (<<) as the Tiltfile reads
# it with yaml.v2: a key after << wins, a merged key wins over a key before
# <<, and in a merge list the first map wins. A key that only a merge key
# gives is checked under the entry that merges it, once for each such
# entry. A merge key in the services block adds the services of its map,
# also for lint::drift. Go twin: TestServicesReadsTheMergeKeysAsTilt
# (internal/lint).
@test "lint::services and lint::drift read the merge keys as Tilt does" {
  bats_require_minimum_version 1.5.0
  local d
  d=$(printf '\342\200\224')  # the dash of the lint messages
  printf '%s\n' 'registry:' \
    '  endpoint: &a {dockerfile: prod, nope: 1, path: ./pa}' \
    '  tag: &c {dockerfile: production, image: x:1, odd: 2, path: ./pc}' \
    'services:' \
    '  <<: {s1: {<<: *c}}' \
    '  m:' \
    '    <<: [*a, *c]' \
    '    build: yes' \
    '  n:' \
    '    dockerfile: service' \
    '    <<: *a' > "${BATS_TEST_TMPDIR}/services.yaml"
  mkdir -p "${BATS_TEST_TMPDIR}/pa" "${BATS_TEST_TMPDIR}/pc"
  printf '# redundant\n' > "${BATS_TEST_TMPDIR}/pa/Tiltfile"
  printf '# redundant\n' > "${BATS_TEST_TMPDIR}/pc/Tiltfile"
  printf "docker_build('x', '.')\n" > "${BATS_TEST_TMPDIR}/Tiltfile"

  run --separate-stderr lint::services
  assert_failure
  [ "${stderr}" = "[error]   services.yaml: unknown key 'services.s1.odd' ${d} allowed: enabled, build, path, namespace, dockerfile, watch, registry, image, patches
[error]   services.yaml: unknown key 'services.m.odd' ${d} allowed: enabled, build, path, namespace, dockerfile, watch, registry, image, patches
[error]   services.yaml: unknown key 'services.m.nope' ${d} allowed: enabled, build, path, namespace, dockerfile, watch, registry, image, patches
[error]   services.yaml: services.m.dockerfile must be 'service' or 'production', got 'prod'
[error]   services.yaml: unknown key 'services.n.nope' ${d} allowed: enabled, build, path, namespace, dockerfile, watch, registry, image, patches
[error]   services.yaml: services.n.dockerfile must be 'service' or 'production', got 'prod'
[error]   6 services.yaml/lok8s.yaml validation error(s)" ] || { echo "stderr: ${stderr}"; return 1; }

  run --separate-stderr lint::drift
  assert_success
  [ "${stderr}" = "[warn]   Tiltfile: contains docker_build()/k8s_yaml() while services.yaml declares 3 service(s) ${d} prefer the 2-line form: load('./.lok8s/tilt/Tiltfile','lok8s'); lok8s()
[warn]   s1: ./pc/Tiltfile is redundant ${d} lok8s() reads ./pc/lok8s.yaml directly (remove the per-service Tiltfile)
[warn]   m: ./pa/Tiltfile is redundant ${d} lok8s() reads ./pa/lok8s.yaml directly (remove the per-service Tiltfile)
[warn]   n: ./pa/Tiltfile is redundant ${d} lok8s() reads ./pa/lok8s.yaml directly (remove the per-service Tiltfile)" ] || { echo "stderr: ${stderr}"; return 1; }
}

# A merge key at the top level and in a block gives keys as Tilt reads
# them: lint checks the defaults that the top-level merge key gives, the
# dockerfile that a merge key in defaults gives, and the key that a merge
# key in registry gives. Go twin: TestServicesReadsTheMergeKeysOfTheBlocks
# (internal/lint).
@test "lint::services reads the merge keys of the top level and of the blocks" {
  bats_require_minimum_version 1.5.0
  printf '%s\n' '<<: {defaults: {build: "yes", <<: {dockerfile: prod}}}' 'registry:' '  <<: {odd: 1}' 'services: {}' > "${BATS_TEST_TMPDIR}/services.yaml"

  run --separate-stderr lint::services
  assert_failure
  local k rest="${stderr}"
  for k in "unknown key 'registry.odd' " "defaults.dockerfile must be 'service' or 'production', got 'prod'" \
    "defaults.build must be a bool, got 'yes'" "3 services.yaml/lok8s.yaml validation error(s)"; do
    [[ "${rest}" == *"[error]   ${k}"* || "${rest}" == *"[error]   services.yaml: ${k}"* ]] \
      || { printf 'no line %s in the order, stderr:\n%s\n' "${k}" "${stderr}"; return 1; }
    rest="${rest#*"${k}"}"
  done
  [ "$(grep -c '^\[error\]' <<< "${stderr}")" -eq 4 ] || { echo "stderr: ${stderr}"; return 1; }
}

# An alias path reads as the value that it names, as Tilt reads it: lint
# checks the lok8s.yaml there, and drift reads its Tiltfile. lint names the
# alias path itself an error, as yq -r prints it (*p: no text), in both
# trees. Go twin: TestServicesReadsAnAliasPathAsTilt (internal/lint).
@test "lint::services and lint::drift read an alias path as Tilt does" {
  bats_require_minimum_version 1.5.0
  printf 'registry:\n  endpoint: &p ./src\nservices:\n  a:\n    path: *p\n' > "${BATS_TEST_TMPDIR}/services.yaml"
  mkdir -p "${BATS_TEST_TMPDIR}/src"
  printf 'kind: App\nbuild:\n  context: .\n' > "${BATS_TEST_TMPDIR}/src/lok8s.yaml"
  printf '# redundant\n' > "${BATS_TEST_TMPDIR}/src/Tiltfile"

  run --separate-stderr lint::services
  assert_failure
  [[ "${stderr}" == *"[error]   services.yaml: services.a.path must be a non-empty string, got '*p'"* ]] || { echo "stderr: ${stderr}"; return 1; }
  [[ "${stderr}" == *"[error]   lok8s.yaml (a): unknown key 'kind' "* ]] || { echo "stderr: ${stderr}"; return 1; }
  [[ "${stderr}" == *"[error]   2 services.yaml/lok8s.yaml validation error(s)" ]] || { echo "stderr: ${stderr}"; return 1; }

  run --separate-stderr lint::drift
  assert_success
  [[ "${stderr}" == *"[warn]   a: ./src/Tiltfile is redundant "* ]] || { echo "stderr: ${stderr}"; return 1; }
  [[ "${stderr}" != *'*p'* ]] || { echo "stderr: ${stderr}"; return 1; }
}

# The merge keys (<<) that Tilt refuses (a merge value that is not a map,
# an alias of a map or a list of maps, and a merge cycle), a map whose
# merge keys cost more than 10000 map reads, and an anchor that a merge
# list defines: lint::services prints one error and checks nothing else in
# services.yaml, and lint::drift warns about nothing. yq would recurse on
# the cycle until the memory runs out, and the reverse of
# lint::_merge_copy would move the anchor. The line names the first anchor
# in file order. A merge key that reads itself is a merge cycle: its alias
# names the map that holds it, or a map with an alias of an anchor around
# the merge key, also through an alias of an earlier map, and also for a
# key "<<" in quotes. Go twin: TestServicesRefusesTheMergeKeys
# (internal/lint).
@test "lint::services refuses the merge keys that Tilt refuses, and lint::drift skips them" {
  bats_require_minimum_version 1.5.0
  local chain="a0: &a0 {x: 1}" i row file want
  for (( i = 1; i <= 13; i++ )); do
    chain+=$'\n'"a${i}: &a${i} {<<: [*a$(( i - 1 )), *a$(( i - 1 ))]}"
  done
  local -a rows=(
    $'services:\n  app: {<<: [1]}|a merge key (<<) in services.yaml has a value that is not a map, an alias of a map or a list of maps, so lo lint does not check services.yaml. Correct the merge key.'
    $'services:\n  app: {<<: [1]}\n---\nx: 1|a merge key (<<) in services.yaml has a value that is not a map, an alias of a map or a list of maps, so lo lint does not check services.yaml. Correct the merge key.'
    $'k: &k\n  <<: *k\nservices:\n  app: {}|the merge keys (<<) in services.yaml form a cycle, so lo lint does not check services.yaml. Remove the cycle.'
    "${chain}"$'\nservices:\n  app: {<<: *a13}|the merge keys (<<) in services.yaml need more than 10000 map reads, so lo lint does not check services.yaml. Merge fewer maps.'
    $'services:\n  web: {<<: [&a {image: a.example/x:1}, {<<: *a, build: false}]}\n  api: {image: api.example/y:2}|a merge list (<<: [...]) in services.yaml defines the anchor &a, so lo lint does not check services.yaml. Define the anchor outside the merge list.'
    $'services:\n  web: {<<: [&a {image: one.example/x:1}, &a {image: two.example/x:2}]}\n  api: {<<: *a}|a merge list (<<: [...]) in services.yaml defines the anchor &a, so lo lint does not check services.yaml. Define the anchor outside the merge list.'
    $'services:\n  web: {<<: [{image: &i one.example/x:1}, &b {build: false}]}|a merge list (<<: [...]) in services.yaml defines the anchor &i, so lo lint does not check services.yaml. Define the anchor outside the merge list.'
    $'services: &s\n  app: {<<: *s}|the merge keys (<<) in services.yaml form a cycle, so lo lint does not check services.yaml. Remove the cycle.'
    $'services: &s\n  app: {<<: [*s]}|the merge keys (<<) in services.yaml form a cycle, so lo lint does not check services.yaml. Remove the cycle.'
    $'services: &s\n  app: &a {x: *s}\n  web: {<<: *a}|the merge keys (<<) in services.yaml form a cycle, so lo lint does not check services.yaml. Remove the cycle.'
    $'services: &s\n  v: &v {y: *s}\n  app: &a {z: *v}\n  web: {<<: *a}|the merge keys (<<) in services.yaml form a cycle, so lo lint does not check services.yaml. Remove the cycle.'
    $'services: &s\n  app: {"<<": *s}|the merge keys (<<) in services.yaml form a cycle, so lo lint does not check services.yaml. Remove the cycle.'
  )
  printf "docker_build('x', '.')\n" > "${BATS_TEST_TMPDIR}/Tiltfile"
  for row in "${rows[@]}"; do
    file="${row%%|*}"
    want="${row#*|}"
    printf '%s\n' "${file}" > "${BATS_TEST_TMPDIR}/services.yaml"
    run --separate-stderr lint::services
    [ "${status}" -eq 1 ] || { echo "${want}: status ${status}"; return 1; }
    [ "${stderr}" = "[error]   ${want}
[error]   1 services.yaml/lok8s.yaml validation error(s)" ] || { echo "stderr: ${stderr}"; return 1; }
    run --separate-stderr lint::drift
    [ "${status}" -eq 0 ] && [ -z "${output}${stderr}" ] || { echo "drift of ${want}: ${output}${stderr}"; return 1; }
  done
}

# A map with two keys of the same text stops lint before the merge keys:
# yq keeps one entry of the text, so the checks after it would not see the
# others. The text of a key is the text of a scalar (also `1` and "1", `x`
# and ! x, two merge keys), the name of an alias, and no text for a key
# that is a list. The error names the first such map in the order of the
# file, its path, the key and the line of its second entry, and lint::drift
# prints nothing. The depth of the path and is_key select the name of a
# map with no path text, two plain merge keys get one merge list, a key
# "<<" in quotes or with a tag gets "Write each key once.", and a NUL
# character in the key or the path gives the line only. A null `~` and a
# `null` have other
# texts, an alias key
# has the name of the alias, and lint reads the first document only. Go
# twin: TestServicesRefusesAMapWithAKeyTwice (internal/lint/services_test.go).
@test "lint::services refuses a map with a key twice, and lint::drift skips it" {
  bats_require_minimum_version 1.5.0
  local row file want
  local -a rows=(
    $'services: &s {app: {<<: *s}, app: {}}|the map services in services.yaml has the key \'app\' twice (the second one at line 1), so lo lint does not check services.yaml. Write each key once.'
    $'metadata: &a {x: *a, x: 1}|the map metadata in services.yaml has the key \'x\' twice (the second one at line 1), so lo lint does not check services.yaml. Write each key once.'
    $'services:\n  app:\n    build: true\n  web: {}\n  app:\n    build: 5|the map services in services.yaml has the key \'app\' twice (the second one at line 5), so lo lint does not check services.yaml. Write each key once.'
    $'a: &a {k: 1}\nb: &b {j: 2}\nservices:\n  app: {<<: *a, <<: *b}|the map services.app in services.yaml has the key \'<<\' twice (the second one at line 4), so lo lint does not check services.yaml. Write one merge key with a list that puts the later map first: \'<<: *a\' and \'<<: *b\' become \'<<: [*b, *a]\'.'
    $'a: &a {k: 1}\nservices:\n  app: {<<: *a, "<<": {j: 2}}|the map services.app in services.yaml has the key \'<<\' twice (the second one at line 3), so lo lint does not check services.yaml. Write each key once.'
    $'a: &a {k: 1}\nservices:\n  app: {"<<": {j: 2}, <<: *a}|the map services.app in services.yaml has the key \'<<\' twice (the second one at line 3), so lo lint does not check services.yaml. Write each key once.'
    $'a: &a {k: 1}\nb: &b {j: 2}\nservices:\n  app: {<<: *a, ! <<: *b}|the map services.app in services.yaml has the key \'<<\' twice (the second one at line 4), so lo lint does not check services.yaml. Write each key once.'
    $'metadata: {x: 1, \'x\': 2}|the map metadata in services.yaml has the key \'x\' twice (the second one at line 1), so lo lint does not check services.yaml. Write each key once.'
    $'metadata: {1: a, "1": b}|the map metadata in services.yaml has the key \'1\' twice (the second one at line 1), so lo lint does not check services.yaml. Write each key once.'
    $'metadata: {x: 1, ! x: 2}|the map metadata in services.yaml has the key \'x\' twice (the second one at line 1), so lo lint does not check services.yaml. Write each key once.'
    $'metadata: {? [1] : a, ? [2] : b}|the map metadata in services.yaml has the key \'\' twice (the second one at line 1), so lo lint does not check services.yaml. Write each key once.'
    $'metadata: {? {a: 1, a: 2} : v}|the map metadata. in services.yaml has the key \'a\' twice (the second one at line 1), so lo lint does not check services.yaml. Write each key once.'
    $'? {a: 1, a: 2}\n: v\nservices:\n  app: {}|the map in a key of the top-level map in services.yaml has the key \'a\' twice (the second one at line 1), so lo lint does not check services.yaml. Write each key once.'
    $'"": {a: 1, a: 2}\nservices:\n  app: {}|the map under the empty key of the top-level map in services.yaml has the key \'a\' twice (the second one at line 1), so lo lint does not check services.yaml. Write each key once.'
    $'metadata: {"a\\0b": 1, "a\\0b": 2}\nservices:\n  app: {}|a map in services.yaml has a key twice (the second one at line 1). The key or the path of the map holds a NUL character, so lo lint does not check services.yaml. Write each key once.'
    $'metadata:\n  "a\\0b":\n    x: 1\n    x: 2\nservices:\n  app: {}|a map in services.yaml has a key twice (the second one at line 4). The key or the path of the map holds a NUL character, so lo lint does not check services.yaml. Write each key once.'
    $'metadata: {"a\\0b": 1, c: 1, c: 2}\nservices:\n  app: {}|the map metadata in services.yaml has the key \'c\' twice (the second one at line 1), so lo lint does not check services.yaml. Write each key once.'
    $'services: {}\nservices: {}|the top-level map in services.yaml has the key \'services\' twice (the second one at line 2), so lo lint does not check services.yaml. Write each key once.'
    $'services:\n  app:\n    patches: [{a: 1, a: 2}]|the map services.app.patches.0 in services.yaml has the key \'a\' twice (the second one at line 3), so lo lint does not check services.yaml. Write each key once.'
    $'metadata:\n  a:\n    b: {q: 1, q: 2}\n    p: 1\n    p: 2|the map metadata.a in services.yaml has the key \'p\' twice (the second one at line 5), so lo lint does not check services.yaml. Write each key once.'
    $'metadata:\n  m: {k: 1, k: 2}\n  n: {j: 1, j: 2}|the map metadata.m in services.yaml has the key \'k\' twice (the second one at line 2), so lo lint does not check services.yaml. Write each key once.'
    $'metadata:\n  m:\n    k: 1\n    j: 2\n    j: 3\n    k: 4|the map metadata.m in services.yaml has the key \'j\' twice (the second one at line 5), so lo lint does not check services.yaml. Write each key once.'
    $'metadata:\n  m:\n    k: 1\n    k: 2\n    k: 3|the map metadata.m in services.yaml has the key \'k\' twice (the second one at line 4), so lo lint does not check services.yaml. Write each key once.'
    $'metadata: {n: &k 1, m: {k: 1, *k : 2}}|the map metadata.m in services.yaml has the key \'k\' twice (the second one at line 1), so lo lint does not check services.yaml. Write each key once.'
    $'metadata: {~: 1, null: 2}|'
    $'metadata: {&k x: 1, *k : 2}|'
    $'services: {}\n---\nmetadata: {k: 1, k: 2}|'
    $'metadata: {x: !!null {a: 1, a: 2}, y: !!null [{b: 1, b: 2}]}\nservices:\n  app: {}|'
    $'metadata: !!str {a: 1, a: 2}|the map metadata in services.yaml has the key \'a\' twice (the second one at line 1), so lo lint does not check services.yaml. Write each key once.'
  )
  printf "docker_build('x', '.')\n" > "${BATS_TEST_TMPDIR}/Tiltfile"
  for row in "${rows[@]}"; do
    file="${row%%|*}"
    want="${row#*|}"
    printf '%s\n' "${file}" > "${BATS_TEST_TMPDIR}/services.yaml"
    run --separate-stderr lint::services
    if [[ -z "${want}" ]]; then
      [ "${status}" -eq 0 ] && [ -z "${stderr}" ] || { echo "${file}: status ${status}, stderr: ${stderr}"; return 1; }
      continue
    fi
    [ "${status}" -eq 1 ] || { echo "${want}: status ${status}"; return 1; }
    [ "${stderr}" = "[error]   ${want}
[error]   1 services.yaml/lok8s.yaml validation error(s)" ] || { echo "stderr: ${stderr}"; echo "want: ${want}"; return 1; }
    run --separate-stderr lint::drift
    [ "${status}" -eq 0 ] && [ -z "${output}${stderr}" ] || { echo "drift of ${want}: ${output}${stderr}"; return 1; }
  done
}

# A key that is a map or a list stops lint after the check of the keys
# twice and before the merge keys: Tilt reads services.yaml with yaml.v2,
# which stops on such a key (invalid map key). The error names the line of
# the first such key in the order of the file, also of a key in a key or in
# a list, and lint::drift prints nothing then. A key with the tag !!str is
# such a key, and so is a key in the root map of a document with the tag
# !!null. Two such keys in one map are a key twice first. The rows that
# pass: a key with the tag !!null and an alias key (yq gives no map or list
# for them), a key in a map with the tag !!null (yq does not walk into it),
# and a key in the second document. Tilt stops on the first three of these
# too, a residual that both twins share. Go twin:
# TestServicesRefusesAKeyThatIsAMapOrAList (internal/lint/services_test.go).
# The check comes before the merge keys: a merge list that Tilt refuses
# after such a key is not named.
@test "lint::services refuses a key that is a map or a list, and lint::drift skips it" {
  bats_require_minimum_version 1.5.0
  local row file want
  local key="is a map or a list, and Tilt stops on such a key (invalid map key), so lo lint does not check services.yaml. Write the key as text."
  local -a rows=(
    $'{a: 1}: x\nservices:\n  app: {}|a key in services.yaml at line 1 '"${key}"
    $'services:\n  app: {}\n? a: 1\n  b: 2\n: v|a key in services.yaml at line 3 '"${key}"
    $'metadata:\n  [a, b]: v|a key in services.yaml at line 2 '"${key}"
    $'services:\n  app:\n    patches: [{{a: 1}: v}]|a key in services.yaml at line 3 '"${key}"
    $'metadata:\n  ? {x: [1],\n     ? [2] : 3}\n  : v|a key in services.yaml at line 2 '"${key}"
    $'metadata:\n  m: {[a]: 1}\n  n: {{b: 2}: 1}|a key in services.yaml at line 2 '"${key}"
    $'metadata: {!!str {a: 1}: v}|a key in services.yaml at line 1 '"${key}"
    $'metadata: {{}: v}|a key in services.yaml at line 1 '"${key}"
    $'--- !!null\nmetadata: {[a]: 1}\nservices:\n  app: {}|a key in services.yaml at line 2 '"${key}"
    $'metadata: {? [1] : a, ? [2] : b}|the map metadata in services.yaml has the key \'\' twice (the second one at line 1), so lo lint does not check services.yaml. Write each key once.'
    $'metadata: {!!null {a: 1}: v}\nservices:\n  app: {}|'
    $'metadata: {n: &m {k: 1}, *m : x}\nservices:\n  app: {}|'
    $'metadata: !!null {x: {[a]: 1}}\nservices:\n  app: {}|'
    $'services: {}\n---\nmetadata: {[a]: 1}|'
    $'a: &a {k: 1}\n{x: 1}: y\nservices:\n  app: {<<: [*a, 5]}|a key in services.yaml at line 2 '"${key}"
  )
  printf "docker_build('x', '.')\n" > "${BATS_TEST_TMPDIR}/Tiltfile"
  for row in "${rows[@]}"; do
    file="${row%%|*}"
    want="${row#*|}"
    printf '%s\n' "${file}" > "${BATS_TEST_TMPDIR}/services.yaml"
    run --separate-stderr lint::services
    if [[ -z "${want}" ]]; then
      [ "${status}" -eq 0 ] && [ -z "${stderr}" ] || { echo "${file}: status ${status}, stderr: ${stderr}"; return 1; }
      continue
    fi
    [ "${status}" -eq 1 ] || { echo "${want}: status ${status}"; return 1; }
    [ "${stderr}" = "[error]   ${want}
[error]   1 services.yaml/lok8s.yaml validation error(s)" ] || { echo "stderr: ${stderr}"; echo "want: ${want}"; return 1; }
    run --separate-stderr lint::drift
    [ "${status}" -eq 0 ] && [ -z "${output}${stderr}" ] || { echo "drift of ${want}: ${output}${stderr}"; return 1; }
  done
}

# A key twice in the root map of a document with the tag !!null: the check
# of the keys twice does not read the keys of such a root (yq reads it as a
# list of the keys and the values in it), and lint names each key of it
# once, as Tilt reads one entry. Go twin:
# TestServicesNamesEachKeyOfANullRootOnce (internal/lint/services_test.go).
@test "lint::services names each key of a root with the tag !!null once" {
  bats_require_minimum_version 1.5.0
  printf '%s\n' '!!null {foo: 1, foo: 2, services: {app: {}}}' > "${BATS_TEST_TMPDIR}/services.yaml"
  printf "docker_build('x', '.')\n" > "${BATS_TEST_TMPDIR}/Tiltfile"
  run --separate-stderr lint::services
  [ "${status}" -eq 1 ]
  [ "${stderr}" = "[error]   services.yaml: unknown top-level key 'foo' "$'\xe2\x80\x94'" allowed: apiVersion, kind, metadata, registry, defaults, services
[error]   1 services.yaml/lok8s.yaml validation error(s)" ]
}

# lint reads the first document of services.yaml, as the Go twin does: the
# second document here holds a service whose fields Tilt refuses, a
# registry that is a list, a key "<<" in quotes that reads itself, a merge
# cycle and a merge value that is not a map. The first document has a
# merge key, so the merge checks run.
# Go twin: TestServicesReadsTheFirstDocument (internal/lint/services_test.go).
@test "lint::services and lint::drift read the first document of services.yaml" {
  bats_require_minimum_version 1.5.0
  printf '%s' $'defaults: &d {build: true}\nservices:\n  app:\n    <<: *d\n    watch: [a]\n    image: a.example/x:1\n---\nservices: &s {app: {"<<": *s}, web: {watch: x, build: 5, image: ""}}\nregistry: [x]\nc: &c {<<: *c}\nv: {<<: 5}\n' > "${BATS_TEST_TMPDIR}/services.yaml"
  printf "docker_build('x', '.')\n" > "${BATS_TEST_TMPDIR}/Tiltfile"
  run --separate-stderr lint::services
  [ "${status}" -eq 0 ] && [ -z "${stderr}" ] || { echo "status ${status}, stderr: ${stderr}"; return 1; }
  run --separate-stderr lint::drift
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *'services.yaml declares 1 service(s)'* ]] || { echo "drift stderr: ${stderr}"; return 1; }
}

# lint reads each field of services.yaml in the first document: the second
# document here gives each field a value that flips its check (a boolean, a
# text that Tilt reads as a boolean, a text in place of a list, a second
# scalar, a second path). lint prints the same lines with and without it.
# Go twin: TestServicesReadsTheFieldsOfTheFirstDocument
# (internal/lint/services_test.go).
@test "lint::services and lint::drift read the fields of the first document only" {
  bats_require_minimum_version 1.5.0
  local want got doc0=$'services:\n  app:\n    build: maybe\n    path: ./src\n    dockerfile: [x]\n    watch: x\n' doc2=$'---\nservices:\n  app:\n    build: true\n    path: yes\n    dockerfile: prod\n    watch: y\n'
  mkdir -p "${BATS_TEST_TMPDIR}/src"
  printf 'kind: App\nbuild:\n  context: .\n' > "${BATS_TEST_TMPDIR}/src/lok8s.yaml"
  printf '# redundant\n' > "${BATS_TEST_TMPDIR}/src/Tiltfile"
  printf '%s' "${doc0}" > "${BATS_TEST_TMPDIR}/services.yaml"
  run --separate-stderr lint::services
  want="${status}|${output}|${stderr}"
  [[ "${stderr}" == *"[error]   lok8s.yaml (app): unknown key 'kind' "* ]] || { echo "stderr: ${stderr}"; return 1; }
  [[ "${stderr}" == *"[error]   4 services.yaml/lok8s.yaml validation error(s)" ]] || { echo "stderr: ${stderr}"; return 1; }
  run --separate-stderr lint::drift
  want+="|${status}|${output}|${stderr}"
  [[ "${stderr}" == *"[warn]   app: ./src/Tiltfile is redundant "* ]] || { echo "stderr: ${stderr}"; return 1; }
  printf '%s' "${doc0}${doc2}" > "${BATS_TEST_TMPDIR}/services.yaml"
  run --separate-stderr lint::services
  got="${status}|${output}|${stderr}"
  run --separate-stderr lint::drift
  got+="|${status}|${output}|${stderr}"
  [[ "${got}" == "${want}" ]] || { printf 'with a second document:\n%s\nwant the lines of the first document alone:\n%s\n' "${got}" "${want}"; return 1; }
}

# An anchor whose value holds an alias of itself: yaml.v2, which Tilt reads
# services.yaml with, stops on the file ("anchor 'x' value contains
# itself"). Each such anchor is one error, in the order of the document,
# also for an alias in a key and for an anchor on the whole document, and
# lint goes on with the other checks. An alias after an inner anchor of the
# same name, and an alias of an earlier anchor, are no error, also when the
# alias is the next node after the anchored node. A merge key
# that does not read itself does not stop lint: a merge key outside the
# anchor, a merge key of an earlier map, and an inline merge map. Go twin:
# TestServicesRefusesAnAliasThatContainsItself (internal/lint/services_test.go).
@test "lint::services refuses an anchor whose value holds an alias of itself" {
  bats_require_minimum_version 1.5.0
  local row file e want n
  _self() { printf "the value of the anchor &%s holds the alias *%s, and Tilt stops on such a file (anchor '%s' value contains itself). Remove the alias." "$1" "$1" "$1"; }
  local -a rows=(
    $'services:\n  app:\n    watch: &w [*w]|w'
    'registry: &r {endpoint: *r}|r'
    'metadata: {a: &a [&b [*b], *a]}|a b'
    'metadata: {d: &d {*d: 1}}|d'
    'metadata: {w: &w [*w, {x: *w}]}|w'
    'metadata: {z: &z [*z], a: &a [*a]}|z a'
    'metadata: {a: &x [*x], b: &x [*x]}|x'
    $'&r\nmetadata: {self: *r}|r'
    'metadata: {c: &c {k: &c [1], j: *c}}|'
    'metadata: {x: &x [1], y: [*x, *x]}|'
    'metadata: {l: [&a [1], *a]}|'
    'metadata: {s: &s {a: &a {x: *s}}, m: {<<: *a}}|s'
    'metadata: {m: &m {k: 1}, s: &s {x: *s, w: {<<: *m}}}|s'
    'metadata: {s: &s {w: {<<: {y: *s}}}}|s'
  )
  for row in "${rows[@]}"; do
    file="${row%|*}"
    printf '%s\n' "${file}" > "${BATS_TEST_TMPDIR}/services.yaml"
    want="" n=0
    for e in ${row##*|}; do
      want+="${want:+$'\n'}[error]   services.yaml: $(_self "${e}")"
      n=$(( n + 1 ))
    done
    run --separate-stderr lint::services
    if (( n == 0 )); then
      [ "${status}" -eq 0 ] && [ -z "${stderr}" ] || { echo "${file}: status ${status}, stderr: ${stderr}"; return 1; }
    else
      want+=$'\n'"[error]   ${n} services.yaml/lok8s.yaml validation error(s)"
      [ "${status}" -eq 1 ] && [ "${stderr}" = "${want}" ] || { echo "${file}: status ${status}"; echo "stderr: ${stderr}"; echo "want: ${want}"; return 1; }
    fi
  done

  # With another error: the anchor comes first, and lint goes on.
  printf 'registry:\n  parallel: &p [*p]\n' > "${BATS_TEST_TMPDIR}/services.yaml"
  run --separate-stderr lint::services
  [ "${status}" -eq 1 ]
  [ "${stderr}" = "[error]   services.yaml: $(_self p)
[error]   services.yaml: registry.parallel must be a non-negative integer in digits, got a list
[error]   2 services.yaml/lok8s.yaml validation error(s)" ]
}

# A per-service lok8s.yaml with an anchor whose value holds an alias of
# itself: Tilt stops on it as on such a services.yaml. Each such anchor is
# one error, in the order of the document, and lint checks nothing else in
# that file (an unknown key here). A yq path read through the merge key of
# the second row recurses until the memory runs out. The same file without
# the alias gets the error of the key, and an alias of an earlier anchor is
# no error. A map with a key twice stops the file before this check, also
# when an anchor of itself comes first: yq keeps one entry of the key, so
# the walk would not see the others, and a read through the merge key of
# the eighth row recurses until the memory runs out. Go twin:
# TestLok8sYAMLRefusesAnAliasThatContainsItself
# (internal/lint/services_test.go).
@test "lint::lok8s_yaml refuses an anchor whose value holds an alias of itself, and checks nothing else in the file" {
  bats_require_minimum_version 1.5.0
  local row file rest other e want n
  _self() { printf "lok8s.yaml (app): the value of the anchor &%s holds the alias *%s, and Tilt stops on such a file (anchor '%s' value contains itself). Remove the alias." "$1" "$1" "$1"; }
  local -a rows=(
    $'build: &b {context: ., watch: [*b]}@@b@@'
    $'components:\n  - &c\n    <<: *c\n    name: x\n    build: {context: .}@@c@@'
    $'build: &b {context: ., watch: [*b]}\nports: &p [*p]@@b p@@'
    $'kind: App\nbuild: &b {watch: [*b]}@@b@@'
    $'kind: App\nbuild: {context: .}@@@@lok8s.yaml (app): unknown key \'kind\' \xe2\x80\x94 allowed: build, ports, links, workloads, tilt, components'
    $'build: &b {context: .}\nlinks: [*b]@@@@'
    $'build: &b {watch: [*b]}\nbuild: {context: .}@@@@the top-level map in lok8s.yaml (app) has the key \'build\' twice (the second one at line 2), so lo lint does not check lok8s.yaml (app). Write each key once.'
    $'components:\n  - &c {<<: *c, <<: {}, name: x}@@@@the map components.0 in lok8s.yaml (app) has the key \'<<\' twice (the second one at line 2), so lo lint does not check lok8s.yaml (app). Write one merge key with a list that puts the later map first: \'<<: *a\' and \'<<: *b\' become \'<<: [*b, *a]\'.'
    $'build: &b {watch: [*b]}\nports: [1]\nports: [2]@@@@the top-level map in lok8s.yaml (app) has the key \'ports\' twice (the second one at line 3), so lo lint does not check lok8s.yaml (app). Write each key once.'
  )
  mkdir -p "${BATS_TEST_TMPDIR}/app"
  printf 'services:\n  app: {}\n' > "${BATS_TEST_TMPDIR}/services.yaml"
  for row in "${rows[@]}"; do
    file="${row%%@@*}"
    rest="${row#*@@}"
    other="${rest#*@@}"
    printf '%s\n' "${file}" > "${BATS_TEST_TMPDIR}/app/lok8s.yaml"
    want="" n=0
    for e in ${rest%%@@*}; do
      want+="${want:+$'\n'}[error]   $(_self "${e}")"
      n=$(( n + 1 ))
    done
    if [[ -n "${other}" ]]; then
      want+="${want:+$'\n'}[error]   ${other}"
      n=$(( n + 1 ))
    fi
    run --separate-stderr lint::services
    if (( n == 0 )); then
      [ "${status}" -eq 0 ] && [ -z "${stderr}" ] || { echo "${file}: status ${status}, stderr: ${stderr}"; return 1; }
    else
      want+=$'\n'"[error]   ${n} services.yaml/lok8s.yaml validation error(s)"
      [ "${status}" -eq 1 ] && [ "${stderr}" = "${want}" ] || { echo "${file}: status ${status}"; echo "stderr: ${stderr}"; echo "want: ${want}"; return 1; }
    fi
  done
}

# lint::lok8s_yaml reads a per-service lok8s.yaml as Tilt reads it with
# read_yaml (lint::_lok8s_read): through the merge keys in the order of
# yaml.v2 (a merge list from its first map, a later entry over an earlier
# one, a key << with a tag as a key), through an alias, and the one document
# that is not null. A merge key that Tilt refuses, a merge list that defines
# an anchor, a map with a key twice, more than one document that is not
# null, and a merge chain that doubles 13 times (more map reads than the
# bound, as in services.yaml) are each one error, and lint checks nothing
# else in that file. A key twice comes first, in each document of the file
# (the first one in the order of the file, also before a NUL character in a
# key of a later document): before an alias of an anchor in another document
# and before the count of the documents. Then each alias name of an anchor
# in another document is one error, before the count of the documents. An
# alias of an anchor in its own document after a null document is no
# problem. A map with the tag !!null is a null document, and its own keys
# are not checked, but the maps in it are: yq reads such a root as a list of
# the keys and the values in it. A component without a name is named by its
# index. The last row: Tilt stops on a document that does not parse, but
# lint has no check of the YAML syntax, and both twins read the documents
# before it. Go twin: TestLok8sYAMLReadsTheFileAsTilt
# (internal/lint/services_test.go).
#
# A key that is a map or a list is one error after a key twice, in each
# document of the file, also in a document that is a map with the tag
# !!null (lint::_complex_keys), and before the count of the documents. When
# no document is left that is not null, lint reads the document 0 of yq,
# the first document that is not empty: the keys of a map with the tag
# !!null, each key once, and no key of a null, of a document !!null or of
# a list.
# An empty document with an anchor is not empty there: yq gives it as the
# document 0. The key checks do not read a document that is an alias: its
# anchor is in another document, and lint names that alias. A key that is
# a map or a list comes before such an alias.
@test "lint::lok8s_yaml reads the file as Tilt reads it" {
  bats_require_minimum_version 1.5.0
  local row file rest want n line
  local chain="a0: &a0 {x: 1}" i
  for (( i = 1; i <= 13; i++ )); do
    chain+=$'\n'"a${i}: &a${i} {<<: [*a$(( i - 1 )), *a$(( i - 1 ))]}"
  done
  local -a lines=()
  local docs="lok8s.yaml (app): the file has more than one YAML document that is not null, and Tilt stops on such a file (expected a yaml document but found a yaml stream). Keep one document."
  local noname="lok8s.yaml (app): components[0] is missing required 'name'"
  local twice="the top-level map in lok8s.yaml (app) has the key 'build' twice (the second one at line"
  local foreign="names an anchor of another YAML document, and Tilt stops on such a file"
  local put="Put the anchor in the document of the alias."
  local key="is a map or a list, and Tilt stops on such a key (invalid map key), so lo lint does not check lok8s.yaml (app). Write the key as text."
  local foo="lok8s.yaml (app): unknown key 'foo' "$'\xe2\x80\x94'" allowed: build, ports, links, workloads, tilt, components"
  local nobuild="lok8s.yaml (app): 'build' is required (or use 'components')"
  local -a rows=(
    "${chain}"$'\nbuild: {<<: *a13}@@the merge keys (<<) in lok8s.yaml (app) need more than 10000 map reads, so lo lint does not check lok8s.yaml (app). Merge fewer maps.'
    $'<<: {components: [{name: x}]}\nlinks: []@@lok8s.yaml (app): components[x] is missing required \'build\''
    $'components:\n  - <<: {name: x, build: {context: .}}'
    $'components:\n  - <<: [{name: x}, {name: ""}]\n    build: {context: .}'
    $'components:\n  - <<: [{name: ""}, {name: x}]@@'"${noname}"$'@@lok8s.yaml (app): components[0] is missing required \'build\''
    $'components:\n  - name: ""\n    <<: {name: x}\n    build: {context: .}'
    $'components:\n  - <<: {name: x}\n    name: ""\n    build: {context: .}@@'"${noname}"
    $'build: {context: .}\n! <<: {links: []}@@lok8s.yaml (app): unknown key \'<<\' \xe2\x80\x94 allowed: build, ports, links, workloads, tilt, components'
    $'workloads: &c [{name: x}]\ncomponents: *c@@lok8s.yaml (app): components[x] is missing required \'build\''
    $'components:\n  - kind: x\n    build: {context: .}@@'"${noname}"$'@@lok8s.yaml (app): components[0].kind unknown \xe2\x80\x94 allowed: name, build, ports, workloads, links'
    $'<<: 1\nbuild: {context: .}@@a merge key (<<) in lok8s.yaml (app) has a value that is not a map, an alias of a map or a list of maps, so lo lint does not check lok8s.yaml (app). Correct the merge key.'
    $'<<: [&a {build: {context: .}}]@@a merge list (<<: [...]) in lok8s.yaml (app) defines the anchor &a, so lo lint does not check lok8s.yaml (app). Define the anchor outside the merge list.'
    $'build: {context: .}\nbuild: {context: x}@@'"${twice} 2), so lo lint does not check lok8s.yaml (app). Write each key once."
    $'build: {context: .}\n---\nkind: App@@'"${docs}"
    $'build: &b {watch: [*b]}\n---\nkind: App@@'"${docs}"
    $'build: {context: .}\nbuild: {context: x}\n---\nkind: App@@'"${twice} 2), so lo lint does not check lok8s.yaml (app). Write each key once."
    $'build: {context: .}\n---\nkind: App\nkind: x@@the top-level map in lok8s.yaml (app) has the key \'kind\' twice (the second one at line 4), so lo lint does not check lok8s.yaml (app). Write each key once.'
    $'build: &a {context: .}\nbuild: {context: x}\nworkloads: [*a]@@'"${twice} 2), so lo lint does not check lok8s.yaml (app). Write each key once."
    $'components:\n  - build: &a {context: .}\n    build: {context: x}\n    name: x\nworkloads: [*a]@@the map components.0 in lok8s.yaml (app) has the key \'build\' twice (the second one at line 3), so lo lint does not check lok8s.yaml (app). Write each key once.'
    $'~\n---\nbuild: &a {context: .}\nbuild: {context: x}\nworkloads: [*a]@@'"${twice} 4), so lo lint does not check lok8s.yaml (app). Write each key once."
    $'&a ~\n---\nbuild: *a\nbuild: {context: .}@@'"${twice} 4), so lo lint does not check lok8s.yaml (app). Write each key once."
    $'&a ~\n---\nbuild: *a@@lok8s.yaml (app): the alias *a '"${foreign} (unknown anchor 'a' referenced). ${put}"
    $'&n ~\n---\nbuild: {context: .}\n---\n*n@@lok8s.yaml (app): the alias *n '"${foreign} (unknown anchor 'n' referenced). ${put}"
    $'&a ~\n---\n&b ~\n---\nbuild: *a\nlinks: *b\nports: *a@@lok8s.yaml (app): the alias *a '"${foreign} (unknown anchor 'a' referenced). ${put}"'@@lok8s.yaml (app): the alias *b '"${foreign} (unknown anchor 'b' referenced). ${put}"
    $'build: &a {context: .}\n---\n*a@@lok8s.yaml (app): the alias *a '"${foreign} (unknown anchor 'a' referenced). ${put}"
    $'~\n---\nbuild: &a {context: .}\nworkloads: [*a]'
    $'~\n---\nbuild: {context: .}\n---\n# a comment'
    $'---\n---\nbuild: {context: .}'
    $'~\n---\nbuild: {context: .}\nbuild: {context: .}@@'"${twice} 4), so lo lint does not check lok8s.yaml (app). Write each key once."
    $'~\n---\nbuild: &b {context: ., watch: [*b]}@@lok8s.yaml (app): the value of the anchor &b holds the alias *b, and Tilt stops on such a file (anchor \'b\' value contains itself). Remove the alias.'
    $'---\n---\nbuild: &b {context: ., watch: [*b]}@@lok8s.yaml (app): the value of the anchor &b holds the alias *b, and Tilt stops on such a file (anchor \'b\' value contains itself). Remove the alias.'
    $'~\n---\nbuild: &b {watch: [*b]}\nports: [1]\nports: [2]@@the top-level map in lok8s.yaml (app) has the key \'ports\' twice (the second one at line 5), so lo lint does not check lok8s.yaml (app). Write each key once.'
    $'~\n---\n<<: 1\nbuild: {context: .}@@a merge key (<<) in lok8s.yaml (app) has a value that is not a map, an alias of a map or a list of maps, so lo lint does not check lok8s.yaml (app). Correct the merge key.'
    $'build: {context: .}\nbuild: {context: x}\n---\nkind: App\nkind: x@@'"${twice} 2), so lo lint does not check lok8s.yaml (app). Write each key once."
    $'build: {context: .}\nbuild: {context: x}\n---\nm: {"a\\0b": 1, "a\\0b": 2}@@'"${twice} 2), so lo lint does not check lok8s.yaml (app). Write each key once."
    $'build: {context: .}\n---\nm: {"a\\0b": 1, "a\\0b": 2}@@a map in lok8s.yaml (app) has a key twice (the second one at line 3). The key or the path of the map holds a NUL character, so lo lint does not check lok8s.yaml (app). Write each key once.'
    $'!!null {links: 1, links: 2}\n---\nbuild: {context: .}'
    $'!!null {m: {a: 1, a: 2}}\n---\nbuild: {context: .}@@the map m in lok8s.yaml (app) has the key \'a\' twice (the second one at line 1), so lo lint does not check lok8s.yaml (app). Write each key once.'
    $'!!null [{a: 1, a: 2}]\n---\nbuild: {context: .}@@the map 0 in lok8s.yaml (app) has the key \'a\' twice (the second one at line 1), so lo lint does not check lok8s.yaml (app). Write each key once.'
    $'!!null {{a: 1, a: 2}: x}\n---\nbuild: {context: .}@@the map in a key of the top-level map in lok8s.yaml (app) has the key \'a\' twice (the second one at line 1), so lo lint does not check lok8s.yaml (app). Write each key once.'
    $'build: {context: .}\n{a: 1}: x@@a key in lok8s.yaml (app) at line 2 '"${key}"
    $'~\n---\nbuild: {context: .}\n[a]: x@@a key in lok8s.yaml (app) at line 4 '"${key}"
    $'build: {context: .}\n---\n[a]: x@@a key in lok8s.yaml (app) at line 3 '"${key}"
    $'!!null {[a]: x}\n---\nbuild: {context: .}@@a key in lok8s.yaml (app) at line 1 '"${key}"
    $'build: {context: .}\nbuild: {context: x}\n{a: 1}: x@@'"${twice} 2), so lo lint does not check lok8s.yaml (app). Write each key once."
    $'build: {context: .}\nx: &q 1\n---\n{a: 1}: *q@@a key in lok8s.yaml (app) at line 4 '"${key}"
    $'x: &a !!null {[k]: 1}\nbuild: {context: .}\n---\n*a@@lok8s.yaml (app): the alias *a '"${foreign} (unknown anchor 'a' referenced). ${put}"
    $'x: !!null {y: &a {k: 1, k: 2}}\nbuild: {context: .}\n---\n*a@@lok8s.yaml (app): the alias *a '"${foreign} (unknown anchor 'a' referenced). ${put}"
    $'!!null {build: {context: .}, foo: 1}@@'"${foo}"
    $'---\n---\n!!null {build: {context: .}, foo: 1}@@'"${foo}"
    $'!!null {build: {context: .}, foo: 1, foo: 2}@@'"${foo}"
    $'!!null {components: [{name: x, build: {context: .}}], foo: 1, foo: 2}@@'"${foo}"
    $'~\n---\n!!null {build: {context: .}, foo: 1}@@'"${nobuild}"
    $'!!null\n---\n!!null {build: {context: .}, foo: 1}@@'"${nobuild}"
    $'--- &a\n---\n!!null {build: {context: .}}@@'"${nobuild}"
    $'--- &a\n---\nbuild: {context: .}'
    $'!!null [{build: {context: .}}]@@'"${nobuild}"
    $'build: {context: .}\n---\n{bad: ['
  )
  mkdir -p "${BATS_TEST_TMPDIR}/app"
  printf 'services:\n  app: {}\n' > "${BATS_TEST_TMPDIR}/services.yaml"
  for row in "${rows[@]}"; do
    file="${row%%@@*}" rest=""
    [[ "${row}" != *@@* ]] || rest="${row#*@@}"
    printf '%s\n' "${file}" > "${BATS_TEST_TMPDIR}/app/lok8s.yaml"
    want="" n=0
    if [[ -n "${rest}" ]]; then
      mapfile -t lines <<< "${rest//@@/$'\n'}"
      for line in "${lines[@]}"; do
        want+="[error]   ${line}"$'\n'
        n=$(( n + 1 ))
      done
    fi
    run --separate-stderr lint::services
    if (( n == 0 )); then
      [ "${status}" -eq 0 ] && [ -z "${stderr}" ] || { echo "${file}: status ${status}, stderr: ${stderr}"; return 1; }
    else
      want+="[error]   ${n} services.yaml/lok8s.yaml validation error(s)"
      [ "${status}" -eq 1 ] && [ "${stderr}" = "${want}" ] || { echo "${file}: status ${status}"; echo "stderr: ${stderr}"; echo "want: ${want}"; return 1; }
    fi
  done
}

# A document end marker (`...`) before more text: yq starts a new document
# there, and yaml.v3 stops with a parse error and keeps the documents before
# it, so the twins read other documents (a row of the deviations catalogue
# in docs/reference/go-migration.md). Each twin holds its own reads: here
# each document of yq. Go twin: TestLok8sYAMLDocumentEndMarker
# (internal/lint/services_test.go).
@test "lint::lok8s_yaml and a document end marker" {
  bats_require_minimum_version 1.5.0
  local file docs="[error]   lok8s.yaml (app): the file has more than one YAML document that is not null, and Tilt stops on such a file (expected a yaml document but found a yaml stream). Keep one document."
  mkdir -p "${BATS_TEST_TMPDIR}/app"
  printf 'services:\n  app: {}\n' > "${BATS_TEST_TMPDIR}/services.yaml"
  printf 'build: {context: .}\n...\nkind: App\n' > "${BATS_TEST_TMPDIR}/app/lok8s.yaml"
  run --separate-stderr lint::services
  [ "${status}" -eq 1 ] && [ "${stderr}" = "${docs}"$'\n''[error]   1 services.yaml/lok8s.yaml validation error(s)' ] || { echo "status ${status}, stderr: ${stderr}"; return 1; }
  for file in $'~\n...\nbuild: {context: .}' $'build: {context: .}\n...'; do
    printf '%s\n' "${file}" > "${BATS_TEST_TMPDIR}/app/lok8s.yaml"
    run --separate-stderr lint::services
    [ "${status}" -eq 0 ] && [ -z "${stderr}" ] || { echo "${file}: status ${status}, stderr: ${stderr}"; return 1; }
  done
}

# A failed spec::merge_order (each merge list in reverse order) stops the
# read of a lok8s.yaml with one error. Before, the reads got no text, and
# lint said that the file has no build. lint::drift then reads the file as
# one with no components and checks the label of the service name. The Go
# twin reads the document with yaml.v3 and has no such step.
@test "lint::lok8s_yaml stops when yq cannot put the merge lists in order" {
  bats_require_minimum_version 1.5.0
  mkdir -p "${BATS_TEST_TMPDIR}/app/deploy"
  printf 'services:\n  app: {}\n' > "${BATS_TEST_TMPDIR}/services.yaml"
  printf 'components:\n  - {name: api, build: {context: .}}\n' > "${BATS_TEST_TMPDIR}/app/lok8s.yaml"
  printf 'metadata:\n  labels:\n    lok8s.dev/name: api\n' > "${BATS_TEST_TMPDIR}/app/deploy/d.yaml"
  run --separate-stderr lint::services
  [ "${status}" -eq 0 ] && [ -z "${stderr}" ] || { echo "status ${status}, stderr: ${stderr}"; return 1; }
  spec::merge_order() { return 1; }
  run --separate-stderr lint::services
  [ "${status}" -eq 1 ] && [ "${stderr}" = "[error]   lok8s.yaml (app): yq cannot reverse the merge lists (<<: [...]) of the file, which lo lint does to read them in the order of Tilt, so lo lint does not check lok8s.yaml (app). Check the merge lists of the file.
[error]   1 services.yaml/lok8s.yaml validation error(s)" ] || { echo "status ${status}, stderr: ${stderr}"; return 1; }
  run lint::drift
  assert_success
  assert_output --partial "no 'lok8s.dev/name: app' label found in"
}

# lint::drift reads the components of a per-service lok8s.yaml as
# lint::lok8s_yaml does (lint::_lok8s_read): a name from a merge key, a
# name from the first map of a merge list (yq reads the last one),
# components from a merge key and through an alias, and the document after
# a null document. A file with two documents that are not null counts as
# no components, so drift checks the label of the service name, and so
# does a file with a merge chain that doubles 13 times. The route
# names are the lines of yq -r '.components[].name': "null" for a component
# without a name and for a null component, ~ for a name ~, no line for a
# scalar component, and no line after a component that is a list. A row is
# file@@names: the names of all the label warnings of drift, in their
# order, with a space between two names. Go twin:
# TestDriftReadsTheComponentsAsTilt (internal/lint/services_test.go).
@test "lint::drift reads the components of a lok8s.yaml as Tilt reads them" {
  local row file want
  local -a names=()
  local chain="a0: &a0 {x: 1}" i
  for (( i = 1; i <= 13; i++ )); do
    chain+=$'\n'"a${i}: &a${i} {<<: [*a$(( i - 1 )), *a$(( i - 1 ))]}"
  done
  local -a rows=(
    $'components:\n  - <<: {name: api, build: {context: .}}@@'
    $'components:\n  - <<: [{name: api, build: {context: .}}, {name: web}]@@'
    $'<<: {components: [{name: api, build: {context: .}}]}@@'
    $'~\n---\ncomponents:\n  - {name: api, build: {context: .}}@@'
    $'workloads: &c [{name: api, build: {context: .}}]\ncomponents: *c@@'
    $'components:\n  - {name: api, build: {context: .}}\n---\nx: 1@@app'
    "${chain}"$'\ncomponents: [{<<: *a13, name: api, build: {context: .}}]@@app'
    $'components:\n  - {build: {context: .}}@@null'
    $'components:\n  - {name: ~, build: {context: .}}@@~'
    $'components:\n  - ~\n  - {name: api, build: {context: .}}@@null'
    $'components:\n  - x\n  - {name: web, build: {context: .}}@@web'
    $'components:\n  - [a]\n  - {name: web, build: {context: .}}@@'
  )
  mkdir -p "${BATS_TEST_TMPDIR}/app/deploy"
  printf 'services:\n  app: {}\n' > "${BATS_TEST_TMPDIR}/services.yaml"
  printf 'metadata:\n  labels:\n    lok8s.dev/name: api\n' > "${BATS_TEST_TMPDIR}/app/deploy/d.yaml"
  for row in "${rows[@]}"; do
    file="${row%%@@*}" want="${row#*@@}"
    printf '%s\n' "${file}" > "${BATS_TEST_TMPDIR}/app/lok8s.yaml"
    run lint::drift
    assert_success
    mapfile -t names < <(sed -n "s/.*no 'lok8s\.dev\/name: \(.*\)' label found in .* will silently drop these manifests.*/\1/p" <<< "${output}")
    [ "${names[*]}" = "${want}" ] || { echo "${file}: label warnings '${names[*]}', want '${want}'"; echo "${output}"; return 1; }
  done
}

# lint::_no_alias_loop decides whether lint::_alias_walk runs its pass of
# yq. It must never skip a walk that finds something. For each file of
# tests/fixtures/alias-walk/fixtures.txt and two merge chains that double
# 13 times, and for each document of the file, the walk with the check
# (the default) prints what the walk without it prints (the control: the
# check never says skip). The anchors of self and the status of merge are
# the same, and a skip of the check gets nothing from the control. Both
# kinds of file must occur: a skip, and a file that the walk reports. Go
# twin: none, the binary has no such check.
@test "lint::_no_alias_loop never skips a walk that finds something" {
  local f="${BATS_TEST_TMPDIR}/fixture.yaml" text="" line fixture chain i doc ndocs
  local on_self off_self on_merge off_merge skip skips=0 found=0
  local -a fixtures=()
  while IFS= read -r line; do
    if [[ "${line}" == %% ]]; then
      fixtures+=("${text}")
      text=""
      continue
    fi
    text+="${text:+$'\n'}${line}"
  done < "${BATS_TEST_DIRNAME}/../fixtures/alias-walk/fixtures.txt"
  [[ -z "${text}" ]] || fixtures+=("${text}")
  unset 'fixtures[0]'
  chain="a0: &a0 {x: 1}"
  for (( i = 1; i <= 13; i++ )); do
    chain+=$'\n'"a${i}: &a${i} {<<: [*a$(( i - 1 )), *a$(( i - 1 ))]}"
  done
  fixtures+=("${chain}"$'\nservices:\n  app: {<<: *a13}' "${chain}"$'\nbuild: {<<: *a13}')
  (( ${#fixtures[@]} > 90 ))
  eval "$(declare -f lint::_no_alias_loop | sed '1s/^lint::_no_alias_loop /_test_no_alias_loop /')"
  for fixture in "${fixtures[@]}"; do
    printf '%s\n' "${fixture}" > "${f}"
    # The number of the last document, as yq gives it: the walk and the
    # check select the documents by that number. A --- at the start, also
    # two of them, starts no new document; a count of the lines --- does
    # not see that.
    ndocs=$(yq -N 'document_index' "${f}" 2>/dev/null | tail -n 1 || true)
    for (( doc = 0; doc <= ${ndocs:-0}; doc++ )); do
      skip=0
      if _test_no_alias_loop "${f}" "${doc}"; then skip=1; fi
      lint::_no_alias_loop() { _test_no_alias_loop "$@"; }
      on_self=$(lint::_self_aliases "${f}" "${doc}")
      on_merge=0
      lint::_alias_walk "${f}" merge "${doc}" || on_merge=$?
      lint::_no_alias_loop() { return 1; }
      off_self=$(lint::_self_aliases "${f}" "${doc}")
      off_merge=0
      lint::_alias_walk "${f}" merge "${doc}" || off_merge=$?
      if [[ "${on_self}" != "${off_self}" || "${on_merge}" != "${off_merge}" ]] \
        || { (( skip == 1 )) && [[ -n "${off_self}" || "${off_merge}" != 1 ]]; }; then
        echo "document ${doc} of:"; printf '%s\n' "${fixture}"
        echo "skip ${skip}; with the check: self [${on_self}] merge ${on_merge}; without: self [${off_self}] merge ${off_merge}"
        return 1
      fi
      (( skip == 0 )) || skips=$(( skips + 1 ))
      [[ -z "${off_self}" && "${off_merge}" == 1 ]] || found=$(( found + 1 ))
    done
  done
  echo "skips ${skips}, found ${found}"
  (( skips > 0 && found > 0 ))
}

# lint::_alias_walk skips its pass of yq only when lint::_no_alias_loop
# returns 0: the document cannot hold an alias in its own anchor. A file
# without a * or without a & needs no call of yq at all. Else one count of
# yq comes first, and only a count that is not 0 runs the pass: a merge key
# on an alias of a map outside it does not, an alias in its own anchor does
# (also in a later document), a file that yq cannot read does, and so does
# an inner anchor of the same name. With 8 anchored nodes in a chain and no
# alias in its own anchor, the count is 0, and the pass does not run. With
# 9, yq gives 1 with no count, and the pass runs. A row is
# file@@document@@counts@@passes, the calls of yq for lint::_self_aliases
# and then lint::_alias_walk merge. self returns 0 also after a skip. Then
# the count is not made above the cap: 9 anchors in a chain, the last one
# with an alias of itself, give 1 from yq (the cap only; a count would add
# 1 for that anchor), and self finds the anchor. Last, a check that fails
# (status 2) and a check that is missing (127) run the pass on a file
# whose count is 0.
@test "lint::_alias_walk skips its pass of yq when the document cannot hold an alias in its own anchor" {
  local row file doc want_counts want_passes log="${BATS_TEST_TMPDIR}/yq.log" f="${BATS_TEST_TMPDIR}/walk.yaml"
  local eight="" i
  for (( i = 1; i <= 8; i++ )); do
    eight+="$(printf '%*s' $(( (i - 1) * 2 )) '')k${i}: &a${i}"$'\n'
  done
  eight+="$(printf '%*s' 16 '')v: 1"$'\n'"b: *a8"
  local -a rows=(
    $'services: {app: {build: true}}@@0@@0@@0'
    $'services: {app: {host: "*.example.com"}}@@0@@0@@0'
    $'a: &a {x: 1}@@0@@0@@0'
    $'d: &d {build: true}\nservices: {a: {<<: *d}}@@0@@2@@0'
    $'s: &s {app: {<<: *s}}@@0@@2@@2'
    $'~\n---\nb: &b {w: [*b]}@@1@@2@@2'
    $'~\n---\nb: &b {w: [*b]}@@0@@2@@0'
    $'a: &a [*a, {bad: [@@0@@2@@2'
    $'x: &a {b: &a {}, c: *a}@@0@@2@@2'
    "${eight}@@0@@2@@0"
    $'n: &a0\n  '"${eight//$'\n'/$'\n  '}@@0@@2@@2"
  )
  local counts="${BATS_TEST_TMPDIR}/counts.log"
  # The calls of yq go to the log, and the output of each count also to
  # counts.log.
  yq() {
    printf '%s\n' "$*" >> "${log}"
    if [[ "$*" == *'anchor as $a'* ]]; then
      command yq "$@" | tee -a "${counts}"
      return "${PIPESTATUS[0]}"
    fi
    command yq "$@"
  }
  for row in "${rows[@]}"; do
    file="${row%%@@*}" row="${row#*@@}"
    doc="${row%%@@*}" row="${row#*@@}"
    want_counts="${row%%@@*}" want_passes="${row#*@@}"
    printf '%s\n' "${file}" > "${f}"
    : > "${log}"
    run lint::_self_aliases "${f}" "${doc}"
    [ "${status}" -eq 0 ] || { echo "${file}: self status ${status}"; return 1; }
    lint::_alias_walk "${f}" merge "${doc}" || true
    [ "$(grep -c -F 'anchor as $a' "${log}")" -eq "${want_counts}" ] \
      && [ "$(grep -c -F '[(path | length),' "${log}")" -eq "${want_passes}" ] \
      || { echo "${file} (document ${doc}):"; cat "${log}"; return 1; }
  done
  printf '%s\n' $'n: &a0\n  '"${eight//$'\n'/$'\n  '}" | sed 's/v: 1$/v: [*a8]/' > "${f}"
  : > "${counts}"
  run lint::_self_aliases "${f}" 0
  [ "${status}" -eq 0 ] && [ "${output}" = a8 ] && [ "$(cat "${counts}")" = 1 ] \
    || { echo "9 anchors with a loop: self [${output}], counts [$(cat "${counts}")]"; cat "${f}"; return 1; }
  printf 'd: &d {build: true}\nservices: {a: {<<: *d}}\n' > "${f}"
  lint::_no_alias_loop() { return 2; }
  : > "${log}"
  lint::_alias_walk "${f}" merge 0 || true
  [ "$(grep -c -F '[(path | length),' "${log}")" -eq 1 ] || { echo "a check that fails:"; cat "${log}"; return 1; }
  unset -f lint::_no_alias_loop
  : > "${log}"
  lint::_alias_walk "${f}" merge 0 2>/dev/null || true
  [ "$(grep -c -F '[(path | length),' "${log}")" -eq 1 ] || { echo "a check that is missing:"; cat "${log}"; return 1; }
}

# _old_merge_cycle: the merge step of lint::_alias_walk before
# lint::_merge_cycle, the control of the two tests below. For each merged
# node, it reads all the nodes that the node reaches. It reads the arrays
# ends, targets and merges of its caller, and returns 0 when a merge key
# reads itself, else 1.
_old_merge_cycle() {
  local t i m tp
  local -a seen=() todo=() items=()
  for t in "${!merges[@]}"; do
    seen=() todo=("${t}") tp=1
    while (( tp > 0 )); do
      tp=$(( tp - 1 ))
      i=${todo[tp]}
      unset "todo[tp]"
      [[ -z "${seen[i]+set}" ]] || continue
      for (( m = i; m <= ends[i]; m++ )); do
        [[ -z "${seen[m]+set}" ]] || continue
        seen[m]=1
        [[ -z "${targets[m]+set}" ]] || { todo[tp]=${targets[m]}; tp=$(( tp + 1 )); }
      done
    done
    read -ra items <<< "${merges[t]}"
    for m in "${items[@]}"; do
      [[ -z "${seen[m]+set}" ]] || return 0
    done
  done
  return 1
}

# lint::_merge_cycle finds a merge key that reads itself in one search of
# the graph of the aliases. The control is the merge step that the walk had
# before: for each merged node, it reads all the nodes that the node
# reaches. Both run on the arrays of the same walk, for each document of
# the files of tests/fixtures/alias-walk/fixtures.txt, of two merge chains
# that double 13 times, and of 300 files from a generator: maps with
# anchors, merge keys, merge lists, quoted "<<" keys, and aliases in lists
# and in maps with an anchor in them. The generator has its own random
# numbers (a linear congruential generator), so each bash makes the same
# files. The status of the two must be the same. Both kinds of status
# must occur, and the step must run for at least 250 documents. The check
# before the pass (lint::_no_alias_loop) never says skip here: the step runs
# only after a pass, and the check costs one more call of yq. Go twin:
# none, mergeReadsItself did not change.
@test "lint::_merge_cycle gives the status of the read of each merged node" {
  local f="${BATS_TEST_TMPDIR}/merge.yaml" log="${BATS_TEST_TMPDIR}/merge.log" text="" line fixture chain
  local i e k doc ndocs nmaps nent merged closed x y v mx my b seed=7 r=0 ran=0 reads=0 new old
  local -a fixtures=() defs=()
  # The test runs in a subshell without the DEBUG trap of bats: bats runs
  # it before each command, also in functions, and the test then takes
  # about 15 times as long.
  (
    trap - DEBUG
    while IFS= read -r line; do
      if [[ "${line}" == %% ]]; then
        fixtures+=("${text}")
        text=""
        continue
      fi
      text+="${text:+$'\n'}${line}"
    done < "${BATS_TEST_DIRNAME}/../fixtures/alias-walk/fixtures.txt"
    [[ -z "${text}" ]] || fixtures+=("${text}")
    unset 'fixtures[0]'
    chain="a0: &a0 {x: 1}"
    for (( i = 1; i <= 13; i++ )); do
      chain+=$'\n'"a${i}: &a${i} {<<: [*a$(( i - 1 )), *a$(( i - 1 ))]}"
    done
    fixtures+=("${chain}"$'\nservices:\n  app: {<<: *a13}\nl: &l [*l]' "${chain}"$'\nbuild: {<<: *a13, w: &w [*w]}')
    # rnd <n>: the next random number r, 0 to n - 1.
    rnd() {
      seed=$(( (seed * 1103515245 + 12345) % 2147483648 ))
      r=$(( (seed >> 16) % ${1} ))
    }
    # pick: v for the value of a merge key. One time in ten, an alias of
    # any anchor. Else an alias of an anchor of a map that is closed, or a
    # map with no alias when no map is closed: else most files would have a
    # merge key that reads itself.
    pick() {
      rnd 10
      if (( r == 0 )); then
        rnd "${#defs[@]}"
        v="*${defs[r]}"
      elif (( closed > 0 )); then
        rnd "${closed}"
        v="*${defs[r]}"
      else
        v="{z: ${r}}"
      fi
    }
    for (( k = 0; k < 300; k++ )); do
      defs=() text=""
      rnd 5
      nmaps=$(( r + 2 ))
      for (( i = 1; i <= nmaps; i++ )); do
        closed=${#defs[@]}
        defs+=("a${i}")
        text+="k${i}: &a${i}"$'\n'
        rnd 4
        nent=$(( r + 1 )) merged=0
        for (( e = 1; e <= nent; e++ )); do
          rnd "${#defs[@]}"
          x=${defs[r]}
          rnd "${#defs[@]}"
          y=${defs[r]}
          pick
          mx=${v}
          pick
          my=${v}
          rnd 6
          case "${r}" in
            0) text+="  s${e}: ${e}"$'\n' ;;
            1) (( merged )) || text+="  <<: ${mx}"$'\n'
               merged=1 ;;
            2) (( merged )) || text+="  <<: [${mx}, ${my}]"$'\n'
               merged=1 ;;
            3) text+="  l${e}: [*${x}, {m: *${y}}]"$'\n' ;;
            4) b="b${i}x${e}"
               defs+=("${b}")
               rnd "${#defs[@]}"
               text+="  n${e}: &${b} {<<: ${mx}, v: [*${defs[r]}]}"$'\n' ;;
            5) text+="  q${e}: {\"<<\": ${mx}}"$'\n' ;;
          esac
        done
      done
      fixtures+=("${text%$'\n'}")
    done
    eval "$(declare -f lint::_merge_cycle | sed '1s/^lint::_merge_cycle /_new_merge_cycle /')"
    lint::_merge_cycle() {
      local new=0 old=0
      _new_merge_cycle || new=$?
      _old_merge_cycle || old=$?
      printf '%s %s\n' "${new}" "${old}" >> "${log}"
      return "${new}"
    }
    lint::_no_alias_loop() { return 1; }
    (( ${#fixtures[@]} > 390 ))
    for fixture in "${fixtures[@]}"; do
      printf '%s\n' "${fixture}" > "${f}"
      ndocs=$(yq -N 'document_index' "${f}" 2>/dev/null | tail -n 1 || true)
      for (( doc = 0; doc <= ${ndocs:-0}; doc++ )); do
        : > "${log}"
        lint::_alias_walk "${f}" merge "${doc}" || true
        [[ -s "${log}" ]] || continue
        read -r new old < "${log}"
        if [[ "${new}" != "${old}" ]]; then
          echo "document ${doc} of:"; printf '%s\n' "${fixture}"
          echo "the search returns ${new}, the read of each merged node ${old}"
          exit 1
        fi
        ran=$(( ran + 1 ))
        [[ "${new}" != 0 ]] || reads=$(( reads + 1 ))
      done
    done
    echo "the step ran ${ran} times, ${reads} with a merge key that reads itself"
    (( ran >= 250 && reads > 0 && reads < ran ))
  )
}

# lint::_merge_cycle against the old merge step (_old_merge_cycle) on
# random arrays of a walk, with no yq: 1000 trees of 2 to 301 nodes, more
# than the fixtures give. Each node after the first is 1 to (the depth of
# the node before it) + 1 deep, and ends holds the last node in each node.
# A leaf can be an alias of an earlier node that is no alias (in one tree,
# 1 leaf in 2 to 1 in 5), and half of these aliases are merge aliases. The
# random numbers come from a linear congruential generator, so each bash
# makes the same arrays. The status of the two must be the same, both
# kinds of status must occur, and the search must run for at least 900
# trees. Go twin: none, mergeReadsItself did not change.
@test "lint::_merge_cycle gives the status of the old merge step on random arrays" {
  local seed=11 r=0 k n i t sp pa new old ran=0 reads=0
  local -a deps=() ends=() targets=() merges=() open=()
  # The test runs in a subshell without the DEBUG trap of bats (see the
  # test above).
  (
    trap - DEBUG
    # rnd <n>: the next random number r, 0 to n - 1.
    rnd() {
      seed=$(( (seed * 1103515245 + 12345) % 2147483648 ))
      r=$(( (seed >> 16) % ${1} ))
    }
    for (( k = 0; k < 1000; k++ )); do
      deps=() ends=() targets=() merges=() open=()
      rnd 300
      n=$(( r + 2 ))
      deps[0]=0
      for (( i = 1; i < n; i++ )); do
        rnd $(( deps[i - 1] + 1 ))
        deps[i]=$(( r + 1 ))
      done
      sp=0
      for (( i = 0; i < n; i++ )); do
        while (( sp > 0 && deps[open[sp - 1]] >= deps[i] )); do
          ends[open[sp - 1]]=$(( i - 1 ))
          sp=$(( sp - 1 ))
        done
        open[sp]=${i}
        sp=$(( sp + 1 ))
      done
      for (( i = 0; i < sp; i++ )); do
        ends[open[i]]=$(( n - 1 ))
      done
      rnd 4
      pa=$(( r + 2 ))
      for (( i = 1; i < n; i++ )); do
        (( ends[i] == i )) || continue
        rnd "${pa}"
        (( r == 0 )) || continue
        rnd "${i}"
        t=${r}
        [[ -z "${targets[t]+set}" ]] || continue
        targets[i]=${t}
        rnd 2
        (( r != 0 )) || merges[t]+="${i} "
      done
      (( ${#merges[@]} > 0 )) || continue
      new=0 old=0
      lint::_merge_cycle || new=$?
      _old_merge_cycle || old=$?
      if [[ "${new}" != "${old}" ]]; then
        echo "tree ${k}: the search returns ${new}, the old step ${old}"
        declare -p ends targets merges
        exit 1
      fi
      ran=$(( ran + 1 ))
      [[ "${new}" != 0 ]] || reads=$(( reads + 1 ))
    done
    echo "the search ran ${ran} times, ${reads} with a merge key that reads itself"
    (( ran >= 900 && reads > 0 && reads < ran ))
  )
}

# lint::_alias_walk reads the first document only, as the Go twin reads
# the first document of services.yaml. Go twin:
# TestTheAliasChecksReadTheFirstDocument (internal/lint/services_test.go).
@test "lint::_alias_walk reads the first document of the file" {
  printf 'metadata: {z: &z [*z]}\n---\nx: &x [*x]\n' > "${BATS_TEST_TMPDIR}/two.yaml"
  run lint::_self_aliases "${BATS_TEST_TMPDIR}/two.yaml"
  [ "${status}" -eq 0 ]
  [ "${output}" = "z" ]
  printf 'metadata: {z: &z [*z]}\n---\ns: &s {app: {<<: *s}}\n' > "${BATS_TEST_TMPDIR}/merge.yaml"
  run lint::_alias_walk "${BATS_TEST_TMPDIR}/merge.yaml" merge
  [ "${status}" -eq 1 ]
}

# The reads go to a copy of services.yaml with each merge list in reverse
# order (lint::_merge_copy), a new file under TMPDIR. A RETURN trap removes
# it at the return of lint::services and of lint::drift, also when lint
# fails, and removes itself. bats runs with set -T, so the trap also runs at
# the return of each function that lint calls. A copy that cannot be
# written is one error. The Go twin writes no copy.
@test "lint::services and lint::drift leave no copy of services.yaml" {
  bats_require_minimum_version 1.5.0
  local rc=0
  printf 'registry:\n  endpoint: &a {nope: 1}\nservices:\n  m:\n    <<: [*a]\n' > "${BATS_TEST_TMPDIR}/services.yaml"
  mkdir "${BATS_TEST_TMPDIR}/tmp"
  TMPDIR="${BATS_TEST_TMPDIR}/tmp" lint::services 2> "${BATS_TEST_TMPDIR}/err" || rc=$?
  [ "${rc}" -eq 1 ] || { echo "rc ${rc}"; return 1; }
  grep -qF "unknown key 'services.m.nope'" "${BATS_TEST_TMPDIR}/err" || { cat "${BATS_TEST_TMPDIR}/err"; return 1; }
  TMPDIR="${BATS_TEST_TMPDIR}/tmp" lint::drift
  [ -z "$(ls -A "${BATS_TEST_TMPDIR}/tmp")" ] || { ls -A "${BATS_TEST_TMPDIR}/tmp"; return 1; }
  [ -z "$(trap -p RETURN)" ] || { trap -p RETURN; return 1; }

  TMPDIR="${BATS_TEST_TMPDIR}/none" run --separate-stderr lint::services
  [ "${status}" -eq 1 ] || { echo "status ${status}"; return 1; }
  [ "${stderr}" = "[error]   cannot write a copy of services.yaml under ${BATS_TEST_TMPDIR}/none, so lo lint does not check services.yaml. Make sure that TMPDIR is a directory that lo can write to.
[error]   1 services.yaml/lok8s.yaml validation error(s)" ] || { echo "stderr: ${stderr}"; return 1; }
}

# lo runs with set -e, and main::lint calls lint::drift outside a test. A
# lok8s.yaml that yq cannot parse counts as no components, as in the Go
# twin: lint::drift checks the label of the service name, goes on, and the
# RETURN trap removes the copy of services.yaml. Before, the failed read
# ended the shell and left the copy in TMPDIR.
@test "lint::drift reads a lok8s.yaml that yq cannot parse as no components, and leaves no copy" {
  local rc
  mkdir -p "${BATS_TEST_TMPDIR}/tmp" "${BATS_TEST_TMPDIR}/app/deploy"
  printf 'x-a: &a {path: ./app}\nservices:\n  app:\n    <<: [*a]\n' > "${BATS_TEST_TMPDIR}/services.yaml"
  printf 'components: [\n' > "${BATS_TEST_TMPDIR}/app/lok8s.yaml"
  printf 'kind: ConfigMap\n' > "${BATS_TEST_TMPDIR}/app/deploy/cm.yaml"
  set +e
  ( set -e; TMPDIR="${BATS_TEST_TMPDIR}/tmp" lint::drift; trap -p RETURN ) > "${BATS_TEST_TMPDIR}/out" 2>&1
  rc=$?
  set -e
  [ "${rc}" -eq 0 ] || { echo "rc ${rc}"; cat "${BATS_TEST_TMPDIR}/out"; return 1; }
  grep -qF "app: no 'lok8s.dev/name: app' label found in ./app/deploy" "${BATS_TEST_TMPDIR}/out" || { cat "${BATS_TEST_TMPDIR}/out"; return 1; }
  ! grep -qF "trap -- " "${BATS_TEST_TMPDIR}/out" || { cat "${BATS_TEST_TMPDIR}/out"; return 1; }
  [ -z "$(ls -A "${BATS_TEST_TMPDIR}/tmp")" ] || { ls -A "${BATS_TEST_TMPDIR}/tmp"; return 1; }
}

# An entry that is not a map is one error, and lint checks no lok8s.yaml at
# the path of the entry (./<name>). Go twin:
# TestServicesChecksNoLok8sYAMLOfAnEntryThatIsNotAMap (internal/lint).
@test "lint::services checks no lok8s.yaml of an entry that is not a map" {
  bats_require_minimum_version 1.5.0
  mkdir -p "${BATS_TEST_TMPDIR}/app"
  printf 'services:\n  app: x\n' > "${BATS_TEST_TMPDIR}/services.yaml"
  printf 'components:\n  - build: .\n' > "${BATS_TEST_TMPDIR}/app/lok8s.yaml"

  run --separate-stderr lint::services
  assert_failure
  [ "${stderr}" = "[error]   services.yaml: services.app must be a mapping, got 'x'
[error]   1 services.yaml/lok8s.yaml validation error(s)" ] || { echo "stderr: ${stderr}"; return 1; }
}
