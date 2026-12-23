package yqsem

// forms.go: the allow-list of the YAML forms that lo stacks (bash:
// addons::_form_problem in libs/addons). Three readers read a values file:
// yq (the bash twin), yaml.v3 (Go) and the yaml.v2 of Helm (khelm). A file
// that lo stacks or reads for the stack may hold only the forms on which
// the three agree: one document, mappings, sequences and scalars, and keys
// that are plain or quoted scalars that each reader reads as the same
// string. lo refuses each other form before it writes a file, and `lo
// audit` reports unknown for it. Go and bash find the same forms, and each
// form has one text. A file that a reader cannot read is refused too
// (FormUnreadable): a read that fails is never "no entry".

import (
	"bytes"
	"errors"
	"io"
	"os"
	"regexp"
	"strings"
	"unicode/utf16"

	"gopkg.in/yaml.v3"
)

// The text of each form, as the errors of lo and the findings of lo audit
// name it (bash: the same texts in addons::_form_problem).
const (
	FormAnchor     = "a YAML anchor or alias"
	FormUnreadable = "YAML that lo cannot read"
	FormBOM        = "a byte order mark (U+FEFF)"
	FormDirective  = "a YAML directive (a line that starts with %)"
	FormDocuments  = "more than one YAML document"
	FormTag        = "a YAML tag"
	FormMergeKey   = "a merge key (<<)"
	FormComplexKey = "a mapping key that is not a scalar"
	FormKeyStyle   = "a mapping key that is not plain or quoted"
	FormPlainKey   = "a plain mapping key that YAML can read as a number, a bool, a null or a date"
	FormNonFinite  = "a plain .nan or .inf value"
	FormRoot       = "a document that is not a mapping"
	FormSpec       = "a spec that is not a mapping"
)

// DoubleQuotedEscapes holds the characters that may follow a backslash in
// a double-quoted scalar: \\, \", \n and \t (bash: the same set in
// addons::_dq_bad). The three readers decode these four in the same way.
// Each other escape is in the set of one reader only (yaml.v3 and the
// yaml.v2 of Helm read \' and not \/, the pinned yq reads \/ and not \'),
// or the readers can decode it in other ways, so lo refuses it as
// FormUnreadable.
const DoubleQuotedEscapes = `\"nt`

// NonFinitePattern matches a plain scalar that YAML reads as .nan or .inf,
// in any case (bash: the same pattern in addons::_form_problem). Helm
// converts the values to JSON, which has no such number, so Helm cannot
// read the file. The pattern holds more than the readers read (.nAn is a
// string for them), never less.
const NonFinitePattern = `^[-+]?[.](?i:inf|nan)$`

// ExplicitKeyLinePattern and TabIndentPattern are two forms of the text of
// a file, each FormUnreadable (bash: the same two patterns in
// addons::_form_problem). They run on the text with each line break as LF,
// and with one LF before the first line and one after the last line:
//   - ExplicitKeyLinePattern: a line whose first token, after blanks and
//     the "- " of sequence items, is ? before a blank or the line end. That
//     is the explicit key of a block mapping (? a). The pinned yq reads
//     such a key in other ways than yaml.v3 and the yaml.v2 of Helm. The
//     pattern also takes such a line in a block scalar;
//   - TabIndentPattern: a line whose start, made of spaces and the block
//     indicators -, ? and : (each before a blank), holds a tab: in the
//     indentation, or after an indicator (-\tx, - \tx, ? \tx, :\tx).
//     yaml.v3 and the yaml.v2 of Helm cannot read such a tab in a block,
//     and the pinned yq can (it reads -\tx as - x). The pattern also takes
//     such a line in a flow collection or a block scalar, which the readers
//     can read. A tab after the first character of a scalar (- x\ty) is not
//     in the pattern.
const (
	ExplicitKeyLinePattern = "\n[ \t]*(-[ \t]+)*[?]([ \t]|\n)"
	TabIndentPattern       = "\n( |[-?:] )*[-?:]?\t"
)

var (
	explicitKeyLineRE = regexp.MustCompile(ExplicitKeyLinePattern)
	tabIndentRE       = regexp.MustCompile(TabIndentPattern)
)

var nonFiniteRE = regexp.MustCompile(NonFinitePattern)

// The patterns of a plain key that YAML 1.1 (the yaml.v2 of Helm) or YAML
// 1.2 (yaml.v3, yq) does not read as a string (PlainKeyNotString; bash:
// the same two patterns in addons::_form_problem). They hold more than the
// resolvers read, never less:
//
//   - PlainKeyPattern: the empty key, ~ and null, the bools of YAML 1.1
//     (y, yes, n, no, true, false, on, off), the infinities and .nan, all
//     in any case; and a date (four digits, a dash, one or two digits, a
//     dash, one or two digits, then the end, T, t or a blank). yaml.v2
//     resolve.go: resolveMapList and parseTimestamp with
//     allowedTimestampFormats; yaml.v3 resolve.go: the same, without the
//     bools y, yes, n, no, on and off;
//   - PlainNumberPattern, on the key without its underscores, when the key
//     starts with a digit, a sign or a dot: the ints (0b, 0o, 0x, decimal)
//     and the floats (yamlStyleFloat). resolve.go of both readers: the
//     hints D, S and '.', which try strconv.ParseInt with base 0 (the
//     underscores removed first), strconv.ParseUint, yamlStyleFloat, and
//     the 0b and 0o prefixes. A key such as 1.2.3, 10.0.0.0/8 or 3d is a
//     string in each reader, and the patterns do not hold it.
const (
	PlainKeyPattern    = `^$|^(?i:~|null|y|yes|n|no|true|false|on|off|[-+]?[.](inf|nan))$|^[0-9]{4}-[0-9]{1,2}-[0-9]{1,2}([Tt[:blank:]]|$)`
	PlainNumberPattern = `^[-+]?(0[bB][01]+|0[oO][0-7]+|0[xX][0-9a-fA-F]+|[0-9]+([.][0-9]*)?([eE][-+]?[0-9]+)?|[.][0-9]+([eE][-+]?[0-9]+)?)$`
)

