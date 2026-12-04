package yqsem

import (
	"os"
	"path/filepath"
	"testing"

	"gopkg.in/yaml.v3"
)

// firstValue returns the value of the first key of the top-level mapping
// of src.
func firstValue(t *testing.T, src string) *yaml.Node {
	t.Helper()
	docs, err := ParseDocs([]byte(src))
	if err != nil || len(docs) != 1 {
		t.Fatalf("ParseDocs(%q) = %d docs, %v", src, len(docs), err)
	}
	m := docs[0].Content[0]
	if m.Kind != yaml.MappingNode || len(m.Content) < 2 {
		t.Fatalf("%q: no top-level mapping", src)
	}
	return m.Content[1]
}

// The facts of yaml.v3 that FormsOf rests on (decode.go, parser.node:
// `if tag != "" && tag != "!"`). A core tag and a verbatim tag set
// TaggedStyle. The non-specific tag ! does not: yaml.v3 resolves the value
// as if the tag were not there, so no field of the node shows the !. A
// block mapping starts where its first key starts, at the key's first
// property. An alias node holds the anchor name as its value.
func TestYAMLv3FactsThatFormsOfUses(t *testing.T) {
	for _, tc := range []struct {
		src, tag string
		tagged   bool
	}{
		{"a: ! x\n", "!!str", false},
		{"a: ! 12\n", "!!int", false},
		{"a: x\n", "!!str", false},
		{"a: !!str x\n", "!!str", true},
		{"a: !<tag:yaml.org,2002:str> x\n", "!!str", true},
		{"a: !x 1\n", "!x", true},
	} {
		n := firstValue(t, tc.src)
		if n.Tag != tc.tag || (n.Style&yaml.TaggedStyle != 0) != tc.tagged {
			t.Errorf("%q: Tag %q, tagged %v; want %q, %v", tc.src, n.Tag, n.Style&yaml.TaggedStyle != 0, tc.tag, tc.tagged)
		}
	}
	docs, err := ParseDocs([]byte("x: 1\nm:\n  &k a: 1\n"))
	if err != nil {
		t.Fatal(err)
	}
	m := docs[0].Content[0].Content[3]
	if k := m.Content[0]; m.Line != k.Line || m.Column != k.Column || k.Line != 3 || k.Column != 3 {
		t.Errorf("block mapping at %d:%d, its first key at %d:%d; want both at 3:3", m.Line, m.Column, k.Line, k.Column)
	}
	if a := firstValue(t, "a: &k b\n*k : 1\n"); a.Anchor != "k" {
		t.Errorf("anchor = %q", a.Anchor)
	}
	docs, err = ParseDocs([]byte("a: &k b\n*k : 1\n"))
	if err != nil {
		t.Fatal(err)
	}
	if k := docs[0].Content[0].Content[2]; k.Kind != yaml.AliasNode || k.Value != "k" {
		t.Errorf("alias key: kind %v, value %q; want an alias with the value k", k.Kind, k.Value)
	}
}

