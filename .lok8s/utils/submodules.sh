# shellcheck shell=bash
# submodules.sh: the check of the git submodules of a project (the Go twin:
# internal/submodules).
#
# A render reads the working tree of a submodule, not the commit that the
# project records for it (its gitlink). When a submodule is at another
# commit, or has changes, a render of the project gives other manifests than
# the pinned ones, and nothing in the render shows it. `lo bootstrap` stops
# before the render on such a project (a kind cluster only warns:
# bootstrap::_check_submodules), and `lo build` warns
# (build::_warn_submodules).
#
# submodules::check finds the git checkout of the project without git: the
# first directory up from the project directory that has a .git entry (a
# directory, or the file of a linked worktree or of a submodule). Without a
# .git entry, or without a .gitmodules file beside it, there is nothing to
# check and git does not run. Else one call reads the state of the
# submodules inside the project directory:
#
#   git -C <project> status --porcelain=v2 --ignore-submodules=none -- .
#
# --ignore-submodules=none overrides each ignore setting of the user's git
# configuration and of .gitmodules. The call runs without the variables that
# point git at another repository (GIT_DIR and the others below), and with
# GIT_OPTIONAL_LOCKS=0, so that it does not write the index. Only the lines
# of submodules count, never a file of the project itself. A submodule that
# is not initialised (no checkout) has nothing to render: git gives it no
# line, or a line with no change flag (a removed directory), and it does not
# count.

# submodules::check <dir>
# Reads the state of the submodules inside the project directory <dir>.
# Sets _SUBMODULES_CHECKED (1 when git ran), _SUBMODULES_GIT_RC (the exit
# code of a failed git, 127 when git is not found; else 0) and the array
# _SUBMODULES_OFF: one "<path><TAB><states>" item for each submodule that is
# not at its pinned commit or has changes, in the order of git's output.
# <path> is as git prints it (relative to <dir>, C-quoted by git when it
# holds unusual characters). Returns 0.
submodules::check() {
  _SUBMODULES_CHECKED=0 _SUBMODULES_GIT_RC=0
  _SUBMODULES_OFF=()
  local _project _top _out _rc=0
  _project="$(cd -P -- "${1}" 2>/dev/null && pwd -P)" || return 0
  # The walk up: "" stands for the root directory.
  _top="${_project%/}"
  while [[ ! -e "${_top}/.git" ]]; do
    [[ -n "${_top}" ]] || return 0
    _top="${_top%/*}"
  done
  [[ -e "${_top}/.gitmodules" && ! -d "${_top}/.gitmodules" ]] || return 0
  _SUBMODULES_CHECKED=1
  _out="$(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u GIT_COMMON_DIR \
    -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES -u GIT_NAMESPACE \
    GIT_OPTIONAL_LOCKS=0 git -C "${_project}" status --porcelain=v2 --ignore-submodules=none -- . 2>/dev/null)" || _rc=$?
  if (( _rc != 0 )); then
    _SUBMODULES_GIT_RC="${_rc}"
    return 0
  fi
  submodules::parse "${_out}"
}

# submodules::parse <porcelain-v2>
# Fills _SUBMODULES_OFF from the output of git status --porcelain=v2 (the
# Go twin: submodules.Parse). A line of a file or a directory (sub field
# "N..."), an untracked or ignored entry ("?", "!") and a line of another
# shape do not count, and neither does a submodule line with no change flag
# (a submodule that is not initialised and whose directory is gone).
submodules::parse() {
  _SUBMODULES_OFF=()
  local _line _typ _rest _n _i _xy _sub _path _states
  local -a _f
  while IFS= read -r _line; do
    [[ "${_line}" == *" "* ]] || continue
    _typ="${_line%% *}" _rest="${_line#* }"
    # The number of fields between the type and the path.
    case "${_typ}" in
      1) _n=7 ;;  # XY sub mH mI mW hH hI path
      2) _n=8 ;;  # XY sub mH mI mW hH hI Xscore path<TAB>origPath
      u) _n=9 ;;  # XY sub m1 m2 m3 mW h1 h2 h3 path
      *) continue ;;
    esac
    _f=()
    for (( _i = 0; _i < _n; _i++ )); do
      [[ "${_rest}" == *" "* ]] || continue 2
      _f+=("${_rest%% *}")
      _rest="${_rest#* }"
    done
    _xy="${_f[0]}" _sub="${_f[1]}" _path="${_rest}"
    [[ ${#_xy} -eq 2 && ${#_sub} -eq 4 && "${_sub:0:1}" == S && -n "${_path}" ]] || continue
    [[ "${_typ}" != 2 ]] || _path="${_path%%$'\t'*}"
    _states=""
    if [[ "${_typ}" == u || "${_xy:0:1}" != . || "${_sub:1:1}" == C ]]; then
      _states+="${_states:+, }not at the pinned commit"
    fi
    [[ "${_sub:2:1}" != M ]] || _states+="${_states:+, }uncommitted changes"
    [[ "${_sub:3:1}" != U ]] || _states+="${_states:+, }untracked files"
    [[ -z "${_states}" ]] || _SUBMODULES_OFF+=("${_path}"$'\t'"${_states}")
  done <<< "${1}"
  return 0
}
