# shellcheck shell=bash
# stamp.sh: the build stamp of `lo build` and its check in `lo deploy` (the
# Go twin: internal/build/stamp.go, and the source identity in
# internal/submodules/identity.go).
#
# `lo build` writes the stamp next to the artifact,
# clusters/<domain>/artifacts.yaml.stamp (stamp::begin, stamp::finish), and
# `lo deploy` reads it before it applies the artifact (stamp::check). The
# stamp records which checkout, which secret store and which lo made the
# artifact, so that `lo deploy` refuses an artifact that the checkout of
# today did not build: an artifact from an older commit, from other
# uncommitted changes, from another lo, or one that changed after the build.
#
# The stamp is a text file with one field on each line, mode 0600:
#
#   # lo build stamp. lo deploy compares it with the checkout before it applies artifacts.yaml. Do not edit it: run lo build.
#   stamp 1
#   domain <domain>
#   artifact sha256:<hex of the artifact bytes> <document count>
#   built <UTC time of the build>
#   lo <lo version, without a leading v>
#   secrets <store path> hmac-sha256:<keyed digest of the store>   (or: secrets none)
#   project <path of the project in its checkout>       (".", or "none" in no checkout)
#   source <path> <head> <changes>                      (one line or more)
#
# The source lines are the source identity (stamp::identity): the checkout
# of the project first, then each other repository in the byte order of its
# path.
#
# The secrets line has one keyed digest of the whole store
# (stamp::store_mac), never a digest of each file, and lo prints no digest
# of a store. The key is 32 random bytes, as 64 hex digits, in the file
# clusters/<domain>/.artifacts.stamp.key (mode 0600). The first lo build of
# the domain that reads a store makes it. Without the key, the digest does
# not let a person test a guess of a secret. lo deploy refuses an artifact
# whose stamp records a store when the key is gone. Each function that
# reads a hash, the store or the key turns off a trace (set -x) while it
# runs.
#
# The source identity has the folder of the project in its checkout
# (_STAMP_PROJECT) and one source line for each repository that a render
# can read: the checkout of the project, each initialised submodule of a
# repository that the identity reads (nested ones included), and the
# checkout of each root directory (PATH_CLUSTERS, PATH_LOK8S and each
# service directory, stamp::_roots) that is not in a repository that the
# identity reads already. Each repository is read once, and as a whole,
# with the calls of submodules::_git (its binding, environment and time
# limit):
#
#   git ... rev-parse --verify -q HEAD
#   git ... status --porcelain=v2 -z --ignore-submodules=all --untracked-files=no --no-renames
#   git ... ls-files --stage -v -z
#   git ... ls-files --others -z --exclude-standard
#   git ... ls-files --others -z -- :(glob)**/.gitignore
#
# The changes of a repository are the change records (stamp::_record) of
# each tracked path that git status names (not a submodule entry), each
# file marked assume-unchanged, each file marked skip-worktree that is on
# disk, each untracked file that git does not exclude (with .gitignore,
# .git/info/exclude and core.excludesFile: the untracked files that git
# status shows) and each untracked .gitignore file. lo trusts the git
# excludes as it trusts .gitignore: the identity finds a stale artifact, it
# does not stop a hostile person. For each symbolic link, tracked or
# counted above, that leads to a regular file outside each checkout that
# the identity reads, the identity also has the record of that file
# (stamp::_link_record); a file in one of these checkouts counts there. A
# link that leads to a directory outside these checkouts stops the read (lo
# cannot fingerprint that directory). A path for which stamp::_excluded is true
# does not count: the outputs of lo build and the secret stores. The
# records are sorted by their bytes, and the changes are "sha256:" and the
# hex SHA-256 of all records, or "clean" when there is no record. lo reads
# the bytes of each file itself: no filter of .gitattributes runs. A
# gitlink that is not initialised gives the commit that its parent pins,
# and "uninitialized" when its path is gone or empty, else the digest of
# the files at its path (stamp::_tree_records).
#
# Not in the identity (the docs name them): files that git excludes, a
# repository that is not a submodule and not the checkout of a root
# directory, the environment, and remote inputs.

import ^utils/verbose
import ^utils/submodules

# stamp::_comment
# Prints the first line of each stamp.
stamp::_comment() {
  printf '%s' "# lo build stamp. lo deploy compares it with the checkout before it applies artifacts.yaml. Do not edit it: run lo build."
}

# stamp::_sum
# Prints the hex SHA-256 of stdin. Returns 1 when no tool for it runs.
stamp::_sum() {
  [[ $- != *[xa]* ]] || { local -; set +xa; }  # a trace must not show a hash or the key
  local _o
  if command -v sha256sum >/dev/null 2>&1; then
    _o="$(sha256sum)" || return 1
  else
    _o="$(shasum -a 256)" || return 1
  fi
  printf '%s' "${_o%% *}"
}

# stamp::file_sum <file>
# Prints the hex SHA-256 of the bytes of <file>: the artifact line of the
# stamp. build::artifacts reads it from the temp file of the render, before
# the mv. Returns 1 when lo cannot read the file.
stamp::file_sum() {
  [[ $- != *[xa]* ]] || { local -; set +xa; }  # a trace must not show a hash or the key
  local _h
  _h="$( { stamp::_sum < "${1}"; } 2>/dev/null )" && [[ -n "${_h}" ]] || return 1
  printf '%s' "${_h}"
}

# stamp::_entry <path>
# Prints "<mode><TAB><id>" of the entry at <path> (the Go twin: Record): a
# symbolic link 120000 and the hex SHA-256 of its target text; a regular
# file 100755 when its owner has the execute bit, else 100644, and the hex
# SHA-256 of its bytes; a directory 040000 and "directory"; an entry of
# another type "-" and "other"; no entry "-" and "deleted". A link or a file
# that lo cannot read has the id "unreadable".
stamp::_entry() {
  [[ $- != *[xa]* ]] || { local -; set +xa; }  # a trace must not show a hash or the key
  local _p="${1}" _t _h _m
  if [[ -L "${_p}" ]]; then
    # The x keeps a line feed at the end of the target (a command
    # substitution drops each one); readlink adds one line feed.
    if _t="$(readlink -- "${_p}" 2>/dev/null && printf x)"; then
      _t="${_t%?x}"
      printf '120000\t%s' "$(printf '%s' "${_t}" | stamp::_sum)"
    else
      printf '120000\tunreadable'
    fi
  elif [[ -f "${_p}" ]]; then
    _m=100644
    [[ -z "$(find "${_p}" -maxdepth 0 -perm -u=x -print 2>/dev/null)" ]] || _m=100755
    printf '%s\t%s' "${_m}" "$(stamp::_file_id "${_p}")"
  elif [[ -d "${_p}" ]]; then
    printf '040000\tdirectory'
  elif [[ -e "${_p}" ]]; then
    printf -- '-\tother'
  else
    printf -- '-\tdeleted'
  fi
}

# stamp::_file_id <path>
# Prints the hex SHA-256 of the bytes of the file at <path>, or
# "unreadable" when lo cannot read it (the Go twin: fileID).
stamp::_file_id() {
  [[ $- != *[xa]* ]] || { local -; set +xa; }  # a trace must not show a hash or the key
  local _h
  if _h="$( { stamp::_sum < "${1}"; } 2>/dev/null )" && [[ -n "${_h}" ]]; then
    printf '%s' "${_h}"
  else
    printf 'unreadable'
  fi
}

# stamp::_record <name> <path>
# Prints the change record of the entry at <path> by the name <name>:
# "<name><TAB><mode><TAB><id>" and a NUL byte.
stamp::_record() {
  [[ $- != *[xa]* ]] || { local -; set +xa; }  # a trace must not show a hash or the key
  printf '%s\t%s\0' "${1}" "$(stamp::_entry "${2}")"
}

# stamp::_digest
# Prints the hex SHA-256 of the change records on stdin, sorted by their
# bytes (the Go twin: Digest).
stamp::_digest() {
  LC_ALL=C sort -z | stamp::_sum
}