// FormsOf finds what the bash twin finds. The want of each row is the
// answer of the pinned yq (v4.54.3) to the queries of
// addons::_form_problem: a count above 0 is true. The rows hold each form,
// the walk of yq's `...` (it walks the last of two equal keys only, and it
// walks into a key), the non-specific tag ! in each place where yaml.v3
// hides it, and the line breaks of YAML.
func TestFormsOfMatchesYq(t *testing.T) {
	type f = Forms
	for _, tc := range []struct {
		src  string
		want Forms
	}{
		// A tag on a value, in each spelling.
		{"a: ! x\n", f{Tag: true}},
		{"a: !!str x\n", f{Tag: true}},
		{"a: !<tag:yaml.org,2002:str> x\n", f{Tag: true}},
		{"a: !<!> x\n", f{Tag: true}},
		{"a: !x 1\n", f{Tag: true}},
		{"a: !!binary bmV2ZXI=\n", f{Tag: true}},
		{"a: !!null\n", f{Tag: true}},
		{"a: !!map {b: 1}\n", f{Tag: true}},
		{"a: !!str \"q\"\n", f{Tag: true}},
		{"a: !!str |\n  x\n", f{Tag: true}},
		{"a: ! \"x\"\n", f{Tag: true}},
		{"a: ! 'x'\n", f{Tag: true}},
		// The non-specific tag after an anchor, also on the next line.
		{"a: &x ! y\n", f{Tag: true, Anchor: true}},
		{"a: &x\n  ! y\n", f{Tag: true, Anchor: true}},
		{"a: &x # c\n  ! y\n", f{Tag: true, Anchor: true}},
		{"k: &a !\n", f{Tag: true, Anchor: true}},
		// The non-specific tag on a collection, on an empty value, on a key.
		{"m: !\n  a: 1\n", f{Tag: true}},
		{"a: !\n  - 1\n", f{Tag: true}},
		{"e: !\n", f{Tag: true}},
		{"! k: v\n", f{Tag: true}},
		{"! a: 1\nb: 2\n", f{Tag: true}},
		{"!!str k: v\n", f{Tag: true}},
		{"? !!str a\n: 1\n", f{Tag: true}},
		{"- ! a\n", f{Tag: true}},
		{"! [a]\n", f{Tag: true}},
		{"a: {b: ! 1}\n", f{Tag: true}},
		{"a: [! 1]\n", f{Tag: true}},
		{"a: [! b: 1]\n", f{Tag: true}},
		{"a: 1\n---\nb: ! 2\n", f{Tag: true}},
		// No tag: a ! in a comment, in a quote, in a block scalar.
		{"a: x\n# ! c\n", f{}},
		{"a: \"! x\"\n", f{}},
		{"a: |\n  ! x\n", f{}},
		{"a: 'x'\nb: \"y\"\nc: >\n  z\nd: {e: 1}\nf: [1, 2]\n", f{}},
		// A key twice; yq walks the last entry only.
		{"a: 1\na: 2\n", f{RepeatedKey: true}},
		{"a: 1\n\"a\": 2\n", f{RepeatedKey: true}},
		{"true: 1\n\"true\": 2\n", f{RepeatedKey: true}},
		{"~: 1\nnull: 2\n", f{}},
		{"x: {a: 1, a: 2}\n", f{RepeatedKey: true}},
		{"a: 1\n---\nb: 2\nb: 3\n", f{RepeatedKey: true}},
		{"a: 1\na: ! 2\n", f{Tag: true, RepeatedKey: true}},
		{"a: ! 1\na: 2\n", f{RepeatedKey: true}},
		{"a: &x 1\na: 2\n", f{RepeatedKey: true}},
		// The mapping of m starts at the tag of its first key. The tag is
		// the key's (startOwners), and yq does not walk that key.
		{"m:\n  ! k: 1\n  k: 2\n", f{RepeatedKey: true}},
		// A key that is not a scalar; yq walks into it.
		{"? [a]\n: 1\n", f{ComplexKey: true}},
		{"? {a: 1}\n: 1\n", f{ComplexKey: true}},
		{"? [a]\n: 1\n? [b]\n: 2\n", f{ComplexKey: true}},
		{"? [! a]\n: 1\n", f{Tag: true, ComplexKey: true}},
		{"? [! a]\n: 1\n\"\": 2\n", f{ComplexKey: true}},
		// An alias as a key, an anchor on a key. yq takes the anchor name
		// as the text of an alias key.
		{"&a k: 1\n", f{KeyAlias: true, Anchor: true}},
		{"? &q a\n: 1\n", f{KeyAlias: true, Anchor: true}},
		{"a: &k b\n*k : 1\n", f{KeyAlias: true, ComplexKey: true, Anchor: true}},
		{"a: &k b\nb: ! 1\n*k : 2\n", f{Tag: true, KeyAlias: true, ComplexKey: true, Anchor: true}},
		{"a: &k k\nk: ! 1\n*k : 2\n", f{KeyAlias: true, ComplexKey: true, Anchor: true}},
		{"a: &k b\n*k : ! 2\nk: 1\n", f{KeyAlias: true, ComplexKey: true, Anchor: true}},
		{"a: &k b\n*k : ! 2\nb: 1\n", f{Tag: true, KeyAlias: true, ComplexKey: true, Anchor: true}},
		// Anchors, aliases and merge keys on values.
		{"a: &x 1\nb: *x\n", f{Anchor: true}},
		{"<<: {a: 1}\n", f{Anchor: true}},
		{"!!merge <<: {a: 1}\n", f{Tag: true, Anchor: true}},
		{"x: &m {a: 1}\ny:\n  <<: *m\n", f{Anchor: true}},
		// The line breaks and the encodings that yaml.v3 reads.
		{"a: 1\r\nb: ! 2\r\n", f{Tag: true}},
		{"a: 1\rb: ! 2\r", f{Tag: true}},
		{"a: 1\xc2\x85b: ! 2\n", f{Tag: true}},
		{"a: 1\xe2\x80\xa8b: ! 2\n", f{Tag: true}},
		{"a: \xc3\xa9\xe2\x80\xa9b: ! 2\n", f{Tag: true}},
		{"\xef\xbb\xbfb: ! 2\n", f{Tag: true}},
		{"\xff\xfeb\x00:\x00 \x00!\x00 \x002\x00\n\x00", f{Tag: true}},
		{"x: \"\xc3\xa9\xc3\xa9\"\nb: [\xc3\xa9, ! 2]\n", f{Tag: true}},
		// Nothing.
		{"", f{}},
		{"# only a comment\n", f{}},
	} {
		docs, err := ParseDocs([]byte(tc.src))
		if err != nil {
			t.Errorf("ParseDocs(%q): %v", tc.src, err)
			continue
		}
		if got := FormsOf([]byte(tc.src), docs); got != tc.want {
			t.Errorf("FormsOf(%q) = %+v, want %+v", tc.src, got, tc.want)
		}
	}
}

