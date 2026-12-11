// Package domain is the ONE place domain resolution + driver identity live —
// the Go port of .lok8s/utils/domain.sh, preserving its precedence chain,
// warnings, and error contract exactly.
package domain

import (
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strings"

	"gopkg.in/yaml.v3"

	"github.com/kernpilot/lok8s/internal/fsutil"
	"github.com/kernpilot/lok8s/internal/ui"
	"github.com/kernpilot/lok8s/internal/yqsem"
)

// DefaultDomain is the framework's terminal default slot. It lives HERE, at
// the end of the resolution chain — a process-level default would be
// indistinguishable from user-set env and permanently outrank `.active`.
const DefaultDomain = "lok8s.dev"

// NameRe is the domain-name allowlist (also the path-traversal guard).
var NameRe = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9._-]*$`)

// driverRe constrains `.kind` to a bare driver name: the value is used to
// locate `drivers/<kind>/` code, so it is never defaulted when malformed.
var driverRe = regexp.MustCompile(`^[a-z][a-z0-9]*$`)

// Resolution errors for SpecDriver, mirroring the bash rc contract.
var (
	// ErrNoDriver — nothing to read: no file, unreadable file, key absent or
	// empty (bash rc 1).
	ErrNoDriver = errors.New("no driver in spec")
	// ErrMalformedDriver — `.kind` is present but not a bare driver name
	// (bash rc 2). NEVER defaulted: quietly replacing a crafted value with
	// "lo" would hide the crafting.
	ErrMalformedDriver = errors.New("malformed driver in spec")
	// ErrSpecUnreadable: a spec file that does not parse (ParseSpec; bash:
	// domain::spec_parses rc 1).
	ErrSpecUnreadable = errors.New("the spec file holds " + yqsem.FormUnreadable)
)

// Resolve resolves the active domain with the canonical precedence:
//
//	explicit value (--domain flag) > DOMAIN_NAME env > clusters/.active
//	  > lok8s.dev
//
// The env var outranks `.active` deliberately (exporting DOMAIN_NAME is a
// more explicit act than persisted state); when both are set and disagree, a
// one-line notice goes to warnTo. Never fails: an unreadable or invalid
// `.active` warns and is ignored.
func Resolve(explicit, clustersDir string, warnTo io.Writer) string {
	if explicit != "" {
		return explicit
	}

	active := ""
	if raw, err := os.ReadFile(filepath.Join(clustersDir, ".active")); err == nil {
		// Trailing newlines only — matching bash's $(cat …) substitution; a
		// leading-whitespace value must reach the validator intact.
		active = strings.TrimRight(string(raw), "\n")
		if active != "" && !NameRe.MatchString(active) {
			ui.RawWarningTo(warnTo, "invalid domain in clusters/.active, ignoring")
			active = ""
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		ui.RawWarningTo(warnTo, "clusters/.active exists but is unreadable, ignoring")
	}

	if envDomain := os.Getenv("DOMAIN_NAME"); envDomain != "" {
		if active != "" && active != envDomain {
			ui.NoticeTo(warnTo, "notice: using DOMAIN_NAME=%s (env); the active domain is '%s' — pass --domain or unset DOMAIN_NAME to switch", envDomain, active)
		}
		return envDomain
	}

	if active != "" {
		return active
	}
	return DefaultDomain
}

// SpecDriver is THE reader for "which driver does this cluster spec declare".
// Returns the lowercased `.kind` (specKind has the rules of the read). A
// missing/unreadable file, a file that does not parse, or an absent, null or
// empty kind returns fallback when given, else ErrNoDriver. A present but
// non-bare value returns ErrMalformedDriver and is never defaulted. A spec
// file with more than one YAML document (SpecLayout) returns ErrSpecLayout,
// which wraps ErrMalformedDriver: never defaulted either, and the same
// answer as the bash twin, which reads every document.
func SpecDriver(specPath, fallback string) (string, error) {
	if _, ok := SpecLayout(specPath); !ok {
		return "", ErrSpecLayout
	}
	kind, err := specKind(specPath)
	if err != nil {
		return "", err
	}
	kind = strings.ToLower(kind)
	if kind == "" {
		if fallback != "" {
			return fallback, nil
		}
		return "", ErrNoDriver
	}
	if !driverRe.MatchString(kind) {
		return "", ErrMalformedDriver
	}
	return kind, nil
}

// kindTextRe is the text of a kind before the lowercase: ASCII letters and
// digits, a letter first. The bash twin cannot hold a NUL, and
// strings.ToLower makes k of the Kelvin sign (U+212A), which bash does in a
// UTF-8 locale only.
var kindTextRe = regexp.MustCompile(`^[A-Za-z][A-Za-z0-9]*$`)

// specKind returns the text of the kind of the spec file at specPath, with
// the rules of the bash twin (domain::spec_driver):
//   - no kind (""): a file that cannot be read or does not parse, no
//     document, a document that is not a mapping, no kind key, or a kind
//     with the tag !!null (`kind:`, `kind: ~`) or the empty text. A list or
//     a mapping with the tag !!null is no kind too: yq reads it as a null;
//   - ErrMalformedDriver: a merge key in the top mapping (IsMergeKey), and
//     so an alias as a key there, whatever it names; an alias as a key whose
//     name or whose key is kind (a check of its own too, so the kind read
//     refuses such a key also when IsMergeKey changes); more than one kind
//     key (isKindKey); a kind that is not a scalar; a kind with another tag
//     than !!str or !!null (a bool, a number, a custom tag, the tag !); or
//     a text that is not a bare name (kindTextRe).
//
// An alias as the kind counts with the node that it names. In a file with a
// key name twice in one mapping (yqsem.HasRepeatedKey), an alias as the kind
// is ErrMalformedDriver: the bash twin finds the anchor with yq's `...`
// (DOMAIN_YQ_DEREF), which skips an earlier entry of a repeated name, so it
// can read another node than yaml.v3. These shapes are
// malformed because yq and yaml.v3 can read them as two different kinds, or
// read a kind that is not text as text: yq's path .kind matches an alias key
// by its own name, follows a merge key and gives the last of two kind keys,
// and yaml.v3 gives `! lo` the tag !!str where yq keeps the tag !.
//
// A known difference: yq and yaml.v3 do not refuse the same files. yq
// refuses a comment with no blank after a quoted value (`kind: "Lo"#c`),
// and yaml.v3 refuses a dot in an anchor name (`kind: &a.b Lo`). Such a
// file is no kind in one implementation and the kind in the other, never
// another kind (TestSpecDriverParserDifferences). With a fallback, the two
// can thus give two drivers: a caller that must not act on the fallback
// checks ParseSpec first.
func specKind(specPath string) (string, error) {
	raw, err := os.ReadFile(specPath)
	if err != nil {
		return "", nil
	}
	docs, err := yqsem.ParseDocs(raw)
	if err != nil || len(docs) == 0 {
		return "", nil
	}
	root := yqsem.Deref(docs[0])
	if root == nil || root.Kind != yaml.MappingNode {
		return "", nil
	}
	var value *yaml.Node
	keys := 0
	for i := 0; i+1 < len(root.Content); i += 2 {
		k := root.Content[i]
		switch {
		case IsMergeKey(k):
			return "", ErrMalformedDriver
		case k.Kind == yaml.AliasNode:
			if k.Value == "kind" || isKindKey(yqsem.Deref(k)) {
				return "", ErrMalformedDriver
			}
		case isKindKey(k):
			keys++
			value = root.Content[i+1]
		}
	}
	switch {
	case keys == 0:
		return "", nil
	case keys > 1:
		return "", ErrMalformedDriver
	}
	if value.Kind == yaml.AliasNode && yqsem.HasRepeatedKey(docs[0]) {
		return "", ErrMalformedDriver
	}
	v := yqsem.Deref(value)
	if v == nil {
		return "", ErrMalformedDriver
	}
	if v.Kind != yaml.ScalarNode {
		// yq reads a list or a mapping with the tag !!null as a null, so it
		// is no kind (bash: the case '!!null' of domain::spec_driver). Only
		// an explicit tag gives a list or a mapping the short tag !!null.
		if v.ShortTag() == "!!null" {
			return "", nil
		}
		return "", ErrMalformedDriver
	}
	if yqsem.HasNonSpecificTag(raw, docs[0], v) {
		return "", ErrMalformedDriver
	}
	switch v.ShortTag() {
	case "!!null":
		return "", nil
	case "!!str":
		if v.Value != "" && !kindTextRe.MatchString(v.Value) {
			return "", ErrMalformedDriver
		}
		return v.Value, nil
	}
	return "", ErrMalformedDriver
}

