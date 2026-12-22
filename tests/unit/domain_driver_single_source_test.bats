#!/usr/bin/env bats
# domain_driver_single_source_test.bats — the cluster driver is read in one place.
#
# Why this exists
# ---------------
# #88 made `utils/domain.sh` the single domain-resolution and driver-identity
# point. #89 listed the sites that never converged: thirteen private
# `yq -r '.kind' | tr` reads across `lo`, provision, bootstrap, status, audit,
# lint, doctor, use, addons, inventory and kubehz. They disagreed on the three
# things that matter, and each disagreement had already produced a bug:
#
#   - `// ""`. Without it yq prints the literal string "null" for a missing key.
#     Non-empty, not "lo" — which is how `lo down` routed a kind-less spec to
#     driver-destroy.
#   - the `^[a-z][a-z0-9]*$` shape guard. The value is interpolated into
#     `drivers/<kind>/main` and sourced. Two sites checked it. Eleven did not.
#   - `yq | tr`. Without pipefail, tr's rc 0 masks a yq failure and the caller
#     reads an empty driver instead of an error.
#
# `domain::spec_driver` owns all three now. The sweep below is what keeps the
# fourteenth copy from appearing, and it carries an explicit allowlist: every
# remaining `.kind` read is named with the reason it is not a driver read.

setup() {
  load "../test_helper"
  setup_tmpdir
  command -v yq &>/dev/null || skip "yq not available"
  import() { :; }
  export -f import
  source "${_PROJECT_ROOT}/.lok8s/utils/domain.sh"
  SPEC="${BATS_TEST_TMPDIR}/cluster.lok8s.yaml"
}

teardown() { teardown_tmpdir; }

# ── the reader ────────────────────────────────────────────

@test "domain::spec_driver lowercases the declared kind" {
  printf 'kind: KubeOne\nmetadata:\n  name: t\n' > "${SPEC}"
  run domain::spec_driver "${SPEC}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "kubeone" ]
}

@test "domain::spec_driver reads a missing .kind as ABSENT, never as 'null'" {
  # The bug behind the whole issue. yq prints the string "null" without `// ""`.
  printf 'apiVersion: cluster.lok8s.dev/v1beta1\nmetadata:\n  name: t\n' > "${SPEC}"
  run domain::spec_driver "${SPEC}"
  [ "${status}" -eq 1 ]
  [ "${output}" = "" ]
}

@test "domain::spec_driver reads an explicit null the same way" {
  printf 'kind: null\nmetadata:\n  name: t\n' > "${SPEC}"
  run domain::spec_driver "${SPEC}"
  [ "${status}" -eq 1 ]
  [ "${output}" = "" ]
}

@test "domain::spec_driver reports a malformed kind as rc 2, not as absent" {
  # rc 1 and rc 2 must stay distinct: a caller with a fallback defaults on 1
  # and must NOT default on 2 — the value reaches a path we source.
  printf 'kind: ../../evil\nmetadata:\n  name: t\n' > "${SPEC}"
  run domain::spec_driver "${SPEC}"
  [ "${status}" -eq 2 ]
  [ "${output}" = "" ]
}

@test "domain::spec_driver never defaults a malformed kind" {
  printf 'kind: "a b"\nmetadata:\n  name: t\n' > "${SPEC}"
  run domain::spec_driver "${SPEC}" lo
  [ "${status}" -eq 2 ]
  [ "${output}" != "lo" ]
}

@test "domain::spec_driver reports a spec file with a second document as rc 2, never defaulted" {
  # One YAML document (domain::spec_layout), for every reader of the driver.
  # Go twin: TestSpecDriver (ErrSpecLayout). The trailing `---` case reads as
  # a valid kind without the layout check (yq prints nothing for the empty
  # document), so the shape guard cannot catch it.
  local src
  for src in 'kind: KubeOne\n---\nkind: Lo\n' 'kind: KubeOne\nmetadata:\n  name: t\n---\n'; do
    printf '%b' "${src}" > "${SPEC}"
    run domain::spec_driver "${SPEC}" lo
    [ "${status}" -eq 2 ] || { echo "${src}: rc ${status}, output '${output}', want rc 2" >&2; return 1; }
    [ "${output}" = "" ]
  done
}

@test "domain::spec_driver applies the fallback only when there is nothing to read" {
  run domain::spec_driver "${BATS_TEST_TMPDIR}/absent.yaml" lo
  [ "${status}" -eq 0 ]
  [ "${output}" = "lo" ]
}

@test "domain::spec_driver returns 1 on a missing file with no fallback" {
  run domain::spec_driver "${BATS_TEST_TMPDIR}/absent.yaml"
  [ "${status}" -eq 1 ]
  [ "${output}" = "" ]
}

@test "domain::spec_driver does not report an unreadable spec as a driver" {
  # `yq | tr` used to mask this: tr exits 0 and the caller saw an empty driver.
  printf 'kind: [unclosed\n' > "${SPEC}"
  run domain::spec_driver "${SPEC}"
  [ "${status}" -ne 0 ]
  [ "${output}" = "" ]
}

# A read of the kind that fails on a spec that yq can parse, or that ends
# before its end line, is rc 3: never the fallback, never "no kind" (rc 1).
# An empty kind would drop the values file of the driver and its default
# entries. The Go twin reads the spec in memory and has no such read.
# A failed read runs the parse check once; a read that ends early runs no
# parse check. _kind_read_stub is in test_helper.bash.
@test "domain::spec_driver answers rc 3 for a read of the kind that fails or ends early" {
  local mode fb want
  printf 'kind: KubeOne\nmetadata:\n  name: t\n' > "${SPEC}"
  for mode in fail cut; do
    want=kind
    [[ "${mode}" != fail ]] || want="kind parse"
    for fb in "" lo; do
      _kind_read_stub "${mode}"
      run domain::spec_driver "${SPEC}" ${fb:+"${fb}"}
      unset -f yq
      [[ "${status}" == 3 && -z "${output}" ]] \
        || { echo "${mode} (fallback '${fb}'): rc ${status}, output '${output}', want rc 3 and no output"; return 1; }
      [[ "$(_kind_stub_calls)" == "${want}" ]] || { echo "${mode}: the stub answered '$(_kind_stub_calls)', want '${want}'"; return 1; }
    done
  done
}

