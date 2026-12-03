#!/usr/bin/env bats
# submodules_test.bats: unit tests for .lok8s/utils/submodules.sh, and for the
# two callers bootstrap::_check_submodules (with bootstrap::_render_reads) and
# build::_warn_submodules (the Go twins: internal/submodules,
# internal/bootstrap/submodules_test.go and internal/cli/submodules_test.go).
# The tables of submodules::parse_status, submodules::parse_index,
# submodules::printable and submodules::first_line are the tables of the Go
# test, line for line, and so are the tree and the table of the forms of
# bootstrap::_render_reads.

setup() {
  load "../test_helper"
  setup_tmpdir
  import() { :; }
  source "${_PROJECT_ROOT}/.lok8s/libs/bootstrap"
  source "${_PROJECT_ROOT}/.lok8s/libs/build"
  unset -f import
  H="$(printf 'a%.0s' {1..40})"
  Z="$(printf '0%.0s' {1..40})"
  STUB_BIN="${BATS_TEST_TMPDIR}/stubbin"
  export STUB_OUT="${BATS_TEST_TMPDIR}/stubout"
  export GIT_CALLS="${BATS_TEST_TMPDIR}/git.calls"
}

teardown() {
  teardown_tmpdir
}

# --- Helpers ------------------------------------------------------------------

# moved <path>: the status entry of a submodule with a new commit; link
# <path>: the ls-files -v record of a gitlink.
moved() { printf '1 .M SC.. 160000 160000 160000 %s %s %s' "${H}" "${H}" "${1}"; }
link() { printf 'H 160000 %s 0\t%s' "${H}" "${1}"; }

# status_gives <want> <field>...: submodules::parse_status reads the fields
# as <want>: "<modified> <untracked>|<moved>,<moved>,...".
status_gives() {
  local _want="${1}" _got _p
  shift
  submodules::parse_status "$@"
  _got="${_SUBMODULES_PS_M} ${_SUBMODULES_PS_U}|"
  for _p in "${_SUBMODULES_PS_MOVED[@]+"${_SUBMODULES_PS_MOVED[@]}"}"; do _got+="${_p},"; done
  if [[ "${_got}" != "${_want}" ]]; then
    printf 'fields:'; printf ' %q' "$@"; printf '\ngot:  %q\nwant: %q\n' "${_got}" "${_want}"
    return 1
  fi
}

# index_gives <want> <record>...: submodules::parse_index reads the records
# as <want>: "<links>|<assumed>|<skipped>", each list "<path>,<path>,...".
index_gives() {
  local _want="${1}" _got="" _p
  shift
  submodules::parse_index "$@"
  for _p in "${_SUBMODULES_PI_LINKS[@]+"${_SUBMODULES_PI_LINKS[@]}"}"; do _got+="${_p},"; done
  _got+="|"
  for _p in "${_SUBMODULES_PI_ASSUMED[@]+"${_SUBMODULES_PI_ASSUMED[@]}"}"; do _got+="${_p},"; done
  _got+="|"
  for _p in "${_SUBMODULES_PI_SKIPPED[@]+"${_SUBMODULES_PI_SKIPPED[@]}"}"; do _got+="${_p},"; done
  if [[ "${_got}" != "${_want}" ]]; then
    printf 'records:'; printf ' %q' "$@"; printf '\ngot:  %q\nwant: %q\n' "${_got}" "${_want}"
    return 1
  fi
}

# text_is <in> <printable> <first-line>
text_is() {
  local _p _f
  _p="$(submodules::printable "${1}"; printf x)"; _p="${_p%x}"
  _f="$(submodules::first_line "${1}"; printf x)"; _f="${_f%x}"
  if [[ "${_p}" != "${2}" || "${_f}" != "${3}" ]]; then
    printf 'in %q: printable %q, first line %q; want %q, %q\n' "${1}" "${_p}" "${_f}" "${2}" "${3}"
    return 1
  fi
}

# stub_git: a git first on PATH that records its arguments and some
# variables of its environment (the names of the GIT_CONFIG_KEY_<n> and
# GIT_CONFIG_VALUE_<n> that are set, after "config="), then prints the
# fields that git_answer set for its directory and command, or fails as
# git_fail set.
stub_git() {
  mkdir -p "${STUB_BIN}" "${STUB_OUT}"
  cat > "${STUB_BIN}/git" <<'STUB'
#!/usr/bin/env bash
printf '%s GIT_DIR=%s GIT_INDEX_FILE=%s GIT_OPTIONAL_LOCKS=%s GIT_CONFIG_COUNT=%s GIT_CONFIG_PARAMETERS=%s config=%s\n' "$*" \
  "${GIT_DIR-unset}" "${GIT_INDEX_FILE-unset}" "${GIT_OPTIONAL_LOCKS-unset}" "${GIT_CONFIG_COUNT-unset}" \
  "${GIT_CONFIG_PARAMETERS-unset}" "${!GIT_CONFIG_KEY_*}${!GIT_CONFIG_VALUE_*}" >> "${GIT_CALLS}"
dir="" sub=""
while (( $# > 0 )); do
  case "${1}" in
    -c) shift 2 ;;
    -C) dir="${2}"; shift 2 ;;
    --git-dir=* | --work-tree=*) shift ;;
    *) sub="${1}"; break ;;
  esac
done
key="${dir//\//_}.${sub}"
for f in "${STUB_OUT}/${key}" "${STUB_OUT}/all"; do
  if [[ -f "${f}.rc" ]]; then
    [[ ! -f "${f}.stderr" ]] || cat "${f}.stderr" >&2
    exit "$(cat "${f}.rc")"
  fi
done
[[ ! -f "${STUB_OUT}/${key}" ]] || cat "${STUB_OUT}/${key}"
exit 0
STUB
  chmod +x "${STUB_BIN}/git"
  export PATH="${STUB_BIN}:${PATH}"
}

