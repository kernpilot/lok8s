#!/usr/bin/env bats
# lint_services_test.bats — unit tests for the services.yaml + lok8s.yaml
# schema validation and Tilt/label drift checks added to libs/lint.
#
# These exercise lint::services / lint::lok8s_yaml / lint::drift directly.
# Like lint_test.bats, every external (yq, grep) the function calls is either
# mocked (yq) or runs against real scratch files (grep over the tmpdir).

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

  yq() {
    local query="$2"
    case "${query}" in
      'keys | .[]') printf '%s\n' kind build ;;
      *) echo "" ;;
    esac
  }
  export -f yq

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

  yq() {
    local query="$2"
    case "${query}" in
      'keys | .[]') printf '%s\n' build ports ;;
      *) echo "" ;;
    esac
  }
  export -f yq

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

  yq() {
    local query="$2"
    case "${query}" in
      'keys | .[]') printf '%s\n' components ;;
      '.components | type') echo '!!seq' ;;
      '.components | length') echo "2" ;;
      '.components[0].name // ""') echo "api" ;;
      '.components[1].name // ""') echo "operator" ;;
      '.components[0].build // ""') echo "context: ." ;;
      '.components[1].build // ""') echo "context: ./operator" ;;
      '.components[0] | keys | .[]') printf '%s\n' name build ;;
      '.components[1] | keys | .[]') printf '%s\n' name build ;;
      *) echo "" ;;
    esac
  }
  export -f yq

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

  yq() {
    local query="$2"
    case "${query}" in
      'keys | .[]') printf '%s\n' build components ;;
      '.components | type') echo '!!seq' ;;
      '.components | length') echo "1" ;;
      '.components[0].name // ""') echo "api" ;;
      '.components[0].build // ""') echo "context: ." ;;
      '.components[0] | keys | .[]') printf '%s\n' name build ;;
      *) echo "" ;;
    esac
  }
  export -f yq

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

  yq() {
    local query="$2"
    case "${query}" in
      'keys | .[]') printf '%s\n' ports ;;
      *) echo "" ;;
    esac
  }
  export -f yq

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

  yq() {
    local query="$2"
    case "${query}" in
      'keys | .[]') printf '%s\n' components ;;
      '.components | type') echo '!!seq' ;;
      '.components | length') echo "1" ;;
      '.components[0].name // ""') echo "" ;;
      '.components[0].build // ""') echo "context: ." ;;
      '.components[0] | keys | .[]') printf '%s\n' build ;;
      *) echo "" ;;
    esac
  }
  export -f yq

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

  yq() {
    local query="$2"
    case "${query}" in
      'keys | .[]') printf '%s\n' components ;;
      '.components | type') echo '!!seq' ;;
      '.components | length') echo "1" ;;
      '.components[0].name // ""') echo "api" ;;
      '.components[0].build // ""') echo "" ;;
      '.components[0] | keys | .[]') printf '%s\n' name ;;
      *) echo "" ;;
    esac
  }
  export -f yq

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

  yq() {
    local query="$2"
    case "${query}" in
      'keys | .[]') printf '%s\n' spec services ;;
      '.services // {} | keys | .[]') echo "" ;;
      *) echo "" ;;
    esac
  }
  export -f yq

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

  yq() {
    local query="$2"
    case "${query}" in
      'keys | .[]') printf '%s\n' services ;;
      '.services | (select(kind == "alias") | explode(.)) // . | keys | .[]') echo "api" ;;
      '.services."api" | (select(kind == "alias") | explode(.)) // . | keys | .[]') printf '%s\n' image registry ;;
      '.services."api".registry | (select(kind == "alias") | explode(.)) // . | keys | .[]') printf '%s\n' endpoint ;;
      '.services."api".path // "./api"') echo "./api" ;;
      *) echo "" ;;
    esac
  }
  export -f yq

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

  yq() {
    local query="$2"
    local file="$3"
    case "${query}" in
      'keys | .[]')
        case "${file}" in
          *src/api/lok8s.yaml) printf '%s\n' kind build ;;
          *services.yaml) printf '%s\n' services ;;
        esac
        ;;
      '.services | (select(kind == "alias") | explode(.)) // . | keys | .[]') echo "api" ;;
      '.services."api" | (select(kind == "alias") | explode(.)) // . | keys | .[]') printf '%s\n' path ;;
      '.services."api".path // "./api"') echo "./src/api" ;;
      *) echo "" ;;
    esac
  }
  export -f yq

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

  yq() {
    local query="$2"
    case "${query}" in
      '.services | (select(kind == "alias") | explode(.)) // . | select(kind == "map") | keys | .[]') echo "api" ;;
      '.services."api".path // "./api"') echo "./api" ;;
      *) echo "" ;;
    esac
  }
  export -f yq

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

  yq() {
    local query="$2"
    case "${query}" in
      '.services | (select(kind == "alias") | explode(.)) // . | select(kind == "map") | keys | .[]') echo "api" ;;
      '.services."api".path // "./api"') echo "./api" ;;
      *) echo "" ;;
    esac
  }
  export -f yq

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

  yq() {
    local query="$2"
    case "${query}" in
      '.services | (select(kind == "alias") | explode(.)) // . | select(kind == "map") | keys | .[]') echo "api" ;;
      '.services."api".path // "./api"') echo "./api" ;;
      *) echo "" ;;
    esac
  }
  export -f yq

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

  yq() {
    local query="$2"
    case "${query}" in
      '.services | (select(kind == "alias") | explode(.)) // . | select(kind == "map") | keys | .[]') echo "api" ;;
      '.services."api".path // "./api"') echo "./api" ;;
      *) echo "" ;;
    esac
  }
  export -f yq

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

  yq() {
    local query="$2"
    case "${query}" in
      '.services | (select(kind == "alias") | explode(.)) // . | select(kind == "map") | keys | .[]') echo "api" ;;
      '.services."api".path // "./api"') echo "./api" ;;
      *) echo "" ;;
    esac
  }
  export -f yq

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

  yq() {
    local query="$2"
    case "${query}" in
      '.services | (select(kind == "alias") | explode(.)) // . | select(kind == "map") | keys | .[]') echo "kubehz-core" ;;
      '.services."kubehz-core".path // "./kubehz-core"') echo "./core" ;;
      '.components // [] | length') echo "2" ;;
      '.components[].name') printf 'kubehz-api\nkubehz-operator\n' ;;
      *) echo "" ;;
    esac
  }
  export -f yq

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

  yq() {
    local query="$2"
    case "${query}" in
      '.services | (select(kind == "alias") | explode(.)) // . | select(kind == "map") | keys | .[]') echo "kubehz-core" ;;
      '.services."kubehz-core".path // "./kubehz-core"') echo "./core" ;;
      '.components // [] | length') echo "2" ;;
      '.components[].name') printf 'kubehz-api\nkubehz-operator\n' ;;
      *) echo "" ;;
    esac
  }
  export -f yq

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
[error]   lok8s.yaml (app): components[[0]] is missing required 'build'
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