// isKindKey reports the kind key: a scalar key with the text kind that is
// not a null (bash: DOMAIN_YQ_KIND_KEY). An alias as a key is never the kind
// key: specKind refuses one that names kind.
func isKindKey(k *yaml.Node) bool {
	return k != nil && k.Kind == yaml.ScalarNode && k.ShortTag() != "!!null" && k.Value == "kind"
}

// ParseSpec parses every YAML document of a spec file with the reader of
// bootstrap.ResolveEntries (yqsem.ParseDocs) and returns the first document
// (nil for a file with no document). A file that does not parse gives an
// error that wraps ErrSpecUnreadable, and a file that cannot be read gives
// the read error. SpecDriver gives no kind for a file that does not parse
// (the fallback or ErrNoDriver), so a caller that must not act on the
// fallback calls ParseSpec first (bash: domain::spec_parses).
func ParseSpec(specPath string) (*yaml.Node, error) {
	raw, err := os.ReadFile(specPath)
	if err != nil {
		return nil, err
	}
	docs, err := yqsem.ParseDocs(raw)
	if err != nil {
		return nil, fmt.Errorf("%w: %s: %w", ErrSpecUnreadable, specPath, err)
	}
	if len(docs) == 0 {
		return nil, nil
	}
	return docs[0], nil
}

