package yqsem

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"gopkg.in/yaml.v3"

	"github.com/kernpilot/lok8s/internal/testutil"
)

// yaml11MergeDoc has one entry under s for each order case of MapGetYAML11.
const yaml11MergeDoc = `a: &a {path: pa, enabled: false}
b: &b {path: pb, enabled: false, build: yes}
c: &c {path: pc}
n: &n {<<: *c, image: ni}
l: &l {<<: [*a, *b], image: li}
s:
  after: {<<: *b, enabled: true}
  before: {enabled: true, <<: *b}
  list: {<<: [*a, *b]}
  nested: {<<: *n}
  nestlist: {<<: *l}
  inline: {<<: {path: px}}
  inlist: {<<: [{path: p1}, *b]}
  quoted: {"<<": [*a, *b]}
  bang: {<<: [*a, *b], enabled: ! 0}
  twice: {<<: *a, <<: *c}
`

// yaml11Keys are the keys that each case reads.
var yaml11Keys = []string{"path", "enabled", "build", "image"}

// yaml11Cases are the values that yaml.v2 decodes for each entry of
// yaml11MergeDoc (go.yaml.in/yaml/v2, decode.go: mapping and merge), as
// "<tag> <text>" in the order of yaml11Keys; "-" is a key that the entry
// does not have. A key after << wins (after), a key before << loses
// (before), the first map of a list wins (list, inlist), a merge in a
// merged map counts (nested, nestlist), an inline map merges (inline), a
// quoted "<<" is a plain key (quoted), the tag ! stays (bang), and the last
// of two merge keys wins (twice).
var yaml11Cases = []struct {
	name string
	want []string
}{
	{"after", []string{"!!str pb", "!!bool true", "!!str yes", "-"}},
	{"before", []string{"!!str pb", "!!bool false", "!!str yes", "-"}},
	{"list", []string{"!!str pa", "!!bool false", "!!str yes", "-"}},
	{"nested", []string{"!!str pc", "-", "-", "!!str ni"}},
	{"nestlist", []string{"!!str pa", "!!bool false", "!!str yes", "!!str li"}},
	{"inline", []string{"!!str px", "-", "-", "-"}},
	{"inlist", []string{"!!str p1", "!!bool false", "!!str yes", "-"}},
	{"quoted", []string{"-", "-", "-", "-"}},
	{"bang", []string{"!!str pa", "! 0", "!!str yes", "-"}},
	{"twice", []string{"!!str pc", "!!bool false", "-", "-"}},
}

// yaml11Value is the "<tag> <text>" of a read, "-" when the key is missing.
func yaml11Value(v *yaml.Node, found bool) string {
	if !found {
		return "-"
	}
	return v.Tag + " " + v.Value
}

func yaml11Root(t *testing.T) *yaml.Node {
	t.Helper()
	root := parseYAML(t, yaml11MergeDoc)
	MarkNonSpecificTags([]byte(yaml11MergeDoc), root)
	return root
}

// TestMapGetYAML11Order reads each case in the order of yaml.v2.
func TestMapGetYAML11Order(t *testing.T) {
	root := yaml11Root(t)
	if err := CheckYAML11Merges(root, 10000); err != nil {
		t.Fatalf("CheckYAML11Merges = %v", err)
	}
	for _, tc := range yaml11Cases {
		entry := LookupYAML11(root, "s", tc.name)
		for i, key := range yaml11Keys {
			v, found, err := MapGetYAML11(entry, key)
			if err != nil {
				t.Fatalf("%s.%s: %v", tc.name, key, err)
			}
			if got := yaml11Value(v, found); got != tc.want[i] {
				t.Errorf("%s.%s = %q, want %q", tc.name, key, got, tc.want[i])
			}
		}
	}
	if got := LookupYAML11(root, "s", "quoted", "<<"); got == nil || got.Kind != yaml.SequenceNode {
		t.Errorf("the quoted \"<<\" is not a plain key with a list: %v", got)
	}
}

