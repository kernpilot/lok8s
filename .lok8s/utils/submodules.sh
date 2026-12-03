# shellcheck shell=bash
# submodules.sh: the check of the git submodules of a project (the Go twin:
# internal/submodules).
#
# A render reads the working tree of a submodule, not the commit that the
# project records for it (its gitlink). When a submodule is at another
# commit, or has changes, a render of the project gives other manifests than
# the pinned ones, and nothing in the render shows it. `lo bootstrap` stops
# before the render when a submodule that the render reads is off (a kind
# cluster only warns: bootstrap::_check_submodules), and `lo build` warns
# (build::_warn_submodules).
#
# submodules::check finds the git checkout of the project without git: the
# first directory up from the project directory that has a .git entry (a
# directory, or the file of a linked worktree or of a submodule). Without a
# .git entry there is nothing to check and git does not run. Else it reads
# each repository from the project directory down, with two calls each:
#
#   git -c core.fsmonitor=false -C <dir> --git-dir=<top>/.git --work-tree=<top> \
#       status --porcelain=v2 -z --ignore-submodules=dirty --untracked-files=normal -- .
#   git -c core.fsmonitor=false -C <dir> --git-dir=<top>/.git --work-tree=<top> \
#       ls-files --stage -v -z -- .
#
# <top> is the top of the work tree of the repository: the directory with
# the .git entry. --git-dir and --work-tree bind each call to that
# repository and that directory, so that a core.worktree setting cannot
# point git at another tree than the one that the render reads.
#
# The status call gives the submodules whose commit is not the pinned one
# (--ignore-submodules=dirty overrides each ignore setting of the git
# configuration and of .gitmodules, and leaves the changes inside a
# submodule to the call in that submodule), and the changed and untracked
# files of the repository itself. The ls-files call gives the gitlinks: the
# index tells whether there is a submodule, not .gitmodules, so a gitlink
# with no .gitmodules entry is checked by its path. With -v it also gives
# the tag of each file. git status does not compare a file that is marked
# assume-unchanged (a lowercase tag) or skip-worktree (S), so such a file
# counts as a change of its repository: an assume-unchanged file always, a
# skip-worktree file when it is on disk (a sparse checkout leaves it out).
# The check then reads each initialised submodule in the same way, with its
# own calls, so that an ignore setting inside a submodule cannot hide a
# nested submodule. --untracked-files=normal overrides
# status.showUntrackedFiles, and core.fsmonitor=false keeps git from
# starting a file system monitor hook of the repository. The calls run
# without the variables that point git at another repository or add git
# configuration (GIT_DIR and the others in submodules::_git, and each
# GIT_CONFIG_KEY_<n> and GIT_CONFIG_VALUE_<n>), and with
# GIT_OPTIONAL_LOCKS=0, so that git does not write the index.
#
# A checkout with no .gitmodules file on a host without git gets no check:
# a git that is not found there means that there is nothing that lo can
# check, not a failed check. With a .gitmodules file, a git that is not
# found is a failed check.
#
# git status -z prints each path relative to the top of the work tree, and
# git ls-files prints it relative to the directory that it runs in. For a
# project in a subdirectory of its checkout, the check removes the path of
# the project in the checkout from the status paths of the first
# repository.
#
# The check keeps the output of git in a temporary directory (mktemp -d).
# When lo cannot make one, the check fails as a failed git call does (rc
# 1). The Go twin keeps the output in memory and has no such failure.
#
# The changes of the project itself never count. A submodule that is not
# initialised (no .git entry in its directory) has nothing of its own to
# render when its directory is gone or empty, and it does not count. When
# its path holds files, the render reads them, and it counts.