# A read that ends early is rc 3 also when the parse check would fail: the
# parse check runs only after a read that fails.
@test "domain::spec_driver runs no parse check for a read of the kind that ends early" {
  local fb
  printf 'kind: KubeOne\nmetadata:\n  name: t\n' > "${SPEC}"
  for fb in "" lo; do
    _kind_read_stub cut parse-fails
    run domain::spec_driver "${SPEC}" ${fb:+"${fb}"}
    unset -f yq
    [[ "${status}" == 3 && -z "${output}" ]] \
      || { echo "fallback '${fb}': rc ${status}, output '${output}', want rc 3 and no output"; return 1; }
    [[ "$(_kind_stub_calls)" == kind ]] || { echo "fallback '${fb}': the stub answered '$(_kind_stub_calls)', want 'kind'"; return 1; }
  done
}

# The double fault: the read of the kind fails, then the parse check fails
# on a file that parses. The answer is no kind, the answer of the Go twin for
# a spec that does not parse: the fallback, or rc 1 without one.
@test "domain::spec_driver reads a failed read of the kind and a failed parse check as no kind" {
  printf 'kind: KubeOne\nmetadata:\n  name: t\n' > "${SPEC}"
  _kind_read_stub fail parse-fails
  run domain::spec_driver "${SPEC}"
  unset -f yq
  [[ "${status}" == 1 && -z "${output}" ]] || { echo "rc ${status}, output '${output}', want rc 1 and no output"; return 1; }
  [[ "$(_kind_stub_calls)" == "kind parse" ]] || { echo "the stub answered '$(_kind_stub_calls)'"; return 1; }
  _kind_read_stub fail parse-fails
  run domain::spec_driver "${SPEC}" lo
  unset -f yq
  [[ "${status}" == 0 && "${output}" == lo ]] || { echo "fallback lo: rc ${status}, output '${output}', want rc 0 and 'lo'"; return 1; }
  [[ "$(_kind_stub_calls)" == "kind parse" ]] || { echo "fallback lo: the stub answered '$(_kind_stub_calls)'"; return 1; }
}

# Only rc 1 of the parse check means that yq cannot read or parse the file.
# Any other failure of the parse check (yq missing, killed, or stopped by
# another error) says nothing about the file: the read of the kind failed,
# so the answer is rc 3, never the fallback.
@test "domain::spec_driver answers rc 3 when the parse check fails with another code than 1" {
  local rc fb
  printf 'kind: KubeOne\nmetadata:\n  name: t\n' > "${SPEC}"
  for rc in 2 126 127 137; do
    for fb in "" lo; do
      _kind_read_stub fail "parse-rc-${rc}"
      run domain::spec_driver "${SPEC}" ${fb:+"${fb}"}
      unset -f yq
      [[ "${status}" == 3 && -z "${output}" ]] \
        || { echo "parse check rc ${rc} (fallback '${fb}'): rc ${status}, output '${output}', want rc 3 and no output"; return 1; }
      [[ "$(_kind_stub_calls)" == "kind parse" ]] || { echo "parse check rc ${rc}: the stub answered '$(_kind_stub_calls)'"; return 1; }
    done
  done
}

# The output of the read must have the shape that the read prints: three
# counts, then three lines of the value only for the counts 0, 0 and 1. Any
# other shape is rc 3, never rc 2 or a kind. yq does not print these shapes:
# the stub (_kind_read_stub_reply in test_helper.bash) stands in for it.
@test "domain::spec_driver answers rc 3 for an output of the kind read that does not have the shape of the read" {
  local reply fb
  printf 'kind: KubeOne\n' > "${SPEC}"
  for reply in $'00\n0\n0' $'0\n0\n01' $'1\n0\n0\nscalar' $'0\n2\n0\nscalar\n!!str' \
    $'0\n0\n2\nscalar\n!!str\n=lo\nscalar\n!!str\n=lo' $'0\n0\n1\nnode\n!!str\n=lo' \
    $'0\n0\n1\nscalar\n!!int\n=lo' $'0\n0\n1\nscalar\n!!str\nlo' $'0\n0\n1\nscalar\n!!str\n=a b'; do
    for fb in "" lo; do
      _kind_read_stub_reply "${reply}"
      run domain::spec_driver "${SPEC}" ${fb:+"${fb}"}
      unset -f yq
      [[ "${status}" == 3 && -z "${output}" ]] \
        || { echo "reply '${reply//$'\n'/|}' (fallback '${fb}'): rc ${status}, output '${output}', want rc 3 and no output"; return 1; }
    done
  done
}

# A spec that yq cannot parse, or whose document is not a mapping, is no
# kind: the fallback, or rc 1 without one. That is the answer of the Go twin
# (SpecDriver: an error of yaml.Unmarshal gives the fallback or ErrNoDriver).
# The failed read runs a second yq on the file, and only a file that parses
# makes it rc 3.
@test "domain::spec_driver reads a spec that does not parse as no kind, as the Go twin does" {
  local src
  for src in 'kind: [unclosed\n' 'kind: KubeOne\n  bad: indent\n' '- kind\n- KubeOne\n' 'KubeOne\n'; do
    printf '%b' "${src}" > "${SPEC}"
    run domain::spec_driver "${SPEC}"
    [[ "${status}" == 1 && -z "${output}" ]] \
      || { echo "${src}: rc ${status}, output '${output}', want rc 1 and no output"; return 1; }
    run domain::spec_driver "${SPEC}" lo
    [[ "${status}" == 0 && "${output}" == lo ]] \
      || { echo "${src} (fallback lo): rc ${status}, output '${output}', want rc 0 and 'lo'"; return 1; }
  done
}