# git_answer <dir> <command> <field>...: what the stub prints for a call of
# <command> (status, ls-files) in <dir>: each field and a NUL byte.
git_answer() {
  local _key="${1//\//_}.${2}"
  shift 2
  mkdir -p "${STUB_OUT}"
  : > "${STUB_OUT}/${_key}"
  (( $# == 0 )) || printf '%s\0' "$@" > "${STUB_OUT}/${_key}"
}

# git_fail <rc> <stderr> [<dir> <command>]: the stub exits <rc> after it
# prints <stderr>, for each call or for that one.
git_fail() {
  local _key="all"
  [[ -z "${3:-}" ]] || _key="${3//\//_}.${4}"
  mkdir -p "${STUB_OUT}"
  printf '%s' "${1}" > "${STUB_OUT}/${_key}.rc"
  printf '%s' "${2}" > "${STUB_OUT}/${_key}.stderr"
}

# checkout_dir <dir>: a directory with a .git directory and a .gitmodules file.
checkout_dir() {
  mkdir -p "${1}/.git"
  printf '[submodule "lib"]\n\tpath = lib\n\turl = ../lib\n' > "${1}/.gitmodules"
}

# initialised <dir> <path>: the .git file of a submodule at <path> in <dir>.
initialised() {
  mkdir -p "${1}/${2}"
  printf 'gitdir: x\n' > "${1}/${2}/.git"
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

# off_is <item>...: the result of the last submodules::check, as
# "<path>|<states>" items (the path as it is printed).
off_is() {
  local _o
  local -a _got=()
  for _o in "${_SUBMODULES_OFF[@]+"${_SUBMODULES_OFF[@]}"}"; do
    _got+=("${_o/$'\t'/|}")
  done
  if [[ "${_SUBMODULES_CHECKED}" != 1 || "${_SUBMODULES_GIT_RC}" != 0 || "$(printf '%s\n' "${_got[@]+"${_got[@]}"}")" != "$(printf '%s\n' "$@")" ]]; then
    printf 'checked=%s rc=%s err=%q got:\n' "${_SUBMODULES_CHECKED}" "${_SUBMODULES_GIT_RC}" "${_SUBMODULES_GIT_ERR}"
    printf '  %s\n' "${_got[@]+"${_got[@]}"}"
    printf 'want:\n'
    printf '  %s\n' "$@"
    return 1
  fi
}

# --- the parsers --------------------------------------------------------------

@test "submodules::parse_status reads the entries of one repository" {
  status_gives "0 0|"
  status_gives "1 0|" "1 .M N... 100644 100644 100644 ${H} ${H} kustomization.yaml"
  status_gives "1 0|" "1 A. N... 000000 100644 100644 ${Z} ${H} staged.yaml"
  status_gives "1 0|" "2 R. N... 100644 100644 100644 ${H} ${H} R100 new.yaml" "$(moved old)"
  status_gives "0 1|" "? new.yaml"
  status_gives "0 0|" "? "
  status_gives "0 0|" "! .cache/" "# branch.oid ${H}"
  status_gives "0 0|lib," "$(moved lib)"
  status_gives "0 0|" "1 .M S.MU 160000 160000 160000 ${H} ${H} lib"
  status_gives "0 0|lib," "1 M. S... 160000 160000 160000 ${H} ${H} lib"
  status_gives "0 0|lib," "1 A. S... 000000 160000 160000 ${Z} ${H} lib"
  status_gives "0 0|lib," "1 D. S... 160000 000000 000000 ${H} ${Z} lib"
  status_gives "0 0|" "1 .D S... 160000 160000 000000 ${H} ${H} lib"
  status_gives "0 0|apps/lib," "2 R. S... 160000 160000 160000 ${H} ${H} R100 apps/lib" "lib"
  status_gives "0 0|lib," "u UU S... 160000 160000 160000 160000 ${H} ${H} ${H} lib"
  status_gives "0 0|my lib," "$(moved 'my lib')"
  status_gives $'0 0|a\nb\tc,' "$(moved $'a\nb\tc')"
}

@test "submodules::parse_status skips an entry of another shape and keeps the order" {
  status_gives "0 0|" "1 .M SC.. 160000 160000"
  status_gives "0 0|" "1 .M SC.. 160000 160000 160000 ${H} ${H} "
  status_gives "0 0|" "1 .M SC... 160000 160000 160000 ${H} ${H} lib"
  status_gives "0 0|" "1 .MM SC.. 160000 160000 160000 ${H} ${H} lib"
  status_gives "1 1|b,a," "1 .M N... 100644 100644 100644 ${H} ${H} a.txt" "$(moved b)" "? x" "1 M. S... 160000 160000 160000 ${H} ${H} a"
}

@test "submodules::parse_index reads the gitlinks and the tags of one repository" {
  local t=$'\t'
  index_gives "||"
  index_gives "||" "H 100644 ${H} 0${t}kustomization.yaml"
  index_gives "lib,||" "H 100644 ${H} 0${t}a.yaml" "$(link lib)"
  index_gives "lib,||" "160000 ${H} 0${t}lib"
  index_gives "lib,||" "M 160000 ${H} 1${t}lib" "M 160000 ${H} 2${t}lib" "M 160000 ${H} 3${t}lib"
  index_gives $'a\tb,c\nd,||' "$(link $'a\tb')" "$(link $'c\nd')"
  index_gives "||" "H 160000 ${H} 0 lib" "H 160000 ${H} 0${t}"
  index_gives "||" "H  160000 ${H} 0${t}lib" "H 160000 ${H} 0 x${t}lib2" "160000 ${H}${t}lib3"
  index_gives "z,apps/lib,||" "$(link z)" "$(link apps/lib)"
  index_gives "|a.yaml,b.yaml,|" "h 100644 ${H} 0${t}a.yaml" "s 100644 ${H} 0${t}b.yaml"
  index_gives "||c.yaml," "S 100644 ${H} 0${t}c.yaml"
  index_gives "||" "H 100644 ${H} 0${t}a" "M 100644 ${H} 1${t}b" "R 100644 ${H} 0${t}c" "C 100644 ${H} 0${t}d" \
    "K 100644 ${H} 0${t}e" "? 100644 ${H} 0${t}f" "hh 100644 ${H} 0${t}g"
  index_gives "lib,lib2,||" "h 160000 ${H} 0${t}lib" "S 160000 ${H} 0${t}lib2"
}

@test "submodules::printable and submodules::first_line take out control characters" {
  text_is lib lib lib
  text_is "" "" ""
  text_is $'a\nb' 'a?b' a
  text_is $'\nsecond' '?second' ''
  text_is $'\e[31mred\e[0m\tx\r' '?[31mred?[0m?x?' '[31mred[0mx'
  text_is $'del\x7f' 'del?' del
  text_is 'ünï' 'ünï' 'ünï'
}

@test "submodules::states names each state in a fixed order" {
  run submodules::states 1 1 1 1 1
  assert_output "not at the pinned commit, uncommitted changes, untracked files, files that git status skips (assume-unchanged or skip-worktree), not checked out, but not empty"
  run submodules::states 0 0 0 1 0
  assert_output "files that git status skips (assume-unchanged or skip-worktree)"
  run submodules::states 0 0 0 0 0
  assert_output ""
}

# in_scope_gives <want> <paths> <dirs>: submodules::in_scope keeps <want> of
# the submodules vendor/lib, vendor/other, charts and libx of the project
# /p, for the read paths and the directories read whole (each a
# space-separated list).
in_scope_gives() {
  local _got
  _SUBMODULES_DIR=/p
  _SUBMODULES_OFF_PATHS=(vendor/lib vendor/other charts libx)
  _SUBMODULES_OFF=($'vendor/lib\tx' $'vendor/other\tx' $'charts\tx' $'libx\tx')
  read -ra _SUBMODULES_READ_PATHS <<< "${2}"
  read -ra _SUBMODULES_READ_DIRS <<< "${3}"
  submodules::in_scope
  _got="${_SUBMODULES_OFF_PATHS[*]+"${_SUBMODULES_OFF_PATHS[*]}"}"
  if [[ "${_got}" != "${1}" || "${#_SUBMODULES_OFF[@]}" != "${#_SUBMODULES_OFF_PATHS[@]}" ]]; then
    printf 'paths %q dirs %q: got %q (%d lines), want %q\n' "${2}" "${3}" "${_got}" "${#_SUBMODULES_OFF[@]}" "${1}"
    return 1
  fi
}

@test "submodules::in_scope keeps the submodules that the render reads" {
  in_scope_gives "" "" ""
  in_scope_gives "vendor/lib" "/p/vendor/lib/base" ""
  in_scope_gives "vendor/lib" "/p/vendor/lib" ""
  in_scope_gives "" "/p/vendor" ""
  in_scope_gives "vendor/lib vendor/other" "" "/p/vendor"
  in_scope_gives "charts" "" "/p/charts/app"
  in_scope_gives "" "/p/lib" "/p/lib"
  in_scope_gives "vendor/lib vendor/other charts libx" "" "/p"
}

# --- submodules::check: the calls --------------------------------------------

@test "submodules::check runs no git without a .git entry" {
  stub_git
  local plain="${BATS_TEST_TMPDIR}/plain" d
  mkdir -p "${plain}"
  skip_in_checkout "${plain}"
  for d in "${plain}" "${plain}/gone"; do
    submodules::check "${d}"
    [[ "${_SUBMODULES_CHECKED}" == 0 && "${_SUBMODULES_GIT_RC}" == 0 && ${#_SUBMODULES_OFF[@]} -eq 0 ]] || {
      echo "${d}: checked=${_SUBMODULES_CHECKED} rc=${_SUBMODULES_GIT_RC} off=${_SUBMODULES_OFF[*]}"
      return 1
    }
  done
  [[ ! -e "${GIT_CALLS}" ]]
}

# no_git: NOGIT, a PATH with the tools of the check but no git.
no_git() {
  local _tool
  NOGIT="${BATS_TEST_TMPDIR}/nogit"
  mkdir -p "${NOGIT}"
  for _tool in env mktemp rm find; do
    ln -s "$(command -v "${_tool}")" "${NOGIT}/${_tool}"
  done
}

# The index tells whether there is a submodule, not .gitmodules: without a
# .gitmodules file git runs, and a gitlink is checked by its path. Only a
# git that is not found there gives no check.
@test "submodules::check runs git without a .gitmodules file" {
  local nomod="${BATS_TEST_TMPDIR}/nomod" moddir="${BATS_TEST_TMPDIR}/moddir" withmod="${BATS_TEST_TMPDIR}/withmod" p d
  mkdir -p "${nomod}/.git" "${moddir}/.git" "${moddir}/.gitmodules"
  checkout_dir "${withmod}"
  p="$(cd -P "${nomod}" && pwd -P)"
  stub_git
  git_answer "${p}" status "$(moved lib)"
  git_answer "${p}" ls-files "$(link lib)"
  submodules::check "${nomod}"
  off_is "lib|not at the pinned commit"
  no_git
  for d in "${nomod}" "${moddir}"; do
    PATH="${NOGIT}" submodules::check "${d}"
    [[ "${_SUBMODULES_CHECKED}" == 0 && "${_SUBMODULES_GIT_RC}" == 0 && -z "${_SUBMODULES_DIR}" && ${#_SUBMODULES_OFF[@]} -eq 0 ]] || {
      echo "${d} and no git: checked=${_SUBMODULES_CHECKED} rc=${_SUBMODULES_GIT_RC} off=${_SUBMODULES_OFF[*]}"
      return 1
    }
  done
  PATH="${NOGIT}" submodules::check "${withmod}"
  [[ "${_SUBMODULES_CHECKED}" == 1 && "${_SUBMODULES_GIT_RC}" == 127 && ${#_SUBMODULES_OFF[@]} -eq 0 ]]
}

@test "submodules::check runs two git calls in each repository without the repository variables" {
  local proj="${BATS_TEST_TMPDIR}/proj" link="${BATS_TEST_TMPDIR}/link" physical
  checkout_dir "${proj}"
  initialised "${proj}" lib
  ln -s "${proj}" "${link}"
  physical="$(cd -P "${proj}" && pwd -P)"
  stub_git
  git_answer "${physical}" status "$(moved lib)"
  git_answer "${physical}" ls-files "$(link lib)"
  export GIT_DIR=/nowhere GIT_WORK_TREE=/nowhere GIT_INDEX_FILE=/nowhere GIT_OPTIONAL_LOCKS=1
  export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.excludesFile GIT_CONFIG_VALUE_0=/dev/null GIT_CONFIG_KEY_7=x.y
  export GIT_CONFIG_PARAMETERS="'x.y=1'"
  submodules::check "${link}"
  off_is "lib|not at the pinned commit"
  [[ "${_SUBMODULES_DIR}" == "${physical}" && "${_SUBMODULES_OFF_PATHS[*]}" == lib ]]
  local env="GIT_DIR=unset GIT_INDEX_FILE=unset GIT_OPTIONAL_LOCKS=0 GIT_CONFIG_COUNT=unset GIT_CONFIG_PARAMETERS=unset config="
  local top="-c core.fsmonitor=false -C ${physical} --git-dir=${physical}/.git --work-tree=${physical}"
  local lib="-c core.fsmonitor=false -C ${physical}/lib --git-dir=${physical}/lib/.git --work-tree=${physical}/lib"
  run cat "${GIT_CALLS}"
  assert_output "${top} status --porcelain=v2 -z --ignore-submodules=dirty --untracked-files=normal -- . ${env}
${top} ls-files --stage -v -z -- . ${env}
${lib} status --porcelain=v2 -z --ignore-submodules=dirty --untracked-files=normal -- . ${env}
${lib} ls-files --stage -v -z -- . ${env}"
}

@test "submodules::check finds the checkout above a subdirectory of the project" {
  local proj="${BATS_TEST_TMPDIR}/proj" physical top
  checkout_dir "${proj}"
  mkdir -p "${proj}/clusters/a"
  physical="$(cd -P "${proj}/clusters/a" && pwd -P)"
  top="$(cd -P "${proj}" && pwd -P)"
  stub_git
  submodules::check "${proj}/clusters/a"
  off_is
  [[ "${_SUBMODULES_DIR}" == "${physical}" ]]
  run cat "${GIT_CALLS}"
  assert_line --index 0 --partial "-C ${physical} --git-dir=${top}/.git --work-tree=${top} status "
  assert_line --index 1 --partial "-C ${physical} --git-dir=${top}/.git --work-tree=${top} ls-files "
}

# git status -z prints each path relative to the top of the work tree, and
# git ls-files relative to the directory that it runs in. The check removes
# the path of the project from the status paths of the first repository
# only: a nested repository is read at its top.
@test "submodules::check matches the status paths of a project in a subdirectory" {
  local proj="${BATS_TEST_TMPDIR}/proj" sub
  checkout_dir "${proj}"
  mkdir -p "${proj}/clusters/a"
  initialised "${proj}/clusters/a" lib
  sub="$(cd -P "${proj}/clusters/a" && pwd -P)"
  stub_git
  git_answer "${sub}" status "$(moved clusters/a/lib)" "$(moved clusters/a/gone)"
  git_answer "${sub}" ls-files "$(link lib)"
  git_answer "${sub}/lib" status "$(moved nested)"
  git_answer "${sub}/lib" ls-files "$(link nested)"
  submodules::check "${proj}/clusters/a"
  off_is "lib|not at the pinned commit" "lib/nested|not at the pinned commit" "gone|not at the pinned commit"
}

@test "submodules::check keeps a line feed at the end of the project path" {
  local proj="${BATS_TEST_TMPDIR}/proj"$'\n' physical
  checkout_dir "${proj}"
  physical="$(cd -P "${proj}" && pwd -P && printf x)"
  physical="${physical%?x}"
  stub_git
  git_answer "${physical}" status "$(moved lib)"
  submodules::check "${proj}"
  [[ "${_SUBMODULES_DIR}" == "${physical}" && "${_SUBMODULES_DIR}" == *$'\n' ]]
  off_is "lib|not at the pinned commit"
}

@test "submodules::check reads nested submodules and the changes of each one" {
  local proj="${BATS_TEST_TMPDIR}/proj" p
  checkout_dir "${proj}"
  initialised "${proj}" lib
  initialised "${proj}" lib/nested
  initialised "${proj}" other
  p="$(cd -P "${proj}" && pwd -P)"
  stub_git
  git_answer "${p}" status "$(moved other)"
  git_answer "${p}" ls-files "$(link lib)" "$(link other)"
  git_answer "${p}/lib" status "1 .M N... 100644 100644 100644 ${H} ${H} lib.yaml" "$(moved nested)"
  git_answer "${p}/lib" ls-files "$(link nested)"
  git_answer "${p}/lib/nested" status "? new.yaml"
  submodules::check "${proj}"
  off_is "lib|uncommitted changes" "lib/nested|not at the pinned commit, untracked files" "other|not at the pinned commit"
}

@test "submodules::check counts a gitlink path that is not checked out, but not empty" {
  local proj="${BATS_TEST_TMPDIR}/proj" p
  checkout_dir "${proj}"
  mkdir -p "${proj}/empty" "${proj}/filled" "${proj}/target"
  printf 'a: 1\n' > "${proj}/filled/a.yaml"
  printf 'a: 1\n' > "${proj}/file"
  ln -s "${proj}/target" "${proj}/symlink"
  p="$(cd -P "${proj}" && pwd -P)"
  stub_git
  git_answer "${p}" ls-files "$(link gone)" "$(link empty)" "$(link filled)" "$(link file)" "$(link symlink)"
  submodules::check "${proj}"
  off_is "filled|not checked out, but not empty" "file|not checked out, but not empty" "symlink|not checked out, but not empty"
  run wc -l < "${GIT_CALLS}"
  assert_output 2
}

@test "submodules::check counts a staged removal of a submodule" {
  local proj="${BATS_TEST_TMPDIR}/proj" p
  checkout_dir "${proj}"
  p="$(cd -P "${proj}" && pwd -P)"
  stub_git
  git_answer "${p}" status "1 D. S... 160000 000000 000000 ${H} ${Z} lib"
  submodules::check "${proj}"
  off_is "lib|not at the pinned commit"
}

# git status does not compare a file marked assume-unchanged or
# skip-worktree. Such a file of a submodule counts: an assume-unchanged file
# always, a skip-worktree file when it is on disk. The files of the project
# itself never count.
@test "submodules::check counts the files that git status skips" {
  local hidden="lib|files that git status skips (assume-unchanged or skip-worktree)" record want i=0 proj p
  local -a cases=(
    "h 100644 ${H} 0"$'\t'"lib.yaml" "${hidden}"
    "S 100644 ${H} 0"$'\t'"lib.yaml" "${hidden}"
    "S 100644 ${H} 0"$'\t'"gone.yaml" ""
    "H 100644 ${H} 0"$'\t'"lib.yaml" ""
  )
  stub_git
  while (( i < ${#cases[@]} )); do
    record="${cases[i]}" want="${cases[i + 1]}" i=$(( i + 2 ))
    proj="${BATS_TEST_TMPDIR}/proj${i}"
    checkout_dir "${proj}"
    initialised "${proj}" lib
    printf 'a: 1\n' > "${proj}/lib/lib.yaml"
    printf 'a: 1\n' > "${proj}/own.yaml"
    p="$(cd -P "${proj}" && pwd -P)"
    git_answer "${p}" ls-files "$(link lib)" "h 100644 ${H} 0"$'\t'"own.yaml"
    git_answer "${p}/lib" ls-files "${record}"
    submodules::check "${proj}"
    if [[ -n "${want}" ]]; then off_is "${want}"; else off_is; fi
  done
}

@test "submodules::check prints a path with control characters as ? and keeps it on disk" {
  local proj="${BATS_TEST_TMPDIR}/proj" p
  checkout_dir "${proj}"
  p="$(cd -P "${proj}" && pwd -P)"
  stub_git
  git_answer "${p}" status "$(moved $'a\nb')"
  git_answer "${p}" ls-files "$(link $'a\nb')"
  submodules::check "${proj}"
  off_is "a?b|not at the pinned commit"
  [[ "${_SUBMODULES_OFF_PATHS[0]}" == $'a\nb' ]]
}

@test "submodules::check gives the exit code and the first stderr line of a failed git" {
  local proj="${BATS_TEST_TMPDIR}/proj"
  checkout_dir "${proj}"
  stub_git
  git_fail 128 $'fatal: not a git repository\e]0;x\a\nhint: more\n'
  submodules::check "${proj}"
  [[ "${_SUBMODULES_CHECKED}" == 1 && "${_SUBMODULES_GIT_RC}" == 128 && ${#_SUBMODULES_OFF[@]} -eq 0 ]]
  [[ "${_SUBMODULES_GIT_ERR}" == "fatal: not a git repository]0;x" ]]
  git_fail 1 ""
  submodules::check "${proj}"
  [[ "${_SUBMODULES_GIT_RC}" == 1 && -z "${_SUBMODULES_GIT_ERR}" ]]
  git_fail 126 "env: 'git': Permission denied"
  submodules::check "${proj}"
  [[ "${_SUBMODULES_GIT_RC}" == 127 && -z "${_SUBMODULES_GIT_ERR}" ]]
  git_fail 127 "env: 'git': No such file or directory"
  submodules::check "${proj}"
  [[ "${_SUBMODULES_GIT_RC}" == 127 && -z "${_SUBMODULES_GIT_ERR}" ]]
}

@test "submodules::check gives 127 when git is not found" {
  local proj="${BATS_TEST_TMPDIR}/proj" nogit="${BATS_TEST_TMPDIR}/nogit" tool
  checkout_dir "${proj}"
  mkdir -p "${nogit}"
  for tool in env mktemp rm; do
    ln -s "$(command -v "${tool}")" "${nogit}/${tool}"
  done
  PATH="${nogit}" submodules::check "${proj}"
  [[ "${_SUBMODULES_CHECKED}" == 1 && "${_SUBMODULES_GIT_RC}" == 127 && -z "${_SUBMODULES_GIT_ERR}" && ${#_SUBMODULES_OFF[@]} -eq 0 ]]
}

@test "submodules::check gives no submodule when a git call in a submodule fails" {
  local proj="${BATS_TEST_TMPDIR}/proj" p
  checkout_dir "${proj}"
  initialised "${proj}" lib
  initialised "${proj}" other
  p="$(cd -P "${proj}" && pwd -P)"
  stub_git
  git_answer "${p}" status "$(moved lib)"
  git_answer "${p}" ls-files "$(link lib)" "$(link other)"
  git_fail 128 $'fatal: bad index\n' "${p}/lib" ls-files
  submodules::check "${proj}"
  [[ "${_SUBMODULES_GIT_RC}" == 128 && "${_SUBMODULES_GIT_ERR}" == "fatal: bad index" ]]
  [[ ${#_SUBMODULES_OFF[@]} -eq 0 && ${#_SUBMODULES_OFF_PATHS[@]} -eq 0 ]]
  run wc -l < "${GIT_CALLS}"
  assert_output 4
}

# --- submodules::check: the real git ------------------------------------------
# The argsh container of CI has no git, so these tests skip there. CI runs the
# real-git tag again on the runner, where a skip fails the step.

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
    GIT_CEILING_DIRECTORIES "${!GIT_CONFIG_KEY_@}" "${!GIT_CONFIG_VALUE_@}"
}

# make_repo <dir> <file>: a git repository at <dir> with one commit of <file>.
make_repo() {
  mkdir -p "${1}"
  printf 'a: 1\n' > "${1}/${2}"
  git -C "${1}" init -q -b main 2>> "${GIT_LOG}"
  git -C "${1}" add . 2>> "${GIT_LOG}"
  git -C "${1}" commit -q -m "${2}" 2>> "${GIT_LOG}"
}

# make_fixture: PROJ, a project in a git checkout with one submodule, lib, at
# the commit that the project pins (its source repository: SRC). The stderr
# of git goes to a log: a host tool can print a harmless line there.
make_fixture() {
  local _root
  _root="$(cd -P "${BATS_TEST_TMPDIR}" && pwd -P)"
  SRC="${_root}/src" PROJ="${_root}/proj"
  GIT_LOG="${BATS_TEST_TMPDIR}/git-setup.log"
  make_repo "${SRC}" lib.yaml
  mkdir -p "${PROJ}"
  printf 'resources: []\n' > "${PROJ}/kustomization.yaml"
  git -C "${PROJ}" init -q -b main 2>> "${GIT_LOG}"
  git -C "${PROJ}" -c protocol.file.allow=always submodule add -q "${SRC}" lib 2>> "${GIT_LOG}"
  git -C "${PROJ}" add . 2>> "${GIT_LOG}"
  git -C "${PROJ}" commit -q -m project 2>> "${GIT_LOG}"
}

# make_nested_fixture: make_fixture with a submodule nested in lib,
# lib/nested, that the .gitmodules of lib ignores (ignore = all). Both are
# initialised and at their pinned commits.
make_nested_fixture() {
  local _root
  _root="$(cd -P "${BATS_TEST_TMPDIR}" && pwd -P)"
  SRC="${_root}/src" PROJ="${_root}/proj"
  GIT_LOG="${BATS_TEST_TMPDIR}/git-setup.log"
  make_repo "${_root}/nested" nested.yaml
  mkdir -p "${SRC}"
  printf 'a: 1\n' > "${SRC}/lib.yaml"
  git -C "${SRC}" init -q -b main 2>> "${GIT_LOG}"
  git -C "${SRC}" -c protocol.file.allow=always submodule add -q "${_root}/nested" nested 2>> "${GIT_LOG}"
  git -C "${SRC}" config -f .gitmodules submodule.nested.ignore all
  git -C "${SRC}" add . 2>> "${GIT_LOG}"
  git -C "${SRC}" commit -q -m lib 2>> "${GIT_LOG}"
  mkdir -p "${PROJ}"
  printf 'resources: []\n' > "${PROJ}/kustomization.yaml"
  git -C "${PROJ}" init -q -b main 2>> "${GIT_LOG}"
  git -C "${PROJ}" -c protocol.file.allow=always submodule add -q "${SRC}" lib 2>> "${GIT_LOG}"
  git -C "${PROJ}" add . 2>> "${GIT_LOG}"
  git -C "${PROJ}" commit -q -m project 2>> "${GIT_LOG}"
  git -C "${PROJ}" -c protocol.file.allow=always submodule update --init --recursive -q 2>> "${GIT_LOG}"
}

# commit_in <checkout> <file>: a new commit in the checkout.
commit_in() {
  printf 'new\n' > "${1}/${2}"
  git -C "${1}" add "${2}"
  git -C "${1}" commit -q -m "${2}"
}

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
  [[ "${_SUBMODULES_DIR}" == "${PROJ}" ]]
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
  git -C "${PROJ}/lib" add lib.yaml
  rm "${PROJ}/lib/new.yaml"
  submodules::check "${PROJ}"
  off_is "lib|not at the pinned commit, uncommitted changes"
  git -C "${PROJ}/lib" reset -q --hard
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

# An ignore setting in the .gitmodules of a submodule hides its nested
# submodule from the status of the project, also with
# --ignore-submodules=none: git starts the status of the submodule without
# that option. The check reads each submodule with its own calls.
# bats test_tags=real-git
@test "the check reads a nested submodule that its parent ignores" {
  hermetic_git
  make_nested_fixture
  submodules::check "${PROJ}"
  off_is
  commit_in "${PROJ}/lib/nested" next.yaml
  run git -C "${PROJ}" status --porcelain=v2 --ignore-submodules=none
  refute_output --partial " lib"
  submodules::check "${PROJ}"
  off_is "lib/nested|not at the pinned commit"
}

# status.showUntrackedFiles=no hides an untracked file from a plain status.
# bats test_tags=real-git
@test "the check overrides status.showUntrackedFiles, global and in the submodule" {
  hermetic_git
  make_fixture
  printf 'c: 3\n' > "${PROJ}/lib/new.yaml"
  printf '[status]\n\tshowUntrackedFiles = no\n' > "${GIT_CONFIG_GLOBAL}"
  run git -C "${PROJ}/lib" status --porcelain=v2
  refute_output --partial "? "
  submodules::check "${PROJ}"
  off_is "lib|untracked files"
  : > "${GIT_CONFIG_GLOBAL}"
  git -C "${PROJ}/lib" config status.showUntrackedFiles no
  run git -C "${PROJ}/lib" status --porcelain=v2
  refute_output --partial "? "
  submodules::check "${PROJ}"
  off_is "lib|untracked files"
}

# A core.fsmonitor hook is a program of the configuration of a repository.
# The check must not start it, in the project and in a submodule. Two plain
# statuses in each repository first show that git starts the hook in this
# setup.
# bats test_tags=real-git
@test "the check starts no core.fsmonitor hook" {
  hermetic_git
  make_fixture
  local marker="${BATS_TEST_TMPDIR}/hook-ran" hook="${BATS_TEST_TMPDIR}/fsmonitor-hook" d
  printf '#!/bin/sh\n: > %q\n' "${marker}" > "${hook}"
  chmod +x "${hook}"
  printf '[core]\n\tfsmonitor = "%s"\n' "${hook}" > "${GIT_CONFIG_GLOBAL}"
  printf 'a: 2\n' > "${PROJ}/lib/lib.yaml"
  for d in "${PROJ}" "${PROJ}/lib"; do
    git -C "${d}" status --porcelain=v2 > /dev/null 2>> "${GIT_LOG}"
    git -C "${d}" status --porcelain=v2 > /dev/null 2>> "${GIT_LOG}"
  done
  [[ -e "${marker}" ]]
  rm "${marker}"
  submodules::check "${PROJ}"
  off_is "lib|uncommitted changes"
  [[ ! -e "${marker}" ]]
}

# bats test_tags=real-git
@test "a submodule that is not initialised counts only when its path holds files" {
  hermetic_git
  make_fixture
  git -C "${BATS_TEST_TMPDIR}" -c protocol.file.allow=always clone -q "${PROJ}" clone 2>> "${GIT_LOG}"
  [[ -d "${BATS_TEST_TMPDIR}/clone/lib" && -z "$(ls -A "${BATS_TEST_TMPDIR}/clone/lib")" ]]
  submodules::check "${BATS_TEST_TMPDIR}/clone"
  off_is
  printf 'a: 9\n' > "${BATS_TEST_TMPDIR}/clone/lib/a.yaml"
  submodules::check "${BATS_TEST_TMPDIR}/clone"
  off_is "lib|not checked out, but not empty"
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

# git status -z prints each path relative to the top of the work tree, and
# git ls-files relative to the directory that it runs in. For a project in
# a subdirectory of its checkout, the check must match the two.
# bats test_tags=real-git
@test "the check reads only the submodules inside the project directory, with paths relative to it" {
  hermetic_git
  make_fixture
  git -C "${PROJ}" -c protocol.file.allow=always submodule add -q "${SRC}" apps/lib2 2>> "${GIT_LOG}"
  git -C "${PROJ}" commit -q -m lib2
  commit_in "${PROJ}/lib" next.yaml
  commit_in "${PROJ}/apps/lib2" next2.yaml
  printf 'd: 4\n' > "${PROJ}/apps/lib2/new.yaml"
  submodules::check "${PROJ}/apps"
  off_is "lib2|not at the pinned commit, untracked files"
  [[ "${_SUBMODULES_OFF_PATHS[*]}" == lib2 ]]
  submodules::check "${PROJ}"
  off_is "apps/lib2|not at the pinned commit, untracked files" "lib|not at the pinned commit"
}

# The variables of the caller (a git hook exports GIT_DIR, GIT_WORK_TREE
# and GIT_INDEX_FILE) must not point the check at another repository or
# another index.
# bats test_tags=real-git
@test "the check ignores the git variables of the caller" {
  hermetic_git
  make_fixture
  local other="${BATS_TEST_TMPDIR}/other"
  make_repo "${other}" other.yaml
  commit_in "${PROJ}/lib" next.yaml
  export GIT_DIR="${other}/.git" GIT_WORK_TREE="${other}" GIT_INDEX_FILE="${other}/.git/index"
  submodules::check "${PROJ}"
  off_is "lib|not at the pinned commit"
}

# git configuration from the environment of the caller (GIT_CONFIG_COUNT
# with GIT_CONFIG_KEY_<n> and GIT_CONFIG_VALUE_<n>, and
# GIT_CONFIG_PARAMETERS, the -c settings of a calling git) must not hide a
# change. Here it sets core.excludesFile to a file that ignores each file.
# Each case first shows that the setting is in force.
# bats test_tags=real-git
@test "the check ignores the git configuration of the environment" {
  hermetic_git
  make_fixture
  local excludes="${BATS_TEST_TMPDIR}/excludes"
  printf '*\n' > "${excludes}"
  printf 'c: 3\n' > "${PROJ}/lib/new.yaml"
  export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.excludesFile GIT_CONFIG_VALUE_0="${excludes}"
  run git -C "${PROJ}/lib" status --porcelain=v2
  assert_success
  refute_output --partial "? "
  submodules::check "${PROJ}"
  off_is "lib|untracked files"
  unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0
  export GIT_CONFIG_PARAMETERS="'core.excludesFile=${excludes}'"
  run git -C "${PROJ}/lib" status --porcelain=v2
  assert_success
  refute_output --partial "? "
  submodules::check "${PROJ}"
  off_is "lib|untracked files"
}

# A core.worktree setting of a submodule points git at another tree. The
# check binds each call to the tree that the render reads.
# bats test_tags=real-git
@test "the check reads the tree of the submodule, not its core.worktree" {
  hermetic_git
  make_fixture
  local copy="${BATS_TEST_TMPDIR}/copy"
  git clone -q "${SRC}" "${copy}" 2>> "${GIT_LOG}"
  git -C "${PROJ}/lib" config core.worktree "${copy}"
  printf 'a: 2\n' > "${PROJ}/lib/lib.yaml"
  run git -C "${PROJ}/lib" status --porcelain=v2
  assert_success
  assert_output ""
  submodules::check "${PROJ}"
  off_is "lib|uncommitted changes"
}

# git status does not compare a file marked assume-unchanged or
# skip-worktree. Each case first shows that a plain status of lib prints no
# line for the changed file.
# bats test_tags=real-git
@test "the check counts the files that git status skips, with the real git" {
  hermetic_git
  local flag remove want
  local -a cases=(
    --assume-unchanged 0 "lib|files that git status skips (assume-unchanged or skip-worktree)"
    --skip-worktree 0 "lib|files that git status skips (assume-unchanged or skip-worktree)"
    --skip-worktree 1 ""
  )
  local i=0
  while (( i < ${#cases[@]} )); do
    flag="${cases[i]}" remove="${cases[i + 1]}" want="${cases[i + 2]}" i=$(( i + 3 ))
    rm -rf "${BATS_TEST_TMPDIR}/src" "${BATS_TEST_TMPDIR}/proj"
    make_fixture
    git -C "${PROJ}/lib" update-index "${flag}" lib.yaml
    if (( remove )); then rm "${PROJ}/lib/lib.yaml"; else printf 'a: 2\n' > "${PROJ}/lib/lib.yaml"; fi
    run git -C "${PROJ}/lib" status --porcelain=v2
    assert_success
    assert_output ""
    submodules::check "${PROJ}"
    if [[ -n "${want}" ]]; then off_is "${want}"; else off_is; fi
  done
}

# A gitlink with no .gitmodules entry is checked by its path: the index
# tells whether there is a submodule.
# bats test_tags=real-git
@test "the check reads a gitlink with no .gitmodules file" {
  hermetic_git
  make_fixture
  git -C "${PROJ}" rm -q .gitmodules
  git -C "${PROJ}" commit -q -m "no gitmodules"
  submodules::check "${PROJ}"
  off_is
  commit_in "${PROJ}/lib" next.yaml
  submodules::check "${PROJ}"
  off_is "lib|not at the pinned commit"
}

# A staged removal of a submodule leaves no gitlink in the index: the status
# line alone names it.
# bats test_tags=real-git
@test "the check counts a staged removal of a submodule, with the real git" {
  hermetic_git
  make_fixture
  git -C "${PROJ}" rm -q --cached lib
  run git -C "${PROJ}" ls-files --stage -- lib
  assert_success
  assert_output ""
  submodules::check "${PROJ}"
  off_is "lib|not at the pinned commit"
}

# --- bootstrap::_check_submodules ---------------------------------------------

# stub_check <checked> <git-rc> <git-err> <item>...: a submodules::check that
# sets these results ("<path><TAB><states>" items, the project /p) and runs
# nothing; and a bootstrap::_render_reads that reads the whole project.
stub_check() {
  _STUB_CHECKED="${1}" _STUB_RC="${2}" _STUB_ERR="${3}"
  shift 3
  _STUB_OFF=("$@")
  submodules::check() {
    local _o
    _SUBMODULES_CHECKED="${_STUB_CHECKED}" _SUBMODULES_GIT_RC="${_STUB_RC}" _SUBMODULES_GIT_ERR="${_STUB_ERR}"
    _SUBMODULES_DIR=/p _SUBMODULES_OFF=("${_STUB_OFF[@]+"${_STUB_OFF[@]}"}") _SUBMODULES_OFF_PATHS=()
    for _o in "${_STUB_OFF[@]+"${_STUB_OFF[@]}"}"; do _SUBMODULES_OFF_PATHS+=("${_o%%$'\t'*}"); done
  }
  bootstrap::_render_reads() { _SUBMODULES_READ_PATHS=() _SUBMODULES_READ_DIRS=(/p); }
}

@test "bootstrap::_check_submodules stops a cluster that is not a kind cluster" {
  stub_check 1 0 "" "lib"$'\t'"not at the pinned commit" "apps/lib2"$'\t'"uncommitted changes, untracked files"
  local -a dirs=() vfs=()
  run bootstrap::_check_submodules kubeone dirs vfs
  assert_failure 1
  assert_output "[error] bootstrap: submodule lib: not at the pinned commit
[error] bootstrap: submodule apps/lib2: uncommitted changes, untracked files
[error] bootstrap: 2 submodule(s) that the render reads are not at the commit that the project pins, or have changes, so lo stops before the render. Check out the pinned commits (git submodule update --init --recursive; for a staged gitlink, git restore --staged <path> first), or pass --allow-unpinned-submodules"
}

@test "bootstrap::_check_submodules warns with --allow-unpinned-submodules" {
  stub_check 1 0 "" "lib"$'\t'"not at the pinned commit"
  local -a dirs=() vfs=()
  local bootstrap_allow_unpinned=1
  run bootstrap::_check_submodules kubeone dirs vfs
  assert_success
  assert_output "[warn] bootstrap: submodule lib: not at the pinned commit
[warn] bootstrap: lo renders these submodules as they are on disk (--allow-unpinned-submodules)"
}

@test "bootstrap::_check_submodules warns on a kind cluster, with or without the flag" {
  stub_check 1 0 "" "lib"$'\t'"untracked files"
  local -a dirs=() vfs=()
  local want="[warn] bootstrap: submodule lib: untracked files
[warn] bootstrap: lo renders these submodules as they are on disk (a kind cluster)"
  run bootstrap::_check_submodules lo dirs vfs
  assert_success
  assert_output "${want}"
  local bootstrap_allow_unpinned=1
  run bootstrap::_check_submodules lo dirs vfs
  assert_success
  assert_output "${want}"
}

@test "bootstrap::_check_submodules stops on a failed git, and a kind cluster or the flag only warns" {
  local -a dirs=() vfs=()
  stub_check 1 128 "fatal: bad config line 1 in file .git/config"
  run bootstrap::_check_submodules kubeone dirs vfs
  assert_failure 1
  assert_output "[error] bootstrap: lo cannot check the submodules (git exited 128: fatal: bad config line 1 in file .git/config), so it stops before the render. To render them as they are on disk, pass --allow-unpinned-submodules"
  run bootstrap::_check_submodules lo dirs vfs
  assert_success
  assert_output "[warn] bootstrap: lo cannot check the submodules (git exited 128: fatal: bad config line 1 in file .git/config)"
  local bootstrap_allow_unpinned=1
  run bootstrap::_check_submodules kubeone dirs vfs
  assert_success
  assert_output "[warn] bootstrap: lo cannot check the submodules (git exited 128: fatal: bad config line 1 in file .git/config)"
  stub_check 1 127 ""
  bootstrap_allow_unpinned=0
  run bootstrap::_check_submodules kubeone dirs vfs
  assert_failure 1
  assert_output --partial "(git exited 127), so it stops"
}

@test "bootstrap::_check_submodules prints nothing when nothing is off or nothing is checked" {
  local -a dirs=() vfs=()
  stub_check 1 0 ""
  run bootstrap::_check_submodules kubeone dirs vfs
  assert_success
  assert_output ""
  stub_check 0 0 ""
  run bootstrap::_check_submodules kubeone dirs vfs
  assert_success
  assert_output ""
}

@test "bootstrap::_check_submodules prints nothing for a submodule that the render does not read" {
  stub_check 1 0 "" "lib"$'\t'"not at the pinned commit"
  bootstrap::_render_reads() { _SUBMODULES_READ_PATHS=(/p/other) _SUBMODULES_READ_DIRS=(/p/addons/x); }
  local -a dirs=() vfs=()
  run bootstrap::_check_submodules kubeone dirs vfs
  assert_success
  assert_output ""
}

# A form that the walk does not read fully makes every submodule count: the
# [warn] line names the form and the file, and a submodule that the narrow
# scope leaves out stops the run.
@test "bootstrap::_check_submodules checks every submodule when the walk cannot read the scope fully" {
  stub_check 1 0 "" "lib"$'\t'"not at the pinned commit"
  bootstrap::_render_reads() {
    _SUBMODULES_READ_PATHS=(/p/other) _SUBMODULES_READ_DIRS=(/p/addons/x)
    _SUBMODULES_READ_WHY="a file:// reference in addons/x/charts/dep/Chart.yaml"
  }
  local -a dirs=() vfs=()
  run bootstrap::_check_submodules kubeone dirs vfs
  assert_failure 1
  assert_line --index 0 "[warn] bootstrap: lo cannot tell which submodules the render reads (a file:// reference in addons/x/charts/dep/Chart.yaml), so it checks every submodule"
  assert_line --index 1 "[error] bootstrap: submodule lib: not at the pinned commit"
  assert_line --index 2 --partial "[error] bootstrap: 1 submodule(s) that the render reads"
}

# --- bootstrap::_render_reads -------------------------------------------------

# render_tree: PROJ, the project of the Go test of renderReads (the same
# tree): its entry targets/app reads parts of vendor/ in each plain form
# that bootstrap::_render_reads reads fully.
render_tree() {
  local _root
  _root="$(cd -P "${BATS_TEST_TMPDIR}" && pwd -P)"
  PROJ="${_root}/proj"
  mkdir -p "${PROJ}/targets/app/charts" "${PROJ}/vendor/lib/base" "${PROJ}/vendor/plain/sub" \
    "${PROJ}/vendor/comp/inner" "${PROJ}/vendor/files" "${PROJ}/vendor/chart" \
    "${PROJ}/vendor/vals" "${PROJ}/vendor/unread" "${_root}/outside"
  printf '%s\n' 'resources:' \
    '  - ../../vendor/lib/base' \
    '  - ./local.yaml' \
    '  - ../../vendor/plain' \
    '  - https://github.com/example/repo//deploy?ref=v1' \
    '  - git@github.com:example/repo.git' \
    '  - github.com/example/repo/deploy' \
    '  - ../../../outside' \
    '  - ../../vendor/files' \
    'components:' '  - ../../vendor/comp' \
    'generators:' '  - gen.yaml' '  - ""' '  - ~' > "${PROJ}/targets/app/kustomization.yaml"
  printf 'a: 1\n' > "${PROJ}/targets/app/local.yaml"
  printf 'apiVersion: example.com/v1\nkind: ChartRenderer\nmetadata:\n  name: gen\nvalueFiles:\n  - ../../vendor/chart/values.yaml\n' > "${PROJ}/targets/app/gen.yaml"
  printf 'name: c\n' > "${PROJ}/targets/app/charts/Chart.yaml"
  printf 'resources:\n  - deploy.yaml\n' > "${PROJ}/vendor/lib/base/kustomization.yaml"
  printf 'kind: ConfigMap\n' > "${PROJ}/vendor/lib/base/deploy.yaml"
  printf 'a: 1\n' > "${PROJ}/vendor/plain/sub/x.yaml"
  printf 'kind: Component\n' > "${PROJ}/vendor/comp/Kustomization"
  printf 'a: 1\n' > "${PROJ}/vendor/comp/inner/x.yaml"
  printf 'configMapGenerator:\n  - name: cfg\n    files:\n      - app.conf\n' > "${PROJ}/vendor/files/kustomization.yaml"
  printf 'a=1\n' > "${PROJ}/vendor/files/app.conf"
  printf 'a: 1\n' > "${PROJ}/vendor/chart/values.yaml"
  printf 'a: 1\n' > "${PROJ}/vendor/vals/values.yaml"
  printf 'a: 1\n' > "${PROJ}/vendor/unread/x.yaml"
  printf 'a: 1\n' > "${_root}/outside/x.yaml"
}

@test "bootstrap::_render_reads follows what the render reads" {
  command -v yq > /dev/null || skip "yq is not installed"
  render_tree
  local -a dirs=("${PROJ}/targets/app") vfs=("${PROJ}/vendor/vals/values.yaml")
  bootstrap::_render_reads "${PROJ}" "${PROJ}" dirs vfs
  [[ -z "${_SUBMODULES_READ_WHY}" ]] || {
    printf 'the walk widens (%s), want the narrow scope of the plain forms\n' "${_SUBMODULES_READ_WHY}"
    return 1
  }
  _SUBMODULES_DIR="${PROJ}"
  _SUBMODULES_OFF_PATHS=(targets/app/charts vendor/lib vendor/plain/sub vendor/comp vendor/comp/inner
    vendor/files vendor/chart vendor/vals vendor/unread)
  _SUBMODULES_OFF=("${_SUBMODULES_OFF_PATHS[@]}")
  submodules::in_scope
  [[ "${_SUBMODULES_OFF_PATHS[*]}" == "targets/app/charts vendor/lib vendor/plain/sub vendor/comp vendor/files vendor/chart vendor/vals" ]] || {
    printf 'in scope: %s\nreads: %s\nwhole: %s\n' "${_SUBMODULES_OFF_PATHS[*]}" "${_SUBMODULES_READ_PATHS[*]}" "${_SUBMODULES_READ_DIRS[*]}"
    return 1
  }
}

@test "bootstrap::_render_reads leaves out an entry outside the project" {
  render_tree
  local outside
  outside="$(dirname "${PROJ}")/outside"
  local -a dirs=("${outside}") vfs=("${outside}/x.yaml")
  bootstrap::_render_reads "${PROJ}" "${PROJ}" dirs vfs
  [[ ${#_SUBMODULES_READ_PATHS[@]} -eq 0 && ${#_SUBMODULES_READ_DIRS[@]} -eq 0 && -z "${_SUBMODULES_READ_WHY}" ]]
}

# The paths of the entries are paths under the project directory as lo got
# it (base), and base can be a symbolic link to the project: that link is
# not a reason.
@test "bootstrap::_render_reads maps the base of the entries to the project" {
  command -v yq > /dev/null || skip "yq is not installed"
  render_tree
  local base="${BATS_TEST_TMPDIR}/base"
  ln -s "${PROJ}" "${base}"
  local -a dirs=("${base}/targets/app") vfs=("${base}/vendor/vals/values.yaml")
  bootstrap::_render_reads "${PROJ}" "${base}" dirs vfs
  local d p found_d=0 found_p=0
  for d in "${_SUBMODULES_READ_DIRS[@]+"${_SUBMODULES_READ_DIRS[@]}"}"; do
    [[ "${d}" != "${PROJ}/targets/app" ]] || found_d=1
  done
  for p in "${_SUBMODULES_READ_PATHS[@]+"${_SUBMODULES_READ_PATHS[@]}"}"; do
    [[ "${p}" != "${PROJ}/vendor/vals/values.yaml" ]] || found_p=1
  done
  [[ -z "${_SUBMODULES_READ_WHY}" && "${found_d}" == 1 && "${found_p}" == 1 ]] || {
    printf 'why %q\nreads: %s\nwhole: %s\n' "${_SUBMODULES_READ_WHY}" "${_SUBMODULES_READ_PATHS[*]}" "${_SUBMODULES_READ_DIRS[*]}"
    return 1
  }
}

# widen_is <why> <entry> <valuefile> <spec> <text>...: lays down a new
# project with each file (spec f:<rel>, text: its content) and symbolic link
# (spec l:<rel>, text: its target), then bootstrap::_render_reads reads the
# entry <entry> with the valueFiles file <valuefile> (both relative to the
# project; "" is none). The reason must be <why> ("" is the narrow scope).
widen_is() {
  local _why="${1}" _entry="${2}" _vf="${3}" _root _proj
  shift 3
  WIDEN_N=$(( ${WIDEN_N:-0} + 1 ))
  _root="$(cd -P "${BATS_TEST_TMPDIR}" && pwd -P)"
  _proj="${_root}/widen${WIDEN_N}"
  mkdir -p "${_proj}"
  while (( $# > 1 )); do
    mkdir -p "$(dirname "${_proj}/${1:2}")"
    case "${1}" in
      f:*) printf '%s' "${2}" > "${_proj}/${1:2}" ;;
      l:*) ln -s "${2}" "${_proj}/${1:2}" ;;
    esac
    shift 2
  done
  local -a _wi_dirs=("${_proj}/${_entry}") _wi_vfs=()
  [[ -z "${_vf}" ]] || _wi_vfs=("${_proj}/${_vf}")
  bootstrap::_render_reads "${_proj}" "${_proj}" _wi_dirs _wi_vfs
  if [[ "${_SUBMODULES_READ_WHY}" != "${_why}" ]]; then
    printf 'entry %s: why %q\nwant         %q\n' "${_entry}" "${_SUBMODULES_READ_WHY}" "${_why}"
    return 1
  fi
}

# The table of the Go test (widenCases), case for case.
@test "bootstrap::_render_reads widens on each form that it does not read fully" {
  command -v yq > /dev/null || skip "yq is not installed"
  local k=targets/app/kustomization.yaml
  widen_is "a symbolic link in targets/app/linked" targets/app "" \
    "f:${k}" $'resources:\n  - ./linked\n' f:vendor/lib/x.yaml $'a: 1\n' l:targets/app/linked ../../vendor/lib
  widen_is "a symbolic link in targets/app/kustomization.yaml" targets/app "" \
    f:vendor/lib/kustomization.yaml $'resources: []\n' "l:${k}" ../../vendor/lib/kustomization.yaml
  widen_is "a symbolic link in targets/link" targets/link "" \
    f:vendor/lib/kustomization.yaml $'resources: []\n' l:targets/link ../vendor/lib
  widen_is "a symbolic link in targets/app/values.yaml" targets/app targets/app/values.yaml \
    "f:${k}" $'resources: []\n' f:vendor/lib/values.yaml $'a: 1\n' l:targets/app/values.yaml ../../vendor/lib/values.yaml
  widen_is "a YAML anchor, alias or custom tag in targets/app/kustomization.yaml" targets/app "" \
    "f:${k}" $'resources: &r\n  - ../../vendor/lib\n'
  widen_is "a YAML anchor, alias or custom tag in targets/app/kustomization.yaml" targets/app "" \
    "f:${k}" $'&k resources:\n  - ../../vendor/lib\n'
  widen_is "a YAML anchor, alias or custom tag in targets/app/kustomization.yaml" targets/app "" \
    "f:${k}" $'resources:\n  - !path ../../vendor/lib\n'
  widen_is "a YAML anchor, alias or custom tag in targets/app/gen.yaml" targets/app "" \
    "f:${k}" $'generators:\n  - gen.yaml\n' f:targets/app/gen.yaml $'kind: X\na: &v ../../vendor/lib\nb: *v\n'
  widen_is "a file:// reference in targets/app/kustomization.yaml" targets/app "" \
    "f:${k}" $'resources:\n  - file:///srv/x\n'
  widen_is "a file:// reference in vendor/chart/Chart.yaml" targets/app "" \
    "f:${k}" $'generators:\n  - chart.yaml\n' \
    f:targets/app/chart.yaml $'apiVersion: khelm.mgoltzsche.github.com/v2\nkind: ChartRenderer\nmetadata:\n  name: c\nchart: ../../vendor/chart\n' \
    f:vendor/chart/Chart.yaml $'apiVersion: v2\nname: c\nversion: 0.1.0\ndependencies:\n  - name: dep\n    version: 0.1.0\n    repository: file://../dep\n'
  widen_is "an inline generator, transformer or validator in targets/app/kustomization.yaml" targets/app "" \
    "f:${k}" $'generators:\n  - |-\n    apiVersion: builtin\n    kind: ConfigMapGenerator\n    metadata:\n      name: x\n'
  widen_is "an inline generator, transformer or validator in targets/app/kustomization.yaml" targets/app "" \
    "f:${k}" $'transformers:\n  - apiVersion: builtin\n    kind: LabelTransformer\n'
  widen_is "a generator, transformer or validator folder in vendor/gens" targets/app "" \
    "f:${k}" $'generators:\n  - ../../vendor/gens\n' f:vendor/gens/kustomization.yaml $'resources:\n  - cfg.yaml\n'
  widen_is "a Helm chart in the default charts folder in targets/app/kustomization.yaml" targets/app "" \
    "f:${k}" $'helmCharts:\n  - name: c\n    releaseName: c\n'
  widen_is "a Helm chart in the default charts folder in targets/app/helm.yaml" targets/app "" \
    "f:${k}" $'generators:\n  - helm.yaml\n' \
    f:targets/app/helm.yaml $'apiVersion: builtin\nkind: HelmChartInflationGenerator\nmetadata:\n  name: c\nname: c\n'
  widen_is "a YAML file that lo cannot parse in targets/app/kustomization.yaml" targets/app "" \
    "f:${k}" $'resources: [\n'
  widen_is "a symbolic link in targets/app/a-link" targets/app "" \
    "f:${k}" $'resources: &r\n  - ./a-link\n' f:vendor/lib/x.yaml $'a: 1\n' l:targets/app/a-link ../../vendor/lib
  widen_is "" targets/app "" \
    "f:${k}" $'helmGlobals:\n  chartHome: ../../vendor/charts\nhelmCharts:\n  - name: c\n' f:vendor/charts/c/Chart.yaml $'name: c\n'
  widen_is "" targets/app "" \
    "f:${k}" $'generators:\n  - ""\n  - ~\n  - gen.yaml\n' f:targets/app/gen.yaml $'kind: X\n'
}

# --- build::_warn_submodules --------------------------------------------------

@test "build::_warn_submodules warns once for all the submodules that are off" {
  stub_check 1 0 "" "lib"$'\t'"not at the pinned commit" "apps/lib2"$'\t'"uncommitted changes, untracked files"
  run build::_warn_submodules
  assert_success
  assert_output "[warn] lo build: the build renders submodules that are not at the commit that the project pins, or that have changes: lib (not at the pinned commit); apps/lib2 (uncommitted changes, untracked files)"
}

@test "build::_warn_submodules warns on a failed git and is silent when nothing is off" {
  stub_check 1 128 "fatal: not a git repository"
  run build::_warn_submodules
  assert_success
  assert_output "[warn] lo build: lo cannot check the submodules (git exited 128: fatal: not a git repository)"
  stub_check 1 128 ""
  run build::_warn_submodules
  assert_success
  assert_output "[warn] lo build: lo cannot check the submodules (git exited 128)"
  stub_check 1 0 ""
  run build::_warn_submodules
  assert_success
  assert_output ""
}