# submodules::check <dir>
# Reads the state of the submodules inside the project directory <dir>.
# Sets _SUBMODULES_CHECKED (1 when git ran; 0 when there is nothing to
# check: no .git entry, or no .gitmodules file and no git), _SUBMODULES_DIR (the physical
# path of <dir>), _SUBMODULES_GIT_RC (the exit code of the first git call
# that failed, 127 when git is not found or does not start; else 0),
# _SUBMODULES_GIT_ERR (the first line of the stderr of that call, without
# control characters; none for rc 127) and two arrays, one item for each
# submodule that is not at its pinned commit or has changes, nested ones
# included (each one after the submodule that holds it, in the order of the
# paths of each repository): _SUBMODULES_OFF_PATHS (the path relative to
# <dir>, as it is on disk) and _SUBMODULES_OFF ("<path><TAB><states>", the
# path with each control character replaced by "?"). Returns 0.
submodules::check() {
  _SUBMODULES_CHECKED=0 _SUBMODULES_GIT_RC=0 _SUBMODULES_GIT_ERR="" _SUBMODULES_DIR=""
  _SUBMODULES_OFF=() _SUBMODULES_OFF_PATHS=()
  local _project _top
  # The x keeps a line feed at the end of the path (a command
  # substitution drops each one).
  _project="$(cd -P -- "${1}" 2>/dev/null && pwd -P && printf x)" || return 0
  _project="${_project%?x}"
  # The walk up: "" stands for the root directory.
  _top="${_project%/}"
  while [[ ! -e "${_top}/.git" ]]; do
    [[ -n "${_top}" ]] || return 0
    _top="${_top%/*}"
  done
  _SUBMODULES_CHECKED=1 _SUBMODULES_DIR="${_project}"
  local _SUBMODULES_TMP
  if ! _SUBMODULES_TMP="$(mktemp -d)"; then
    _SUBMODULES_GIT_RC=1 _SUBMODULES_GIT_ERR="lo cannot make a temporary directory"
    return 0
  fi
  local _strip=""
  [[ "${_top}" == "${_project%/}" ]] || _strip="${_project#"${_top}"/}/"
  # "" (the root directory) is "/" as a work tree.
  if ! submodules::_walk "${_project}" "${_top:-/}" "" "${_strip}"; then
    _SUBMODULES_OFF=() _SUBMODULES_OFF_PATHS=()
    # No .gitmodules and no git: nothing that lo can check.
    if (( _SUBMODULES_GIT_RC == 127 )) && [[ ! -e "${_top}/.gitmodules" || -d "${_top}/.gitmodules" ]]; then
      _SUBMODULES_CHECKED=0 _SUBMODULES_DIR="" _SUBMODULES_GIT_RC=0 _SUBMODULES_GIT_ERR=""
    fi
  fi
  rm -rf -- "${_SUBMODULES_TMP}"
  return 0
}

# submodules::_git <dir> <top> <arg...>
# One git call in <dir>, bound to the repository whose work tree is <top>.
# Its stdout goes to the file out of _SUBMODULES_TMP. Returns 0; or, when
# git fails, sets _SUBMODULES_GIT_RC and _SUBMODULES_GIT_ERR and returns 1.
# An exit code of 126 or 127 is a git that is not found or does not start:
# 127, and no stderr line (it is the line of env, not of git). The call
# runs without the variables that make git read another repository, an
# index or object store other than the checkout's own (a git hook exports
# some of them), or that add git configuration (GIT_CONFIG_COUNT with each
# GIT_CONFIG_KEY_<n> and GIT_CONFIG_VALUE_<n>, and GIT_CONFIG_PARAMETERS,
# the -c settings of a calling git).
submodules::_git() {
  local _dir="${1}" _top="${2}" _rc=0 _err _v
  local -a _unset=(-u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u GIT_COMMON_DIR
    -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES -u GIT_NAMESPACE
    -u GIT_CONFIG_COUNT -u GIT_CONFIG_PARAMETERS)
  for _v in "${!GIT_CONFIG_KEY_@}" "${!GIT_CONFIG_VALUE_@}"; do
    _unset+=(-u "${_v}")
  done
  shift 2
  _err="$(env "${_unset[@]}" GIT_OPTIONAL_LOCKS=0 git -c core.fsmonitor=false -C "${_dir}" \
    --git-dir="${_top%/}/.git" --work-tree="${_top}" "$@" 2>&1 >"${_SUBMODULES_TMP}/out")" || _rc=$?
  (( _rc != 0 )) || return 0
  if (( _rc == 126 || _rc == 127 )); then
    _SUBMODULES_GIT_RC=127 _SUBMODULES_GIT_ERR=""
  else
    _SUBMODULES_GIT_RC="${_rc}"
    _SUBMODULES_GIT_ERR="$(submodules::first_line "${_err}")"
  fi
  return 1
}

