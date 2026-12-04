package yqsem

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"gopkg.in/yaml.v3"

	"github.com/kernpilot/lok8s/internal/testutil"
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
		// A key with a tag that yaml.v3 marks (TaggedStyle) has a style that
		// is not plain or quoted too.
		{"m: !\n  a: 1\n", f{Tag: true}},
		{"a: !\n  - 1\n", f{Tag: true}},
		{"e: !\n", f{Tag: true}},
		{"! k: v\n", f{Tag: true}},
		{"! a: 1\nb: 2\n", f{Tag: true}},
		{"!!str k: v\n", f{Tag: true, KeyStyle: true}},
		{"? !!str a\n: 1\n", f{Tag: true, KeyStyle: true}},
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
		{"true: 1\n\"true\": 2\n", f{PlainKey: true, RepeatedKey: true}},
		{"~: 1\nnull: 2\n", f{PlainKey: true}},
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
		{"&a k: 1\n", f{Anchor: true}},
		{"? &q a\n: 1\n", f{Anchor: true}},
		{"a: &k b\n*k : 1\n", f{ComplexKey: true, Anchor: true}},
		{"a: &k b\nb: ! 1\n*k : 2\n", f{Tag: true, ComplexKey: true, Anchor: true}},
		{"a: &k k\nk: ! 1\n*k : 2\n", f{ComplexKey: true, Anchor: true}},
		{"a: &k b\n*k : ! 2\nk: 1\n", f{ComplexKey: true, Anchor: true}},
		{"a: &k b\n*k : ! 2\nb: 1\n", f{Tag: true, ComplexKey: true, Anchor: true}},
		// Anchors, aliases and merge keys. A merge key is a key with the
		// text <<, in each style. The key y is a bool in YAML 1.1.
		{"a: &x 1\nb: *x\n", f{Anchor: true}},
		{"<<: {a: 1}\n", f{MergeKey: true}},
		{"!!merge <<: {a: 1}\n", f{Tag: true, MergeKey: true, KeyStyle: true}},
		{"x: &m {a: 1}\ny:\n  <<: *m\n", f{Anchor: true, MergeKey: true, PlainKey: true}},
		{"\"<<\": {a: 1}\n", f{MergeKey: true}},
		{"'<<': {a: 1}\n", f{MergeKey: true}},
		// A key in a block style, a plain key that is not a string.
		{"? |\n  k\n: v\n", f{KeyStyle: true}},
		{"? >\n  k\n: v\n", f{KeyStyle: true}},
		{"1: a\n", f{PlainKey: true}},
		{"on: a\n", f{PlainKey: true}},
		{"\"on\": a\n", f{}},
		{"? \n: a\n", f{PlainKey: true}},
		{"a:\n  2001-12-14: x\n", f{PlainKey: true}},
		{"x: [{yes: 1}]\n", f{PlainKey: true}},
		{"1.2.3: a\n", f{}},
		// The line breaks and the encodings that yaml.v3 reads.
		{"a: 1\r\nb: ! 2\r\n", f{Tag: true}},
		{"a: 1\rb: ! 2\r", f{Tag: true}},
		{"a: 1\xc2\x85b: ! 2\n", f{Tag: true}},
		{"a: 1\xe2\x80\xa8b: ! 2\n", f{Tag: true}},
		{"a: \xc3\xa9\xe2\x80\xa9b: ! 2\n", f{Tag: true}},
		{"\xef\xbb\xbfb: ! 2\n", f{Tag: true}},
		{"\xff\xfeb\x00:\x00 \x00!\x00 \x002\x00\n\x00", f{Tag: true}},
		{"x: \"\xc3\xa9\xc3\xa9\"\nb: [\xc3\xa9, ! 2]\n", f{Tag: true}},
		// The forms that the readers read in other ways, and a plain .nan
		// or .inf, also as a key. Of a key twice, yq walks the last entry
		// only.
		{"a: {b:}\n", f{Unreadable: true}},
		{"a: [b:]\n", f{Unreadable: true}},
		{"a: {b: ~}\n", f{Unreadable: true}},
		{"a: \"\\x41\"\n", f{Unreadable: true}},
		{"a: ! \"\\x41\"\n", f{Tag: true, Unreadable: true}},
		{"a: \"\\\\\"\n", f{}},
		{"a: .inf\n", f{NonFinite: true}},
		{".nan: 1\n", f{PlainKey: true, NonFinite: true}},
		{"a: .nan\na: 1\n", f{RepeatedKey: true}},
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

