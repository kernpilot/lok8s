package yqsem

// yaml11merge.go: merge keys (`<<`) the way yaml.v2 decodes them, the
// decoder that Tilt reads services.yaml with (go.yaml.in/yaml/v2,
// decode.go: mapping and merge). yaml.v2 writes the keys and the merge keys
// of a mapping in file order, and each one writes over the ones before it:
// a key after `<<` wins over a merged key, and a merged key wins over a key
// before `<<`. A merge list writes its maps from the last to the first, so
// the first map wins.
//
// The bash twin reads the same values with yq path reads after
// spec::merge_order (utils/spec.sh). A yq path read without
// --yaml-fix-merge-anchor-to-spec has this order, but in a merge list the
// last map wins, so spec::merge_order first reverses each merge list.
// `explode(.)` is not this order: it drops an inline merge map and merges a
// quoted "<<".

import (
	"errors"
	"slices"

	"gopkg.in/yaml.v3"
)

// ErrMergeReads is a mapping whose merge keys cost more map reads than the
// limit of CheckYAML11Merges (MergeReads).
var ErrMergeReads = errors.New("the merge keys (<<) of a map need too many map reads")

// ErrMergeAnchor is an anchor that a merge list defines (MergeAnchorError).
var ErrMergeAnchor = errors.New("a merge list (<<: [...]) defines an anchor")

// MergeAnchorError names the first anchor that a merge list defines, in
// file order (mergeListAnchor). It matches ErrMergeAnchor.
type MergeAnchorError struct {
	Anchor string
}

func (e *MergeAnchorError) Error() string { return ErrMergeAnchor.Error() + ": &" + e.Anchor }

// Unwrap gives ErrMergeAnchor.
func (e *MergeAnchorError) Unwrap() error { return ErrMergeAnchor }

// MapGetYAML11 reads key from the mapping n in the yaml.v2 order: the last
// entry that has the key wins, where an entry is a key of n or a merge key.
// A merge key has the key when one of its maps has it, read with these same
// rules, and in a merge list the first map that has it wins. found reports
// whether the key exists at all (a null value is found). v is the value
// with its alias resolved. Each mapping is read once. A merge chain on the
// way of the read that leads back to a mapping that the read is in is
// ErrMergeCycle. A key matches by the text of its node, as in MapValue. A
// merge value that yaml.v2 refuses (CheckYAML11Merges) is read as yq reads
// it: a list up to its last item that is not a mapping, from its end
// (mergeSources), and any other value not at all.
func MapGetYAML11(n *yaml.Node, key string) (v *yaml.Node, found bool, err error) {
	v, found, err = MapValueYAML11(n, key)
	return Deref(v), found, err
}

// MapValueYAML11 is MapGetYAML11 without the resolve of an alias: v is the
// value as the file writes it, so an alias to a scalar stays an alias, as
// a yq path read gives it. lo lint names a value of services.yaml by that
// node.
func MapValueYAML11(n *yaml.Node, key string) (v *yaml.Node, found bool, err error) {
	n = Deref(n)
	if n == nil || n.Kind != yaml.MappingNode {
		return nil, false, nil
	}
	return mapGetYAML11(n, key, map[*yaml.Node]bool{}, map[*yaml.Node]mergedRead{})
}

// MapKeysYAML11 lists the keys of the mapping n as yaml.v2 decodes it: the
// keys of n and of each mapping that its merge keys name, with their own
// merge keys, each key once. A merge key is no key. ok is false when n is
// not a mapping (an alias of a mapping is one).
//
// The order is the order of the bash twin: spec::merge_keys lists the keys
// with yq (`[.[] | key]`) on the copy of spec::merge_order, where each merge
// list is reversed. So the entries of a mapping come in file order, a merge
// key gives the keys of its mappings at its place, from the last mapping of
// a merge list to the first, and a key that came before is not listed
// again. A key is named as MapKeys names it. Each mapping is read once. A
// merge chain that leads back to a mapping on the way is ErrMergeCycle. A
// reader checks the document with CheckYAML11Merges first.
func MapKeysYAML11(n *yaml.Node) (keys []string, ok bool, err error) {
	n = Deref(n)
	if n == nil || n.Kind != yaml.MappingNode {
		return nil, false, nil
	}
	keys, err = keysYAML11(n, map[*yaml.Node]bool{}, map[*yaml.Node][]string{})
	return keys, true, err
}

