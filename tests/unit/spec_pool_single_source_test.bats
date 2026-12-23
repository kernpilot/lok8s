#!/usr/bin/env bats
# spec_pool_single_source_test.bats — spec.workers is read in exactly one place.
#
# Why this exists
# ---------------
# Three drivers (kkp, kubeone, capi) build machine deployments from
# `spec.workers`, and each carried its own copy of the same three facts:
# the pool-name regex, the bracket-yq read, and the iteration form. Issue #132
# filed the regex ("Low priority — the three copies are currently identical").
# They were not identical:
#
#   - `drivers/kubeone/config` read the AWS `ami` field through a DOTTED path,
#     `.spec.workers.${pool}.ami`. That is the exact bug the bracket comment two
#     lines above it warns about: yq parses `pool-1` as `pool - 1`, so a
#     hyphenated pool read nothing and every AWS worker silently lost its ami.
#   - `drivers/kkp/main` iterated with `for pool in $(yq …)`. Word-splitting
#     happens BEFORE validation, so a pool named `a b` arrives as two names that
#     each pass the regex on their own. The other two used `while read`.
#
# Both are what "one fact in three places" produces given enough time. The
# reader is now `.lok8s/utils/spec.sh` and this file is the gate that keeps a
# fourth copy from appearing — the drift half is as important as the extraction,
# because an extraction without one just resets the clock.

setup() {
  load "../test_helper"
  setup_tmpdir
  command -v yq &>/dev/null || skip "yq not available"
  UTIL="${_PROJECT_ROOT}/.lok8s/utils/spec.sh"
  import() { :; }
  export -f import
  source "${_PROJECT_ROOT}/.lok8s/utils/spec.sh"

  SPEC="${BATS_TEST_TMPDIR}/cluster.lok8s.yaml"
  cat > "${SPEC}" <<'YAML'
apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata:
  name: test
spec:
  workers:
    pool-1:
      replicas: 3
      type: cx22
      autoscaler:
        min: 0
        max: 9
    plain:
      type: cx32
YAML
}

teardown() { teardown_tmpdir; }

# Everything under .lok8s that is shell, minus the util itself. The file
# predicate is shell_sources from tests/test_helper.bash — this file used to
# carry its own BRE copy of it while two other test files carried ERE copies
# with different exclusions, which is not what a change about single-sourcing
# facts should leave behind.
_adopters() {
  shell_sources | grep -v '/utils/spec\.sh$'
}

# The bracket read, in both spellings yq accepts: `.spec.workers.["x"]` (what
# the util writes) and `.spec.workers["x"]` (no dot — equally valid, and the
# hole found in the first version of this gate, which required the
# dot). Escaped quotes count too, because the util's own read is inside a
# double-quoted program.
_bracket_read_re='spec\.workers\.?\['

# ── the drift gate ────────────────────────────────────────

@test "the util owns the pool-name rule and the tree agrees" {
  # ANTI-VACUITY first: if the regex is not in the util, the sweep below would
  # pass over a repo that lost its single source rather than one that has one.
  grep -q '\[a-zA-Z0-9\]\[a-zA-Z0-9-\]\*\$' "${UTIL}" || {
    echo "the pool-name regex is no longer in ${UTIL} — this gate is measuring" >&2
    echo "nothing. Put the rule back, or repoint this test at its new home." >&2
    return 1
  }

  shell_sources >/dev/null   # `|| true` below would swallow an empty sweep
  local hits
  hits=$(_adopters | xargs grep -nE '\[a-zA-Z0-9\]\[a-zA-Z0-9-\]\*\$' 2>/dev/null || true)
  [ -z "${hits}" ] || {
    echo "a second copy of the pool-name regex reappeared:" >&2
    echo "${hits}" >&2
    echo "Call spec::validate_pool_name instead (issue #132)." >&2
    return 1
  }
}

@test "no driver reads a pool field on its own" {
  # The bracket form. Its only correct home is the shared reader; a copy
  # elsewhere is a place the next hyphen bug can land.
  grep -qE "${_bracket_read_re}" "${UTIL}" || {
    echo "the bracket read is no longer in ${UTIL} — repoint this gate." >&2
    return 1
  }
  # ANTI-VACUITY: the dot is OPTIONAL. `.spec.workers["x"]` is valid yq and the
  # first version of this pattern required the dot, so it matched the util and
  # nothing else — a private copy written the other way sailed through.
  assert_pattern_matches "pool bracket-read gate (no dot)" "${_bracket_read_re}" \
    '  ami=$(yq -r ".spec.workers[\"${pool}\"].ami" "${cluster_yaml}")'
  assert_pattern_matches "pool bracket-read gate (dotted bracket)" "${_bracket_read_re}" \
    '  ami=$(yq -r ".spec.workers.[\"${pool}\"].ami" "${cluster_yaml}")'

  shell_sources >/dev/null   # `|| true` below would swallow an empty sweep
  local hits
  hits=$(_adopters | xargs grep -nE "${_bracket_read_re}" 2>/dev/null || true)
  [ -z "${hits}" ] || {
    echo "a private bracket read of spec.workers reappeared:" >&2
    echo "${hits}" >&2
    echo "Call spec::pool_field instead (issue #132)." >&2
    return 1
  }
}

