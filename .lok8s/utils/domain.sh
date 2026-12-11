# shellcheck shell=bash
# domain.sh — the ONE place domain resolution + driver identity live.
#
# `lo` main resolves the active domain exactly once (domain::resolve) and
# every subcommand/lib inherits it — via the argsh `'domain|:^~domain'` arg
# (dynamic scoping hands them main's `domain` local as the default) or the
# re-exported DOMAIN_NAME. Nothing below main may re-derive the domain from
# `.active` on its own; that duplication is how `lo registry up` once ran
# against a KubeOne spec while DOMAIN_NAME pointed at a kind cluster.

# domain::resolve — resolve the active domain with the canonical precedence:
#
#   explicit value (--domain flag) > DOMAIN_NAME env > clusters/.active
#     > lok8s.dev (the framework's default slot)
#
# The env var outranks `.active` deliberately: exporting DOMAIN_NAME is a
# more explicit act than the state `lo use` persisted earlier — same layering
# as KUBECONFIG vs a kubectl context. When BOTH are set and disagree, a
# one-line notice goes to stderr so neither interactive nor scripted callers
# are surprised by which one won.
#
# The terminal lok8s.dev default lives HERE, at the end of the chain — a
# script-level `: "${DOMAIN_NAME:=lok8s.dev}"` (the old home) is
# indistinguishable from user-set env and would permanently outrank
# `.active`. Never fails: an unreadable/invalid `.active` warns and is
# ignored; validation is the consumer's job (e.g. to::domain).
domain::resolve() {
  local explicit="${1:-}"
  if [[ -n "${explicit}" ]]; then
    echo "${explicit}"
    return 0
  fi

  # `.` fallback keeps a bare (PATH_BASE-less) sourcing repo-relative — an
  # empty expansion would consult the system root's /clusters.
  local path_clusters="${PATH_CLUSTERS:-${PATH_BASE:-.}/clusters}"
  local active=""
  if [[ -f "${path_clusters}/.active" ]]; then
    # Guarded read: an unreadable .active must warn-and-fall-back, not abort
    # the caller under set -e ("never fails" is this function's contract).
    active=$(cat "${path_clusters}/.active" 2>/dev/null) || {
      echo "warning: clusters/.active exists but is unreadable, ignoring" >&2
      active=""
    }
    if [[ -n "${active}" && ! "${active}" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]]; then
      echo "warning: invalid domain in clusters/.active, ignoring" >&2
      active=""
    fi
  fi

  local env_domain="${DOMAIN_NAME:-}"
  if [[ -n "${env_domain}" ]]; then
    if [[ -n "${active}" && "${active}" != "${env_domain}" ]]; then
      echo "notice: using DOMAIN_NAME=${env_domain} (env); the active domain is '${active}' — pass --domain or unset DOMAIN_NAME to switch" >&2
    fi
    echo "${env_domain}"
    return 0
  fi

  echo "${active:-lok8s.dev}"
}

# The merge-key rule in yq (Go twin: domain.IsMergeKey): a key whose text is
# "<<", quoted or not, whatever its tag, a key whose tag is !!merge (yq
# merges such a key too), or an alias as a key. The text compare uses
# tostring: yq's == is false for a node with the tag !!null, also for
# `!!null "<<"`, and IsMergeKey reads the text of that key as "<<". An alias
# key counts whatever it names (fail closed): yq and the Go twin
# (yqsem.MapValue) match it by its own name (*m is the key m), but yq skips
# an earlier key of that name and its value in `...` and in a path read, so
# DOMAIN_YQ_DEREF cannot find an anchor on that value. Four reads
# use the rule: the kind (domain::spec_driver), the cluster_name of the
# other domains (provision::_cluster_name_users), the cluster_name of the
# recover (recover::_config_name) and the metadata.name of lo bootstrap
# (bootstrap::dispatch).
#
# DOMAIN_YQ_DEREF gives the node that an alias names, as a node of a path
# (a mapping) or as a value. That node is the last anchor of that name
# before the alias, as yaml.v3 (the Go twin) resolves it. `...` visits the
# map keys too, so an anchor on a key counts; `..` skips the keys. yq's keys
# does not follow an alias, and explode(.) would apply the merge keys that
# the scans count. It reads $doc, the document: bind it first (. as $doc).
# shellcheck disable=SC2016 # $doc, $a, $l and $c are yq variables, not shell ones
DOMAIN_YQ_DEREF='alias as $a | line as $l | column as $c | [$doc | ... | select(anchor == $a and (line < $l or (line == $l and column < $c)))] | select(length > 0) | .[-1]'
DOMAIN_YQ_IS_MERGE='select((kind == "alias") or ((tostring) == "<<") or (tag == "!!merge"))'