# A file of comments only, and an empty file, have no document: no kind.
@test "domain::spec_driver reads a spec with no document as no kind" {
  local src
  for src in '' '# only a comment\n' '---\n'; do
    printf '%b' "${src}" > "${SPEC}"
    run domain::spec_driver "${SPEC}" lo
    [[ "${status}" == 0 && "${output}" == lo ]] \
      || { echo "'${src}': rc ${status}, output '${output}', want rc 0 and 'lo'"; return 1; }
  done
}

# _driver_cases <want> <src>...: runs domain::spec_driver on each spec text
# (printf %b), with no fallback and with the fallback lo. <want> is
# malformed (rc 2 and no output, both times), none (rc 1 and no output, then
# rc 0 and lo) or a kind (rc 0 and the kind, both times).
_driver_cases() {
  local want="${1}" src fb
  shift
  for src in "$@"; do
    printf '%b' "${src}" > "${SPEC}"
    for fb in "" lo; do
      run domain::spec_driver "${SPEC}" ${fb:+"${fb}"}
      case "${want}" in
        malformed) [[ "${status}" == 2 && -z "${output}" ]] ;;
        none)
          if [[ -z "${fb}" ]]; then
            [[ "${status}" == 1 && -z "${output}" ]]
          else
            [[ "${status}" == 0 && "${output}" == lo ]]
          fi
          ;;
        *) [[ "${status}" == 0 && "${output}" == "${want}" ]] ;;
      esac || { echo "'${src}' (fallback '${fb}'): rc ${status}, output '${output}', want ${want}"; return 1; }
    done
  done
}

# The shapes of the kind that yq and yaml.v3 can read in two ways are rc 2
# in both implementations, never defaulted. Go twin: TestSpecDriverKindShapes
# (internal/domain), with the same specs.
#
# A pin row keeps the answer that the bash reader gave before this rule
# (the path .kind and the shape guard): it fails only when that answer
# changes. Every other row failed before this rule, for the reason that its
# comment names.

# Pin rows: the shape guard refused a list and a mapping before this rule
# too (the text is not a bare name). The Go twin read the fallback.
@test "domain::spec_driver reports a kind that is a list or a mapping as rc 2" {
  _driver_cases malformed 'kind: [lo]\n' 'kind:\n  - lo\n' 'kind: {name: lo}\n' 'kind:\n  name: lo\n'
}

# yq's path .kind gives the last of two kind keys.
@test "domain::spec_driver reports more than one kind key as rc 2" {
  _driver_cases malformed 'kind: KubeOne\nkind: Lo\n' 'kind: KubeOne\n"kind": Lo\n'
}

# yq's // reads false as no kind, and yaml.v3 reads `! lo` as a string where
# yq keeps the tag !. An explicit tag on a bare name (`!!int lo`, `!!binary
# bG9v`) keeps the text a bare name, so only the tag check refuses it.
@test "domain::spec_driver reports a kind with another tag than !!str or !!null as rc 2" {
  _driver_cases malformed 'kind: false\n' 'kind: true\n' 'kind: !!int lo\n' 'kind: !!float lo\n' \
    'kind: !x lo\n' 'kind: ! lo\n' 'kind: !!binary bG9v\n'
  # Pin rows: the shape guard refused an int and a float before this rule
  # too (the text does not start with a letter).
  _driver_cases malformed 'kind: 1\n' 'kind: 1.5\n'
}

# yq's path .kind follows a merge key. The rule is DOMAIN_YQ_IS_MERGE: a
# quoted "<<", the tag !!merge and an alias key count too. A key with the
# text "<<" and the tag !!null counts too: IsMergeKey reads its text, and
# yq's == is false for it.
@test "domain::spec_driver reports a merge key in the top mapping as rc 2" {
  _driver_cases malformed '<<: {kind: Lo}\n' 'base: &b {kind: Lo}\n<<: *b\n' '"<<": x\nkind: Lo\n' \
    'kind: Lo\n!!merge extra: {a: b}\n' 'a: &m "<<"\n*m : x\nkind: Lo\n' \
    '!!null "<<": {kind: X}\nkind: Lo\n' '!!null <<: {kind: X}\nkind: Lo\n'
}

# yq's path .kind and the Go twin match an alias key by its own name, so
# neither reads *k as kind. DOMAIN_YQ_IS_MERGE counts such a key, and the
# kind read has a check of its own for it too.
@test "domain::spec_driver reports an alias key that names kind as rc 2" {
  _driver_cases malformed 'a: &k kind\n*k : Lo\n' 'a: &kind x\n*kind : Lo\n'
}

# An alias key in the top mapping is rc 2 whatever it names: it counts as a
# merge key (DOMAIN_YQ_IS_MERGE), the rule of the cluster_name reads and of
# the name read of lo bootstrap too. yq and the Go twin match an alias key
# by its own name, but yq skips an earlier key of that name in `...`.
# Before the alias rule, the kind read
# gave lo for the first two rows. An alias key below the top mapping does
# not count. Go twin: the rows of the alias keys in TestSpecDriverKindShapes
# (internal/domain).
@test "domain::spec_driver reports each alias key in the top mapping as rc 2" {
  _driver_cases malformed 'a: &m other\n*m : x\nkind: Lo\n' 'kind: Lo\na: &m b\n*m : c\n'
  _driver_cases lo 'kind: Lo\nx: {a: &m b, *m : c}\n'
}

