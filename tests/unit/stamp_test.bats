#!/usr/bin/env bats
# stamp_test.bats: unit tests for .lok8s/utils/stamp.sh, the build stamp of
# lo build and its check in lo deploy. The Go twins:
# internal/build/stamp_test.go (the tables and the rows of the check are
# the ones of the Go test), internal/deploy/deploy_stamp_test.go and
# internal/cli/cmd_deploy_stamp_test.go. hack/parity-stamp.sh runs the two
# implementations against each other.

setup() {
  load "../test_helper"
  setup_tmpdir
  export LOK8S_NONINTERACTIVE=1
  unset PATH_SECRETS
  import() { :; }
  source "${_PROJECT_ROOT}/.lok8s/utils/targets.sh"
  source "${_PROJECT_ROOT}/.lok8s/utils/kapply.sh"
  source "${_PROJECT_ROOT}/.lok8s/utils/keysonly.sh"
  source "${_PROJECT_ROOT}/.lok8s/utils/stamp.sh"
  source "${_PROJECT_ROOT}/.lok8s/libs/deploy"
  unset -f import
  D=test.lok8s.dev
  A="${PATH_CLUSTERS}/${D}/artifacts.yaml"
  HEX_A="$(printf 'a%.0s' {1..64})"
  HEX_B="$(printf 'b%.0s' {1..64})"
  HEX_C="$(printf 'c%.0s' {1..64})"
  H40="$(printf 'd%.0s' {1..40})"
  EMPTY=e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
  mkdir -p "${PATH_CLUSTERS}/${D}"
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: a\n---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: b\n' > "${A}"
}

teardown() {
  teardown_tmpdir
}

# --- Helpers ------------------------------------------------------------------

# SL: the lines of the sample stamp of the Go test (index 0 = line 1).
sample_lines() {
  SL=(
    "$(stamp::_comment)" "stamp 1" "domain d.dev" "artifact sha256:${HEX_A} 2"
    "built 2026-12-06T21:38:00Z" "lo 0.15.1" "secrets clusters/d.dev/secrets hmac-sha256:${HEX_B}"
    "project ." "source . ${H40} clean" "source kine ${H40} uninitialized" "source lib dir none sha256:${HEX_C}"
  )
}

# with <i> <line>: the sample stamp with the line of index <i> replaced.
with() {
  local -a _l=("${SL[@]}")
  _l[$1]="${2}"
  printf '%s\n' "${_l[@]}"
}

# without <i>: the sample stamp without the line of index <i>.
without() {
  local -a _l=("${SL[@]}")
  unset '_l[$1]'
  printf '%s\n' "${_l[@]}"
}

# parse_gives <want> <file>: stamp::parse reads <file> with the reason
# <want> ("" when it parses).
parse_gives() {
  local _STAMP_REASON
  stamp::parse "${2}" && _STAMP_REASON=""
  if [[ "${_STAMP_REASON}" != "${1}" ]]; then
    if [[ -f "${2}" && ! -L "${2}" ]]; then
      printf 'stamp:\n'; od -c "${2}" | head -20
    fi
    printf 'got:  %q\nwant: %q\n' "${_STAMP_REASON}" "${1}"
    return 1
  fi
}

# check: stamp::check of the artifact of D, with the bytes of the artifact
# as lo deploy reads them.
check() {
  local _c
  _c="$(cat -- "${A}" && printf .)" || return 1
  stamp::check "${D}" "${A}" "${_c%.}"
}

# build [<no-secrets>]: the stamp part of one lo build of D, with the hash
# of the bytes of A as build::artifacts reads it from the temp file.
build() {
  stamp::begin "${D}" "${1:-0}"
  stamp::finish "${D}" "${A}" 2 "$(stamp::file_sum "${A}")"
}

# edit_stamp <from> <to>: replaces <from> with <to> in the stamp of A.
edit_stamp() {
  local _raw
  _raw="$(cat -- "${A}.stamp" && printf x)"
  _raw="${_raw%x}"
  [[ "${_raw}" == *"${1}"* ]] || { printf 'the stamp has no %q\n' "${1}"; return 1; }
  printf '%s' "${_raw/"${1}"/"${2}"}" > "${A}.stamp"
}

# cannot_run <reason>: the test cannot run here. With CI set, it fails, as
# the Go twins do (stampGit, notInCheckout); else it skips. The argsh
# container of the unit-test step of CI gets only the ARGSH_ENV_ variables,
# so CI is not set there and a test that needs git skips; the real-git
# step runs it on the runner, with CI set.
cannot_run() {
  [[ -z "${CI:-}" ]] || fail "${1}, and CI must run this test"
  skip "${1}"
}

# in_no_checkout: the test cannot run when the temp directory is in a git
# checkout (the stamp of a project in no checkout): cannot_run.
in_no_checkout() {
  local _d
  _d="$(cd -P "${BATS_TEST_TMPDIR}" && pwd -P)"
  while :; do
    [[ ! -e "${_d}/.git" ]] || cannot_run "the temp directory is inside a git checkout (${_d})"
    [[ "${_d}" != / ]] || return 0
    _d="$(dirname "${_d}")"
  done
}

# hermetic_git: the real git with no user or system configuration, a fixed
# author, and none of the variables that point git at another repository
# or change how git reads a pathspec.
hermetic_git() {
  command -v git > /dev/null || cannot_run "git is not installed"
  export HOME="${BATS_TEST_TMPDIR}/home" XDG_CONFIG_HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}"
  export GIT_CONFIG_GLOBAL="${HOME}/gitconfig" GIT_CONFIG_NOSYSTEM=1
  : > "${GIT_CONFIG_GLOBAL}"
  export GIT_AUTHOR_NAME="lo test" GIT_AUTHOR_EMAIL=test@example.com
  export GIT_COMMITTER_NAME="lo test" GIT_COMMITTER_EMAIL=test@example.com
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY \
    GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT \
    GIT_LITERAL_PATHSPECS GIT_GLOB_PATHSPECS GIT_NOGLOB_PATHSPECS GIT_ICASE_PATHSPECS \
    GIT_CEILING_DIRECTORIES "${!GIT_CONFIG_KEY_@}" "${!GIT_CONFIG_VALUE_@}"
}