// A null value is found, a missing key is not, and a node that is not a
// mapping has no key. LookupYAML11 gives nil for each step that is not
// found.
func TestMapGetYAML11Found(t *testing.T) {
	root := parseYAML(t, "m: {<<: {k: ~}}\nl: [x]\n")
	m := LookupYAML11(root, "m")
	if v, found, err := MapGetYAML11(m, "k"); err != nil || !found || v.Tag != "!!null" {
		t.Errorf("k = %v, %v, %v; want the null, true, nil", v, found, err)
	}
	if v, found, err := MapGetYAML11(m, "x"); err != nil || found || v != nil {
		t.Errorf("x = %v, %v, %v; want nil, false, nil", v, found, err)
	}
	if v, found, err := MapGetYAML11(LookupYAML11(root, "l"), "x"); err != nil || found || v != nil {
		t.Errorf("a list: %v, %v, %v; want nil, false, nil", v, found, err)
	}
	if got := LookupYAML11(root, "m", "x", "y"); got != nil {
		t.Errorf("LookupYAML11 m.x.y = %v, want nil", got)
	}
}

// A read through a merge cycle is ErrMergeCycle, and LookupYAML11 reads it
// as nil.
func TestMapGetYAML11Cycle(t *testing.T) {
	for _, src := range []string{
		"k: &k\n  <<: *k\nspec:\n  <<: *k\n",
		"k: &k\n  <<: {<<: *k}\nspec:\n  <<: *k\n",
		"k: &k\n  <<: [*k]\nspec:\n  <<: *k\n",
	} {
		root := parseYAML(t, src)
		if _, _, err := MapGetYAML11(LookupYAML11(root, "spec"), "x"); !errors.Is(err, ErrMergeCycle) {
			t.Errorf("%q: err = %v, want ErrMergeCycle", src, err)
		}
		if got := LookupYAML11(root, "spec", "x"); got != nil {
			t.Errorf("%q: LookupYAML11 = %v, want nil", src, got)
		}
		if err := CheckYAML11Merges(root, 10000); !errors.Is(err, ErrMergeCycle) {
			t.Errorf("%q: CheckYAML11Merges = %v, want ErrMergeCycle", src, err)
		}
	}
}

// A mapping that many merge keys share is read once, so a doubling chain
// of 30 mappings (2^31 paths) is read fast. The first path finds version,
// so its read is fast without that too. No mapping has the key missing, so
// its read goes through each mapping. Each read runs in its own goroutine,
// so that a read of all the paths fails the test at the deadline and does
// not hold it until the timeout of go test.
func TestMapGetYAML11ReusesReads(t *testing.T) {
	kubernetes := LookupYAML11(parseYAML(t, doublingChain(30)), "spec", "kubernetes")
	for _, tc := range []struct {
		key, want string
		found     bool
	}{
		{"version", "v1.31.4", true},
		{"missing", "", false},
	} {
		type read struct {
			v     *yaml.Node
			found bool
			err   error
		}
		got := make(chan read, 1)
		go func() {
			v, found, err := MapGetYAML11(kubernetes, tc.key)
			got <- read{v, found, err}
		}()
		select {
		case r := <-got:
			if r.err != nil || r.found != tc.found || (tc.found && (r.v == nil || r.v.Value != tc.want)) {
				t.Errorf("%s = %v, %v, %v; want %q, %v, nil", tc.key, r.v, r.found, r.err, tc.want, tc.found)
			}
		case <-time.After(2 * time.Second):
			t.Fatalf("the read of %s took more than 2s: the shared mappings are read again", tc.key)
		}
	}
}

