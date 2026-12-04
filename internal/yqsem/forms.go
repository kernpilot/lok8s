package yqsem

// forms.go: the YAML forms that lo does not stack (bash: addons::_forms and
// addons::_form_problem in libs/addons). lo refuses them in each file that
// it merges, and `lo audit` reports unknown for them, in Go and in bash
// with the same result. So the walk is the walk of the pinned yq's `...`,
// and each form has one text.

import (
	"bytes"
	"errors"
	"io"
	"os"
	"unicode/utf16"

	"gopkg.in/yaml.v3"
)

// The text of each form, as the errors of lo and the findings of lo audit
// name it (bash: the same texts in addons::_form_problem).
const (
	FormTag         = "a YAML tag"
	FormKeyAlias    = "an alias or an anchor on a mapping key"
	FormComplexKey  = "a mapping key that is not a scalar"
	FormRepeatedKey = "a key twice in one mapping"
	FormAnchor      = "a YAML anchor, alias or merge key"
)

// Forms is what FormsOf finds. Each field is one form.
type Forms struct {
	// Tag is a node with an explicit YAML tag: a tag that the file gives,
	// the non-specific tag ! included. A tag that YAML resolves is not one:
	// a plain 1 is !!int, a plain << is !!merge.
	Tag bool
	// KeyAlias is a mapping key that is an alias (*k) or that has an
	// anchor (&k).
	KeyAlias bool
	// ComplexKey is a mapping key that is not a scalar (? [a] or ? {a: 1},
	// or an alias).
	ComplexKey bool
	// RepeatedKey is a mapping with two scalar keys of the same text ("a"
	// and a, 1 and "1").
	RepeatedKey bool
	// Anchor is an anchor, an alias or a merge key (<<) on any node.
	Anchor bool
}

// Problem returns the first form of f that lo does not stack in a values
// file, or "": a YAML tag, an alias or an anchor on a key, a key that is
// not a scalar, a key twice in one mapping. Helm reads such a file in
// another way than lo's merge and lo audit: it decodes a !!binary value, it
// reads ! 12 as a string where yaml.v3 reads a number, and it keeps the last
// of two equal keys where lo's merge can combine them. An anchor, an alias
// and a merge key on a value are no problem in a values file: lo stacks
// them as before.
func (f Forms) Problem() string {
	switch {
	case f.Tag:
		return FormTag
	case f.KeyAlias:
		return FormKeyAlias
	case f.ComplexKey:
		return FormComplexKey
	case f.RepeatedKey:
		return FormRepeatedKey
	}
	return ""
}

// StrictProblem is Problem for a file that lo stacks without anchors,
// aliases and merge keys (chart.yaml, and the cilium entry of
// spec.bootstrap that lo audit reads): such a form comes first.
func (f Forms) StrictProblem() string {
	if f.Anchor {
		return FormAnchor
	}
	return f.Problem()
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

// FileForms reads the YAML file at path and returns its forms (FormsOf over
// each document). The error is the read error or the first parse error.
func FileForms(path string) (Forms, error) {
	src, err := os.ReadFile(path)
	if err != nil {
		return Forms{}, err
	}
	docs, err := ParseDocs(src)
	if err != nil {
		return Forms{}, err
	}
	return FormsOf(src, docs), nil
}

// FormsOf returns the forms of roots, which yaml.v3 parsed from src: whole
// documents, or nodes of a document (the cilium entry of spec.bootstrap).
//
// The walk is the walk of the pinned yq's `...` (bash: addons::_forms): it
// starts at each root, it looks at each key and each value, also inside a
// key, and it does not follow an alias. Of the entries of a mapping whose
// keys have the same text, it walks the last entry only, its key and its
// value: yq keeps that one, and a key that is not a scalar has the text ""
// there. The key forms (KeyAlias, ComplexKey, RepeatedKey) look at each key
// of each mapping that the walk reaches, as yq's `keys` does. So Go and
// bash find the same forms also in a file with a key twice.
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
		if n.Anchor != "" || n.Tag == "!!merge" {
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
				if k.Kind == yaml.AliasNode || k.Anchor != "" {
					f.KeyAlias = true
				}
				if k.Kind != yaml.ScalarNode {
					f.ComplexKey = true
					continue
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