# make_project [<no-secrets>]: P, a project in a git checkout with one
# submodule, lib, a .gitignore that ignores the stamp and the stamp key
# (as a project from lo init has), and the domain D,
# built once (build), so that its artifact A has a stamp. The paths of lo
# point at P. The stderr of git goes to a log.
make_project() {
  hermetic_git
  local _root
  _root="$(cd -P "${BATS_TEST_TMPDIR}" && pwd -P)"
  P="${_root}/proj" GIT_LOG="${BATS_TEST_TMPDIR}/git-setup.log"
  mkdir -p "${_root}/lib" "${P}/clusters/${D}"
  printf 'a: 1\n' > "${_root}/lib/lib.yaml"
  git -C "${_root}/lib" init -q -b main 2>> "${GIT_LOG}"
  git -C "${_root}/lib" add . 2>> "${GIT_LOG}"
  git -C "${_root}/lib" commit -q -m lib 2>> "${GIT_LOG}"
  printf 'resources: []\n' > "${P}/clusters/${D}/kustomization.yaml"
  printf '%s\n' "${STAMP_GLOBS[@]}" "${KEY_GLOBS[@]}" > "${P}/.gitignore"
  git -C "${P}" init -q -b main 2>> "${GIT_LOG}"
  git -C "${P}" -c protocol.file.allow=always submodule add -q "${_root}/lib" lib 2>> "${GIT_LOG}"
  git -C "${P}" add . 2>> "${GIT_LOG}"
  git -C "${P}" commit -q -m project 2>> "${GIT_LOG}"
  export PATH_BASE="${P}" PATH_CLUSTERS="${P}/clusters" PATH_LOK8S="${P}/.lok8s"
  export PATH_SCRIPTS="${PATH_LOK8S}"
  cp -- "${A}" "${P}/clusters/${D}/artifacts.yaml"
  A="${P}/clusters/${D}/artifacts.yaml"
  run build "${1:-0}"
  assert_success
  assert_output ""
  [ -f "${A}.stamp" ]
  [ "$(sed -n 8p "${A}.stamp")" = "project ." ]
  [ "$(sed -n 9p "${A}.stamp")" = "source . $(git -C "${P}" rev-parse HEAD) clean" ]
  [ "$(sed -n 10p "${A}.stamp")" = "source lib $(git -C "${P}/lib" rev-parse HEAD) clean" ]
  [ "$(wc -l < "${A}.stamp")" -eq 10 ]
}

# The .gitignore lines of the stamp and of the stamp key.
STAMP_GLOBS=('**/clusters/*/artifacts.yaml.stamp' '**/clusters/*/artifacts.yaml.stamp.*')
KEY_GLOBS=('**/clusters/*/.artifacts.stamp.key' '**/clusters/*/.artifacts.stamp.key.*')

# refused_git_build <head>: the refusal of stamp::check for the stamp of a
# build in a git checkout at commit <head> (12 characters), when the project
# is in no git checkout now.
refused_git_build() {
  printf '%s' "[error] refusing to apply ${D}: lo build made ${A} in a git checkout (at commit ${1}), and the project is in no git checkout now, so lo cannot compare the sources. Deploy from the checkout that built it, or run 'lo build --domain ${D}' again."
}

# break_git: the checkout of P becomes one that git cannot read: its .git
# file names a git directory that does not exist.
break_git() {
  mv -- "${P}/.git" "${P}/.git-away"
  printf 'gitdir: %s\n' "${P}/no-such-dir" > "${P}/.git"
}

# head_of <checkout>: the first 12 characters of its commit.
head_of() { git -C "${1}" rev-parse HEAD | cut -c1-12; }

# stamp_head <n>: the first 12 characters of the head of line <n> of the
# stamp of A.
stamp_head() { sed -n "${1}p" "${A}.stamp" | cut -d' ' -f3 | cut -c1-12; }

# --- stamp::parse ---------------------------------------------------------------

@test "stamp::parse reads each line of a stamp" {
  sample_lines
  printf '%s\n' "${SL[@]}" > "${BATS_TEST_TMPDIR}/s"
  stamp::parse "${BATS_TEST_TMPDIR}/s"
  [ "${_STAMP_P_DOMAIN}" = d.dev ]
  [ "${_STAMP_P_ARTIFACT}" = "${HEX_A}" ]
  [ "${_STAMP_P_BUILT}" = 2026-12-06T21:38:00Z ]
  [ "${_STAMP_P_LO}" = 0.15.1 ]
  [ "${_STAMP_P_STORE}" = clusters/d.dev/secrets ]
  [ "${_STAMP_P_STORE_SUM}" = "${HEX_B}" ]
  [ "${_STAMP_P_PROJECT}" = . ]
  [ "${#_STAMP_P_SOURCES[@]}" -eq 3 ]
  [ "${_STAMP_P_SOURCES[0]}" = ". ${H40} clean" ]
  [ "${_STAMP_P_SOURCES[2]}" = "lib dir none sha256:${HEX_C}" ]
  with 6 "secrets none" > "${BATS_TEST_TMPDIR}/s"
  stamp::parse "${BATS_TEST_TMPDIR}/s"
  [ -z "${_STAMP_P_STORE}" ] && [ -z "${_STAMP_P_STORE_SUM}" ]
}

# The rows of TestParseStampGivesTheReasonOfEachRefusal.
@test "stamp::parse gives the reason of each refusal" {
  local f="${BATS_TEST_TMPDIR}/s"
  sample_lines
  : > "${f}"; parse_gives "it ends before the comment line" "${f}"
  printf '%s' "$(printf '%s\n' "${SL[@]}")" > "${f}"; parse_gives "the last line has no line end" "${f}"
  { printf '%s\n' "${SL[@]:0:5}"; printf 'lo 0.15\0.1\n'; printf '%s\n' "${SL[@]:6}"; } > "${f}"
  parse_gives "it holds a NUL byte" "${f}"
  with 0 "# a stamp" > "${f}"; parse_gives "line 1 is not the comment of a build stamp" "${f}"
  with 0 "$(stamp::_comment)"$'\r' > "${f}"; parse_gives "line 1 is not the comment of a build stamp" "${f}"
  with 1 "stamp 2" > "${f}"; parse_gives "line 2: the stamp value is not valid" "${f}"
  without 2 > "${f}"; parse_gives "line 3: expected the domain line" "${f}"
  with 2 "domain d dev" > "${f}"; parse_gives "line 3: the domain value is not valid" "${f}"
  with 3 "artifact sha256:${HEX_A:1} 2" > "${f}"; parse_gives "line 4: the artifact value is not valid" "${f}"
  with 3 "artifact sha256:${HEX_A}" > "${f}"; parse_gives "line 4: the artifact value is not valid" "${f}"
  with 4 "built 2026-12-06 21:38:00" > "${f}"; parse_gives "line 5: the built value is not valid" "${f}"
  with 5 "lo " > "${f}"; parse_gives "line 6: the lo value is not valid" "${f}"
  with 6 "secrets clusters/d.dev/secrets" > "${f}"; parse_gives "line 7: the secrets value is not valid" "${f}"
  with 6 $'secrets a\tb hmac-sha256:'"${HEX_B}" > "${f}"; parse_gives "line 7: the secrets value is not valid" "${f}"
  with 6 "secrets clusters/d.dev/secrets sha256:${HEX_B}" > "${f}"; parse_gives "line 7: the secrets value is not valid" "${f}"
  without 7 > "${f}"; parse_gives "line 8: expected the project line" "${f}"
  with 7 "project " > "${f}"; parse_gives "line 8: the project value is not valid" "${f}"
  with 7 $'project a\tb' > "${f}"; parse_gives "line 8: the project value is not valid" "${f}"
  printf '%s\n' "${SL[@]:0:8}" > "${f}"; parse_gives "it ends before the source line" "${f}"
  with 8 "source . abc clean" > "${f}"; parse_gives "line 9: the source value is not valid" "${f}"
  with 8 "source . ${H40} dirty" > "${f}"; parse_gives "line 9: the source value is not valid" "${f}"
  printf '%s\n' "${SL[@]}" "note x" > "${f}"; parse_gives "line 12: expected the source line" "${f}"
  printf '%s\n' "${SL[@]}" "" > "${f}"; parse_gives "line 12: expected the source line" "${f}"
  with 10 "source a ${H40} clean" > "${f}"; parse_gives "line 11: the source lines are not in the order of their paths" "${f}"
  with 10 "source kine ${H40} clean" > "${f}"; parse_gives "line 11: the source lines are not in the order of their paths" "${f}"
  # An entry that is not a regular file: a named pipe, a folder, a link to
  # a stamp that parses.
  printf '%s\n' "${SL[@]}" > "${BATS_TEST_TMPDIR}/good"
  rm -f -- "${f}"; mkfifo "${f}"; parse_gives "it is not a regular file" "${f}"
  rm -f -- "${f}"; mkdir "${f}"; parse_gives "it is not a regular file" "${f}"
  rmdir "${f}"; ln -s "${BATS_TEST_TMPDIR}/good" "${f}"; parse_gives "it is not a regular file" "${f}"
  rm -f -- "${f}"
  printf '%s\n' "${SL[@]}" > "${f}"; parse_gives "" "${f}"
}