# A value with the tag !!null is no kind, whatever its node kind: yq reads a
# list or a mapping with that tag as a null, and the Go twin reads it so too
# (before, it refused it as a kind that is not a scalar). yq prints no list
# or mapping with the tag !!null: the stub (_kind_read_stub_reply in
# test_helper.bash) stands in for such an output in the last rows. Go twin:
# the rows of the tag !!null in TestSpecDriverKindShapes (internal/domain).
@test "domain::spec_driver reads a list or a mapping with the tag !!null as no kind" {
  local srcs=('kind: !!null [a]\n' 'kind: !!null {a: b}\n' 'kind: !!null\n  - a\n'
    'kind: !!null\n  a: b\n' 'x: &a !!null [a]\nkind: *a\n') src reply fb
  _driver_cases none "${srcs[@]}"
  # A file that does not parse gives no kind too: each row must parse.
  for src in "${srcs[@]}"; do
    printf '%b' "${src}" > "${SPEC}"
    run domain::spec_parses "${SPEC}"
    [[ "${status}" == 0 ]] || { echo "'${src}' does not parse: rc ${status}"; return 1; }
  done
  printf 'kind: KubeOne\n' > "${SPEC}"
  for reply in $'0\n0\n1\nseq\n!!null\n-' $'0\n0\n1\nmap\n!!null\n-'; do
    for fb in "" lo; do
      _kind_read_stub_reply "${reply}"
      run domain::spec_driver "${SPEC}" ${fb:+"${fb}"}
      unset -f yq
      if [[ -z "${fb}" ]]; then
        [[ "${status}" == 1 && -z "${output}" ]]
      else
        [[ "${status}" == 0 && "${output}" == lo ]]
      fi || { echo "reply '${reply//$'\n'/|}' (fallback '${fb}'): rc ${status}, output '${output}', want no kind"; return 1; }
    done
  done
}

# The text must be a bare name before the lowercase: bash cannot hold the
# NUL (it dropped the NUL and read lo).
@test "domain::spec_driver reports a kind text that is not a bare name before the lowercase as rc 2" {
  _driver_cases malformed 'kind: "lo\\0"\n'
  # Pin row: the shape guard refused a text over two lines before this rule
  # too.
  _driver_cases malformed 'kind: |\n  lo\n  x\n'
}

# The Kelvin sign (U+212A) lowercases to k in a UTF-8 locale only, so the
# row runs in C.UTF-8: there, the lowercase before the shape guard read
# kubeone.
@test "domain::spec_driver reports a kind with the Kelvin sign as rc 2 in a UTF-8 locale" {
  export LC_ALL=C.UTF-8
  _driver_cases malformed 'kind: "\\u212Aubeone"\n'
}

# An alias as the kind counts with the node that it names: the last anchor
# of that name before the alias, as yaml.v3 resolves it. The bash reader
# refused every alias as the kind before this rule (the text *d is not a
# bare name).
@test "domain::spec_driver reads an alias as the kind as the node that it names" {
  _driver_cases kubeone 'base: &d KubeOne\nkind: *d\n'
  _driver_cases lo 'a: &d Lo\nkind: *d\nb: &d KubeOne\n'
  _driver_cases none 'base: &d ~\nkind: *d\n'
  # Pin rows: refused before this rule too (as the text *d).
  _driver_cases malformed 'base: &d [lo]\nkind: *d\n' 'base: &d false\nkind: *d\n' 'base: &d !x lo\nkind: *d\n'
  # In a file with a key name twice in one mapping, an alias as the kind is
  # rc 2: DOMAIN_YQ_DEREF finds the anchor with `...`, which skips an earlier
  # entry of a repeated name. In the first file it read Lo, and the Go twin
  # reads KubeOne (the anchor in the earlier entry of o.m).
  _driver_cases malformed 'a: &k Lo\no: {m: &k KubeOne, m: 1}\nkind: *k\n' 'a: &k Lo\nkind: *k\nx: {k: 1, k: 2}\n'
  # Pin row: a key twice and no alias.
  _driver_cases lo 'x: {k: 1, k: 2}\nkind: Lo\n'
}

# A null or empty kind is no kind. The empty kind before a key with the tag
# ! does not own that tag (it is the tag of the key). Pin rows: no kind
# before this rule too.
@test "domain::spec_driver reads a null or empty kind as no kind" {
  _driver_cases none 'kind:\nmetadata: {name: x}\n' 'kind: ~\n' 'kind: ""\n' 'kind: !!null lo\n' \
    'kind: !!str\nmetadata: {name: x}\n' 'kind:\n! x: y\n'
}

# A key kind with the tag !!null is not the kind key (yq's == gives false
# for a null). The path .kind read such a key as the kind key.
@test "domain::spec_driver reads the kind in each form of the key and the value that both readers agree on" {
  _driver_cases none '!!null kind: KubeOne\n'
  # Pin rows: the same answer before this rule (beside a kind key, the path
  # .kind gave the last key).
  _driver_cases kubeone '"kind": KubeOne\n' "'kind': KubeOne\n" '!!str kind: KubeOne\n' \
    'kind: !!str KubeOne\n' 'kind: "KubeOne"\n' 'kind: &k KubeOne\n'
  _driver_cases lo '!!null kind: KubeOne\nkind: Lo\n'
  # A byte order mark (BOM) at the start of a later line: both readers read
  # the file, and the key after the BOM is not the key kind. Pin rows.
  _driver_cases kubeone 'kind: KubeOne\n\xef\xbb\xbfa: 1\n'
  _driver_cases none 'a: 1\n\xef\xbb\xbfkind: KubeOne\n'
}

# yq and yaml.v3 do not parse some files in the same way: one reader refuses
# the file and the other reads it. Then one implementation gives no kind (the
# fallback, when given) and the other the kind, never another kind. The
# parsers are not made equal: the rows pin the answers of the pinned yq, so
# a change of yq shows. Go twin: TestSpecDriverParserDifferences
# (internal/domain), with the answers of yaml.v3.
@test "domain::spec_driver keeps its answer for the files that yq and yaml.v3 do not parse in the same way" {
  # yaml.v3 refuses a dot in an anchor name, and yq reads the kind.
  _driver_cases kubeone 'kind: &a.b KubeOne\n'
  # Both readers refuse a flow mapping with no blank after the colon: both
  # implementations give no kind.
  _driver_cases none '{kind:[lo]}\n'
  # yq refuses a comment with no blank after a quoted value. yaml.v3 reads
  # kubeone. yq 4.53.3 and 4.54.1 read kubeone too.
  _driver_cases none 'kind: "KubeOne"#comment\n'
}

