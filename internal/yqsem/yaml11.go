package yqsem

// yaml11.go: a boolean as Tilt reads it (bash: _SPEC_YAML11_BOOL in
// utils/spec.sh). The Tiltfile decodes the output of `lo env services`
// with decode_yaml. Tilt reads that text with sigs.k8s.io/yaml, which reads
// YAML 1.1 with go.yaml.in/yaml/v2. yaml.v3 and yq read YAML 1.2, so the
// plain `yes` is a string to them and a boolean to Tilt.

import "gopkg.in/yaml.v3"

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
	switch n.Value {
	case "true", "True", "TRUE", "y", "Y", "yes", "Yes", "YES", "on", "On", "ON":
		return true, true
	case "false", "False", "FALSE", "n", "N", "no", "No", "NO", "off", "Off", "OFF":
		return false, true
	}
	return false, false
}