# DOMAIN_YQ_REPEATED is true when a mapping of $doc has a key name twice
# (Go twin: yqsem.HasRepeatedKey). yq names a key by the text of its node,
# and the yq operator alias gives that text for each kind of key: the text
# of a scalar, the name of an alias, "" for a mapping or a list. yq visits
# only the last entry of such a name in `...` and in a path read, so
# DOMAIN_YQ_DEREF cannot find an anchor in an earlier entry: it finds
# another node or none. Each read that uses DOMAIN_YQ_DEREF stops on an
# alias on its path when this is true: the cluster_name scan
# (provision::_cluster_name_users), the kind (domain::spec_driver) and the
# metadata.name of lo bootstrap (bootstrap::dispatch). The version reader
# (spec::_kver_read) has rules of its own. If any mapping has a key
# name twice, then a mapping that `...` visits has one too (the outermost
# one), so the rule finds each such file. It has no if, so yq v4.53 reads it
# as v4.54 does.
# shellcheck disable=SC2016,SC2034 # $doc is a yq variable, not a shell one; other files read the rule
DOMAIN_YQ_REPEATED='([$doc | ... | select(kind == "map") | ([keys[] | alias] | length) > ([keys[] | alias] | unique | length)] | any)'

# The kind key in yq (Go twin: isKindKey in internal/domain): a scalar key
# with the text kind that is not a null. An alias as a key is never the kind
# key: domain::spec_driver refuses one that names kind. The outer
# parentheses are needed: yq's | binds tighter than its and, so
# `.key | a and b` reads b on the input of .key.
DOMAIN_YQ_KIND_KEY='((kind == "scalar") and (tag != "!!null") and (. == "kind"))'