# domain::spec_parses tells a spec that does not parse from a spec without a
# kind: domain::spec_driver gives the fallback for both, and a caller that
# must not act on the fallback runs this check first. Go twin: TestParseSpec
# (internal/domain).
@test "domain::spec_parses answers rc 0 for a spec that parses and rc 1 for one that does not, with no output" {
  local src
  for src in 'kind: KubeOne\n' 'metadata: { name: nokind }\n' '- kind\n- KubeOne\n' '' '# only a comment\n'; do
    printf '%b' "${src}" > "${SPEC}"
    run domain::spec_parses "${SPEC}"
    [[ "${status}" == 0 && -z "${output}" ]] \
      || { echo "'${src}': rc ${status}, output '${output}', want rc 0 and no output"; return 1; }
  done
  for src in 'kind: [unclosed\n' 'kind: KubeOne\nmetadata: { name: bad\nspec: {}\n' 'kind: KubeOne\n  bad: indent\n'; do
    printf '%b' "${src}" > "${SPEC}"
    run domain::spec_parses "${SPEC}"
    [[ "${status}" == 1 && -z "${output}" ]] \
      || { echo "'${src}': rc ${status}, output '${output}', want rc 1 and no output"; return 1; }
  done
  run domain::spec_parses "${BATS_TEST_TMPDIR}/missing.yaml"
  [[ "${status}" == 1 && -z "${output}" ]] \
    || { echo "a missing file: rc ${status}, output '${output}', want rc 1 and no output"; return 1; }
}

# Only rc 1 means that the file does not parse. When yq itself fails, the
# check answers the code of the shell (127: no yq, 126: a yq that cannot
# run), never rc 1, and its callers read that code as a failed check.
@test "domain::spec_parses answers the code of the shell, not rc 1, when there is no yq or yq cannot run" {
  local nyq out rc=0
  printf 'kind: KubeOne\n' > "${SPEC}"
  nyq="$(_path_without_yq "${BATS_TEST_TMPDIR}/no-yq")"
  out=$(PATH="${nyq}" domain::spec_parses "${SPEC}" 2>&1) || rc=$?
  [[ "${rc}" == 127 && -z "${out}" ]] || { echo "no yq: rc ${rc}, output '${out}', want rc 127 and no output"; return 1; }
  printf '#!/usr/bin/env bash\nexit 0\n' > "${nyq}/yq"
  chmod 644 "${nyq}/yq"
  rc=0
  out=$(PATH="${nyq}" domain::spec_parses "${SPEC}" 2>&1) || rc=$?
  [[ "${rc}" == 126 && -z "${out}" ]] || { echo "a yq that cannot run: rc ${rc}, output '${out}', want rc 126 and no output"; return 1; }
}

# ── domain::driver still answers for a whole domain ───────

@test "domain::driver routes through the shared reader" {
  mkdir -p "${PATH_CLUSTERS}/a.dev"
  printf 'kind: Lo\nmetadata:\n  name: t\n' > "${PATH_CLUSTERS}/a.dev/cluster.lok8s.yaml"
  run domain::driver a.dev
  [ "${status}" -eq 0 ]
  [ "${output}" = "lo" ]
}

@test "domain::driver rejects a malformed kind instead of passing it on" {
  # Behaviour CHANGE, deliberate: it used to echo whatever the file said.
  mkdir -p "${PATH_CLUSTERS}/b.dev"
  printf 'kind: ../../evil\nmetadata:\n  name: t\n' > "${PATH_CLUSTERS}/b.dev/cluster.lok8s.yaml"
  run domain::driver b.dev
  [ "${status}" -ne 0 ]
  [ "${output}" = "" ]
}

@test "domain::driver still answers 'deploy' for a deploy-only domain" {
  mkdir -p "${PATH_CLUSTERS}/c.dev"
  printf 'kind: Deploy\nspec:\n  clusterRef:\n    domain: a.dev\n' \
    > "${PATH_CLUSTERS}/c.dev/deploy.lok8s.yaml"
  run domain::driver c.dev
  [ "${status}" -eq 0 ]
  [ "${output}" = "deploy" ]
}

# A read of the kind that fails or ends early (domain::spec_driver rc 3)
# keeps its rc 3 in domain::driver, so a caller can name the cause. No kind
# and a malformed kind stay rc 1. The Go twin reads the spec in memory.
@test "domain::driver answers rc 3 for a read of the kind that fails or ends early" {
  local mode want spec="${PATH_CLUSTERS}/r.dev/cluster.lok8s.yaml"
  mkdir -p "${PATH_CLUSTERS}/r.dev"
  printf 'kind: Lo\nmetadata:\n  name: t\n' > "${spec}"
  for mode in fail cut; do
    want=kind
    [[ "${mode}" != fail ]] || want="kind parse"
    _kind_read_stub "${mode}"
    run domain::driver r.dev
    unset -f yq
    [[ "${status}" == 3 && -z "${output}" ]] \
      || { echo "${mode}: rc ${status}, output '${output}', want rc 3 and no output"; return 1; }
    [[ "$(_kind_stub_calls)" == "${want}" ]] || { echo "${mode}: the stub answered '$(_kind_stub_calls)', want '${want}'"; return 1; }
  done
  local src
  for src in 'metadata:\n  name: t\n' 'kind: [lo]\n'; do
    printf '%b' "${src}" > "${spec}"
    run domain::driver r.dev
    [[ "${status}" == 1 && -z "${output}" ]] \
      || { echo "'${src}': rc ${status}, output '${output}', want rc 1 and no output"; return 1; }
  done
}

# domain::require_driver names a read of the kind that fails or ends early,
# not a missing spec. A spec with no kind keeps the line of a missing spec.
@test "domain::require_driver names a read of the kind that fails or ends early" {
  local mode spec="${PATH_CLUSTERS}/r.dev/cluster.lok8s.yaml"
  mkdir -p "${PATH_CLUSTERS}/r.dev"
  printf 'kind: Lo\nmetadata:\n  name: t\n' > "${spec}"
  for mode in fail cut; do
    _kind_read_stub "${mode}"
    run domain::require_driver lo r.dev "the image cache"
    unset -f yq
    [[ "${status}" == 1 && "${output}" == "error: failed to read the kind of ${spec}, so lo cannot run the image cache" ]] \
      || { echo "${mode}: rc ${status}, output '${output}'"; return 1; }
  done
  printf 'metadata:\n  name: t\n' > "${spec}"
  run domain::require_driver lo r.dev "the image cache"
  [[ "${status}" == 1 && "${output}" == *"has no readable cluster/deploy spec under clusters/"* ]] \
    || { echo "no kind: rc ${status}, output '${output}'"; return 1; }
}