// CheckYAML11Merges refuses what yaml.v2 refuses (a merge value that is
// not a mapping, an alias of a mapping, or a list of mappings and aliases
// of mappings; a cycle), and a mapping whose merge keys cost more map reads
// than the limit. The values come first, then the mappings in file order.
func TestCheckYAML11Merges(t *testing.T) {
	for _, tc := range []struct {
		name, src string
		want      error
	}{
		{"an alias of a map", "a: &a {x: 1}\nm: {<<: *a}\n", nil},
		{"an inline map", "m: {<<: {x: 1}}\n", nil},
		{"a list of maps and aliases", "a: &a {x: 1}\nm: {<<: [*a, {y: 2}]}\n", nil},
		{"an empty list", "m: {<<: []}\n", nil},
		{"a quoted key", "m: {\"<<\": 1}\n", nil},
		{"12 doublings", doublingChain(12), nil},
		{"a scalar", "m: {<<: 1}\n", ErrMergeValue},
		{"a null", "m: {<<: ~}\n", ErrMergeValue},
		{"a scalar in a list", "a: &a {x: 1}\nm: {<<: [*a, 1]}\n", ErrMergeValue},
		{"a list in a list", "m: {<<: [[{x: 1}]]}\n", ErrMergeValue},
		{"an alias of a list", "l: &l [{x: 1}]\nm: {<<: *l}\n", ErrMergeValue},
		{"an alias of a scalar", "v: &v 1\nm: {<<: *v}\n", ErrMergeValue},
		{"deep in a list", "top:\n  - {k: {<<: 1}}\n", ErrMergeValue},
		{"a value after a cycle", "k: &k {<<: *k}\nm: {<<: 1}\n", ErrMergeValue},
		{"a cycle", "k: &k\n  <<: *k\n", ErrMergeCycle},
		{"13 doublings", doublingChain(13), ErrMergeReads},
	} {
		if err := CheckYAML11Merges(parseYAML(t, tc.src), 10000); !errors.Is(err, tc.want) {
			t.Errorf("%s: err = %v, want %v", tc.name, err, tc.want)
		}
	}
}

// An alias bomb behind << stops fast: a doubling chain of 30 mappings
// (2^31 map reads for yq) is refused at the limit.
func TestCheckYAML11MergesStopsFast(t *testing.T) {
	root := parseYAML(t, doublingChain(30))
	start := time.Now()
	if err := CheckYAML11Merges(root, 10000); !errors.Is(err, ErrMergeReads) {
		t.Fatalf("err = %v, want ErrMergeReads", err)
	}
	if d := time.Since(start); d > 2*time.Second {
		t.Fatalf("the check took %v", d)
	}
}

// mergeAnchorCases: the first anchor that a merge list defines, in file
// order, "" for none. An alias is not followed, and a quoted "<<" is no
// merge key. A merge list in a key is not searched, as yq `..` does not
// visit keys, but a key in a merge list is (`...`). The two first cases
// break the reverse of spec::merge_order: the text does not parse after
// it, and api reads the other &a.
var mergeAnchorCases = []struct{ name, src, anchor string }{
	{"an anchor before its alias", "services:\n  web: {<<: [&a {image: a.example/x:1}, {<<: *a, build: false}]}\n  api: {image: api.example/y:2}\n", "a"},
	{"two anchors of one name", "services:\n  web: {<<: [&a {image: one.example/x:1}, &a {image: two.example/x:2}]}\n  api: {<<: *a}\n", "a"},
	{"an anchor on the list", "x: &x {a: 1}\nweb: {<<: &l [*x]}\n", "l"},
	{"a nested merge list", "web: {<<: [{<<: [&n {a: 1}]}]}\n", "n"},
	{"a value in a list", "web: {<<: [{image: &i one}]}\n", "i"},
	{"a key in a list", "web: {<<: [{&k a: 1}]}\n", "k"},
	{"the first in file order", "web: {<<: [{a: &p 1}, {<<: [&q {b: 2}]}, &r {c: 3}]}\nm: {<<: [&s {d: 4}]}\n", "p"},
	{"a later list", "web: {<<: [{a: 1}]}\nm: {<<: [&s {d: 4}]}\n", "s"},
	{"a later list in the same map", "web: {<<: [{a: 1}], api: {<<: [&s {d: 4}]}}\n", "s"},
	{"aliases only", "x-a: &a {image: one}\nweb: {<<: [*a, {b: 1}]}\n", ""},
	{"an anchor on a merge map", "web: {<<: &a {image: one}}\napi: {<<: *a}\n", ""},
	{"a quoted key", "web: {\"<<\": [&q {a: 1}]}\n", ""},
	{"an anchor in the map of an alias", "x: &a {y: &b 1}\nweb: {<<: [*a]}\n", ""},
	{"a merge list in a key", "? {<<: [&c {a: 1}]} : v\n", ""},
	{"a merge list in a key, then one in a value", "? {<<: [&c {a: 1}]} : v\nweb: {<<: [&d {b: 2}]}\n", "d"},
	{"a merge list in a key in a merge list", "web: {<<: [{? {<<: [&c {x: 1}]} : v}]}\n", "c"},
}