func keysYAML11(n *yaml.Node, path map[*yaml.Node]bool, done map[*yaml.Node][]string) ([]string, error) {
	if keys, ok := done[n]; ok {
		return keys, nil
	}
	if path[n] {
		return nil, ErrMergeCycle
	}
	path[n] = true
	defer delete(path, n)
	var keys []string
	seen := map[string]bool{}
	add := func(k string) {
		if !seen[k] {
			seen[k] = true
			keys = append(keys, k)
		}
	}
	for i := 0; i+1 < len(n.Content); i += 2 {
		if k := n.Content[i]; !isMergeKey(k) {
			add(k.Value)
			continue
		}
		for _, src := range slices.Backward(mergeSources(n.Content[i+1])) {
			sub, err := keysYAML11(src, path, done)
			if err != nil {
				return nil, err
			}
			for _, k := range sub {
				add(k)
			}
		}
	}
	done[n] = keys
	return keys, nil
}

func mapGetYAML11(n *yaml.Node, key string, path map[*yaml.Node]bool, done map[*yaml.Node]mergedRead) (*yaml.Node, bool, error) {
	if r, ok := done[n]; ok {
		return r.v, r.found, nil
	}
	if path[n] {
		return nil, false, ErrMergeCycle
	}
	path[n] = true
	defer delete(path, n)
	r, err := searchYAML11(n, key, path, done)
	if err != nil {
		return nil, false, err
	}
	done[n] = r
	return r.v, r.found, nil
}

// searchYAML11 reads the entries of the mapping n from the last to the
// first: the first entry that has the key is the one that yaml.v2 writes
// last.
func searchYAML11(n *yaml.Node, key string, path map[*yaml.Node]bool, done map[*yaml.Node]mergedRead) (mergedRead, error) {
	for i := len(n.Content) - 2; i >= 0; i -= 2 {
		if k := n.Content[i]; !isMergeKey(k) {
			if keyIs(k, key) {
				return mergedRead{n.Content[i+1], true}, nil
			}
			continue
		}
		for _, src := range mergeSources(n.Content[i+1]) {
			v, found, err := mapGetYAML11(src, key, path, done)
			if err != nil || found {
				return mergedRead{v, found}, err
			}
		}
	}
	return mergedRead{}, nil
}

// LookupYAML11 is Lookup in the yaml.v2 order (MapGetYAML11): each key of
// path in the mapping before it, each value with its alias resolved. A
// missing key, a hop that is not a mapping and a merge cycle read nil. A
// reader checks the document with CheckYAML11Merges first, so that a cycle
// stops it with its own message.
func LookupYAML11(n *yaml.Node, path ...string) *yaml.Node {
	n = Deref(n)
	for _, key := range path {
		v, found, err := MapGetYAML11(n, key)
		if err != nil || !found {
			return nil
		}
		n = v
	}
	return n
}

