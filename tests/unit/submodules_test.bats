#!/usr/bin/env bats
# submodules_test.bats: unit tests for .lok8s/utils/submodules.sh, and for the
# two callers bootstrap::_check_submodules and build::_warn_submodules (the Go
# twins: internal/submodules, internal/bootstrap/submodules_test.go and
# internal/cli/submodules_test.go). The table of submodules::parse is the
# table of the Go test, line for line.

setup() {
  load "../test_helper"
  setup_tmpdir
  import() { :; }
  source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap"
  source "${_PROJECT_ROOT}/.lok8s/libs/build"
  unset -f import
  H="$(printf 'a%.0s' {1..40})"
  STUB_BIN="${BATS_TEST_TMPDIR}/stubbin"
  GIT_CALLS="${BATS_TEST_TMPDIR}/git.calls"
}

teardown() {
  teardown_tmpdir
}

# --- Helpers ------------------------------------------------------------------

# parse_gives <porcelain> <item>...: submodules::parse reads exactly these
# "<path>|<states>" items, in this order.
parse_gives() {
  local _in="${1}" _o
  shift
  local -a _got=()
  submodules::parse "${_in}"
  for _o in "${_SUBMODULES_OFF[@]}"; do
    _got+=("${_o/$'\t'/|}")
  done
  if [[ "$(printf '%s\n' "${_got[@]}")" != "$(printf '%s\n' "$@")" ]]; then
    printf 'input: %q\ngot:\n' "${_in}"
    printf '  %s\n' "${_got[@]}"
    printf 'want:\n'
    printf '  %s\n' "$@"
    return 1
  fi
}

# stub_git <rc> <output>: a git first on PATH that records its arguments and
# two variables of its environment, prints <output> and exits <rc>.
stub_git() {
  mkdir -p "${STUB_BIN}"
  printf '%s' "${2}" > "${BATS_TEST_TMPDIR}/git.out"
  {
    printf '#!/usr/bin/env bash\n'
    printf 'printf "%%s GIT_DIR=%%s GIT_OPTIONAL_LOCKS=%%s\\n" "$*" "${GIT_DIR-unset}" "${GIT_OPTIONAL_LOCKS-unset}" >> %q\n' "${GIT_CALLS}"
    printf 'cat %q\n' "${BATS_TEST_TMPDIR}/git.out"
    printf 'exit %d\n' "${1}"
  } > "${STUB_BIN}/git"
  chmod +x "${STUB_BIN}/git"
  export PATH="${STUB_BIN}:${PATH}"
}

# checkout_dir <dir>: a directory with a .git directory and a .gitmodules file.
checkout_dir() {
  mkdir -p "${1}/.git"
  printf '[submodule "lib"]\n\tpath = lib\n\turl = ../lib\n' > "${1}/.gitmodules"
}

# skip_in_checkout <dir>: skip a test that needs no .git entry at or above dir.
skip_in_checkout() {
  local _d="${1}"
  while :; do
    [[ ! -e "${_d}/.git" ]] || skip "the temp directory is inside a git checkout (${_d})"
    [[ "${_d}" != / && -n "${_d}" ]] || return 0
    _d="$(dirname "${_d}")"
  done
}

# stub_check <checked> <git-rc> <item>...: a submodules::check that sets these
# results ("<path><TAB><states>" items) and runs nothing.
stub_check() {
  _STUB_CHECKED="${1}" _STUB_RC="${2}"
  shift 2
  _STUB_OFF=("$@")
  submodules::check() {
    _SUBMODULES_CHECKED="${_STUB_CHECKED}" _SUBMODULES_GIT_RC="${_STUB_RC}"
    _SUBMODULES_OFF=("${_STUB_OFF[@]}")
  }
}

# hermetic_git: the real git with no user or system configuration (an empty
# global file that a test can write to), a fixed author, and none of the
# variables that point git at another repository.
hermetic_git() {
  command -v git > /dev/null || skip "git is not installed"
  export HOME="${BATS_TEST_TMPDIR}/home" XDG_CONFIG_HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}"
  export GIT_CONFIG_GLOBAL="${HOME}/gitconfig" GIT_CONFIG_NOSYSTEM=1
  : > "${GIT_CONFIG_GLOBAL}"
  export GIT_AUTHOR_NAME="lo test" GIT_AUTHOR_EMAIL=test@example.com
  export GIT_COMMITTER_NAME="lo test" GIT_COMMITTER_EMAIL=test@example.com
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY \
    GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT \
    GIT_CEILING_DIRECTORIES
}

