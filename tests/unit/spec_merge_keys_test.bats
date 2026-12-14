#!/usr/bin/env bats
# spec_merge_keys_test.bats: spec::merge_keys (utils/spec.sh) with the real yq.
#
# spec::merge_keys lists the keys of a map as yaml.v2 decodes it, on the
# copy of spec::merge_order. The document and the keys of each case are the
# ones of the Go test TestMapKeysYAML11 (internal/yqsem/yaml11merge_test.go):
# keysYAML11Doc and keysYAML11Cases. A value that is not a map ("list")
# prints nothing.

setup() {
  load "../test_helper"
  setup_tmpdir
  if ! command -v yq &>/dev/null; then
    skip "yq not available"
  fi
}

teardown() {
  teardown_tmpdir
}

_keys_doc() {
  cat <<'YAML'
x-a: &a {p: 1, q: 2}
x-b: &b {r: 3, p: 4}
x-c: &c {<<: [*a, *b], s: 5}
x-svc: &svc {web: {image: w}, api: {}}
k:
  after: {<<: *a, z: 1, p: 9}
  before: {z: 1, p: 9, <<: *a}
  nested: {<<: [*c, *b], t: 6}
  twice: {p: 1, p: 2, q: 3}
  alias: *svc
  block: {<<: *svc, db: {}}
  inline: {<<: {t: 6}}
  inlist: {<<: [{u: 7}, *a]}
  quoted: {"<<": 1, z: 2}
  mixed: {z: 0, <<: [*a, *c], 1: i}
  empty: {}
  list: [a, b]
YAML
}

@test "spec::merge_keys lists the keys of each case as yaml.v2 decodes them" {
  local doc row name want got
  doc=$(spec::merge_order "$(_keys_doc)")
  for row in "after|p q z" "before|z p q" "nested|r p q s t" "twice|p q" \
    "alias|web api" "block|web api db" "inline|t" "inlist|p q u" "quoted|<< z" \
    "mixed|z r p q s 1" "empty|" "list|"; do
    name="${row%%|*}"
    want="${row#*|}"
    got=$(spec::merge_quiet spec::merge_keys "${doc}" ".k.${name}" | tr '\n' ' ')
    got="${got% }"
    if [[ "${got}" != "${want}" ]]; then
      echo "${name}: the keys are '${got}', want '${want}'"
      return 1
    fi
  done
}

@test "spec::merge_keys prints no warning of yq under spec::merge_quiet" {
  run spec::merge_quiet spec::merge_keys "$(spec::merge_order "$(_keys_doc)")" '.k.nested'
  assert_success
  assert_output "$(printf '%s\n' r p q s t)"
}