# submodules::_walk <dir> <top> <prefix> <strip>
# Reads the repository at <dir>, whose work tree is <top> (the Go twin:
# checker.walk): appends each submodule in it that is off to the two arrays
# of submodules::check, its path with <prefix> in front, and sets
# _SUBMODULES_OWN_M, _SUBMODULES_OWN_U and _SUBMODULES_OWN_H (1: the
# repository has a changed file, an untracked file, a file that git status
# skips). <strip> is the path of <dir> in its work tree with a "/" at the
# end ("" when <dir> is the top): the walk removes it from each status
# path. Returns 1 when a git call failed.
submodules::_walk() {
  local _dir="${1}" _top="${2}" _prefix="${3}" _strip="${4}" _own_m _own_u _own_h=0
  local _p _at _m _u _h _nco _mv _states
  local -a _rec=() _moved=() _links=()
  local -A _done=() _is_moved=()
  submodules::_git "${_dir}" "${_top}" status --porcelain=v2 -z --ignore-submodules=dirty --untracked-files=normal -- . || return 1
  mapfile -d '' -t _rec < "${_SUBMODULES_TMP}/out"
  submodules::parse_status "${_rec[@]+"${_rec[@]}"}"
  for _p in "${_SUBMODULES_PS_MOVED[@]+"${_SUBMODULES_PS_MOVED[@]}"}"; do
    _moved+=("${_p#"${_strip}"}")
  done
  _own_m="${_SUBMODULES_PS_M}" _own_u="${_SUBMODULES_PS_U}"
  submodules::_git "${_dir}" "${_top}" ls-files --stage -v -z -- . || return 1
  _rec=()
  mapfile -d '' -t _rec < "${_SUBMODULES_TMP}/out"
  submodules::parse_index "${_rec[@]+"${_rec[@]}"}"
  _links=("${_SUBMODULES_PI_LINKS[@]+"${_SUBMODULES_PI_LINKS[@]}"}")
  (( ${#_SUBMODULES_PI_ASSUMED[@]} == 0 )) || _own_h=1
  for _p in "${_SUBMODULES_PI_SKIPPED[@]+"${_SUBMODULES_PI_SKIPPED[@]}"}"; do
    if [[ -e "${_dir}/${_p}" || -L "${_dir}/${_p}" ]]; then _own_h=1; fi
  done
  for _p in "${_moved[@]+"${_moved[@]}"}"; do _is_moved["${_p}"]=1; done
  for _p in "${_links[@]+"${_links[@]}"}"; do
    _done["${_p}"]=1
    _mv="${_is_moved["${_p}"]:-0}" _m=0 _u=0 _h=0 _nco=0
    _at=${#_SUBMODULES_OFF[@]}
    submodules::_link_state "${_dir}/${_p}"
    case "${_SUBMODULES_LINK}" in
      1)
        submodules::_walk "${_dir}/${_p}" "${_dir}/${_p}" "${_prefix}${_p}/" "" || return 1
        _m="${_SUBMODULES_OWN_M}" _u="${_SUBMODULES_OWN_U}" _h="${_SUBMODULES_OWN_H}"
        ;;
      2) _nco=1 ;;
    esac
    _states="$(submodules::states "${_mv}" "${_m}" "${_u}" "${_h}" "${_nco}")"
    [[ -z "${_states}" ]] || submodules::_insert "${_at}" "${_prefix}${_p}" "${_states}"
  done
  # A submodule line of the status with no gitlink in the index (a staged
  # removal of the submodule).
  for _p in "${_moved[@]+"${_moved[@]}"}"; do
    [[ -n "${_done["${_p}"]:-}" ]] || submodules::_insert "${#_SUBMODULES_OFF[@]}" "${_prefix}${_p}" "not at the pinned commit"
  done
  _SUBMODULES_OWN_M="${_own_m}" _SUBMODULES_OWN_U="${_own_u}" _SUBMODULES_OWN_H="${_own_h}"
  return 0
}

# submodules::_insert <index> <path> <states>
# Puts one submodule into the two arrays at <index> (before the nested
# submodules that the walk of it added).
submodules::_insert() {
  local _i="${1}"
  _SUBMODULES_OFF_PATHS=("${_SUBMODULES_OFF_PATHS[@]:0:_i}" "${2}" "${_SUBMODULES_OFF_PATHS[@]:_i}")
  _SUBMODULES_OFF=("${_SUBMODULES_OFF[@]:0:_i}" "$(submodules::printable "${2}")"$'\t'"${3}" "${_SUBMODULES_OFF[@]:_i}")
}

# submodules::_link_state <path>
# Sets _SUBMODULES_LINK to what is at the path of a gitlink (the Go twin:
# gitlinkState): 0 when it is gone or an empty directory, 1 for a
# directory with a .git entry, 2 for another entry (a directory with files,
# a file or a link). A symbolic link at the path is never followed.
submodules::_link_state() {
  local _l="${1}"
  _SUBMODULES_LINK=0
  if [[ -L "${_l}" ]]; then
    _SUBMODULES_LINK=2
  elif [[ ! -e "${_l}" ]]; then
    return 0
  elif [[ ! -d "${_l}" ]]; then
    _SUBMODULES_LINK=2
  elif [[ -e "${_l}/.git" || -L "${_l}/.git" ]]; then
    _SUBMODULES_LINK=1
  elif [[ ! -r "${_l}" || ! -x "${_l}" ]] \
       || [[ -n "$(find "${_l}" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]; then
    _SUBMODULES_LINK=2
  fi
  return 0
}

# submodules::states <moved> <modified> <untracked> <hidden> <not-checked-out>
# Prints the text of the states (each argument 1 or 0), in a fixed order
# (the Go twin: Off.States).
submodules::states() {
  local _s=""
  (( ${1} )) && _s+="${_s:+, }not at the pinned commit"
  (( ${2} )) && _s+="${_s:+, }uncommitted changes"
  (( ${3} )) && _s+="${_s:+, }untracked files"
  (( ${4} )) && _s+="${_s:+, }files that git status skips (assume-unchanged or skip-worktree)"
  (( ${5} )) && _s+="${_s:+, }not checked out, but not empty"
  printf '%s' "${_s}"
}

# submodules::parse_status <field...>
# Reads the fields of git status --porcelain=v2 -z (the Go twin:
# ParseStatus). Sets _SUBMODULES_PS_MOVED (the submodules whose commit is not
# the pinned one, in the order of the output), _SUBMODULES_PS_M (1: a
# tracked file has a change, staged or not) and _SUBMODULES_PS_U (1: an
# untracked file). A submodule entry (sub field "S...") is moved when its
# commit changed (C), when the gitlink is staged (X is not "."), or when it
# has a merge conflict; the other submodule entries do not count. The entry
# of a file (sub field "N...") is a change, and so is an untracked entry
# ("?"). An ignored entry ("!") and an entry of another shape do not count.
submodules::parse_status() {
  _SUBMODULES_PS_MOVED=() _SUBMODULES_PS_M=0 _SUBMODULES_PS_U=0
  local -a _fl=("$@") _f
  local _i _j _n _typ _rest _xy _sub _path
  for (( _i = 0; _i < ${#_fl[@]}; _i++ )); do
    [[ "${_fl[_i]}" == *" "* ]] || continue
    _typ="${_fl[_i]%% *}" _rest="${_fl[_i]#* }"
    # The number of fields between the type and the path.
    case "${_typ}" in
      1) _n=7 ;;                     # XY sub mH mI mW hH hI path
      2) _n=8; _i=$(( _i + 1 )) ;;   # XY sub mH mI mW hH hI Xscore path, then origPath
      u) _n=9 ;;                     # XY sub m1 m2 m3 mW h1 h2 h3 path
      \?) [[ -z "${_rest}" ]] || _SUBMODULES_PS_U=1; continue ;;
      *) continue ;;
    esac
    _f=()
    for (( _j = 0; _j < _n; _j++ )); do
      [[ "${_rest}" == *" "* ]] || continue 2
      _f+=("${_rest%% *}")
      _rest="${_rest#* }"
    done
    _xy="${_f[0]}" _sub="${_f[1]}" _path="${_rest}"
    [[ ${#_xy} -eq 2 && ${#_sub} -eq 4 && -n "${_path}" ]] || continue
    case "${_sub:0:1}" in
      N) _SUBMODULES_PS_M=1 ;;
      S)
        if [[ "${_typ}" == u || "${_xy:0:1}" != . || "${_sub:1:1}" == C ]]; then
          _SUBMODULES_PS_MOVED+=("${_path}")
        fi
        ;;
    esac
  done
  return 0
}

# submodules::parse_index <field...>
# Reads the fields of git ls-files --stage -v -z (the Go twin: ParseIndex):
# records of the form "<tag> <mode> <object> <stage><TAB><path>" (a record
# without the tag is read too, with no tag). Sets _SUBMODULES_PI_LINKS (the
# path of each gitlink, mode 160000, once, in the order of the output: a
# merge conflict gives one entry for each stage), _SUBMODULES_PI_ASSUMED
# (the files marked assume-unchanged: a lowercase tag) and
# _SUBMODULES_PI_SKIPPED (the files marked skip-worktree only: the tag S). A
# gitlink is in neither of the last two.
submodules::parse_index() {
  _SUBMODULES_PI_LINKS=() _SUBMODULES_PI_ASSUMED=() _SUBMODULES_PI_SKIPPED=()
  local LC_ALL=C _r _meta _path _n _rest _tag
  local -a _f
  for _r in "$@"; do
    [[ "${_r}" == *$'\t'* ]] || continue
    _meta="${_r%%$'\t'*}" _path="${_r#*$'\t'}"
    [[ -n "${_path}" ]] || continue
    # The fields of <meta>, split at each space (an empty field counts).
    _f=() _rest="${_meta}"
    while [[ "${_rest}" == *" "* ]]; do
      _f+=("${_rest%% *}") _rest="${_rest#* }"
    done
    _f+=("${_rest}") _tag=""
    if (( ${#_f[@]} == 4 )); then
      _tag="${_f[0]}" _f=("${_f[@]:1}")
    fi
    (( ${#_f[@]} == 3 )) || continue
    if [[ "${_f[0]}" == 160000 ]]; then
      _n=${#_SUBMODULES_PI_LINKS[@]}
      if (( _n == 0 )) || [[ "${_SUBMODULES_PI_LINKS[_n - 1]}" != "${_path}" ]]; then
        _SUBMODULES_PI_LINKS+=("${_path}")
      fi
      continue
    fi
    case "${_tag}" in
      [abcdefghijklmnopqrstuvwxyz]) _SUBMODULES_PI_ASSUMED+=("${_path}") ;;
      S) _SUBMODULES_PI_SKIPPED+=("${_path}") ;;
    esac
  done
  return 0
}

# submodules::in_scope
# Keeps the items of _SUBMODULES_OFF and _SUBMODULES_OFF_PATHS whose
# submodule a render reads (the Go twin: InScope): a path of
# _SUBMODULES_READ_PATHS is the directory of the submodule or is inside it,
# or the submodule is inside a directory of _SUBMODULES_READ_DIRS (a
# directory that the render reads whole), or that directory is inside the
# submodule. The base of each path is _SUBMODULES_DIR.
submodules::in_scope() {
  local -a _keep_off=() _keep_paths=()
  local _i _sub _p _hit
  for (( _i = 0; _i < ${#_SUBMODULES_OFF_PATHS[@]}; _i++ )); do
    _sub="${_SUBMODULES_DIR%/}/${_SUBMODULES_OFF_PATHS[_i]}"
    _hit=0
    for _p in "${_SUBMODULES_READ_PATHS[@]+"${_SUBMODULES_READ_PATHS[@]}"}"; do
      if submodules::_within "${_p}" "${_sub}"; then _hit=1; break; fi
    done
    if (( ! _hit )); then
      for _p in "${_SUBMODULES_READ_DIRS[@]+"${_SUBMODULES_READ_DIRS[@]}"}"; do
        if submodules::_within "${_sub}" "${_p}" || submodules::_within "${_p}" "${_sub}"; then _hit=1; break; fi
      done
    fi
    if (( _hit )); then
      _keep_off+=("${_SUBMODULES_OFF[_i]}") _keep_paths+=("${_SUBMODULES_OFF_PATHS[_i]}")
    fi
  done
  _SUBMODULES_OFF=("${_keep_off[@]+"${_keep_off[@]}"}")
  _SUBMODULES_OFF_PATHS=("${_keep_paths[@]+"${_keep_paths[@]}"}")
  return 0
}

# submodules::_within <path> <dir>: whether <path> is <dir> or inside it.
submodules::_within() {
  [[ "${1}" == "${2}" || "${1}" == "${2%/}/"* ]]
}

# submodules::printable <text>
# Prints <text> with each control character (a byte below 0x20, and 0x7f)
# replaced by "?" (the Go twin: Printable).
submodules::printable() {
  local LC_ALL=C
  printf '%s' "${1//[[:cntrl:]]/?}"
}

# submodules::first_line <text>
# Prints the first line of <text> without its control characters (the Go
# twin: FirstLine).
submodules::first_line() {
  local LC_ALL=C _l="${1%%$'\n'*}"
  printf '%s' "${_l//[[:cntrl:]]/}"
}