// Problem gives the text of the first form, in the order of the bash twin
// (addons::_form_problem), and each form has its own text.
func TestFormsProblemOrder(t *testing.T) {
	all := Forms{Unreadable: true, Anchor: true, Documents: true, Tag: true, MergeKey: true, ComplexKey: true,
		KeyStyle: true, PlainKey: true, RepeatedKey: true, NonFinite: true, Root: true}
	steps := []struct {
		drop func(*Forms)
		text string
	}{
		{func(f *Forms) { f.Unreadable = false }, FormUnreadable},
		{func(f *Forms) { f.Anchor = false }, FormAnchor},
		{func(f *Forms) { f.Documents = false }, FormDocuments},
		{func(f *Forms) { f.Tag = false }, FormTag},
		{func(f *Forms) { f.MergeKey = false }, FormMergeKey},
		{func(f *Forms) { f.ComplexKey = false }, FormComplexKey},
		{func(f *Forms) { f.KeyStyle = false }, FormKeyStyle},
		{func(f *Forms) { f.PlainKey = false }, FormPlainKey},
		{func(f *Forms) { f.RepeatedKey = false }, FormRepeatedKey},
		{func(f *Forms) { f.NonFinite = false }, FormNonFinite},
		{func(f *Forms) { f.Root = false }, FormRoot},
	}
	f := all
	for _, st := range steps {
		if got := f.Problem(); got != st.text {
			t.Errorf("%+v.Problem() = %q, want %q", f, got, st.text)
		}
		st.drop(&f)
	}
	if got := f.Problem(); got != "" {
		t.Errorf("no form: Problem() = %q", got)
	}
}

// The texts of the forms, as the errors of both implementations print
// them. The bash twin (addons::_form_problem in .lok8s/libs/addons) holds
// each text, the two patterns of a plain key that is not a string, the
// pattern of a plain .nan or .inf, and the set of the escapes of a
// double-quoted scalar (_ADDONS_DQ_ESCAPES): a change on one side only
// fails here.
func TestFormTextsAndPatternsMatchTheBashTwin(t *testing.T) {
	texts := map[string]string{
		FormAnchor:      "a YAML anchor or alias",
		FormUnreadable:  "YAML that lo cannot read",
		FormBOM:         "a byte order mark (U+FEFF)",
		FormDirective:   "a YAML directive (a line that starts with %)",
		FormDocuments:   "more than one YAML document",
		FormTag:         "a YAML tag",
		FormMergeKey:    "a merge key (<<)",
		FormComplexKey:  "a mapping key that is not a scalar",
		FormKeyStyle:    "a mapping key that is not plain or quoted",
		FormPlainKey:    "a plain mapping key that YAML can read as a number, a bool, a null or a date",
		FormRepeatedKey: "a key twice in one mapping",
		FormNonFinite:   "a plain .nan or .inf value",
		FormRoot:        "a document that is not a mapping",
	}
	if len(texts) != 13 {
		t.Fatalf("two forms have the same text: %d texts", len(texts))
	}
	raw, err := os.ReadFile(filepath.Join(testutil.RepoRoot(t), ".lok8s", "libs", "addons"))
	if err != nil {
		t.Fatal(err)
	}
	bash := string(raw)
	for got, want := range texts {
		if got != want {
			t.Errorf("form text %q, want %q", got, want)
		}
		if !strings.Contains(bash, "printf '%s\\n' \""+got+"\"") {
			t.Errorf("addons::_form_problem does not print %q", got)
		}
	}
	for _, pat := range []string{PlainKeyPattern, PlainNumberPattern, NonFinitePattern} {
		if !strings.Contains(bash, "test(\""+pat+"\")") {
			t.Errorf("addons::_form_problem does not hold the pattern %q", pat)
		}
	}
	if set := "_ADDONS_DQ_ESCAPES='" + DoubleQuotedEscapes + "'\n"; !strings.Contains(bash, set) {
		t.Errorf("the bash twin does not hold %q", set)
	}
}

