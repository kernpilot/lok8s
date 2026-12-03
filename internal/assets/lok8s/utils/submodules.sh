# shellcheck shell=bash
# submodules.sh: the check of the git submodules of a project (the Go twin:
# internal/submodules).
#
# A render reads the working tree of a submodule, not the commit that the
# project records for it (its gitlink). When a submodule is at another
# commit, or has changes, a render of the project gives other manifests than
# the pinned ones, and nothing in the render shows it. `lo bootstrap` stops
# before the render when any submodule of the project is off (a kind
# cluster only warns: bootstrap::_check_submodules), and `lo build` warns
# (build::_warn_submodules). The check does not ask which submodules a
# render reads: the render can read any file of the checkout, and lo does
# not model kustomize.
#
# submodules::check finds the git checkout of the project without git: the
# first directory up from the project directory that has a .git entry (a
# directory, the file of a linked worktree or of a submodule, or a symbolic
# link, also one whose target is gone). Without a .git entry the project
# has no pins, and git does not run. A .git entry that git cannot use (a
# symbolic link to nothing) makes git fail, so the check fails. Else it
# reads the repository of the checkout at the top of its work tree, with no
# pathspec, with two calls:
#
#   git -c core.fsmonitor=false -C <top> --git-dir=<top>/.git --work-tree=<top> \
#       status --porcelain=v2 -z --ignore-submodules=dirty --untracked-files=no
#   git -c core.fsmonitor=false -C <top> --git-dir=<top>/.git --work-tree=<top> \
#       ls-files --stage -v -z
#
# and each initialised submodule in it, nested ones included, with five:
#
#   git ... -C <sub> --git-dir=<sub>/.git --work-tree=<sub> rev-parse HEAD
#   git ... status (as above), git ... ls-files --stage -v -z
#   git ... ls-files --others --exclude-per-directory=.gitignore -z
#   git ... ls-files --others -z -- ':(glob)**/.gitignore'
#
# <top> is the top of the work tree of the repository: the directory with
# the .git entry. --git-dir and --work-tree bind each call to that
# repository and that directory, so that a core.worktree setting cannot
# point git at another tree than the one that the render reads.
#
# The check reads every gitlink of the checkout, also one outside the
# project directory: a kustomization can read a folder next to the project
# (../../vendor/lib). Each path of the result is relative to the project
# directory, with a ../ for each folder up.
#
# A run can also read directories outside the checkout of the project: the
# folder of the domain (PATH_CLUSTERS can point at another checkout) and
# the folder of an entry. submodules::check finds the checkout of each such
# directory (its <also> arguments) in the same way, and reads each checkout
# once. The paths of another checkout are relative to the project directory
# too (../main/vendor/lib). A checkout can hold another one (the checkout
# of the domain is a submodule of the checkout of the project): a submodule
# that an earlier checkout listed is not listed again.
#
# The ls-files --stage call gives the gitlinks (mode 160000) and the commit
# that the index pins for each one: the index tells whether there is a
# submodule, not .gitmodules, so a gitlink with no .gitmodules entry is
# checked by its path. A submodule is not at the pinned commit when the HEAD
# of its checkout (the rev-parse call) is not the commit of the index, when
# the index has no record of stage 0 for the gitlink (a merge conflict, also
# one against a file: records of stages 1 to 3 only), or when the status
# call of its parent names it: a staged change of the gitlink, a merge
# conflict, or a staged removal. --ignore-submodules=dirty overrides each
# ignore setting of the git configuration and of .gitmodules, and leaves
# the changes inside a submodule to the calls in that submodule. With -v
# the ls-files call also gives the tag of each record. git status does not
# compare a record that is marked assume-unchanged (a lowercase tag) or
# skip-worktree (S): such a file counts as a change of its repository, and
# such a gitlink is off. An assume-unchanged record counts always. A
# skip-worktree file counts when it is on disk (a sparse checkout leaves it
# out), and a skip-worktree gitlink when its path holds something: as for a
# submodule that is not initialised, a path that is gone or an empty
# directory renders nothing.
#
# The untracked files of a submodule come from the two ls-files --others
# calls. The first one reads the .gitignore files of the work tree only,
# not core.excludesFile and not info/exclude, so a configuration of the
# host or of the repository cannot hide an untracked file. The second one
# lists each untracked .gitignore file with no exclude rule: an untracked
# .gitignore file with the line * hides itself and each untracked file of
# its folder from the first call, so it counts. core.fsmonitor=false keeps git from
# starting a file system monitor hook of the repository. The calls run
# without the variables that point git at another repository, add git
# configuration or change how git reads a pathspec (GIT_DIR, the others in
# submodules::_git such as GIT_LITERAL_PATHSPECS, and each GIT_CONFIG_KEY_<n>
# and GIT_CONFIG_VALUE_<n>), with GIT_OPTIONAL_LOCKS=0, so that git does not
# write the index, and with GIT_NO_REPLACE_OBJECTS=1, so that a replace ref
# cannot hide a change.
#
# A git that fails, or that is not found, is a failed check, also when the
# checkout has no .gitmodules file: the index, not .gitmodules, lists the
# gitlinks.
#
# The check keeps the output of git in a temporary directory (mktemp -d).
# When lo cannot make one, the check fails as a failed git call does (rc
# 1). The Go twin keeps the output in memory and has no such failure.
#
# The changed and untracked files of the checkout itself never count, in
# the project directory or outside it: only its submodules count. A
# submodule that is not initialised (no .git entry in its directory) has
# nothing of its own to render when its directory is gone or empty, and it
# does not count. When its path holds files, the render reads them, and it
# counts.

