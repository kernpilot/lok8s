package yqsem

// forms.go: the allow-list of the YAML forms that lo stacks (bash:
// addons::_form_problem in libs/addons). Three readers read a values file:
// yq (the bash twin), yaml.v3 (Go) and the yaml.v2 of Helm (khelm). A file
// that lo stacks or reads for the stack may hold only the forms on which
// the three agree: one document, mappings, sequences and scalars, and keys
// that are plain or quoted scalars that each reader reads as the same
// string. lo refuses each other form before it writes a file, and `lo
// audit` reports unknown for it. Go and bash find the same forms, and each
// form has one text.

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
	FormAnchor      = "a YAML anchor or alias"
	FormUnreadable  = "YAML that lo cannot read"
	FormDocuments   = "more than one YAML document"
	FormTag         = "a YAML tag"
	FormMergeKey    = "a merge key (<<)"
	FormComplexKey  = "a mapping key that is not a scalar"
	FormKeyStyle    = "a mapping key that is not plain or quoted"
	FormPlainKey    = "a plain mapping key that YAML can read as a number, a bool, a null or a date"
	FormRepeatedKey = "a key twice in one mapping"
	FormRoot        = "a document that is not a mapping"
)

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
	// Anchor is an anchor (&a) or an alias (*a) on any node, a key or a
	// value. Check also sets it for a parse error that an anchor or an
	// alias causes (anchorError).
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
	// RepeatedKey is a mapping with two scalar keys of the same text ("a"
	// and a). After PlainKey, the text of a key is the string that each
	// reader reads, so this compares what the readers read, not the
	// spelling: "\x41" and A are the same key.
	RepeatedKey bool
	// Root is a document that is not a mapping and not null (a list or a
	// scalar): lo's merge cannot take it. Check sets it, FormsOf does not.
	Root bool
}

// Problem returns the text of the first form of f, or "". The order is the
// order of the bash twin, and Check puts a parse error after Anchor.
func (f Forms) Problem() string {
	switch {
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
	case f.RepeatedKey:
		return FormRepeatedKey
	case f.Root:
		return FormRoot
	}
	return ""
}

// Check returns the text of the first form of the YAML file src that lo
// does not stack, or "" (bash: addons::_form_problem <file>). In this
// order:
//
//  1. a parse error: FormAnchor when an anchor or an alias causes it
//     (anchorError), else FormUnreadable. The pinned yq reads an anchor
//     name with a dot in it (&a.b), and yaml.v3 and Helm's yaml.v2 do not:
//     both implementations name it as an anchor;
//  2. the forms of Forms.Problem, over each document.
func Check(src []byte) string {
	docs, err := ParseDocs(src)
	if err != nil {
		if anchorError(err) {
			return FormAnchor
		}
		return FormUnreadable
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

// BootstrapProblem returns the text of the first form under spec.bootstrap
// of the spec file src that is not on the allow-list (Forms.Problem), or ""
// (bash: addons::_form_problem <spec> .spec.bootstrap). The entries of
// spec.bootstrap give the inline values of the render, and the two
// implementations give them to the render as compact JSON, which keeps no
// anchor and no tag: lo checks the entries as the spec file writes them.
// It looks at spec.bootstrap of each document. It does not look at the
// count of documents and at the type of a document, and it returns "" for
// a file that does not parse: the resolve of the entries reads the file.
func BootstrapProblem(src []byte) string {
	docs, err := ParseDocs(src)
	if err != nil {
		return ""
	}
	var roots []*yaml.Node
	for _, d := range docs {
		if n := mapValue(Lookup(d, "spec"), "bootstrap"); n != nil {
			roots = append(roots, n)
		}
	}
	return FormsOf(src, roots).Problem()
}

// mapValue returns the value node of the first key key of the mapping n,
// as the file writes it (an alias stays an alias), or nil.
func mapValue(n *yaml.Node, key string) *yaml.Node {
	if n == nil || n.Kind != yaml.MappingNode {
		return nil
	}
	for i := 0; i+1 < len(n.Content); i += 2 {
		if k := Deref(n.Content[i]); k != nil && k.Value == key {
			return n.Content[i+1]
		}
	}
	return nil
}

// anchorError reports a parse error that an anchor or an alias causes (bash:
// the same two texts of yq in addons::_form_problem): the scan of an anchor
// or alias name (yaml.v3 scannerc.go, yaml_parser_scan_anchor, the only
// place of this text), or an alias to an anchor that the file does not
// have (decode.go, parser.alias).
func anchorError(err error) bool {
	s := err.Error()
	return strings.Contains(s, "did not find expected alphabetic or numeric character") ||
		strings.Contains(s, "unknown anchor '")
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
// there. The key forms (MergeKey, ComplexKey, KeyStyle, PlainKey,
// RepeatedKey) look at each key of each mapping that the walk reaches, as
// yq's `keys` does. So Go and bash find the same forms also in a file with
// a key twice.
//
// yaml.v3 marks each explicit tag with yaml.TaggedStyle, except the
// non-specific tag ! (decode.go, parser.node: `tag != "" && tag != "!"`):
// it gives `! 12` the tag !!int of a plain 12, so no field of the node
// shows the !. yq keeps it as the tag "!". FormsOf finds it in src at the
// position where yaml.v3 starts the node (nonSpecificTag).
func FormsOf(src []byte, roots []*yaml.Node) Forms {
	lines := sourceLines(src)
	owners := startOwners(roots)
	var f Forms
	var walk func(n *yaml.Node)
	walk = func(n *yaml.Node) {
		if n == nil {
			return
		}
		switch n.Kind {
		case yaml.DocumentNode:
			for _, c := range n.Content {
				walk(c)
			}
			return
		case yaml.AliasNode:
			f.Anchor = true
			return
		}
		if n.Anchor != "" {
			f.Anchor = true
		}
		if n.Style&yaml.TaggedStyle != 0 || nonSpecificTag(n, lines, owners) {
			f.Tag = true
		}
		switch n.Kind {
		case yaml.SequenceNode:
			for _, c := range n.Content {
				walk(c)
			}
		case yaml.MappingNode:
			last := map[string]int{}
			scalars := map[string]bool{}
			for i := 0; i+1 < len(n.Content); i += 2 {
				k := n.Content[i]
				last[k.Value] = i
				if k.Kind != yaml.ScalarNode {
					f.ComplexKey = true
					continue
				}
				if k.Value == "<<" {
					f.MergeKey = true
				}
				if k.Style&^(yaml.SingleQuotedStyle|yaml.DoubleQuotedStyle) != 0 {
					f.KeyStyle = true
				}
				if k.Style == 0 && PlainKeyNotString(k.Value) {
					f.PlainKey = true
				}
				if scalars[k.Value] {
					f.RepeatedKey = true
				}
				scalars[k.Value] = true
			}
			for i := 0; i+1 < len(n.Content); i += 2 {
				if last[n.Content[i].Value] == i {
					walk(n.Content[i])
					walk(n.Content[i+1])
				}
			}
		}
	}
	for _, r := range roots {
		walk(r)
	}
	return f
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