// Check is the allow-list: the first form of a file that lo does not
// stack, or "". The rows are the rows of the bats twin
// ("addons::_form_problem refuses each form that is not on the
// allow-list") with the answers of the bash twin. A parse error comes
// before each form of Forms: an anchor name a.b, an anchor with no name and
// an alias with no anchor are FormUnreadable (yaml.v3 and the yaml.v2 of
// Helm cannot read the first one, and the pinned yq reads it; the bash twin
// finds it as a name with a character other than a letter, a digit, _ or
// -).
func TestCheckIsTheAllowList(t *testing.T) {
	for _, tc := range []struct{ src, want string }{
		// Allowed: one document of mappings, sequences, scalars, and keys
		// that are plain or quoted strings.
		{"a: 1\nb: [x, {c: d}]\n\"q\": 'v'\n", ""},
		{"", ""},
		{"# only a comment\n", ""},
		{"---\na: 1\n", ""},
		{"~\n", ""},
		{"\"1\": a\n'yes': b\n", ""},
		{"1.2.3: a\n10.0.0.0/8: b\n3d: c\na_b: d\n_1: e\n", ""},
		// An anchor or an alias, at each depth. An anchor name that only yq
		// reads, an anchor with no name and an alias with no anchor do not
		// parse, and a form that the readers read in other ways comes first.
		{"a: &x 1\n", FormAnchor},
		{"a: &x 1\nb: *x\n", FormAnchor},
		{"a: &a.b 1\n", FormUnreadable},
		{"a: &a.b x\n", FormUnreadable},
		{"a: & 1\n", FormUnreadable},
		{"a: *b\n", FormUnreadable},
		{"x: &y 1\nk: {a:}\n", FormUnreadable},
		{"a:\n  b:\n    c: &d [1]\n", FormAnchor},
		{"&r\na: 1\n", FormAnchor},
		{"b: &x {a: 1}\nc:\n  <<: *x\n", FormAnchor},
		// A file that does not parse.
		{"a: [\n", FormUnreadable},
		{"a: b: c\n", FormUnreadable},
		// A second document, also an empty one.
		{"a: 1\n---\n", FormDocuments},
		{"a: 1\n---\nb: 2\n", FormDocuments},
		{"a: 1\n--- []\n", FormDocuments},
		// A tag, also on a key.
		{"!!int 1: a\n", FormTag},
		{"!!str k: v\n", FormTag},
		{"a: !!str 1\n", FormTag},
		{"a: ! 1\n", FormTag},
		{"a: !foo x\n", FormTag},
		// A merge key in each style.
		{"<<: {a: 1}\n", FormMergeKey},
		{"\"<<\": {a: 1}\n", FormMergeKey},
		{"'<<': {a: 1}\n", FormMergeKey},
		// A key that is not a scalar, a key in a block style.
		{"? [a]\n: 1\n", FormComplexKey},
		{"? |\n  k\n: v\n", FormKeyStyle},
		// A plain key that YAML 1.1 or 1.2 does not read as a string.
		{"1: a\n", FormPlainKey},
		{"01: a\n", FormPlainKey},
		{"0x1: a\n", FormPlainKey},
		{"0o1: a\n", FormPlainKey},
		{"1_000: a\n", FormPlainKey},
		{"1_: a\n", FormPlainKey},
		{".5: a\n", FormPlainKey},
		{"1e3: a\n", FormPlainKey},
		{".inf: a\n", FormPlainKey},
		{"-.Inf: a\n", FormPlainKey},
		{".nan: a\n", FormPlainKey},
		{"yes: a\n", FormPlainKey},
		{"No: a\n", FormPlainKey},
		{"on: a\n", FormPlainKey},
		{"OFF: a\n", FormPlainKey},
		{"y: a\n", FormPlainKey},
		{"n: a\n", FormPlainKey},
		{"True: a\n", FormPlainKey},
		{"~: a\n", FormPlainKey},
		{"null: a\n", FormPlainKey},
		{"? \n: a\n", FormPlainKey},
		{"2001-12-14: a\n", FormPlainKey},
		{"2001-12-14t21:59:43.10-05:00: a\n", FormPlainKey},
		{"2001-1-1 1:1:1: a\n", FormPlainKey},
		// Two keys that the readers read as the same string. The escape \x41
		// is not in DoubleQuotedEscapes: it counts also in a key that a
		// later key repeats, in a block and in a flow mapping.
		{"a: 1\na: 2\n", FormRepeatedKey},
		{"\"a\": 1\na: 2\n", FormRepeatedKey},
		{"\"\\x41\": 1\nA: 2\n", FormUnreadable},
		{"k: {\"\\x41\": 1, A: 2}\n", FormUnreadable},
		// A document that is not a mapping.
		{"[1, 2]\n", FormRoot},
		{"just text\n", FormRoot},
		// A NUL byte.
		{"a: 1\n\x00", FormUnreadable},
		// A byte order mark anywhere, also before an anchor; a UTF-16 byte
		// order mark at the start.
		{"{\n\xef\xbb\xbfpolicyAuditMode: true\n}\n", FormBOM},
		{"{\n\xef\xbb\xbfa: 1,\na: 2}\n", FormBOM},
		{"a: 1\n\xef\xbb\xbfb: 2\n", FormBOM},
		{"\xef\xbb\xbfa: 1\n", FormBOM},
		{"\xef\xbb\xbfa: &x 1\n", FormBOM},
		{"\xff\xfe", FormBOM},
		{"\xfe\xff", FormBOM},
		// A line that starts with %, also after a CR.
		{"%YAML 1.2\n---\na: 1\n", FormDirective},
		{"%TAG ! tag:example.com,2000:\n---\na: 1\n", FormDirective},
		{"a: 1\r%YAML 1.1\n", FormDirective},
		// In a flow collection: a plain scalar that ends with a colon, a null
		// value of a mapping, a value directly after the colon of a plain
		// key. A JSON key and a null item of a list pass.
		{"k: {a:}\n", FormUnreadable},
		{"k: [a:]\n", FormUnreadable},
		{"k: [x, a:]\n", FormUnreadable},
		{"k: {a: ~}\n", FormUnreadable},
		{"k: {a: }\n", FormUnreadable},
		{"k: {a}\n", FormUnreadable},
		{"k: {a:[b]}\n", FormUnreadable},
		{"k: {\"a\":1}\n", ""},
		{"k: [1, ~, {a: b}]\n", ""},
		// An escape that is not in DoubleQuotedEscapes, also in a key and
		// after a tag; the four escapes of the set pass.
		{"k: \"\\/\"\n", FormUnreadable},
		{"k: \"\\'\"\n", FormUnreadable},
		{"k: \"\\x41\"\n", FormUnreadable},
		{"k: \"a\\\nb\"\n", FormUnreadable},
		{"\"k\\/\": 1\n", FormUnreadable},
		{"k: !!str \"\\/\"\n", FormUnreadable},
		{"k: \"\\\\ \\\" \\n \\t\"\n", ""},
		// A plain .nan or .inf value, in each case form; the strings pass.
		{"a: .nan\n", FormNonFinite},
		{"a: .NaN\n", FormNonFinite},
		{"a: .NAN\n", FormNonFinite},
		{"a: .inf\n", FormNonFinite},
		{"a: +.inf\n", FormNonFinite},
		{"a: -.Inf\n", FormNonFinite},
		{"a: .INF\n", FormNonFinite},
		{"a: [1, .inf]\n", FormNonFinite},
		{"a: \".nan\"\nb: .Nan\nc: inf\n", ""},
		// A key whose colon is more than 1024 characters after its start;
		// the characters count, not the bytes.
		{strings.Repeat("a", 1024) + ": 1\n", ""},
		{strings.Repeat("a", 1025) + ": 1\n", FormUnreadable},
		{"\"" + strings.Repeat("a", 1023) + "\": 1\n", FormUnreadable},
		{strings.Repeat("\xc3\xa9", 1024) + ": 1\n", ""},
		{strings.Repeat("\xc3\xa9", 1025) + ": 1\n", FormUnreadable},
	} {
		if got := Check([]byte(tc.src)); got != tc.want {
			t.Errorf("Check(%q) = %q, want %q", tc.src, got, tc.want)
		}
	}
}