@test "no dotted read of a pool field survives anywhere" {
  # The bug itself, not the duplication: `.spec.workers.${pool}.x` parses the
  # hyphen as subtraction. It must not exist in any file, util included.
  local re='spec\.workers\.\$\{'
  # ANTI-VACUITY: an absence gate with a broken pattern is indistinguishable
  # from a clean tree. Break the escape and this canary goes red first.
  assert_pattern_matches "dotted pool-read gate" "${re}" \
    '  ami=$(yq -r ".spec.workers.${pool}.ami" "${cluster_yaml}")'

  shell_sources >/dev/null   # `|| true` below would swallow an empty sweep
  local hits
  hits=$(find "${_PROJECT_ROOT}/.lok8s" -type f ! -path '*/init.d/*' -print0 \
    | xargs -0 grep -nE "${re}" 2>/dev/null || true)
  [ -z "${hits}" ] || {
    echo "a dotted read of a pool field is back — yq parses a hyphenated pool" >&2
    echo "name as arithmetic and it silently reads nothing:" >&2
    echo "${hits}" >&2
    return 1
  }
}

@test "no driver iterates spec.workers on its own" {
  grep -q 'spec\.workers // {} | keys' "${UTIL}" || {
    echo "the keys iteration is no longer in ${UTIL} — repoint this gate." >&2
    return 1
  }

  shell_sources >/dev/null   # `|| true` below would swallow an empty sweep
  local hits
  hits=$(_adopters | xargs grep -nE 'spec\.workers[^"]*keys' 2>/dev/null || true)
  [ -z "${hits}" ] || {
    echo "a private iteration of spec.workers reappeared:" >&2
    echo "${hits}" >&2
    echo "Call spec::pool_names / spec::pool_count instead (issue #132)." >&2
    return 1
  }
}

@test "every adopter feeds spec::pool_names to while-read, never to for-in" {
  # `for pool in $(spec::pool_names …)` word-splits before the name is
  # validated, which is what kkp did. The helper's docstring says so; this
  # makes it enforceable.
  local re='for .* in \$\(spec::pool_names'
  # ANTI-VACUITY: same reason as above — this gate found nothing on the day it
  # was written, so nothing but a canary distinguishes it from a dead pattern.
  assert_pattern_matches "pool for-in gate" "${re}" \
    '  for pool in $(spec::pool_names "${cluster_yaml}"); do'

  shell_sources >/dev/null   # `|| true` below would swallow an empty sweep
  local hits
  hits=$(_adopters | xargs grep -nE "${re}" 2>/dev/null || true)
  [ -z "${hits}" ] || {
    echo "a pool loop word-splits the name list before validating it:" >&2
    echo "${hits}" >&2
    return 1
  }
}

# ── the reader's behaviour ────────────────────────────────

@test "spec::validate_pool_name accepts the names Kubernetes accepts" {
  run spec::validate_pool_name "pool-1"; [ "${status}" -eq 0 ]
  run spec::validate_pool_name "a"; [ "${status}" -eq 0 ]
  run spec::validate_pool_name "base-fsn1-cx53"; [ "${status}" -eq 0 ]
}

@test "spec::validate_pool_name rejects a leading hyphen, spaces and quoting" {
  run spec::validate_pool_name "-lead"; [ "${status}" -ne 0 ]
  run spec::validate_pool_name "a b"; [ "${status}" -ne 0 ]
  run spec::validate_pool_name 'a"]|.x'; [ "${status}" -ne 0 ]
  run spec::validate_pool_name ""; [ "${status}" -ne 0 ]
}

@test "spec::pool_field reads a HYPHENATED pool — the arithmetic trap" {
  # This is the regression the dotted form failed. `.spec.workers.pool-1.type`
  # reads as `.spec.workers.pool - 1.type` and yields nothing.
  run spec::pool_field "${SPEC}" "pool-1" type
  [ "${status}" -eq 0 ]
  [ "${output}" = "cx22" ]
}