# stamp::_tree_records <root>
# Prints the change record of each entry under <root> that is not a
# directory, by its path relative to <root> (the Go twin: TreeRecords). A
# symbolic link is not followed. A root that is not a directory gives one
# record, by the name "."; a root that is not there gives none. A directory
# that lo cannot read adds no record.
stamp::_tree_records() {
  [[ $- != *[xa]* ]] || { local -; set +xa; }  # a trace must not show a hash or the key
  local _r="${1}" _p
  [[ -e "${_r}" || -L "${_r}" ]] || return 0
  if [[ -L "${_r}" || ! -d "${_r}" ]]; then
    stamp::_record . "${_r}"
    return 0
  fi
  while IFS= read -r -d '' _p; do
    stamp::_record "${_p#"${_r%/}"/}" "${_p}"
  done < <(find "${_r}" -mindepth 1 ! -type d -print0 2>/dev/null)
}

# stamp::_tree_changes <root>
# Prints the changes of the files at <root>: "clean" when there is no
# record, else "sha256:" and the digest of the records.
stamp::_tree_changes() {
  local _d
  _d="$(stamp::_tree_records "${1}" | stamp::_digest)"
  # The digest of no record is the SHA-256 of no byte.
  if [[ "${_d}" == e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855 ]]; then
    printf 'clean'
  else
    printf 'sha256:%s' "${_d}"
  fi
}

