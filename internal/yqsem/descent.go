package yqsem

import (
	"errors"

	"gopkg.in/yaml.v3"
)

// Descent gives the nodes that yq's recursive descent (`...`) visits under
// n, in the order of yq. yq visits a node, and then:
//   - in a mapping, one entry for each key name, the key and then its
//     value. That entry is the last entry of the name, at the place of the
//     first entry of the name. The name of a key is the name of
//     HasRepeatedKey (the Value of the key node), so an alias as a key has
//     its own name and a mapping or a list as a key has the empty name. yq
//     does not visit an earlier entry of a name, its key, its value or any
//     node in that value;
//   - in a list, each item;
//   - an alias is visited, but yq does not follow it.
//
// A document node is not visited: yq starts at its content. A bash read that
// finds nodes with `...` sees only these nodes, while a yq path read also
// merges the value of an earlier merge key and follows an alias to an
// anchor in an earlier entry.
func Descent(n *yaml.Node) []*yaml.Node {
	var out []*yaml.Node
	var walk func(n *yaml.Node)
	walk = func(n *yaml.Node) {
		if n == nil {
			return
		}
		if n.Kind == yaml.DocumentNode {
			for _, c := range n.Content {
				walk(c)
			}
			return
		}
		out = append(out, n)
		switch n.Kind {
		case yaml.MappingNode:
			for _, i := range lastEntries(n) {
				walk(n.Content[i])
				walk(n.Content[i+1])
			}
		case yaml.SequenceNode:
			for _, c := range n.Content {
				walk(c)
			}
		}
	}
	walk(n)
	return out
}

// lastEntries gives, for each key name of the mapping m, the index in
// m.Content of the key of the last entry of that name, in the order of the
// first entry of each name (Descent).
func lastEntries(m *yaml.Node) []int {
	var names []string
	last := make(map[string]int, len(m.Content)/2)
	for i := 0; i+1 < len(m.Content); i += 2 {
		name := m.Content[i].Value
		if _, ok := last[name]; !ok {
			names = append(names, name)
		}
		last[name] = i
	}
	idx := make([]int, len(names))
	for j, name := range names {
		idx[j] = last[name]
	}
	return idx
}

// ErrMergeKeyShared is a merge key and another key with the same name in
// one mapping (DescentMergeProblem).
var ErrMergeKeyShared = errors.New("a merge key (<<) and another key have the same name in one mapping")

// ErrMergeAlias is an alias as the value of a merge key, or as an item of a
// list that is the value of a merge key, in a document with a key name twice
// in one mapping (DescentMergeProblem).
var ErrMergeAlias = errors.New("an alias after a merge key (<<) in a document with a key name twice in one mapping")

// DescentMergeProblem reports the merge keys that the version reader of the
// bash twin (.lok8s/utils/spec.sh) cannot check in a document with a key
// name twice in one mapping. It looks at each mapping that yq's `...`
// visits under n (Descent), and at each merge key of such a mapping, also
// at a merge key that `...` does not visit (yq's to_entries lists it):
//   - ErrMergeKeyShared: a merge key and another key with the same name in
//     the mapping. `...` visits only the last entry of the name, so the
//     bash checks do not see the merge keys and the aliases in the value of
//     an earlier merge key, but a yq path read merges that value;
//   - ErrMergeAlias: a merge key whose value is an alias, or a list with an
//     alias as an item, in a document with a key name twice in one mapping
//     (HasRepeatedKey). The bash twin finds the node that an alias names
//     with `...` (_SPEC_KVER_DEREF), so it does not find an anchor in an
//     earlier entry of a repeated name.
//
// A document with no key name twice gives nil: then `...` visits every
// node. Bash twin: _SPEC_KVER_REPEATED.
func DescentMergeProblem(n *yaml.Node) error {
	if !HasRepeatedKey(n) {
		return nil
	}
	alias := false
	for _, m := range Descent(n) {
		if m.Kind != yaml.MappingNode {
			continue
		}
		count := make(map[string]int, len(m.Content)/2)
		for i := 0; i+1 < len(m.Content); i += 2 {
			count[m.Content[i].Value]++
		}
		for i := 0; i+1 < len(m.Content); i += 2 {
			if !isMergeKey(m.Content[i]) {
				continue
			}
			if count[m.Content[i].Value] > 1 {
				return ErrMergeKeyShared
			}
			switch v := m.Content[i+1]; v.Kind {
			case yaml.AliasNode:
				alias = true
			case yaml.SequenceNode:
				for _, item := range v.Content {
					if item.Kind == yaml.AliasNode {
						alias = true
					}
				}
			}
		}
	}
	if alias {
		return ErrMergeAlias
	}
	return nil
}

// CheckDescentMerges is CheckMerges for the mappings that yq's `...`
// visits under n (Descent): each merge key of such a mapping, as yq's
// to_entries lists them. A mapping in an earlier entry of a repeated key
// name is not checked, because the bash twin (_SPEC_KVER_MERGES) finds the
// mappings with `...`. A path read can still merge such a mapping only
// through an alias or through the value of a merge key that has the name of
// another key: DescentMergeProblem refuses both first.
func CheckDescentMerges(n *yaml.Node) error {
	for _, m := range Descent(n) {
		if m.Kind == yaml.MappingNode {
			if err := checkMergeValues(m); err != nil {
				return err
			}
		}
	}
	return nil
}
