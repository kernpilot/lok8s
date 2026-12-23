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
// addons::_form_problem (a count above 0 is true), with the position checks
// of addons::_position_problem for an explicit key. The rows hold each
// form, the walk of yq's `...` (it walks the last of two equal keys only,
// and it walks into a key), the non-specific tag ! in each place where
// yaml.v3 hides it, and the line breaks of YAML.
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
		{"? !!str a\n: 1\n", f{Tag: true, KeyStyle: true, Unreadable: true}},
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
		// A key twice is Unreadable; yq walks the last entry only, so a form
		// of the first entry only is not found.
		{"a: 1\na: 2\n", f{Unreadable: true}},
		{"a: 1\n\"a\": 2\n", f{Unreadable: true}},
		{"true: 1\n\"true\": 2\n", f{PlainKey: true, Unreadable: true}},
		{"~: 1\nnull: 2\n", f{PlainKey: true}},
		{"x: {a: 1, a: 2}\n", f{Unreadable: true}},
		{"a: 1\n---\nb: 2\nb: 3\n", f{Unreadable: true}},
		{"a: 1\na: ! 2\n", f{Tag: true, Unreadable: true}},
		{"a: ! 1\na: 2\n", f{Unreadable: true}},
		{"a: &x 1\na: 2\n", f{Unreadable: true}},
		{"a: .nan\na: 1\n", f{Unreadable: true}},
		// The mapping of m starts at the tag of its first key. The tag is
		// the key's (startOwners), and yq does not walk that key.
		{"m:\n  ! k: 1\n  k: 2\n", f{Unreadable: true}},
		// A key that is not a scalar; yq walks into it. A key after the
		// explicit key indicator ? is Unreadable.
		{"[a]: 1\n", f{ComplexKey: true}},
		{"k: {[a]: 1}\n", f{ComplexKey: true}},
		{"? [a]\n: 1\n", f{ComplexKey: true, Unreadable: true}},
		{"? {a: 1}\n: 1\n", f{ComplexKey: true, Unreadable: true}},
		{"? [a]\n: 1\n? [b]\n: 2\n", f{ComplexKey: true, Unreadable: true}},
		{"? [! a]\n: 1\n", f{Tag: true, ComplexKey: true, Unreadable: true}},
		{"? [! a]\n: 1\n\"\": 2\n", f{ComplexKey: true, Unreadable: true}},
		// An alias as a key, an anchor on a key. yq takes the anchor name
		// as the text of an alias key.
		{"&a k: 1\n", f{Anchor: true}},
		{"? &q a\n: 1\n", f{Anchor: true, Unreadable: true}},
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
		// A key in a block style (after the explicit key indicator ?), a
		// plain key that is not a string. yaml.v3 puts the empty key of `? `
		// after the ? on its line, so FormsOf finds that explicit key too.
		{"? |\n  k\n: v\n", f{KeyStyle: true, Unreadable: true}},
		{"? >\n  k\n: v\n", f{KeyStyle: true, Unreadable: true}},
		{"1: a\n", f{PlainKey: true}},
		{"on: a\n", f{PlainKey: true}},
		{"\"on\": a\n", f{}},
		{"? \n: a\n", f{PlainKey: true, Unreadable: true}},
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
		// or .inf, also as a key.
		{"a: {b:}\n", f{Unreadable: true}},
		{"a: [b:]\n", f{Unreadable: true}},
		{"a: {b: ~}\n", f{Unreadable: true}},
		{"a: \"\\x41\"\n", f{Unreadable: true}},
		{"a: ! \"\\x41\"\n", f{Tag: true, Unreadable: true}},
		{"a: \"\\\\\"\n", f{}},
		{"a: .inf\n", f{NonFinite: true}},
		{".nan: 1\n", f{PlainKey: true, NonFinite: true}},
		// A # directly after the header of a block scalar (the indicator,
		// then the indentation and chomping indicators in either order):
		// yaml.v3 reads it as a comment, and the pinned yq cannot read the
		// file. Also after an anchor. With a blank before the #, each
		// reader reads a comment, and a # in the text is text.
		{"k: |# c\n  a\n", f{Unreadable: true}},
		{"k: >-# c\n  a\n", f{Unreadable: true}},
		{"k: |2+# c\n  a\n", f{Unreadable: true}},
		{"k: >+2# c\n  a\n", f{Unreadable: true}},
		{"k: &x |# c\n  a\n", f{Anchor: true, Unreadable: true}},
		{"k: | # c\n  a\n", f{}},
		{"k: >- # c\n  a\n", f{}},
		{"k: |\n  x# c\n", f{}},
		// The explicit key indicator ?: before a key of a block mapping on
		// its line, and in a flow collection also on a line before (a line
		// with a comment only is skipped, and a comment after the ?, also
		// with a key of more than 1024 characters). A ? in a scalar of a block, a
		// block value that starts with ?, and a ? at the end of the line
		// before a block key are not the indicator. yaml.v3 cannot parse a ?
		// in a plain scalar of a flow collection ([a?]): TestCheckIsTheAllowList
		// holds those rows.
		{"? a\n: 1\n", f{Unreadable: true}},
		{"- ? a\n  : 1\n", f{Unreadable: true}},
		{"k: {?a: b}\n", f{Unreadable: true}},
		{"k: [?a]\n", f{Unreadable: true}},
		{"k: {?\n  a: b}\n", f{Unreadable: true}},
		{"k: {?\n  # c\n\n  a: b}\n", f{Unreadable: true}},
		{"k: {? # c\n  a: b}\n", f{Unreadable: true}},
		{"k: {? # c\n  " + strings.Repeat("a", 1025) + ": b}\n", f{Unreadable: true}},
		{"a: x?y\n", f{}},
		{"a: ?x\n", f{}},
		{"a: b ?\nc: 1\n", f{}},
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

