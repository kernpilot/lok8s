// Package yqsem is the ONE yq-semantics reader over yaml.v3 nodes. The bash
// implementation reads every spec field through `yq -r '<path> // <def>'`,
// `yq -r '<path>'`, `| tostring`, `keys`, `.[]` … and the ports must yield the
// same bytes. Every package used to carry its own copy of the same walker;
// this leaf package holds the core (load, dereference, path lookup, scalar
// rendering, the `//` alternative) so the coercions live — and are pinned —
// in one place.
//
// The alternative operator comes in THREE flavours because the ports do not
// agree, and each call site is parity-pinned to the one it had:
//
//   - Or is yq's `//`: null AND boolean false fall through to the
//     default. A boolean false is each !!bool whose text is not y, yes,
//     on or true in any case (IsFalse): false, False, FALSE, and a tagged
//     `!!bool no` or `!!bool fAlSe`.
//   - OrNull fires on null only; a false passes through as its text.
//   - OrLiteralFalse fires on null and the lowercase `false` bool only
//     (False/FALSE pass through). A port quirk that predates this package;
//     callers keep it so their output stays byte-identical. It differs from
//     Or for each boolean false that is not the lowercase `false`.
//
// Non-scalar nodes (a map where a string belongs) yield the default in all
// three — yq would render the whole subtree as YAML, which no caller
// survives; the sites that print such a rendering (audit) do it themselves.
package yqsem

import (
	"os"
	"slices"
	"strings"

	"gopkg.in/yaml.v3"
)

// Deref unwraps document and alias nodes to the underlying value node. A
// document without content dereferences to nil.
func Deref(n *yaml.Node) *yaml.Node {
	for n != nil && (n.Kind == yaml.DocumentNode || n.Kind == yaml.AliasNode) {
		if n.Kind == yaml.DocumentNode {
			if len(n.Content) == 0 {
				return nil
			}
			n = n.Content[0]
			continue
		}
		n = n.Alias
	}
	return n
}

// YAML11Bool reports a plain scalar text that YAML 1.1 reads as a bool and
// YAML 1.2 (yaml.v3, yq) reads as a string. Helm reads its values with YAML
// 1.1 (sigs.k8s.io/yaml), so a plain `on` is true there and a quoted "on" is
// a string (bash: the same list in bootstrap::_block_yaml and
// _ADDONS_CANON in libs/addons).
func YAML11Bool(s string) bool {
	switch s {
	case "y", "Y", "yes", "Yes", "YES", "n", "N", "no", "No", "NO",
		"on", "On", "ON", "off", "Off", "OFF":
		return true
	}
	return false
}

// MapGet returns the (dereferenced) value for key in a mapping node, or nil
// when the key is absent or n is not a mapping. It matches a key as a yq
// path read (.key) does (MapValue): the last entry of the name counts.
func MapGet(n *yaml.Node, key string) *yaml.Node {
	return Deref(MapValue(n, key))
}

// MapValue returns the value node of the last entry of key in the mapping
// n (n dereferenced), as the file writes it: an alias stays an alias. Nil
// when the key is absent or n is not a mapping. yq names a key by the text
// of its node as it is, the Value of a yaml.v3 node (the yq operator alias
// gives the same text):
//
//   - a scalar by its text after the quotes and escapes: a, 'a', "a" and
//     !!str a are one name, and so are 1 and "1", true and "true", "a\x62"
//     and ab. ~ and null are two names, and so are 1 and 01;
//   - an alias by its own name: *m is the key m, whatever m names;
//   - a mapping or a list as a key by the empty name, as the key "".
//
// With a key name twice in one mapping (YAML forbids it, yq and yaml.v3
// read it), a yq path read and `...` give the last entry of the name and
// skip the earlier ones; keys and to_entries list each entry.
func MapValue(n *yaml.Node, key string) *yaml.Node {
	n = Deref(n)
	if n == nil || n.Kind != yaml.MappingNode {
		return nil
	}
	var v *yaml.Node
	for i := 0; i+1 < len(n.Content); i += 2 {
		if n.Content[i].Value == key {
			v = n.Content[i+1]
		}
	}
	return v
}

// HasRepeatedKey reports a key name twice in one mapping (MapValue) under n:
// n and each node in it, the keys too, without following an alias. yq
// visits only the last entry of such a name in `...`, so a search of the
// anchors with `...` (bash: DOMAIN_YQ_DEREF) does not find an anchor in an
// earlier entry. If some mapping under n has a key name twice, then a
// mapping that `...` visits has one too (the outermost one), so the bash
// twin DOMAIN_YQ_REPEATED gives the same answer.
func HasRepeatedKey(n *yaml.Node) bool {
	if n == nil {
		return false
	}
	if n.Kind == yaml.MappingNode {
		seen := make(map[string]bool, len(n.Content)/2)
		for i := 0; i+1 < len(n.Content); i += 2 {
			if seen[n.Content[i].Value] {
				return true
			}
			seen[n.Content[i].Value] = true
		}
	}
	return slices.ContainsFunc(n.Content, HasRepeatedKey)
}

