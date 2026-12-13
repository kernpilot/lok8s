package yqsem

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
	"testing"

	"gopkg.in/yaml.v3"

	"github.com/kernpilot/lok8s/internal/testutil"
)

const fixture = `
str: hello
empty: ""
num: 1.30
t: true
f: false
F: False
FF: FALSE
qf: "false"
tilde: ~
nul: null
bare:
map:
  k: v
seq: [a, b, ~, {x: 1}]
anchor: &a anchored
alias: *a
*a : keyed
`

func parse(t *testing.T) *yaml.Node {
	t.Helper()
	var root yaml.Node
	if err := yaml.Unmarshal([]byte(fixture), &root); err != nil {
		t.Fatal(err)
	}
	return &root
}

// The three alternative-operator flavours, pinned side by side: the row a
// call site migrates to is the behaviour it shipped with, so this table is
// the contract every port reads through.
func TestAlternativeFlavoursPinned(t *testing.T) {
	t.Parallel()
	root := parse(t)
	rows := []struct {
		key                        string
		or, orNull, orLiteralFalse string
	}{
		{"str", "hello", "hello", "hello"},
		{"empty", "", "", ""}, // an empty string is truthy under `//`
		{"num", "1.30", "1.30", "1.30"},
		{"t", "true", "true", "true"},
		{"f", "DEF", "false", "DEF"},
		{"F", "DEF", "False", "False"}, // OrLiteralFalse: the port quirk
		{"FF", "DEF", "FALSE", "FALSE"},
		{"qf", "false", "false", "false"}, // a quoted "false" is a string
		{"tilde", "DEF", "DEF", "DEF"},
		{"nul", "DEF", "DEF", "DEF"},
		{"bare", "DEF", "DEF", "DEF"},
		{"missing", "DEF", "DEF", "DEF"},
		{"map", "DEF", "DEF", "DEF"},
		{"seq", "DEF", "DEF", "DEF"},
		{"alias", "anchored", "anchored", "anchored"},
	}
	for _, r := range rows {
		n := Lookup(root, r.key)
		if got := Or(n, "DEF"); got != r.or {
			t.Errorf("Or(%s) = %q, want %q", r.key, got, r.or)
		}
		if got := OrNull(n, "DEF"); got != r.orNull {
			t.Errorf("OrNull(%s) = %q, want %q", r.key, got, r.orNull)
		}
		if got := OrLiteralFalse(n, "DEF"); got != r.orLiteralFalse {
			t.Errorf("OrLiteralFalse(%s) = %q, want %q", r.key, got, r.orLiteralFalse)
		}
	}
}

func TestRawScalarToStringAndPredicates(t *testing.T) {
	t.Parallel()
	root := parse(t)
	rows := []struct {
		key                      string
		raw, scalar, toString    string
		isNull, isFalse, present bool
	}{
		{"str", "hello", "hello", "hello", false, false, true},
		{"f", "false", "false", "false", false, true, false},
		{"F", "False", "False", "False", false, true, false},
		{"qf", "false", "false", "false", false, false, true},
		{"tilde", "null", "~", "null", true, false, false},
		{"bare", "null", "", "null", true, false, false},
		{"missing", "null", "", "null", true, false, false},
		{"map", "", "", "null", false, false, true},
	}
	for _, r := range rows {
		n := Lookup(root, r.key)
		if got := Raw(n); got != r.raw {
			t.Errorf("Raw(%s) = %q, want %q", r.key, got, r.raw)
		}
		if got := Scalar(n); got != r.scalar {
			t.Errorf("Scalar(%s) = %q, want %q", r.key, got, r.scalar)
		}
		if got := ToString(n); got != r.toString {
			t.Errorf("ToString(%s) = %q, want %q", r.key, got, r.toString)
		}
		if got := IsNull(n); got != r.isNull {
			t.Errorf("IsNull(%s) = %v, want %v", r.key, got, r.isNull)
		}
		if got := IsFalse(n); got != r.isFalse {
			t.Errorf("IsFalse(%s) = %v, want %v", r.key, got, r.isFalse)
		}
		if got := Present(n); got != r.present {
			t.Errorf("Present(%s) = %v, want %v", r.key, got, r.present)
		}
	}
}

