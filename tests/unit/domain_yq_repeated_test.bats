#!/usr/bin/env bats
# domain_yq_repeated_test.bats: DOMAIN_YQ_REPEATED (utils/domain.sh): a key
# name twice in one mapping of the document, with the key names of yq. Go
# twin: yqsem.HasRepeatedKey, with the same rows (TestHasRepeatedKey in
# internal/yqsem/yqsem_test.go).

setup() {
  load "../test_helper"
  setup_tmpdir
}

_repeated_read() {
  yq -r "select(document_index == 0) | . as \$doc | ${DOMAIN_YQ_REPEATED}" "${1}" 2>/dev/null
}

# _repeated <want> <content>: the rule on the content (printf %b).
_repeated() {
  local f="${BATS_TEST_TMPDIR}/doc.yaml"
  printf '%b' "${2}" > "${f}"
  run _repeated_read "${f}"
  [[ "${status}" -eq 0 && "${output}" == "${1}" ]] \
    || { echo "content '${2}': status ${status}, output '${output}', want ${1}"; return 1; }
}

@test "DOMAIN_YQ_REPEATED finds a key name twice in one mapping, with the key names of yq" {
  _repeated false 'a: 1\nb: {c: 2}\n'
  _repeated true 'k: 1\nk: 2\n'
  _repeated true 'l: [{z: 1, z: 2}]\n'
  _repeated true '? {k: 1, k: 2}\n: v\n'
  # in an entry that a key name twice hides: the outer mapping has one too
  _repeated true 'm: {k: 1, k: 2}\nm: 1\n'
  _repeated true "a: 1\n'a': 2\n"
  _repeated false '~: 1\nnull: 2\n'
  _repeated false '1: 1\n01: 2\n'
  # an alias key has its own name
  _repeated true 'm: &m x\n*m : y\n'
  _repeated false 'k: &m x\nx: 1\n*m : y\n'
  # a mapping and a list as keys have the empty name
  _repeated true '? {a: 1}\n: x\n? [b]\n: y\n'
  _repeated false 'a: {k: 1}\nb: {k: 2}\n'
  # an alias is not followed
  _repeated false 'a: &a {k: 1}\nb: *a\n'
  _repeated true 'a: &a {x: 1}\n<<: *a\n<<: *a\n'
  _repeated false 'k\n'
}
