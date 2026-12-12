// Package bootstrap is the Go port of the framework-level cluster
// infrastructure addon system (.lok8s/libs/bootstrap, all 1413 lines —
// bash wins on any divergence).
//
// It applies spec.bootstrap entries after the cluster is provisioned. Works
// with ALL drivers (Lo, KubeOne, Capi, Kkp) — not driver-specific.
//
// Entries form a DAG and apply CONCURRENTLY (capped) — ordering edges come
// from `dependsOn: [name, …]` and `wait: true`; semantics on Engine.Apply.
//
// Addon resolution:
//
//	"cilium"          → .lok8s/addons/cilium/
//	"./targets/foo"   → clusters/<domain>/targets/foo/
//	"/absolute/path"  → /absolute/path/
//
// Provider-aware values:
//
//	addons/cilium/values.yaml          — base (always loaded)
//	addons/cilium/values.lo.yaml       — driver-specific (if exists)
//	addons/cilium/values.hetzner.yaml  — provider-specific (if exists)
//
// Per-entry overrides (map form): the reserved keys values / valueFiles /
// env / wait / dependsOn / name, plus the legacy whole-map-is-helm-values
// shim — full schema at ParseEntry. Effective helm-values stack:
// base < driver < provider < valueFiles < values:.
package bootstrap

import (
	"fmt"
	"math"
	"os"
	"slices"
	"sort"

	"gopkg.in/yaml.v3"

	"github.com/kernpilot/lok8s/internal/bootstrapspec"
	"github.com/kernpilot/lok8s/internal/yqsem"
)

// PlatformOwned lists the addon DIRS that must never bootstrap onto a
// HOSTED cluster (the platform owns them there). Extend here, nowhere else
// (bash: BOOTSTRAP_PLATFORM_OWNED="cilium ccm").
var PlatformOwned = []string{"cilium", "ccm"}

// ResolveEntries resolves which bootstrap addon entries to apply, one
// compact-JSON string per element (bash: bootstrap::_resolve_entries — the
// exact `yq -o=json -I=0 '.spec.bootstrap[]?'` stream shape, so map entries
// stay one element and YAML comments are gone). Pure (no cluster access).
// The cases and the per-driver default are bootstrapspec.Resolve's; the lo
// default is the bare word `cilium`, matching the bash `echo "cilium"`.
//
// First it runs the form check of the apply paths (yqsem.BootstrapProblem,
// as SpecFormError): a form that lo does not stack, also a merge key on the
// path to spec.bootstrap and a file that lo cannot read, is an
// *EntriesError. Thus each command that lists the entries (lo lint, lo
// addons --detail, lo doctor) reads the entries that the apply reads, or
// none (bash: bootstrap::_spec_form_error in bootstrap::_resolve_entries).
// A file that does not parse, also in a later document, is the same error,
// never "no entry". An entry that JSON cannot hold (nonFinite) is the same
// error: bash reads the entries as JSON, and that read fails there.
func ResolveEntries(clusterYAML, kind string) ([]string, error) {
	raw, err := os.ReadFile(clusterYAML)
	if err != nil {
		return nil, &EntriesError{Spec: clusterYAML, Problem: yqsem.FormUnreadable, Err: err}
	}
	if p := yqsem.BootstrapProblem(raw); p != "" {
		return nil, &EntriesError{Spec: clusterYAML, Problem: p}
	}
	docs, err := yqsem.ParseDocs(raw)
	if err != nil {
		return nil, &EntriesError{Spec: clusterYAML, Problem: yqsem.FormUnreadable, Err: err}
	}
	var root *yaml.Node
	if len(docs) > 0 {
		root = yqsem.Deref(docs[0])
	}
	items := bootstrapspec.Resolve(root, kind)
	if len(items) == 0 {
		return nil, nil
	}
	entries := make([]string, 0, len(items))
	for i, it := range items {
		if nonFinite(it.Node) {
			return nil, &EntriesError{Spec: clusterYAML, Problem: yqsem.FormUnreadable, Err: fmt.Errorf("entry %d holds a .nan or .inf value, which JSON cannot hold", i+1)}
		}
		entries = append(entries, it.Raw)
	}
	return entries, nil
}

// EntriesError is the error of ResolveEntries: the spec file Spec holds
// the form Problem (a text of yqsem, such as yqsem.FormMergeKey), which lo
// does not stack. Err is the cause when lo has one (a read or a parse that
// fails). Error is the line of bash: bootstrap::_spec_form_error and
// bootstrap::_resolve_entries print it.
type EntriesError struct {
	Spec    string
	Problem string
	Err     error
}

func (e *EntriesError) Error() string {
	return fmt.Sprintf("bootstrap: %s holds %s, which lo does not stack", e.Spec, e.Problem)
}

func (e *EntriesError) Unwrap() error { return e.Err }

// EntryKey is the key of a compact-JSON entry of ResolveEntries, for a
// message that must not print the inline values or env of the entry (bash:
// `jq -r 'if type == "object" then (keys[0] // "?") else tostring end'`).
// It is "?" when the entry is not JSON.
func EntryKey(entry string) string {
	var n yaml.Node
	if err := yaml.Unmarshal([]byte(entry), &n); err != nil {
		return "?"
	}
	v := yqsem.Deref(&n)
	if v == nil {
		return "?"
	}
	if v.Kind == yaml.MappingNode {
		if len(v.Content) < 2 {
			return "?"
		}
		// jq's keys are SORTED; keys[0] is the smallest.
		keys := make([]string, 0, len(v.Content)/2)
		for i := 0; i+1 < len(v.Content); i += 2 {
			keys = append(keys, v.Content[i].Value)
		}
		sort.Strings(keys)
		return keys[0]
	}
	if v.Kind == yaml.ScalarNode {
		if v.Tag == "!!null" {
			return "null"
		}
		return v.Value
	}
	// A bare array entry: jq tostring prints its compact JSON form.
	return entry
}

// nonFinite reports a value under n (aliases followed) that YAML reads as a
// float that JSON cannot hold: .nan, .inf and -.inf in the spellings that
// YAML reads as a float (.NaN, -.Inf and the others). The yq -o=json read
// of bash fails on such a value. A key is not checked: yq writes a key of
// a JSON object as a string. A quoted ".nan", or a spelling that YAML
// reads as a string (.Nan), is a string.
func nonFinite(n *yaml.Node) bool {
	n = yqsem.Deref(n)
	if n == nil {
		return false
	}
	switch n.Kind {
	case yaml.ScalarNode:
		if n.ShortTag() != "!!float" {
			return false
		}
		var f float64
		if err := n.Decode(&f); err != nil {
			return false
		}
		return math.IsNaN(f) || math.IsInf(f, 0)
	case yaml.MappingNode:
		for i := 1; i < len(n.Content); i += 2 {
			if nonFinite(n.Content[i]) {
				return true
			}
		}
	case yaml.SequenceNode:
		return slices.ContainsFunc(n.Content, nonFinite)
	}
	return false
}

// nothingToApplyDebug is the shared debug line both empty-entry exits print
// (bash prints it twice, verbatim).
func nothingToApplyDebug(domain, kind string) string {
	return fmt.Sprintf("bootstrap: nothing to apply for %s (kind=%s)", domain, kind)
}
