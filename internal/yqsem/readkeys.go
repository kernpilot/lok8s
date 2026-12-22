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
