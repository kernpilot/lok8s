#!/usr/bin/env bats
# submodules_test.bats: unit tests for .lok8s/utils/submodules.sh, and for the
# two callers bootstrap::_check_submodules and build::_warn_submodules (the Go
# twins: internal/submodules, internal/bootstrap/submodules_test.go and
# internal/cli/submodules_test.go). The tables of submodules::parse_status,
# submodules::parse_index, submodules::printable and submodules::first_line
# are the tables of the Go test, line for line.

setup() {
  load "../test_helper"
  setup_tmpdir
  import() { :; }
  # libs/bootstrap imports ^libs/addons (a no-op under the stubbed import):
  # its reads need the form and read checks of that lib.
  source "${_PROJECT_ROOT}/.lok8s/libs/addons"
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
# as <want>: "<modified>|<moved>,<moved>,...".
status_gives() {
  local _want="${1}" _got _p
  shift
  submodules::parse_status "$@"
  _got="${_SUBMODULES_PS_M}|"
  for _p in "${_SUBMODULES_PS_MOVED[@]+"${_SUBMODULES_PS_MOVED[@]}"}"; do _got+="${_p},"; done
  if [[ "${_got}" != "${_want}" ]]; then
    printf 'fields:'; printf ' %q' "$@"; printf '\ngot:  %q\nwant: %q\n' "${_got}" "${_want}"
    return 1
  fi
}

# index_gives <want> <record>...: submodules::parse_index reads the records
# as <want>: "<links>|<assumed>|<skipped>", each list "<item>,<item>,...".
# The item of a gitlink is "<path>:<pin>:<tag>": the pin is h for H, z for
# Z, and empty for none; the tag is a, s or empty.
index_gives() {
  local _want="${1}" _got="" _p _i _pin
  shift
  submodules::parse_index "$@"
  for (( _i = 0; _i < ${#_SUBMODULES_PI_LINKS[@]}; _i++ )); do
    case "${_SUBMODULES_PI_PINS[_i]-unset}" in
      "${H}") _pin=h ;;
      "${Z}") _pin=z ;;
      "") _pin="" ;;
      *) _pin="?${_SUBMODULES_PI_PINS[_i]-unset}" ;;
    esac
    _got+="${_SUBMODULES_PI_LINKS[_i]}:${_pin}:${_SUBMODULES_PI_TAGS[_i]-unset},"
  done
  (( ${#_SUBMODULES_PI_PINS[@]} == ${#_SUBMODULES_PI_LINKS[@]} && ${#_SUBMODULES_PI_TAGS[@]} == ${#_SUBMODULES_PI_LINKS[@]} )) \
    || _got+="(three arrays of different lengths)"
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
# GIT_CONFIG_VALUE_<n> that are set, after "config=", and the values of the
# four GIT_*_PATHSPECS variables, after "pathspecs="), then prints the
# fields that git_answer set for its directory and command, or fails as
# git_fail set. The command of an ls-files --others call is "others", or
# "gitignores" with the pathspec of the .gitignore files. The command of a
# rev-parse --show-superproject-working-tree call is "superproject": with no
# answer it prints nothing (no checkout holds the directory). A rev-parse
# call with no answer prints STUB_HEAD (H, the pin of link).
stub_git() {
  mkdir -p "${STUB_BIN}" "${STUB_OUT}"
  export STUB_HEAD="${H}"
  cat > "${STUB_BIN}/git" <<'STUB'
#!/usr/bin/env bash
printf '%s GIT_DIR=%s GIT_INDEX_FILE=%s GIT_OPTIONAL_LOCKS=%s GIT_NO_REPLACE_OBJECTS=%s GIT_CONFIG_COUNT=%s GIT_CONFIG_PARAMETERS=%s config=%s pathspecs=%s\n' "$*" \
  "${GIT_DIR-unset}" "${GIT_INDEX_FILE-unset}" "${GIT_OPTIONAL_LOCKS-unset}" "${GIT_NO_REPLACE_OBJECTS-unset}" \
  "${GIT_CONFIG_COUNT-unset}" "${GIT_CONFIG_PARAMETERS-unset}" "${!GIT_CONFIG_KEY_*}${!GIT_CONFIG_VALUE_*}" \
  "${GIT_LITERAL_PATHSPECS-}${GIT_GLOB_PATHSPECS-}${GIT_NOGLOB_PATHSPECS-}${GIT_ICASE_PATHSPECS-}" >> "${GIT_CALLS}"
dir="" sub=""
while (( $# > 0 )); do
  case "${1}" in
    -c) shift 2 ;;
    -C) dir="${2}"; shift 2 ;;
    --git-dir=* | --work-tree=*) shift ;;
    *) sub="${1}"; break ;;
  esac
done
[[ "${sub}" != ls-files || " $* " != *" --others "* ]] || sub=others
[[ "${sub}" != others || "${@: -1}" != ':(glob)**/.gitignore' ]] || sub=gitignores
[[ "${sub}" != rev-parse || " $* " != *" --show-superproject-working-tree "* ]] || sub=superproject
key="${dir//\//_}.${sub}"
for f in "${STUB_OUT}/${key}" "${STUB_OUT}/all"; do
  if [[ -f "${f}.rc" ]]; then
    [[ ! -f "${f}.stderr" ]] || cat "${f}.stderr" >&2
    exit "$(cat "${f}.rc")"
  fi
done
if [[ -f "${STUB_OUT}/${key}" ]]; then
  cat "${STUB_OUT}/${key}"
elif [[ "${sub}" == rev-parse ]]; then
  printf '%s\n' "${STUB_HEAD}"
fi
exit 0
STUB
  chmod +x "${STUB_BIN}/git"
  export PATH="${STUB_BIN}:${PATH}"
}

# git_answer <dir> <command> <field>...: what the stub prints for a call of
# <command> (status, ls-files, others, gitignores) in <dir>: each field and
# a NUL byte.
git_answer() {
  local _key="${1//\//_}.${2}"
  shift 2
  mkdir -p "${STUB_OUT}"
  : > "${STUB_OUT}/${_key}"
  (( $# == 0 )) || printf '%s\0' "$@" > "${STUB_OUT}/${_key}"
}

# git_head <dir> <commit>: what the stub prints for rev-parse HEAD in <dir>.
git_head() {
  mkdir -p "${STUB_OUT}"
  printf '%s\n' "${2}" > "${STUB_OUT}/${1//\//_}.rev-parse"
}

# git_super <dir> <super>: what the stub prints for rev-parse
# --show-superproject-working-tree in <dir>: <super> and a line feed.
git_super() {
  mkdir -p "${STUB_OUT}"
  printf '%s\n' "${2}" > "${STUB_OUT}/${1//\//_}.superproject"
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

# skip_in_checkout <dir>: skip a test that needs no .git entry at or above
# dir. Each test that calls it has the tag real-git: CI runs it again on the
# runner, where a skip fails the step.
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
  status_gives "0|"
  status_gives "1|" "1 .M N... 100644 100644 100644 ${H} ${H} kustomization.yaml"
  status_gives "1|" "1 A. N... 000000 100644 100644 ${Z} ${H} staged.yaml"
  status_gives "1|" "2 R. N... 100644 100644 100644 ${H} ${H} R100 new.yaml" "$(moved old)"
  status_gives "0|" "? new.yaml"
  status_gives "0|" "? "
  status_gives "0|" "! .cache/" "# branch.oid ${H}"
  status_gives "0|lib," "$(moved lib)"
  status_gives "0|" "1 .M S.MU 160000 160000 160000 ${H} ${H} lib"
  status_gives "0|lib," "1 M. S... 160000 160000 160000 ${H} ${H} lib"
  status_gives "0|lib," "1 A. S... 000000 160000 160000 ${Z} ${H} lib"
  status_gives "0|lib," "1 D. S... 160000 000000 000000 ${H} ${Z} lib"
  status_gives "0|" "1 .D S... 160000 160000 000000 ${H} ${H} lib"
  status_gives "0|apps/lib," "2 R. S... 160000 160000 160000 ${H} ${H} R100 apps/lib" "lib"
  status_gives "0|lib," "u UU S... 160000 160000 160000 160000 ${H} ${H} ${H} lib"
  status_gives "0|my lib," "$(moved 'my lib')"
  status_gives $'0|a\nb\tc,' "$(moved $'a\nb\tc')"
}

@test "submodules::parse_status skips an entry of another shape and keeps the order" {
  status_gives "0|" "1 .M SC.. 160000 160000"
  status_gives "0|" "1 .M SC.. 160000 160000 160000 ${H} ${H} "
  status_gives "0|" "1 .M SC... 160000 160000 160000 ${H} ${H} lib"
  status_gives "0|" "1 .MM SC.. 160000 160000 160000 ${H} ${H} lib"
  status_gives "1|b,a," "1 .M N... 100644 100644 100644 ${H} ${H} a.txt" "$(moved b)" "? x" "1 M. S... 160000 160000 160000 ${H} ${H} a"
}

@test "submodules::parse_index reads the gitlinks, their pins and the tags of one repository" {
  local t=$'\t'
  index_gives "||"
  index_gives "||" "H 100644 ${H} 0${t}kustomization.yaml"
  index_gives "lib:z:,||" "H 100644 ${H} 0${t}a.yaml" "H 160000 ${Z} 0${t}lib"
  index_gives "lib:h:,||" "160000 ${H} 0${t}lib"
  index_gives "lib::,||" "M 160000 ${H} 1${t}lib" "M 160000 ${H} 2${t}lib" "M 160000 ${H} 3${t}lib"
  index_gives $'a\tb:h:,c\nd:h:,||' "$(link $'a\tb')" "$(link $'c\nd')"
  index_gives "||" "H 160000 ${H} 0 lib" "H 160000 ${H} 0${t}"
  index_gives "||" "H  160000 ${H} 0${t}lib" "H 160000 ${H} 0 x${t}lib2" "160000 ${H}${t}lib3"
  index_gives "z:h:,apps/lib:h:,||" "$(link z)" "$(link apps/lib)"
  index_gives "|a.yaml,b.yaml,|" "h 100644 ${H} 0${t}a.yaml" "s 100644 ${H} 0${t}b.yaml"
  index_gives "||c.yaml," "S 100644 ${H} 0${t}c.yaml"
  index_gives "||" "H 100644 ${H} 0${t}a" "M 100644 ${H} 1${t}b" "R 100644 ${H} 0${t}c" "C 100644 ${H} 0${t}d" \
    "K 100644 ${H} 0${t}e" "? 100644 ${H} 0${t}f" "hh 100644 ${H} 0${t}g"
  index_gives "lib:h:a,lib2:h:s,lib3:h:a,lib4:h:,||" "h 160000 ${H} 0${t}lib" "S 160000 ${H} 0${t}lib2" \
    "s 160000 ${H} 0${t}lib3" "H 160000 ${H} 0${t}lib4"
}

# The row "a symbolic link is in Symlinks, once for a merge conflict" of
# the Go table.
@test "submodules::parse_index lists the symbolic links" {
  local t=$'\t'
  submodules::parse_index "H 120000 ${H} 0${t}a" "h 120000 ${H} 0${t}b" "M 120000 ${H} 1${t}c" "M 120000 ${H} 2${t}c" \
    "H 100644 ${H} 0${t}d" "H 160000 ${H} 0${t}e"
  [ "${#_SUBMODULES_PI_SYMLINKS[@]}" -eq 3 ]
  [ "${_SUBMODULES_PI_SYMLINKS[*]}" = "a b c" ]
  [ "${_SUBMODULES_PI_ASSUMED[*]}" = b ]
  submodules::parse_index
  [ "${#_SUBMODULES_PI_SYMLINKS[@]}" -eq 0 ]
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
  run submodules::states 1 1 1 1 1 1
  assert_output "not at the pinned commit, a gitlink that git status skips (assume-unchanged or skip-worktree), uncommitted changes, untracked files, files that git status skips (assume-unchanged or skip-worktree), not checked out, but not empty"
  run submodules::states 0 0 0 0 1 0
  assert_output "files that git status skips (assume-unchanged or skip-worktree)"
  run submodules::states 0 1 0 0 0 0
  assert_output "a gitlink that git status skips (assume-unchanged or skip-worktree)"
  run submodules::states 0 0 0 0 0 0
  assert_output ""
}

# --- submodules::check: the calls --------------------------------------------

# bats test_tags=real-git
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

# A .git entry counts, not its target: at a symbolic link whose target is
# gone, the walk up stops and git runs there (and fails), so the check does
# not read the project as one outside a git checkout.
@test "submodules::check runs git at a .git link whose target is gone" {
  local proj="${BATS_TEST_TMPDIR}/proj" p
  mkdir -p "${proj}"
  p="$(cd -P "${proj}" && pwd -P)"
  ln -s "${p}/gone" "${p}/.git"
  stub_git
  git_fail 128 $'fatal: not a git repository\n' "${p}" status
  submodules::check "${proj}"
  [[ "${_SUBMODULES_CHECKED}" == 1 && "${_SUBMODULES_GIT_RC}" == 128 && "${_SUBMODULES_GIT_ERR}" == "fatal: not a git repository" ]]
  [[ "${_SUBMODULES_DIR}" == "${p}" && "${_SUBMODULES_GIT_DIR}" == "${p}" && ${#_SUBMODULES_OFF[@]} -eq 0 ]]
  run cat "${GIT_CALLS}"
  assert_line --index 0 --partial "-c core.fsmonitor=false -C ${p} --git-dir=${p}/.git --work-tree=${p} status "
  [[ "${#lines[@]}" -eq 1 ]]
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
# .gitmodules file git runs, and a gitlink is checked by its path. A git
# that is not found is a failed check, whatever .gitmodules says.
@test "submodules::check runs git without a .gitmodules file, and a git that is not found fails the check" {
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
  for d in "${nomod}" "${moddir}" "${withmod}"; do
    PATH="${NOGIT}" submodules::check "${d}"
    [[ "${_SUBMODULES_CHECKED}" == 1 && "${_SUBMODULES_GIT_RC}" == 127 && -z "${_SUBMODULES_GIT_ERR}" \
       && "${_SUBMODULES_DIR}" == "$(cd -P "${d}" && pwd -P)" && "${_SUBMODULES_GIT_DIR}" == "${_SUBMODULES_DIR}" \
       && ${#_SUBMODULES_OFF[@]} -eq 0 ]] || {
      echo "${d} and no git: checked=${_SUBMODULES_CHECKED} rc=${_SUBMODULES_GIT_RC} dir=${_SUBMODULES_DIR} git dir=${_SUBMODULES_GIT_DIR} off=${_SUBMODULES_OFF[*]}"
      return 1
    }
  done
}

@test "submodules::check runs two git calls in the checkout and five in each submodule without the repository and pathspec variables" {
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
  export GIT_LITERAL_PATHSPECS=1 GIT_GLOB_PATHSPECS=1 GIT_NOGLOB_PATHSPECS=1 GIT_ICASE_PATHSPECS=1
  submodules::check "${link}"
  off_is "lib|not at the pinned commit"
  [[ "${_SUBMODULES_DIR}" == "${physical}" && "${_SUBMODULES_OFF_PATHS[*]}" == lib ]]
  local env="GIT_DIR=unset GIT_INDEX_FILE=unset GIT_OPTIONAL_LOCKS=0 GIT_NO_REPLACE_OBJECTS=1 GIT_CONFIG_COUNT=unset GIT_CONFIG_PARAMETERS=unset config= pathspecs="
  local top="-c core.fsmonitor=false -C ${physical} --git-dir=${physical}/.git --work-tree=${physical}"
  local lib="-c core.fsmonitor=false -C ${physical}/lib --git-dir=${physical}/lib/.git --work-tree=${physical}/lib"
  run cat "${GIT_CALLS}"
  assert_output "${top} status --porcelain=v2 -z --ignore-submodules=dirty --untracked-files=no ${env}
${top} ls-files --stage -v -z ${env}
${lib} rev-parse HEAD ${env}
${lib} status --porcelain=v2 -z --ignore-submodules=dirty --untracked-files=no ${env}
${lib} ls-files --stage -v -z ${env}
${lib} ls-files --others --directory --no-empty-directory --exclude-per-directory=.gitignore -z ${env}
${lib} ls-files --others -z -- :(glob)**/.gitignore ${env}"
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
  assert_line --index 0 --partial "-C ${top} --git-dir=${top}/.git --work-tree=${top} status "
  assert_line --index 1 --partial "-C ${top} --git-dir=${top}/.git --work-tree=${top} ls-files "
  [[ "${#lines[@]}" -eq 2 ]]
}

# The check reads every gitlink of the checkout, also the ones outside the
# project directory, and gives each path relative to the project directory:
# a ../ for each folder up. git prints the paths of the first repository
# relative to the top of the checkout, and those of a nested repository
# relative to its own top.
@test "submodules::check gives each path relative to a project in a subdirectory" {
  local proj="${BATS_TEST_TMPDIR}/proj" p rel
  checkout_dir "${proj}"
  for rel in clusters/a/lib clusters/b/lib vendor/lib; do initialised "${proj}" "${rel}"; done
  p="$(cd -P "${proj}" && pwd -P)"
  stub_git
  git_answer "${p}" status "$(moved clusters/a/lib)" "$(moved clusters/a/gone)"
  git_answer "${p}" ls-files "$(link clusters/a/lib)" "$(link clusters/b/lib)" "$(link vendor/lib)"
  git_answer "${p}/clusters/a/lib" status "$(moved nested)"
  git_answer "${p}/clusters/a/lib" ls-files "$(link nested)"
  git_head "${p}/clusters/b/lib" "$(printf 'b%.0s' {1..40})"
  git_answer "${p}/vendor/lib" others "new.yaml"
  submodules::check "${proj}/clusters/a"
  off_is "lib|not at the pinned commit" "lib/nested|not at the pinned commit" "../b/lib|not at the pinned commit" \
    "../../vendor/lib|untracked files" "gone|not at the pinned commit"
  [[ "${_SUBMODULES_OFF_PATHS[*]}" == "lib lib/nested ../b/lib ../../vendor/lib gone" ]]
}

# A run can read directories outside the checkout of the project (the
# folder of the domain, the folder of an entry). The check reads the
# checkout of each such directory once, after the checkout of the project,
# with each path relative to the project directory. A directory in a
# checkout that the check read already and a directory that is gone add no
# read. Before the reads, the check asks git once for the checkout that
# holds each other checkout (none here).
@test "submodules::check reads the checkout of each other directory once" {
  local proj="${BATS_TEST_TMPDIR}/proj" other="${BATS_TEST_TMPDIR}/other" p o
  checkout_dir "${proj}"
  initialised "${proj}" lib
  checkout_dir "${other}"
  initialised "${other}" vendor/lib
  mkdir -p "${proj}/clusters/a" "${other}/clusters/a"
  p="$(cd -P "${proj}" && pwd -P)" o="$(cd -P "${other}" && pwd -P)"
  stub_git
  git_answer "${p}" status "$(moved lib)"
  git_answer "${p}" ls-files "$(link lib)"
  git_answer "${o}" ls-files "$(link vendor/lib)"
  git_answer "${o}/vendor/lib" others new.yaml
  submodules::check "${proj}" "${other}/clusters/a" "${proj}/clusters/a" "${proj}/gone" "${other}"
  off_is "lib|not at the pinned commit" "../other/vendor/lib|untracked files"
  [[ "${_SUBMODULES_OFF_PATHS[*]}" == "lib ../other/vendor/lib" && "${_SUBMODULES_TOPS[*]}" == "${p} ${o}" ]]
  run wc -l < "${GIT_CALLS}"
  assert_output 15
  run grep -c -F -e "-C ${o} --git-dir=${o}/.git --work-tree=${o} rev-parse --show-superproject-working-tree " "${GIT_CALLS}"
  assert_output 1
  git_fail 128 $'fatal: x\n' "${o}" status
  submodules::check "${proj}" "${other}"
  [[ "${_SUBMODULES_CHECKED}" == 1 && "${_SUBMODULES_GIT_RC}" == 128 && "${_SUBMODULES_GIT_ERR}" == "fatal: x" ]]
  [[ "${_SUBMODULES_DIR}" == "${p}" && "${_SUBMODULES_GIT_DIR}" == "${o}" ]]
  [[ ${#_SUBMODULES_OFF[@]} -eq 0 && ${#_SUBMODULES_OFF_PATHS[@]} -eq 0 && ${#_SUBMODULES_TOPS[@]} -eq 0 ]]
}

# A directory in no checkout adds no read, and a project in no checkout
# reads the checkouts of the other directories.
# bats test_tags=real-git
@test "submodules::check reads the checkout of another directory for a project in no checkout" {
  local plain="${BATS_TEST_TMPDIR}/plain" other="${BATS_TEST_TMPDIR}/other" o
  mkdir -p "${plain}"
  skip_in_checkout "${plain}"
  checkout_dir "${other}"
  initialised "${other}" vendor/lib
  mkdir -p "${other}/clusters/a"
  o="$(cd -P "${other}" && pwd -P)"
  stub_git
  git_answer "${o}" ls-files "$(link vendor/lib)"
  git_answer "${o}/vendor/lib" others new.yaml
  submodules::check "${plain}" "${other}/clusters/a"
  off_is "../other/vendor/lib|untracked files"
  [[ "${_SUBMODULES_DIR}" == "$(cd -P "${plain}" && pwd -P)" && "${_SUBMODULES_TOPS[*]}" == "${o}" ]]
  : > "${GIT_CALLS}"
  submodules::check "${other}" "${plain}"
  off_is "vendor/lib|untracked files"
  run wc -l < "${GIT_CALLS}"
  assert_output 7
}

# A checkout can hold the checkout of another directory: the folder of the
# domain is in a submodule of the checkout of the project, or the project
# is in a submodule of the checkout of the domain. Each submodule gets one
# line, and the state of a submodule as a submodule of its parent counts
# (its own untracked files): the read of the parent gives it. The way up
# from the submodule stops at the checkout of the project, which the check
# reads once. The one exception is the gitlink of the project itself: the
# checkout of the project is the source of the run, so the read of the
# parent skips it.
@test "submodules::check lists a submodule of two checkouts once" {
  local proj="${BATS_TEST_TMPDIR}/proj" p
  checkout_dir "${proj}"
  initialised "${proj}" lib
  initialised "${proj}" lib/nested
  p="$(cd -P "${proj}" && pwd -P)"
  stub_git
  git_answer "${p}" ls-files "$(link lib)"
  git_answer "${p}/lib" status "$(moved nested)"
  git_answer "${p}/lib" ls-files "$(link nested)"
  git_answer "${p}/lib" others new.yaml
  git_super "${p}/lib" "${p}"
  submodules::check "${proj}" "${proj}/lib"
  off_is "lib|untracked files" "lib/nested|not at the pinned commit"
  [[ "${_SUBMODULES_TOPS[*]}" == "${p}" ]]
  run wc -l < "${GIT_CALLS}"
  assert_output 13
  submodules::check "${proj}/lib" "${proj}"
  off_is "nested|not at the pinned commit"
  [[ "${_SUBMODULES_DIR}" == "${p}/lib" && "${_SUBMODULES_TOPS[*]}" == "${p}/lib" ]]
}

# When git names no checkout above lib, the way up stops there: the check
# reads lib as a checkout of its own, and also in the checkout of the
# project. nested still gets one line.
@test "submodules::check lists a submodule once when git names no checkout above the checkout that holds it" {
  local proj="${BATS_TEST_TMPDIR}/proj" p
  checkout_dir "${proj}"
  initialised "${proj}" lib
  initialised "${proj}" lib/nested
  p="$(cd -P "${proj}" && pwd -P)"
  stub_git
  git_answer "${p}" ls-files "$(link lib)"
  git_answer "${p}/lib" status "$(moved nested)"
  git_answer "${p}/lib" ls-files "$(link nested)"
  submodules::check "${proj}" "${proj}/lib"
  off_is "lib/nested|not at the pinned commit"
  [[ "${_SUBMODULES_TOPS[*]}" == "${p}" ]]
  # The project, lib and nested, the way up from lib, then lib and nested
  # again.
  run wc -l < "${GIT_CALLS}"
  assert_output 20
}

# A checkout that is a submodule of another checkout gets its pin from that
# other checkout. The check goes up from the checkout of a path (git
# rev-parse --show-superproject-working-tree, once for each level) to the
# outermost checkout that holds it, and reads that one. An answer that is
# not a folder above stops the way up, and a failed call on the way up is a
# failed check.
@test "submodules::check goes up to the outermost checkout that holds a path" {
  local proj="${BATS_TEST_TMPDIR}/proj" outer="${BATS_TEST_TMPDIR}/outer" p o
  checkout_dir "${proj}"
  checkout_dir "${outer}"
  initialised "${outer}" lib
  initialised "${outer}" lib/nested
  mkdir -p "${outer}/lib/nested/app" "${outer}/lib/app"
  p="$(cd -P "${proj}" && pwd -P)" o="$(cd -P "${outer}" && pwd -P)"
  stub_git
  git_super "${o}/lib/nested" "${o}/lib"
  git_super "${o}/lib" "${o}"
  git_answer "${o}" status "$(moved lib)"
  git_answer "${o}" ls-files "$(link lib)"
  git_answer "${o}/lib" ls-files "$(link nested)"
  submodules::check "${proj}" "${outer}/lib/nested/app"
  off_is "../outer/lib|not at the pinned commit"
  [[ "${_SUBMODULES_DIR}" == "${p}" && "${_SUBMODULES_TOPS[*]}" == "${o}" ]]
  run wc -l < "${GIT_CALLS}"
  assert_output 17
  run head -n 3 "${GIT_CALLS}"
  assert_line --index 0 --partial "-C ${o}/lib/nested --git-dir=${o}/lib/nested/.git --work-tree=${o}/lib/nested rev-parse --show-superproject-working-tree "
  assert_line --index 1 --partial "-C ${o}/lib --git-dir=${o}/lib/.git --work-tree=${o}/lib rev-parse --show-superproject-working-tree "
  assert_line --index 2 --partial "-C ${o} --git-dir=${o}/.git --work-tree=${o} rev-parse --show-superproject-working-tree "
  # ${o}/li is not a folder above ${o}/lib: the check reads lib itself.
  git_super "${o}/lib" "${o}/li"
  git_answer "${o}/lib" status "$(moved nested)"
  submodules::check "${proj}" "${outer}/lib/app"
  off_is "../outer/lib/nested|not at the pinned commit"
  [[ "${_SUBMODULES_TOPS[*]}" == "${o}/lib" ]]
  git_fail 128 $'fatal: x\n' "${o}/lib" superproject
  submodules::check "${proj}" "${outer}/lib/app"
  [[ "${_SUBMODULES_CHECKED}" == 1 && "${_SUBMODULES_GIT_RC}" == 128 && "${_SUBMODULES_GIT_ERR}" == "fatal: x" ]]
  [[ "${_SUBMODULES_GIT_DIR}" == "${o}/lib" && ${#_SUBMODULES_OFF[@]} -eq 0 && ${#_SUBMODULES_TOPS[@]} -eq 0 ]]
}

@test "submodules::_from_project gives the path relative to the project directory" {
  local in p want i=0
  local -a cases=(
    "" lib lib
    "" a/lib a/lib
    clusters/a clusters/a/lib lib
    clusters/a clusters/a/lib/nested lib/nested
    clusters/a clusters/b/lib ../b/lib
    clusters/a clusters/ab ../ab
    clusters/a vendor/lib ../../vendor/lib
    clusters/a clusters ..
    clusters/a clusters/a .
  )
  while (( i < ${#cases[@]} )); do
    in="${cases[i]}" p="${cases[i + 1]}" want="${cases[i + 2]}" i=$(( i + 3 ))
    _SUBMODULES_IN="${in}" submodules::_from_project "${p}"
    [[ "${_SUBMODULES_REL}" == "${want}" ]] || {
      echo "in=${in} p=${p}: got ${_SUBMODULES_REL}, want ${want}"
      return 1
    }
  done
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
  git_answer "${p}/lib/nested" others "new.yaml"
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

# A find that fails prints nothing, also for a directory with files: lo
# cannot tell that the directory is empty, so it is not empty (the Go twin
# counts a failed read in the same way).
@test "submodules::_link_state reads a directory as not empty when find fails" {
  local d="${BATS_TEST_TMPDIR}/empty" bin="${BATS_TEST_TMPDIR}/failfind"
  mkdir -p "${d}" "${bin}"
  submodules::_link_state "${d}"
  [[ "${_SUBMODULES_LINK}" == 0 ]]
  printf '#!/usr/bin/env bash\nexit 1\n' > "${bin}/find"
  chmod +x "${bin}/find"
  PATH="${bin}:${PATH}" submodules::_link_state "${d}"
  [[ "${_SUBMODULES_LINK}" == 2 ]]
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

@test "submodules::check gives the exit code, the first stderr line and the directory of a failed git" {
  local proj="${BATS_TEST_TMPDIR}/proj" p
  checkout_dir "${proj}"
  p="$(cd -P "${proj}" && pwd -P)"
  stub_git
  git_fail 128 $'fatal: not a git repository\e]0;x\a\nhint: more\n'
  submodules::check "${proj}"
  [[ "${_SUBMODULES_CHECKED}" == 1 && "${_SUBMODULES_GIT_RC}" == 128 && ${#_SUBMODULES_OFF[@]} -eq 0 ]]
  [[ "${_SUBMODULES_GIT_ERR}" == "fatal: not a git repository]0;x" && "${_SUBMODULES_GIT_DIR}" == "${p}" ]]
  git_fail 1 ""
  submodules::check "${proj}"
  [[ "${_SUBMODULES_GIT_RC}" == 1 && -z "${_SUBMODULES_GIT_ERR}" && "${_SUBMODULES_GIT_DIR}" == "${p}" ]]
  git_fail 126 "env: 'git': Permission denied"
  submodules::check "${proj}"
  [[ "${_SUBMODULES_GIT_RC}" == 127 && -z "${_SUBMODULES_GIT_ERR}" && "${_SUBMODULES_GIT_DIR}" == "${p}" ]]
  git_fail 127 "env: 'git': No such file or directory"
  submodules::check "${proj}"
  [[ "${_SUBMODULES_GIT_RC}" == 127 && -z "${_SUBMODULES_GIT_ERR}" && "${_SUBMODULES_GIT_DIR}" == "${p}" ]]
  # The exit codes of a stop by timeout(1), before the bound: the code and
  # the line of git, not a stop at the bound.
  local rc
  for rc in 124 137 143; do
    git_fail "${rc}" "fatal: x"
    submodules::check "${proj}"
    [[ "${_SUBMODULES_GIT_RC}" == "${rc}" && "${_SUBMODULES_GIT_ERR}" == "fatal: x" && "${_SUBMODULES_GIT_DIR}" == "${p}" ]] \
      || { echo "${rc}: rc=${_SUBMODULES_GIT_RC} err=${_SUBMODULES_GIT_ERR}" >&2; return 1; }
  done
  rm -f "${STUB_OUT}/all.rc"
  submodules::check "${proj}"
  [[ "${_SUBMODULES_GIT_RC}" == 0 && -z "${_SUBMODULES_GIT_DIR}" ]]
}

# The text of a failed git call names the directory where it ran, with each
# control character as ? and each ' as '\'' (the quote of the shell).
@test "submodules::git_failure names the exit code, the directory and the stderr line" {
  _SUBMODULES_GIT_RC=128 _SUBMODULES_GIT_DIR=/p _SUBMODULES_GIT_ERR="fatal: x"
  run submodules::git_failure
  assert_output "git exited 128 in '/p': fatal: x"
  _SUBMODULES_GIT_RC=127 _SUBMODULES_GIT_DIR=$'/a\'b\nc' _SUBMODULES_GIT_ERR=""
  run submodules::git_failure
  assert_output "git exited 127 in '/a'\\''b?c'"
  _SUBMODULES_GIT_RC=1 _SUBMODULES_GIT_DIR="" _SUBMODULES_GIT_ERR="lo cannot make a temporary directory"
  run submodules::git_failure
  assert_output "git exited 1: lo cannot make a temporary directory"
}

# Without timeout(1) on PATH, env does not find git; with it, timeout(1)
# does not find git. Both are 127.
@test "submodules::check gives 127 when git is not found" {
  local proj="${BATS_TEST_TMPDIR}/proj" nogit="${BATS_TEST_TMPDIR}/nogit" tool
  checkout_dir "${proj}"
  mkdir -p "${nogit}"
  for tool in env mktemp rm; do
    ln -s "$(command -v "${tool}")" "${nogit}/${tool}"
  done
  PATH="${nogit}" submodules::check "${proj}"
  [[ "${_SUBMODULES_CHECKED}" == 1 && "${_SUBMODULES_GIT_RC}" == 127 && -z "${_SUBMODULES_GIT_ERR}" && ${#_SUBMODULES_OFF[@]} -eq 0 ]]
  [[ "${_SUBMODULES_GIT_DIR}" == "$(cd -P "${proj}" && pwd -P)" ]]
  command -v timeout &>/dev/null || skip "timeout(1) not available"
  ln -s "$(command -v timeout)" "${nogit}/timeout"
  PATH="${nogit}" submodules::check "${proj}"
  [[ "${_SUBMODULES_CHECKED}" == 1 && "${_SUBMODULES_GIT_RC}" == 127 && -z "${_SUBMODULES_GIT_ERR}" && ${#_SUBMODULES_OFF[@]} -eq 0 ]]
}

# hang_git <script body>: a git first on PATH that runs the body (bash).
hang_git() {
  mkdir -p "${STUB_BIN}"
  printf '#!/usr/bin/env bash\n%s\n' "${1}" > "${STUB_BIN}/git"
  chmod +x "${STUB_BIN}/git"
  export PATH="${STUB_BIN}:${PATH}"
}

# A git call that has not ended at the bound (submodules::_git_bound) is
# stopped by timeout(1), and the check fails with 124 and a line that says
# why (the Go twin: TestARealGitThatDoesNotEndIsStopped). A git that
# ignores SIGTERM gets SIGKILL after the grace (submodules::_git_grace).
# Without the bound each call would run for 30 s.
@test "submodules::check stops a git call at the bound, also one that ignores SIGTERM" {
  command -v timeout &>/dev/null || skip "timeout(1) not available"
  local proj="${BATS_TEST_TMPDIR}/proj" p body start took
  checkout_dir "${proj}"
  p="$(cd -P "${proj}" && pwd -P)"
  submodules::_git_bound() { printf '%s' 1; }
  submodules::_git_grace() { printf '%s' 1; }
  for body in "exec sleep 30" "trap '' TERM; exec sleep 30"; do
    hang_git "${body}"
    start="${SECONDS}"
    submodules::check "${proj}"
    took=$(( SECONDS - start ))
    [[ "${_SUBMODULES_CHECKED}" == 1 && "${_SUBMODULES_GIT_RC}" == 124 && "${_SUBMODULES_GIT_DIR}" == "${p}" ]] \
      || { echo "${body}: rc=${_SUBMODULES_GIT_RC} dir=${_SUBMODULES_GIT_DIR}" >&2; return 1; }
    [[ "${_SUBMODULES_GIT_ERR}" == "lo stopped git after 1 s" ]] \
      || { echo "${body}: err=${_SUBMODULES_GIT_ERR}" >&2; return 1; }
    (( took <= 6 )) || { echo "${body}: the check took ${took} s" >&2; return 1; }
  done
  run submodules::git_failure
  assert_output "git exited 124 in '${p}': lo stopped git after 1 s"
}

# git reads /dev/null as stdin, not the stdin of lo (a terminal with typed
# input, here a file with a line in it). The Go twin: the stdin check of
# TestEachGitCallHasItsOwnLimit.
@test "submodules::check gives git an empty stdin" {
  local proj="${BATS_TEST_TMPDIR}/proj"
  checkout_dir "${proj}"
  hang_git 'if IFS= read -r l; then echo "stdin=${l}" >> "${GIT_CALLS}"; else echo stdin=empty >> "${GIT_CALLS}"; fi; exit 128'
  printf 'typed\n' > "${BATS_TEST_TMPDIR}/typed"
  submodules::check "${proj}" < "${BATS_TEST_TMPDIR}/typed"
  [[ "${_SUBMODULES_GIT_RC}" == 128 ]]
  run cat "${GIT_CALLS}"
  assert_output "stdin=empty"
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
  [[ "${_SUBMODULES_GIT_RC}" == 128 && "${_SUBMODULES_GIT_ERR}" == "fatal: bad index" && "${_SUBMODULES_GIT_DIR}" == "${p}/lib" ]]
  [[ ${#_SUBMODULES_OFF[@]} -eq 0 && ${#_SUBMODULES_OFF_PATHS[@]} -eq 0 ]]
  run wc -l < "${GIT_CALLS}"
  assert_output 5
}

# The rev-parse call compares the HEAD of each checkout with the pin of the
# index: a submodule at another commit is moved also when the status of its
# parent prints no line of it. A gitlink with no record of stage 0 (a merge
# conflict) has no pin: it is moved, also when the status prints no line of
# it. A tag of the gitlink is a state of its own.
@test "submodules::check compares the head of each submodule with the pin of the index" {
  local other t=$'\t' i=0 rec head gone want proj p
  other="$(printf 'b%.0s' {1..40})"
  local tagged="a gitlink that git status skips (assume-unchanged or skip-worktree)"
  local -a cases=(
    "$(link lib)" "${H}" 0 ""
    "$(link lib)" "${other}" 0 "lib|not at the pinned commit"
    "M 160000 ${H} 2${t}lib" "${H}" 0 "lib|not at the pinned commit"
    "M 160000 ${H} 1${t}lib" "${H}" 1 "lib|not at the pinned commit"
    "h 160000 ${H} 0${t}lib" "${H}" 0 "lib|${tagged}"
    "h 160000 ${H} 0${t}lib" "${other}" 0 "lib|not at the pinned commit, ${tagged}"
    "S 160000 ${H} 0${t}lib" "${other}" 0 "lib|not at the pinned commit, ${tagged}"
    "S 160000 ${H} 0${t}lib" "${H}" 1 ""
    "h 160000 ${H} 0${t}lib" "${H}" 1 "lib|${tagged}"
  )
  stub_git
  while (( i < ${#cases[@]} )); do
    rec="${cases[i]}" head="${cases[i + 1]}" gone="${cases[i + 2]}" want="${cases[i + 3]}" i=$(( i + 4 ))
    proj="${BATS_TEST_TMPDIR}/proj${i}"
    checkout_dir "${proj}"
    (( gone )) || initialised "${proj}" lib
    p="$(cd -P "${proj}" && pwd -P)"
    git_answer "${p}" ls-files "${rec}"
    git_head "${p}/lib" "${head}"
    submodules::check "${proj}"
    if [[ -n "${want}" ]]; then off_is "${want}"; else off_is; fi
  done
  proj="${BATS_TEST_TMPDIR}/failed"
  checkout_dir "${proj}"
  initialised "${proj}" lib
  p="$(cd -P "${proj}" && pwd -P)"
  git_answer "${p}" ls-files "$(link lib)"
  git_fail 128 $'fatal: ambiguous argument \'HEAD\'\n' "${p}/lib" rev-parse
  submodules::check "${proj}"
  [[ "${_SUBMODULES_CHECKED}" == 1 && "${_SUBMODULES_GIT_RC}" == 128 && "${_SUBMODULES_GIT_ERR}" == "fatal: ambiguous argument 'HEAD'" ]]
  [[ "${_SUBMODULES_GIT_DIR}" == "${p}/lib" && ${#_SUBMODULES_OFF[@]} -eq 0 ]]
}

# The untracked files of a submodule come from the two ls-files --others
# calls, not from the status call: an untracked file that the .gitignore
# files leave in, and an untracked .gitignore file. The project's own
# untracked files are not read.
@test "submodules::check reads the untracked files of a submodule from ls-files" {
  local proj p call
  stub_git
  for call in others gitignores; do
    proj="${BATS_TEST_TMPDIR}/proj-${call}"
    checkout_dir "${proj}"
    initialised "${proj}" lib
    p="$(cd -P "${proj}" && pwd -P)"
    git_answer "${p}" ls-files "$(link lib)"
    git_answer "${p}" others "own.yaml"
    git_answer "${p}" gitignores ".gitignore"
    git_answer "${p}/lib" "${call}" "sub/.gitignore"
    submodules::check "${proj}"
    off_is "lib|untracked files"
    run grep -c -F -e "-C ${p} --git-dir=${p}/.git --work-tree=${p} ls-files --others" "${GIT_CALLS}"
    assert_output 0
    git_fail 128 $'fatal: x\n' "${p}/lib" "${call}"
    submodules::check "${proj}"
    [[ "${_SUBMODULES_GIT_RC}" == 128 && "${_SUBMODULES_GIT_ERR}" == "fatal: x" && ${#_SUBMODULES_OFF[@]} -eq 0 ]]
    [[ "${_SUBMODULES_GIT_DIR}" == "${p}/lib" ]]
  done
}

# --- submodules::check: the real git ------------------------------------------
# The argsh container of CI has no git, so these tests skip there. CI runs the
# real-git tag again on the runner, where a skip fails the step.

# hermetic_git: the real git with no user or system configuration (an empty
# global file that a test can write to), a fixed author, and none of the
# variables that point git at another repository or change how git reads a
# pathspec.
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
    GIT_LITERAL_PATHSPECS GIT_GLOB_PATHSPECS GIT_NOGLOB_PATHSPECS GIT_ICASE_PATHSPECS \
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

# make_fixture [<dir>]: PROJ, a project in a git checkout with one submodule,
# lib, at the commit that the project pins (its source repository: SRC),
# both in <dir> (default: BATS_TEST_TMPDIR). The stderr of git goes to a
# log: a host tool can print a harmless line there.
make_fixture() {
  local _root
  _root="$(cd -P "${1:-${BATS_TEST_TMPDIR}}" && pwd -P)"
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

# git lists an untracked folder as one record (--directory): a file two
# folders down still counts. --no-empty-directory: a folder with no file,
# or with ignored files only, is not listed. lib tracks the .gitignore that
# ignores *.log, and the project pins that commit. The Go twin: the two
# folder cases of TestCheckWithTheRealGit.
# bats test_tags=real-git
@test "a new file in a new folder counts, and an empty folder or a folder of ignored files does not" {
  hermetic_git
  make_fixture
  printf '*.log\n' > "${PROJ}/lib/.gitignore"
  git -C "${PROJ}/lib" add .gitignore 2>> "${GIT_LOG}"
  git -C "${PROJ}/lib" commit -q -m ignore 2>> "${GIT_LOG}"
  git -C "${PROJ}" add lib 2>> "${GIT_LOG}"
  git -C "${PROJ}" commit -q -m pin 2>> "${GIT_LOG}"
  mkdir -p "${PROJ}/lib/empty/deeper" "${PROJ}/lib/cache"
  printf 'x\n' > "${PROJ}/lib/cache/a.log"
  submodules::check "${PROJ}"
  off_is
  mkdir -p "${PROJ}/lib/new/inner"
  printf 'c: 3\n' > "${PROJ}/lib/new/inner/c.yaml"
  submodules::check "${PROJ}"
  off_is "lib|untracked files"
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
  assert_success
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
  assert_success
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
  assert_success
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
  assert_success
  refute_output --partial "? "
  submodules::check "${PROJ}"
  off_is "lib|untracked files"
  : > "${GIT_CONFIG_GLOBAL}"
  git -C "${PROJ}/lib" config status.showUntrackedFiles no
  run git -C "${PROJ}/lib" status --porcelain=v2
  assert_success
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

# A kustomization of a project in a subdirectory of its checkout can read a
# folder next to it (../lib). The check reads every submodule of the
# checkout, with paths relative to the project directory.
# bats test_tags=real-git
@test "the check reads every submodule of the checkout, with paths relative to the project directory" {
  hermetic_git
  make_fixture
  git -C "${PROJ}" -c protocol.file.allow=always submodule add -q "${SRC}" apps/lib2 2>> "${GIT_LOG}"
  git -C "${PROJ}" commit -q -m lib2
  commit_in "${PROJ}/lib" next.yaml
  commit_in "${PROJ}/apps/lib2" next2.yaml
  printf 'd: 4\n' > "${PROJ}/apps/lib2/new.yaml"
  submodules::check "${PROJ}/apps"
  off_is "lib2|not at the pinned commit, untracked files" "../lib|not at the pinned commit"
  [[ "${_SUBMODULES_OFF_PATHS[*]}" == "lib2 ../lib" ]]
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
# change. Here it sets core.fileMode=false, so that git status does not see
# a new mode of a file. Each case first shows that the setting is in force.
# bats test_tags=real-git
@test "the check ignores the git configuration of the environment" {
  hermetic_git
  make_fixture
  chmod +x "${PROJ}/lib/lib.yaml"
  run git -C "${PROJ}/lib" status --porcelain=v2
  assert_success
  assert_output --partial " lib.yaml"
  export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.fileMode GIT_CONFIG_VALUE_0=false
  run git -C "${PROJ}/lib" status --porcelain=v2
  assert_success
  assert_output ""
  submodules::check "${PROJ}"
  off_is "lib|uncommitted changes"
  unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0
  export GIT_CONFIG_PARAMETERS="'core.fileMode=false'"
  run git -C "${PROJ}/lib" status --porcelain=v2
  assert_success
  assert_output ""
  submodules::check "${PROJ}"
  off_is "lib|uncommitted changes"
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

# A tag of a gitlink makes git status skip the submodule: a clean submodule
# at another commit gives no line of a plain status of its parent. The check
# compares the HEAD of each submodule with the pin of the index, and the tag
# is a state of its own. Each case first shows that a plain status of the
# parent prints no line of the submodule.
# bats test_tags=real-git
@test "a tagged gitlink counts at the pin and at another commit, with the real git" {
  hermetic_git
  local flag tagged="a gitlink that git status skips (assume-unchanged or skip-worktree)"
  for flag in --assume-unchanged --skip-worktree; do
    rm -rf "${BATS_TEST_TMPDIR}/src" "${BATS_TEST_TMPDIR}/proj"
    make_fixture
    git -C "${PROJ}" update-index "${flag}" lib
    submodules::check "${PROJ}"
    off_is "lib|${tagged}"
    commit_in "${PROJ}/lib" next.yaml
    run git -C "${PROJ}" status --porcelain=v2 --ignore-submodules=none
    assert_success
    assert_output ""
    submodules::check "${PROJ}"
    off_is "lib|not at the pinned commit, ${tagged}"
  done
}

# bats test_tags=real-git
@test "a tagged nested gitlink counts, with the real git" {
  hermetic_git
  local flag tagged="a gitlink that git status skips (assume-unchanged or skip-worktree)"
  for flag in --assume-unchanged --skip-worktree; do
    rm -rf "${BATS_TEST_TMPDIR}/src" "${BATS_TEST_TMPDIR}/proj" "${BATS_TEST_TMPDIR}/nested"
    make_nested_fixture
    git -C "${PROJ}/lib" update-index "${flag}" nested
    commit_in "${PROJ}/lib/nested" next.yaml
    run git -C "${PROJ}/lib" status --porcelain=v2 --ignore-submodules=none
    assert_success
    assert_output ""
    submodules::check "${PROJ}"
    off_is "lib/nested|not at the pinned commit, ${tagged}"
  done
}

# bats test_tags=real-git
@test "a .git link whose target is gone fails the check, with the real git" {
  hermetic_git
  local proj
  proj="$(cd -P "${BATS_TEST_TMPDIR}" && pwd -P)/proj"
  mkdir -p "${proj}"
  ln -s "${proj}/gone" "${proj}/.git"
  submodules::check "${proj}"
  [[ "${_SUBMODULES_CHECKED}" == 1 && "${_SUBMODULES_GIT_RC}" == 128 && ${#_SUBMODULES_OFF[@]} -eq 0 ]]
  [[ "${_SUBMODULES_GIT_ERR}" == "fatal: not a git repository"* ]]
}

# conflict_fixture <other>: make_fixture, then a merge of the branch other
# into main that stops with a conflict on lib. main moves lib to a new
# commit. other moves lib to another new commit (<other> gitlink), or puts a
# file at lib (<other> file). The index then has no record of stage 0 for
# lib.
conflict_fixture() {
  local _side _wt="${BATS_TEST_TMPDIR}/other"
  make_fixture
  git -C "${PROJ}" branch other
  _side="$(git -C "${PROJ}/lib" commit-tree "HEAD^{tree}" -p HEAD -m side)"
  commit_in "${PROJ}/lib" next.yaml
  git -C "${PROJ}" add lib
  git -C "${PROJ}" commit -q -m "lib moves"
  git -C "${PROJ}" worktree add -q "${_wt}" other 2>> "${GIT_LOG}"
  if [[ "${1}" == gitlink ]]; then
    git -C "${_wt}" update-index --cacheinfo "160000,${_side},lib"
  else
    git -C "${_wt}" update-index --cacheinfo "100644,$(git -C "${_wt}" hash-object -w kustomization.yaml),lib"
  fi
  git -C "${_wt}" commit -q -m "other side"
  run git -C "${PROJ}" merge -q --no-edit other
  assert_failure 1
  run git -C "${PROJ}" ls-files --stage -- lib
  assert_success
  assert_output --partial "160000 "
  refute_output --partial $' 0\tlib'
}

# A merge conflict of a gitlink leaves records of stages 1 to 3 only in the
# index, also against a file: there is no pinned commit.
# bats test_tags=real-git
@test "a conflicted gitlink against a gitlink is not at the pinned commit, with the real git" {
  hermetic_git
  conflict_fixture gitlink
  submodules::check "${PROJ}"
  off_is "lib|not at the pinned commit"
}

# bats test_tags=real-git
@test "a conflicted gitlink against a file is not at the pinned commit, with the real git" {
  hermetic_git
  conflict_fixture file
  submodules::check "${PROJ}"
  off_is "lib|not at the pinned commit"
}

# An untracked .gitignore file with the line * leaves out itself and each
# untracked file of its folder from ls-files --others: at the top of the
# submodule and in a folder. Each case first shows that the file hides
# itself from that call.
# bats test_tags=real-git
@test "an untracked .gitignore file that leaves out itself counts, with the real git" {
  hermetic_git
  local dir
  for dir in "" sub/; do
    rm -rf "${BATS_TEST_TMPDIR}/src" "${BATS_TEST_TMPDIR}/proj"
    make_fixture
    mkdir -p "${PROJ}/lib/${dir}"
    printf '*\n' > "${PROJ}/lib/${dir}.gitignore"
    printf 'c: 3\n' > "${PROJ}/lib/${dir}new.yaml"
    run git -C "${PROJ}/lib" ls-files --others --exclude-per-directory=.gitignore
    assert_success
    assert_output ""
    submodules::check "${PROJ}"
    off_is "lib|untracked files"
  done
}

# GIT_LITERAL_PATHSPECS=1 in the environment of the caller makes the
# pathspec ':(glob)**/.gitignore' a literal path: the call that lists the
# untracked .gitignore files finds none, and a .gitignore file that leaves
# out itself and a manifest would hide both. The check runs git without it.
# Each case first shows that the variable is in force: both ls-files
# --others calls print nothing.
# bats test_tags=real-git
@test "an untracked .gitignore file counts with the pathspec variables of the caller, with the real git" {
  hermetic_git
  local dir
  for dir in "" sub/; do
    unset GIT_LITERAL_PATHSPECS
    rm -rf "${BATS_TEST_TMPDIR}/src" "${BATS_TEST_TMPDIR}/proj"
    make_fixture
    mkdir -p "${PROJ}/lib/${dir}"
    printf '*\n' > "${PROJ}/lib/${dir}.gitignore"
    printf 'c: 3\n' > "${PROJ}/lib/${dir}new.yaml"
    run git -C "${PROJ}/lib" ls-files --others -- ':(glob)**/.gitignore'
    assert_success
    assert_output "${dir}.gitignore"
    export GIT_LITERAL_PATHSPECS=1
    run git -C "${PROJ}/lib" ls-files --others --exclude-per-directory=.gitignore
    assert_success
    assert_output ""
    run git -C "${PROJ}/lib" ls-files --others -- ':(glob)**/.gitignore'
    assert_success
    assert_output ""
    submodules::check "${PROJ}"
    off_is "lib|untracked files"
  done
}

# The folder of the domain can be in another checkout (PATH_CLUSTERS points
# there, for example in a run from a clean worktree). The check reads that
# checkout too, with paths relative to the project directory.
# bats test_tags=real-git
@test "the check reads the checkout of another directory, with the real git" {
  hermetic_git
  local other
  mkdir -p "${BATS_TEST_TMPDIR}/b"
  make_fixture "${BATS_TEST_TMPDIR}/b"
  other="${PROJ}"
  make_fixture
  commit_in "${other}/lib" next.yaml
  mkdir -p "${other}/clusters/a"
  submodules::check "${PROJ}"
  off_is
  submodules::check "${PROJ}" "${other}/clusters/a"
  off_is "../b/proj/lib|not at the pinned commit"
  [[ "${_SUBMODULES_TOPS[*]}" == "${other}" ]]
}

# A path in an initialised submodule of another checkout: the pin of the
# submodule is in the index of that other checkout. The check reads the
# outermost checkout that holds the path, also for a path in a submodule of
# a submodule: a read of the submodule alone finds nothing.
# bats test_tags=real-git
@test "the check reads the outermost checkout that holds a path in a submodule, with the real git" {
  hermetic_git
  local other
  mkdir -p "${BATS_TEST_TMPDIR}/b"
  make_fixture "${BATS_TEST_TMPDIR}/b"
  other="${PROJ}"
  make_fixture
  mkdir -p "${other}/lib/app"
  submodules::check "${PROJ}" "${other}/lib/app"
  off_is
  commit_in "${other}/lib" next.yaml
  submodules::check "${PROJ}" "${other}/lib/app"
  off_is "../b/proj/lib|not at the pinned commit"
  [[ "${_SUBMODULES_TOPS[*]}" == "${other}" ]]
  submodules::check "${PROJ}" "${other}/lib/lib.yaml"
  off_is "../b/proj/lib|not at the pinned commit"
  [[ "${_SUBMODULES_TOPS[*]}" == "${other}" ]]
}

# bats test_tags=real-git
@test "the check reads the outermost checkout that holds a path in a nested submodule, with the real git" {
  hermetic_git
  local other
  make_nested_fixture
  other="${PROJ}"
  mkdir -p "${BATS_TEST_TMPDIR}/m" "${other}/lib/nested/app"
  make_fixture "${BATS_TEST_TMPDIR}/m"
  submodules::check "${PROJ}" "${other}/lib/nested/app"
  off_is
  commit_in "${other}/lib/nested" next.yaml
  submodules::check "${PROJ}" "${other}/lib/nested/app"
  off_is "../../proj/lib/nested|not at the pinned commit"
  [[ "${_SUBMODULES_TOPS[*]}" == "${other}" ]]
}

# A project in an initialised submodule: the first .git entry up from the
# project is the one of that submodule. The check reads the submodules of
# the project from there (here a nested submodule that moved), but not the
# pin of the project, nor its own untracked file: the checkout of the
# project is the source of the run, as its HEAD is, and a commit in the
# project comes before its parent records it. When the run also reads the
# checkout that holds the project (the folder of the domain is there), the
# check reads that checkout too, and skips the gitlink of the project in
# it, so the result is the same.
# bats test_tags=real-git
@test "the check reads the parent checkout of a project in a submodule, with the real git" {
  hermetic_git
  make_nested_fixture
  commit_in "${PROJ}/lib/nested" next.yaml
  printf 'c: 3\n' > "${PROJ}/lib/new.yaml"
  submodules::check "${PROJ}/lib"
  off_is "nested|not at the pinned commit"
  [[ "${_SUBMODULES_TOPS[*]}" == "${PROJ}/lib" ]]
  submodules::check "${PROJ}/lib" "${PROJ}"
  off_is "nested|not at the pinned commit"
  [[ "${_SUBMODULES_TOPS[*]}" == "${PROJ}/lib" ]]
}

# make_outer_fixture <depth>: OUTER, a checkout with two initialised
# submodules at their pins: sibling, and the project. Depth 1 puts the
# project at OUTER/proj (PROJ); depth 2 puts it at OUTER/mid/proj, a
# submodule of the submodule mid.
make_outer_fixture() {
  local _root
  _root="$(cd -P "${BATS_TEST_TMPDIR}" && pwd -P)"
  GIT_LOG="${BATS_TEST_TMPDIR}/git-setup.log" OUTER="${_root}/outer" PROJ="${_root}/outer/proj"
  make_repo "${_root}/proj-src" kustomization.yaml
  make_repo "${_root}/sibling-src" sibling.yaml
  make_repo "${OUTER}" README.md
  if [[ "${1}" == 2 ]]; then
    make_repo "${_root}/mid-src" mid.yaml
    git -C "${_root}/mid-src" -c protocol.file.allow=always submodule add -q "${_root}/proj-src" proj 2>> "${GIT_LOG}"
    git -C "${_root}/mid-src" commit -q -m proj 2>> "${GIT_LOG}"
    git -C "${OUTER}" -c protocol.file.allow=always submodule add -q "${_root}/mid-src" mid 2>> "${GIT_LOG}"
    PROJ="${OUTER}/mid/proj"
  else
    git -C "${OUTER}" -c protocol.file.allow=always submodule add -q "${_root}/proj-src" proj 2>> "${GIT_LOG}"
  fi
  git -C "${OUTER}" -c protocol.file.allow=always submodule add -q "${_root}/sibling-src" sibling 2>> "${GIT_LOG}"
  git -C "${OUTER}" commit -q -m submodules 2>> "${GIT_LOG}"
  git -C "${OUTER}" -c protocol.file.allow=always submodule update --init --recursive -q 2>> "${GIT_LOG}"
}

# outer_check_skips_the_project <depth> <sibling-path>: the project is a
# submodule of OUTER (make_outer_fixture <depth>), at a commit that OUTER
# does not pin (at depth 2 the submodule mid that holds it is moved too),
# and the run reads the submodule sibling of OUTER. The way up from sibling
# reads OUTER, which holds the project: the check skips the gitlink of the
# project and of mid there, as it does when the run reads the project
# alone, so nothing is off. When sibling moves, the check names it (its
# path relative to the project: <sibling-path>).
outer_check_skips_the_project() {
  hermetic_git
  make_outer_fixture "${1}"
  commit_in "${PROJ}" next.yaml
  [[ "${1}" != 2 ]] || commit_in "${OUTER}/mid" next.yaml
  submodules::check "${PROJ}" "${OUTER}/sibling"
  off_is
  [[ "${#_SUBMODULES_TOPS[@]}" -eq 0 ]]
  commit_in "${OUTER}/sibling" next.yaml
  submodules::check "${PROJ}" "${OUTER}/sibling"
  off_is "${2}|not at the pinned commit"
  [[ "${_SUBMODULES_TOPS[*]}" == "${OUTER}" ]]
}

# The Go twin is
# TestCheckSkipsThePinOfTheProjectInAnOuterCheckoutWithTheRealGit.
# bats test_tags=real-git
@test "the check skips the pin of a project that is a submodule of an outer checkout, with the real git" {
  outer_check_skips_the_project 1 ../sibling
}

# bats test_tags=real-git
@test "the check skips the pin of a project that is a submodule of a submodule of an outer checkout, with the real git" {
  outer_check_skips_the_project 2 ../../sibling
}

# untracked_hidden_by <setter>: make_fixture, an excludes file EXCLUDES that
# leaves out *.yaml, and a new file lib/new.yaml; then <setter>, a function
# that puts EXCLUDES in force in one way. A plain status of lib must print
# no line (the setting is in force), and the check must count the file: it
# reads the .gitignore files only.
untracked_hidden_by() {
  hermetic_git
  make_fixture
  EXCLUDES="${BATS_TEST_TMPDIR}/excludes"
  printf '*.yaml\n' > "${EXCLUDES}"
  printf 'c: 3\n' > "${PROJ}/lib/new.yaml"
  "${1}"
  run git -C "${PROJ}/lib" status --porcelain=v2
  assert_success
  assert_output ""
  submodules::check "${PROJ}"
  off_is "lib|untracked files"
}

excludes_in_global() {
  printf '[core]\n\texcludesFile = %s\n' "${EXCLUDES}" > "${GIT_CONFIG_GLOBAL}"
}

excludes_in_system() {
  printf '[core]\n\texcludesFile = %s\n' "${EXCLUDES}" > "${BATS_TEST_TMPDIR}/gitconfig-system"
  unset GIT_CONFIG_NOSYSTEM
  export GIT_CONFIG_SYSTEM="${BATS_TEST_TMPDIR}/gitconfig-system"
}

excludes_in_home() {
  printf '[core]\n\texcludesFile = %s\n' "${EXCLUDES}" > "${HOME}/.gitconfig"
  unset GIT_CONFIG_GLOBAL
}

excludes_of_the_user() {
  mkdir -p "${XDG_CONFIG_HOME}/git"
  printf '*.yaml\n' > "${XDG_CONFIG_HOME}/git/ignore"
}

excludes_of_the_submodule() {
  git -C "${PROJ}/lib" config core.excludesFile "${EXCLUDES}"
}

info_exclude_of_the_submodule() {
  local _p
  _p="$(git -C "${PROJ}/lib" rev-parse --git-path info/exclude)"
  [[ "${_p}" == /* ]] || _p="${PROJ}/lib/${_p}"
  mkdir -p "$(dirname "${_p}")"
  printf '*.yaml\n' > "${_p}"
}

# bats test_tags=real-git
@test "an untracked file that core.excludesFile of GIT_CONFIG_GLOBAL hides counts" {
  untracked_hidden_by excludes_in_global
}

# bats test_tags=real-git
@test "an untracked file that core.excludesFile of GIT_CONFIG_SYSTEM hides counts" {
  untracked_hidden_by excludes_in_system
}

# bats test_tags=real-git
@test "an untracked file that core.excludesFile of the .gitconfig of HOME hides counts" {
  untracked_hidden_by excludes_in_home
}

# bats test_tags=real-git
@test "an untracked file that the default excludes file of the user hides counts" {
  untracked_hidden_by excludes_of_the_user
}

# bats test_tags=real-git
@test "an untracked file that core.excludesFile of the submodule hides counts" {
  untracked_hidden_by excludes_of_the_submodule
}

# bats test_tags=real-git
@test "an untracked file that info/exclude of the submodule hides counts" {
  untracked_hidden_by info_exclude_of_the_submodule
}

# replace_head <dir>: replaces the HEAD commit of <dir> with a commit of its
# index, so that a staged change looks committed to git status.
replace_head() {
  local _tree _commit _head
  _tree="$(git -C "${1}" write-tree)"
  _commit="$(git -C "${1}" commit-tree "${_tree}" -p HEAD -m replacement)"
  _head="$(git -C "${1}" rev-parse HEAD)"
  git -C "${1}" replace "${_head}" "${_commit}"
}

# A replace ref hides a change from git status. The check runs git with
# GIT_NO_REPLACE_OBJECTS=1. The case first shows that a plain status prints
# no line.
# bats test_tags=real-git
@test "a staged change in a submodule that a replace ref hides counts" {
  hermetic_git
  make_fixture
  printf 'a: 2\n' > "${PROJ}/lib/lib.yaml"
  git -C "${PROJ}/lib" add lib.yaml
  replace_head "${PROJ}/lib"
  run git -C "${PROJ}/lib" status --porcelain=v2
  assert_success
  assert_output ""
  submodules::check "${PROJ}"
  off_is "lib|uncommitted changes"
}

# bats test_tags=real-git
@test "a staged gitlink of the project that a replace ref hides counts" {
  hermetic_git
  make_fixture
  commit_in "${PROJ}/lib" next.yaml
  git -C "${PROJ}" add lib
  replace_head "${PROJ}"
  run git -C "${PROJ}" status --porcelain=v2 --ignore-submodules=dirty
  assert_success
  assert_output ""
  submodules::check "${PROJ}"
  off_is "lib|not at the pinned commit"
}

# A checkout whose git is not found is a failed check, also with no
# .gitmodules file: the index, not .gitmodules, lists the gitlinks.
# bats test_tags=real-git
@test "a git that is not found fails the check of a checkout with no .gitmodules file" {
  hermetic_git
  make_fixture
  git -C "${PROJ}" rm -q .gitmodules
  git -C "${PROJ}" commit -q -m "no gitmodules"
  no_git
  PATH="${NOGIT}" submodules::check "${PROJ}"
  [[ "${_SUBMODULES_CHECKED}" == 1 && "${_SUBMODULES_GIT_RC}" == 127 && -z "${_SUBMODULES_GIT_ERR}" ]]
  [[ "${_SUBMODULES_DIR}" == "${PROJ}" && ${#_SUBMODULES_OFF[@]} -eq 0 ]]
}

# --- bootstrap::_check_submodules ---------------------------------------------

# stub_check <checked> <git-rc> <git-err> <item>...: a submodules::check that
# sets these results ("<path><TAB><states>" items, the project _STUB_DIR or
# /p, the directory of the failed git call _STUB_GIT_DIR or none, and the
# tops of the checkouts: the array _STUB_TOPS, or /p when there are items)
# and runs nothing. It writes its arguments to CHECK_ARGS, one on each line.
stub_check() {
  _STUB_CHECKED="${1}" _STUB_RC="${2}" _STUB_ERR="${3}"
  shift 3
  _STUB_OFF=("$@")
  CHECK_ARGS="${BATS_TEST_TMPDIR}/check.args"
  submodules::check() {
    local _o
    printf '%s\n' "$@" > "${CHECK_ARGS}"
    _SUBMODULES_CHECKED="${_STUB_CHECKED}" _SUBMODULES_GIT_RC="${_STUB_RC}" _SUBMODULES_GIT_ERR="${_STUB_ERR}"
    _SUBMODULES_GIT_DIR="${_STUB_GIT_DIR-}"
    _SUBMODULES_DIR="${_STUB_DIR:-/p}" _SUBMODULES_OFF=("${_STUB_OFF[@]+"${_STUB_OFF[@]}"}") _SUBMODULES_OFF_PATHS=()
    _SUBMODULES_TOPS=()
    (( ${#_STUB_OFF[@]} == 0 )) || _SUBMODULES_TOPS=("${_STUB_TOPS[@]-/p}")
    for _o in "${_STUB_OFF[@]+"${_STUB_OFF[@]}"}"; do _SUBMODULES_OFF_PATHS+=("${_o%%$'\t'*}"); done
  }
}

# The lines after the list of the submodules, when lo stops: one command
# for the top of each checkout that holds a submodule that is off, what
# that command resets with the route that keeps such a change, and the
# step for a staged gitlink.
@test "bootstrap::_check_submodules stops a cluster that is not a kind cluster" {
  stub_check 1 0 "" "lib"$'\t'"not at the pinned commit" "apps/lib2"$'\t'"uncommitted changes, untracked files"
  run bootstrap::_check_submodules kubeone "" /c/d
  assert_failure 1
  assert_output "[error] bootstrap: submodule lib: not at the pinned commit
[error] bootstrap: submodule apps/lib2: uncommitted changes, untracked files
[error] bootstrap: to check out the pinned commits, run: git -C '/p' submodule update --init --recursive
[error] bootstrap: this command also resets each submodule that you moved on purpose. To keep such a move, run lo from a new worktree of the project instead: git worktree add <dir>, then git -C <dir> submodule update --init --recursive
[error] bootstrap: for a staged gitlink, first run git restore --staged <path> in the repository that holds the gitlink
[error] bootstrap: 2 submodule(s) of the project are not at the commit that the project pins, or have changes, so lo stops before the render. To render them as they are on disk, pass --allow-unpinned-submodules"
}

# A top with a quote or a control character: the command quotes it for a
# POSIX shell, with each control character as ?.
@test "bootstrap::_check_submodules prints one command for the top of each checkout" {
  local -a _STUB_TOPS=(/p "/o/it's"$'\n'"x")
  stub_check 1 0 "" "lib"$'\t'"not at the pinned commit" "../o/lib"$'\t'"untracked files"
  run bootstrap::_check_submodules kubeone "" /c/d
  assert_failure 1
  assert_line --index 2 "[error] bootstrap: to check out the pinned commits, run: git -C '/p' submodule update --init --recursive"
  assert_line --index 3 "[error] bootstrap: to check out the pinned commits, run: git -C '/o/it'\\''s?x' submodule update --init --recursive"
  assert_line --index 4 --partial "[error] bootstrap: this command also resets each submodule"
  [[ "${#lines[@]}" -eq 7 ]]
}

# The check reads the checkout of the project directory (PATH_BASE) and the
# checkout of each path that the caller gives: the folder of the domain (as
# given, then its physical path as the system opens it, when it is on
# disk), then the inputs of each entry (its folder, then its valueFiles as
# the system opens them; a value file that is not on disk adds nothing).
@test "bootstrap::_check_submodules checks the project directory, the folder of the domain and the inputs of each entry" {
  local PATH_BASE=/base d="${BATS_TEST_TMPDIR}/d" e
  mkdir -p "${d}/one" "${d}/two" "${d}/dom"
  printf 'a: 1\n' > "${d}/a.yaml"
  printf 'b: 2\n' > "${d}/b.yaml"
  e="$(cd -P "${d}" && pwd -P)"
  stub_check 1 0 ""
  bootstrap::_check_submodules kubeone "" "/c/a b" ./one "${d}/one" "" ./two "${d}/two" "${d}/a.yaml"$'\n/v/gone.yaml\n'"${d}/b.yaml"
  run cat "${CHECK_ARGS}"
  assert_output "/base
/c/a b
${e}/one
${e}/two
${e}/a.yaml
${e}/b.yaml"
  bootstrap::_check_submodules kubeone "" /c/d
  run cat "${CHECK_ARGS}"
  assert_output "/base
/c/d"
  bootstrap::_check_submodules kubeone "" "${d}/dom"
  run cat "${CHECK_ARGS}"
  assert_output "/base
${d}/dom
${e}/dom"
}

# The walk follows the references of the kustomizations of an entry (the
# folders of resources open new roots, anywhere), its plugin configs (a
# ChartRenderer with a local chart, its valueFiles and the file://
# dependencies of the chart), the files that kustomize loads with the
# loader of the root (the path of a patch, the files and envs of a
# generator), the chart home of helmCharts with the folder of each chart,
# the target of each link in it and its valuesFile, the files of the entry
# folder that lo reads itself, and the valueFiles that its chart.yaml lists
# (both cleaned first, then as the system opens the folder; the Go twin:
# entryInputs). A file of the entry folder that chart.yaml also lists is in
# both. A URL and a path that is not on disk add nothing.
@test "bootstrap::_check_submodules checks each path that the kustomizations of an entry reach" {
  local PATH_BASE=/base d="${BATS_TEST_TMPDIR}/w" r
  mkdir -p "${d}/p/app" "${d}/p/base" "${d}/q/vendor/lib" "${d}/q/chart" "${d}/q/dep" "${d}/p/charts/x"
  r="$(cd -P "${d}" && pwd -P)"
  printf '%s\n' 'resources:' '- ../base' '- svc.yaml' '- https://example.com/remote' '- gone' 'generators:' '- chart.yaml' \
    'patches:' '- path: patch.yaml' 'configMapGenerator:' '- name: c' '  files:' '  - k=cfg.txt' '  envs:' '  - app.env' \
    'helmGlobals:' '  chartHome: ../charts' 'helmCharts:' '- name: x' '  valuesFile: hv.yaml' > "${d}/p/app/kustomization.yaml"
  printf 'resources:\n- ../../q/vendor/lib\n' > "${d}/p/base/kustomization.yaml"
  printf 'kind: ConfigMap\n' > "${d}/p/app/svc.yaml"
  printf 'kind: ChartRenderer\nchart: ../../q/chart\nvalueFiles:\n- values.extra.yaml\n- /abs/v.yaml\n- https://example.com/v.yaml\n' \
    > "${d}/p/app/chart.yaml"
  printf 'a: 1\n' > "${d}/p/app/values.extra.yaml"
  printf 'dependencies:\n- name: dep\n  repository: file://../dep\n- name: remote\n  repository: https://example.com/charts\n' \
    > "${d}/q/chart/Chart.yaml"
  printf 'a: 1\n' > "${d}/p/app/patch.yaml"
  printf 'a: 1\n' > "${d}/p/app/cfg.txt"
  printf 'A=1\n' > "${d}/p/app/app.env"
  printf 'a: 1\n' > "${d}/p/app/hv.yaml"
  printf 'apiVersion: v2\nname: x\nversion: 1.0.0\n' > "${d}/p/charts/x/Chart.yaml"
  ln -s "${d}/q/dep" "${d}/p/charts/x/dep"
  stub_check 1 0 ""
  bootstrap::_check_submodules kubeone "" /c/d ./app "${r}/p/app" /v/a.yaml
  run cat "${CHECK_ARGS}"
  assert_output "/base
/c/d
${r}/p/app
${r}/p/base
${r}/q/vendor/lib
${r}/p/app/svc.yaml
${r}/p/app/chart.yaml
${r}/q/chart
${r}/q/dep
${r}/p/app/values.extra.yaml
${r}/p/app/patch.yaml
${r}/p/app/cfg.txt
${r}/p/app/app.env
${r}/p/charts
${r}/p/charts/x
${r}/q/dep
${r}/p/app/hv.yaml
${r}/p/app/chart.yaml
${r}/p/app/values.yaml
${r}/p/app/values.extra.yaml
${r}/p/app/values.extra.yaml
${r}/p/app/chart.yaml
${r}/p/app/values.yaml
${r}/p/app/values.extra.yaml
${r}/p/app/values.extra.yaml"
}

# A file of an entry that the walk cannot parse stops the run as a failed
# git does: lo does not pass what it could not read. The check does not run.
@test "bootstrap::_check_submodules stops when the walk cannot parse a file of an entry, and a kind cluster or the flag only warns" {
  local d="${BATS_TEST_TMPDIR}/d" e why
  mkdir -p "${d}/app"
  e="$(cd -P "${d}" && pwd -P)"
  stub_check 1 0 ""
  printf 'resources:\n  a: b\n' > "${d}/app/kustomization.yaml"
  why="the entry './app' reads '${e}/app/kustomization.yaml', and lo cannot parse its field resources"
  run bootstrap::_check_submodules kubeone "" /c/d ./app "${d}/app" ""
  assert_failure 1
  assert_output "[error] bootstrap: lo cannot check the submodules (${why}), so it stops before the render. To render them as they are on disk, pass --allow-unpinned-submodules"
  [[ ! -e "${CHECK_ARGS}" ]]
  run bootstrap::_check_submodules lo "" /c/d ./app "${d}/app" ""
  assert_success
  assert_output "[warn] bootstrap: lo cannot check the submodules (${why})"
  local bootstrap_allow_unpinned=1
  run bootstrap::_check_submodules kubeone "" /c/d ./app "${d}/app" ""
  assert_success
  assert_output "[warn] bootstrap: lo cannot check the submodules (${why})"
  bootstrap_allow_unpinned=0
  printf 'resources: [\n' > "${d}/app/kustomization.yaml"
  run bootstrap::_check_submodules kubeone "" /c/d ./app "${d}/app" ""
  assert_failure 1
  assert_output --partial "(the entry './app' reads '${e}/app/kustomization.yaml', and lo cannot parse it), so it stops"
  [[ ! -e "${CHECK_ARGS}" ]]
}

@test "bootstrap::_check_submodules warns with --allow-unpinned-submodules" {
  stub_check 1 0 "" "lib"$'\t'"not at the pinned commit"
  local bootstrap_allow_unpinned=1
  run bootstrap::_check_submodules kubeone "" /c/d
  assert_success
  assert_output "[warn] bootstrap: submodule lib: not at the pinned commit
[warn] bootstrap: lo renders these submodules as they are on disk (--allow-unpinned-submodules)"
}

@test "bootstrap::_check_submodules warns on a kind cluster, with or without the flag" {
  stub_check 1 0 "" "lib"$'\t'"untracked files"
  local want="[warn] bootstrap: submodule lib: untracked files
[warn] bootstrap: lo renders these submodules as they are on disk (a kind cluster)"
  run bootstrap::_check_submodules lo "" /c/d
  assert_success
  assert_output "${want}"
  local bootstrap_allow_unpinned=1
  run bootstrap::_check_submodules lo "" /c/d
  assert_success
  assert_output "${want}"
}

# The text names the directory where the git call ran: the top of a
# checkout or of a submodule.
@test "bootstrap::_check_submodules stops on a failed git, and a kind cluster or the flag only warns" {
  local _STUB_GIT_DIR=/o/lib
  local why="git exited 128 in '/o/lib': fatal: bad config line 1 in file .git/config"
  stub_check 1 128 "fatal: bad config line 1 in file .git/config"
  run bootstrap::_check_submodules kubeone "" /c/d
  assert_failure 1
  assert_output "[error] bootstrap: lo cannot check the submodules (${why}), so it stops before the render. To render them as they are on disk, pass --allow-unpinned-submodules"
  run bootstrap::_check_submodules lo "" /c/d
  assert_success
  assert_output "[warn] bootstrap: lo cannot check the submodules (${why})"
  local bootstrap_allow_unpinned=1
  run bootstrap::_check_submodules kubeone "" /c/d
  assert_success
  assert_output "[warn] bootstrap: lo cannot check the submodules (${why})"
  stub_check 1 127 ""
  bootstrap_allow_unpinned=0
  run bootstrap::_check_submodules kubeone "" /c/d
  assert_failure 1
  assert_output --partial "(git exited 127 in '/o/lib'), so it stops"
}

@test "bootstrap::_check_submodules prints nothing when nothing is off" {
  stub_check 1 0 ""
  run bootstrap::_check_submodules kubeone "" /c/d
  assert_success
  assert_output ""
}

# A project with no .git entry has no pins: one [warn] line on a cluster
# that is not a kind cluster, and none on a kind cluster.
@test "bootstrap::_check_submodules warns once for a project outside a git checkout" {
  stub_check 0 0 ""
  run bootstrap::_check_submodules kubeone "" /c/d
  assert_success
  assert_output "[warn] bootstrap: the project is not in a git checkout, so lo has no submodule pins to check"
  run bootstrap::_check_submodules lo "" /c/d
  assert_success
  assert_output ""
}

# The apply checks again after the preflight. For the state that the
# preflight found, it prints no line again; for another state, it prints the
# lines of that state, and a cluster that is not a kind cluster stops.
@test "bootstrap::_check_submodules prints no line again for the state that the preflight found" {
  local seen bootstrap_allow_unpinned=1
  stub_check 1 0 "" "lib"$'\t'"not at the pinned commit"
  bootstrap::_check_submodules kubeone "" /c/d > /dev/null 2>&1
  seen="${_BS_SUBMODULES_STATE}"
  [[ -n "${seen}" ]]
  run bootstrap::_check_submodules kubeone "${seen}" /c/d
  assert_success
  assert_output ""
  stub_check 1 0 "" "lib"$'\t'"not at the pinned commit, uncommitted changes"
  run bootstrap::_check_submodules kubeone "${seen}" /c/d
  assert_success
  assert_line --index 0 "[warn] bootstrap: submodule lib: not at the pinned commit, uncommitted changes"
  bootstrap_allow_unpinned=0
  run bootstrap::_check_submodules kubeone "${seen}" /c/d
  assert_failure 1
  assert_line --index 0 "[error] bootstrap: submodule lib: not at the pinned commit, uncommitted changes"
}

# The decision always runs: the state holds the folder of the domain, the
# kind of cluster, the flag and the paths that the run reads, so a check
# that differs from the preflight in one of them prints its lines and
# decides again. Only the same state prints no line again.
@test "bootstrap::_check_submodules decides again when the kind, the flag or the folder of the domain differs from the preflight" {
  local seen bootstrap_allow_unpinned=0
  stub_check 1 0 "" "lib"$'\t'"not at the pinned commit"
  bootstrap::_check_submodules lo "" /c/d > /dev/null 2>&1
  seen="${_BS_SUBMODULES_STATE}"
  run bootstrap::_check_submodules kubeone "${seen}" /c/d
  assert_failure 1
  assert_line --index 0 "[error] bootstrap: submodule lib: not at the pinned commit"
  bootstrap_allow_unpinned=1
  bootstrap::_check_submodules kubeone "" /c/d > /dev/null 2>&1
  seen="${_BS_SUBMODULES_STATE}"
  bootstrap_allow_unpinned=0
  run bootstrap::_check_submodules kubeone "${seen}" /c/d
  assert_failure 1
  assert_line --index 0 "[error] bootstrap: submodule lib: not at the pinned commit"
  bootstrap_allow_unpinned=1
  run bootstrap::_check_submodules kubeone "${seen}" /c/e
  assert_success
  assert_line --index 0 "[warn] bootstrap: submodule lib: not at the pinned commit"
  run bootstrap::_check_submodules kubeone "${seen}" /c/d
  assert_success
  assert_output ""
}

# state_of <checked> <git-rc> <git-err> <item>...: appends the state that
# bootstrap::_check_submodules gives for these results to STATES.
state_of() {
  stub_check "$@"
  bootstrap::_check_submodules lo "" /c/d > /dev/null 2>&1
  STATES+=("${_BS_SUBMODULES_STATE}")
}

@test "bootstrap::_check_submodules gives a state that differs in each field" {
  local i j
  STATES=()
  state_of 1 0 ""
  state_of 0 0 ""
  state_of 1 1 ""
  state_of 1 1 "x"
  _STUB_DIR=/q state_of 1 0 ""
  _STUB_GIT_DIR=/q state_of 1 1 "x"
  state_of 1 0 "" "lib"$'\t'"not at the pinned commit"
  state_of 1 0 "" "lib"$'\t'"untracked files"
  state_of 1 0 "" "lib2"$'\t'"not at the pinned commit"
  state_of 1 0 "" "lib"$'\t'"not at the pinned commit" "lib2"$'\t'"untracked files"
  state_of 1 0 "" "lib"$'\t'"not at the pinned commit lib2"
  _STUB_TOPS=(/q)
  state_of 1 0 "" "lib"$'\t'"not at the pinned commit"
  _STUB_TOPS=(/p /q)
  state_of 1 0 "" "lib"$'\t'"not at the pinned commit"
  unset _STUB_TOPS
  # The same result with another kind of cluster, the flag, another folder
  # of the domain, or another path that the run reads.
  stub_check 1 0 ""
  bootstrap::_check_submodules kubeone "" /c/d > /dev/null 2>&1
  STATES+=("${_BS_SUBMODULES_STATE}")
  local bootstrap_allow_unpinned=1
  bootstrap::_check_submodules lo "" /c/d > /dev/null 2>&1
  STATES+=("${_BS_SUBMODULES_STATE}")
  bootstrap_allow_unpinned=0
  bootstrap::_check_submodules lo "" /c/e > /dev/null 2>&1
  STATES+=("${_BS_SUBMODULES_STATE}")
  mkdir -p "${BATS_TEST_TMPDIR}/one"
  bootstrap::_check_submodules lo "" /c/d ./one "${BATS_TEST_TMPDIR}/one" "" > /dev/null 2>&1
  STATES+=("${_BS_SUBMODULES_STATE}")
  # A walk that cannot parse a file of an entry: the state names the
  # reason, and the check does not run.
  mkdir -p "${BATS_TEST_TMPDIR}/bad"
  printf 'resources:\n  a: b\n' > "${BATS_TEST_TMPDIR}/bad/kustomization.yaml"
  stub_check 1 0 ""
  bootstrap::_check_submodules lo "" /c/d ./bad "${BATS_TEST_TMPDIR}/bad" "" > /dev/null 2>&1
  [[ "${_BS_SUBMODULES_STATE}" == *" unread "* ]]
  STATES+=("${_BS_SUBMODULES_STATE}")
  for (( i = 0; i < ${#STATES[@]}; i++ )); do
    [[ -n "${STATES[i]}" ]] || { echo "state ${i} is empty"; return 1; }
    for (( j = i + 1; j < ${#STATES[@]}; j++ )); do
      [[ "${STATES[i]}" != "${STATES[j]}" ]] || { echo "states ${i} and ${j} are the same: ${STATES[i]}"; return 1; }
    done
  done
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
  local _STUB_GIT_DIR=/p
  run build::_warn_submodules
  assert_success
  assert_output "[warn] lo build: lo cannot check the submodules (git exited 128 in '/p': fatal: not a git repository)"
  stub_check 1 128 ""
  run build::_warn_submodules
  assert_success
  assert_output "[warn] lo build: lo cannot check the submodules (git exited 128 in '/p')"
  stub_check 1 0 ""
  run build::_warn_submodules
  assert_success
  assert_output ""
}

# The check reads the checkout of the project directory (PATH_BASE) and the
# checkout of each directory that the caller gives (the folder of the
# domain).
@test "build::_warn_submodules checks the project directory and each directory that it gets" {
  local PATH_BASE=/base
  stub_check 1 0 ""
  build::_warn_submodules "/c/a b"
  run cat "${CHECK_ARGS}"
  assert_output "/base
/c/a b"
}