# make_fixture: PROJ, a project in a git checkout with one submodule, lib, at
# the commit that the project pins (its source repository: SRC). The stderr
# of git goes to a log: a host tool can print a harmless line there.
make_fixture() {
  SRC="${BATS_TEST_TMPDIR}/src" PROJ="${BATS_TEST_TMPDIR}/proj"
  GIT_LOG="${BATS_TEST_TMPDIR}/git-setup.log"
  mkdir -p "${SRC}" "${PROJ}"
  printf 'a: 1\n' > "${SRC}/lib.yaml"
  git -C "${SRC}" init -q -b main 2>> "${GIT_LOG}"
  git -C "${SRC}" add . 2>> "${GIT_LOG}"
  git -C "${SRC}" commit -q -m lib 2>> "${GIT_LOG}"
  printf 'resources: []\n' > "${PROJ}/kustomization.yaml"
  git -C "${PROJ}" init -q -b main 2>> "${GIT_LOG}"
  git -C "${PROJ}" -c protocol.file.allow=always submodule add -q "${SRC}" lib 2>> "${GIT_LOG}"
  git -C "${PROJ}" add . 2>> "${GIT_LOG}"
  git -C "${PROJ}" commit -q -m project 2>> "${GIT_LOG}"
}

# commit_in <checkout> <file>: a new commit in the checkout.
commit_in() {
  printf 'new\n' > "${1}/${2}"
  git -C "${1}" add "${2}"
  git -C "${1}" commit -q -m "${2}"
}

# off_is <item>...: the result of the last submodules::check, as
# "<path>|<states>" items.
off_is() {
  local _o
  local -a _got=()
  for _o in "${_SUBMODULES_OFF[@]}"; do
    _got+=("${_o/$'\t'/|}")
  done
  if [[ "${_SUBMODULES_CHECKED}" != 1 || "${_SUBMODULES_GIT_RC}" != 0 || "$(printf '%s\n' "${_got[@]}")" != "$(printf '%s\n' "$@")" ]]; then
    printf 'checked=%s rc=%s got:\n' "${_SUBMODULES_CHECKED}" "${_SUBMODULES_GIT_RC}"
    printf '  %s\n' "${_got[@]}"
    printf 'want:\n'
    printf '  %s\n' "$@"
    return 1
  fi
}

# --- submodules::parse --------------------------------------------------------

@test "submodules::parse reads only the lines of submodules" {
  parse_gives ""
  parse_gives "1 .M N... 100644 100644 100644 ${H} ${H} kustomization.yaml"
  parse_gives "1 M. N... 100644 100644 100644 ${H} ${H} clusters/a/secrets/.gitignore"
  parse_gives $'? clusters/\n! .cache/'
  parse_gives "# branch.oid ${H}"
  parse_gives "1 .M SC.. 160000 160000 160000 ${H} ${H} lib" "lib|not at the pinned commit"
  parse_gives "1 .M S.M. 160000 160000 160000 ${H} ${H} lib" "lib|uncommitted changes"
  parse_gives "1 .M S..U 160000 160000 160000 ${H} ${H} lib" "lib|untracked files"
  parse_gives "1 .M SCMU 160000 160000 160000 ${H} ${H} lib" "lib|not at the pinned commit, uncommitted changes, untracked files"
  parse_gives "1 M. S... 160000 160000 160000 ${H} ${H} lib" "lib|not at the pinned commit"
  parse_gives "1 A. S... 000000 160000 160000 $(printf '0%.0s' {1..40}) ${H} lib" "lib|not at the pinned commit"
  parse_gives "1 .D S... 160000 160000 000000 ${H} ${H} lib"
  parse_gives "2 R. S... 160000 160000 160000 ${H} ${H} R100 apps/lib"$'\t'"lib" "apps/lib|not at the pinned commit"
  parse_gives "u UU S... 160000 160000 160000 160000 ${H} ${H} ${H} lib" "lib|not at the pinned commit"
  parse_gives "1 .M SC.. 160000 160000 160000 ${H} ${H} my lib" "my lib|not at the pinned commit"
}