// Lookup walks a mapping path from n; nil as soon as one hop is missing or
// not a mapping (yq: `.a.b.c` on a missing key reads null).
func Lookup(n *yaml.Node, path ...string) *yaml.Node {
	n = Deref(n)
	for _, key := range path {
		n = MapGet(n, key)
		if n == nil {
			return nil
		}
	}
	return n
}

// LookupMerged is Lookup through MapGetMerged (merge.go): yq's `.a.b.c`
// with --yaml-fix-merge-anchor-to-spec on a spec with merge keys. Nil when a
// key on the path is missing; MapGetMerged's error (a merge cycle, a merge
// key that names no map) when the walk meets one.
func LookupMerged(n *yaml.Node, path ...string) (*yaml.Node, error) {
	n = Deref(n)
	for _, key := range path {
		v, found, err := MapGetMerged(n, key)
		if err != nil {
			return nil, err
		}
		if !found {
			return nil, nil
		}
		n = v
	}
	return n, nil
}

// HasKey reports whether the mapping node carries key (yq: `has("k")`),
// with the key names of MapValue: an alias key has its own name.
func HasKey(n *yaml.Node, key string) bool {
	n = Deref(n)
	if n == nil || n.Kind != yaml.MappingNode {
		return false
	}
	for i := 0; i+1 < len(n.Content); i += 2 {
		if n.Content[i].Value == key {
			return true
		}
	}
	return false
}

// MapKeys returns a mapping's keys in document order (yq `keys` preserves
// it); ok=false when n is not a mapping (yq errors there).
func MapKeys(n *yaml.Node) ([]string, bool) {
	n = Deref(n)
	if n == nil || n.Kind != yaml.MappingNode {
		return nil, false
	}
	keys := make([]string, 0, len(n.Content)/2)
	for i := 0; i+1 < len(n.Content); i += 2 {
		keys = append(keys, n.Content[i].Value)
	}
	return keys, true
}

// SeqItems returns a sequence's (dereferenced) elements, nil when n is not a
// sequence (yq `.[]` on anything else errors; `| length // 0` reads 0).
func SeqItems(n *yaml.Node) []*yaml.Node {
	n = Deref(n)
	if n == nil || n.Kind != yaml.SequenceNode {
		return nil
	}
	items := make([]*yaml.Node, 0, len(n.Content))
	for _, c := range n.Content {
		items = append(items, Deref(c))
	}
	return items
}

// IsNull reports a missing node or a YAML null (`~`, `null`, an empty value).
func IsNull(n *yaml.Node) bool {
	n = Deref(n)
	return n == nil || n.Tag == "!!null"
}

// IsFalse reports a node that yq's `//` takes as false: a scalar !!bool
// whose text is not y, yes, on or true in any case. So false, False, FALSE
// and a tagged `!!bool no`, `!!bool fAlSe` or `!!bool 0` are false, and
// `!!bool yes` or `!!bool TRUE` is not. A quoted "false" and an untagged
// no or fAlSe are strings, and are NOT false. A map or a list with the tag
// !!bool is NOT false: yq passes it (yq v4.54.3).
func IsFalse(n *yaml.Node) bool {
	n = Deref(n)
	if n == nil || n.Kind != yaml.ScalarNode || n.Tag != "!!bool" {
		return false
	}
	for _, t := range []string{"y", "yes", "on", "true"} {
		if strings.EqualFold(n.Value, t) {
			return false
		}
	}
	return true
}

// isLiteralFalse is the lowercase-only variant OrLiteralFalse is built on.
func isLiteralFalse(n *yaml.Node) bool {
	return n != nil && n.Tag == "!!bool" && n.Value == "false"
}

// Scalar returns a scalar's source text, "" for a missing or non-scalar
// node. A null scalar keeps its spelling (`~` stays "~").
func Scalar(n *yaml.Node) string {
	n = Deref(n)
	if n == nil || n.Kind != yaml.ScalarNode {
		return ""
	}
	return n.Value
}

// Raw mirrors `yq -r '<path>'` on a resolved node: the scalar's text, the
// literal word "null" for a missing or null node, "" for a non-scalar (yq
// would render the subtree; the callers route "" to their explicit-empty
// branches).
func Raw(n *yaml.Node) string {
	n = Deref(n)
	if IsNull(n) {
		return "null"
	}
	if n.Kind != yaml.ScalarNode {
		return ""
	}
	return n.Value
}

// Or mirrors `yq -r '<path> // "<def>"'`: def fires on a missing, null, or
// boolean-false node (any spelling) and on a non-scalar; every other scalar
// passes through as its source text (a float `1.30` stays "1.30").
func Or(n *yaml.Node, def string) string {
	n = Deref(n)
	if IsNull(n) || IsFalse(n) || n.Kind != yaml.ScalarNode {
		return def
	}
	return n.Value
}

// OrNull is the null-only alternative: def fires on a missing, null, or
// non-scalar node; a boolean false passes through as "false".
func OrNull(n *yaml.Node, def string) string {
	n = Deref(n)
	if IsNull(n) || n.Kind != yaml.ScalarNode {
		return def
	}
	return n.Value
}