// Driver reports the driver a domain's cluster spec declares (`kind: Lo` →
// "lo"). Deploy-only domains (deploy.lok8s.yaml, no cluster spec) report
// "deploy"; a missing domain dir or unreadable spec returns an error.
// Both spec names count only as files, not as directories (bash `[[ -f ]]`
// in domain::driver): a directory named cluster.lok8s.yaml is no cluster
// spec, so a deploy.lok8s.yaml beside it makes a deploy domain.
func Driver(clustersDir, domain string) (string, error) {
	clusterYAML := filepath.Join(clustersDir, domain, "cluster.lok8s.yaml")
	if !fsutil.FileExists(clusterYAML) {
		if fsutil.FileExists(filepath.Join(clustersDir, domain, "deploy.lok8s.yaml")) {
			return "deploy", nil
		}
		return "", ErrNoDriver
	}
	return SpecDriver(clusterYAML, "")
}

// RequireDriver gates a driver-specific operation on the resolved domain
// actually using that driver, failing with an actionable message naming the
// mismatch. what names the operation (e.g. "registry management").
//
// The layout check runs first. CheckSpecLayout refuses a cluster spec with
// a `---` line after the content (a second document, also an empty one),
// more than one `---` line before the content (an empty document before
// the spec), or content after a `...` end line. Its line names the cause
// and the lines to remove (the line `lo provision` prints), not "no
// readable spec". A missing or unreadable spec, and a directory in its
// place, pass that check and get the driver check below. Bash twin:
// domain::require_driver.
func RequireDriver(want, clustersDir, domain, what string, errTo io.Writer) error {
	if what == "" {
		what = "this operation"
	}
	if err := CheckSpecLayout(filepath.Join(clustersDir, domain, "cluster.lok8s.yaml"), errTo); err != nil {
		return err
	}
	got, err := Driver(clustersDir, domain)
	if err != nil {
		ui.RawErrorTo(errTo, "domain '%s' has no readable cluster/deploy spec under clusters/ — cannot run %s", domain, what)
		return fmt.Errorf("domain %s: no readable spec", domain)
	}
	if got != want {
		ui.RawErrorTo(errTo, "domain '%s' uses the '%s' driver — %s is a '%s'-driver (local cluster) feature.", domain, got, what, want)
		fmt.Fprintf(errTo, "       Pass --domain <a-%s-domain> or switch with 'lo use <domain>'.\n", want)
		return fmt.Errorf("domain %s: driver %s, want %s", domain, got, want)
	}
	return nil
}