var (
	plainKeyRE    = regexp.MustCompile(PlainKeyPattern)
	plainNumberRE = regexp.MustCompile(PlainNumberPattern)
	numberStartRE = regexp.MustCompile(`^[-+0-9.]`)
)

// PlainKeyNotString reports a plain key that YAML 1.1 or YAML 1.2 does not
// read as a string (PlainKeyPattern, PlainNumberPattern). yq and yaml.v3
// match keys by their text, and Helm by the value that yaml.v2 reads: for
// such a key the two can differ (Helm reads 1 and 01 as the same key, and
// on as the key true).
func PlainKeyNotString(s string) bool {
	return plainKeyRE.MatchString(s) ||
		(numberStartRE.MatchString(s) && plainNumberRE.MatchString(strings.ReplaceAll(s, "_", "")))
}

// Forms is what FormsOf and Check find. Each field is one form.
type Forms struct {
	// Unreadable is a form that one reader reads in another way than the
	// other readers, or that one reader cannot read (FormUnreadable):
	//   - a double-quoted scalar with an escape that is not in
	//     DoubleQuotedEscapes (badEscape);
	//   - two scalar keys of the same text in one mapping ("a" and a). yq
	//     keeps the last entry, and the readers read the escapes and the
	//     values of the first entry in other ways, so lo cannot name one
	//     form for each reader;
	//   - in a flow collection, a plain scalar that ends with a colon: a
	//     colon before ",", "]", "}", "[" or "{" ends the scalar for the
	//     pinned yq, and yaml.v3 and the yaml.v2 of Helm keep it in the
	//     scalar ({a:} is the key "a:" for them and the key a for yq);
	//   - in a flow mapping, a null value ({a: }, {a: ~}, [a: ]): yq
	//     reads [a:] as such a pair;
	//   - in a flow mapping, a value that starts directly after the colon
	//     of a plain key ({a:[b]}): yq reads the pair a, and yaml.v3 and
	//     yaml.v2 cannot read the file;
	//   - an explicit key (?) or a node of a flow collection that starts
	//     with ? or : (indicatorProblem);
	//   - a # in a flow collection, also in a quoted scalar (a quoted # can
	//     hide an explicit key from indicatorProblem), and a # directly
	//     after the end quote of a quoted scalar or the end of a flow
	//     collection: yaml.v3 reads "x"# c as "x" and a comment, and the
	//     pinned yq cannot read it (tokenEndProblem).
	// The bash twin finds more forms that yaml.v3 cannot parse, so Go
	// finds them as a parse error: an anchor or alias name with a
	// character other than a letter, a digit, _ or - (&a.b), a key whose
	// colon is more than 1024 characters after its start, a value of a
	// flow collection that starts with ? or :, and an empty key before :
	// in a flow collection ([:x], {a: :x}).
	Unreadable bool
	// Anchor is an anchor (&a) or an alias (*a) on any node, a key or a
	// value.
	Anchor bool
	// Documents is a file with more than one document, also an empty
	// one (`---` at the end). Check sets it, FormsOf does not.
	Documents bool
	// Tag is a node with an explicit YAML tag: a tag that the file gives,
	// the core tags and the non-specific tag ! included. A tag that YAML
	// resolves is not one: a plain 1 is !!int, a plain << is !!merge.
	Tag bool
	// MergeKey is a scalar key with the text <<, in each style: a plain
	// << (a merge key for each reader), and a quoted "<<" or '<<' (a
	// string). lo's two merges handle the two in other ways.
	MergeKey bool
	// ComplexKey is a mapping key that is not a scalar (? [a] or ? {a: 1},
	// or an alias).
	ComplexKey bool
	// KeyStyle is a scalar key that is not plain, single-quoted or
	// double-quoted: a literal or folded block (? |), or a key with a tag.
	KeyStyle bool
	// PlainKey is a plain key that YAML 1.1 or YAML 1.2 does not read as a
	// string (PlainKeyNotString).
	PlainKey bool
	// NonFinite is a plain scalar that YAML reads as .nan or .inf
	// (NonFinitePattern).
	NonFinite bool
	// Root is a document that is not a mapping and not null (a list or a
	// scalar): lo's merge cannot take it, and it holds no spec.bootstrap.
	// Check and BootstrapProblem set it, FormsOf does not.
	Root bool
	// Spec is a value of the key spec of a document that is not a mapping
	// and not null (a list or a scalar): it holds no spec.bootstrap, and yq
	// cannot index a list. BootstrapProblem sets it, Check and FormsOf do
	// not.
	Spec bool
}

// Problem returns the text of the first form of f, or "". The order is the
// order of the bash twin.
func (f Forms) Problem() string {
	switch {
	case f.Unreadable:
		return FormUnreadable
	case f.Anchor:
		return FormAnchor
	case f.Documents:
		return FormDocuments
	case f.Tag:
		return FormTag
	case f.MergeKey:
		return FormMergeKey
	case f.ComplexKey:
		return FormComplexKey
	case f.KeyStyle:
		return FormKeyStyle
	case f.PlainKey:
		return FormPlainKey
	case f.NonFinite:
		return FormNonFinite
	case f.Root:
		return FormRoot
	case f.Spec:
		return FormSpec
	}
	return ""
}