# stamp::parse reads the file once, into a private copy in TMPDIR: the NUL
# check and the parse see the same bytes. The tr of the NUL check writes
# over the file, after that first read, a stamp that holds a NUL byte and
# does not parse: a NUL check of the file refuses it, a read of the file
# does not parse. The copy is removed.
@test "stamp::parse reads the stamp once: a change after the first read does not reach the parse" {
  local f="${BATS_TEST_TMPDIR}/s"
  export TMPDIR="${BATS_TEST_TMPDIR}/tmp"
  mkdir -- "${TMPDIR}"
  sample_lines
  printf '%s\n' "${SL[@]}" > "${f}"
  tr() { printf 'garbage\0\n' > "${f}"; command tr "$@"; }
  parse_gives "" "${f}"
  unset -f tr
  [ "$(tr -d '\000' < "${f}")" = garbage ]
  [ "${_STAMP_P_DOMAIN}" = d.dev ]
  # The copy is gone.
  [ -z "$(ls -A -- "${TMPDIR}")" ]
}

# --- stamp::version, stamp::_excluded, stamp::_service_dirs ----------------------

# The rows of TestStampVersionNormalisesTheVersion, and no VERSION file.
@test "stamp::version normalises the version" {
  local in want got
  [ "$(stamp::version)" = dev ]
  mkdir -p "${PATH_LOK8S}"
  while IFS='|' read -r in want; do
    printf '%b' "${in}" > "${PATH_LOK8S}/VERSION"
    got="$(stamp::version)"
    [[ "${got}" == "${want}" ]] || { printf 'in %q: got %q, want %q\n' "${in}" "${got}" "${want}"; return 1; }
  done <<'ROWS'
0.15.1|0.15.1
v0.15.1|0.15.1
 v0.15.1\n|0.15.1
|dev
 \t\n|dev
dev|dev
vnext|vnext
v|v
0.15 rc|0.15?rc
0.15.1-\xc3\xa9|0.15.1-??
ROWS
}

# The version of the binary (LOK8S_BINARY_VERSION, which the shim sets for
# the bash tree that the binary runs) comes first, with the same rules,
# when it has 1 to 64 visible ASCII characters. Else the VERSION file
# gives the version, also when it is "dev" for no file. The Go twins:
# TestShimEnvSetsTheBinaryVersion and TestBinaryVersionEnvHasOneReader.
@test "stamp::version prefers a valid version of the binary to the VERSION file" {
  local in want got
  mkdir -p "${PATH_LOK8S}"
  printf 'v0.15.1\n' > "${PATH_LOK8S}/VERSION"
  [ "$(stamp::version)" = 0.15.1 ]
  while IFS='|' read -r in want; do
    got="$(LOK8S_BINARY_VERSION="$(printf '%b' "${in}")" stamp::version)"
    [[ "${got}" == "${want}" ]] || { printf 'in %q: got %q, want %q\n' "${in}" "${got}" "${want}"; return 1; }
  done <<'ROWS'
0.16.0|0.16.0
v0.16.0|0.16.0
0.16.1-rc.1+g1deefbe|0.16.1-rc.1+g1deefbe
dev|dev
vnext|vnext
|0.15.1
 0.16.0|0.15.1
0.16 rc|0.15.1
0.16\trc|0.15.1
0.16\nrc|0.15.1
0.16.0-\xc3\xa9|0.15.1
ROWS
  got="$(LOK8S_BINARY_VERSION="$(printf 'a%.0s' {1..64})" stamp::version)"
  [ "${got}" = "$(printf 'a%.0s' {1..64})" ]
  got="$(LOK8S_BINARY_VERSION="$(printf 'a%.0s' {1..65})" stamp::version)"
  [ "${got}" = 0.15.1 ]
  rm -f -- "${PATH_LOK8S}/VERSION"
  got="$(LOK8S_BINARY_VERSION='0.16 rc' stamp::version)"
  [ "${got}" = dev ]
}

# The rows of TestExcludedInClustersLeavesOutTheOutputsOfLoBuild, the
# store and the flat store.
@test "stamp::_excluded leaves out the outputs of lo build and the stores" {
  local _STAMP_CLUSTERS_PHYS=/c _STAMP_STORE_PHYS=/s _STAMP_FLAT_PHYS=/f rel
  for rel in .active d.dev/artifacts.yaml d.dev/artifacts.yaml.stamp d.dev/artifacts \
    d.dev/artifacts/Secret.x.sops.yaml d.dev/secrets d.dev/secrets/a.yaml other.cloud/artifacts.yaml \
    kubehz.in.net/artifacts/x/y.yaml D_1-x/secrets/a d.dev/.artifacts.stamp.key; do
    stamp::_excluded "/c/${rel}" || { echo "${rel} counts"; return 1; }
  done
  for rel in kustomization.yaml .active2 d.dev d.dev/kustomization.yaml d.dev/targets/tmp.yaml \
    d.dev/sub/artifacts.yaml d.dev/artifacts.yaml.bak d.dev/tmpx .shared/artifacts.yaml .shared/secrets/a \
    d.dev/artifacts.yaml.stamp.123 d.dev/tmp.abc d.dev/tmp.values.yaml d.dev/.artifacts-tmp.1/x \
    d.dev/.artifacts-stage.1/x .targets/artifacts.yaml .targets/base/secrets/a.yaml _d/artifacts.yaml -d/secrets/a \
    d.dev/.artifacts.stamp.key.123 .targets/.artifacts.stamp.key; do
    ! stamp::_excluded "/c/${rel}" || { echo "${rel} is left out"; return 1; }
  done
  stamp::_excluded /s && stamp::_excluded /s/a.yaml
  stamp::_excluded /f && stamp::_excluded /f/a.yaml
  # A negated command does not stop a bats test: each one goes through run.
  for rel in /s2 /f2 /c; do
    run stamp::_excluded "${rel}"
    assert_failure
  done
}

