package yqsem

import (
	"errors"
	"fmt"
	"regexp"

	"gopkg.in/yaml.v3"
)

// ctrlRe is yq's [[:cntrl:]] (yq runs the same Go regexp engine).
var ctrlRe = regexp.MustCompile(`[[:cntrl:]]`)

// HasControl reports a text with a control character, as yq's
// `test("[[:cntrl:]]")` does.
func HasControl(s string) bool { return ctrlRe.MatchString(s) }

// LookupOnce is the raw value at path from n (MapValue: an alias stays an
// alias), when each key on the path comes once in its mapping (bash:
// spec::pool_list counts spec and workers). A key twice is an error: a yq
// path read takes the last entry of a name, and an earlier one would be
// lost. The keys are counted on each mapping resolved, also one reached
// through an alias (bash: explode). n must be a mapping (bash: keys of the
// file); a later hop that is missing or not a mapping reads nil.
func LookupOnce(n *yaml.Node, path ...string) (*yaml.Node, error) {
	v := n
	for hop, key := range path {
		m := Deref(v)
		if m == nil || m.Kind != yaml.MappingNode {
			if hop == 0 {
				return nil, errors.New("the document is not a mapping")
			}
			return nil, nil
		}
		count := 0
		for i := 0; i+1 < len(m.Content); i += 2 {
			if k := m.Content[i]; k.Kind == yaml.ScalarNode && k.Value == key {
				count++
			}
		}
		if count > 1 {
			return nil, fmt.Errorf("the key %q comes twice", key)
		}
		v = MapValue(m, key)
		if v == nil {
			return nil, nil
		}
	}
	return v, nil
}

// ReadMapKeys is the read of spec::pool_list (utils/spec.sh) on a value v
// such as spec.workers: `v // {}` must be a mapping, and its keys are read
// by ReadKeys. A missing (nil or zero), null or false v has no key: nil
// keys and a nil mapping. An alias is an error (yq's keys and kind do not
// follow one; a yaml.Node field keeps the alias node), and so is a v that
// is not a mapping (yq reads a list as the keys 0, 1, …). It returns the
// keys and the mapping, whose Content holds the value of key i at 2*i+1.
func ReadMapKeys(v *yaml.Node) ([]string, *yaml.Node, error) {
	if v == nil || v.Kind == 0 {
		return nil, nil, nil
	}
	if v.Kind == yaml.AliasNode {
		return nil, nil, errors.New("an alias")
	}
	if IsNull(v) || IsFalse(v) {
		return nil, nil, nil
	}
	if v.Kind != yaml.MappingNode {
		return nil, nil, errors.New("not a mapping")
	}
	keys, err := ReadKeys(v)
	if err != nil {
		return nil, nil, err
	}
	return keys, v, nil
}

// ReadKeys is the bash spec::read_keys (utils/spec.sh) on the mapping n:
// its keys in document order, each the text of a scalar key as written (a
// number or a bool too). A key that is not a scalar (an alias, a list, a
// mapping), a key with a control character, and a key text twice (1 and
// "1" are one text) are an error: the bash read leaves such a key out, or
// finds it twice, and its count then disagrees. n must be a mapping.
func ReadKeys(n *yaml.Node) ([]string, error) {
	n = Deref(n)
	if n == nil || n.Kind != yaml.MappingNode {
		return nil, errors.New("not a mapping")
	}
	keys := make([]string, 0, len(n.Content)/2)
	seen := map[string]bool{}
	for i := 0; i+1 < len(n.Content); i += 2 {
		k := n.Content[i]
		switch {
		case k.Kind != yaml.ScalarNode:
			return nil, fmt.Errorf("key %d is not a scalar", i/2+1)
		case HasControl(k.Value):
			return nil, fmt.Errorf("the key %q has a control character", k.Value)
		case seen[k.Value]:
			return nil, fmt.Errorf("the key %q comes twice", k.Value)
		}
		seen[k.Value] = true
		keys = append(keys, k.Value)
	}
	return keys, nil
}