// Check returns the text of the first form of the YAML file src that lo
// does not stack, or "" (bash: addons::_form_problem <file>). In this
// order: the forms of readDocs, then the forms of Forms.Problem over each
// document.
func Check(src []byte) string {
	docs, p := readDocs(src)
	if p != "" {
		return p
	}
	f := FormsOf(src, docs)
	f.Documents = len(docs) > 1
	for _, d := range docs {
		if !mapOrNull(d) {
			f.Root = true
		}
	}
	return f.Problem()
}

// CheckFile is Check over the file at path. A file that lo cannot read is
// FormUnreadable, as yq's read error is in bash.
func CheckFile(path string) string {
	src, err := os.ReadFile(path)
	if err != nil {
		return FormUnreadable
	}
	return Check(src)
}

// readDocs returns the documents of src, or the text of the first form
// that lo finds before a walk over the nodes (bash: the same steps in
// addons::_form_problem). In this order:
//
//  1. a NUL byte: FormUnreadable (yaml.v3 refuses it, and bash cannot hold
//     it in a variable);
//  2. the forms in the bytes of src (byteProblem): FormBOM, FormUnreadable
//     for NEL, LS or PS, FormDirective;
//  3. the forms of the text of src (textProblem): FormUnreadable;
//  4. a parse error: FormUnreadable. This includes each form that yaml.v3
//     cannot read and the pinned yq can (an anchor name &a.b, the escape
//     \/, a key of more than 1024 characters, [:x]): the bash twin finds
//     such a form after its parse and names it as FormUnreadable too. A
//     later document that does not parse fails the whole file: lo never
//     reads the first documents only.
func readDocs(src []byte) ([]*yaml.Node, string) {
	if bytes.IndexByte(src, 0) >= 0 {
		return nil, FormUnreadable
	}
	if p := byteProblem(src); p != "" {
		return nil, p
	}
	if textProblem(src) {
		return nil, FormUnreadable
	}
	docs, err := ParseDocs(src)
	if err != nil {
		return nil, FormUnreadable
	}
	return docs, ""
}

// BootstrapProblem returns the text of the first form of the spec file src
// that is not on the allow-list for spec.bootstrap, or "" (bash:
// addons::_form_problem <spec> .spec.bootstrap). The entries of
// spec.bootstrap give the inline values of the render, and the two
// implementations give them to the render as compact JSON, which keeps no
// anchor and no tag: lo checks the entries as the spec file writes them.
//
// The forms of readDocs, the forms of Unreadable and more than one document
// count for the whole file: they change the path to spec.bootstrap or the
// nodes under it (a key twice, an explicit key ?spec), so the two
// implementations would not read the same entries. An anchor, an alias and
// a merge key count on the path to spec.bootstrap (pathForms) and under it:
// one elsewhere (under spec.kubeone, or in a field of the root mapping)
// changes no entry, and a spec file can use them there. A document that is
// not a mapping and not null is FormRoot, and a spec that is not a mapping
// and not null is FormSpec (pathForms): the two implementations read no
// entries from such a node in other ways (the default of the driver in Go,
// a yq error on a list in bash). Each other form of Forms.Problem counts
// under spec.bootstrap of the document only.
//
// A merge key on the path comes first, after the forms of the whole file:
// a yq path read follows it to spec.bootstrap, and Lookup and the walk of
// the bash twin do not, so readers can find other forms under it. A file
// that lo cannot read is FormUnreadable: the resolve of the entries stops
// on it too.
func BootstrapProblem(src []byte) string {
	docs, p := readDocs(src)
	if p != "" {
		return p
	}
	if FormsOf(src, docs).Unreadable {
		return FormUnreadable
	}
	var path Forms
	var roots []*yaml.Node
	for _, d := range docs {
		pathForms(d, &path)
		if n := MapValue(Lookup(d, "spec"), "bootstrap"); n != nil {
			roots = append(roots, n)
		}
	}
	if path.MergeKey {
		return FormMergeKey
	}
	f := FormsOf(src, roots)
	f.Anchor = f.Anchor || path.Anchor
	f.Documents = len(docs) > 1
	f.Root = path.Root
	f.Spec = path.Spec
	return f.Problem()
}

// pathForms adds the forms on the path from the document d to
// spec.bootstrap to f (bash: the path of addons::_form_problem with a
// root). The path is the root mapping and the value of its key spec, as
// the file writes it (an alias stays an alias). An anchor or an alias on
// one of the two, or on a key of one of them, is Anchor. A key << of one of
// them (each style), or a key with the tag !!merge and another text, is
// MergeKey, but not in a mapping with an anchor: the anchor comes
// first there, and yq can read an alias of spec as the mapping it names.
// A document that is not a mapping and not null is Root, and a value of
// spec that is not a mapping and not null is Spec: an alias of spec is
// Spec too, after its Anchor (bash: PATH_SHAPE).
func pathForms(d *yaml.Node, f *Forms) {
	n := d
	if n != nil && n.Kind == yaml.DocumentNode {
		if len(n.Content) == 0 {
			return
		}
		n = n.Content[0]
	}
	if n != nil && !mapOrNull(n) {
		f.Root = true
	} else if s := MapValue(n, "spec"); s != nil && !mapOrNull(s) {
		f.Spec = true
	}
	for _, m := range []*yaml.Node{n, MapValue(n, "spec")} {
		if m == nil {
			continue
		}
		if m.Kind == yaml.AliasNode || m.Anchor != "" {
			f.Anchor = true
			continue
		}
		if m.Kind != yaml.MappingNode {
			continue
		}
		for i := 0; i+1 < len(m.Content); i += 2 {
			k := m.Content[i]
			if k.Kind == yaml.AliasNode || k.Anchor != "" {
				f.Anchor = true
			}
			if k.Kind == yaml.ScalarNode && (k.Value == "<<" || isMergeKey(k)) {
				f.MergeKey = true
			}
		}
	}
}