# ── the drift gate ────────────────────────────────────────

# Every yq read of a `.kind`-rooted accessor. Two earlier drafts of this
# pattern failed, and the lesson of both is the same: STOP ANCHORING ON HOW THE
# CALL IS WRITTEN.
#
#   draft 1 anchored on the shell ASSIGNMENT (`=$(yq`), so `k="$(yq -r '.kind'
#           …)"` — the pre-fix spelling of libs/use:74, one of the thirteen
#           sites #89 converged — walked straight through it;
#   draft 2 anchored on the QUOTING (a literal `'` before `.kind`), so
#           `kind=$(yq -r ".kind // \"\"" "${spec}")` walked through instead.
#           Not an exotic spelling: .lok8s holds dozens of double-quoted yq
#           programs, and this PR's own new reader (utils/spec.sh) is one.
#
# Both anchors were incidental syntax. What identifies a driver read is the
# ACCESSOR — a path expression rooted at the document's `kind` — so that is
# what the pattern matches, in whatever notation:
#
#   '.kind'   ".kind"   .kind   '.spec.kind'   '.["kind"]'   ".[\"kind\"]"
#   '.spec["kind"]'     '.["spec"].kind'       "${root}.kind"
#
# and, separately, the same accessor written into a VARIABLE that is handed to
# yq later (`q='.kind'; yq -r "${q}" …`) — caught where the program is written
# rather than where it is run, because that is the only place it exists as text.
#
# The leading-delimiter class (quote, whitespace, `}`, `|`) is what keeps
# `.kind` at the ROOT: `.metadata.kind` and `.items[].kind` are preceded by a
# word character or `]` and do not match. `|` is in the class (#143): a
# pipeline stage — `select(documentIndex == 0)|.kind` — starts a new
# expression. (Its `.kind` is root-anchored when the stage input is the
# document root; `.items[]|.kind` also matches, which is deliberate parity
# with the spaced `.items[] | .kind` the class already caught.) `(` is deliberately NOT in
# the class, so a bare `select(.kind == …)` — a Kubernetes object kind, not a
# driver — stays out; the grouping shape that costs is item 8 below. Flags no
# longer break the match either: draft 2's `yq [^)]*` span was defeated by any
# `)` in between, e.g. `yq --arg d "$(date)" -r '.kind'`.
#
# WHAT THIS PATTERN CANNOT CATCH — the honest boundary, because a third false
# anchor dressed up as completeness would be worse than a named gap:
#
#   1. a yq call whose program sits on a DIFFERENT LINE (backslash
#      continuation, or a heredoc body), unless that program is also written as
#      a quoted assignment somewhere;
#   2. a program in which the word `kind` itself is interpolated —
#      `f=kind; yq -r ".${f}"`, `yq -r ".$(echo kind)"`;
#   3. a program assembled by printf/concatenation into a variable that is not
#      a single quoted literal — `q="."; q+="kind"`;
#   4. yq reached through an alias or a variable rather than the literal token
#      (`${YQ} -r '.kind'`, a `_yq()` wrapper) — Part A keys on `yq`;
#   5. a driver read that never uses yq at all: `grep '^kind:' | cut -d: -f2`,
#      jq over converted JSON, python;
#   6. a root `kind` reached indirectly — `.. | select(…)`, `to_entries`,
#      `with(.; .kind)`. domain::spec_driver itself reads the kind key
#      through to_entries, so the sweep does not see the reader;
#   7. anything outside `.lok8s`, or in a file without a bash/argsh header
#      (see shell_sources in tests/test_helper.bash);
#   8. a grouped root read — `kind=$(yq -r '(.kind) // ""' …)` — because
#      admitting `(` to the delimiter class would also match
#      `select(.kind == …)`, a Kubernetes object kind (#143);
#   9. no-space operator siblings of the pipe shape whose leading char is not
#      in the class — `//.kind` (alternative), `,.kind` (comma sequence) —
#      and quoted/indirect spellings: `."kind"`, `getpath(["kind"])`,
#      `.[$k]`. Same trade as item 8: each candidate delimiter (`/`, `,`)
#      also appears mid-expression in non-driver programs.
#
# 1–3, 6, 8 and 9 are reachable by a determined author. None of them is the shape a
# fourteenth copy actually takes — every one of the thirteen #89 converged was
# a plain one-line quoted read — so the gate is aimed at drift, not at an
# adversary. The anti-vacuity canaries below are what keep it aimed at all.
#
# Comment lines are dropped: prose that quotes the pattern (utils/domain.sh's
# own docstring does) is not a read.
_kind_accessor_re() {
  printf '%s' '\.(spec|\[[^]]*spec[^]]*\])?\.?(\[[^]]*kind[^]]*\]|kind([^[:alnum:]_]|$))'
}

# Part A — the accessor handed to yq on the same line.
_kind_read_re() {
  local q=\'
  printf '%s' "yq.*[[:space:]\"${q}}|]$(_kind_accessor_re)"
}

# Part B — the accessor written into a variable, for a yq call further down.
_kind_query_re() {
  local q=\'
  printf '%s' "=[\"${q}|]$(_kind_accessor_re)"
}