# domain::spec_driver <cluster_spec> [fallback]
#
# THE reader for "which driver does this cluster spec declare". Thirteen sites
# used to run their own `yq -r '.kind' | tr`, and the private copies disagreed
# on all three of the things that matter (issue #89):
#
#   - the missing-key coercion. Without `// ""` yq prints the literal string
#     "null", which is non-empty and passes any `[[ -n … ]]` test. That is how
#     `lo down` routed a kind-less spec to driver-destroy.
#   - the shape guard. The value is interpolated into `drivers/<kind>/main`,
#     which is then sourced. Two sites checked `^[a-z][a-z0-9]*$`; the rest
#     took whatever the file said.
#   - the failure mode. `yq | tr` has no pipefail here, so tr's rc 0 masks an
#     unreadable spec and the caller reads an empty driver instead of an error.
#
# Echoes the lowercased kind and returns 0. Otherwise:
#   rc 1: nothing to read: no file, a file that yq cannot read or parse, a
#         document that is not a mapping, no kind key, or a kind that is
#         null or empty (`kind:`, `kind: ~`, `kind: ""`). A kind with the
#         tag !!null is a null also when it is a list or a mapping: yq
#         reads `!!null [a]` as a null, and the Go twin reads it so too.
#         With a fallback given, the fallback is echoed and the rc is 0. A
#         file that does not parse is no kind as in the Go twin (SpecDriver
#         gives the fallback or ErrNoDriver). A known difference: yq and
#         yaml.v3 do not refuse the same files. yq refuses a comment with no
#         blank after a quoted value (`kind: "Lo"#c`), and yaml.v3 refuses a
#         dot in an anchor name (`kind: &a.b Lo`). Such a file is no kind in
#         one implementation and the kind in the other, never another kind.
#         With a fallback, the two can thus give two drivers: a caller that
#         must not act on the fallback runs domain::spec_parses first.
#   rc 2: the kind is present but is not a bare driver name. NEVER defaulted:
#         the value reaches a path we source, and quietly replacing a crafted
#         one with "lo" would hide the crafting. The text must be a bare name
#         before the lowercase too (ASCII letters and digits, a letter
#         first): bash cannot hold a NUL, and the Kelvin sign lowercases to
#         k in a UTF-8 locale only. These shapes are rc 2 too, because yq
#         and yaml.v3 can read them as two different kinds, or a kind that
#         is not text as text:
#           - a merge key in the top mapping (DOMAIN_YQ_IS_MERGE), and so
#             an alias as a key there, whatever it names;
#           - an alias as a key whose name, or the key that it names, is
#             kind: a check of its own too, so the kind read refuses such a
#             key also when the merge-key rule changes;
#           - more than one kind key (DOMAIN_YQ_KIND_KEY);
#           - a kind that is a mapping or a list, without the tag !!null;
#           - a kind with another tag than !!str or !!null: a bool, a
#             number, a custom tag, or the tag ! (yaml.v3 reads `! lo` as a
#             string, yq keeps the tag !).
#         An alias as the kind counts with the node that it names. In a
#         file with a key name twice in one mapping (DOMAIN_YQ_REPEATED), an
#         alias as the kind is rc 2: DOMAIN_YQ_DEREF cannot find an anchor in
#         an earlier entry of a repeated name. A spec
#         file with more than one YAML document (domain::spec_layout) is rc 2
#         too: it reads as two different specs in the two implementations
#         (Go: ErrSpecLayout).
#   rc 3: the read of the kind failed on a file that yq can parse (a second
#         run of yq parses it), the read ended before its end line, or its
#         output does not have the shape of the read.
#         NEVER defaulted, and never "no kind": an empty kind drops the
#         values file of the driver (values.kubeone.yaml of cilium sets
#         policyAuditMode: true) and the default entries of the driver. The
#         caller refuses it. The Go twin reads the spec in memory and has no
#         such read.
domain::spec_driver() {
  local spec="${1}" fallback="${2-}"
  domain::spec_layout "${spec}" >/dev/null || return 2
  # No `-f` pre-check: a missing file and an unreadable one are the same
  # answer (rc 1, or the fallback), and yq reports both (the read and the
  # parse check below fail). No `yq | tr` pipeline either: without pipefail
  # a yq failure would be masked by tr's rc 0 and "succeed" with an empty
  # driver. Bash's `,,` lowercases in-process.
  #
  # The read ends with an end line, as the reads of libs/addons do
  # (addons::_read_end): an output whose last line is not the end line is a
  # read that ended early, also with rc 0. The end line holds a nonce of 16
  # bytes of /dev/urandom in hex, read for each call: the spec file was
  # written before the call, so no line of it is the end line. This file is
  # a util and loads no lib, so it reads its own nonce. eval-all with [.]
  # prints the end line once, also for a file with no document (a file of
  # comments only reads as no kind). A document that is not a mapping (a
  # list, a scalar) has no kind, as in the Go twin (SpecDriver gives the
  # fallback or ErrNoDriver for such a document).
  #
  # For a mapping, the read prints three counts, one line each:
  #   1. the number of merge keys in the top mapping;
  #   2. the number of alias keys whose name, or the key that they name, is
  #      kind, plus each kind that is an alias in a file with a key name
  #      twice in one mapping (DOMAIN_YQ_REPEATED);
  #   3. the number of kind keys.
  # Only when the counts are 0, 0 and 1, three lines for the value of the
  # kind key follow (an alias counts with the node that it names): its node
  # kind (map, seq or scalar), its tag, and a text line. The text line is
  # "=" and the text for a !!str value that is empty or a bare name, else
  # "-". So a NUL never reaches bash. The read takes the value through
  # to_entries and not through the path .kind: the path matches an alias key
  # by its own name, follows a merge key, and gives the last of two kind
  # keys.
  #
  # When the read fails, a second run of yq, with its own rc, parses the
  # same file (domain::spec_parses). yq exits 1 when it cannot read or parse
  # the file: that is no kind, as in the Go twin. Any other exit means that
  # the read of the kind failed (rc 3): 0 (the file parses), 127 (no yq), 126
  # or 128 and up (yq did not run to its end). When both runs fail with rc 1
  # on a file that parses, the answer is no kind too. The whole output is
  # checked against the shape above before it gives an answer: any other
  # shape (a count with a leading zero, another node kind, a text line for
  # another tag, a line too many or too few) is rc 3, never rc 2 or a kind.
  local out kind="" nonce end prog node tag text parse_rc=0
  local -a lines=()
  local -r name_re='^[A-Za-z][A-Za-z0-9]*$' count_re='^(0|[1-9][0-9]*)$'
  nonce="$(LC_ALL=C od -An -N16 -tx1 /dev/urandom 2>/dev/null)" || return 3
  nonce="${nonce//[[:space:]]/}"
  [[ "${nonce}" =~ ^[0-9a-f]{32}$ ]] || return 3
  end="lo-end-of-read-${nonce}"
  prog="(select(kind == \"map\") | . as \$doc"
  prog+=" | ([keys[] | ${DOMAIN_YQ_IS_MERGE}] | length) as \$merges"
  prog+=" | ([(keys[] | select(kind == \"alias\") | select(alias == \"kind\")), (keys[] | select(kind == \"alias\") | (${DOMAIN_YQ_DEREF}) | select(${DOMAIN_YQ_KIND_KEY})), (to_entries[] | select(.key | ${DOMAIN_YQ_KIND_KEY}) | .value | select(kind == \"alias\") | select(${DOMAIN_YQ_REPEATED}))] | length) as \$aliases"
  prog+=" | ([keys[] | select(${DOMAIN_YQ_KIND_KEY})] | length) as \$kinds"
  prog+=" | (\$merges, \$aliases, \$kinds, (select((\$merges == 0) and (\$aliases == 0) and (\$kinds == 1))"
  prog+=" | to_entries[] | select(.key | ${DOMAIN_YQ_KIND_KEY}) | .value | (if kind == \"alias\" then (${DOMAIN_YQ_DEREF}) else . end)"
  prog+=" | (kind, tag, (if (kind == \"scalar\") and (tag == \"!!str\") then (if (. == \"\") or test(\"${name_re}\") then (\"=\" + .) else \"-\" end) else \"-\" end))))"
  prog+="), ([.] | \"${end}\")"
  if ! out=$(yq ea -r "${prog}" "${spec}" 2>/dev/null); then
    domain::spec_parses "${spec}" || parse_rc=$?
    [[ "${parse_rc}" == 1 ]] || return 3
    out=""
  else
    case "${out}" in
      "${end}") out="" ;;
      *$'\n'"${end}") out="${out%$'\n'"${end}"}" ;;
      *) return 3 ;;
    esac
  fi
  if [[ -n "${out}" ]]; then
    mapfile -t lines <<<"${out}"
    # The shape first: three counts, then three lines of the value only for
    # the counts 0, 0 and 1.
    (( ${#lines[@]} == 3 || ${#lines[@]} == 6 )) || return 3
    [[ "${lines[0]}" =~ ${count_re} && "${lines[1]}" =~ ${count_re} && "${lines[2]}" =~ ${count_re} ]] || return 3
    if [[ "${lines[0]}" != 0 || "${lines[1]}" != 0 || "${lines[2]}" != 1 ]]; then
      (( ${#lines[@]} == 3 )) || return 3
      # A merge key, an alias key that names kind, or more than one kind key.
      [[ "${lines[0]}" == 0 && "${lines[1]}" == 0 && "${lines[2]}" == 0 ]] || return 2
    else
      (( ${#lines[@]} == 6 )) || return 3
      node="${lines[3]}" tag="${lines[4]}" text="${lines[5]}"
      case "${node}" in
        map | seq | scalar) ;;
        *) return 3 ;;
      esac
      [[ -n "${tag}" ]] || return 3
      case "${text}" in
        -) ;;
        =*)
          [[ "${node}" == scalar && "${tag}" == '!!str' ]] || return 3
          [[ "${text}" == = || "${text#=}" =~ ${name_re} ]] || return 3
          ;;
        *) return 3 ;;
      esac
      # The answer, for an output of the right shape. A value with the tag
      # !!null is no kind, whatever its node kind: the Go twin reads a list
      # or a mapping with that tag so, and yq prints such a value as a
      # scalar. For each other tag, a list or a mapping is rc 2: its text
      # line is "-" (the shape check above).
      case "${tag}" in
        '!!null') ;;
        '!!str')
          # "-": the text is not a bare name, or the value is not a scalar.
          [[ "${text}" != - ]] || return 2
          kind="${text#=}"
          ;;
        *) return 2 ;;
      esac
    fi
  fi
  kind="${kind,,}"
  if [[ -z "${kind}" ]]; then
    [[ -n "${fallback}" ]] || return 1
    echo "${fallback}"
    return 0
  fi
  [[ "${kind}" =~ ^[a-z][a-z0-9]*$ ]] || return 2
  echo "${kind}"
}