// byteProblem returns the text of the first form in the bytes of src, or ""
// (bash: the same two checks in addons::_form_problem):
//
//   - FormBOM: the bytes of a byte order mark anywhere in src, also at the
//     start (EF BB BF), or a UTF-16 byte order mark at the start (FF FE,
//     FE FF). yaml.v3 and the yaml.v2 of Helm skip U+FEFF at the start of
//     each line, and the pinned yq skips it at the start of the file only:
//     in a flow mapping, the key <U+FEFF>a is a for Go and Helm, and
//     another key for yq;
//   - FormUnreadable: the bytes of NEL (U+0085), LS (U+2028) or PS
//     (U+2029) anywhere, also in a quoted scalar. YAML 1.1 ends a line
//     there and YAML 1.2 does not, so the readers can read the lines, the
//     scalars and the start of a directive in other ways;
//   - FormDirective: a line that starts with %. yaml.v3 reads %YAML 1.1
//     only, and the pinned yq reads %YAML 1.2 too.
//
// A line ends at LF, at CR, or at CR LF: NEL, LS and PS stop the check
// before.
func byteProblem(src []byte) string {
	if bytes.Contains(src, []byte("\xef\xbb\xbf")) || bytes.HasPrefix(src, []byte("\xff\xfe")) || bytes.HasPrefix(src, []byte("\xfe\xff")) {
		return FormBOM
	}
	for _, b := range [][]byte{[]byte("\xc2\x85"), []byte("\xe2\x80\xa8"), []byte("\xe2\x80\xa9")} {
		if bytes.Contains(src, b) {
			return FormUnreadable
		}
	}
	for l := range bytes.SplitSeq(bytes.ReplaceAll(src, []byte("\r"), []byte("\n")), []byte("\n")) {
		if len(l) > 0 && l[0] == '%' {
			return FormDirective
		}
	}
	return ""
}

// textProblem reports the forms of the text of src that
// ExplicitKeyLinePattern and TabIndentPattern find (FormUnreadable). A line
// ends at LF, at CR, or at CR LF.
func textProblem(src []byte) bool {
	t := bytes.ReplaceAll(src, []byte("\r\n"), []byte("\n"))
	t = bytes.ReplaceAll(t, []byte("\r"), []byte("\n"))
	t = append(append([]byte("\n"), t...), '\n')
	return explicitKeyLineRE.Match(t) || tabIndentRE.Match(t)
}

// mapOrNull reports a document whose node is a mapping or null.
func mapOrNull(d *yaml.Node) bool {
	n := d
	if n.Kind == yaml.DocumentNode {
		if len(n.Content) == 0 {
			return true
		}
		n = n.Content[0]
	}
	return n.Kind == yaml.MappingNode || (n.Kind == yaml.ScalarNode && n.ShortTag() == "!!null")
}

// ParseDocs parses every YAML document of src, in order (LoadDocs over
// bytes in memory).
func ParseDocs(src []byte) ([]*yaml.Node, error) {
	dec := yaml.NewDecoder(bytes.NewReader(src))
	var docs []*yaml.Node
	for {
		doc := new(yaml.Node)
		err := dec.Decode(doc)
		if errors.Is(err, io.EOF) {
			return docs, nil
		}
		if err != nil {
			return nil, err
		}
		docs = append(docs, doc)
	}
}

// FormsOf returns the forms of roots, which yaml.v3 parsed from src: whole
// documents, or nodes of a document (the cilium entry of spec.bootstrap).
// It does not set Documents and Root: Check does.
//
// The walk is the walk of the pinned yq's `...` (bash: addons::_form_problem):
// it starts at each root, it looks at each key and each value, also inside
// a key, and it does not follow an alias. Of the entries of a mapping whose
// keys have the same text, it walks the last entry only, its key and its
// value: yq keeps that one, and a key that is not a scalar has the text ""
// there. The key forms (MergeKey, ComplexKey, KeyStyle, PlainKey, a key
// twice) look at each key of each mapping that the walk reaches, as yq's
// `keys` does. So Go and bash find the same forms also in a file with a key
// twice, and a key twice is FormUnreadable, which comes before each other
// form.
//
// yaml.v3 marks each explicit tag with yaml.TaggedStyle, except the
// non-specific tag ! (decode.go, parser.node: `tag != "" && tag != "!"`):
// it gives `! 12` the tag !!int of a plain 12, so no field of the node
// shows the !. yq keeps it as the tag "!". FormsOf finds it in src at the
// position where yaml.v3 starts the node (nonSpecificTag).
//
// The forms of Unreadable and NonFinite look at the nodes that the walk
// reaches, as the bash twin does with yq's `...`, and the flow forms of
// Unreadable at each key of a flow mapping (yq's `keys`), at the value of
// each entry that the walk reaches, and at each item of a flow sequence.
// The explicit key form of Unreadable (indicatorProblem) looks at each key
// of each mapping, and at each such value and each item of a flow
// collection. The quote forms of Unreadable (badEscape, and a # after the
// end quote) also look at each key of each mapping that the walk reaches,
// and the # forms of a flow collection look at each mapping and sequence
// that the walk reaches (tokenEndProblem).
func FormsOf(src []byte, roots []*yaml.Node) Forms {
	w := &formWalk{lines: sourceLines(src), owners: startOwners(roots)}
	for _, r := range roots {
		w.walk(r)
	}
	return w.f
}

