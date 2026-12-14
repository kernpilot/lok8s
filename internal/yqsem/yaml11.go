package yqsem

// yaml11.go: a boolean and a false value as Tilt reads them (bash:
// _SPEC_YAML11_BOOL and _SPEC_YAML11_FALSY in utils/spec.sh). The Tiltfile
// decodes the output of `lo env services` with decode_yaml. Tilt reads that
// text with sigs.k8s.io/yaml, which reads YAML 1.1 with
// go.yaml.in/yaml/v2. yaml.v3 and yq read YAML 1.2, so the plain `yes` is a
// string to them and a boolean to Tilt.

import (
	"regexp"
	"strings"

	"gopkg.in/yaml.v3"
)

// YAML11BoolValue reads n as Tilt reads a boolean of services.yaml. ok is
// true for a scalar that Tilt reads as a boolean, and value is that
// boolean:
//   - a plain scalar whose text is a boolean of go.yaml.in/yaml/v2
//     (resolve.go, v2.4.2 to v2.4.5), with the tag !!str or !!bool as
//     yaml.v3 resolves it. The texts are the YAML 1.2 booleans (true,
//     True, TRUE, false, False, FALSE) and the texts of YAML11Bool;
//   - a scalar with the tag !!bool and such a text, also quoted.
//
// yaml.v2 refuses each other text with the tag !!bool (`!!bool maybe`),
// and it reads a quoted or a block scalar, the tag !!str and the
// non-specific tag ! as a string. yaml.v3 reads the plain `! yes` as if it
// had no tag, so YAML11BoolValue takes it, unless the caller sets the tag
// from the source first (MarkNonSpecificTags): the tag "!" is no boolean
// here. An alias is not a boolean here: yq -r prints it as *name.
func YAML11BoolValue(n *yaml.Node) (value, ok bool) {
	if n == nil || n.Kind != yaml.ScalarNode {
		return false, false
	}
	if n.Tag != "!!bool" && (n.Tag != "!!str" || n.Style != 0) {
		return false, false
	}
	return yaml11BoolText(n.Value)
}

// yaml11BoolText reads a text as yaml.v2 reads a boolean: ok for one of
// its 22 texts, and value is that boolean.
func yaml11BoolText(s string) (value, ok bool) {
	switch s {
	case "true", "True", "TRUE", "y", "Y", "yes", "Yes", "YES", "on", "On", "ON":
		return true, true
	case "false", "False", "FALSE", "n", "N", "no", "No", "NO", "off", "Off", "OFF":
		return false, true
	}
	return false, false
}

// yaml11Resolved holds the tags with which yaml.v2 resolves a scalar that
// is not plain (resolve.go, resolvableTag without !!str and !!timestamp).
var yaml11Resolved = map[string]bool{"!!bool": true, "!!null": true, "!!int": true, "!!float": true}

// The texts that yaml.v2 reads as the number 0 (bash: the two regexes of
// _SPEC_YAML11_FALSY). yaml11Zero is for a text that starts with a digit or
// a sign, after yaml.v2 removes each _: 0, 00, -0, 0x0, 0o0 and 0b0
// (strconv.ParseInt, base 0), 0.0, 0., .0 and 0e5 (the regex
// yamlStyleFloat). yaml11DotZero is for a text that starts with a dot:
// yaml.v2 gives it to strconv.ParseFloat as it is, and ParseFloat takes
// a _ between two digits (.0_0).
var (
	yaml11Zero    = regexp.MustCompile(`^[-+]?(0[xXoObB]0+|([.]0+|0+([.]0*)?)([eE][-+]?[0-9]+)?)$`)
	yaml11DotZero = regexp.MustCompile(`^[.]0+(_0+)*([eE][-+]?[0-9]+(_[0-9]+)*)?$`)
)

// YAML11Falsy reports a value that Tilt reads as false: false in Starlark
// after the decode of YAML 1.1. The Tiltfile skips a service when its entry
// has the key enabled and the value is false (`not service['enabled']`).
// n is the value as it is: YAML11Falsy follows an alias, and nil (a missing
// key) is not false. These values are false:
//   - an empty map or list;
//   - a scalar that yaml.v2 resolves, when its text is a null of yaml.v2
//     (empty, ~, null, Null, NULL), a false text of YAML11BoolValue or a
//     number 0. yaml.v2 resolves a plain scalar and a scalar with the tag
//     !!bool, !!null, !!int or !!float;
//   - each other scalar (quoted, a block, with another tag, or with the
//     tag "!" that MarkNonSpecificTags sets) when its text is empty:
//     yaml.v2 reads it as text.
//
// So the quoted "false", `!!str 0` and `! 0` are true, as in Tilt. yaml.v3
// reads the plain `! 0` as if it had no tag, so a caller marks the tag
// first (MarkNonSpecificTags). A gap, which the bash twin has too: a map
// with only merge keys (`{<<: *empty}`) is a map with an entry here and an
// empty map in Tilt.
func YAML11Falsy(n *yaml.Node) bool {
	n = Deref(n)
	if n == nil {
		return false
	}
	switch n.Kind {
	case yaml.MappingNode, yaml.SequenceNode:
		return len(n.Content) == 0
	case yaml.ScalarNode:
		if n.Tag == "!" || (n.Style != 0 && !yaml11Resolved[n.Tag]) {
			return n.Value == ""
		}
		return yaml11FalseText(n.Value)
	}
	return false
}

// yaml11FalseText reports a text that yaml.v2 resolves to a null, to false
// or to the number 0.
func yaml11FalseText(s string) bool {
	switch s {
	case "", "~", "null", "Null", "NULL":
		return true
	}
	if v, ok := yaml11BoolText(s); ok {
		return !v
	}
	switch c := s[0]; {
	case c == '.':
		return yaml11DotZero.MatchString(s)
	case c == '+' || c == '-' || '0' <= c && c <= '9':
		return yaml11Zero.MatchString(strings.ReplaceAll(s, "_", ""))
	}
	return false
}