// MarkNonSpecificTags gives each scalar with the tag ! the tag "!", also a
// key, an item of a list and a scalar with an anchor, and changes no other
// node. Then YAML11BoolValue takes no such scalar: yaml.v2 reads it as a
// string.
func TestMarkNonSpecificTags(t *testing.T) {
	t.Parallel()
	src := []byte("a: ! 5\nb: 5\nc: ! \"x\"\nd: !!str 5\ne: &e ! yes\nf: *e\n! g: [! true, true]\nh: ! {i: 1}\nk: &k\n! m: 1\n")
	docs, err := ParseDocs(src)
	if err != nil || len(docs) != 1 {
		t.Fatalf("ParseDocs = %d docs, %v", len(docs), err)
	}
	root := docs[0].Content[0]
	MarkNonSpecificTags(src, root)
	c := root.Content
	for _, tc := range []struct {
		name string
		n    *yaml.Node
		tag  string
	}{
		{"a", c[1], "!"},
		{"b", c[3], "!!int"},
		{"c", c[5], "!"},
		{"d", c[7], "!!str"},
		{"e", c[9], "!"},
		{"the key g", c[12], "!"},
		{"the first item of g", c[13].Content[0], "!"},
		{"the second item of g", c[13].Content[1], "!!bool"},
		{"g", c[13], "!!seq"},
		{"h", c[15], "!!map"},
		// The empty value of k ends before the next line, so the ! there
		// is the tag of the key m, not of that value.
		{"k", c[17], "!!null"},
		{"the key m", c[18], "!"},
	} {
		if tc.n.Tag != tc.tag {
			t.Errorf("%s: tag %q, want %q", tc.name, tc.n.Tag, tc.tag)
		}
	}
	if c[11].Kind != yaml.AliasNode || c[11].Alias != c[9] {
		t.Errorf("f: kind %v, want the alias of e", c[11].Kind)
	}
	if v, ok := YAML11BoolValue(c[9]); v || ok {
		t.Errorf("e = %v, %v; want false, false", v, ok)
	}
	MarkNonSpecificTags(src, nil)
}