// CheckYAML11Merges checks the merge keys under n before the reads of
// MapGetYAML11, and returns the first problem, in this order:
//
//   - ErrMergeValue: a merge value that yaml.v2 refuses, anywhere under n
//     (yaml11MergeValue). yq skips such a value without an error.
//   - ErrMergeCycle: a mapping with a merge chain that leads back to a
//     mapping on the way (MergeReads). yaml.v2 refuses it, and a yq path
//     read through it recurses until the memory runs out.
//   - ErrMergeReads: a mapping whose merge keys cost more than limit map
//     reads (MergeReads). yq reads a merged mapping again for each merge
//     key that names it, so a doubling chain of 30 mappings costs the bash
//     twin minutes. yaml.v2 reads such a file until its own alias limit.
//   - *MergeAnchorError (ErrMergeAnchor): an anchor that a merge list
//     defines (mergeListAnchor). The bash twin reverses each merge list in
//     the text (spec::merge_order), so it would move such an anchor: after
//     an alias of it, yq cannot parse the text, and of two anchors of one
//     name, an alias after the list names the other one. yaml.v2 reads such
//     a file. This stop is lo's own, as the read limit is.
//
// The mappings with a merge key are checked in file order, each node once
// and the aliases not followed, as yq visits them with `...`. Bash twin:
// spec::merge_guard, then spec::merge_anchor (utils/spec.sh).
func CheckYAML11Merges(n *yaml.Node, limit int) error {
	var merging []*yaml.Node
	var walk func(n *yaml.Node) error
	walk = func(n *yaml.Node) error {
		if n == nil || n.Kind == yaml.AliasNode {
			return nil
		}
		if n.Kind == yaml.MappingNode {
			merges := false
			for i := 0; i+1 < len(n.Content); i += 2 {
				if !isMergeKey(n.Content[i]) {
					continue
				}
				if !yaml11MergeValue(n.Content[i+1]) {
					return ErrMergeValue
				}
				merges = true
			}
			if merges {
				merging = append(merging, n)
			}
		}
		for _, c := range n.Content {
			if err := walk(c); err != nil {
				return err
			}
		}
		return nil
	}
	if err := walk(n); err != nil {
		return err
	}
	for _, m := range merging {
		reads, err := MergeReads(m, limit)
		if err != nil {
			return err
		}
		if reads > limit {
			return ErrMergeReads
		}
	}
	if anchor, found := mergeListAnchor(n); found {
		return &MergeAnchorError{Anchor: anchor}
	}
	return nil
}

// mergeListAnchor returns the first anchor that a merge list under n
// defines, in file order: on the list, or on a node in it, keys included.
// It finds the merge lists in the values only, not in the keys of a
// mapping, as yq `..` visits the nodes, and it follows no alias. Bash
// twin: _SPEC_MERGE_ANCHORS (utils/spec.sh), which finds the merge lists
// with `..` and visits each one with `...`. spec::merge_order reverses only
// the lists that `..` finds, so the reverse moves no anchor in a key.
func mergeListAnchor(n *yaml.Node) (string, bool) {
	if n == nil || n.Kind == yaml.AliasNode {
		return "", false
	}
	for i, c := range n.Content {
		if n.Kind == yaml.MappingNode && i%2 == 0 {
			continue
		}
		if n.Kind == yaml.MappingNode && isMergeKey(n.Content[i-1]) && c.Kind == yaml.SequenceNode {
			if anchor, found := firstAnchor(c); found {
				return anchor, true
			}
			continue
		}
		if anchor, found := mergeListAnchor(c); found {
			return anchor, true
		}
	}
	return "", false
}

// firstAnchor returns the first anchor on n or on a node under it, in file
// order. The aliases are not followed.
func firstAnchor(n *yaml.Node) (string, bool) {
	if n == nil || n.Kind == yaml.AliasNode {
		return "", false
	}
	if n.Anchor != "" {
		return n.Anchor, true
	}
	for _, c := range n.Content {
		if anchor, found := firstAnchor(c); found {
			return anchor, true
		}
	}
	return "", false
}

// yaml11MergeValue reports a merge value that yaml.v2 takes (decode.go,
// merge): a mapping, an alias of a mapping, or a list whose items are
// mappings or aliases of mappings. yaml.v2 refuses an alias of a list.
func yaml11MergeValue(v *yaml.Node) bool {
	isMap := func(n *yaml.Node) bool {
		n = Deref(n)
		return n != nil && n.Kind == yaml.MappingNode
	}
	if v != nil && v.Kind == yaml.SequenceNode {
		for _, item := range v.Content {
			if !isMap(item) {
				return false
			}
		}
		return true
	}
	return isMap(v)
}