# The rows of TestServiceDirsReadsEachServicesFile.
@test "stamp::_service_dirs reads each services file" {
  command -v yq > /dev/null || cannot_run "yq is not installed"
  printf 'services:\n  api:\n    path: ./svc/api\n  web: {}\n  num:\n    path: 5\n' > "${PATH_BASE}/services.yaml"
  printf 'services:\n  api:\n    path: /abs/api\n' > "${PATH_BASE}/services.local.yaml"
  printf 'services: [\n' > "${PATH_BASE}/services.broken.yaml"
  local -a _STAMP_SERVICE_DIRS
  stamp::_service_dirs
  run bash -c 'printf "%s\n" "$@" | LC_ALL=C sort' _ "${_STAMP_SERVICE_DIRS[@]}"
  assert_output "$(printf '%s\n' /abs/api "${PATH_BASE}/./api" "${PATH_BASE}/./num" "${PATH_BASE}/./svc/api" "${PATH_BASE}/./web" | LC_ALL=C sort)"
}

@test "stamp::_service_dirs reads each document of a services file" {
  command -v yq > /dev/null || cannot_run "yq is not installed"
  printf 'services:\n  a: {}\n---\nservices:\n  b:\n    path: ./svc/b\n' > "${PATH_BASE}/services.yaml"
  local -a _STAMP_SERVICE_DIRS
  stamp::_service_dirs
  # The exact list: the path of the second document, and no "---" line
  # between the documents as a directory.
  run bash -c 'printf "%s\n" "$@" | LC_ALL=C sort' _ "${_STAMP_SERVICE_DIRS[@]}"
  assert_output "$(printf '%s\n' "${PATH_BASE}/./a" "${PATH_BASE}/./b" "${PATH_BASE}/./svc/b" | LC_ALL=C sort)"
}

# --- stamp::finish and stamp::check --------------------------------------------