# submodules::check <dir> [<also>...]
# Reads the state of the submodules of the git checkout of the project
# directory <dir>, and of the checkout of each <also> directory (a
# directory that the run reads besides the project: the folder of the
# domain, the folder of an entry), each checkout once: the checkout of the
# project first, then in the order of the <also> arguments. A directory
# that does not resolve, or that is in no checkout, adds nothing. A
# submodule that an earlier checkout listed is not listed again (a checkout
# can hold another one).
# Sets _SUBMODULES_CHECKED (1 when one of the directories is in a git
# checkout, so git ran; 0 when there is no .git entry: the project has no
# pins), _SUBMODULES_DIR (the physical path of <dir>), _SUBMODULES_GIT_RC
# (the exit code of the first git call that failed, 127 when git is not
# found or does not start; else 0), _SUBMODULES_GIT_ERR (the first line of
# the stderr of that call, without control characters; none for rc 127) and
# two arrays, one item for each submodule that is not at its pinned commit
# or has changes, nested ones included (each one after the submodule that
# holds it, in the order of the paths of each repository):
# _SUBMODULES_OFF_PATHS (the path relative to <dir>, as it is on disk, with
# a ../ for each folder up) and _SUBMODULES_OFF ("<path><TAB><states>", the
# path with each control character replaced by "?"). Sets _SUBMODULES_TOPS
# to the physical path of the top of each checkout whose read found an item
# of the two arrays, each once, in the order of the reads. Returns 0.
submodules::check() {
  _SUBMODULES_CHECKED=0 _SUBMODULES_GIT_RC=0 _SUBMODULES_GIT_ERR="" _SUBMODULES_DIR=""
  _SUBMODULES_OFF=() _SUBMODULES_OFF_PATHS=() _SUBMODULES_TOPS=()
  local _project _d _t _n _new _rc=0 _SUBMODULES_FT_DIR _SUBMODULES_FT_TOP
  local -a _tops=()
  submodules::_find_top "${1}" || _rc=$?
  (( _rc != 1 )) || return 0
  _project="${_SUBMODULES_FT_DIR}"
  (( _rc != 0 )) || _tops+=("${_SUBMODULES_FT_TOP}")
  shift
  for _d in "$@"; do
    submodules::_find_top "${_d}" || continue
    _new=1
    for _t in "${_tops[@]+"${_tops[@]}"}"; do
      [[ "${_t}" != "${_SUBMODULES_FT_TOP}" ]] || _new=0
    done
    (( ! _new )) || _tops+=("${_SUBMODULES_FT_TOP}")
  done
  (( ${#_tops[@]} > 0 )) || return 0
  _SUBMODULES_CHECKED=1 _SUBMODULES_DIR="${_project}"
  local _SUBMODULES_TMP _SUBMODULES_IN="${_project#/}"
  local -A _SUBMODULES_LISTED=()
  if ! _SUBMODULES_TMP="$(mktemp -d)"; then
    _SUBMODULES_GIT_RC=1 _SUBMODULES_GIT_ERR="lo cannot make a temporary directory"
    return 0
  fi
  for _t in "${_tops[@]}"; do
    _n=${#_SUBMODULES_OFF[@]}
    # Each path of the walk is relative to the root directory, so that the
    # paths of each checkout compare. "" (the root directory) is "/" as a
    # work tree.
    if ! submodules::_walk "${_t:-/}" "${_t:+${_t#/}/}" 0; then
      _SUBMODULES_OFF=() _SUBMODULES_OFF_PATHS=() _SUBMODULES_TOPS=()
      break
    fi
    (( ${#_SUBMODULES_OFF[@]} == _n )) || _SUBMODULES_TOPS+=("${_t:-/}")
  done
  rm -rf -- "${_SUBMODULES_TMP}"
  return 0
}

# submodules::_find_top <dir>
# Sets _SUBMODULES_FT_DIR to the physical path of <dir>, and
# _SUBMODULES_FT_TOP to the first directory at or above it that has a .git
# entry ("" stands for the root directory) (the Go twin: findTop). The entry
# itself counts, not its target: a symbolic link whose target is gone is an
# entry, and git fails on it. Returns 1 when <dir> does not resolve, and 2
# when no directory has a .git entry.
submodules::_find_top() {
  local _ft
  # The x keeps a line feed at the end of the path (a command
  # substitution drops each one).
  _ft="$(cd -P -- "${1}" 2>/dev/null && pwd -P && printf x)" || return 1
  _SUBMODULES_FT_DIR="${_ft%?x}"
  _ft="${_SUBMODULES_FT_DIR%/}"
  while [[ ! -L "${_ft}/.git" && ! -e "${_ft}/.git" ]]; do
    [[ -n "${_ft}" ]] || return 2
    _ft="${_ft%/*}"
  done
  _SUBMODULES_FT_TOP="${_ft}"
  return 0
}

# submodules::_from_project <path>
# Sets _SUBMODULES_REL to <path> relative to the project directory, whose
# path is _SUBMODULES_IN (the Go twin: fromProject). Both are relative to
# the root directory (no first slash). The result is <path> without
# _SUBMODULES_IN when <path> is inside the project directory, else a ../ for
# each folder up to the first folder of _SUBMODULES_IN that holds <path>.
submodules::_from_project() {
  local _in="${_SUBMODULES_IN}" _p="${1}" _up=""
  while [[ -n "${_in}" && "${_p}" != "${_in}" && "${_p}" != "${_in}/"* ]]; do
    if [[ "${_in}" == */* ]]; then _in="${_in%/*}"; else _in=""; fi
    _up+="../"
  done
  if [[ -z "${_in}" ]]; then
    _SUBMODULES_REL="${_up}${_p}"
  elif [[ "${_p}" == "${_in}" ]]; then
    # The project directory is the path of the gitlink.
    _up="${_up%/}"
    _SUBMODULES_REL="${_up:-.}"
  else
    _SUBMODULES_REL="${_up}${_p#"${_in}"/}"
  fi
}

# submodules::_git <top> <arg...>
# One git call at <top>, bound to the repository whose work tree is <top>.
# Its stdout goes to the file out of _SUBMODULES_TMP. Returns 0; or, when
# git fails, sets _SUBMODULES_GIT_RC and _SUBMODULES_GIT_ERR and returns 1.
# An exit code of 126 or 127 is a git that is not found or does not start:
# 127, and no stderr line (it is the line of env, not of git). The call
# runs without the variables that make git read another repository, an
# index or object store other than the checkout's own (a git hook exports
# some of them), that add git configuration (GIT_CONFIG_COUNT with each
# GIT_CONFIG_KEY_<n> and GIT_CONFIG_VALUE_<n>, and GIT_CONFIG_PARAMETERS,
# the -c settings of a calling git), or that change how git reads a
# pathspec (GIT_LITERAL_PATHSPECS=1 makes ':(glob)**/.gitignore' a literal
# path, so the call that lists the untracked .gitignore files finds none).
# It runs with GIT_OPTIONAL_LOCKS=0 and GIT_NO_REPLACE_OBJECTS=1.
submodules::_git() {
  local _top="${1}" _rc=0 _err _v
  local -a _unset=(-u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u GIT_COMMON_DIR
    -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES -u GIT_NAMESPACE
    -u GIT_CONFIG_COUNT -u GIT_CONFIG_PARAMETERS
    -u GIT_LITERAL_PATHSPECS -u GIT_GLOB_PATHSPECS -u GIT_NOGLOB_PATHSPECS -u GIT_ICASE_PATHSPECS)
  for _v in "${!GIT_CONFIG_KEY_@}" "${!GIT_CONFIG_VALUE_@}"; do
    _unset+=(-u "${_v}")
  done
  shift
  _err="$(env "${_unset[@]}" GIT_OPTIONAL_LOCKS=0 GIT_NO_REPLACE_OBJECTS=1 git -c core.fsmonitor=false -C "${_top}" \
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

# submodules::_walk <top> <prefix> <sub>
# Reads the repository whose work tree is <top> (the Go twin:
# checker.walk): appends each submodule in it that is off to the two arrays
# of submodules::check, its path with <prefix> in front, and sets
# _SUBMODULES_OWN_M, _SUBMODULES_OWN_U and _SUBMODULES_OWN_H (1: the
# repository has a changed file, an untracked file, a file that git status
# skips). The untracked files are read only when <sub> is 1 (a submodule):
# the checkout's own never count. git prints each path relative to <top>,
# as each call runs there with no pathspec. Returns 1 when a git call
# failed.
submodules::_walk() {
  local _top="${1}" _prefix="${2}" _sub="${3}" _own_m _own_u=0 _own_h=0
  local _i _p _at _m _u _h _nco _mv _tg _head _states _path
  local -a _rec=() _moved=() _links=() _pins=() _tags=()
  local -A _done=() _is_moved=()
  submodules::_git "${_top}" status --porcelain=v2 -z --ignore-submodules=dirty --untracked-files=no || return 1
  mapfile -d '' -t _rec < "${_SUBMODULES_TMP}/out"
  submodules::parse_status "${_rec[@]+"${_rec[@]}"}"
  _moved=("${_SUBMODULES_PS_MOVED[@]+"${_SUBMODULES_PS_MOVED[@]}"}")
  _own_m="${_SUBMODULES_PS_M}"
  submodules::_git "${_top}" ls-files --stage -v -z || return 1
  _rec=()
  mapfile -d '' -t _rec < "${_SUBMODULES_TMP}/out"
  submodules::parse_index "${_rec[@]+"${_rec[@]}"}"
  _links=("${_SUBMODULES_PI_LINKS[@]+"${_SUBMODULES_PI_LINKS[@]}"}")
  _pins=("${_SUBMODULES_PI_PINS[@]+"${_SUBMODULES_PI_PINS[@]}"}")
  _tags=("${_SUBMODULES_PI_TAGS[@]+"${_SUBMODULES_PI_TAGS[@]}"}")
  (( ${#_SUBMODULES_PI_ASSUMED[@]} == 0 )) || _own_h=1
  for _p in "${_SUBMODULES_PI_SKIPPED[@]+"${_SUBMODULES_PI_SKIPPED[@]}"}"; do
    if [[ -e "${_top%/}/${_p}" || -L "${_top%/}/${_p}" ]]; then _own_h=1; fi
  done
  if (( _sub )); then
    submodules::_git "${_top}" ls-files --others --exclude-per-directory=.gitignore -z || return 1
    [[ ! -s "${_SUBMODULES_TMP}/out" ]] || _own_u=1
    # An untracked .gitignore file can leave out itself and the untracked
    # files of its folder from the call above: each one counts, with no
    # exclude rule.
    submodules::_git "${_top}" ls-files --others -z -- ':(glob)**/.gitignore' || return 1
    [[ ! -s "${_SUBMODULES_TMP}/out" ]] || _own_u=1
  fi
  for _p in "${_moved[@]+"${_moved[@]}"}"; do _is_moved["${_p}"]=1; done
  for (( _i = 0; _i < ${#_links[@]}; _i++ )); do
    _p="${_links[_i]}" _path="${_top%/}/${_links[_i]}"
    _done["${_p}"]=1
    _mv="${_is_moved["${_p}"]:-0}" _tg=0 _m=0 _u=0 _h=0 _nco=0
    # A gitlink with no record of stage 0 (a merge conflict) has no pinned
    # commit: it is moved, whatever the status prints.
    [[ -n "${_pins[_i]}" ]] || _mv=1
    _at=${#_SUBMODULES_OFF[@]}
    submodules::_link_state "${_path}"
    # An assume-unchanged gitlink always; a skip-worktree one when its path
    # is not gone or empty.
    case "${_tags[_i]}:${_SUBMODULES_LINK}" in
      a:*|s:[12]) _tg=1 ;;
    esac
    case "${_SUBMODULES_LINK}" in
      1)
        submodules::_git "${_path}" rev-parse HEAD || return 1
        _head="$(< "${_SUBMODULES_TMP}/out")"
        [[ -z "${_pins[_i]}" || "${_head}" == "${_pins[_i]}" ]] || _mv=1
        submodules::_walk "${_path}" "${_prefix}${_p}/" 1 || return 1
        _m="${_SUBMODULES_OWN_M}" _u="${_SUBMODULES_OWN_U}" _h="${_SUBMODULES_OWN_H}"
        ;;
      2) _nco=1 ;;
    esac
    _states="$(submodules::states "${_mv}" "${_tg}" "${_m}" "${_u}" "${_h}" "${_nco}")"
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
# submodules that the walk of it added), when the read of an earlier
# checkout did not put it there (_SUBMODULES_LISTED). <path> is relative to
# the root directory; the arrays hold it relative to the project directory.
submodules::_insert() {
  local _i="${1}" _SUBMODULES_REL
  [[ -z "${_SUBMODULES_LISTED["${2}"]:-}" ]] || return 0
  _SUBMODULES_LISTED["${2}"]=1
  submodules::_from_project "${2}"
  _SUBMODULES_OFF_PATHS=("${_SUBMODULES_OFF_PATHS[@]:0:_i}" "${_SUBMODULES_REL}" "${_SUBMODULES_OFF_PATHS[@]:_i}")
  _SUBMODULES_OFF=("${_SUBMODULES_OFF[@]:0:_i}" "$(submodules::printable "${_SUBMODULES_REL}")"$'\t'"${3}" "${_SUBMODULES_OFF[@]:_i}")
}

# submodules::_link_state <path>
# Sets _SUBMODULES_LINK to what is at the path of a gitlink (the Go twin:
# gitlinkState): 0 when it is gone or an empty directory, 1 for a
# directory with a .git entry, 2 for another entry (a directory with files,
# a file or a link). A symbolic link at the path is never followed. A
# directory that lo cannot list (no permission, or a find that fails or is
# not found) is not empty: the Go twin counts a failed read in the same way.
submodules::_link_state() {
  local _l="${1}" _first
  _SUBMODULES_LINK=0
  if [[ -L "${_l}" ]]; then
    _SUBMODULES_LINK=2
  elif [[ ! -e "${_l}" ]]; then
    return 0
  elif [[ ! -d "${_l}" ]]; then
    _SUBMODULES_LINK=2
  elif [[ -e "${_l}/.git" || -L "${_l}/.git" ]]; then
    _SUBMODULES_LINK=1
  elif [[ ! -r "${_l}" || ! -x "${_l}" ]]; then
    _SUBMODULES_LINK=2
  elif ! _first="$(find "${_l}" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" \
       || [[ -n "${_first}" ]]; then
    _SUBMODULES_LINK=2
  fi
  return 0
}

# submodules::states <moved> <tagged> <modified> <untracked> <hidden> <not-checked-out>
# Prints the text of the states (each argument 1 or 0), in a fixed order
# (the Go twin: Off.States).
submodules::states() {
  local _s=""
  (( ${1} )) && _s+="${_s:+, }not at the pinned commit"
  (( ${2} )) && _s+="${_s:+, }a gitlink that git status skips (assume-unchanged or skip-worktree)"
  (( ${3} )) && _s+="${_s:+, }uncommitted changes"
  (( ${4} )) && _s+="${_s:+, }untracked files"
  (( ${5} )) && _s+="${_s:+, }files that git status skips (assume-unchanged or skip-worktree)"
  (( ${6} )) && _s+="${_s:+, }not checked out, but not empty"
  printf '%s' "${_s}"
}

# submodules::parse_status <field...>
# Reads the fields of git status --porcelain=v2 -z (the Go twin:
# ParseStatus). Sets _SUBMODULES_PS_MOVED (the submodules whose commit is not
# the pinned one, in the order of the output) and _SUBMODULES_PS_M (1: a
# tracked file has a change, staged or not). A submodule entry (sub field
# "S...") is moved when its commit changed (C), when the gitlink is staged
# (X is not "."), or when it has a merge conflict; the other submodule
# entries do not count. The entry of a file (sub field "N...") is a change.
# An untracked entry ("?"; the untracked files come from ls-files), an
# ignored entry ("!") and an entry of another shape do not count.
submodules::parse_status() {
  _SUBMODULES_PS_MOVED=() _SUBMODULES_PS_M=0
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
# without the tag is read too, with no tag). Sets three arrays with one item
# for each gitlink (mode 160000), each path once, in the order of the output
# (a merge conflict gives one record for each stage): _SUBMODULES_PI_LINKS
# (the path), _SUBMODULES_PI_PINS (the object of the record of stage 0: the
# commit that the index pins; "" for a merge conflict, which has records of
# stages 1 to 3 only: the check counts such a gitlink as moved) and
# _SUBMODULES_PI_TAGS ("a" when a record is marked
# assume-unchanged: a lowercase tag; else "s" when one is marked
# skip-worktree: the tag S; else ""). Sets _SUBMODULES_PI_ASSUMED (the files
# marked assume-unchanged) and _SUBMODULES_PI_SKIPPED (the files marked
# skip-worktree only). A gitlink is in neither of the last two.
submodules::parse_index() {
  _SUBMODULES_PI_LINKS=() _SUBMODULES_PI_PINS=() _SUBMODULES_PI_TAGS=()
  _SUBMODULES_PI_ASSUMED=() _SUBMODULES_PI_SKIPPED=()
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
        _SUBMODULES_PI_LINKS+=("${_path}") _SUBMODULES_PI_PINS+=("") _SUBMODULES_PI_TAGS+=("")
        _n=$(( _n + 1 ))
      fi
      [[ "${_f[2]}" != 0 ]] || _SUBMODULES_PI_PINS[_n - 1]="${_f[1]}"
      case "${_tag}" in
        [abcdefghijklmnopqrstuvwxyz]) _SUBMODULES_PI_TAGS[_n - 1]=a ;;
        S) [[ "${_SUBMODULES_PI_TAGS[_n - 1]}" == a ]] || _SUBMODULES_PI_TAGS[_n - 1]=s ;;
      esac
      continue
    fi
    case "${_tag}" in
      [abcdefghijklmnopqrstuvwxyz]) _SUBMODULES_PI_ASSUMED+=("${_path}") ;;
      S) _SUBMODULES_PI_SKIPPED+=("${_path}") ;;
    esac
  done
  return 0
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