_kind_reads() {
  local -a files=()
  mapfile -t files < <(shell_sources)
  # shell_sources has already said why on stderr. Returning early matters:
  # `grep` with no file arguments would read stdin and hang the suite.
  (( ${#files[@]} )) || return 1
  { grep -nE "$(_kind_read_re)"  "${files[@]}" 2>/dev/null
    grep -nE "$(_kind_query_re)" "${files[@]}" 2>/dev/null
  } | grep -vE ':[0-9]+:[[:space:]]*#' \
    | sed "s|^${_PROJECT_ROOT}/||" \
    | sort -u
}

# Every read that is NOT a cluster-driver read, with the reason. One entry per
# line: <path>|<substring that identifies the line>.
#
# Adding an entry here is a decision, not a formality — if the line reads a
# CLUSTER SPEC's .kind to pick a driver, it belongs in domain::spec_driver.
_allowed_kind_reads() {
  cat <<'ALLOW'
.lok8s/libs/crds|kind=$(yq -r '.kind | downcase' "${schema}")
.lok8s/libs/addons|kind=$(yq -r '.kind // ""' "${dir}/chart.yaml"
.lok8s/libs/build|doc_count=$(yq -N '.kind' "${artifact}"
.lok8s/libs/hooks|kind="$(printf '%s' "${doc}" | yq -r '.kind // ""')"
.lok8s/libs/lint|lint::_yq spec_kind "${spec_file}" "${fields}" -r '.kind // ""'
.lok8s/libs/lint|lint::_yq spec_runtime "${spec_file}" "${fields}" -r '.spec.kind // .kind // ""'
.lok8s/libs/kubehz/hosted|kind=$(yq -r '.kind' "${cluster_yaml}")
.lok8s/utils/kapply.sh|yq -r 'select(.kind == "Deployment"
.lok8s/utils/kapply.sh|label=$(printf '%s' "${sel}" | yq 'select(document_index == 0) | .kind + "/" + .metadata.name'
.lok8s/libs/doctor|select(documentIndex == 0 and .kind == "Project")
.lok8s/drivers/kubeone/main|doc="$(yq -o json '{"kind": .kind, "apiVersion": .apiVersion
ALLOW
}
# Reasons, in the same order:
#   libs/crds         — the kind of a CRD SCHEMA source, not a cluster spec.
#   libs/addons       — a khelm chart.yaml's kind (ChartRenderer), not a driver.
#   libs/build        — counts documents in a rendered artifact.
#   libs/hooks        — a Kubernetes manifest document's kind, read per document
#                       out of a `select(documentIndex == …)` split and handed to
#                       hooks::_live_images to query the live object. Nothing to
#                       do with a cluster driver.
#   libs/lint (×2)    — VALIDATES the kind field, so it must see the raw value
#                       exactly as written, including a malformed one. lint::schema
#                       reports a MISSING `kind` / `spec.kind`; routing it through
#                       domain::spec_driver would collapse "absent" and
#                       "malformed" into one answer, which is the opposite of
#                       what a linter is for.
#   libs/kubehz/hosted — the wire field of the hosted-cluster payload. It goes
#                       to the kubehz API in the spec's original case
#                       ("KubeOne", not "kubeone"); lowercasing it here would
#                       change a cross-repo contract, so it stays until the API
#                       side is checked. This is the one item of #89 that this
#                       change does not close.
#   utils/kapply.sh   — `select(.kind == "Deployment" or .kind == …)` over a
#                       manifest stream: a Kubernetes object kind. It is listed
#                       because the widened accessor class matches the SECOND
#                       and third `.kind` in that select (each preceded by a
#                       space, not by `(`). The row is the price of catching
#                       `yq -r .kind` and `| .kind`, and it is a cheap one.
#   utils/kapply.sh (label) — the kind and the name of the first manifest
#                       object that the immutable-field heal recreates, for
#                       its log line: a Kubernetes object kind.
#   libs/doctor       — the kind of lok8s.yaml (a Project document), read to
#                       find the selected implementation. Not a cluster spec.
#   drivers/kubeone/main: the kind and the apiVersion of the KubeOne manifest
#                       that the inventory build wrote (_check_inventory): it
#                       must be a KubeOneCluster before the pins of its hosts
#                       are compared. A Kubernetes object kind, not a cluster
#                       driver.

# Every spelling the sweep is claimed to cover, as a line it must match. This
# is the gate's real anti-vacuity check: it does not depend on any particular
# file still being written a particular way.
#
# Draft 2's canary pinned the FILE (libs/hooks) rather than the FORM, so it
# only worked while libs/hooks:130 happened to be the sole quoted read in the
# tree. Re-spell that one line and the canary stays green while it stops
# measuring anything. These do not rot: each row IS the spelling.
_kind_read_canaries() {
  cat <<'CANARY'
single-quoted|  kind=$(yq -r '.kind // ""' "${spec}")
double-quoted|  kind=$(yq -r ".kind // \"\"" "${spec}")
quoted assignment|  kind="$(yq -r '.kind' "${spec}")"
bare program|  kind=$(yq -r .kind "${spec}")
flag with a subshell|  kind=$(yq --arg d "$(date)" -r '.kind' "${spec}")
bracket accessor|  kind=$(yq -r '.["kind"]' "${spec}")
escaped bracket accessor|  kind=$(yq -r ".[\"kind\"]" "${spec}")
spec-rooted|  kind=$(yq -r '.spec.kind' "${spec}")
spec-rooted bracket|  kind=$(yq -r '.spec["kind"]' "${spec}")
interpolated prefix|  kind=$(yq -r "${root}.kind" "${spec}")
pipe stage|  kind=$(yq -r "select(documentIndex == 0)|.kind" "${spec}")
program held in a variable|  local q='.kind'
CANARY
}

# ...and the spellings it must NOT match, so widening the accessor class does
# not quietly turn every Kubernetes object-kind read into an allowlist chore.
_kind_read_non_canaries() {
  cat <<'NOPE'
select over a manifest stream|  k=$(yq -r 'select(.kind == "Deployment")' "${f}")
a nested kind|  n=$(yq -r '.metadata.kind' "${f}")
a kind inside a list|  r=$(yq -r '[.kind, .metadata.name] | @tsv' "${f}")
NOPE
}

@test "the .kind sweep still recognises every spelling it claims to cover" {
  # ANTI-VACUITY for the two gates below, both of which assert an ABSENCE and
  # are therefore green when the pattern is broken.
  local re_a re_b label line
  re_a="$(_kind_read_re)"; re_b="$(_kind_query_re)"
  while IFS='|' read -r label line; do
    [[ -n "${label}" ]] || continue
    printf '%s\n' "${line}" | grep -qE "${re_a}|${re_b}" || {
      echo "the sweep no longer matches the ${label} form:" >&2
      echo "  ${line}" >&2
      echo "Part A: ${re_a}" >&2
      echo "Part B: ${re_b}" >&2
      return 1
    }
  done < <(_kind_read_canaries)

  while IFS='|' read -r label line; do
    [[ -n "${label}" ]] || continue
    if printf '%s\n' "${line}" | grep -qE "${re_a}|${re_b}"; then
      echo "the sweep now matches ${label}, which is a Kubernetes object kind" >&2
      echo "and not a driver read:" >&2
      echo "  ${line}" >&2
      return 1
    fi
  done < <(_kind_read_non_canaries)
}

@test "every remaining .kind read is either the shared reader or allowlisted" {
  local hits; hits="$(_kind_reads)"
  # ANTI-VACUITY: the sweep must find a read that it can see. The canary test
  # above proves the PATTERN; this proves it is still being pointed at the
  # tree. The reader itself reads the kind key through to_entries (item 6),
  # so the anchor is the raw kind read of lint::schema in libs/lint.
  [[ "${hits}" == *".lok8s/libs/lint:"* ]] || {
    echo "the sweep did not even find the kind read of lint::schema: the" >&2
    echo "grep in _kind_reads is stale, not the code." >&2
    echo "${hits}" >&2
    return 1
  }

  local -a unexpected=()
  local line path allowed ok
  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    path="${line%%:*}"
    ok=0
    while IFS='|' read -r a_path a_frag; do
      [[ -n "${a_path}" ]] || continue
      [[ "${path}" == "${a_path}" ]] || continue
      [[ "${line}" == *"${a_frag}"* ]] || continue
      ok=1
      break
    done < <(_allowed_kind_reads)
    (( ok )) || unexpected+=("${line}")
  done <<< "${hits}"

  [ "${#unexpected[@]}" -eq 0 ] || {
    echo "a private read of .kind reappeared:" >&2
    printf '  %s\n' "${unexpected[@]}" >&2
    echo "Use domain::spec_driver (issue #89). If the line reads a Kubernetes" >&2
    echo "object kind rather than a cluster driver, add it to" >&2
    echo "_allowed_kind_reads with a reason." >&2
    return 1
  }
}

@test "the allowlist has no stale entries" {
  # The other half of the gate. Without this, a converged site could leave its
  # exemption behind and the next copy in that file would sail through.
  #
  # The comparison is against the SWEEP OUTPUT, not against the file. An
  # earlier version grepped the file directly, which let a row survive that the
  # sweep could never produce: two rows here — libs/hooks (quoted) and
  # libs/lint's spec_runtime (`.spec.kind`) — matched their files fine while
  # being invisible to the sweep, so they exempted nothing and hid the fact
  # that the pattern was too narrow. Matching the sweep makes a row that
  # exempts nothing fail as loudly as a row whose code is gone.
  local hits; hits="$(_kind_reads)"
  local -a stale=()
  local a_path a_frag line found
  while IFS='|' read -r a_path a_frag; do
    [[ -n "${a_path}" ]] || continue
    found=0
    while IFS= read -r line; do
      [[ -n "${line}" ]] || continue
      [[ "${line%%:*}" == "${a_path}" ]] || continue
      [[ "${line}" == *"${a_frag}"* ]] || continue
      found=1
      break
    done <<< "${hits}"
    (( found )) || stale+=("${a_path} | ${a_frag}")
  done < <(_allowed_kind_reads)

  [ "${#stale[@]}" -eq 0 ] || {
    echo "these allowlist entries exempt nothing the sweep finds — either the" >&2
    echo "code is gone (remove the row) or the sweep no longer sees it (fix" >&2
    echo "the pattern in _kind_reads):" >&2
    printf '  %s\n' "${stale[@]}" >&2
    return 1
  }
}

@test "no lib lowercases a driver with the maskable yq-into-tr pipeline" {
  # The third disagreement. `yq … | tr` cannot fail: tr returns 0 and the
  # caller reads an empty driver. domain::spec_driver uses bash's `,,`.
  #
  # Built from the same accessor as the sweep above, so the two cannot drift —
  # this gate used to carry its own `yq [^)]*\.kind` copy and inherited every
  # evasion the sweep had.
  local re; re="$(_kind_read_re).*\| *tr "
  assert_pattern_matches "yq-into-tr gate" "${re}" \
    'd=$(yq -r ".kind" "${f}" | tr "[:upper:]" "[:lower:]")'
  # ...and that the file sweep still has a tree to look at. `|| true` below
  # would otherwise swallow shell_sources' own failure.
  shell_sources >/dev/null

  local hits
  hits=$(shell_sources | xargs grep -nE "${re}" 2>/dev/null || true)
  [ -z "${hits}" ] || {
    echo "a yq-into-tr driver read reappeared:" >&2
    echo "${hits}" >&2
    return 1
  }
}

# The end line of the read holds a nonce that od reads from /dev/urandom.
# When od fails or prints no nonce of 32 hex digits, lo cannot tell a read
# that ended early: rc 3, never the fallback, and yq does not run.
@test "domain::spec_driver answers rc 3 when od fails or prints no nonce" {
  local mode fb
  printf 'kind: KubeOne\nmetadata:\n  name: t\n' > "${SPEC}"
  for mode in fail short; do
    for fb in "" lo; do
      if [[ "${mode}" == fail ]]; then
        od() { return 1; }
      else
        od() { echo " 0a 0b"; }
      fi
      _kind_read_stub fail
      run domain::spec_driver "${SPEC}" ${fb:+"${fb}"}
      unset -f od yq
      [[ "${status}" == 3 && -z "${output}" ]] \
        || { echo "od ${mode} (fallback '${fb}'): rc ${status}, output '${output}', want rc 3 and no output"; return 1; }
      [[ -z "$(_kind_stub_calls)" ]] || { echo "od ${mode}: yq ran: $(_kind_stub_calls)"; return 1; }
    done
  done
}