// formWalk is the state of the walk of FormsOf: the source lines, the
// owner of each start position (startOwners), and the forms found.
type formWalk struct {
	lines  [][]rune
	owners map[srcPos]*yaml.Node
	f      Forms
}

// walk finds the forms of n and of each node under n that the walk of
// FormsOf reaches.
func (w *formWalk) walk(n *yaml.Node) {
	if n == nil {
		return
	}
	switch n.Kind {
	case yaml.DocumentNode:
		for _, c := range n.Content {
			w.walk(c)
		}
	case yaml.AliasNode:
		w.f.Anchor = true
	case yaml.SequenceNode:
		w.node(n)
		w.sequence(n)
	case yaml.MappingNode:
		w.node(n)
		w.mapping(n)
	default:
		w.node(n)
	}
}

// node finds the forms of the node n itself: an anchor, a tag, for a
// mapping or a sequence a flow collection with a # (tokenEndProblem), and
// for a scalar a quote form (quoted), a block scalar header with a #
// directly after it (blockHeaderProblem) and a non-finite value.
func (w *formWalk) node(n *yaml.Node) {
	if n.Anchor != "" {
		w.f.Anchor = true
	}
	if n.Style&yaml.TaggedStyle != 0 || nonSpecificTag(n, w.lines, w.owners) {
		w.f.Tag = true
	}
	if n.Kind != yaml.ScalarNode {
		if tokenEndProblem(w.lines, srcPos{n.Line, n.Column}, "[{") {
			w.f.Unreadable = true
		}
		return
	}
	if w.quoted(n) || blockHeaderProblem(w.lines, n) {
		w.f.Unreadable = true
	}
	if n.Style == 0 && nonFiniteRE.MatchString(n.Value) {
		w.f.NonFinite = true
	}
}

// quoted reports a quoted scalar n with a form of Unreadable: in double
// quotes an escape that is not in DoubleQuotedEscapes (badEscape), and in
// both quotes a # directly after the end quote (tokenEndProblem).
func (w *formWalk) quoted(n *yaml.Node) bool {
	if n.Kind != yaml.ScalarNode || n.Style&(yaml.DoubleQuotedStyle|yaml.SingleQuotedStyle) == 0 {
		return false
	}
	at := srcPos{n.Line, n.Column}
	if n.Style&yaml.DoubleQuotedStyle != 0 && badEscape(w.lines, at) {
		return true
	}
	return tokenEndProblem(w.lines, at, `"'`)
}

// blockHeaderProblem reports a literal or folded scalar n whose header has
// a # directly after it: the indicator | or >, then at most two indicators
// of indentation (1 to 9) and chomping (+ or -), then the #. yaml.v3 reads
// `k: |# c` as a header and a comment, and the pinned yq cannot read it
// ("found a comment without preceding whitespace"; bash: the kind b of
// addons::_position_problem). The position of the node is the indicator,
// or a property before it (tokenAt).
func blockHeaderProblem(lines [][]rune, n *yaml.Node) bool {
	if n.Kind != yaml.ScalarNode || n.Style&(yaml.LiteralStyle|yaml.FoldedStyle) == 0 {
		return false
	}
	t, ok := tokenAt(lines, srcPos{n.Line, n.Column})
	if !ok {
		return false
	}
	if r := charAt(lines, t); r != '|' && r != '>' {
		return false
	}
	line := lines[t.line-1]
	c := t.col
	for k := 0; k < 2 && c < len(line) && strings.ContainsRune("123456789+-", line[c]); k++ {
		c++
	}
	return c < len(line) && line[c] == '#'
}

// sequence walks each item of the sequence n. In a flow sequence, an item
// that ends with a colon (colonEnd), or that starts with ? or : or follows
// a ? (indicatorProblem), is FormUnreadable.
func (w *formWalk) sequence(n *yaml.Node) {
	flow := n.Style&yaml.FlowStyle != 0
	for _, c := range n.Content {
		if flow && (colonEnd(c) || indicatorProblem(w.lines, c, true)) {
			w.f.Unreadable = true
		}
		w.walk(c)
	}
}

// mapping finds the key forms of each key of the mapping n (key), then
// walks the last entry of each key text, its key and its value, with the
// flow forms of the value.
func (w *formWalk) mapping(n *yaml.Node) {
	flow := n.Style&yaml.FlowStyle != 0
	last := map[string]int{}
	seen := map[string]bool{}
	for i := 0; i+1 < len(n.Content); i += 2 {
		k := n.Content[i]
		last[k.Value] = i
		if flow && colonEnd(k) {
			w.f.Unreadable = true
		}
		w.key(k, seen, flow)
	}
	for i := 0; i+1 < len(n.Content); i += 2 {
		if last[n.Content[i].Value] != i {
			continue
		}
		k, v := n.Content[i], n.Content[i+1]
		if flow && (flowValueProblem(v) || indicatorProblem(w.lines, v, true)) {
			w.f.Unreadable = true
		}
		w.walk(k)
		w.walk(v)
	}
}