# stamp::_physical_dir <dir>
# Prints the physical path of the directory <dir>, or nothing when <dir> is
# not a directory (the Go twin: physicalDir).
stamp::_physical_dir() {
  local _d="${1}"
  [[ -d "${_d}" ]] || return 0
  [[ "${_d}" == /* ]] || _d="${PWD%/}/${_d}"
  # The x keeps a line feed at the end of the path.
  _d="$(cd -P -- "${_d}" 2>/dev/null && pwd -P && printf x)" || return 0
  printf '%s' "${_d%?x}"
}

# stamp::version
# Prints the lo version of a stamp (the Go twin: StampVersion): the text of
# LOK8S_BINARY_VERSION, else of ${PATH_LOK8S}/VERSION ("dev" without the
# file), without the spaces around it and without a leading "v" before a
# digit, each byte that is not a visible ASCII character replaced by "?";
# "dev" when it is empty. The binary sets LOK8S_BINARY_VERSION to its own
# version each time it runs this tree (shimEnv in internal/cli/shim.go),
# so a routed lo build or lo deploy stamps and compares the version of the
# binary, as a Go command does. lo uses the value only when it has 1 to 64
# visible ASCII characters; else it reads the VERSION file. This function
# is the only reader of LOK8S_BINARY_VERSION (the Go test
# TestBinaryVersionEnvHasOneReader), and the value selects no code path.
# A direct run of the tree with the variable in the environment stamps
# that value.
stamp::version() {
  local LC_ALL=C _v="dev" _b="${LOK8S_BINARY_VERSION-}"
  if [[ "${_b}" =~ ^[!-~]{1,64}$ ]]; then
    _v="${_b}"
  elif [[ -f "${PATH_LOK8S}/VERSION" ]]; then
    _v="$(< "${PATH_LOK8S}/VERSION")"
  fi
  # [:space:] in the C locale: space, \t, \n, \v, \f and \r.
  _v="${_v#"${_v%%[![:space:]]*}"}"
  _v="${_v%"${_v##*[![:space:]]}"}"
  [[ ! "${_v}" =~ ^v[0-9] ]] || _v="${_v#v}"
  [[ -n "${_v}" ]] || _v=dev
  printf '%s' "${_v//[![:graph:]]/?}"
}

# stamp::store <domain>
# Sets _STAMP_STORE to the secret store of <domain>, as a build reads it
# (the store of the domain when it is a directory, else the flat store),
# and _STAMP_STORE_TEXT to its text for the secrets line: the path relative
# to the project when it is in the project, each control character replaced
# by "?" (the Go twin: stampStore).
stamp::store() {
  _STAMP_STORE="${PATH_CLUSTERS}/${1}/secrets"
  [[ -d "${_STAMP_STORE}" ]] || _STAMP_STORE="${PATH_SECRETS:-${PATH_BASE}/.secrets}"
  _STAMP_STORE_TEXT="$(stamp::_base_text "${_STAMP_STORE}")"
}

# stamp::_base_text <path>
# Prints the text of <path> in a message: the path relative to the project
# when it is in the project, each control character replaced by "?" (the
# Go twin: baseText).
stamp::_base_text() {
  local _t="${1}"
  if [[ "${_t}" == "${PATH_BASE}/"?* ]]; then
    _t="${_t#"${PATH_BASE}/"}"
  fi
  submodules::printable "${_t}"
}

# stamp::key_path <domain>
# Prints the path of the key of the build stamps of <domain> (the Go twin:
# StampKeyPath).
stamp::key_path() {
  printf '%s' "${PATH_CLUSTERS}/${1}/.artifacts.stamp.key"
}

# stamp::_read_key <path>
# Sets _STAMP_KEY to the stamp key at <path> (the Go twin: readStampKey): a
# regular file, not a link, with 64 hex digits and one optional line end.
# Returns 1 for each other entry.
stamp::_read_key() {
  [[ $- != *[xa]* ]] || { local -; set +xa; }  # a trace must not show a hash or the key
  local LC_ALL=C _raw
  _STAMP_KEY=""
  [[ -f "${1}" && ! -L "${1}" && -r "${1}" ]] || return 1
  # The Go twin reads at most 65 bytes.
  (( $(wc -c < "${1}" 2>/dev/null || echo 66) <= 65 )) || return 1
  [[ -z "$(tr -cd '\000' 2>/dev/null < "${1}" | tr '\000' x)" ]] || return 1
  _raw="$(cat -- "${1}" 2>/dev/null && printf x)" || return 1
  _raw="${_raw%x}"
  [[ "${_raw}" != *$'\n' ]] || _raw="${_raw%?}"
  [[ "${_raw}" =~ ^[0-9a-f]{64}$ ]] || return 1
  _STAMP_KEY="${_raw}"
}

# stamp::_ensure_key <path>
# Sets _STAMP_KEY to the stamp key at <path>, and makes it first when there
# is no entry at <path> (the Go twin: ensureStampKey): 32 random bytes as
# 64 hex digits and a line end, mode 0600, written to a temp file in the
# same folder and then linked to <path>. The link does not replace a key
# that another build made first; lo then reads that key. An entry at
# <path> that is not a valid key stays as it is. Returns 1 when lo cannot
# read or make the key.
stamp::_ensure_key() {
  [[ $- != *[xa]* ]] || { local -; set +xa; }  # a trace must not show a hash or the key
  local _k _tmp
  if [[ ! -e "${1}" && ! -L "${1}" ]]; then
    _k="$(od -An -tx1 -N32 /dev/urandom 2>/dev/null | tr -d ' \n')"
    [[ "${_k}" =~ ^[0-9a-f]{64}$ ]] || return 1
    _tmp="$(mktemp "${1}.XXXXXXXXXX" 2>/dev/null)" || return 1
    if ! { chmod 600 "${_tmp}" && printf '%s\n' "${_k}" > "${_tmp}"; } 2>/dev/null; then
      rm -f -- "${_tmp}"
      return 1
    fi
    ln -- "${_tmp}" "${1}" 2>/dev/null || true
    rm -f -- "${_tmp}"
  fi
  stamp::_read_key "${1}"
}

# stamp::_hmac <key>
# Prints the hex HMAC-SHA256 of stdin, with the text of the stamp key <key>
# (64 hex digits, so 64 bytes: the block size of SHA-256, which HMAC uses
# as it is) as the key. The pads are \xHH escapes for the printf builtin,
# so the key is in no argument of a command that another process can see.
stamp::_hmac() {
  [[ $- != *[xa]* ]] || { local -; set +xa; }  # a trace must not show a hash or the key
  local LC_ALL=C _k="${1}" _i _c _ipad="" _opad="" _inner
  for (( _i = 0; _i < ${#_k}; _i++ )); do
    printf -v _c '%d' "'${_k:_i:1}"
    printf -v _ipad '%s\\x%02x' "${_ipad}" $(( _c ^ 0x36 ))
    printf -v _opad '%s\\x%02x' "${_opad}" $(( _c ^ 0x5c ))
  done
  # shellcheck disable=SC2059 # the formats are \xHH escapes only
  _inner="$( { printf "${_ipad}"; cat; } | stamp::_sum)" || return 1
  [[ "${_inner}" =~ ^[0-9a-f]{64}$ ]] || return 1
  # shellcheck disable=SC2059 # the formats are \xHH escapes only
  { printf "${_opad}"; printf "$(printf '%s' "${_inner}" | sed 's/../\\x&/g')"; } | stamp::_sum
}

# stamp::store_mac <store> <key>
# Prints the keyed digest of the store <store> (the Go twin: storeMAC): the
# HMAC-SHA256 with the stamp key <key> (stamp::_hmac) of the records of
# each entry under the store that is not a directory, sorted by their
# bytes, from its physical path when it is a directory.
stamp::store_mac() {
  [[ $- != *[xa]* ]] || { local -; set +xa; }  # a trace must not show a hash or the key
  local _r
  _r="$(stamp::_physical_dir "${1}")"
  stamp::_tree_records "${_r:-${1}}" | LC_ALL=C sort -z | stamp::_hmac "${2}"
}

# stamp::_service_dirs
# Sets _STAMP_SERVICE_DIRS to the directories of the services of the
# project (the Go twin: serviceDirs): for each file services.yaml and
# services.*.yaml in ${PATH_BASE}, and each document of it, the directory
# ./<name> of each key of the services map, and the value of its path key
# when that is a string that is not empty. A file that does not parse adds
# nothing. A relative directory is relative to the project directory.
stamp::_service_dirs() {
  local LC_ALL=C _f _d _out
  local -a _lines
  _STAMP_SERVICE_DIRS=()
  for _f in "${PATH_BASE}/services.yaml" "${PATH_BASE}"/services.*.yaml; do
    [[ -f "${_f}" ]] || continue
    # shellcheck disable=SC2016
    # In yq, "," binds looser than "|": the parentheses keep the path
    # branch on the entry, not on the document. -N prints no "---" line
    # between the documents of a file.
    _out="$(yq -r -N '.services | select(tag == "!!map") | to_entries | .[] | select(.key != "<<" and .key != "") | (("./" + (.key | tostring)), (.value | select(tag == "!!map") | .path | select(tag == "!!str" and . != "")))' "${_f}" 2>/dev/null)" || continue
    mapfile -t _lines <<< "${_out}"
    for _d in "${_lines[@]}"; do
      [[ -n "${_d}" ]] || continue
      [[ "${_d}" == /* ]] || _d="${PATH_BASE}/${_d}"
      submodules::_has "${_d}" "${_STAMP_SERVICE_DIRS[@]+"${_STAMP_SERVICE_DIRS[@]}"}" || _STAMP_SERVICE_DIRS+=("${_d}")
    done
  done
}

# stamp::_roots
# Sets _STAMP_ROOTS to the input directories of a render whose checkout the
# source identity reads, when it is not the checkout of the project
# (the Go twin: stampRoots): PATH_CLUSTERS, PATH_LOK8S and each service
# directory.
stamp::_roots() {
  local _STAMP_SERVICE_DIRS
  stamp::_service_dirs
  _STAMP_ROOTS=("${PATH_CLUSTERS}" "${PATH_LOK8S}" "${_STAMP_SERVICE_DIRS[@]+"${_STAMP_SERVICE_DIRS[@]}"}")
}

# stamp::_excluded <path>
# Returns 0 when the physical path <path> does not count for the source
# identity (the Go twin: stampExclude). Each one is an exact path that lo
# writes, never a pattern: the secret store (_STAMP_STORE_PHYS) and the
# flat store .secrets of the project (_STAMP_FLAT_PHYS), and below
# PATH_CLUSTERS (_STAMP_CLUSTERS_PHYS) the file .active (lo use) and, for
# each domain folder (a name that the domain name rule allows), the
# artifact, its stamp, the split folder artifacts/ and the store secrets/
# (and each path below the two). Each domain is left out, so that a build
# of one domain does not change the identity of another. The temp files of
# a build need no exclusion. The build makes the artifact temp
# clusters/<domain>/tmp.* after the first identity read and removes it
# before the second one. It makes the temp file of the stamp and the split
# folders .artifacts-tmp.* and .artifacts-stage.* after the second one.
stamp::_excluded() {
  local LC_ALL=C _p="${1}" _rel _name _rest _d
  for _d in "${_STAMP_STORE_PHYS:-}" "${_STAMP_FLAT_PHYS:-}"; do
    [[ -n "${_d}" ]] || continue
    if [[ "${_p}" == "${_d}" || "${_p}" == "${_d}/"* ]]; then
      return 0
    fi
  done
  [[ -n "${_STAMP_CLUSTERS_PHYS}" && "${_p}" == "${_STAMP_CLUSTERS_PHYS}/"* ]] || return 1
  _rel="${_p#"${_STAMP_CLUSTERS_PHYS}"/}"
  _rel="${_rel%/}"
  [[ "${_rel}" != .active ]] || return 0
  [[ "${_rel}" == */* ]] || return 1
  _name="${_rel%%/*}" _rest="${_rel#*/}"
  [[ "${_name}" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] || return 1
  case "${_rest}" in
    artifacts.yaml|artifacts.yaml.stamp|.artifacts.stamp.key|artifacts|artifacts/*|secrets|secrets/*) return 0 ;;
  esac
  return 1
}

# stamp::_status_paths <field...>
# Sets _STAMP_SP to the paths of the tracked changes in the fields of git
# status --porcelain=v2 -z: the path of each change entry of a file (sub
# field "N..."), and the origPath of such a rename entry, in the order of
# the output (the fields as submodules::parse_status reads them).
stamp::_status_paths() {
  _STAMP_SP=()
  local -a _fl=("$@") _fields
  local _i _j _n _typ _rest _orig
  for (( _i = 0; _i < ${#_fl[@]}; _i++ )); do
    [[ "${_fl[_i]}" == *" "* ]] || continue
    _typ="${_fl[_i]%% *}" _rest="${_fl[_i]#* }" _orig=""
    case "${_typ}" in
      1) _n=7 ;;
      2) _n=8; _i=$(( _i + 1 )); _orig="${_fl[_i]:-}" ;;
      u) _n=9 ;;
      *) continue ;;
    esac
    _fields=()
    for (( _j = 0; _j < _n; _j++ )); do
      [[ "${_rest}" == *" "* ]] || continue 2
      _fields+=("${_rest%% *}")
      _rest="${_rest#* }"
    done
    [[ ${#_fields[0]} -eq 2 && ${#_fields[1]} -eq 4 && -n "${_rest}" ]] || continue
    [[ "${_fields[1]:0:1}" == N ]] || continue
    _STAMP_SP+=("${_rest}")
    [[ -z "${_orig}" ]] || _STAMP_SP+=("${_orig}")
  done
  return 0
}

# stamp::_path <path>
# Prints the source path of the repository at the physical <path>: relative
# to the project directory (submodules::_from_project), each control
# character replaced by "?".
stamp::_path() {
  local _SUBMODULES_REL
  submodules::_from_project "${1#/}"
  submodules::printable "${_SUBMODULES_REL}"
}

# stamp::_repo <top>
# Reads the repository whose work tree is <top>, and its submodules (the Go
# twin: identityReader.repo): appends to _srcs of stamp::identity the
# source of <top>, then the source of each submodule in the order of the
# index, each nested one after the submodule that holds it. Returns 1 when
# a git call failed, or when a link leads to a directory outside the
# checkout (_STAMP_ID_ERR holds the text).
stamp::_repo() {
  local _top="${1}" _head _p _i _l _pin _changes _r _SUBMODULES_LINK
  local -a _rec=() _paths=() _keep=() _links=() _pins=() _lrec=()
  local -A _seen=() _lseen=()
  _STAMP_READ["${_top}"]=1
  if submodules::_git "${_top}" rev-parse --verify -q HEAD; then
    _head="$(< "${_SUBMODULES_TMP}/out")"
  elif [[ "${_SUBMODULES_GIT_RC}" == 1 && -z "${_SUBMODULES_GIT_ERR}" ]]; then
    # No commit: rev-parse -q exits 1 and prints nothing.
    _head=none
    _SUBMODULES_GIT_RC=0 _SUBMODULES_GIT_DIR=""
  else
    return 1
  fi
  submodules::_git "${_top}" status --porcelain=v2 -z --ignore-submodules=all --untracked-files=no --no-renames || return 1
  mapfile -d '' -t _rec < "${_SUBMODULES_TMP}/out"
  stamp::_status_paths "${_rec[@]+"${_rec[@]}"}"
  _paths+=("${_STAMP_SP[@]+"${_STAMP_SP[@]}"}")
  submodules::_git "${_top}" ls-files --stage -v -z || return 1
  _rec=()
  mapfile -d '' -t _rec < "${_SUBMODULES_TMP}/out"
  submodules::parse_index "${_rec[@]+"${_rec[@]}"}"
  _links=("${_SUBMODULES_PI_LINKS[@]+"${_SUBMODULES_PI_LINKS[@]}"}")
  _pins=("${_SUBMODULES_PI_PINS[@]+"${_SUBMODULES_PI_PINS[@]}"}")
  local -a _symlinks=("${_SUBMODULES_PI_SYMLINKS[@]+"${_SUBMODULES_PI_SYMLINKS[@]}"}")
  _paths+=("${_SUBMODULES_PI_ASSUMED[@]+"${_SUBMODULES_PI_ASSUMED[@]}"}")
  for _p in "${_SUBMODULES_PI_SKIPPED[@]+"${_SUBMODULES_PI_SKIPPED[@]}"}"; do
    if [[ -e "${_top%/}/${_p}" || -L "${_top%/}/${_p}" ]]; then _paths+=("${_p}"); fi
  done
  submodules::_git "${_top}" ls-files --others -z --exclude-standard || return 1
  _rec=()
  mapfile -d '' -t _rec < "${_SUBMODULES_TMP}/out"
  _paths+=("${_rec[@]+"${_rec[@]}"}")
  submodules::_git "${_top}" ls-files --others -z -- ':(glob)**/.gitignore' || return 1
  _rec=()
  mapfile -d '' -t _rec < "${_SUBMODULES_TMP}/out"
  _paths+=("${_rec[@]+"${_rec[@]}"}")
  for _p in "${_paths[@]+"${_paths[@]}"}"; do
    [[ -n "${_p}" && -z "${_seen["${_p}"]:-}" ]] || continue
    ! stamp::_excluded "${_top%/}/${_p}" || continue
    _seen["${_p}"]=1
    _keep+=("${_p}")
  done
  # The target of each link: each tracked link, and each path above that
  # is a link.
  for _p in "${_symlinks[@]+"${_symlinks[@]}"}" "${_paths[@]+"${_paths[@]}"}"; do
    [[ -n "${_p}" && -z "${_lseen["${_p}"]:-}" ]] || continue
    _lseen["${_p}"]=1
    ! stamp::_excluded "${_top%/}/${_p%/}" || continue
    [[ -L "${_top%/}/${_p%/}" ]] || continue
    stamp::_link_record "${_p%/}" "${_top%/}/${_p%/}" || return 1
    [[ -z "${_STAMP_LR}" ]] || _lrec+=("${_STAMP_LR}")
  done
  _changes=clean
  if (( ${#_keep[@]} + ${#_lrec[@]} > 0 )); then
    _changes="sha256:$( {
      for _p in "${_keep[@]+"${_keep[@]}"}"; do stamp::_record "${_p}" "${_top%/}/${_p}"; done
      for _r in "${_lrec[@]+"${_lrec[@]}"}"; do printf '%s\0' "${_r}"; done
    } | stamp::_digest)"
  fi
  _srcs+=("$(stamp::_path "${_top}") ${_head} ${_changes}")
  for (( _i = 0; _i < ${#_links[@]}; _i++ )); do
    _l="${_top%/}/${_links[_i]}"
    [[ -z "${_STAMP_READ["${_l}"]:-}" ]] || continue
    _pin="${_pins[_i]:-none}"
    submodules::_link_state "${_l}"
    case "${_SUBMODULES_LINK}" in
      1) stamp::_repo "${_l}" || return 1 ;;
      0)
        _STAMP_READ["${_l}"]=1
        _srcs+=("$(stamp::_path "${_l}") ${_pin} uninitialized")
        ;;
      *)
        _STAMP_READ["${_l}"]=1
        _srcs+=("$(stamp::_path "${_l}") ${_pin} $(stamp::_tree_changes "${_l}")")
        ;;
    esac
  done
  return 0
}

# stamp::_physical_file <path>
# Prints the physical path of the file that <path> (an absolute path) leads
# to: each link of the last part followed, each directory resolved
# (stamp::_physical_dir). Prints nothing when a link does not resolve.
stamp::_physical_file() {
  local _f="${1}" _t _d _i
  for (( _i = 0; _i < 64; _i++ )); do
    [[ -L "${_f}" ]] || break
    # The x keeps a line feed at the end of the link text.
    _t="$(readlink -- "${_f}" && printf x)" || return 0
    _t="${_t%?x}"
    [[ "${_t}" == /* ]] || _t="${_f%/*}/${_t}"
    _f="${_t}"
  done
  [[ ! -L "${_f}" ]] || return 0
  _d="${_f%/*}"
  _d="$(stamp::_physical_dir "${_d:-/}")"
  [[ -n "${_d}" ]] || return 0
  printf '%s/%s' "${_d%/}" "${_f##*/}"
}

# stamp::_in_tops <path>
# Returns 0 when the physical path <path> is in a checkout that the
# identity reads (_STAMP_TOPS; the Go twin: identityReader.inCheckout).
stamp::_in_tops() {
  local _t
  for _t in "${_STAMP_TOPS[@]+"${_STAMP_TOPS[@]}"}"; do
    if [[ "${_t}" == / || "${1}" == "${_t}" || "${1}" == "${_t}/"* ]]; then
      return 0
    fi
  done
  return 1
}

# stamp::_link_record <name> <path>
# Sets _STAMP_LR to the record of the target of the link at <path>, by the
# name <name> (the Go twin: linkRecord), when the link leads to a regular
# file outside each checkout that the identity reads (_STAMP_TOPS):
# "<name><TAB>target<TAB><id>" (the NUL byte comes with the digest), with
# the id of that file (stamp::_file_id). _STAMP_LR is "" for a link that
# leads to nothing, to a file or a directory in a checkout that the
# identity reads (it counts there), or to an entry of another type.
# Returns 1 and sets _STAMP_ID_ERR for a link that leads to a directory
# outside these checkouts: lo cannot fingerprint that directory.
stamp::_link_record() {
  [[ $- != *[xa]* ]] || { local -; set +xa; }  # a trace must not show a hash or the key
  local _target
  _STAMP_LR=""
  if [[ -f "${2}" ]]; then
    _target="$(stamp::_physical_file "${2}")"
    if [[ -n "${_target}" ]] && ! stamp::_in_tops "${_target}"; then
      _STAMP_LR="${1}"$'\t'"target"$'\t'"$(stamp::_file_id "${2}")"
    fi
    return 0
  fi
  [[ -d "${2}" ]] || return 0
  _target="$(stamp::_physical_dir "${2}")"
  [[ -n "${_target}" ]] || return 0
  ! stamp::_in_tops "${_target}" || return 0
  _STAMP_ID_ERR="the link $(stamp::_path "${2}") leads to the directory $(submodules::printable "${_target}") outside the checkout"
  return 1
}

# stamp::identity <dir> <store>
# Reads the source identity of the project directory <dir>, with the root
# directories of stamp::_roots and the store <store> left out (the Go twin:
# submodules.ReadIdentity with the options of build.readIdentity). Sets
# _STAMP_GIT (1: <dir> is in a git checkout), _STAMP_PROJECT (the path of
# <dir> relative to the top of its checkout: "." at the top, "none" in no
# checkout) and _STAMP_SOURCES ("<path>
# <head> <changes>" for each repository: the checkout of the project first,
# ". none none" when <dir> is in no checkout, then each other repository in
# the byte order of its path). Returns 1 when a git call failed or a link
# leads to a directory outside the checkout (stamp::_identity_failure
# prints the text).
stamp::identity() {
  [[ $- != *[xa]* ]] || { local -; set +xa; }  # a trace must not show a hash or the key
  local LC_ALL=C _project _ptop="" _rc=0 _s _t _line _SUBMODULES_FT_DIR _SUBMODULES_FT_TOP
  local _STAMP_CLUSTERS_PHYS _STAMP_STORE_PHYS _STAMP_FLAT_PHYS _STAMP_LR _SUBMODULES_TMP _SUBMODULES_IN
  local -a _extra=() _srcs=() _sorted=() _STAMP_ROOTS=() _STAMP_TOPS=()
  local -A _STAMP_READ=()
  _STAMP_GIT=0 _STAMP_PROJECT=none _STAMP_SOURCES=() _STAMP_ID_ERR=""
  _SUBMODULES_GIT_RC=0 _SUBMODULES_GIT_ERR="" _SUBMODULES_GIT_DIR=""
  submodules::_find_top "${1}" || _rc=$?
  if (( _rc == 1 )); then
    _STAMP_SOURCES=(". none none")
    return 0
  fi
  _project="${_SUBMODULES_FT_DIR}"
  (( _rc != 0 )) || _ptop="${_SUBMODULES_FT_TOP:-/}"
  if [[ "${_project}" == "${_ptop}" ]]; then
    _STAMP_PROJECT=.
  elif [[ -n "${_ptop}" ]]; then
    _STAMP_PROJECT="$(submodules::printable "${_project#"${_ptop%/}"/}")"
  fi
  _STAMP_CLUSTERS_PHYS="$(stamp::_physical_dir "${PATH_CLUSTERS}")"
  _STAMP_STORE_PHYS="$(stamp::_physical_dir "${2}")"
  _STAMP_FLAT_PHYS="$(stamp::_physical_dir "${PATH_BASE}/.secrets")"
  stamp::_roots
  for _s in "${_STAMP_ROOTS[@]}"; do
    submodules::_find_top "${_s}" || continue
    _t="${_SUBMODULES_FT_TOP:-/}"
    if [[ "${_t}" != "${_ptop}" ]]; then
      submodules::_has "${_t}" "${_extra[@]+"${_extra[@]}"}" || _extra+=("${_t}")
    fi
  done
  [[ -z "${_ptop}" ]] || _STAMP_TOPS+=("${_ptop}")
  _STAMP_TOPS+=("${_extra[@]+"${_extra[@]}"}")
  _SUBMODULES_IN="${_project#/}"
  if ! _SUBMODULES_TMP="$(mktemp -d)"; then
    _SUBMODULES_GIT_RC=1 _SUBMODULES_GIT_ERR="lo cannot make a temporary directory"
    return 1
  fi
  if [[ -n "${_ptop}" ]]; then
    _STAMP_GIT=1
    if ! stamp::_repo "${_ptop}"; then
      rm -rf -- "${_SUBMODULES_TMP}"
      return 1
    fi
  else
    _srcs=(". none none")
  fi
  for _t in "${_extra[@]+"${_extra[@]}"}"; do
    [[ -z "${_STAMP_READ["${_t}"]:-}" ]] || continue
    if ! stamp::_repo "${_t}"; then
      rm -rf -- "${_SUBMODULES_TMP}"
      return 1
    fi
  done
  rm -rf -- "${_SUBMODULES_TMP}"
  # The others in the byte order of their paths: a unit separator (below
  # each byte of a path, which has no control character) after the path
  # sorts a path before each longer path that starts with it.
  if (( ${#_srcs[@]} > 1 )); then
    mapfile -t _sorted < <(for _line in "${_srcs[@]:1}"; do
      _s="${_line% * *}"
      printf '%s\037%s\n' "${_s}" "${_line:${#_s}+1}"
    done | LC_ALL=C sort)
  fi
  _STAMP_SOURCES=("${_srcs[0]}")
  for _line in "${_sorted[@]+"${_sorted[@]}"}"; do
    _STAMP_SOURCES+=("${_line%%$'\037'*} ${_line#*$'\037'}")
  done
  return 0
}

# stamp::_identity_failure
# Prints the text of the failure of stamp::identity: the link that lo
# cannot fingerprint (_STAMP_ID_ERR), else the git call that failed
# (submodules::git_failure).
stamp::_identity_failure() {
  if [[ -n "${_STAMP_ID_ERR:-}" ]]; then
    printf '%s' "${_STAMP_ID_ERR}"
  else
    submodules::git_failure
  fi
}

# stamp::begin <domain> <no-secrets>
# The stamp part of one lo build, before the render (the Go twin:
# beginStamp): sets _STAMP_B_STORE, _STAMP_B_TEXT, _STAMP_B_KEY (the stamp
# key; the build makes it the first time) and _STAMP_B_KEY_RC (1 when lo
# cannot read or make it), _STAMP_B_STORE_SUM (the keyed digest of the
# store; the three are empty for a --no-secrets build), _STAMP_B_RC (0, or
# 1 when a git call failed: _STAMP_B_ERR holds the text), _STAMP_B_PROJECT
# and _STAMP_B_SOURCES (the source identity).
stamp::begin() {
  [[ $- != *[xa]* ]] || { local -; set +xa; }  # a trace must not show a hash or the key
  local _STAMP_STORE _STAMP_STORE_TEXT _STAMP_GIT _STAMP_PROJECT _STAMP_ID_ERR _STAMP_KEY
  local -a _STAMP_SOURCES=()
  stamp::store "${1}"
  _STAMP_B_STORE="${_STAMP_STORE}" _STAMP_B_TEXT="${_STAMP_STORE_TEXT}" _STAMP_B_NOSECRETS="${2:-0}"
  _STAMP_B_RC=0 _STAMP_B_ERR="" _STAMP_B_PROJECT="" _STAMP_B_SOURCES=() _STAMP_B_STORE_SUM=""
  _STAMP_B_KEY_RC=0
  _STAMP_B_KEY=""
  if (( ! _STAMP_B_NOSECRETS )); then
    if stamp::_ensure_key "$(stamp::key_path "${1}")"; then
      _STAMP_B_KEY="${_STAMP_KEY}"
      _STAMP_B_STORE_SUM="$(stamp::store_mac "${_STAMP_B_STORE}" "${_STAMP_B_KEY}")"
    else
      _STAMP_B_KEY_RC=1
    fi
  fi
  if stamp::identity "${PATH_BASE}" "${_STAMP_B_STORE}"; then
    _STAMP_B_PROJECT="${_STAMP_PROJECT}" _STAMP_B_SOURCES=("${_STAMP_SOURCES[@]}")
  else
    _STAMP_B_RC=1 _STAMP_B_ERR="$(stamp::_identity_failure)"
  fi
}

# stamp::finish <domain> <artifact> <docs> <sum>
# The stamp part of one lo build, after the artifact is in place (the Go
# twin: stampBuild.finish): writes the stamp of <artifact>, whose bytes
# have the hex SHA-256 <sum> (stamp::file_sum of the render, before the
# mv), when the source identity and the digest of the store after the
# render are the ones before it. Else, and when lo cannot read the identity
# or write the stamp, it removes the old stamp and prints one [warn] line:
# lo deploy then refuses the artifact until the next build. An entry at the
# path of the stamp that is not a regular file (a link, a folder, a named
# pipe) stays as it is: it writes no stamp and warns. It never fails the
# build. It also warns when git does not ignore the stamp or the stamp key.
# Returns 0.
stamp::finish() {
  [[ $- != *[xa]* ]] || { local -; set +xa; }  # a trace must not show a hash or the key
  local _d="${1}" _docs="${3}" _sum="${4:-}" _path="${2}.stamp" _tmp _i _rc=0
  local _STAMP_GIT _STAMP_PROJECT _STAMP_ID_ERR _err
  local -a _STAMP_SOURCES=()
  # mv puts the file into a folder that a link at the path leads to, and
  # lo build writes over a regular file only: the entry can be the work of
  # a person.
  if [[ -L "${_path}" ]] || [[ -e "${_path}" && ! -f "${_path}" ]]; then
    warn "lo build: the build stamp ${_path} is not a regular file, so lo build did not write over it. Remove it, then run lo build again. Until then, lo deploy refuses this artifact."
    return 0
  fi
  if (( _STAMP_B_RC != 0 )); then
    rm -f -- "${_path}"
    warn "lo build: lo cannot read the state of the checkout (${_STAMP_B_ERR}), so it wrote no build stamp. lo deploy refuses this artifact until the next lo build."
    return 0
  fi
  if ! stamp::identity "${PATH_BASE}" "${_STAMP_B_STORE}"; then
    _err="$(stamp::_identity_failure)"
    rm -f -- "${_path}"
    warn "lo build: lo cannot read the state of the checkout (${_err}), so it wrote no build stamp. lo deploy refuses this artifact until the next lo build."
    return 0
  fi
  if (( _STAMP_B_KEY_RC )); then
    rm -f -- "${_path}"
    warn "lo build: lo cannot read or make the stamp key $(stamp::_base_text "$(stamp::key_path "${_d}")"), so it wrote no build stamp. lo deploy refuses this artifact until the next lo build."
    return 0
  fi
  if [[ "${_STAMP_PROJECT}" != "${_STAMP_B_PROJECT}" || "${#_STAMP_SOURCES[@]}" != "${#_STAMP_B_SOURCES[@]}" ]]; then
    _rc=1
  else
    for (( _i = 0; _i < ${#_STAMP_SOURCES[@]}; _i++ )); do
      [[ "${_STAMP_SOURCES[_i]}" == "${_STAMP_B_SOURCES[_i]}" ]] || { _rc=1; break; }
    done
  fi
  if (( _rc )); then
    rm -f -- "${_path}"
    warn "lo build: the checkout changed while lo build ran, so it wrote no build stamp. lo deploy refuses this artifact until the next lo build."
    return 0
  fi
  # A store that changed during the render: the render can hold a value
  # that the store does not hold now.
  if (( ! _STAMP_B_NOSECRETS )) && [[ "$(stamp::store_mac "${_STAMP_B_STORE}" "${_STAMP_B_KEY}")" != "${_STAMP_B_STORE_SUM}" ]]; then
    rm -f -- "${_path}"
    warn "lo build: the secret store ${_STAMP_B_TEXT} changed while lo build ran, so it wrote no build stamp. lo deploy refuses this artifact until the next lo build."
    return 0
  fi
  if [[ -n "${_sum}" ]] && _tmp="$(mktemp "${_path}.XXXXXXXXXX" 2>/dev/null)"; then
    if ! {
      chmod 600 "${_tmp}" \
        && {
          printf '%s\nstamp 1\n' "$(stamp::_comment)"
          printf 'domain %s\nartifact sha256:%s %s\nbuilt %s\nlo %s\n' "${_d}" "${_sum}" "${_docs}" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(stamp::version)"
          if (( _STAMP_B_NOSECRETS )); then
            printf 'secrets none\n'
          else
            printf 'secrets %s hmac-sha256:%s\n' "${_STAMP_B_TEXT}" "${_STAMP_B_STORE_SUM}"
          fi
          printf 'project %s\n' "${_STAMP_PROJECT}"
          printf 'source %s\n' "${_STAMP_SOURCES[@]}"
        } > "${_tmp}" \
        && mv -f -- "${_tmp}" "${_path}"
    } 2>/dev/null; then
      rm -f -- "${_tmp}"
      _rc=1
    fi
  else
    _rc=1
  fi
  if (( _rc )); then
    rm -f -- "${_path}"
    warn "lo build: lo cannot write the build stamp ${_path}, so lo deploy refuses this artifact until the next lo build."
    return 0
  fi
  (( _STAMP_GIT )) || return 0
  # git check-ignore: a stamp in a commit is the stamp of another checkout,
  # and the key belongs to one checkout. lo checks the key only when it is
  # there (a --no-secrets build makes no key). A git that fails prints
  # nothing for that file.
  local _key _names="" _globs=""
  if stamp::_not_ignored "${_path}"; then
    _names="$(stamp::_base_text "${_path}")" _globs='"**/clusters/*/artifacts.yaml.stamp"'
  fi
  _key="$(stamp::key_path "${_d}")"
  if [[ -e "${_key}" || -L "${_key}" ]] && stamp::_not_ignored "${_key}"; then
    _names+="${_names:+ and }$(stamp::_base_text "${_key}")"
    _globs+="${_globs:+ and }\"**/clusters/*/.artifacts.stamp.key\""
  fi
  [[ -z "${_names}" ]] || warn "lo build: git does not ignore ${_names}. Add ${_globs} to .gitignore."
  return 0
}

# stamp::_not_ignored <path>
# Returns 0 when git does not ignore <path> (git check-ignore exits 1 with
# no message). Returns 1 when git ignores it, when <path> is in no checkout
# or is the top of one, and when git fails (the Go twin:
# submodules.Ignored).
stamp::_not_ignored() {
  local _SUBMODULES_FT_DIR _SUBMODULES_FT_TOP _SUBMODULES_TMP _SUBMODULES_GIT_RC _SUBMODULES_GIT_ERR _SUBMODULES_GIT_DIR _rc=0
  submodules::_find_top "${1}" || return 1
  [[ "${_SUBMODULES_FT_DIR}" != "${_SUBMODULES_FT_TOP:-/}" ]] || return 1
  _SUBMODULES_TMP="$(mktemp -d)" || return 1
  submodules::_git "${_SUBMODULES_FT_TOP:-/}" check-ignore -q -- "${_SUBMODULES_FT_DIR#"${_SUBMODULES_FT_TOP}"/}" || _rc=1
  rm -rf -- "${_SUBMODULES_TMP}"
  (( _rc )) && [[ "${_SUBMODULES_GIT_RC}" == 1 && -z "${_SUBMODULES_GIT_ERR}" ]]
}

# stamp::parse <file>
# Reads the stamp <file> (the Go twin: ParseStamp). Sets _STAMP_P_DOMAIN,
# _STAMP_P_ARTIFACT (the hex), _STAMP_P_BUILT, _STAMP_P_LO, _STAMP_P_STORE
# ("" for secrets none), _STAMP_P_STORE_SUM, _STAMP_P_PROJECT and
# _STAMP_P_SOURCES ("<path> <head> <changes>", in the order of the file);
# or _STAMP_REASON, the text of the refusal of lo deploy, and returns 1.
# The rules: a regular file, not a link; lo can read it (once, into a
# private copy); no NUL byte; each line ends with a line end; the comment
# line, then the fixed lines in their order, then one source line or more,
# in the byte order of their paths after the first one; nothing else.
stamp::parse() {
  local LC_ALL=C _file="${1}" _raw _i _n _line _key _want _prev _p _copy
  local -a _lines=() _keys=(comment stamp domain artifact built lo secrets project source)
  local _re_domain='^domain ([!-~]+)$'
  local _re_artifact='^artifact sha256:([0-9a-f]{64}) (0|[1-9][0-9]{0,8})$'
  local _re_built='^built ([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z)$'
  local _re_lo='^lo ([!-~]+)$'
  local _re_secrets='^secrets (.+) hmac-sha256:([0-9a-f]{64})$'
  local _re_project='^project (.+)$'
  local _re_source='^source (.+) (none|[0-9a-f]{40}|[0-9a-f]{64}) (clean|none|uninitialized|sha256:[0-9a-f]{64})$'
  _STAMP_REASON="" _STAMP_P_DOMAIN="" _STAMP_P_ARTIFACT="" _STAMP_P_BUILT="" _STAMP_P_LO=""
  _STAMP_P_STORE="" _STAMP_P_STORE_SUM="" _STAMP_P_PROJECT="" _STAMP_P_SOURCES=()
  # lo build writes a regular file. A read of a named pipe blocks.
  if [[ -L "${_file}" ]] || [[ -e "${_file}" && ! -f "${_file}" ]]; then
    _STAMP_REASON="it is not a regular file"
    return 1
  fi
  if [[ ! -f "${_file}" || ! -r "${_file}" ]]; then
    _STAMP_REASON="lo cannot read it"
    return 1
  fi
  # One read of the file into a private copy: the NUL check and the read
  # see the same bytes, also when the file changes in the meantime.
  if ! _copy="$(mktemp 2>/dev/null)"; then
    _STAMP_REASON="lo cannot read it"
    return 1
  fi
  if ! cat -- "${_file}" 2>/dev/null > "${_copy}"; then
    rm -f -- "${_copy}"
    _STAMP_REASON="lo cannot read it"
    return 1
  fi
  # bash cannot hold a NUL byte in a variable: a stamp with one is refused
  # first, as in the Go twin.
  if [[ -n "$(tr -cd '\000' 2>/dev/null < "${_copy}" | tr '\000' x)" ]]; then
    rm -f -- "${_copy}"
    _STAMP_REASON="it holds a NUL byte"
    return 1
  fi
  _raw="$(cat -- "${_copy}" 2>/dev/null && printf x)" || _raw=""
  rm -f -- "${_copy}"
  if [[ "${_raw}" != *x ]]; then
    _STAMP_REASON="lo cannot read it"
    return 1
  fi
  _raw="${_raw%x}"
  if [[ -n "${_raw}" && "${_raw}" != *$'\n' ]]; then
    _STAMP_REASON="the last line has no line end"
    return 1
  fi
  [[ -z "${_raw}" ]] || mapfile -t _lines < <(printf '%s' "${_raw}")
  for (( _i = 0; _i < ${#_keys[@]}; _i++ )); do
    _want="${_keys[_i]}"
    if (( _i >= ${#_lines[@]} )); then
      _STAMP_REASON="it ends before the ${_want} line"
      return 1
    fi
    _line="${_lines[_i]}"
    if (( _i == 0 )); then
      if [[ "${_line}" != "$(stamp::_comment)" ]]; then
        _STAMP_REASON="line 1 is not the comment of a build stamp"
        return 1
      fi
      continue
    fi
    [[ "${_want}" != source ]] || break
    _key="${_line%% *}"
    if [[ "${_key}" != "${_want}" ]]; then
      _STAMP_REASON="line $(( _i + 1 )): expected the ${_want} line"
      return 1
    fi
    _STAMP_REASON="line $(( _i + 1 )): the ${_want} value is not valid"
    case "${_want}" in
      stamp) [[ "${_line}" == "stamp 1" ]] || return 1 ;;
      domain) [[ "${_line}" =~ ${_re_domain} ]] || return 1; _STAMP_P_DOMAIN="${BASH_REMATCH[1]}" ;;
      artifact) [[ "${_line}" =~ ${_re_artifact} ]] || return 1; _STAMP_P_ARTIFACT="${BASH_REMATCH[1]}" ;;
      built) [[ "${_line}" =~ ${_re_built} ]] || return 1; _STAMP_P_BUILT="${BASH_REMATCH[1]}" ;;
      lo) [[ "${_line}" =~ ${_re_lo} ]] || return 1; _STAMP_P_LO="${BASH_REMATCH[1]}" ;;
      secrets)
        if [[ "${_line}" != "secrets none" ]]; then
          [[ "${_line}" =~ ${_re_secrets} ]] || return 1
          [[ "$(submodules::printable "${BASH_REMATCH[1]}")" == "${BASH_REMATCH[1]}" ]] || return 1
          _STAMP_P_STORE="${BASH_REMATCH[1]}" _STAMP_P_STORE_SUM="${BASH_REMATCH[2]}"
        fi
        ;;
      project)
        [[ "${_line}" =~ ${_re_project} ]] || return 1
        [[ "$(submodules::printable "${BASH_REMATCH[1]}")" == "${BASH_REMATCH[1]}" ]] || return 1
        _STAMP_P_PROJECT="${BASH_REMATCH[1]}"
        ;;
    esac
    _STAMP_REASON=""
  done
  _n=0
  for (( _i = 8; _i < ${#_lines[@]}; _i++ )); do
    _line="${_lines[_i]}"
    if [[ "${_line%% *}" != source ]]; then
      _STAMP_REASON="line $(( _i + 1 )): expected the source line"
      return 1
    fi
    if ! [[ "${_line}" =~ ${_re_source} ]] \
       || [[ "$(submodules::printable "${BASH_REMATCH[1]}")" != "${BASH_REMATCH[1]}" ]]; then
      _STAMP_REASON="line $(( _i + 1 )): the source value is not valid"
      return 1
    fi
    _p="${BASH_REMATCH[1]}"
    if (( _n > 1 )) && ! [[ "${_prev}" < "${_p}" ]]; then
      _STAMP_REASON="line $(( _i + 1 )): the source lines are not in the order of their paths"
      return 1
    fi
    _prev="${_p}" _n=$(( _n + 1 ))
    _STAMP_P_SOURCES+=("${_p} ${BASH_REMATCH[2]} ${BASH_REMATCH[3]}")
  done
  return 0
}

# stamp::_short <head>
# Prints the first 12 characters of a commit ("none" stays "none").
stamp::_short() { printf '%s' "${1:0:12}"; }

# stamp::check <domain> <artifact> <content> [<skip-sources>]
# The check of lo deploy (the Go twin: CheckStamp): compares the build
# stamp of the artifact <artifact> with <content> (the copy of the artifact
# that lo deploy applies), the lo version, the secret store and the
# checkout of today, and refuses the artifact on the first difference (one
# [error] line, return 1). The order: no stamp, a stamp that is not a
# regular file, a stamp that does not parse, another domain, another
# artifact, another lo, another store, the identity cannot be read, a stamp
# of a git build for a project in no checkout, another folder of the
# project in its checkout, another commit of the checkout of the project,
# other changes of it, another repository. A project in no checkout today
# gets one [warn] line in place of the compare of the folder and the
# sources, and the check passes, when lo build also ran in no checkout: lo
# cannot read a source there. A stamp of a git build refuses then (for
# example the copy of a checkout without its .git, or a copy of the
# artifact and its stamp): without a source to compare, the stamp proves
# nothing. A missing stamp refuses in each case. With <skip-sources> 1 (the
# Go twin: StampCheck.SkipSources), the check stops after the store and
# passes: it reads no checkout. lo hooks recreate and lo hooks apply use it,
# because a Tilt hook runs after an edit that no lo build saw yet.
stamp::check() {
  [[ $- != *[xa]* ]] || { local -; set +xa; }  # a trace must not show a hash or the key
  local LC_ALL=C _d="${1}" _a="${2}" _path="${2}.stamp" _when _sum _v _again _then _now _why _p _key
  local _STAMP_REASON _STAMP_P_DOMAIN _STAMP_P_ARTIFACT _STAMP_P_BUILT _STAMP_P_LO _STAMP_P_STORE _STAMP_P_STORE_SUM
  local _STAMP_P_PROJECT _STAMP_STORE _STAMP_STORE_TEXT _STAMP_GIT _STAMP_PROJECT _STAMP_ID_ERR _STAMP_KEY
  local -a _STAMP_P_SOURCES=() _STAMP_SOURCES=()
  _again="Run 'lo build --domain ${_d}' again."
  if [[ ! -e "${_path}" && ! -L "${_path}" ]]; then
    _when="$(date -u -r "${_a}" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)" || _when=""
    error "refusing to apply ${_d}: ${_a} has no build stamp (${_path}), so lo cannot tell which checkout built it (the file is from ${_when:-an unknown time}). Run 'lo build --domain ${_d}', then 'lo deploy --domain ${_d}' again."
    return 1
  fi
  # lo build writes a regular file, and never writes over another entry.
  if [[ -L "${_path}" || ! -f "${_path}" ]]; then
    error "refusing to apply ${_d}: the build stamp ${_path} is not a regular file. Remove it, then run 'lo build --domain ${_d}' again."
    return 1
  fi
  if ! stamp::parse "${_path}"; then
    error "refusing to apply ${_d}: the build stamp ${_path} does not parse (${_STAMP_REASON}). ${_again}"
    return 1
  fi
  if [[ "${_STAMP_P_DOMAIN}" != "${_d}" ]]; then
    error "refusing to apply ${_d}: the build stamp of ${_a} is for the domain ${_STAMP_P_DOMAIN}. ${_again}"
    return 1
  fi
  _sum="$(printf '%s' "${3}" | stamp::_sum)"
  if [[ "${_sum}" != "${_STAMP_P_ARTIFACT}" ]]; then
    error "refusing to apply ${_d}: ${_a} changed after lo build wrote it (sha256 ${_sum:0:12} now, ${_STAMP_P_ARTIFACT:0:12} in the stamp). ${_again}"
    return 1
  fi
  _v="$(stamp::version)"
  if [[ "${_v}" != "${_STAMP_P_LO}" ]]; then
    error "refusing to apply ${_d}: lo ${_STAMP_P_LO} built ${_a}, and this is lo ${_v}. ${_again}"
    return 1
  fi
  stamp::store "${_d}"
  if [[ -n "${_STAMP_P_STORE}" ]]; then
    _key="$(stamp::key_path "${_d}")"
    if ! stamp::_read_key "${_key}"; then
      error "refusing to apply ${_d}: lo cannot read the stamp key $(stamp::_base_text "${_key}"), so it cannot compare the secret store ${_STAMP_STORE_TEXT} with the build stamp of ${_a}. ${_again}"
      return 1
    fi
    if [[ "$(stamp::store_mac "${_STAMP_STORE}" "${_STAMP_KEY}")" != "${_STAMP_P_STORE_SUM}" ]]; then
      error "refusing to apply ${_d}: the secret store ${_STAMP_STORE_TEXT} changed after lo build made ${_a}. ${_again}"
      return 1
    fi
  fi
  [[ "${4:-0}" != 1 ]] || return 0
  if ! stamp::identity "${PATH_BASE}" "${_STAMP_STORE}"; then
    error "refusing to apply ${_d}: lo cannot read the state of the checkout ($(stamp::_identity_failure)), so it cannot compare it with the build stamp of ${_a}."
    return 1
  fi
  if (( ! _STAMP_GIT )); then
    # A build in no checkout writes "project none" and the one source line
    # ". none none" (the Go twin: Stamp.gitBuild). A project in a folder
    # named "none" of its checkout also writes "project none", but not
    # that source line.
    if [[ "${_STAMP_P_PROJECT}" != none || "${_STAMP_P_SOURCES[0]}" != ". none none" ]]; then
      local _gh="${_STAMP_P_SOURCES[0]% *}"
      _gh="${_gh##* }"
      error "refusing to apply ${_d}: lo build made ${_a} in a git checkout (at commit $(stamp::_short "${_gh}")), and the project is in no git checkout now, so lo cannot compare the sources. Deploy from the checkout that built it, or run 'lo build --domain ${_d}' again."
      return 1
    fi
    warn "lo deploy: ${_d} is not in a git checkout, so lo cannot tell which source built ${_a}."
    return 0
  fi
  if [[ "${_STAMP_P_PROJECT}" != "${_STAMP_PROJECT}" ]]; then
    error "refusing to apply ${_d}: lo build made ${_a} for the project in the folder ${_STAMP_P_PROJECT} of its checkout, and this project is in the folder ${_STAMP_PROJECT}. ${_again}"
    return 1
  fi
  _then="${_STAMP_P_SOURCES[0]}" _now="${_STAMP_SOURCES[0]}"
  # Each source is "<path> <head> <changes>": the last two have no space.
  local _th="${_then% *}" _nh="${_now% *}"
  _th="${_th##* }" _nh="${_nh##* }"
  if [[ "${_th}" != "${_nh}" ]]; then
    error "refusing to apply ${_d}: lo build made ${_a} at commit $(stamp::_short "${_th}") (${_STAMP_P_BUILT}), and the checkout is at $(stamp::_short "${_nh}") now. ${_again}"
    return 1
  fi
  if [[ "${_then}" != "${_now}" ]]; then
    error "refusing to apply ${_d}: the uncommitted changes of the checkout are not the ones lo build saw when it made ${_a} (at commit $(stamp::_short "${_th}")). ${_again}"
    return 1
  fi
  if stamp::_repo_diff; then
    error "refusing to apply ${_d}: the repository ${_STAMP_DIFF_PATH} changed after lo build made ${_a} (${_STAMP_DIFF_WHY}). ${_again}"
    return 1
  fi
  return 0
}

# stamp::_repo_diff
# Compares the sources after the first of _STAMP_P_SOURCES (the stamp) and
# _STAMP_SOURCES (now), both of stamp::check. Returns 0 and sets
# _STAMP_DIFF_PATH and _STAMP_DIFF_WHY for the first path, in byte order,
# whose source differs; returns 1 when none does.
stamp::_repo_diff() {
  local LC_ALL=C _line _p _rest _th _nh
  local -A _t=() _n=()
  local -a _paths=()
  for _line in "${_STAMP_P_SOURCES[@]:1}"; do
    _p="${_line% * *}"
    _t["${_p}"]="${_line:${#_p}+1}"
  done
  for _line in "${_STAMP_SOURCES[@]:1}"; do
    _p="${_line% * *}"
    _n["${_p}"]="${_line:${#_p}+1}"
  done
  mapfile -t _paths < <(for _p in "${!_t[@]}" "${!_n[@]}"; do printf '%s\n' "${_p}"; done | LC_ALL=C sort -u)
  for _p in "${_paths[@]+"${_paths[@]}"}"; do
    _STAMP_DIFF_PATH="${_p}"
    if [[ -z "${_n["${_p}"]+x}" ]]; then
      _STAMP_DIFF_WHY="lo build read it, and it is not there now"
      return 0
    fi
    if [[ -z "${_t["${_p}"]+x}" ]]; then
      _STAMP_DIFF_WHY="lo build did not read it"
      return 0
    fi
    _th="${_t["${_p}"]% *}" _nh="${_n["${_p}"]% *}"
    if [[ "${_th}" != "${_nh}" ]]; then
      _STAMP_DIFF_WHY="$(stamp::_short "${_th}") then, $(stamp::_short "${_nh}") now"
      return 0
    fi
    if [[ "${_t["${_p}"]}" != "${_n["${_p}"]}" ]]; then
      _STAMP_DIFF_WHY="other uncommitted changes"
      return 0
    fi
  done
  return 1
}