// CheckYAML11Merges refuses an anchor that a merge list defines, and names
// the first one. Bash twin: spec::merge_anchor (_SPEC_MERGE_ANCHORS).
func TestCheckYAML11MergesNamesTheAnchor(t *testing.T) {
	for _, tc := range mergeAnchorCases {
		err := CheckYAML11Merges(parseYAML(t, tc.src), 10000)
		anchor, ok := errors.AsType[*MergeAnchorError](err)
		switch {
		case tc.anchor == "" && err != nil:
			t.Errorf("%s: err = %v, want nil", tc.name, err)
		case tc.anchor != "" && (!ok || anchor.Anchor != tc.anchor || !errors.Is(err, ErrMergeAnchor)):
			t.Errorf("%s: err = %v, want the anchor &%s", tc.name, err, tc.anchor)
		}
	}
}

// mergeAnchorsQuery is the yq query of _SPEC_MERGE_ANCHORS in utils/spec.sh,
// as bash expands it: \" is a quote, and ${_SPEC_MERGE_LISTS} is that query.
func mergeAnchorsQuery(t *testing.T) string {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join(testutil.RepoRoot(t), "internal", "assets", "lok8s", "utils", "spec.sh"))
	if err != nil {
		t.Fatal(err)
	}
	for line := range strings.SplitSeq(string(raw), "\n") {
		if q, ok := strings.CutPrefix(line, `_SPEC_MERGE_ANCHORS="`); ok {
			q = strings.ReplaceAll(strings.TrimSuffix(q, `"`), `\"`, `"`)
			return strings.ReplaceAll(q, "${_SPEC_MERGE_LISTS}", mergeListsQuery(t))
		}
	}
	t.Fatal("no _SPEC_MERGE_ANCHORS in utils/spec.sh")
	return ""
}

// TestCheckYAML11MergesAnchorMatchesYq runs the pinned yq: in each case,
// the first anchor of _SPEC_MERGE_ANCHORS (the bash twin) is the anchor of
// the MergeAnchorError, and no anchor is no error. It needs .bin/yq; it
// skips without it, and fails without it under CI=true.
func TestCheckYAML11MergesAnchorMatchesYq(t *testing.T) {
	yq := filepath.Join(testutil.RepoRoot(t), ".bin", "yq")
	if _, err := os.Stat(yq); err != nil {
		if os.Getenv("CI") == "true" {
			t.Fatalf("the pinned yq is missing under CI: %v", err)
		}
		t.Skip("no .bin/yq (b install)")
	}
	query := mergeAnchorsQuery(t)
	dir := t.TempDir()
	for i, tc := range mergeAnchorCases {
		src := filepath.Join(dir, fmt.Sprintf("case%d.yaml", i))
		writeFile(t, src, tc.src)
		out, err := exec.CommandContext(t.Context(), yq, "-o=json", "-I=0", query, src).Output()
		if err != nil {
			t.Fatalf("%s: yq: %v", tc.name, err)
		}
		var anchors []string
		if err := json.Unmarshal(out, &anchors); err != nil {
			t.Fatalf("%s: %v (%s)", tc.name, err, out)
		}
		bash := ""
		if len(anchors) > 0 {
			bash = anchors[0]
		}
		goAnchor := ""
		if anchor, ok := errors.AsType[*MergeAnchorError](CheckYAML11Merges(parseYAML(t, tc.src), 10000)); ok {
			goAnchor = anchor.Anchor
		}
		if bash != goAnchor || bash != tc.anchor {
			t.Errorf("%s: the bash query gives %q (all: %q), CheckYAML11Merges %q, want %q", tc.name, bash, anchors, goAnchor, tc.anchor)
		}
	}
}

// mergeListsQuery is the yq query of _SPEC_MERGE_LISTS in utils/spec.sh:
// the merge lists that spec::merge_order reverses before the path reads.
func mergeListsQuery(t *testing.T) string {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join(testutil.RepoRoot(t), "internal", "assets", "lok8s", "utils", "spec.sh"))
	if err != nil {
		t.Fatal(err)
	}
	for line := range strings.SplitSeq(string(raw), "\n") {
		if q, ok := strings.CutPrefix(line, "_SPEC_MERGE_LISTS='"); ok {
			return strings.TrimSuffix(q, "'")
		}
	}
	t.Fatal("no _SPEC_MERGE_LISTS in utils/spec.sh")
	return ""
}