func TestWalkers(t *testing.T) {
	t.Parallel()
	root := parse(t)
	if got := Scalar(Lookup(root, "map", "k")); got != "v" {
		t.Errorf("Lookup map.k = %q", got)
	}
	if Lookup(root, "str", "k") != nil {
		t.Error("Lookup through a scalar must be nil")
	}
	if Lookup(root, "map", "missing") != nil {
		t.Error("Lookup of a missing key must be nil")
	}
	if !HasKey(root, "map") || HasKey(root, "nope") || HasKey(Lookup(root, "str"), "x") {
		t.Error("HasKey")
	}
	// An alias key has its own name (*a is the key a), as in yq.
	if got := Scalar(MapGet(root, "a")); got != "keyed" || !HasKey(root, "a") {
		t.Errorf("an alias key matches its own name: got %q", got)
	}
	if MapGet(root, "anchored") != nil || HasKey(root, "anchored") {
		t.Error("an alias key must not match the text that it names")
	}
	keys, ok := MapKeys(Lookup(root, "map"))
	if !ok || !reflect.DeepEqual(keys, []string{"k"}) {
		t.Errorf("MapKeys = %v, %v", keys, ok)
	}
	if _, ok := MapKeys(Lookup(root, "seq")); ok {
		t.Error("MapKeys on a sequence must report !ok")
	}
	items := SeqItems(Lookup(root, "seq"))
	if len(items) != 4 || Scalar(items[0]) != "a" || !IsNull(items[2]) || items[3].Kind != yaml.MappingNode {
		t.Errorf("SeqItems = %v", items)
	}
	if SeqItems(Lookup(root, "map")) != nil {
		t.Error("SeqItems on a mapping must be nil")
	}
	// Deref: document → value, alias → target, empty document → nil.
	if Deref(root).Kind != yaml.MappingNode {
		t.Error("Deref(document) must yield the mapping")
	}
	if Deref(&yaml.Node{Kind: yaml.DocumentNode}) != nil {
		t.Error("Deref(empty document) must be nil")
	}
	if Deref(nil) != nil {
		t.Error("Deref(nil)")
	}
}