@test "spec::pool_field reads a nested field" {
  run spec::pool_field "${SPEC}" "pool-1" autoscaler.max
  [ "${status}" -eq 0 ]
  [ "${output}" = "9" ]
}

@test "spec::pool_field returns 0 for a real zero, not the default" {
  # yq's `//` is a FALSY test, not a null test — the reason the default is
  # applied in bash. A pool that scales to zero must not read back as its
  # default.
  run spec::pool_field "${SPEC}" "pool-1" autoscaler.min 7
  [ "${status}" -eq 0 ]
  [ "${output}" = "0" ]
}

@test "spec::pool_field falls back to the default for a missing field" {
  run spec::pool_field "${SPEC}" "plain" replicas 1
  [ "${status}" -eq 0 ]
  [ "${output}" = "1" ]
}

@test "spec::pool_field returns empty (not 'null') with no default" {
  run spec::pool_field "${SPEC}" "plain" replicas
  [ "${status}" -eq 0 ]
  [ "${output}" = "" ]
}

@test "spec::pool_field refuses an invalid pool name before it reaches yq" {
  run spec::pool_field "${SPEC}" 'x"] | .metadata' type
  [ "${status}" -ne 0 ]
}

@test "spec::pool_field refuses a field path that is not a field path" {
  run spec::pool_field "${SPEC}" "plain" 'type | .. | keys'
  [ "${status}" -ne 0 ]
}

@test "spec::pool_names emits one name per line" {
  run spec::pool_names "${SPEC}"
  [ "${status}" -eq 0 ]
  [ "${#lines[@]}" -eq 2 ]
  [[ " ${lines[*]} " == *" pool-1 "* ]]
  [[ " ${lines[*]} " == *" plain "* ]]
}

@test "spec::pool_names and pool_count are quiet on a spec with no workers" {
  local bare="${BATS_TEST_TMPDIR}/bare.yaml"
  printf 'apiVersion: cluster.lok8s.dev/v1beta1\nkind: Lo\nmetadata:\n  name: t\n' > "${bare}"
  run spec::pool_count "${bare}"
  [ "${output}" = "0" ]
  run spec::pool_names "${bare}"
  [ "${output}" = "" ]
}

@test "spec::pool_count counts the pools" {
  run spec::pool_count "${SPEC}"
  [ "${output}" = "2" ]
}

@test "spec::pool_list reads the pools in document order" {
  local -a pools=()
  spec::pool_list pools "${SPEC}"
  [ "${#pools[@]}" = 2 ]
  [ "${pools[0]}" = pool-1 ]
  [ "${pools[1]}" = plain ]
}

@test "spec::read_keys reads an empty last key, and a number key as yq prints it" {
  local -a keys=()
  printf '%s\n' 'm:' '  1: a' '  "": b' > "${BATS_TEST_TMPDIR}/k.yaml"
  spec::read_keys keys "${BATS_TEST_TMPDIR}/k.yaml" '.m'
  [ "${#keys[@]}" = 2 ]
  [ "${keys[0]}" = 1 ]
  [ -z "${keys[1]}" ]
}

@test "spec::read_keys refuses a key with a line end or a NUL, and leaves the array empty" {
  local -a keys=(stale)
  printf '%s\n' 'm:' '  a: 1' '  "b\nc": 2' > "${BATS_TEST_TMPDIR}/k.yaml"
  run spec::read_keys keys "${BATS_TEST_TMPDIR}/k.yaml" '.m'
  assert_failure
  assert_output ""
  printf '%s\n' 'm:' '  a: 1' '  "a\0": 2' > "${BATS_TEST_TMPDIR}/k.yaml"
  if spec::read_keys keys "${BATS_TEST_TMPDIR}/k.yaml" '.m'; then
    echo "a key with a NUL was read" >&2
    return 1
  fi
  [ "${#keys[@]}" = 0 ]
}

@test "spec::read_keys refuses an alias key, a list key, and one key text twice" {
  local -a keys=()
  local doc
  for doc in 'k: &k pool-b|m:|  a: 1|  *k : 2' 'm:|  a: 1|  ? [b]|  : 2' 'm:|  1: a|  "1": b' 'm:|  true: a|  "true": b'; do
    printf '%s\n' "${doc//|/$'\n'}" > "${BATS_TEST_TMPDIR}/k.yaml"
    run spec::read_keys keys "${BATS_TEST_TMPDIR}/k.yaml" '.m'
    assert_failure
    assert_output ""
  done
}