// TestMapGetYAML11MatchesYq runs the pinned yq. The bash twin reads each
// case with a yq path read after spec::merge_order, which reverses each
// merge list: that read gives the value of MapGetYAML11 in every case. For
// the cases after, before, list and nested, `explode(.)` of the whole
// document gives the same values too. It needs .bin/yq; it skips without
// it, and fails without it under CI=true.
func TestMapGetYAML11MatchesYq(t *testing.T) {
	yq := filepath.Join(testutil.RepoRoot(t), ".bin", "yq")
	if _, err := os.Stat(yq); err != nil {
		if os.Getenv("CI") == "true" {
			t.Fatalf("the pinned yq is missing under CI: %v", err)
		}
		t.Skip("no .bin/yq (b install)")
	}
	root := yaml11Root(t)
	dir := t.TempDir()
	src := filepath.Join(dir, "doc.yaml")
	writeFile(t, src, yaml11MergeDoc)
	reversed, err := exec.CommandContext(t.Context(), yq, mergeListsQuery(t)+" |= reverse", src).Output()
	if err != nil {
		t.Fatalf("yq (the merge order): %v", err)
	}
	rev := filepath.Join(dir, "reversed.yaml")
	writeFile(t, rev, string(reversed))

	for _, tc := range yaml11Cases {
		query := fmt.Sprintf(`.s.%s | [.path, .enabled, .build, .image] | .[] | tag + " " + (. | tostring)`, tc.name)
		out, err := exec.CommandContext(t.Context(), yq, "-r", query, rev).Output()
		if err != nil {
			t.Fatalf("%s: yq: %v", tc.name, err)
		}
		got := strings.Split(strings.TrimSuffix(string(out), "\n"), "\n")
		for i, key := range yaml11Keys {
			v, found, _ := MapGetYAML11(LookupYAML11(root, "s", tc.name), key)
			want := yaml11Value(v, found)
			if want == "-" {
				want = "!!null null"
			}
			if i >= len(got) || got[i] != want {
				t.Errorf("%s.%s: the bash read gives %q, MapGetYAML11 %q", tc.name, key, got, want)
			}
		}
	}

	for _, name := range []string{"after", "before", "list", "nested"} {
		out, err := exec.CommandContext(t.Context(), yq, "-o=json", "-I=0", "explode(.) | .s."+name, src).Output()
		if err != nil {
			t.Fatalf("%s: yq explode: %v", name, err)
		}
		var exploded map[string]any
		if err := json.Unmarshal(out, &exploded); err != nil {
			t.Fatalf("%s: %v (%s)", name, err, out)
		}
		for _, key := range yaml11Keys {
			v, found, _ := MapGetYAML11(LookupYAML11(root, "s", name), key)
			ev, efound := exploded[key]
			if found != efound || (found && fmt.Sprint(ev) != v.Value) {
				t.Errorf("%s.%s: explode gives %v (%v), MapGetYAML11 %q (%v)", name, key, ev, efound, yaml11Value(v, found), found)
			}
		}
	}
}

// keysYAML11Doc holds the cases of MapKeysYAML11 under k. The bash twin
// reads the same file (tests/unit/spec_merge_keys_test.bats).
const keysYAML11Doc = `x-a: &a {p: 1, q: 2}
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
`

// keysYAML11Cases: the keys of each case, "-" for a value that is not a
// mapping. A merge list gives its mappings from the last to the first
// (nested: b before c, and in c b before a), and each key comes once.
var keysYAML11Cases = []struct{ name, want string }{
	{"after", "p q z"},
	{"before", "z p q"},
	{"nested", "r p q s t"},
	{"twice", "p q"},
	{"alias", "web api"},
	{"block", "web api db"},
	{"inline", "t"},
	{"inlist", "p q u"},
	{"quoted", "<< z"},
	{"mixed", "z r p q s 1"},
	{"empty", ""},
	{"list", "-"},
}