// Doc keeps the bash `$(yq … file)` split: a file that does not load reads
// "" everywhere (the yq call failed), a missing path reads "null"/default.
func TestDocLoadStates(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	good := filepath.Join(dir, "good.yaml")
	if err := os.WriteFile(good, []byte("spec:\n  a: x\n  off: false\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	bad := filepath.Join(dir, "bad.yaml")
	if err := os.WriteFile(bad, []byte("a: [\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	d := Load(good)
	if !d.OK() {
		t.Fatalf("Load(good): %v", d.Err)
	}
	if got := d.Raw("spec", "a"); got != "x" {
		t.Errorf("Raw = %q", got)
	}
	if got := d.Raw("spec", "missing"); got != "null" {
		t.Errorf("Raw(missing) = %q", got)
	}
	if got := d.Or("DEF", "spec", "off"); got != "DEF" {
		t.Errorf("Or(false) = %q", got)
	}
	if got := d.OrChain("DEF", []string{"spec", "off"}, []string{"spec", "a"}); got != "x" {
		t.Errorf("OrChain = %q", got)
	}
	if got := d.OrChain("DEF", []string{"spec", "off"}); got != "DEF" {
		t.Errorf("OrChain(all falsy) = %q", got)
	}
	if !d.Present("spec", "a") || d.Present("spec", "off") || d.Present("nope") {
		t.Error("Present")
	}
	for _, path := range []string{bad, filepath.Join(dir, "missing.yaml")} {
		d := Load(path)
		if d.OK() {
			t.Errorf("Load(%s) must not be ok", path)
		}
		if d.Raw("spec") != "" || d.Or("DEF", "spec") != "" || d.OrChain("DEF", []string{"spec"}) != "" {
			t.Errorf("a failed load reads \"\" everywhere: %s", path)
		}
		if d.Lookup("spec") != nil || d.Present("spec") {
			t.Errorf("a failed load resolves nothing: %s", path)
		}
	}
	if LoadNode(bad) != nil || LoadNode(good) == nil {
		t.Error("LoadNode")
	}
}

// LookupMerged walks a path through MapGetMerged (merge.go): merge keys
// resolve the way yq does with --yaml-fix-merge-anchor-to-spec (pinned
// against the yq of .bin/b.yaml by tests/unit/lo_dns_search_test.bats and
// the parity harnesses through the spec.network.dnsSearch reader).
func TestLookupMerged(t *testing.T) {
	var root yaml.Node
	if err := yaml.Unmarshal([]byte(`
a: &a {k: from-a, only-a: 1}
b: &b {k: from-b, only-b: 2}
c: &c {<<: *b}
self: &self {x: 1}
one: {<<: *a}
local: {k: local, <<: *a}
first: {<<: [*a, *b]}
nested: {<<: *c}
quoted: {"<<": *a}
deep: {<<: *a, sub: {<<: *b}}
`), &root); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		path []string
		want string // "" = nil
	}{
		{[]string{"one", "k"}, "from-a"},
		{[]string{"local", "k"}, "local"},
		{[]string{"first", "k"}, "from-a"},
		{[]string{"first", "only-b"}, "2"},
		{[]string{"nested", "k"}, "from-b"},
		{[]string{"quoted", "k"}, ""},
		{[]string{"deep", "sub", "only-b"}, "2"},
		{[]string{"one", "missing"}, ""},
		{[]string{"self", "x"}, "1"},
	} {
		n, err := LookupMerged(&root, tc.path...)
		if err != nil {
			t.Fatalf("LookupMerged(%v): %v", tc.path, err)
		}
		got := ""
		if n != nil {
			got = n.Value
		}
		if got != tc.want {
			t.Errorf("LookupMerged(%v) = %q, want %q", tc.path, got, tc.want)
		}
	}
	// Plain Lookup does not merge.
	if n := Lookup(&root, "one", "k"); n != nil {
		t.Errorf("Lookup follows merge keys: %q", n.Value)
	}
}

// A map that merges itself is MapGetMerged's ErrMergeCycle, not a loop.
func TestLookupMergedStopsOnAMergeCycle(t *testing.T) {
	m := &yaml.Node{Kind: yaml.MappingNode}
	alias := &yaml.Node{Kind: yaml.AliasNode, Alias: m}
	m.Content = []*yaml.Node{{Kind: yaml.ScalarNode, Tag: "!!merge", Value: "<<"}, alias}
	root := &yaml.Node{Kind: yaml.MappingNode, Content: []*yaml.Node{{Kind: yaml.ScalarNode, Tag: "!!str", Value: "m"}, m}}
	if n, err := LookupMerged(root, "m", "k"); err == nil {
		t.Fatalf("LookupMerged on a merge cycle = %v, nil error", n)
	}
}

// lookupCases are the key names and the repeated keys of a yq path read,
// pinned to the pinned yq (TestLookupMatchesYq): want is what
// `yq -r '<path> | tostring'` prints, has what `has("<last key>")` prints on
// the mapping before the last key. A key name twice in one mapping is not
// valid YAML, but yq and yaml.v3 read it, and yq reads the last entry.
var lookupCases = []struct {
	name, src string
	path      []string
	want      string
	has       bool
}{
	{"the last of two entries", "k: 1\nk: 2\n", []string{"k"}, "2", true},
	{"another key between the two entries", "k: 1\no: 2\nk: 3\n", []string{"k"}, "3", true},
	{"a plain and a quoted key are one name", "a: 1\n'a': 2\n\"a\": 3\n", []string{"a"}, "3", true},
	{"a tag on the key", "a: 1\n!!str a: 2\n", []string{"a"}, "2", true},
	{"a number and its quoted text are one name", "1: one\n\"1\": two\n", []string{"1"}, "two", true},
	{"a bool and its quoted text are one name", "true: t1\n\"true\": t2\n", []string{"true"}, "t2", true},
	{"an escape and its text are one name", "\"a\\x62\": 1\nab: 2\n", []string{"ab"}, "2", true},
	{"~ and null are two names: ~", "~: 1\nnull: 2\n", []string{"~"}, "1", true},
	{"~ and null are two names: null", "~: 1\nnull: 2\n", []string{"null"}, "2", true},
	{"1 and 01 are two names", "1: 1\n01: 2\n", []string{"1"}, "1", true},
	{"a mapping as a key has the empty name", "? {x: 1}\n: m\n\"\": e\n", []string{""}, "e", true},
	{"a list as a key after the empty key", "\"\": e\n? [1]\n: s\n", []string{""}, "s", true},
	{"an alias key matches its own name", "m: &m first\n*m : second\n", []string{"m"}, "second", true},
	{"an alias key does not match the text that it names", "k: &m first\n*m : second\n", []string{"first"}, "null", false},
	{"a repeated key on the path: the last mapping", "a: {x: 1}\na: {y: 2}\n", []string{"a", "y"}, "2", true},
	{"a repeated key on the path: the earlier mapping is skipped", "a: {x: 1}\na: {y: 2}\n", []string{"a", "x"}, "null", false},
	{"a repeated key in a JSON object", `{"cluster_name": "x", "cluster_name": "prod"}`, []string{"cluster_name"}, "prod", true},
	{"a missing key", "a: 1\n", []string{"b"}, "null", false},
}

func TestLookupReadsTheLastEntry(t *testing.T) {
	t.Parallel()
	for _, tc := range lookupCases {
		root := parseYAML(t, tc.src)
		if got := ToString(Lookup(root, tc.path...)); got != tc.want {
			t.Errorf("%s: Lookup = %q, want %q", tc.name, got, tc.want)
		}
		parent := Lookup(root, tc.path[:len(tc.path)-1]...)
		if got := HasKey(parent, tc.path[len(tc.path)-1]); got != tc.has {
			t.Errorf("%s: HasKey = %v, want %v", tc.name, got, tc.has)
		}
	}
}

// yqPath is the yq path of keys: .["a"] | .["b"]; "." for no key.
func yqPath(keys []string) string {
	if len(keys) == 0 {
		return "."
	}
	parts := make([]string, len(keys))
	for i, k := range keys {
		parts[i] = ".[" + strconv.Quote(k) + "]"
	}
	return strings.Join(parts, " | ")
}

// TestLookupMatchesYq runs the pinned yq on every lookup case. It needs
// .bin/yq; it skips without it, and fails without it under CI=true. The
// has comes first: a yq read of a missing key adds that key to the
// document, so a has after it finds the key.
func TestLookupMatchesYq(t *testing.T) {
	yq := filepath.Join(testutil.RepoRoot(t), ".bin", "yq")
	if _, err := os.Stat(yq); err != nil {
		if os.Getenv("CI") == "true" {
			t.Fatalf("the pinned yq is missing under CI: %v", err)
		}
		t.Skip("no .bin/yq (b install)")
	}
	dir := t.TempDir()
	for i, tc := range lookupCases {
		path := filepath.Join(dir, fmt.Sprintf("case%d.yaml", i))
		writeFile(t, path, tc.src)
		last := tc.path[len(tc.path)-1]
		expr := "(" + yqPath(tc.path[:len(tc.path)-1]) + " | has(" + strconv.Quote(last) + ")), (" + yqPath(tc.path) + " | tostring)"
		out, err := exec.CommandContext(t.Context(), yq, "-r", expr, path).Output()
		if err != nil {
			t.Fatalf("case %d (%s): yq: %v", i, tc.name, err)
		}
		if got, want := string(out), strconv.FormatBool(tc.has)+"\n"+tc.want+"\n"; got != want {
			t.Errorf("%s: yq prints %q, the case says %q", tc.name, got, want)
		}
	}
}

// exitStatusCases are reads of
// `yq --yaml-fix-merge-anchor-to-spec -e '.spec.hcloud'` (provider::detect),
// pinned to the pinned yq (TestExitStatusMatchesYq): ok is whether yq exits
// 0. Only a null and a boolean written exactly false fail; an alias at the
// end of the path passes. With a merge key, a key of the map wins over a
// merged key, and the first merged map wins.
var exitStatusCases = []struct {
	name, src string
	ok        bool
}{
	{"a map", "spec:\n  hcloud: {token: x}\n", true},
	{"an empty map", "spec:\n  hcloud: {}\n", true},
	{"an empty list", "spec:\n  hcloud: []\n", true},
	{"true", "spec:\n  hcloud: true\n", true},
	{"zero", "spec:\n  hcloud: 0\n", true},
	{"an empty string", "spec:\n  hcloud: \"\"\n", true},
	{"a quoted false", "spec:\n  hcloud: \"false\"\n", true},
	{"false", "spec:\n  hcloud: false\n", false},
	{"a tagged false", "spec:\n  hcloud: !!bool false\n", false},
	{"False", "spec:\n  hcloud: False\n", true},
	{"FALSE", "spec:\n  hcloud: FALSE\n", true},
	{"a tagged no", "spec:\n  hcloud: !!bool no\n", true},
	{"no", "spec:\n  hcloud: no\n", true},
	{"null", "spec:\n  hcloud: null\n", false},
	{"Null", "spec:\n  hcloud: Null\n", false},
	{"a tilde", "spec:\n  hcloud: ~\n", false},
	{"an empty value", "spec:\n  hcloud:\n", false},
	{"a tagged null", "spec:\n  hcloud: !!null \"\"\n", false},
	{"a missing key", "spec:\n  other: 1\n", false},
	{"spec is false", "spec: false\n", false},
	{"an alias of false", "x: &f false\nspec:\n  hcloud: *f\n", true},
	{"an alias of null", "x: &n null\nspec:\n  hcloud: *n\n", true},
	{"spec as an alias, hcloud false", "x: &s {hcloud: false}\nspec: *s\n", false},
	{"spec as an alias, hcloud a map", "x: &s {hcloud: {a: 1}}\nspec: *s\n", true},
	{"a merge key, hcloud false", "x: &s {hcloud: false}\nspec:\n  <<: *s\n", false},
	{"a merge key, hcloud a map", "x: &s {hcloud: {a: 1}}\nspec:\n  <<: *s\n", true},
	{"a local false, then a merged map", "x: &m {hcloud: {}}\nspec:\n  hcloud: false\n  <<: *m\n", false},
	{"a merged false, then a local map", "x: &m {hcloud: false}\nspec:\n  <<: *m\n  hcloud: {}\n", true},
	{"a merge list, the first map false", "a: &a {hcloud: false}\nb: &b {hcloud: {}}\nspec:\n  <<: [*a, *b]\n", false},
	{"a merge list, the first map a map", "a: &a {hcloud: false}\nb: &b {hcloud: {}}\nspec:\n  <<: [*b, *a]\n", true},
	{"the last of two entries is false", "spec:\n  hcloud: {a: 1}\n  hcloud: false\n", false},
	{"the last of two entries is a map", "spec:\n  hcloud: false\n  hcloud: {a: 1}\n", true},
}

func TestExitStatusIsYqDashE(t *testing.T) {
	t.Parallel()
	for _, tc := range exitStatusCases {
		if got := ExitStatus(parseYAML(t, tc.src), "spec", "hcloud"); got != tc.ok {
			t.Errorf("%s: ExitStatus = %v, want %v", tc.name, got, tc.ok)
		}
	}
	// A merge cycle on the path fails, as yq does. The map of the cycle
	// holds the key k itself, so a false here comes from the cycle and not
	// from a missing key.
	m := &yaml.Node{Kind: yaml.MappingNode}
	m.Content = []*yaml.Node{
		{Kind: yaml.ScalarNode, Tag: "!!merge", Value: "<<"}, {Kind: yaml.AliasNode, Alias: m},
		{Kind: yaml.ScalarNode, Tag: "!!str", Value: "k"}, {Kind: yaml.MappingNode, Tag: "!!map"},
	}
	root := &yaml.Node{Kind: yaml.MappingNode, Content: []*yaml.Node{{Kind: yaml.ScalarNode, Tag: "!!str", Value: "m"}, m}}
	if _, _, err := MapGetMergedNode(m, "k"); !errors.Is(err, ErrMergeCycle) {
		t.Fatalf("the read of k in the cycle map: err = %v, want ErrMergeCycle", err)
	}
	if ExitStatus(root, "m", "k") {
		t.Error("ExitStatus on a merge cycle = true, want false")
	}
	dir := t.TempDir()
	good := filepath.Join(dir, "good.yaml")
	writeFile(t, good, "spec:\n  a: x\n  off: false\n  big: False\n")
	bad := filepath.Join(dir, "bad.yaml")
	writeFile(t, bad, "a: [\n")
	d := Load(good)
	if !d.ExitStatus("spec", "a") || d.ExitStatus("spec", "off") || !d.ExitStatus("spec", "big") || d.ExitStatus("nope") {
		t.Error("Doc.ExitStatus")
	}
	if Load(bad).ExitStatus("a") {
		t.Error("Doc.ExitStatus on a failed load = true, want false")
	}
}

// TestExitStatusMatchesYq runs
// `yq --yaml-fix-merge-anchor-to-spec -e '.spec.hcloud'` with the pinned yq
// on every case of exitStatusCases, as provider::detect runs it. It needs
// .bin/yq; it skips without it, and fails without it under CI=true.
func TestExitStatusMatchesYq(t *testing.T) {
	yq := filepath.Join(testutil.RepoRoot(t), ".bin", "yq")
	if _, err := os.Stat(yq); err != nil {
		if os.Getenv("CI") == "true" {
			t.Fatalf("the pinned yq is missing under CI: %v", err)
		}
		t.Skip("no .bin/yq (b install)")
	}
	dir := t.TempDir()
	for i, tc := range exitStatusCases {
		path := filepath.Join(dir, fmt.Sprintf("case%d.yaml", i))
		writeFile(t, path, tc.src)
		err := exec.CommandContext(t.Context(), yq, "--yaml-fix-merge-anchor-to-spec", "-e", ".spec.hcloud", path).Run()
		if got := err == nil; got != tc.ok {
			t.Errorf("%s: yq -e exits 0 = %v (%v), the case says %v", tc.name, got, err, tc.ok)
		}
	}
}

// boolCases are the values of k in `k: <value>`, read as
// `yq -r '.k // "DEF"'`. The want column is the output of yq v4.54.3: a
// !!bool is false unless its text is y, yes, on or true in any case, and
// an untagged no, off or fAlSe is a string.
var boolCases = []struct{ value, want string }{
	{"false", "DEF"},
	{"False", "DEF"},
	{"FALSE", "DEF"},
	{"true", "true"},
	{"fAlSe", "fAlSe"},
	{"no", "no"},
	{"off", "off"},
	{`"false"`, "false"},
	{"!!bool false", "DEF"},
	{"!!bool fAlSe", "DEF"},
	{"!!bool no", "DEF"},
	{"!!bool NO", "DEF"},
	{"!!bool off", "DEF"},
	{"!!bool n", "DEF"},
	{"!!bool 0", "DEF"},
	{"!!bool 1", "DEF"},
	{"!!bool t", "DEF"},
	{"!!bool x", "DEF"},
	{"!!bool ~", "DEF"},
	{"!!bool", "DEF"},
	{`!!bool ""`, "DEF"},
	{`!!bool " true"`, "DEF"},
	{`!!bool "no"`, "DEF"},
	{"!<tag:yaml.org,2002:bool> no", "DEF"},
	{"!!bool true", "true"},
	{"!!bool TRUE", "TRUE"},
	{"!!bool tRuE", "tRuE"},
	{"!!bool yes", "yes"},
	{"!!bool yEs", "yEs"},
	{"!!bool y", "y"},
	{"!!bool Y", "Y"},
	{"!!bool on", "on"},
	{"!!bool ON", "ON"},
	{`!!bool "true"`, "true"},
	{"!<tag:yaml.org,2002:bool> yes", "yes"},
}

// TestOrReadsABooleanAsYq pins the boolean false of `//` for Or, IsFalse,
// Present and Doc.OrChain.
func TestOrReadsABooleanAsYq(t *testing.T) {
	t.Parallel()
	for _, tc := range boolCases {
		var root yaml.Node
		if err := yaml.Unmarshal([]byte("k: "+tc.value+"\n"), &root); err != nil {
			t.Fatalf("k: %s: %v", tc.value, err)
		}
		n := Lookup(&root, "k")
		if got := Or(n, "DEF"); got != tc.want {
			t.Errorf("Or(k: %s) = %q, want %q", tc.value, got, tc.want)
		}
		if got, want := IsFalse(n), tc.want == "DEF"; got != want {
			t.Errorf("IsFalse(k: %s) = %v, want %v", tc.value, got, want)
		}
		if got, want := Present(n), tc.want != "DEF"; got != want {
			t.Errorf("Present(k: %s) = %v, want %v", tc.value, got, want)
		}
		if got := (Doc{Root: &root}).OrChain("DEF", []string{"k"}); got != tc.want {
			t.Errorf("OrChain(k: %s) = %q, want %q", tc.value, got, tc.want)
		}
	}
}

// boolCollections are a map and a list with the tag !!bool. yq's `//`
// passes each one (yq v4.54.3 prints it, not the default), so IsFalse is
// false and Present is true. Or gives the default for them, as for each
// node that is not a scalar (the package comment).
var boolCollections = []string{"!!bool {a: b}", "!!bool [x]", "!!bool {}", "!!bool []"}

func TestABooleanTagOnACollectionIsNotFalse(t *testing.T) {
	t.Parallel()
	for _, v := range boolCollections {
		var root yaml.Node
		if err := yaml.Unmarshal([]byte("k: "+v+"\n"), &root); err != nil {
			t.Fatalf("k: %s: %v", v, err)
		}
		n := Lookup(&root, "k")
		if IsFalse(n) {
			t.Errorf("IsFalse(k: %s) = true, want false", v)
		}
		if !Present(n) {
			t.Errorf("Present(k: %s) = false, want true", v)
		}
	}
}

// TestOrMatchesYq runs the pinned yq on every boolean case. It needs
// .bin/yq; it skips without it, and fails without it under CI=true.
func TestOrMatchesYq(t *testing.T) {
	yq := filepath.Join(testutil.RepoRoot(t), ".bin", "yq")
	if _, err := os.Stat(yq); err != nil {
		if os.Getenv("CI") == "true" {
			t.Fatalf("the pinned yq is missing under CI: %v", err)
		}
		t.Skip("no .bin/yq (b install)")
	}
	dir := t.TempDir()
	for i, tc := range boolCases {
		path := filepath.Join(dir, fmt.Sprintf("bool%d.yaml", i))
		writeFile(t, path, "k: "+tc.value+"\n")
		out, err := exec.CommandContext(t.Context(), yq, "-r", `.k // "DEF"`, path).Output()
		if err != nil {
			t.Fatalf("k: %s: yq: %v", tc.value, err)
		}
		if got := string(out); got != tc.want+"\n" {
			t.Errorf("k: %s: yq prints %q, the case says %q", tc.value, got, tc.want)
		}
	}
	for i, v := range boolCollections {
		path := filepath.Join(dir, fmt.Sprintf("coll%d.yaml", i))
		writeFile(t, path, "k: "+v+"\n")
		out, err := exec.CommandContext(t.Context(), yq, "-r", `.k // "DEF"`, path).Output()
		if err != nil {
			t.Fatalf("k: %s: yq: %v", v, err)
		}
		if string(out) == "DEF\n" {
			t.Errorf("k: %s: yq prints the default, boolCollections says that it passes", v)
		}
	}
}

// The rows of HasRepeatedKey; tests/unit/domain_yq_repeated_test.bats has
// the same rows for the bash twin DOMAIN_YQ_REPEATED (utils/domain.sh).
func TestHasRepeatedKey(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct {
		name, src string
		want      bool
	}{
		{"no repeated key", "a: 1\nb: {c: 2}\n", false},
		{"a key twice at the top", "k: 1\nk: 2\n", true},
		{"a key twice in a list item", "l: [{z: 1, z: 2}]\n", true},
		{"a key twice in a mapping as a key", "? {k: 1, k: 2}\n: v\n", true},
		{"a key twice in an entry that a key twice hides", "m: {k: 1, k: 2}\nm: 1\n", true},
		{"a plain and a quoted key", "a: 1\n'a': 2\n", true},
		{"~ and null", "~: 1\nnull: 2\n", false},
		{"1 and 01", "1: 1\n01: 2\n", false},
		{"an alias key and the key of its name", "m: &m x\n*m : y\n", true},
		{"an alias key and the text that it names", "k: &m x\nx: 1\n*m : y\n", false},
		{"a mapping and a list as keys", "? {a: 1}\n: x\n? [b]\n: y\n", true},
		{"one key in two mappings", "a: {k: 1}\nb: {k: 2}\n", false},
		{"an alias is not followed", "a: &a {k: 1}\nb: *a\n", false},
		{"two merge keys", "a: &a {x: 1}\n<<: *a\n<<: *a\n", true},
		{"a scalar document", "k\n", false},
	} {
		if got := HasRepeatedKey(parseYAML(t, tc.src)); got != tc.want {
			t.Errorf("%s: HasRepeatedKey = %v, want %v", tc.name, got, tc.want)
		}
	}
	if HasRepeatedKey(nil) {
		t.Error("HasRepeatedKey(nil) must be false")
	}
}