@test "spec::pool_list reads a missing, null or false spec.workers as no pool, and refuses a list, a text and an alias" {
  local -a pools=(stale)
  local doc
  for doc in 'spec: {}' 'spec: {workers: ~}' 'spec: {workers: false}' 'spec: {workers: {}}'; do
    printf '%s\n' "${doc}" > "${BATS_TEST_TMPDIR}/w.yaml"
    spec::pool_list pools "${BATS_TEST_TMPDIR}/w.yaml"
    [ "${#pools[@]}" = 0 ]
  done
  for doc in 'spec: {workers: [a, b]}' 'spec: {workers: a}' 'w: &w {a: 1}|spec: {workers: *w}'; do
    printf '%s\n' "${doc//|/$'\n'}" > "${BATS_TEST_TMPDIR}/w.yaml"
    run spec::pool_list pools "${BATS_TEST_TMPDIR}/w.yaml"
    assert_failure
    assert_output ""
  done
}

@test "spec::pool_list refuses a count cut short that agrees with the keys it could read" {
  # Ten pools: an empty name and nine with a line end. The count read gives
  # 1 (of 10, no line end), and the read of the keys leaves out the nine:
  # the two agreed, and the drivers skipped the empty name, with no worker.
  local -a pools=()
  local i dir="${BATS_TEST_TMPDIR}/stubyq" saved_path="${PATH}"
  {
    printf '%s\n' 'spec:' '  workers:' '    "": {type: cx22}'
    for (( i = 1; i <= 9; i++ )); do printf '    "pool-%s\\nx": {type: cx22}\n' "${i}"; done
  } > "${BATS_TEST_TMPDIR}/w.yaml"
  yq_stub "${dir}" '.spec.workers // {} | keys | length' byte
  PATH="${dir}:${saved_path}"
  run spec::pool_list pools "${BATS_TEST_TMPDIR}/w.yaml"
  PATH="${saved_path}"
  assert_failure
  assert_output ""
}

@test "spec::pool_list refuses spec.workers twice, and spec twice: a path read keeps the last" {
  local -a pools=()
  local doc
  for doc in 'spec:|  workers: {pool-a: {type: cx22}}|  workers: {}' 'spec: {workers: {pool-a: {type: cx22}}}|spec: {}'; do
    printf '%s\n' "${doc//|/$'\n'}" > "${BATS_TEST_TMPDIR}/w.yaml"
    run spec::pool_list pools "${BATS_TEST_TMPDIR}/w.yaml"
    assert_failure
    assert_output ""
  done
}

@test "spec::pool_list refuses workers twice behind an aliased spec, and a file that is not a mapping" {
  local -a pools=()
  local doc
  for doc in 'base: &s|  workers: {pool-a: {type: cx22}}|  workers: {}|spec: *s' 'null' 'abc' '-'; do
    if [[ "${doc}" == - ]]; then
      : > "${BATS_TEST_TMPDIR}/w.yaml"
    else
      printf '%s\n' "${doc//|/$'\n'}" > "${BATS_TEST_TMPDIR}/w.yaml"
    fi
    run spec::pool_list pools "${BATS_TEST_TMPDIR}/w.yaml"
    assert_failure
    assert_output ""
  done
  # An aliased spec with workers once is read.
  printf '%s\n' 'base: &s {workers: {pool-a: {type: cx22}}}' 'spec: *s' > "${BATS_TEST_TMPDIR}/w.yaml"
  spec::pool_list pools "${BATS_TEST_TMPDIR}/w.yaml"
  [ "${#pools[@]}" = 1 ]
  [ "${pools[0]}" = pool-a ]
}

@test "spec::pool_list refuses workers twice beside a merge key, and reads a mapping with no spec as no pool" {
  local -a pools=(stale)
  # A merge key in spec: an explode of spec merged it first and made the
  # two workers keys one, so the pools of the first were lost.
  printf '%s\n' 'base: &s {other: t}' 'spec:' '  <<: *s' '  workers: {pool-a: {type: cx22}}' '  workers: {}' > "${BATS_TEST_TMPDIR}/w.yaml"
  run spec::pool_list pools "${BATS_TEST_TMPDIR}/w.yaml"
  assert_failure
  assert_output ""
  # A mapping with no spec: a read of spec.workers before the counts added
  # the key, and the count found it.
  local doc
  for doc in '{}' 'kind: Lo'; do
    printf '%s\n' "${doc}" > "${BATS_TEST_TMPDIR}/w.yaml"
    pools=(stale)
    spec::pool_list pools "${BATS_TEST_TMPDIR}/w.yaml"
    [ "${#pools[@]}" = 0 ]
  done
}
