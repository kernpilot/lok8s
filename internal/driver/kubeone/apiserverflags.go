package kubeone

// apiserverflags.go ports the spec.controlPlane.apiServer.flags half of
// drivers/kubeone/config (kubeone::_apiserver_flags_read,
// kubeone::_inject_apiserver_flags): each entry becomes an entry of
// KubeOne's controlPlaneComponents.apiServer.flags, and KubeOne gives it to
// kube-apiserver on every control plane. KubeOne applies these flags after
// its own flags, so a flag here wins over the value that KubeOne sets.

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"

	"gopkg.in/yaml.v3"

	"github.com/kernpilot/lok8s/internal/ui"
	"github.com/kernpilot/lok8s/internal/yqsem"
)

// apiServerFlagsField is the spec field, as the messages name it.
const apiServerFlagsField = "spec.controlPlane.apiServer.flags"

// apiServerFlagNameRe is the form of a flag name: lowercase letters, digits
// and hyphens, with no hyphen at the start or at the end. A name with its
// leading dashes (--etcd-servers) does not match. The bash twin puts the
// name into a yq expression, and this form keeps it safe there.
var apiServerFlagNameRe = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]*[a-z0-9])?$`)

// apiServerFlag is one checked flag: the name without dashes and the value
// as text.
type apiServerFlag struct{ name, value string }

// readAPIServerFlags checks spec.controlPlane.apiServer.flags (bash:
// kubeone::_apiserver_flags_read; the same checks, in the same order, with
// the same text). It returns the flags in document order. It returns no
// flag when a field on the path is absent or null, or when the flags are an
// empty mapping. A bad field, name or value prints an error that names it
// and the fix. Provision calls it before the infrastructure step, so a typo
// fails fast; the merge calls it again.
func (d *Driver) readAPIServerFlags(clusterYAML string) ([]apiServerFlag, error) {
	stderr := d.stderr()
	fail := func(cause error, format string, args ...any) error {
		msg := fmt.Sprintf(format, args...)
		ui.ErrorTo(stderr, "%s", msg)
		if cause != nil {
			return ui.Handled(fmt.Errorf("kubeone: %s: %w", msg, cause))
		}
		return ui.Handled(fmt.Errorf("kubeone: %s", msg))
	}

	spec := yqsem.Load(clusterYAML)
	if !spec.OK() {
		return nil, fail(spec.Err, "apiserver flags: cannot read %s", clusterYAML)
	}
	// The hops to the flags, one by one, as the bash reads each (yqHopTag).
	// Each hop must be a mapping, or absent or null: then there are no
	// flags. A hop that is an alias is the node that it names, and each
	// read follows a merge key (<<) with the merge rule of the YAML spec.
	path := []string{"spec"}
	var node *yaml.Node
	for _, hop := range []string{"controlPlane", "apiServer", "flags"} {
		path = append(path, hop)
		tag, n, err := yqHopTag(spec.Root, path...)
		if err != nil {
			return nil, fail(err, "apiserver flags: cannot read %s", clusterYAML)
		}
		if tag == "!!null" {
			return nil, nil
		}
		if tag != "!!map" {
			return nil, fail(nil, "apiserver flags: %s in %s is not a mapping. Set %s to a mapping of kube-apiserver flag names to values.", strings.Join(path, "."), clusterYAML, apiServerFlagsField)
		}
		node = n
		if hop != "apiServer" {
			continue
		}
		// The fields of spec.controlPlane.apiServer, read as the bash reads
		// them (spec::read_keys): flags is the only one. A merge key (<<)
		// can bring it in; the check does not read the fields of the
		// mappings that a merge key names.
		keys, err := yqsem.ReadKeys(n)
		if err != nil {
			return nil, fail(nil, "apiserver flags: cannot read the fields of spec.controlPlane.apiServer in %s", clusterYAML)
		}
		for _, key := range keys {
			if key != "flags" && key != "<<" {
				return nil, fail(nil, "apiserver flags: spec.controlPlane.apiServer.%s in %s is not a known field. Use flags.", key, clusterYAML)
			}
		}
	}

	// The flag names, read as the bash reads them (spec::read_keys): a name
	// that is not a scalar, a name with a control character and a name
	// twice stop here.
	names, err := yqsem.ReadKeys(node)
	if err != nil {
		return nil, fail(nil, "apiserver flags: cannot read the flag names of %s in %s", apiServerFlagsField, clusterYAML)
	}
	flags := make([]apiServerFlag, 0, len(names))
	for i, name := range names {
		field := apiServerFlagsField + "." + name
		switch {
		case !apiServerFlagNameRe.MatchString(name):
			return nil, fail(nil, "apiserver flags: %s in %s is not a valid flag name. Write the name without the leading dashes, in lowercase letters, digits and hyphens, for example shutdown-delay-duration.", field, clusterYAML)
		case name == "feature-gates":
			return nil, fail(nil, "apiserver flags: %s in %s is not supported. This field does not set feature gates, and KubeOne refuses the feature-gates flag here. Remove the flag.", field, clusterYAML)
		case name == "encryption-provider-config":
			return nil, fail(nil, "apiserver flags: %s in %s is not supported. KubeOne sets this flag for the encryption of Secrets at rest (features.encryptionProviders in the KubeOne template), and a flag here conflicts with it.", field, clusterYAML)
		case name == "authentication-config":
			return nil, fail(nil, "apiserver flags: %s in %s is not supported. Use spec.oidc for the OIDC settings: the driver cannot put an authentication config file on each control plane, and kube-apiserver refuses the flag next to the OIDC flags of spec.oidc.", field, clusterYAML)
		case strings.HasPrefix(name, "oidc-"):
			return nil, fail(nil, "apiserver flags: %s in %s is not supported. Use spec.oidc for the OIDC settings: the driver gives spec.oidc to KubeOne, and a flag here conflicts with it.", field, clusterYAML)
		case strings.HasPrefix(name, "audit-"):
			return nil, fail(nil, "apiserver flags: %s in %s is not supported. Use spec.auditLog for the audit log settings: the driver gives spec.auditLog to KubeOne, and a flag here conflicts with it.", field, clusterYAML)
		}
		// The value as the file writes it: yq's tag does not follow an
		// alias, so an alias has no tag. node is the mapping itself (an
		// alias at the hop is resolved), so its values are as written.
		v := node.Content[2*i+1]
		tag := v.Tag
		if v.Kind == yaml.AliasNode {
			tag = ""
		}
		switch tag {
		case "!!null":
			return nil, fail(nil, "apiserver flags: %s in %s has no value. Set a value, or remove the flag.", field, clusterYAML)
		case "":
			return nil, fail(nil, "apiserver flags: %s in %s is an alias (*name). Write the value out in full.", field, clusterYAML)
		case "!!map", "!!seq":
			return nil, fail(nil, "apiserver flags: %s in %s is not a single value (found %s). Set it to one text, number or boolean.", field, clusterYAML, tag)
		}
		// A line end, a tab or a NUL: kube-apiserver takes the value of a
		// flag on one line, and bash cannot hold a NUL.
		if yqsem.HasControl(v.Value) {
			return nil, fail(nil, "apiserver flags: the value of %s in %s has a control character, for example a line end or a tab. Write the value on one line.", field, clusterYAML)
		}
		flags = append(flags, apiServerFlag{name: name, value: v.Value})
	}
	return flags, nil
}

// yqHopTag is the read of a hop in the bash twin,
// `yq --yaml-fix-merge-anchor-to-spec -r '<path> | <_SPEC_HOP_NODE> | tag'`
// (utils/spec.sh), on the root of a loaded document, and the node at the
// path. yq reads a missing key, and each key under a null, as null
// ("!!null"). It reads nothing through a scalar that is not null (the tag is
// then empty), and it cannot read a key of a list (an error). An alias on
// the path is followed: _SPEC_HOP_NODE resolves an alias at the end of the
// path (explode(.) of the alias only), and the returned node is the node
// that the alias names. Its keys and values stay as written. Each key is
// read through the merge keys (<<) of its mapping (yqsem.MapGetMergedNode:
// a key of the mapping wins over a merged key, and in a merge list the
// first mapping wins). A merge cycle is an error; yq recurses on it until
// it fails.
func yqHopTag(root *yaml.Node, path ...string) (string, *yaml.Node, error) {
	n := root
	for _, key := range path {
		p := yqsem.Deref(n)
		switch {
		case p == nil || p.Kind == 0 || (p.Kind == yaml.ScalarNode && p.Tag == "!!null"):
			return "!!null", nil, nil
		case p.Kind == yaml.MappingNode:
			v, _, err := yqsem.MapGetMergedNode(p, key)
			if err != nil {
				return "", nil, err
			}
			if v == nil {
				return "!!null", nil, nil
			}
			n = v
		case p.Kind == yaml.SequenceNode:
			return "", nil, errors.New("a list on the way to " + key)
		default:
			return "", nil, nil
		}
	}
	if n = yqsem.Deref(n); n == nil {
		return "!!null", nil, nil
	}
	return n.Tag, n, nil
}

// injectAPIServerFlags merges spec.controlPlane.apiServer.flags into the
// manifest as controlPlaneComponents.apiServer.flags. Each value lands as a
// string: KubeOne reads a map of strings. A flag that the template already
// has gets the value of the spec; the other flags of the template stay.
// No-op without flags: the manifest stays as it is.
func (d *Driver) injectAPIServerFlags(manifest, clusterYAML string) error {
	flags, err := d.readAPIServerFlags(clusterYAML)
	if err != nil || len(flags) == 0 {
		return err
	}
	// Name the cause, as the audit log merge does: a manifest lok8s cannot
	// read is a permission problem, one it cannot parse is a template
	// problem, a write that fails is a disk or permission problem (bash:
	// the same three lines).
	fail := func(msg string, cause error) error {
		ui.ErrorTo(d.stderr(), "%s", msg)
		return ui.Handled(fmt.Errorf("kubeone: %s: %w", msg, cause))
	}
	dir := filepath.Dir(manifest)
	raw, err := os.ReadFile(manifest)
	if err != nil {
		return fail("apiserver flags: lok8s cannot read the rendered manifest in "+dir+". Check the permissions of the directory, then run lo provision again.", err)
	}
	doc, err := parseYAMLDoc(raw)
	if err != nil {
		return fail("apiserver flags: lok8s cannot parse the rendered manifest in "+dir+" as YAML. Check the KubeOne template (drivers/kubeone/cluster/core/kubeone.yaml), then run lo provision again.", err)
	}
	m := ensureMapPath(doc, "controlPlaneComponents", "apiServer", "flags")
	for _, f := range flags {
		setKey(m, f.name, strNode(f.value))
	}
	if err := saveYAMLDoc(manifest, doc); err != nil {
		return fail("apiserver flags: cannot write the manifest in "+dir+". Check the free disk space and the permissions of the directory, then run lo provision again.", err)
	}
	ui.DebugTo(d.stderr(), "apiserver flags: controlPlaneComponents.apiServer.flags injected (%d flags)", len(flags))
	return nil
}