// key finds the forms of one key k of a mapping, flow when the mapping is a
// flow mapping. seen holds the texts of the scalar keys before k in the
// same mapping: a key twice is FormUnreadable.
func (w *formWalk) key(k *yaml.Node, seen map[string]bool, flow bool) {
	if indicatorProblem(w.lines, k, flow) {
		w.f.Unreadable = true
	}
	if k.Kind != yaml.ScalarNode {
		w.f.ComplexKey = true
		return
	}
	if w.quoted(k) {
		w.f.Unreadable = true
	}
	if k.Value == "<<" {
		w.f.MergeKey = true
	}
	if k.Style&^(yaml.SingleQuotedStyle|yaml.DoubleQuotedStyle) != 0 {
		w.f.KeyStyle = true
	}
	if k.Style == 0 && PlainKeyNotString(k.Value) {
		w.f.PlainKey = true
	}
	if seen[k.Value] {
		w.f.Unreadable = true
	}
	seen[k.Value] = true
}

// indicatorProblem reports the node n, a key of a mapping or a node of a
// flow collection (flow), that an indicator ? or : starts or that follows
// the indicator ? (bash: the kinds k and f of addons::_position_problem):
//
//   - in a flow collection, the first token of n (tokenAt) is ? or :. The
//     pinned yq reads {?a: b}, [?a] and [:x] as plain scalars that start
//     with ? or :. yaml.v3 and the yaml.v2 of Helm read the ? and the :
//     there as indicators: an explicit key, or a value without a key, which
//     they cannot read;
//   - the last character before n that is not a blank is ?: n is the key
//     after an explicit key indicator (yaml.v3 reads the key a of {?a: b}
//     after the ?). The check looks back on the line of n, and for a node
//     of a flow collection also on the lines before it, each without its
//     comment (charBefore): so it finds the ? of {? # c, then the key on
//     the next line. An explicit key at the start of a line is a form of
//     the text (ExplicitKeyLinePattern).
func indicatorProblem(lines [][]rune, n *yaml.Node, flow bool) bool {
	if n == nil || n.Line < 1 {
		return false
	}
	at := srcPos{n.Line, n.Column}
	if flow {
		if t, ok := tokenAt(lines, at); ok {
			if c := charAt(lines, t); c == '?' || c == ':' {
				return true
			}
		}
	}
	return charBefore(lines, at, flow) == '?'
}

// charBefore returns the last character before p that is not a blank, on
// the line of p, or 0. With cross, it also looks at the lines before p: it
// removes the comment of each line (dropComment), skips each line that then
// holds only blanks, and returns the last character that is not a blank of
// the line before.
func charBefore(lines [][]rune, p srcPos, cross bool) rune {
	if p.line < 1 || p.line > len(lines) {
		return 0
	}
	l := lines[p.line-1]
	for c := min(p.col-1, len(l)) - 1; c >= 0; c-- {
		if l[c] != ' ' && l[c] != '\t' {
			return l[c]
		}
	}
	if !cross {
		return 0
	}
	for i := p.line - 2; i >= 0; i-- {
		s := strings.TrimRight(dropComment(string(lines[i])), " \t")
		if strings.TrimLeft(s, " \t") == "" {
			continue
		}
		r := []rune(s)
		return r[len(r)-1]
	}
	return 0
}

// dropComment returns s up to its first # at the start or after a blank:
// the start of a comment (bash: the ${_s%%[ \t]#*} of
// addons::_char_before). A # after a blank in a quoted scalar also counts,
// so a ? before it can refuse a file that the readers agree on. Each # in
// a flow collection refuses the file anyway (tokenEndProblem).
func dropComment(s string) string {
	for i := 0; i < len(s); i++ {
		if s[i] == '#' && (i == 0 || s[i-1] == ' ' || s[i-1] == '\t') {
			return s[:i]
		}
	}
	return s
}

// colonEnd reports a plain scalar that ends with a colon (bash: the ":$" of
// test(":$|[?]") in addons::_form_problem). The "[?]" of that test needs no
// Go twin: yaml.v3 ends a plain scalar at a ? in a flow collection, so
// ParseDocs cannot read such a file. In a flow collection, a colon before ",",
// "]", "}", "[" or "{" ends a plain scalar for the pinned yq, and yaml.v3
// and the yaml.v2 of Helm keep it in the scalar.
func colonEnd(n *yaml.Node) bool {
	return n.Kind == yaml.ScalarNode && n.Style == 0 && strings.HasSuffix(n.Value, ":")
}

// flowValueProblem reports the value v of a flow mapping that the readers
// read in other ways: a plain value that ends with a colon (colonEnd), or a
// null ({a: }, {a: ~}). A value that starts directly after the colon of a
// plain key ({a:[b]}) needs no check here: yaml.v3 cannot read such a file
// (FormUnreadable), and the pinned yq does not read a key and a value there
// (bash: another count of the query of addons::_form_problem).
func flowValueProblem(v *yaml.Node) bool {
	if colonEnd(v) {
		return true
	}
	return v.Kind == yaml.ScalarNode && v.ShortTag() == "!!null"
}

// tokenAt returns the position of the first token at or after p: it skips
// blanks, comments, line ends and the properties of a node (a tag such as
// !x or an anchor such as &a, each up to the next blank), as the scanner
// does between the start of a node and its value (bash: the same steps in
// addons::_token_at). ok is false at the end of the lines.
func tokenAt(lines [][]rune, p srcPos) (srcPos, bool) {
	if p.line < 1 || p.col < 1 {
		return srcPos{}, false
	}
	l, c := p.line-1, p.col-1
	for l < len(lines) {
		line := lines[l]
		if c >= len(line) {
			l++
			c = 0
			continue
		}
		switch line[c] {
		case ' ', '\t':
			c++
		case '#':
			c = len(line)
		case '!', '&':
			for c < len(line) && line[c] != ' ' && line[c] != '\t' {
				c++
			}
		default:
			return srcPos{l + 1, c + 1}, true
		}
	}
	return srcPos{}, false
}