// The escapes of a double-quoted scalar that lo stacks are \\, \", \n and
// \t (bash: _ADDONS_DQ_ESCAPES): the three readers decode these four in
// the same way. Each other escape is FormUnreadable, also one that each
// reader decodes. A change of the set fails here, and the bash twin holds
// the same set (TestFormTextsAndPatternsMatchTheBashTwin).
func TestDoubleQuotedEscapesIsTheFixedSet(t *testing.T) {
	if DoubleQuotedEscapes != `\"nt` {
		t.Errorf("DoubleQuotedEscapes = %q, want the four characters \\, \", n and t", DoubleQuotedEscapes)
	}
	for _, tc := range []struct{ src, want string }{
		{`k: "a\\b\"c\nd\te"` + "\n", ""},
		{`k: "\x41"` + "\n", FormUnreadable},
		{`k: "\` + "u00e9\"\n", FormUnreadable},
		{`k: "\0"` + "\n", FormUnreadable},
		{`k: "\a"` + "\n", FormUnreadable},
		{`k: "\b"` + "\n", FormUnreadable},
		{`k: "\r"` + "\n", FormUnreadable},
		{`k: "\e"` + "\n", FormUnreadable},
		{`k: "\ "` + "\n", FormUnreadable},
		{`k: "\'"` + "\n", FormUnreadable},
		{`k: "\N"` + "\n", FormUnreadable},
		{`k: "\_"` + "\n", FormUnreadable},
		{"k: \"\\\t\"\n", FormUnreadable},
		{"k: \"a\\\n  b\"\n", FormUnreadable},
	} {
		if got := Check([]byte(tc.src)); got != tc.want {
			t.Errorf("Check(%q) = %q, want %q", tc.src, got, tc.want)
		}
	}
}

// PlainKeyNotString holds each plain scalar that a resolver of YAML 1.1
// (go.yaml.in/yaml/v2 resolve.go: resolveMapList, the hints D, S and '.',
// parseTimestamp) or YAML 1.2 (gopkg.in/yaml.v3 resolve.go: the same) reads
// as another type than a string, and not the strings that look like them.
func TestPlainKeyNotString(t *testing.T) {
	for _, s := range []string{"", "~", "null", "NULL", "Null", "y", "Y", "yes", "Yes", "YES", "n", "N", "no",
		"No", "NO", "true", "True", "TRUE", "false", "on", "On", "ON", "off", "Off", "OFF", ".inf", "-.inf", "+.INF",
		".nan", ".NaN", "1", "-1", "+1", "01", "0x1F", "0X1f", "0o17", "0b101", "-0b1", "1_000", "1_", "0.5", ".5",
		"5.", "1e3", "1E-3", "-1.5e+3", "2001-12-14", "2001-1-1", "2001-12-14t21:59:43.10-05:00",
		"2001-12-14 21:59:43.10 -5", "2001-12-14T21:59:43Z"} {
		if !PlainKeyNotString(s) {
			t.Errorf("PlainKeyNotString(%q) = false, want true", s)
		}
	}
	for _, s := range []string{"a", "yess", "nope", "onn", "1.2.3", "10.0.0.0/8", "3d", "1a", "0x", "0xg",
		"0b2", "0o8", "e3", "_1", "-", ".", "..", "+", "2001-12", "20011-1-1", "2001-12-14x", "a_b", "<<",
		"inf", "nan", "v1", "1:2"} {
		if PlainKeyNotString(s) {
			t.Errorf("PlainKeyNotString(%q) = true, want false", s)
		}
	}
}

// BootstrapProblem checks spec.bootstrap of each document as the spec file
// writes it, an alias of the whole list too, and nothing outside it.
func TestBootstrapProblem(t *testing.T) {
	for _, tc := range []struct{ src, want string }{
		{"spec:\n  bootstrap:\n    - cilium\n", ""},
		{"kind: Lo\n", ""},
		{"spec: [\n", ""},
		{"spec:\n  x: &k 1\n  bootstrap:\n    - cilium: {values: {q: 1}, wait: true}\n", ""},
		{"spec:\n  bootstrap:\n    - cilium: {values: {a: &v 1}}\n", FormAnchor},
		{"x: &b [cilium]\nspec:\n  bootstrap: *b\n", FormAnchor},
		{"spec:\n  bootstrap:\n    - cilium: {values: {on: 1}}\n", FormPlainKey},
		{"spec:\n  bootstrap:\n    - cilium: {values: {<<: {z: 3}}}\n", FormMergeKey},
		{"spec:\n  bootstrap:\n    - cilium: {values: !!map {a: 1}}\n", FormTag},
		{"spec:\n  bootstrap:\n    - cilium\n---\nspec:\n  bootstrap:\n    - x: {values: {a: ! 1}}\n", FormTag},
		{"spec:\n  bootstrap:\n    - cilium: {values: [1]}\n---\n", ""},
		{"spec:\n  bootstrap:\n    - cilium: {values: {a: .nan}}\n", FormNonFinite},
		{"x: .inf\nspec:\n  bootstrap:\n    - cilium\n", ""},
		{"spec:\n  bootstrap:\n    - cilium: {values: {a: }}\n", FormUnreadable},
		{"spec:\n  bootstrap:\n    - cilium: {values: {a: \"\\x41\"}}\n", FormUnreadable},
		{"x: \"\\x41\"\nspec:\n  bootstrap:\n    - cilium\n", ""},
		{"x: \xef\xbb\xbf1\nspec:\n  bootstrap:\n    - cilium\n", FormBOM},
		{"spec:\n  bootstrap:\n    - cilium\n%x\n", FormDirective},
		{"spec:\n  bootstrap:\n    - cilium\n\x00", ""},
	} {
		if got := BootstrapProblem([]byte(tc.src)); got != tc.want {
			t.Errorf("BootstrapProblem(%q) = %q, want %q", tc.src, got, tc.want)
		}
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

// CheckFile names a file that lo cannot read, or that does not parse, as
// YAML that lo cannot read: the render refuses it before the first write.
func TestCheckFile(t *testing.T) {
	dir := t.TempDir()
	if got := CheckFile(filepath.Join(dir, "missing.yaml")); got != FormUnreadable {
		t.Errorf("a missing file: %q", got)
	}
	if got := CheckFile(dir); got != FormUnreadable {
		t.Errorf("a folder: %q", got)
	}
	for src, want := range map[string]string{"a: [\n": FormUnreadable, "a: 1\na: ! 2\n": FormTag, "a: 1\n": ""} {
		f := filepath.Join(dir, "f.yaml")
		if err := os.WriteFile(f, []byte(src), 0o644); err != nil {
			t.Fatal(err)
		}
		if got := CheckFile(f); got != want {
			t.Errorf("CheckFile(%q) = %q, want %q", src, got, want)
		}
	}
}