func TestMapKeysYAML11(t *testing.T) {
	k := LookupYAML11(parseYAML(t, keysYAML11Doc), "k")
	for _, tc := range keysYAML11Cases {
		keys, ok, err := MapKeysYAML11(LookupYAML11(k, tc.name))
		got := strings.Join(keys, " ")
		if !ok {
			got = "-"
		}
		if err != nil || got != tc.want {
			t.Errorf("%s: keys %q, %v; want %q", tc.name, got, err, tc.want)
		}
	}
	if _, _, err := MapKeysYAML11(LookupYAML11(parseYAML(t, "k: &k\n  a: 1\n  <<: *k\n"), "k")); !errors.Is(err, ErrMergeCycle) {
		t.Errorf("a cycle: err = %v, want ErrMergeCycle", err)
	}
}

// MapKeysYAML11 reads each mapping once, so the keys of a doubling chain of
// 30 mappings (2^31 paths) come fast. The read runs in its own goroutine,
// so that a read of all the paths fails the test at the deadline and does
// not hold it until the timeout of go test.
func TestMapKeysYAML11ReusesReads(t *testing.T) {
	kubernetes := LookupYAML11(parseYAML(t, doublingChain(30)), "spec", "kubernetes")
	got := make(chan string, 1)
	go func() {
		keys, ok, err := MapKeysYAML11(kubernetes)
		got <- fmt.Sprintf("%q %v %v", keys, ok, err)
	}()
	select {
	case r := <-got:
		if want := `["version"] true <nil>`; r != want {
			t.Errorf("keys, ok, err = %s; want %s", r, want)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("the keys took more than 2s: the shared mappings are read again")
	}
}

// MapValueYAML11 keeps an alias as the file writes it, as a yq path read
// gives it, and MapGetYAML11 resolves it. Both read through a merge key.
func TestMapValueYAML11KeepsAnAlias(t *testing.T) {
	m := LookupYAML11(parseYAML(t, "v: &v 1\nm: {<<: {k: *v}}\n"), "m")
	raw, found, err := MapValueYAML11(m, "k")
	if err != nil || !found || raw == nil || raw.Kind != yaml.AliasNode {
		t.Fatalf("MapValueYAML11 = %v, %v, %v; want the alias", raw, found, err)
	}
	v, _, _ := MapGetYAML11(m, "k")
	if v == nil || v.Kind != yaml.ScalarNode || v.Value != "1" {
		t.Errorf("MapGetYAML11 = %v; want the scalar 1", v)
	}
}

// TestMapKeysYAML11MatchesYq runs the pinned yq: the bash twin lists the
// keys with `[.[] | key]` on the copy of spec::merge_order, and gives the
// keys of MapKeysYAML11 in the same order.
func TestMapKeysYAML11MatchesYq(t *testing.T) {
	yq := filepath.Join(testutil.RepoRoot(t), ".bin", "yq")
	if _, err := os.Stat(yq); err != nil {
		if os.Getenv("CI") == "true" {
			t.Fatalf("the pinned yq is missing under CI: %v", err)
		}
		t.Skip("no .bin/yq (b install)")
	}
	dir := t.TempDir()
	src := filepath.Join(dir, "doc.yaml")
	writeFile(t, src, keysYAML11Doc)
	reversed, err := exec.CommandContext(t.Context(), yq, mergeListsQuery(t)+" |= reverse", src).Output()
	if err != nil {
		t.Fatalf("yq (the merge order): %v", err)
	}
	rev := filepath.Join(dir, "reversed.yaml")
	writeFile(t, rev, string(reversed))
	k := LookupYAML11(parseYAML(t, keysYAML11Doc), "k")
	for _, tc := range keysYAML11Cases {
		if tc.want == "-" {
			continue
		}
		out, err := exec.CommandContext(t.Context(), yq, "-r", ".k."+tc.name+" | [.[] | key] | .[]", rev).Output()
		if err != nil {
			t.Fatalf("%s: yq: %v", tc.name, err)
		}
		keys, _, _ := MapKeysYAML11(LookupYAML11(k, tc.name))
		if got, want := strings.Fields(string(out)), keys; strings.Join(got, " ") != strings.Join(want, " ") {
			t.Errorf("%s: yq lists %q, MapKeysYAML11 %q", tc.name, got, want)
		}
	}
}