// badEscape reports a double-quoted scalar at p (its first token, tokenAt)
// with a backslash that is not followed by a character of
// DoubleQuotedEscapes (a backslash at the end of a line too), or with no
// end quote (bash: addons::_dq_bad). It reports nothing when the token at
// p is not a double quote.
func badEscape(lines [][]rune, p srcPos) bool {
	t, ok := tokenAt(lines, p)
	if !ok || charAt(lines, t) != '"' {
		return false
	}
	l, c := t.line-1, t.col
	for l < len(lines) {
		line := lines[l]
		if c >= len(line) {
			l++
			c = 0
			continue
		}
		switch line[c] {
		case '"':
			return false
		case '\\':
			if c+1 >= len(line) || !strings.ContainsRune(DoubleQuotedEscapes, line[c+1]) {
				return true
			}
			c += 2
		default:
			c++
		}
	}
	return true
}

// tokenEndProblem reports the node at p whose first token (tokenAt) starts
// with a character of open (`"'` for a quoted scalar, "[{" for a flow
// collection) and has no end, holds a # in a flow collection, or has a #
// directly after its end (tokenEnd; bash: the kinds d and c of
// addons::_position_problem). yaml.v3 reads "x"# c as "x" and a comment,
// and the pinned yq cannot read it. A quoted # in a flow collection can
// hide an explicit key from indicatorProblem (charBefore drops it as a
// comment), so each # there is FormUnreadable.
func tokenEndProblem(lines [][]rune, p srcPos, open string) bool {
	t, ok := tokenAt(lines, p)
	if !ok || !strings.ContainsRune(open, charAt(lines, t)) {
		return false
	}
	end, ok := tokenEnd(lines, t)
	return !ok || charAt(lines, end) == '#'
}

// tokenEnd returns the position after the end of the quoted scalar (" or
// ') or the flow collection ([ or {) whose first character is at p (bash:
// addons::_token_end). ok is false when the token has no end, or when a
// flow collection holds a #, also in a quoted scalar. In a flow
// collection, a quote starts a quoted scalar only as the first character
// of a node: after [, {, a comma, : or ?, with blanks and line ends
// between. A bracket in a quoted scalar does not count. In double quotes a
// backslash escapes the next character, and in single quotes a quote
// written twice is one quote.
func tokenEnd(lines [][]rune, p srcPos) (srcPos, bool) {
	if p.line < 1 || p.col < 1 {
		return srcPos{}, false
	}
	depth := 0
	var quote, prev rune
	for l, c := p.line-1, p.col-1; l < len(lines); l, c = l+1, 0 {
		line := lines[l]
		for c < len(line) {
			r := line[c]
			c++
			if quote != 0 {
				switch {
				case r == '#':
					if depth > 0 {
						return srcPos{}, false
					}
				case r == '\\' && quote == '"':
					c++
				case r == '\'' && quote == '\'' && c < len(line) && line[c] == '\'':
					c++
				case r == quote:
					quote, prev = 0, r
					if depth == 0 {
						return srcPos{l + 1, c + 1}, true
					}
				}
				continue
			}
			switch r {
			case '#':
				return srcPos{}, false
			case '[', '{':
				depth++
			case ']', '}':
				depth--
				if depth == 0 {
					return srcPos{l + 1, c + 1}, true
				}
			case '"', '\'':
				if prev == 0 || strings.ContainsRune("[{,:?", prev) {
					quote = r
					continue
				}
			case ' ', '\t':
				continue
			}
			prev = r
		}
	}
	return srcPos{}, false
}

// srcPos is the position of a node in its source: yaml.v3's Node.Line and
// Node.Column, both from 1. The column counts characters, not bytes.
type srcPos struct{ line, col int }

// startOwners maps the start position of each node under roots to the node
// that owns a tag property there: the last node in parse order that starts
// there. Two nodes start at one position in two cases. A block mapping
// starts where its first key starts, also at the tag or the anchor of that
// key (libyaml saves the simple key at its first property), and the
// property is the key's. An empty scalar without properties can start at
// the next token (libyaml's process_empty_scalar), and a property there is
// the next node's. In both cases the owner comes later in parse order.
func startOwners(roots []*yaml.Node) map[srcPos]*yaml.Node {
	owners := map[srcPos]*yaml.Node{}
	var visit func(n *yaml.Node)
	visit = func(n *yaml.Node) {
		if n == nil {
			return
		}
		if n.Kind != yaml.DocumentNode && n.Kind != yaml.AliasNode && n.Line > 0 {
			owners[srcPos{n.Line, n.Column}] = n
		}
		for _, c := range n.Content {
			visit(c)
		}
	}
	for _, r := range roots {
		visit(r)
	}
	return owners
}