# The Go twin: TestArtifactsWritesABuildStamp.
@test "stamp::finish writes the stamp, and stamp::check accepts it outside git with a warning" {
  in_no_checkout
  run build
  assert_success
  assert_output ""
  [ "$(stat -c %a "${A}.stamp")" = 600 ]
  [ "$(sed -n 1p "${A}.stamp")" = "$(stamp::_comment)" ]
  [ "$(sed -n 2p "${A}.stamp")" = "stamp 1" ]
  [ "$(sed -n 3p "${A}.stamp")" = "domain ${D}" ]
  [ "$(sed -n 4p "${A}.stamp")" = "artifact sha256:$(sha256sum < "${A}" | cut -d' ' -f1) 2" ]
  [[ "$(sed -n 5p "${A}.stamp")" =~ ^built\ [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]
  [ "$(sed -n 6p "${A}.stamp")" = "lo dev" ]
  # The first build that reads a store makes the stamp key: 64 hex digits
  # and a line end, mode 0600.
  local key="${PATH_CLUSTERS}/${D}/.artifacts.stamp.key"
  [ "$(stat -c %a "${key}")" = 600 ]
  [[ "$(cat -- "${key}"; printf x)" =~ ^[0-9a-f]{64}$'\n'x$ ]]
  [ "$(sed -n 7p "${A}.stamp")" = "secrets .secrets hmac-sha256:$(stamp::store_mac "${PATH_BASE}/.secrets" "$(head -c 64 "${key}")")" ]
  [ "$(sed -n 8p "${A}.stamp")" = "project none" ]
  [ "$(sed -n 9p "${A}.stamp")" = "source . none none" ]
  [ "$(wc -l < "${A}.stamp")" -eq 9 ]
  run check
  assert_success
  assert_output "[warn] lo deploy: ${D} is not in a git checkout, so lo cannot tell which source built ${A}."
}

# A project that lo build made in a checkout and that is in no checkout
# now (a copy without .git, as an export gives): lo cannot compare the
# sources, so stamp::check refuses the stamp of the git build. A store that
# changed, an artifact that changed and a missing stamp refuse with their
# own lines, as before. A new build in the copy writes the stamp of a build
# in no checkout, and stamp::check accepts it with one [warn] line. The Go
# twin: TestCheckStampRefusesTheStampOfAGitBuildWithoutGit.
# bats test_tags=real-git
@test "stamp::check refuses the stamp of a git build in a copy without git, and accepts a new build there" {
  make_project
  local head
  head="$(head_of "${P}")"
  rm -rf -- "${P}/.git" "${P}/lib/.git"
  in_no_checkout
  run check
  assert_failure
  assert_output "$(refused_git_build "${head}")"
  mkdir -p -- "${P}/.secrets"
  printf 'k: v\n' > "${P}/.secrets/new.yaml"
  run check
  assert_failure
  assert_output "[error] refusing to apply ${D}: the secret store .secrets changed after lo build made ${A}. Run 'lo build --domain ${D}' again."
  rm -f -- "${P}/.secrets/new.yaml"
  printf '# edited\n' >> "${A}"
  run check
  assert_failure
  assert_output --partial "[error] refusing to apply ${D}: ${A} changed after lo build wrote it (sha256 "
  rm -f -- "${A}.stamp"
  run check
  assert_failure
  assert_output --partial "[error] refusing to apply ${D}: ${A} has no build stamp ("
  run build
  assert_success
  assert_output ""
  [ "$(sed -n 8p "${A}.stamp")" = "project none" ]
  [ "$(sed -n 9p "${A}.stamp")" = "source . none none" ]
  run check
  assert_success
  assert_output "[warn] lo deploy: ${D} is not in a git checkout, so lo cannot tell which source built ${A}."
}

# The stamp of a project in a folder named "none" of its checkout also has
# the line "project none". Its first source line tells it from the stamp of
# a build in no checkout, so stamp::check in no checkout refuses it. The Go
# twin: TestCheckStampRefusesTheStampOfAFolderNamedNoneWithoutGit.
@test "stamp::check refuses the stamp of a folder named none of a checkout, in no checkout" {
  in_no_checkout
  run build
  assert_success
  edit_stamp $'\nproject none\nsource . none none\n' $'\nproject none\nsource .. '"${H40}"$' clean\n'
  run check
  assert_failure
  assert_output "$(refused_git_build "${H40:0:12}")"
}

# The other half of the test of a build in no checkout: the source line
# ". none none" with a project folder that is not "none" is the stamp of
# a git build (the row "a project folder with the source line of no
# checkout" of TestStampGitBuild). The folder is "sub", not ".", so a
# check that compares the folder with "." only does not pass the test.
@test "stamp::check refuses the source line of no checkout with another project folder, in no checkout" {
  in_no_checkout
  run build
  assert_success
  edit_stamp $'\nproject none\nsource . none none\n' $'\nproject sub\nsource . none none\n'
  run check
  assert_failure
  assert_output "$(refused_git_build none)"
}

# bats test_tags=real-git
@test "stamp::check accepts a fresh build in a git checkout" {
  make_project
  run check
  assert_success
  assert_output ""
}

# The rows "an untracked file at the top of the checkout" and "a work
# folder that .git/info/exclude hides" of the Go table: each untracked file
# counts, unless a git exclude hides it.
# bats test_tags=real-git
@test "stamp::check refuses an untracked file at the top of the checkout, and not one that a git exclude hides" {
  make_project
  mkdir -p "${P}/.work/wt/clusters/${D}/secrets"
  printf 'x\n' > "${P}/.work/wt/clusters/${D}/secrets/s.yaml"
  mkdir -p "${P}/.git/info"
  printf '.work/\n' > "${P}/.git/info/exclude"
  run check
  assert_success
  assert_output ""
  printf 'x\n' > "${P}/stray.txt"
  run check
  assert_failure
  assert_output "[error] refusing to apply ${D}: the uncommitted changes of the checkout are not the ones lo build saw when it made ${A} (at commit $(stamp_head 9)). Run 'lo build --domain ${D}' again."
}

# bats test_tags=real-git
@test "stamp::check refuses an artifact without a stamp, and names the time of the file" {
  make_project
  rm -f -- "${A}.stamp"
  TZ=UTC touch -t 202610030405.06 "${A}"
  run check
  assert_failure
  assert_output "[error] refusing to apply ${D}: ${A} has no build stamp (${A}.stamp), so lo cannot tell which checkout built it (the file is from 2026-10-03T04:05:06Z). Run 'lo build --domain ${D}', then 'lo deploy --domain ${D}' again."
}

# bats test_tags=real-git
@test "stamp::check refuses a stamp that does not parse" {
  make_project
  printf 'garbage\n' > "${A}.stamp"
  run check
  assert_failure
  assert_output "[error] refusing to apply ${D}: the build stamp ${A}.stamp does not parse (line 1 is not the comment of a build stamp). Run 'lo build --domain ${D}' again."
}

# lo build writes a regular file: stamp::check refuses a named pipe (a
# read of it blocks), a link to a folder and a link to a stamp that parses.
# bats test_tags=real-git
@test "stamp::check refuses a stamp that is not a regular file: a named pipe, a link to a folder, a link to a stamp" {
  make_project
  local want="[error] refusing to apply ${D}: the build stamp ${A}.stamp is not a regular file. Remove it, then run 'lo build --domain ${D}' again."
  mv -- "${A}.stamp" "${BATS_TEST_TMPDIR}/good.stamp"
  mkfifo "${A}.stamp"
  run check
  assert_failure
  assert_output "${want}"
  rm -f -- "${A}.stamp"
  mkdir "${BATS_TEST_TMPDIR}/folder"
  ln -s "${BATS_TEST_TMPDIR}/folder" "${A}.stamp"
  run check
  assert_failure
  assert_output "${want}"
  rm -f -- "${A}.stamp"
  ln -s "${BATS_TEST_TMPDIR}/good.stamp" "${A}.stamp"
  run check
  assert_failure
  assert_output "${want}"
}

# bats test_tags=real-git
@test "stamp::check refuses the stamp of another domain" {
  make_project
  edit_stamp "domain ${D}"$'\n' $'domain other.dev\n'
  run check
  assert_failure
  assert_output "[error] refusing to apply ${D}: the build stamp of ${A} is for the domain other.dev. Run 'lo build --domain ${D}' again."
}

# bats test_tags=real-git
@test "stamp::check refuses an artifact that changed after the build" {
  make_project
  local then
  then="$(sed -n 4p "${A}.stamp" | cut -d: -f2 | cut -c1-12)"
  printf '# edited\n' >> "${A}"
  run check
  assert_failure
  assert_output "[error] refusing to apply ${D}: ${A} changed after lo build wrote it (sha256 $(sha256sum < "${A}" | cut -c1-12) now, ${then} in the stamp). Run 'lo build --domain ${D}' again."
}

# stamp::check checks the bytes that lo deploy applies (<content>), not the
# file on disk: the bytes of the build pass after the file on disk
# changed, and other bytes are refused while the file on disk is the one
# of the build. The Go twin: TestCheckStampJudgesTheBytesThatItIsGiven.
# bats test_tags=real-git
@test "stamp::check judges the bytes that it is given, not the file on disk" {
  make_project
  local built edited
  built="$(cat -- "${A}" && printf .)"
  built="${built%.}"
  printf '# edited\n' >> "${A}"
  edited="$(cat -- "${A}" && printf .)"
  edited="${edited%.}"
  run stamp::check "${D}" "${A}" "${built}"
  assert_success
  assert_output ""
  printf '%s' "${built}" > "${A}"
  run stamp::check "${D}" "${A}" "${edited}"
  assert_failure
  assert_output --partial "[error] refusing to apply ${D}: ${A} changed after lo build wrote it (sha256 $(printf '%s' "${edited}" | sha256sum | cut -c1-12) now, "
}

# bats test_tags=real-git
@test "stamp::check refuses the artifact of another lo" {
  make_project
  edit_stamp $'\nlo dev\n' $'\nlo 0.0.0-other\n'
  run check
  assert_failure
  assert_output "[error] refusing to apply ${D}: lo 0.0.0-other built ${A}, and this is lo dev. Run 'lo build --domain ${D}' again."
}

# bats test_tags=real-git
@test "stamp::check refuses a store that changed, and only when the build read it" {
  make_project
  mkdir -p "${P}/.secrets"
  printf 'k: v\n' > "${P}/.secrets/new.yaml"
  run check
  assert_failure
  assert_output "[error] refusing to apply ${D}: the secret store .secrets changed after lo build made ${A}. Run 'lo build --domain ${D}' again."
  rm -f -- "${P}/.secrets/new.yaml"
  run build 1
  assert_success
  [ "$(sed -n 7p "${A}.stamp")" = "secrets none" ]
  printf 'k: v\n' > "${P}/.secrets/new.yaml"
  run check
  assert_success
  assert_output ""
}

# The Go twin: the rows "a stamp key that is gone", "another stamp key" and
# "no stamp key after a build that read no store" of
# TestCheckStampRefusesAnArtifactThatTheCheckoutDidNotBuild.
# bats test_tags=real-git
@test "stamp::check refuses a stamp key that is gone or another key, and needs none for secrets none" {
  make_project
  local key="${P}/clusters/${D}/.artifacts.stamp.key"
  mv -- "${key}" "${key}.away"
  run check
  assert_failure
  assert_output "[error] refusing to apply ${D}: lo cannot read the stamp key clusters/${D}/.artifacts.stamp.key, so it cannot compare the secret store .secrets with the build stamp of ${A}. Run 'lo build --domain ${D}' again."
  printf '%s\n' "$(printf 'f%.0s' {1..64})" > "${key}"
  run check
  assert_failure
  assert_output "[error] refusing to apply ${D}: the secret store .secrets changed after lo build made ${A}. Run 'lo build --domain ${D}' again."
  mv -f -- "${key}.away" "${key}"
  run check
  assert_success
  rm -f -- "${key}"
  run build 1
  assert_success
  [ ! -e "${key}" ]
  run check
  assert_success
  assert_output ""
}

# The Go twin: TestStoreMACIsTheKeyedDigestOfTheStore (the same values).
@test "stamp::store_mac is the keyed digest of the store" {
  local store="${BATS_TEST_TMPDIR}/store" key
  key="$(printf '0123456789abcdef%.0s' 1 2 3 4)"
  mkdir -p "${store}"
  printf 'k: v\n' > "${store}/a.yaml"
  [ "$(stamp::store_mac "${store}" "${key}")" = c9331e12096c4a839ed47795412b28ae181f2b4b467fdba9cccfefd6c75201f3 ]
  [ "$(stamp::store_mac "${store}" "$(printf 'f%.0s' {1..64})")" != c9331e12096c4a839ed47795412b28ae181f2b4b467fdba9cccfefd6c75201f3 ]
  [ "$(stamp::store_mac "${store}/none" "${key}")" = 081247dc68bb7fafbf13220013a0ab71db8b628d679161f87b5e5bd9e19b1494 ]
}

# The Go twin: TestArtifactsWritesNoStampWithAStampKeyThatIsNotValid.
# bats test_tags=real-git
@test "stamp::finish writes no stamp with a stamp key that is not valid, and keeps that file" {
  make_project
  local key="${P}/clusters/${D}/.artifacts.stamp.key"
  printf 'not a key\n' > "${key}"
  run build
  assert_success
  assert_output "[warn] lo build: lo cannot read or make the stamp key clusters/${D}/.artifacts.stamp.key, so it wrote no build stamp. lo deploy refuses this artifact until the next lo build."
  [ ! -e "${A}.stamp" ]
  [ "$(cat -- "${key}")" = "not a key" ]
}

# A trace (set -x) of a build and a deploy check shows neither the hash of
# a file of the store nor the stamp key: each function that reads them
# turns the trace off while it runs. The Go twin prints no trace.
# bats test_tags=real-git
@test "the stamp functions show no hash of a store file and no key in a trace" {
  make_project
  mkdir -p "${P}/.secrets"
  printf 'password: hunter2\n' > "${P}/.secrets/s.yaml"
  local trace="${BATS_TEST_TMPDIR}/trace" fd key sum
  sum="$(sha256sum < "${P}/.secrets/s.yaml" | cut -d' ' -f1)"
  exec {fd}> "${trace}"
  BASH_XTRACEFD="${fd}"
  set -x
  build
  check
  set +x
  # Unset, BASH_XTRACEFD closes its file descriptor.
  unset BASH_XTRACEFD
  key="$(head -c 64 "${P}/clusters/${D}/.artifacts.stamp.key")"
  grep -qF 'stamp::begin' "${trace}"
  run grep -cF -- "${key}" "${trace}"
  [ "${output}" = 0 ]
  run grep -cF -- "${sum}" "${trace}"
  [ "${output}" = 0 ]
}

# bats test_tags=real-git
@test "stamp::check refuses when git cannot read the checkout" {
  make_project
  break_git
  run check
  assert_failure
  [[ "${output}" == "[error] refusing to apply ${D}: lo cannot read the state of the checkout (git exited 128 in '"*"), so it cannot compare it with the build stamp of ${A}." ]]
}

# bats test_tags=real-git
@test "stamp::check refuses the artifact of another commit" {
  make_project
  local then
  then="$(stamp_head 9)"
  printf 'r\n' > "${P}/README.md"
  git -C "${P}" add README.md
  git -C "${P}" commit -q -m readme
  run check
  assert_failure
  assert_output "[error] refusing to apply ${D}: lo build made ${A} at commit ${then} ($(sed -n 5p "${A}.stamp" | cut -d' ' -f2)), and the checkout is at $(head_of "${P}") now. Run 'lo build --domain ${D}' again."
}

# bats test_tags=real-git
@test "stamp::check refuses other uncommitted changes: a tracked change, an untracked file in the scope" {
  make_project
  local want
  want="[error] refusing to apply ${D}: the uncommitted changes of the checkout are not the ones lo build saw when it made ${A} (at commit $(stamp_head 9)). Run 'lo build --domain ${D}' again."
  printf 'resources: [x]\n' > "${P}/clusters/${D}/kustomization.yaml"
  run check
  assert_failure
  assert_output "${want}"
  git -C "${P}" checkout -q -- "clusters/${D}/kustomization.yaml"
  run check
  assert_success
  mkdir -p "${P}/clusters/${D}/targets"
  printf 'kind: X\n' > "${P}/clusters/${D}/targets/new.yaml"
  run check
  assert_failure
  assert_output "${want}"
}

# A file that git assumes unchanged or skips in the work tree: git status
# does not show an edit of it, the identity does. The flag is set before
# the build, so only the edit differs. The Go twin:
# TestCheckStampRefusesAnEditOfAFileThatGitDoesNotCompare.
# bats test_tags=real-git
@test "stamp::check refuses an edit of a file that git assumes unchanged or skips in the work tree" {
  make_project
  local rel="clusters/${D}/kustomization.yaml" flag want
  want="[error] refusing to apply ${D}: the uncommitted changes of the checkout are not the ones lo build saw when it made ${A} (at commit $(git -C "${P}" rev-parse HEAD | cut -c1-12)). Run 'lo build --domain ${D}' again."
  for flag in assume-unchanged skip-worktree; do
    git -C "${P}" update-index "--${flag}" -- "${rel}"
    run build
    assert_success
    assert_output ""
    run check
    assert_success
    assert_output ""
    printf 'resources: [x]\n' > "${P}/${rel}"
    [ -z "$(git -C "${P}" status --porcelain -- "${rel}")" ]
    run check
    assert_failure
    assert_output "${want}"
    git -C "${P}" update-index "--no-${flag}" -- "${rel}"
    git -C "${P}" checkout -q -- "${rel}"
  done
}

# bats test_tags=real-git
@test "stamp::check refuses a submodule at another commit or with an untracked file" {
  make_project
  local then
  then="$(stamp_head 10)"
  printf 'x\n' > "${P}/lib/x.yaml"
  run check
  assert_failure
  assert_output "[error] refusing to apply ${D}: the repository lib changed after lo build made ${A} (other uncommitted changes). Run 'lo build --domain ${D}' again."
  git -C "${P}/lib" add x.yaml
  git -C "${P}/lib" commit -q -m x
  run check
  assert_failure
  assert_output "[error] refusing to apply ${D}: the repository lib changed after lo build made ${A} (${then} then, $(head_of "${P}/lib") now). Run 'lo build --domain ${D}' again."
}

# rebuild: the stamp part of lo build of D again; it writes a stamp, warns
# about nothing, and stamp::check accepts the artifact.
rebuild() {
  run build
  assert_success
  assert_output ""
  [ -f "${A}.stamp" ]
  run check
  assert_success
  assert_output ""
}

# edit_refused <file>: an edit of <file> after the build refuses the
# artifact as other uncommitted changes.
edit_refused() {
  local head
  head="$(stamp_head 9)"
  printf 'a: 2\n' > "${1}"
  run check
  assert_failure
  assert_output "[error] refusing to apply ${D}: the uncommitted changes of the checkout are not the ones lo build saw when it made ${A} (at commit ${head}). Run 'lo build --domain ${D}' again."
}

# The Go twin: TestCheckStampRefusesAnEditOfEachInputOfTheCheckout, the
# rows of an untracked shared base and of a tracked tmp.values.yaml.
# bats test_tags=real-git
@test "stamp::check refuses an edit of an untracked shared base or of a tracked tmp.values.yaml" {
  make_project
  mkdir -p "${P}/.targets/base"
  printf 'resources: []\n' > "${P}/.targets/base/kustomization.yaml"
  rebuild
  edit_refused "${P}/.targets/base/kustomization.yaml"
  rm -rf -- "${P}/.targets"
  printf 'a: 1\n' > "${P}/clusters/${D}/tmp.values.yaml"
  git -C "${P}" add "clusters/${D}/tmp.values.yaml"
  git -C "${P}" commit -q -m values
  rebuild
  edit_refused "${P}/clusters/${D}/tmp.values.yaml"
}

# The Go twins: TestCheckStampRefusesAnEditOfEachInputOfTheCheckout, the
# rows of the target of a tracked link and of an untracked link, and
# TestReadIdentityReadsTheTargetOfEachLink (a tracked link to a file of the
# checkout keeps the checkout clean: the file counts there).
# bats test_tags=real-git
@test "stamp::check refuses an edit of the file that a link leads to" {
  make_project
  local outside="${BATS_TEST_TMPDIR}/outside"
  ln -s kustomization.yaml "${P}/clusters/${D}/inside.yaml"
  git -C "${P}" add "clusters/${D}/inside.yaml"
  git -C "${P}" commit -q -m inside
  rebuild
  [[ "$(sed -n 9p "${A}.stamp")" == "source . "*" clean" ]]
  mkdir -p "${outside}"
  printf 'a: 1\n' > "${outside}/tracked.yaml"
  printf 'a: 1\n' > "${outside}/untracked.yaml"
  ln -s "${outside}/tracked.yaml" "${P}/clusters/${D}/tracked.yaml"
  git -C "${P}" add "clusters/${D}/tracked.yaml"
  git -C "${P}" commit -q -m link
  rebuild
  edit_refused "${outside}/tracked.yaml"
  printf 'a: 1\n' > "${outside}/tracked.yaml"
  ln -s "${outside}/untracked.yaml" "${P}/clusters/${D}/untracked.yaml"
  rebuild
  edit_refused "${outside}/untracked.yaml"
}

# The Go twin: TestArtifactsWritesNoStampForALinkToADirectoryOutsideTheCheckout.
# bats test_tags=real-git
@test "stamp::finish writes no stamp for a link to a directory outside the checkout" {
  make_project
  local outside
  ln -s ../../lib "${P}/clusters/${D}/lib"
  rebuild
  outside="$(cd -P "${BATS_TEST_TMPDIR}" && pwd -P)/outside"
  mkdir -p "${outside}"
  ln -s "${outside}" "${P}/clusters/${D}/base"
  run build
  assert_success
  assert_output "[warn] lo build: lo cannot read the state of the checkout (the link clusters/${D}/base leads to the directory ${outside} outside the checkout), so it wrote no build stamp. lo deploy refuses this artifact until the next lo build."
  [ ! -e "${A}.stamp" ]
  run check
  assert_failure
  [[ "${output}" == "[error] refusing to apply ${D}: ${A} has no build stamp (${A}.stamp)"* ]]
}

# The Go twin: TestCheckStampRefusesTheStampOfAnotherProjectOfTheCheckout.
# Two projects in one checkout have the same source lines; the project
# line tells them apart.
# bats test_tags=real-git
@test "stamp::check refuses the stamp of another project of the checkout" {
  hermetic_git
  local root name
  root="$(cd -P "${BATS_TEST_TMPDIR}" && pwd -P)/root"
  for name in a b; do
    mkdir -p "${root}/${name}/clusters/${D}"
    printf 'resources: []\n' > "${root}/${name}/clusters/${D}/kustomization.yaml"
  done
  printf '%s\n' '**/clusters/*/artifacts.yaml' '**/clusters/*/artifacts.yaml.stamp' '**/clusters/*/artifacts.yaml.stamp.*' > "${root}/.gitignore"
  git -C "${root}" init -q -b main
  git -C "${root}" add .
  git -C "${root}" commit -q -m "two projects"
  cp -- "${A}" "${root}/a/clusters/${D}/artifacts.yaml"
  export PATH_BASE="${root}/a" PATH_CLUSTERS="${root}/a/clusters" PATH_LOK8S="${root}/a/.lok8s"
  export PATH_SCRIPTS="${PATH_LOK8S}"
  A="${root}/a/clusters/${D}/artifacts.yaml"
  run build 1
  assert_success
  assert_output ""
  [ "$(sed -n 8p "${A}.stamp")" = "project a" ]
  [ "$(sed -n 9p "${A}.stamp")" = "source .. $(git -C "${root}" rev-parse HEAD) clean" ]
  run check
  assert_success
  assert_output ""
  cp -- "${A}" "${A}.stamp" "${root}/b/clusters/${D}/"
  export PATH_BASE="${root}/b" PATH_CLUSTERS="${root}/b/clusters" PATH_LOK8S="${root}/b/.lok8s"
  export PATH_SCRIPTS="${PATH_LOK8S}"
  A="${root}/b/clusters/${D}/artifacts.yaml"
  run check
  assert_failure
  assert_output "[error] refusing to apply ${D}: lo build made ${A} for the project in the folder a of its checkout, and this project is in the folder b. Run 'lo build --domain ${D}' again."
}

# The Go twin: TestArtifactsWritesNoStampWhenTheCheckoutChangesWhileItRuns.
# bats test_tags=real-git
@test "stamp::finish writes no stamp when the checkout changes while the build runs" {
  make_project
  stamp::begin "${D}" 0
  printf 'touched\n' > "${P}/clusters/${D}/new.yaml"
  run stamp::finish "${D}" "${A}" 2 "$(stamp::file_sum "${A}")"
  assert_success
  assert_output "[warn] lo build: the checkout changed while lo build ran, so it wrote no build stamp. lo deploy refuses this artifact until the next lo build."
  [ ! -e "${A}.stamp" ]
}

# The Go twin: TestArtifactsWritesNoStampWhenTheStoreChangesWhileItRuns.
# The identity leaves the store out, so only the two digests of the store
# see the change.
# The rows above call stamp::begin and stamp::finish themselves (the build
# helper). This row goes through build::artifacts in a git checkout: a
# build gives a stamp that stamp::check accepts, and a render that writes
# a file into the checkout gives the warning and no stamp, because
# build::artifacts reads the checkout before and after the render. The Go
# twin: TestArtifactsWritesNoStampWhenTheCheckoutChangesWhileItRuns.
# bats test_tags=real-git
@test "build::artifacts reads the checkout before and after the render" {
  make_project
  import() { :; }
  source "${_PROJECT_ROOT}/.lok8s/utils/template.sh"
  source "${_PROJECT_ROOT}/.lok8s/libs/build"
  unset -f import
  template::envsubst_whitelist() { echo ""; }
  # The render: two ConfigMaps. With TOUCH set, the render also writes
  # that file.
  kustomize() {
    [[ "${1}" != build || -z "${TOUCH:-}" ]] || printf 'touched\n' > "${TOUCH}"
    printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: a\n---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: b\n'
  }
  export -f kustomize
  rm -f -- "${A}" "${A}.stamp"
  run build::artifacts "${D}"
  assert_success
  [ -f "${A}.stamp" ]
  [ "$(sed -n 4p "${A}.stamp")" = "artifact sha256:$(sha256sum < "${A}" | cut -d' ' -f1) 2" ]
  [ "$(sed -n 9p "${A}.stamp")" = "source . $(git -C "${P}" rev-parse HEAD) clean" ]
  run check
  assert_success
  assert_output ""
  export TOUCH="${P}/clusters/${D}/new.yaml"
  run build::artifacts "${D}"
  assert_success
  assert_output --partial "[warn] lo build: the checkout changed while lo build ran, so it wrote no build stamp. lo deploy refuses this artifact until the next lo build."
  [ -f "${TOUCH}" ]
  [ ! -e "${A}.stamp" ]
}

# bats test_tags=real-git
@test "stamp::finish writes no stamp when the store changes while the build runs" {
  make_project
  mkdir -p "${P}/.secrets"
  stamp::begin "${D}" 0
  printf 'touched\n' > "${P}/.secrets/new.yaml"
  run stamp::finish "${D}" "${A}" 2 "$(stamp::file_sum "${A}")"
  assert_success
  assert_output "[warn] lo build: the secret store .secrets changed while lo build ran, so it wrote no build stamp. lo deploy refuses this artifact until the next lo build."
  [ ! -e "${A}.stamp" ]
}

# build::artifacts hashes the temp file of the render before the mv: the
# stamp records the hash that it is given, not the bytes that are at the
# path of the artifact when the stamp is written.
# bats test_tags=real-git
@test "stamp::finish records the hash that it is given, not the file on disk" {
  make_project
  local given
  given="$(printf 'b%.0s' {1..64})"
  stamp::begin "${D}" 0
  run stamp::finish "${D}" "${A}" 2 "${given}"
  assert_success
  assert_output ""
  [ "$(sed -n 4p "${A}.stamp")" = "artifact sha256:${given} 2" ]
}

# The Go twin: TestArtifactsWritesNoStampWhenGitFails.
# bats test_tags=real-git
@test "stamp::finish writes no stamp when git cannot read the checkout" {
  make_project
  break_git
  run build
  assert_success
  [[ "${output}" == "[warn] lo build: lo cannot read the state of the checkout (git exited 128 in '"*"), so it wrote no build stamp. lo deploy refuses this artifact until the next lo build." ]]
  [ ! -e "${A}.stamp" ]
}

# The Go twin: TestArtifactsWarnsWhenGitDoesNotIgnoreTheStamp.
# stamp::finish does not write over an entry at the path of the stamp that
# is not a regular file: mv would replace a named pipe, and put the stamp
# into a folder that a link leads to. The entry stays, and nothing goes
# into the folder.
# bats test_tags=real-git
@test "stamp::finish does not write over a stamp that is not a regular file: a named pipe, a link to a folder" {
  make_project
  local dir="${BATS_TEST_TMPDIR}/folder"
  local want="[warn] lo build: the build stamp ${A}.stamp is not a regular file, so lo build did not write over it. Remove it, then run lo build again. Until then, lo deploy refuses this artifact."
  rm -f -- "${A}.stamp"
  mkfifo "${A}.stamp"
  run build
  assert_success
  assert_output "${want}"
  [ -p "${A}.stamp" ]
  rm -f -- "${A}.stamp"
  mkdir "${dir}"
  ln -s "${dir}" "${A}.stamp"
  run build
  assert_success
  assert_output "${want}"
  [ -L "${A}.stamp" ]
  [ "$(readlink -- "${A}.stamp")" = "${dir}" ]
  [ -z "$(ls -A -- "${dir}")" ]
  run compgen -G "${A}.stamp.*"
  assert_failure
}

# One [warn] line names each of the stamp and the stamp key that git does
# not ignore, and its .gitignore line. The Go twin:
# TestArtifactsWarnsWhenGitDoesNotIgnoreTheStamp.
# bats test_tags=real-git
@test "stamp::finish warns when git does not ignore the stamp or the stamp key" {
  make_project
  local stamp="clusters/${D}/artifacts.yaml.stamp" key="clusters/${D}/.artifacts.stamp.key"
  local sg='"**/clusters/*/artifacts.yaml.stamp"' kg='"**/clusters/*/.artifacts.stamp.key"'
  : > "${P}/.gitignore"
  run build
  assert_success
  assert_output "[warn] lo build: git does not ignore ${stamp} and ${key}. Add ${sg} and ${kg} to .gitignore."
  [ -f "${A}.stamp" ]
  printf '%s\n' "${KEY_GLOBS[@]}" > "${P}/.gitignore"
  run build
  assert_success
  assert_output "[warn] lo build: git does not ignore ${stamp}. Add ${sg} to .gitignore."
  printf '%s\n' "${STAMP_GLOBS[@]}" > "${P}/.gitignore"
  run build
  assert_success
  assert_output "[warn] lo build: git does not ignore ${key}. Add ${kg} to .gitignore."
}

# A --no-secrets build makes no stamp key, so the warning does not name a
# key that is not there. The Go twin:
# TestArtifactsChecksTheStampKeyOnlyWhenItIsThere.
# bats test_tags=real-git
@test "stamp::finish checks the stamp key only when it is there" {
  make_project 1
  [ ! -e "${PATH_CLUSTERS}/${D}/.artifacts.stamp.key" ]
  : > "${P}/.gitignore"
  run build 1
  assert_success
  assert_output "[warn] lo build: git does not ignore clusters/${D}/artifacts.yaml.stamp. Add \"**/clusters/*/artifacts.yaml.stamp\" to .gitignore."
}

# --- main::deploy -----------------------------------------------------------------

# The Go twin: TestDeployRefusesAnArtifactWithoutABuildStamp. Both routes:
# the full apply and the label subset. No kubectl call.
@test "main::deploy refuses an artifact without a build stamp" {
  command -v yq > /dev/null || cannot_run "yq is not installed"
  :args() {
    shift
    while (( $# )); do
      case "$1" in
        -l|--label) label="${2:-}"; shift ;;
      esac
      shift
    done
  }
  _resolve_kubeconfig_for_domain() { :; }
  export KUBECTL_CALLS="${BATS_TEST_TMPDIR}/kubectl.calls"
  kubectl() { echo "kubectl $*" >> "${KUBECTL_CALLS}"; }
  export DOMAIN_NAME="${D}"
  TZ=UTC touch -t 202610030405.06 "${A}"
  local want="[error] refusing to apply ${D}: ${A} has no build stamp (${A}.stamp), so lo cannot tell which checkout built it (the file is from 2026-10-03T04:05:06Z). Run 'lo build --domain ${D}', then 'lo deploy --domain ${D}' again."
  run main::deploy
  assert_failure
  assert_output "${want}"
  run main::deploy -l app=web
  assert_failure
  assert_output "${want}"
  [ ! -e "${KUBECTL_CALLS}" ]
}