# domain::spec_parses <spec_file>
#
# Returns 0 when yq parses every document of the file, and yq's code
# otherwise: 1 for a file that yq cannot read or parse, another code when yq
# itself fails (127: no yq; 126, or 128 and up: yq did not run to its end).
# Only rc 1 means that the file does not parse: a caller reads any other
# code as a failed check, never as a file that does not parse
# (domain::spec_driver gives rc 3 for it). Prints nothing (Go twin:
# domain.ParseSpec). domain::spec_driver gives no kind for a file that does
# not parse (rc 1, or the fallback), so a caller that must not act on the
# fallback runs this check first.
domain::spec_parses() {
  yq ea 'true' "${1}" >/dev/null 2>&1
}

# domain::spec_layout <spec_file> — the document layout of a spec file (Go
# twin: domain.SpecLayout in internal/domain/layout.go).
#
# The two implementations read a spec file in different ways when it has more
# than one YAML document: the Go readers decode the first document (yaml.v3
# counts an empty one before it), the bash readers run yq on every document
# (yq drops empty documents before the first one, keeps the ones after it, and
# prints one line per document). The same file then reads as two different
# specs. Only one layout reads the same in both: one document, with an
# optional `---` before it and an optional `...` after it. Every command that
# reads a spec refuses every other layout: through domain::spec_check where it
# resolves the spec file, and through domain::spec_driver.
#
# Returns 0 for that layout: one `---` line at most before the content, no
# `---` line after it, no content after a `...` line (blank lines, comments
# and `%` directives are not content). Otherwise prints the problem, a text
# that continues the file name ("<file> <problem>") and says which lines to
# remove, and returns 1. A path that is not a readable file (missing,
# unreadable, a directory) returns 0 with no read: the readers report that
# themselves. A read of a directory failed, and under `set -u` it ended the
# check with an unbound variable.
domain::spec_layout() {
  local spec="${1}" text rest n=0 last=0 content=0 started=0 end_line=0
  local -a lines=() extra=()
  [[ -f "${spec}" && -r "${spec}" ]] || return 0
  while IFS= read -r text || [[ -n "${text}" ]]; do
    lines+=("${text%$'\r'}")
  done < "${spec}"
  for text in "${lines[@]}"; do
    n=$(( n + 1 ))
    domain::_layout_blank "${text}" || last=${n}
  done
  n=0
  for text in "${lines[@]}"; do
    n=$(( n + 1 ))
    if [[ "${text}" =~ ^(---|\.\.\.)([[:blank:]](.*))?$ ]]; then
      if [[ "${BASH_REMATCH[1]}" == "..." ]]; then
        (( end_line )) || end_line=${n}
        continue
      fi
      rest="${BASH_REMATCH[3]}"
      if (( content || end_line )); then
        domain::_layout_after "${n}" "${last}"
        return 1
      elif (( started )); then
        extra+=("${n}")
      else
        started=1
      fi
      rest="${rest#"${rest%%[![:blank:]]*}"}"
      if [[ -n "${rest}" && "${rest}" != "#"* ]]; then
        if (( ${#extra[@]} )); then domain::_layout_leading "${extra[@]}"; return 1; fi
        content=1
      fi
      continue
    fi
    domain::_layout_blank "${text}" && continue
    if (( end_line )); then
      domain::_layout_end "${end_line}" "${n}" "${last}"
      return 1
    fi
    if (( ${#extra[@]} )); then domain::_layout_leading "${extra[@]}"; return 1; fi
    content=1
  done
  if (( ${#extra[@]} )); then domain::_layout_leading "${extra[@]}"; return 1; fi
  return 0
}

# domain::_layout_blank <line> — a line that is not content: blank, a comment
# or a `%` directive.
domain::_layout_blank() {
  local rest="${1#"${1%%[![:blank:]]*}"}"
  [[ -z "${rest}" || "${rest}" == "#"* || "${1}" == "%"* ]]
}

# The problems of domain::spec_layout, one per layout case (Go twins:
# layoutLeading, layoutAfter, layoutEnd).
domain::_layout_leading() {  # <line>... — `---` lines of empty documents before the spec
  if (( $# == 1 )); then
    printf "holds an empty YAML document before the spec. Remove line %s (a '---' line).\n" "${1}"
    return 0
  fi
  local list="${*:1:$#-1}"
  printf "holds empty YAML documents before the spec. Remove lines %s and %s (the '---' lines).\n" "${list// /, }" "${!#}"
}
domain::_layout_after() {  # <line> <last> — a `---` line after the spec
  if (( ${2} <= ${1} )); then
    printf "holds more than one YAML document. Remove line %s (a '---' line after the spec).\n" "${1}"
  else
    printf "holds more than one YAML document. Remove lines %s to %s (the '---' at line %s and everything after it).\n" "${1}" "${2}" "${1}"
  fi
}
domain::_layout_end() {  # <end line> <line> <last> — content after the `...`
  if (( ${3} <= ${2} )); then
    printf "holds text after the document end marker '...' at line %s. Remove line %s.\n" "${1}" "${2}"
  else
    printf "holds text after the document end marker '...' at line %s. Remove lines %s to %s.\n" "${1}" "${2}" "${3}"
  fi
}

# domain::spec_check <spec_file> — `error "<file> <problem>"` and rc 1 for a
# spec file whose layout domain::spec_layout refuses (Go twin:
# domain.CheckSpecLayout). Every command that resolves a spec file calls it
# before it reads the file.
domain::spec_check() {
  local problem
  problem=$(domain::spec_layout "${1}") && return 0
  error "${1} ${problem}"
  return 1
}

# domain::driver — the driver a domain's cluster spec declares, lowercased
# (`kind: Lo` → lo, `kind: KubeOne` → kubeone …). Deploy-only domains
# (deploy.lok8s.yaml, no cluster spec) print "deploy"; a missing domain dir
# prints "" and returns 1. Mirrors provision::dispatch's routing field. A
# cluster spec with no kind or a malformed kind prints "" and returns 1. A
# read of the kind that fails or ends early (domain::spec_driver rc 3)
# prints "" and returns 3, so a caller can name the cause. The Go twin
# (domain.Driver) reads the spec in memory and has no such read.
domain::driver() {
  local domain="${1}"
  local path_clusters="${PATH_CLUSTERS:-${PATH_BASE:-.}/clusters}"
  local cluster_yaml="${path_clusters}/${domain}/cluster.lok8s.yaml"
  if [[ ! -f "${cluster_yaml}" ]]; then
    if [[ -f "${path_clusters}/${domain}/deploy.lok8s.yaml" ]]; then
      echo "deploy"
      return 0
    fi
    echo ""
    return 1
  fi
  local kind kind_rc=0
  kind=$(domain::spec_driver "${cluster_yaml}") || kind_rc=$?
  if (( kind_rc == 3 )); then
    echo ""
    return 3
  fi
  if (( kind_rc != 0 )); then
    echo ""
    return 1
  fi
  echo "${kind}"
}

# domain::require_driver — gate a driver-specific operation on the resolved
# domain actually using that driver. Fails with an ACTIONABLE message naming
# the mismatch instead of letting the operation die three layers down on a
# spec field the other driver never has (the "spec.network.name is required"
# class of confusion).
#
#   domain::require_driver lo "${domain}" "registry management"
#
# The layout check runs first. domain::spec_check refuses a cluster spec
# with a `---` line after the content (a second document, also an empty
# one), more than one `---` line before the content (an empty document
# before the spec), or content after a `...` end line. Its line names the
# cause and the lines to remove (the line `lo provision` prints), not "no
# readable spec". A missing or unreadable spec, and a directory in its
# place, pass that check and get the driver check below. Go twin:
# domain.RequireDriver.
domain::require_driver() {
  local want="${1}" domain="${2}" what="${3:-this operation}"
  local path_clusters="${PATH_CLUSTERS:-${PATH_BASE:-.}/clusters}"
  local got got_rc=0
  domain::spec_check "${path_clusters}/${domain}/cluster.lok8s.yaml" || return 1
  got=$(domain::driver "${domain}") || got_rc=$?
  if (( got_rc == 3 )); then
    # A read of the kind that failed or ended early: the line names the
    # read, not a missing spec. Bash only: the Go twin reads the spec in
    # memory.
    echo "error: failed to read the kind of ${path_clusters}/${domain}/cluster.lok8s.yaml, so lo cannot run ${what}" >&2
    return 1
  fi
  if (( got_rc != 0 )); then
    # Covers both a missing domain dir and a dir whose spec is unreadable —
    # "not found" alone misled when the directory existed but had no spec.
    echo "error: domain '${domain}' has no readable cluster/deploy spec under clusters/ — cannot run ${what}" >&2
    return 1
  fi
  if [[ "${got}" != "${want}" ]]; then
    echo "error: domain '${domain}' uses the '${got}' driver — ${what} is a '${want}'-driver (local cluster) feature." >&2
    echo "       Pass --domain <a-${want}-domain> or switch with 'lo use <domain>'." >&2
    return 1
  fi
}

# domain::check_secrets_store <domain> — refuse a domain that must not fall
# back to the flat .secrets/ store. That is the case when the domain
# directory exists, it has no clusters/<domain>/secrets directory, and the
# project keeps a store per domain: another clusters/*/secrets directory
# exists (the first in byte order, LC_ALL=C, is named, as the Go twin does).
# A project with only the flat store keeps working (returns 0). An explicit
# PATH_SECRETS does not override the refusal. The silent fallback read and
# generated values in the wrong store: the first build of a new domain
# directory generated a new sops-age key and new tokens into the flat store.
# Prints the refusal and returns 1. Go twin: domain.CheckSecretsStore.
domain::check_secrets_store() {
  local domain="${1:-}"
  local path_clusters="${PATH_CLUSTERS:-${PATH_BASE:-.}/clusters}"
  [[ -n "${domain}" && -d "${path_clusters}/${domain}" ]] || return 0
  [[ ! -d "${path_clusters}/${domain}/secrets" ]] || return 0
  local d other=""
  local -a stores=()
  for d in "${path_clusters}"/*/secrets; do
    [[ ! -d "${d}" ]] || stores+=("${d}")
  done
  (( ${#stores[@]} )) || return 0
  other="$(printf '%s\n' "${stores[@]}" | LC_ALL=C sort | head -n 1)"
  local store="${path_clusters}/${domain}/secrets"
  error "domain ${domain} has no secrets store: ${store} does not exist, and this project keeps a store per domain (${other}). lo does not fall back to ${PATH_SECRETS:-${PATH_BASE:-.}/.secrets}."
  error "  Create the empty directory ${store} to generate new values for ${domain}."
  return 1
}

# domain::export_secrets_store <domain> — the one check-then-export every
# store reader runs: refuse a domain without a store (check_secrets_store),
# else point PATH_SECRETS at clusters/<domain>/secrets when it exists. A
# project with only the flat store keeps its PATH_SECRETS. Returns 1 on the
# refusal.
domain::export_secrets_store() {
  local domain="${1:-}"
  local path_clusters="${PATH_CLUSTERS:-${PATH_BASE:-.}/clusters}"
  domain::check_secrets_store "${domain}" || return 1
  if [[ -n "${domain}" && -d "${path_clusters}/${domain}/secrets" ]]; then
    export PATH_SECRETS="${path_clusters}/${domain}/secrets"
  fi
}