# A merge key (<<) in a service entry gives the entry no dockerfile to
# check: lint reads the keys of the entry itself, in both trees (the bash
# follows an alias, not a merge key). The Tiltfile reads through the merge
# key. Go twin: TestServicesChecksNoDockerfileThroughAMergeKey
# (internal/lint).
@test "lint::services checks no dockerfile through a merge key" {
  printf 'services:\n  a:\n    watch:\n      - &x {dockerfile: prod}\n  b:\n    <<: *x\n' \
    > "${BATS_TEST_TMPDIR}/services.yaml"
  run lint::services
  assert_failure
  assert_output --partial "unknown key 'services.b.<<'"
  refute_output --partial "services.b.dockerfile"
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
# merge key (<<) stays one key, also in an entry that is an alias. Go
# twin: TestServicesReadsTheKeysOfAnAlias (internal/lint).
@test "lint::services reads the keys of an alias" {
  bats_require_minimum_version 1.5.0
  printf 'services:\n  a: &e\n    watch:\n      - &r {endpoint: x, bad: 1}\n    nope: 1\n    registry: &sr {tag: v1, odd: 2}\n  b: *e\n  c:\n    registry: *sr\n  m: &m\n    <<: *e\n  n: *m\nregistry: *r\n' \
    > "${BATS_TEST_TMPDIR}/services.yaml"

  run --separate-stderr lint::services
  assert_failure
  local k rest="${stderr}"
  for k in registry.bad services.a.nope services.a.registry.odd services.b.nope \
    services.b.registry.odd services.c.registry.odd 'services.m.<<' 'services.n.<<'; do
    [[ "${rest}" == *"[error]   services.yaml: unknown key '${k}' "* ]] \
      || { printf 'no unknown key %s in the order, stderr:\n%s\n' "${k}" "${stderr}"; return 1; }
    rest="${rest#*"[error]   services.yaml: unknown key '${k}' "}"
  done
  [ "$(grep -c '^\[error\]' <<< "${stderr}")" -eq 9 ] || { echo "stderr: ${stderr}"; return 1; }
  [[ "${stderr}" == *$'\n[error]   8 services.yaml/lok8s.yaml validation error(s)' ]] || { echo "stderr: ${stderr}"; return 1; }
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