@test "submodules::parse skips a line of another shape" {
  parse_gives "1 .M SC.. 160000 160000"
  parse_gives "1 .M SC.. 160000 160000 160000 ${H} ${H} "
  parse_gives "1 .M SC... 160000 160000 160000 ${H} ${H} lib"
  parse_gives "1 .MM SC.. 160000 160000 160000 ${H} ${H} lib"
}

@test "submodules::parse keeps the order of the output" {
  parse_gives "1 .M N... 100644 100644 100644 ${H} ${H} a.txt
1 .M S..U 160000 160000 160000 ${H} ${H} b
? x
1 .M SC.. 160000 160000 160000 ${H} ${H} a" "b|untracked files" "a|not at the pinned commit"
}

# --- submodules::check: the call ----------------------------------------------

@test "submodules::check runs no git without a .git entry or a .gitmodules file" {
  stub_git 0 "1 .M SC.. 160000 160000 160000 ${H} ${H} lib"
  local plain="${BATS_TEST_TMPDIR}/plain" nomod="${BATS_TEST_TMPDIR}/nomod" moddir="${BATS_TEST_TMPDIR}/moddir" d
  mkdir -p "${plain}" "${nomod}/.git" "${moddir}/.git" "${moddir}/.gitmodules"
  skip_in_checkout "${plain}"
  for d in "${plain}" "${nomod}" "${moddir}" "${plain}/gone"; do
    submodules::check "${d}"
    [[ "${_SUBMODULES_CHECKED}" == 0 && "${_SUBMODULES_GIT_RC}" == 0 && ${#_SUBMODULES_OFF[@]} -eq 0 ]] || {
      echo "${d}: checked=${_SUBMODULES_CHECKED} rc=${_SUBMODULES_GIT_RC} off=${_SUBMODULES_OFF[*]}"
      return 1
    }
  done
  [[ ! -e "${GIT_CALLS}" ]]
}

@test "submodules::check runs one git status of the project without the repository variables" {
  local proj="${BATS_TEST_TMPDIR}/proj" link="${BATS_TEST_TMPDIR}/link" physical
  checkout_dir "${proj}"
  mkdir -p "${proj}/clusters/a"
  ln -s "${proj}" "${link}"
  physical="$(cd -P "${proj}" && pwd -P)"
  stub_git 0 "1 .M SC.. 160000 160000 160000 ${H} ${H} lib"
  export GIT_DIR=/nowhere GIT_WORK_TREE=/nowhere GIT_OPTIONAL_LOCKS=1
  submodules::check "${link}"
  off_is "lib|not at the pinned commit"
  submodules::check "${link}/clusters/a"
  run cat "${GIT_CALLS}"
  assert_output "-C ${physical} status --porcelain=v2 --ignore-submodules=none -- . GIT_DIR=unset GIT_OPTIONAL_LOCKS=0
-C ${physical}/clusters/a status --porcelain=v2 --ignore-submodules=none -- . GIT_DIR=unset GIT_OPTIONAL_LOCKS=0"
}

@test "submodules::check gives the exit code of a failed git and reads none of its output" {
  local proj="${BATS_TEST_TMPDIR}/proj"
  checkout_dir "${proj}"
  stub_git 128 "1 .M SC.. 160000 160000 160000 ${H} ${H} lib"
  submodules::check "${proj}"
  [[ "${_SUBMODULES_CHECKED}" == 1 && "${_SUBMODULES_GIT_RC}" == 128 && ${#_SUBMODULES_OFF[@]} -eq 0 ]]
}

@test "submodules::check gives 127 when git is not found" {
  local proj="${BATS_TEST_TMPDIR}/proj" nogit="${BATS_TEST_TMPDIR}/nogit" envbin
  checkout_dir "${proj}"
  envbin="$(command -v env)"
  mkdir -p "${nogit}"
  ln -s "${envbin}" "${nogit}/env"
  PATH="${nogit}" submodules::check "${proj}"
  [[ "${_SUBMODULES_CHECKED}" == 1 && "${_SUBMODULES_GIT_RC}" == 127 && ${#_SUBMODULES_OFF[@]} -eq 0 ]]
}

# --- submodules::check: the real git ------------------------------------------
# The argsh container of CI has no git, so these tests skip there. CI runs the
# real-git tag again on the runner, where a skip fails the step.

# bats test_tags=real-git
@test "a changed, staged or untracked file of the project gives no line" {
  hermetic_git
  make_fixture
  submodules::check "${PROJ}"
  off_is
  printf 'resources: [a.yaml]\n' > "${PROJ}/kustomization.yaml"
  mkdir -p "${PROJ}/clusters/a/secrets"
  printf '*\n' > "${PROJ}/clusters/a/secrets/.gitignore"
  printf 'b: 2\n' > "${PROJ}/staged.yaml"
  git -C "${PROJ}" add staged.yaml
  submodules::check "${PROJ}"
  off_is
}

# bats test_tags=real-git
@test "a commit, a change, a new file and a staged gitlink in a submodule each give their state" {
  hermetic_git
  make_fixture
  commit_in "${PROJ}/lib" next.yaml
  submodules::check "${PROJ}"
  off_is "lib|not at the pinned commit"
  printf 'a: 2\n' > "${PROJ}/lib/lib.yaml"
  printf 'c: 3\n' > "${PROJ}/lib/new.yaml"
  submodules::check "${PROJ}"
  off_is "lib|not at the pinned commit, uncommitted changes, untracked files"
  printf 'a: 1\n' > "${PROJ}/lib/lib.yaml"
  rm "${PROJ}/lib/new.yaml"
  git -C "${PROJ}" add lib
  submodules::check "${PROJ}"
  off_is "lib|not at the pinned commit"
}

# bats test_tags=real-git
@test "the check overrides diff.ignoreSubmodules of the global configuration" {
  hermetic_git
  make_fixture
  printf '[diff]\n\tignoreSubmodules = all\n' > "${GIT_CONFIG_GLOBAL}"
  commit_in "${PROJ}/lib" next.yaml
  run git -C "${PROJ}" status --porcelain=v2
  refute_output --partial " lib"
  submodules::check "${PROJ}"
  off_is "lib|not at the pinned commit"
}

# bats test_tags=real-git
@test "the check overrides ignore = all in .gitmodules" {
  hermetic_git
  make_fixture
  git -C "${PROJ}" config -f .gitmodules submodule.lib.ignore all
  git -C "${PROJ}" add .gitmodules
  git -C "${PROJ}" commit -q -m ignore
  commit_in "${PROJ}/lib" next.yaml
  run git -C "${PROJ}" status --porcelain=v2
  refute_output --partial " lib"
  submodules::check "${PROJ}"
  off_is "lib|not at the pinned commit"
}

# bats test_tags=real-git
@test "a submodule that is not initialised or whose directory is gone does not count" {
  hermetic_git
  make_fixture
  git -C "${BATS_TEST_TMPDIR}" -c protocol.file.allow=always clone -q "${PROJ}" clone 2>> "${GIT_LOG}"
  [[ -d "${BATS_TEST_TMPDIR}/clone/lib" && -z "$(ls -A "${BATS_TEST_TMPDIR}/clone/lib")" ]]
  submodules::check "${BATS_TEST_TMPDIR}/clone"
  off_is
  rm -rf "${PROJ}/lib"
  submodules::check "${PROJ}"
  off_is
}

# bats test_tags=real-git
@test "the check reads the submodules of a linked worktree, not those of the main checkout" {
  hermetic_git
  make_fixture
  local wt="${BATS_TEST_TMPDIR}/wt"
  commit_in "${PROJ}/lib" main-only.yaml
  git -C "${PROJ}" worktree add -q -b wt "${wt}" 2>> "${GIT_LOG}"
  [[ -f "${wt}/.git" ]]
  submodules::check "${PROJ}"
  off_is "lib|not at the pinned commit"
  submodules::check "${wt}"
  off_is
  git -C "${wt}" -c protocol.file.allow=always submodule update --init -q 2>> "${GIT_LOG}"
  submodules::check "${wt}"
  off_is
  commit_in "${wt}/lib" wt-only.yaml
  submodules::check "${wt}"
  off_is "lib|not at the pinned commit"
}

# bats test_tags=real-git
@test "the check reads only the submodules inside the project directory" {
  hermetic_git
  make_fixture
  git -C "${PROJ}" -c protocol.file.allow=always submodule add -q "${SRC}" apps/lib2 2>> "${GIT_LOG}"
  git -C "${PROJ}" commit -q -m lib2
  commit_in "${PROJ}/lib" next.yaml
  printf 'd: 4\n' > "${PROJ}/apps/lib2/new.yaml"
  submodules::check "${PROJ}/apps"
  off_is "lib2|untracked files"
  submodules::check "${PROJ}"
  off_is "apps/lib2|untracked files" "lib|not at the pinned commit"
}

# --- bootstrap::_check_submodules ---------------------------------------------

@test "bootstrap::_check_submodules stops a cluster that is not a kind cluster" {
  stub_check 1 0 "lib"$'\t'"not at the pinned commit" "apps/lib2"$'\t'"uncommitted changes, untracked files"
  run bootstrap::_check_submodules kubeone
  assert_failure 1
  assert_output "[error] bootstrap: submodule lib: not at the pinned commit
[error] bootstrap: submodule apps/lib2: uncommitted changes, untracked files
[error] bootstrap: 2 submodule(s) not at the commit that the project pins, or with changes, so lo stops before the render. Check out the pinned commits (git submodule update), or pass --allow-unpinned-submodules"
}

@test "bootstrap::_check_submodules warns with --allow-unpinned-submodules" {
  stub_check 1 0 "lib"$'\t'"not at the pinned commit"
  local bootstrap_allow_unpinned=1
  run bootstrap::_check_submodules kubeone
  assert_success
  assert_output "[warn] bootstrap: submodule lib: not at the pinned commit
[warn] bootstrap: lo renders these submodules as they are on disk (--allow-unpinned-submodules)"
}

@test "bootstrap::_check_submodules warns on a kind cluster, with or without the flag" {
  stub_check 1 0 "lib"$'\t'"untracked files"
  local want="[warn] bootstrap: submodule lib: untracked files
[warn] bootstrap: lo renders these submodules as they are on disk (a kind cluster)"
  run bootstrap::_check_submodules lo
  assert_success
  assert_output "${want}"
  local bootstrap_allow_unpinned=1
  run bootstrap::_check_submodules lo
  assert_success
  assert_output "${want}"
}

@test "bootstrap::_check_submodules stops on a failed git, and a kind cluster only warns" {
  stub_check 1 128
  run bootstrap::_check_submodules kubeone
  assert_failure 1
  assert_output "[error] bootstrap: lo cannot check the submodules (git exited 128), so it stops before the render. To render them as they are on disk, pass --allow-unpinned-submodules"
  run bootstrap::_check_submodules lo
  assert_success
  assert_output "[warn] bootstrap: lo cannot check the submodules (git exited 128)"
}

@test "bootstrap::_check_submodules prints nothing when nothing is off or nothing is checked" {
  stub_check 1 0
  run bootstrap::_check_submodules kubeone
  assert_success
  assert_output ""
  stub_check 0 0
  run bootstrap::_check_submodules kubeone
  assert_success
  assert_output ""
}

# --- build::_warn_submodules --------------------------------------------------

@test "build::_warn_submodules warns once for all the submodules that are off" {
  stub_check 1 0 "lib"$'\t'"not at the pinned commit" "apps/lib2"$'\t'"uncommitted changes, untracked files"
  run build::_warn_submodules
  assert_success
  assert_output "[warn] lo build: the build renders submodules that are not at the commit that the project pins, or that have changes: lib (not at the pinned commit); apps/lib2 (uncommitted changes, untracked files)"
}

@test "build::_warn_submodules warns on a failed git and is silent when nothing is off" {
  stub_check 1 128
  run build::_warn_submodules
  assert_success
  assert_output "[warn] lo build: lo cannot check the submodules (git exited 128)"
  stub_check 1 0
  run build::_warn_submodules
  assert_success
  assert_output ""
}