// nonSpecificTag reports whether n has the non-specific tag ! in the source
// lines. yaml.v3 starts a node at its first property: the tag, or the
// anchor when the anchor comes first (parserc.go, yaml_parser_parse_node).
// So n has the tag ! when the node owns its start (startOwners) and the
// character there is a !, or an & whose anchor name is followed by a !
// that no other node starts at. A node that lo makes (Line 0) has no tag.
//
// Each other tag also starts with a !, so the check of the source alone
// also finds !!str or !x. yaml.v3 marks such a node with
// yaml.TaggedStyle, and FormsOf finds it through that mark. Thus a node
// with TaggedStyle does not have the tag ! here: each of the two checks of
// FormsOf finds its own tags, and a test of one check does not pass through
// the other.
func nonSpecificTag(n *yaml.Node, lines [][]rune, owners map[srcPos]*yaml.Node) bool {
	if n.Kind == yaml.DocumentNode || n.Kind == yaml.AliasNode || n.Style&yaml.TaggedStyle != 0 {
		return false
	}
	at := srcPos{n.Line, n.Column}
	if owners[at] != n {
		return false
	}
	switch charAt(lines, at) {
	case '!':
		return true
	case '&':
		if n.Anchor == "" {
			return false
		}
		next := afterAnchor(lines, at)
		if _, other := owners[next]; other {
			return false
		}
		return charAt(lines, next) == '!'
	}
	return false
}

// HasNonSpecificTag reports whether the node n of the document doc, which
// yaml.v3 parsed from src, has the non-specific tag ! (nonSpecificTag).
// yaml.v3 gives such a node the tag that it resolves (`! lo` is !!str), and
// yq keeps the tag "!". The owners of the start positions come from the
// whole document, so an empty scalar that starts at the tag of the next
// node does not own that tag.
func HasNonSpecificTag(src []byte, doc, n *yaml.Node) bool {
	return n != nil && nonSpecificTag(n, sourceLines(src), startOwners([]*yaml.Node{doc}))
}

// MarkNonSpecificTags gives each scalar under root that has the
// non-specific tag ! in src (nonSpecificTag) the tag "!", as yq keeps it.
// yaml.v3 parsed root from src, and it gives such a scalar the tag that it
// resolves (`! 5` is !!int). go.yaml.in/yaml/v2, which Tilt reads
// services.yaml with, reads it as a string. A key and an item of a list
// get the mark too. A map and a list keep their tag, and the walk does not
// follow an alias: it marks the scalar at its anchor.
func MarkNonSpecificTags(src []byte, root *yaml.Node) {
	if root == nil {
		return
	}
	lines, owners := sourceLines(src), startOwners([]*yaml.Node{root})
	var walk func(n *yaml.Node)
	walk = func(n *yaml.Node) {
		if n.Kind == yaml.ScalarNode && nonSpecificTag(n, lines, owners) {
			n.Tag = "!"
		}
		for _, c := range n.Content {
			walk(c)
		}
	}
	walk(root)
}

// charAt returns the character at p, or 0 when p is outside lines.
func charAt(lines [][]rune, p srcPos) rune {
	if p.line < 1 || p.line > len(lines) {
		return 0
	}
	l := lines[p.line-1]
	if p.col < 1 || p.col > len(l) {
		return 0
	}
	return l[p.col-1]
}

// afterAnchor returns the position of the first token after the anchor
// (&name) at p: it skips the name, then blanks, line breaks and comments,
// as the libyaml scanner does between two tokens.
func afterAnchor(lines [][]rune, p srcPos) srcPos {
	l := lines[p.line-1]
	c := p.col // the character after the &, as an index from 0
	for c < len(l) && isAnchorChar(l[c]) {
		c++
	}
	line := p.line
	for line <= len(lines) {
		l = lines[line-1]
		for c < len(l) && (l[c] == ' ' || l[c] == '\t' || l[c] == '\uFEFF') {
			c++
		}
		if c < len(l) && l[c] != '#' {
			return srcPos{line, c + 1}
		}
		line++
		c = 0
	}
	return srcPos{}
}

// isAnchorChar reports a character of an anchor name, as yaml.v3 scans it
// (scannerc.go, yaml_parser_scan_anchor with is_alpha): a letter or a digit
// of ASCII, _ or -.
func isAnchorChar(r rune) bool {
	return r >= '0' && r <= '9' || r >= 'A' && r <= 'Z' || r >= 'a' && r <= 'z' || r == '_' || r == '-'
}

// sourceLines splits src into lines of characters as the libyaml scanner of
// yaml.v3 counts them: a UTF-8 byte order mark at the start is not a
// character, UTF-16 with a byte order mark is decoded, and CR LF, CR, LF,
// NEL (U+0085), LS (U+2028) and PS (U+2029) each end a line.
func sourceLines(src []byte) [][]rune {
	var text []rune
	switch {
	case bytes.HasPrefix(src, []byte{0xFF, 0xFE}):
		text = utf16Runes(src[2:], false)
	case bytes.HasPrefix(src, []byte{0xFE, 0xFF}):
		text = utf16Runes(src[2:], true)
	default:
		text = []rune(string(bytes.TrimPrefix(src, []byte{0xEF, 0xBB, 0xBF})))
	}
	var lines [][]rune
	start := 0
	for i := 0; i < len(text); i++ {
		switch text[i] {
		case '\r':
			lines = append(lines, text[start:i])
			if i+1 < len(text) && text[i+1] == '\n' {
				i++
			}
			start = i + 1
		case '\n', '\u0085', '\u2028', '\u2029':
			lines = append(lines, text[start:i])
			start = i + 1
		}
	}
	return append(lines, text[start:])
}

// utf16Runes decodes UTF-16 (big endian when be) without a byte order mark.
func utf16Runes(b []byte, be bool) []rune {
	units := make([]uint16, 0, len(b)/2)
	for i := 0; i+1 < len(b); i += 2 {
		if be {
			units = append(units, uint16(b[i])<<8|uint16(b[i+1]))
		} else {
			units = append(units, uint16(b[i+1])<<8|uint16(b[i]))
		}
	}
	return utf16.Decode(units)
}