// nonSpecificTag finds the tag ! only, also after an anchor. Each other tag
// sets yaml.TaggedStyle, and FormsOf finds it through that mark. So a
// change that lets a core tag pass the TaggedStyle check of FormsOf is not
// hidden by nonSpecificTag: TestStackFormErrorNamesTheFormOfAValuesFile in
// internal/addons fails.
func TestNonSpecificTagFindsTheBangOnly(t *testing.T) {
	for _, tc := range []struct {
		src  string
		want bool
	}{
		{"a: ! x\n", true},
		{"a: &k ! x\n", true},
		{"a: !<!> x\n", true},
		{"a: x\n", false},
		{"a: !!str x\n", false},
		{"a: &k !!str x\n", false},
		{"a: !!int 1\n", false},
		{"a: !!map {b: 1}\n", false},
		{"a: !x 1\n", false},
		{"a: !<tag:yaml.org,2002:str> x\n", false},
	} {
		src := []byte(tc.src)
		docs, err := ParseDocs(src)
		if err != nil || len(docs) != 1 {
			t.Fatalf("ParseDocs(%q) = %d docs, %v", tc.src, len(docs), err)
		}
		n := docs[0].Content[0].Content[1]
		if got := nonSpecificTag(n, sourceLines(src), startOwners(docs)); got != tc.want {
			t.Errorf("nonSpecificTag(%q) = %v, want %v", tc.src, got, tc.want)
		}
	}
}

// Problem and StrictProblem give the text of the first form, in the order
// of the bash twin.
func TestFormsProblemOrder(t *testing.T) {
	all := Forms{Tag: true, KeyAlias: true, ComplexKey: true, RepeatedKey: true, Anchor: true}
	for _, tc := range []struct {
		f               Forms
		problem, strict string
	}{
		{Forms{}, "", ""},
		{Forms{Anchor: true}, "", FormAnchor},
		{all, FormTag, FormAnchor},
		{Forms{KeyAlias: true, ComplexKey: true, RepeatedKey: true}, FormKeyAlias, FormKeyAlias},
		{Forms{ComplexKey: true, RepeatedKey: true}, FormComplexKey, FormComplexKey},
		{Forms{RepeatedKey: true}, FormRepeatedKey, FormRepeatedKey},
	} {
		if got := tc.f.Problem(); got != tc.problem {
			t.Errorf("%+v.Problem() = %q, want %q", tc.f, got, tc.problem)
		}
		if got := tc.f.StrictProblem(); got != tc.strict {
			t.Errorf("%+v.StrictProblem() = %q, want %q", tc.f, got, tc.strict)
		}
	}
	if FormTag != "a YAML tag" || FormKeyAlias != "an alias or an anchor on a mapping key" ||
		FormComplexKey != "a mapping key that is not a scalar" || FormRepeatedKey != "a key twice in one mapping" ||
		FormAnchor != "a YAML anchor, alias or merge key" {
		t.Error("a form text changed: the bash twin (addons::_form_problem) prints the same texts")
	}
}

// FormsOf reads a part of a document too: the cilium entry of
// spec.bootstrap, which lo audit reads.
func TestFormsOfANodeOfADocument(t *testing.T) {
	src := []byte("spec:\n  bootstrap:\n    - flux: {values: {a: ! x}}\n    - cilium: {values: {policyAuditMode: false}}\n    - x: {values: &v {a: 1}}\n")
	docs, err := ParseDocs(src)
	if err != nil {
		t.Fatal(err)
	}
	entries := docs[0].Content[0].Content[1].Content[1].Content
	for i, want := range []Forms{{Tag: true}, {}, {Anchor: true}} {
		if got := FormsOf(src, []*yaml.Node{entries[i]}); got != want {
			t.Errorf("entry %d: FormsOf = %+v, want %+v", i, got, want)
		}
	}
	// A node that lo makes has no position and no tag.
	made := &yaml.Node{Kind: yaml.ScalarNode, Tag: "!!str", Value: "cilium"}
	if got := FormsOf(src, []*yaml.Node{made}); got != (Forms{}) {
		t.Errorf("a node without a position: FormsOf = %+v", got)
	}
}

// FileForms returns the read error and the parse error; the callers skip
// such a file (the merge reports it).
func TestFileFormsErrors(t *testing.T) {
	dir := t.TempDir()
	if _, err := FileForms(filepath.Join(dir, "missing.yaml")); err == nil {
		t.Error("a missing file: no error")
	}
	bad := filepath.Join(dir, "bad.yaml")
	if err := os.WriteFile(bad, []byte("a: [\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := FileForms(bad); err == nil {
		t.Error("a file that does not parse: no error")
	}
	good := filepath.Join(dir, "good.yaml")
	if err := os.WriteFile(good, []byte("a: 1\na: ! 2\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if got, err := FileForms(good); err != nil || got != (Forms{Tag: true, RepeatedKey: true}) {
		t.Errorf("FileForms = %+v, %v", got, err)
	}
}