// OrLiteralFalse is Or restricted to the lowercase `false` bool: def fires on
// a missing, null, non-scalar, or `false` node; `False`/`FALSE` pass through.
// Kept for the call sites that shipped with this coercion (see the package
// comment); new code wants Or.
func OrLiteralFalse(n *yaml.Node, def string) string {
	n = Deref(n)
	if IsNull(n) || n.Kind != yaml.ScalarNode || isLiteralFalse(n) {
		return def
	}
	return n.Value
}

// ToString mirrors yq's `| tostring`: "null" for a missing/null node, the
// scalar's text otherwise ("null" again for a non-scalar — the only reliable
// missing-vs-false distinction the env reader relies on).
func ToString(n *yaml.Node) string {
	n = Deref(n)
	if n == nil || n.Tag == "!!null" || n.Kind != yaml.ScalarNode {
		return "null"
	}
	return n.Value
}

// Present reports whether the path resolves to a node that is neither null
// nor false in the sense of `//` (IsFalse). It is not the rule of
// `yq -e '<path>'`: see ExitStatus.
func Present(n *yaml.Node) bool {
	return !IsNull(n) && !IsFalse(n)
}

// ExitStatus is `yq -e '<path>'` exiting 0 over one document: the path
// resolves, and the node at its end is not a null (in any spelling) and not
// a boolean written exactly false (also `!!bool false`). That is not the
// rule of `//` (Or, Present): False, FALSE and `!!bool no` pass. The keys
// before the last one resolve aliases and merge keys, as a yq path read
// does (LookupMerged), but yq does not resolve an alias at the end of the
// path: an alias there passes, also one of a null or of false. A merge key
// has the rule of yq --yaml-fix-merge-anchor-to-spec: a key of the map wins
// over a merged key, and the first merged map wins (yq without the flag
// takes the last entry). A merge cycle on the path fails.
func ExitStatus(n *yaml.Node, path ...string) bool {
	v := Deref(n)
	if len(path) > 0 {
		parent, err := LookupMerged(n, path[:len(path)-1]...)
		if err != nil {
			return false
		}
		if v, _, err = MapGetMergedNode(parent, path[len(path)-1]); err != nil {
			return false
		}
	}
	if v == nil {
		return false
	}
	if v.Kind == yaml.AliasNode {
		return true
	}
	return v.Tag != "!!null" && !isLiteralFalse(v)
}

// LoadNode parses a YAML file into its root node (the document wrapper —
// every reader dereferences). nil when the file is missing or unparsable;
// callers that need the distinction stat the file first, like the bash did.
func LoadNode(path string) *yaml.Node {
	return Load(path).Root
}

// Doc is one loaded YAML document together with its load state. The bash
// `$(yq … file)` collapses to the EMPTY string when yq fails (unreadable or
// unparsable file) — a distinct state from "the path is missing" (which
// reads "null") — and the Doc readers keep that split.
type Doc struct {
	Root *yaml.Node
	Err  error
}

// Load parses a YAML file. A missing or unparsable file loads as a Doc
// whose Err is set and whose readers all yield "".
func Load(path string) Doc {
	raw, err := os.ReadFile(path)
	if err != nil {
		return Doc{Err: err}
	}
	var root yaml.Node
	if err := yaml.Unmarshal(raw, &root); err != nil {
		return Doc{Err: err}
	}
	return Doc{Root: &root}
}

// OK reports whether the document loaded.
func (d Doc) OK() bool { return d.Err == nil }

// Lookup is Lookup from the document root; nil when the document did not
// load.
func (d Doc) Lookup(path ...string) *yaml.Node {
	if d.Err != nil {
		return nil
	}
	return Lookup(d.Root, path...)
}

// Raw is `yq -r '<path>'` over the document: "" when it did not load.
func (d Doc) Raw(path ...string) string {
	if d.Err != nil {
		return ""
	}
	return Raw(d.Lookup(path...))
}

// Or is `yq -r '<path> // "<def>"'` over the document: "" when it did not
// load (NOT the default — the whole yq call failed).
func (d Doc) Or(def string, path ...string) string {
	if d.Err != nil {
		return ""
	}
	return Or(d.Lookup(path...), def)
}

// OrChain is `yq -r 'A // B // "<def>"'` over scalar paths: the first path
// whose node is truthy wins; "" when the document did not load.
func (d Doc) OrChain(def string, paths ...[]string) string {
	if d.Err != nil {
		return ""
	}
	for _, p := range paths {
		n := d.Lookup(p...)
		if IsNull(n) || IsFalse(n) || n.Kind != yaml.ScalarNode {
			continue
		}
		return n.Value
	}
	return def
}

// Present is Present over the document (the `//` rule of false).
func (d Doc) Present(path ...string) bool {
	return Present(d.Lookup(path...))
}

// ExitStatus is `yq -e '<path>'` exiting 0 over the document (ExitStatus);
// false when the document did not load.
func (d Doc) ExitStatus(path ...string) bool {
	if d.Err != nil {
		return false
	}
	return ExitStatus(d.Root, path...)
}