// Problem gives the text of the first form, in the order of the bash twin
// (addons::_form_problem), and each form has its own text.
func TestFormsProblemOrder(t *testing.T) {
	all := Forms{Unreadable: true, Anchor: true, Documents: true, Tag: true, MergeKey: true, ComplexKey: true,
		KeyStyle: true, PlainKey: true, NonFinite: true, Root: true, Spec: true}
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
		{func(f *Forms) { f.NonFinite = false }, FormNonFinite},
		{func(f *Forms) { f.Root = false }, FormRoot},
		{func(f *Forms) { f.Spec = false }, FormSpec},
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
// pattern of a plain .nan or .inf, the two patterns of the text of a file
// (_ADDONS_QLINE_RE, _ADDONS_TABIND_RE), and the set of the escapes of a
// double-quoted scalar (_ADDONS_DQ_ESCAPES): a change on one side only
// fails here.
func TestFormTextsAndPatternsMatchTheBashTwin(t *testing.T) {
	texts := map[string]string{
		FormAnchor:     "a YAML anchor or alias",
		FormUnreadable: "YAML that lo cannot read",
		FormBOM:        "a byte order mark (U+FEFF)",
		FormDirective:  "a YAML directive (a line that starts with %)",
		FormDocuments:  "more than one YAML document",
		FormTag:        "a YAML tag",
		FormMergeKey:   "a merge key (<<)",
		FormComplexKey: "a mapping key that is not a scalar",
		FormKeyStyle:   "a mapping key that is not plain or quoted",
		FormPlainKey:   "a plain mapping key that YAML can read as a number, a bool, a null or a date",
		FormNonFinite:  "a plain .nan or .inf value",
		FormRoot:       "a document that is not a mapping",
		FormSpec:       "a spec that is not a mapping",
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
		line := got
		if got == FormSpec {
			// The bash twin names the keys on the path to its root, spec for
			// .spec.bootstrap.
			line = strings.Replace(got, "spec", "${_path_names}", 1)
		}
		if !strings.Contains(bash, "printf '%s\\n' \""+line+"\"") {
			t.Errorf("addons::_form_problem does not print %q", line)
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
	// The bash twin writes the line break and the tab of a text pattern as
	// the escapes \n and \t of a $'...' string.
	esc := strings.NewReplacer("\n", `\n`, "\t", `\t`)
	for name, pat := range map[string]string{"_ADDONS_QLINE_RE": ExplicitKeyLinePattern, "_ADDONS_TABIND_RE": TabIndentPattern} {
		if set := name + "=$'" + esc.Replace(pat) + "'\n"; !strings.Contains(bash, set) {
			t.Errorf("the bash twin does not hold %q", set)
		}
	}
}

// The two patterns of the text of a file (textProblem) find the line of an
// explicit key and a tab at the start of a line (in the indentation or
// after a block indicator), after each line break of YAML, and nothing
// else. A tab after the first character of a value is text.
func TestTextProblem(t *testing.T) {
	for _, tc := range []struct {
		src  string
		want bool
	}{
		{"? a\n: 1\n", true},
		{"?\n: 1\n", true},
		{"a: 1\n? b\n: 2\n", true},
		{"a: 1\r? b\r: 2\r", true},
		{"a: 1\r\n? b\r\n: 2\r\n", true},
		{"- ? a\n  : 1\n", true},
		{"-\t? a\n", true},
		{"x:\n  ?\tb\n  : 1\n", true},
		{"a:\n\tb: 1\n", true},
		{"a:\n  \tb: 1\n", true},
		{"\ta: 1\n", true},
		{"a: [1,\n\t2]\n", true},
		{"k:\n-\tx\n", true},
		{"k:\n  - \tx\n", true},
		{"k:\n  - - \tx\n", true},
		{"k:\n  -\t- x\n", true},
		{"? \tx\n", true},
		{"k:\n  ? a\n  :\tx\n", true},
		{"k: [a,\n  :\tx]\n", true},
		{"k: [a,\n  : ?\tx]\n", true},
		{"a: |\n  ? x\n", true},
		{"k:\n  - x\ty\n", false},
		{"k:\n  -x\ty\n", false},
		{"a: ?x\n", false},
		{"?a: 1\n", false},
		{"a: 1 ?\n", false},
		{"-? a\n", false},
		{"a: 1\t# c\n", false},
		{"a: \"x\ty\"\n", false},
		{"a: 1\n", false},
		{"", false},
	} {
		if got := textProblem([]byte(tc.src)); got != tc.want {
			t.Errorf("textProblem(%q) = %v, want %v", tc.src, got, tc.want)
		}
	}
}

// charBefore finds the last character that is not a blank before a
// position: on its line, and with cross on a line before too, past lines
// with blanks or a comment only.
func TestCharBefore(t *testing.T) {
	lines := sourceLines([]byte("k: {?\n  # c\n\n  a: b}\nx ?\n  y\n"))
	for _, tc := range []struct {
		p     srcPos
		cross bool
		want  rune
	}{
		{srcPos{4, 3}, true, '?'},
		{srcPos{4, 3}, false, 0},
		{srcPos{4, 6}, false, ':'},
		{srcPos{1, 5}, false, '{'},
		{srcPos{1, 1}, true, 0},
		{srcPos{6, 3}, true, '?'},
		{srcPos{6, 3}, false, 0},
		{srcPos{0, 1}, true, 0},
		{srcPos{99, 1}, true, 0},
	} {
		if got := charBefore(lines, tc.p, tc.cross); got != tc.want {
			t.Errorf("charBefore(%v, %v) = %q, want %q", tc.p, tc.cross, got, tc.want)
		}
	}
}

// charBefore with cross skips the comment of a line before (the ? of
// {? # c, then the key on the next line). A # that does not follow a blank
// starts no comment.
func TestCharBeforeSkipsAComment(t *testing.T) {
	for _, tc := range []struct {
		src  string
		p    srcPos
		want rune
	}{
		{"k: {? # c\n  a: b}\n", srcPos{2, 3}, '?'},
		{"k: {?\t# c\n  a: b}\n", srcPos{2, 3}, '?'},
		{"k: {? # c\n  # d\n  a: b}\n", srcPos{3, 3}, '?'},
		{"k: {x#?\n  a: b}\n", srcPos{2, 3}, '?'},
		{"k: {x # ?\n  a: b}\n", srcPos{2, 3}, 'x'},
		{"#?\n  a\n", srcPos{2, 3}, 0},
	} {
		if got := charBefore(sourceLines([]byte(tc.src)), tc.p, true); got != tc.want {
			t.Errorf("charBefore(%q, %v) = %q, want %q", tc.src, tc.p, got, tc.want)
		}
	}
}

// tokenEnd finds the end of a quoted scalar or a flow collection, and fails
// on a # in a flow collection, also in a quoted scalar, and on a token with
// no end (bash: the test of addons::_token_end, with the same rows).
func TestTokenEnd(t *testing.T) {
	for _, tc := range []struct {
		src string
		end srcPos
		ok  bool
	}{
		{`"x"# c`, srcPos{1, 4}, true},
		{`'a''b' x`, srcPos{1, 7}, true},
		{`"a\"b"`, srcPos{1, 7}, true},
		{`[a, "]", b]`, srcPos{1, 12}, true},
		{"[a, # c\n b]", srcPos{}, false},
		{`["# x"]`, srcPos{}, false},
		{`"a # b"`, srcPos{1, 8}, true},
		{`[it's]`, srcPos{1, 7}, true},
		{`{a: [b], c: d}`, srcPos{1, 15}, true},
		{"\"x\n  y\" z", srcPos{2, 5}, true},
		{`[a`, srcPos{}, false},
	} {
		end, ok := tokenEnd(sourceLines([]byte(tc.src)), srcPos{1, 1})
		if end != tc.end || ok != tc.ok {
			t.Errorf("tokenEnd(%q) = %v, %v; want %v, %v", tc.src, end, ok, tc.end, tc.ok)
		}
	}
}

// TestIndicatorProblemBeforeABlockKey calls the helper with a built key of a
// block mapping. The text form ExplicitKeyLinePattern finds each such key
// after an explicit key indicator in a file that yq reads, so no file gets to
// this case of the helper alone (bash: the k rows of the test of
// addons::_position_problem).
func TestIndicatorProblemBeforeABlockKey(t *testing.T) {
	for _, tc := range []struct {
		src  string
		col  int
		want bool
	}{
		{"? a", 3, true},
		{"- ? a", 5, true},
		{"a: 1", 1, false},
		{"b: a", 4, false},
	} {
		n := &yaml.Node{Kind: yaml.ScalarNode, Tag: "!!str", Value: "a", Line: 1, Column: tc.col}
		if got := indicatorProblem(sourceLines([]byte(tc.src)), n, false); got != tc.want {
			t.Errorf("%q, column %d: indicatorProblem = %v, want %v", tc.src, tc.col, got, tc.want)
		}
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
		// A key that is not a scalar. An explicit key (? at the start of a
		// line, also as the first token of a sequence item, a ? before the
		// key on its line, or the ? in a flow collection, also with a
		// comment after it) and a key in a
		// block style, which needs the explicit key, are FormUnreadable. Only
		// the text finds the key on the line after the ?. A ? in a plain
		// scalar of a block passes. In a flow collection, yaml.v3 and the
		// yaml.v2 of Helm end a plain scalar at a ? and cannot read the file,
		// and the pinned yq reads it: FormUnreadable. A quoted ? passes.
		{"[a]: 1\n", FormComplexKey},
		{"k: {[a]: 1}\n", FormComplexKey},
		{"? [a]\n: 1\n", FormUnreadable},
		{"? |\n  k\n: v\n", FormUnreadable},
		{"? a\n: 1\n", FormUnreadable},
		{"x:\n  - ? a\n    : 1\n", FormUnreadable},
		{"a: 1\r? b\r: 2\r", FormUnreadable},
		{"?\n  a\n: 1\n", FormUnreadable},
		{"k: {?a: b}\n", FormUnreadable},
		{"k: [?a]\n", FormUnreadable},
		{"k: {?\n  a: b}\n", FormUnreadable},
		{"k: {? # c\n  a: b}\n", FormUnreadable},
		{"k: {? # c\n  " + strings.Repeat("a", 1025) + ": b}\n", FormUnreadable},
		{"k: [:x]\n", FormUnreadable},
		{"k: {a: :x}\n", FormUnreadable},
		{"a: ?x\nb: x?\nc: [\"y?\", 'z?']\n", ""},
		{"k: [a?, b]\n", FormUnreadable},
		{"k: [y?]\n", FormUnreadable},
		{"k: {a: b?c}\n", FormUnreadable},
		{"k: {a?: b}\n", FormUnreadable},
		// A # in a flow collection, also in a quoted scalar (so a quoted #
		// cannot hide an explicit key), and a # directly after the end of a
		// quoted scalar or a flow collection are FormUnreadable. A quote or a
		// bracket in a quoted scalar does not end the collection, and a quote
		// in a plain scalar starts no quoted scalar. A # after a blank
		// outside a flow collection, and a # in a scalar of a block, pass.
		{"k: {\"x # y\": 1, ? # c\n a: b}\n", FormUnreadable},
		{"k: {\"x # y\": 1, ? # c\n " + strings.Repeat("a", 1025) + ": b}\n", FormUnreadable},
		{"k: [\"? # stuff\",\n x]\n", FormUnreadable},
		{"k: [a#b]\n", FormUnreadable},
		{"k: [\"]\", # c\n  b]\n", FormUnreadable},
		{"k: [\"a\\\"]\", # c\n  b]\n", FormUnreadable},
		{"k: ['a'']', # c\n  b]\n", FormUnreadable},
		{"k: {a: [b, c], # c\n  e: f}\n", FormUnreadable},
		{"k: [it's]\nx: 'a # b'\n", ""},
		{"k: {a: 1} # c\nx: \"a # b\"\n", ""},
		{"k: \"x\"# c\n", FormUnreadable},
		{"k: 'x'# c\n", FormUnreadable},
		{"k: [a]# c\n", FormUnreadable},
		{"k: {a: b}# c\n", FormUnreadable},
		{"k: \"x\n  y\"# c\n", FormUnreadable},
		{"k: \"x\" # c\nl: 'y' # c\nm: [a] # c\np: a\"#b\nq: \"a#b\"\n", ""},
		// A # directly after the header of a block scalar (the indicator,
		// then the indentation and chomping indicators in either order),
		// also after an anchor, is FormUnreadable. A # after a blank, and a
		// # in the text of the scalar, pass.
		{"k: |# c\n  a\n", FormUnreadable},
		{"k: >-# c\n  a\n", FormUnreadable},
		{"k: |2+# c\n  a\n", FormUnreadable},
		{"k: >+2# c\n  a\n", FormUnreadable},
		{"k: &x |# c\n  a\n", FormUnreadable},
		{"k: | # c\n  a\nl: >- # c\n  b\nm: |\n  x# c\n", ""},
		// A tab at the start of a line (in the indentation or after a block
		// indicator), also in a flow collection and in a block scalar. A tab
		// after a value passes.
		{"a:\n\tb: 1\n", FormUnreadable},
		{"a: [1,\n\t2]\n", FormUnreadable},
		{"a: |\n\tx\n", FormUnreadable},
		{"k:\n-\tx\n", FormUnreadable},
		{"k:\n  - \tx\n", FormUnreadable},
		{"k:\n  - - \tx\n", FormUnreadable},
		{"? \tx\n", FormUnreadable},
		{"k:\n  ? a\n  :\tx\n", FormUnreadable},
		{"a: 1\t# c\nb: \"x\ty\"\n", ""},
		{"k:\n  - x\ty\n", ""},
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
		{"? \n: a\n", FormUnreadable},
		{"\"\": a\n", ""},
		{"2001-12-14: a\n", FormPlainKey},
		{"2001-12-14t21:59:43.10-05:00: a\n", FormPlainKey},
		{"2001-1-1 1:1:1: a\n", FormPlainKey},
		// Two keys that the readers read as the same string, also when a form
		// that comes before FormUnreadable is in the first entry only (yq
		// keeps the last entry). The escape \x41 is not in
		// DoubleQuotedEscapes: it counts also in a key that a later key
		// repeats, in a block and in a flow mapping.
		{"a: 1\na: 2\n", FormUnreadable},
		{"\"a\": 1\na: 2\n", FormUnreadable},
		{"a: &x 1\na: 2\n", FormUnreadable},
		{"a: ! 1\na: 2\n", FormUnreadable},
		{"k: {a: 1, a: 2}\n", FormUnreadable},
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
		// NEL, LS or PS anywhere, also in a quoted scalar and before a %: the
		// readers end a line there in other ways. A byte order mark comes
		// first.
		{"a: 1\xc2\x85b: 2\n", FormUnreadable},
		{"a: \"x\xe2\x80\xa8y\"\n", FormUnreadable},
		{"a: 1\xe2\x80\xa9", FormUnreadable},
		{"a: 1\xc2\x85%YAML 1.1\n", FormUnreadable},
		{"\xef\xbb\xbfa: 1\xc2\x85", FormBOM},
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
		{"k: {a:{b: 1}}\n", FormUnreadable},
		{"k: {a: 1, c:[d]}\n", FormUnreadable},
		{"k: {a:b}\n", FormUnreadable},
		{"k: {a:\"b\"}\n", FormUnreadable},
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
		{"a: .Nan\n", FormNonFinite},
		{"a: -.iNf\n", FormNonFinite},
		{"a: \".nan\"\nb: .nan1\nc: inf\n", ""},
		// A key whose colon is more than 1024 characters after its start;
		// the characters count, not the bytes.
		{strings.Repeat("a", 1024) + ": 1\n", ""},
		{strings.Repeat("a", 1025) + ": 1\n", FormUnreadable},
		{"k: {" + strings.Repeat("a", 1025) + ": x}\n", FormUnreadable},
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
// writes it, an alias of the whole list too. The forms that change the
// path to spec.bootstrap or the nodes under it count for the whole file: a
// file that lo cannot read, the forms of Unreadable (a key twice, an
// explicit key, an escape) and a second document. An anchor, an alias and
// a merge key count on the path (the root mapping, the value of spec, the
// keys of both) and under spec.bootstrap; one elsewhere passes. A merge key
// on the path comes first, also before an anchor under spec.bootstrap. A
// mapping on the path with an anchor is an anchor, also when it holds a
// merge key. An alias as a key has its own name, as in yq: *a is not the
// key spec, also when a names the text spec, and it is an anchor on the
// path. A document that is not a mapping and not null is FormRoot, and a
// spec that is not a mapping and not null is FormSpec, also an alias of a
// list after its anchor, and a list with an anchor in it. Each other form
// counts under spec.bootstrap only. The path is read as MapValue reads it:
// the entries of a mapping itself, the last entry of a name, an alias as a
// key by its own name (*spec is the key spec when its anchor has the name
// spec), and no merge key, so a merge cycle on the path ends at once. A
// key with the tag !!merge on the path is a merge key. The bats twins are
// "addons::_form_problem with a root reads an anchor, an alias and a merge
// key on the path to it", "addons::_form_problem with a root refuses a
// document or a spec that is not a mapping" and "addons::_form_problem
// with a root reads no node through a merge key on the path" in
// tests/unit/bootstrap_test.bats. The last three rows before the empty
// file are tagged nulls on the path, a known difference of the two
// parsers: the pinned yq reads `! null` with the tag ! and the other two
// as a null, so the bash twin gives FormSpec, "" and "" for them.
func TestBootstrapProblem(t *testing.T) {
	for _, tc := range []struct{ src, want string }{
		{"spec:\n  bootstrap:\n    - cilium\n", ""},
		{"kind: Lo\n", ""},
		{"spec: [\n", FormUnreadable},
		{"spec:\n  x: &k 1\n  bootstrap:\n    - cilium: {values: {q: 1}, wait: true}\n", ""},
		{"x: &k 1\nspec:\n  kubeone: {a: &v 1, b: *v, c: *k}\n  bootstrap:\n    - cilium\n", ""},
		{"spec:\n  bootstrap:\n    - cilium: {values: {a: &v 1}}\n", FormAnchor},
		{"spec:\n  bootstrap:\n    - &c cilium\n", FormAnchor},
		{"x: &v {a: 1}\nspec:\n  bootstrap:\n    - cilium: {values: *v}\n", FormAnchor},
		{"x: &b [cilium]\nspec:\n  bootstrap: *b\n", FormAnchor},
		{"x: &x {bootstrap: [cilium]}\nspec: *x\n", FormAnchor},
		{"x: &x {<<: {a: 1}, bootstrap: [cilium]}\nspec: *x\n", FormAnchor},
		{"spec: &s\n  bootstrap:\n    - cilium\n", FormAnchor},
		{"&k spec:\n  bootstrap:\n    - cilium\n", FormAnchor},
		{"spec:\n  &k bootstrap:\n    - cilium\n", FormAnchor},
		{"spec:\n  <<: {kubeone: {a: 1}}\n  bootstrap:\n    - cilium\n", FormMergeKey},
		{"x: &x {kubeone: {a: 1}}\nspec:\n  <<: *x\n  bootstrap:\n    - cilium\n", FormMergeKey},
		{"<<: {x: 1}\nspec:\n  bootstrap:\n    - cilium\n", FormMergeKey},
		{"spec:\n  <<: {kubeone: {a: 1}}\n  bootstrap:\n    - &c cilium\n", FormMergeKey},
		{"spec: &s\n  <<: {a: 1}\n  bootstrap:\n    - cilium\n", FormAnchor},
		{"x: &a spec\n*a :\n  <<: {kubeone: {a: 1}}\n  bootstrap:\n    - cilium\n", FormAnchor},
		{"x: &a spec\n*a : {<<: {a: 1}}\nspec:\n  bootstrap:\n    - cilium\n", FormAnchor},
		{"pinned: &pinned\n  version: v1.31.4\nspec:\n  kubernetes:\n    <<: *pinned\n", ""},
		{"anchors:\n  one: &one corp.example.com\n  list: &list [*one, Example.TS.net., *one]\nspec:\n  network:\n    dnsSearch: *list\n", ""},
		{"base: &base {x: 1}\nother: {<<: *base, y: 2}\ncyc: &cyc [x.example, *cyc]\nmore: *cyc\nselfm: &selfm {<<: *selfm}\nspec:\n  runtime: kind\n", ""},
		{"spec:\n  bootstrap:\n    - cilium: {values: {on: 1}}\n", FormPlainKey},
		{"spec:\n  bootstrap:\n    - cilium: {values: {<<: {z: 3}}}\n", FormMergeKey},
		{"spec:\n  bootstrap:\n    - cilium: {values: !!map {a: 1}}\n", FormTag},
		{"spec:\n  x: !!str y\n  bootstrap:\n    - cilium\n", ""},
		{"spec:\n  bootstrap:\n    - cilium\n---\nspec:\n  bootstrap:\n    - x: {values: {a: ! 1}}\n", FormDocuments},
		{"spec:\n  bootstrap:\n    - cilium: {values: [1]}\n---\n", FormDocuments},
		{"spec:\n  bootstrap:\n    - cilium: {values: {a: .nan}}\n", FormNonFinite},
		{"x: .inf\nspec:\n  bootstrap:\n    - cilium\n", ""},
		{"on: 1\nspec:\n  bootstrap:\n    - cilium\n", ""},
		{"spec:\n  bootstrap:\n    - cilium: {values: {a: }}\n", FormUnreadable},
		{"spec:\n  bootstrap:\n    - cilium: {values: {a: \"\\x41\"}}\n", FormUnreadable},
		{"spec:\n  bootstrap:\n    - cilium: {values: {a: 1, a: 2}}\n", FormUnreadable},
		{"x: \"\\x41\"\nspec:\n  bootstrap:\n    - cilium\n", FormUnreadable},
		{"spec:\n  bootstrap:\n    - cilium\nspec:\n  bootstrap: []\n", FormUnreadable},
		{"? spec\n: {bootstrap: [cilium]}\n", FormUnreadable},
		{"spec:\n  bootstrap:\n\t- cilium\n", FormUnreadable},
		{"x: \xef\xbb\xbf1\nspec:\n  bootstrap:\n    - cilium\n", FormBOM},
		{"spec:\n  bootstrap:\n    - cilium\n%x\n", FormDirective},
		{"spec:\n  bootstrap:\n    - cilium\n\x00", FormUnreadable},
		{"- kind: Lo\n", FormRoot},
		{"[]\n", FormRoot},
		{"x\n", FormRoot},
		{"5\n", FormRoot},
		{"&a x\n", FormAnchor},
		{"kind: Lo\nspec: [a]\n", FormSpec},
		{"kind: Lo\nspec: x\n", FormSpec},
		{"kind: Lo\nspec: 5\n", FormSpec},
		{"kind: Lo\nspec: false\n", FormSpec},
		{"kind: Lo\nspec: \"\"\n", FormSpec},
		{"kind: Lo\nspec: [&a x, *a]\n", FormSpec},
		{"x: &s [a]\nspec: *s\n", FormAnchor},
		{"kind: Lo\nspec: [a]\n---\nkind: Lo\n", FormDocuments},
		{"kind: Lo\nspec: ~\n", ""},
		{"kind: Lo\nspec:\n", ""},
		{"kind: Lo\nspec: {}\n", ""},
		{"base: &b {<<: *b}\nspec: {<<: *b}\n", FormMergeKey},
		{"b: &b {<<: *b}\nspec:\n  <<: *b\n  bootstrap:\n    - cilium: {values: {x: !!str 1}}\n", FormMergeKey},
		{"b: &b {x: 1}\n<<: *b\nspec: &s\n  bootstrap:\n    - cilium\n", FormMergeKey},
		{"n: &n {<<: *n}\nspec:\n  network: {<<: *n}\n  bootstrap:\n    - cilium\n", ""},
		{"spec:\n  !!merge defaults: {kubeone: {a: 1}}\n  bootstrap:\n    - cilium\n", FormMergeKey},
		{"spec:\n  !!merge defaults: {bootstrap: [cilium]}\n", FormMergeKey},
		{"!!merge defaults: {x: 1}\nspec:\n  bootstrap:\n    - cilium\n", FormMergeKey},
		{"k: &spec z\n*spec : {<<: {a: 1}}\n", FormMergeKey},
		{"k: &spec z\nspec:\n  bootstrap:\n    - cilium\n*spec : {<<: {a: 1}}\n", FormMergeKey},
		{"k: &spec z\n*spec : {<<: {a: 1}}\nspec:\n  bootstrap:\n    - cilium\n", FormAnchor},
		{"spec: ! null\n", ""},
		{"spec: !!null [a]\n", FormSpec},
		{"spec: !!null {<<: {a: 1}}\n", FormMergeKey},
		{"", ""},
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
	for src, want := range map[string]string{"a: [\n": FormUnreadable, "a: 1\nb: ! 2\n": FormTag, "a: 1\na: 2\n": FormUnreadable, "a: 1\n": ""} {
		f := filepath.Join(dir, "f.yaml")
		if err := os.WriteFile(f, []byte(src), 0o644); err != nil {
			t.Fatal(err)
		}
		if got := CheckFile(f); got != want {
			t.Errorf("CheckFile(%q) = %q, want %q", src, got, want)
		}
	}
}
