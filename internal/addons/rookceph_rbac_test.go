package addons

// rookceph_rbac_test.go — the render-level gate for the least-privilege
// patches in the rook-ceph addon. The addon strips rules from the Ceph CSI
// node plugin and controller plugin ClusterRoles with guarded JSON patches,
// gives the controller plugin a namespaced Role for the provisioner secrets
// and drops the COSI ClusterRoleBinding from the render; nothing else in the
// test matrix renders those patches, so a patch that silently stops matching
// (a renamed target, a reordered chart) would stay green.
//
// TestRookCephCSIRBACPatches runs the real `patches:` block of the addon's
// kustomization.yaml over committed fixtures of the chart's ClusterRoles at
// the pinned ceph-csi-drivers version, through internal/render (the pinned
// kustomize on core, in-process on lo-full), and asserts the effective roles
// as whole objects. The expected role names are derived from
// csi-drivers.yaml the way the chart derives them, so a dropped name pin
// fails the test. TestRookCephFixturesMatchChart re-renders the chart itself
// (khelm, online), diffs the fixtures against it and checks the addon as
// shipped; it runs on CI and on request (TESTING.md: LOK8S_ONLINE_TESTS).

import (
	"bufio"
	"context"
	"fmt"
	"maps"
	"os"
	"path/filepath"
	"reflect"
	"regexp"
	"slices"
	"sort"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/config"
	"github.com/kernpilot/lok8s/internal/render"
	"github.com/kernpilot/lok8s/internal/testutil"
	"gopkg.in/yaml.v3"
)

// TestMain lets the test binary act as the self-exec kustomize plugins on
// lo-full (the in-process plugin home points at THIS binary, exactly like
// `lo`: when kustomize execs …/chartrenderer/ChartRenderer for the chart
// re-render the binary must answer as khelm). On core DispatchPlugin is a
// no-op and the call falls through.
func TestMain(m *testing.M) {
	// The dry-run exec tests (dryrun_exec_test.go) link THIS binary as the
	// project's Secret plugin, on core and full alike.
	if handled, rc := secretPluginMain(os.Args, os.Stdout, os.Stderr); handled {
		os.Exit(rc)
	}
	if handled, rc := render.DispatchPlugin(context.Background(), os.Args, os.Stdin, os.Stdout, os.Stderr); handled {
		os.Exit(rc)
	}
	rc := m.Run()
	render.Cleanup()
	os.Exit(rc)
}

const (
	rookCephAddon    = "internal/assets/lok8s/addons/rook-ceph"
	rookCephKMSAddon = "internal/assets/lok8s/addons/rook-ceph-csi-kms"
	rookCephNS       = "rook-ceph"
	// onlineTestsEnv opts the chart re-render in outside CI (it downloads
	// the pinned chart).
	onlineTestsEnv = "LOK8S_ONLINE_TESTS"

	ctrlSecretsRole = "rook-ceph-csi-ctrlplugin-secrets"
	kmsRole         = "rook-ceph-csi-nodeplugin-kms-cr"
	// cosiSA is the Ceph COSI driver ServiceAccount the rook-ceph chart
	// binds cluster-wide; cosiFixture is that binding as the chart renders
	// it (header: how to refresh).
	cosiSA      = "objectstorage-provisioner"
	cosiFixture = "testdata/rook-ceph/cosi-clusterrolebinding.yaml"
)

// chartDrivers are the driver types the chart knows.
var chartDrivers = []string{"rbd", "cephfs", "nfs", "nvmeof"}

// nodeForbidden and ctrlForbidden are the API resources the patches strip
// on each side; no narrowed role may grant one of them. The controller
// plugin keeps tokenreviews (and subjectaccessreviews) create: no
// escalation path, and the snapshot-metadata sidecar needs them.
var (
	nodeForbidden = []string{"secrets", "configmaps", "serviceaccounts", "serviceaccounts/token", "tokenreviews"}
	ctrlForbidden = []string{"secrets", "configmaps", "serviceaccounts", "serviceaccounts/token"}
)

// rule builds a PolicyRule the way yaml.v3 decodes one into a generic map
// (sequences as []any), so expected and decoded rules compare with
// reflect.DeepEqual.
func rule(apiGroups, resources, verbs []string) map[string]any {
	return map[string]any{"apiGroups": toAny(apiGroups), "resources": toAny(resources), "verbs": toAny(verbs)}
}

func toAny(ss []string) []any {
	out := make([]any, len(ss))
	for i, s := range ss {
		out[i] = s
	}
	return out
}

var (
	secretsGLW = rule([]string{""}, []string{"secrets"}, []string{"get", "list", "watch"})
	configmaps = rule([]string{""}, []string{"configmaps"}, []string{"get"})
	saGet      = rule([]string{""}, []string{"serviceaccounts"}, []string{"get"})
	saToken    = rule([]string{""}, []string{"serviceaccounts/token"}, []string{"create"})
	tokenRev   = rule([]string{"authentication.k8s.io"}, []string{"tokenreviews"}, []string{"create"})
	kmsFive    = []map[string]any{secretsGLW, configmaps, saGet, saToken, tokenRev}
	kmsFour    = []map[string]any{secretsGLW, configmaps, saGet, saToken}
)

// plugin describes one ClusterRole family the addon patches: the chart's
// name suffix, its fixture, and per driver type the rules the patch must
// remove (nil: the driver is not patched on this side) and the count that
// must remain.
type plugin struct {
	name      string
	suffix    string
	fixture   string
	forbidden []string
	removed   map[string][]map[string]any
	kept      map[string]int
}

var plugins = []plugin{
	{
		name: "nodeplugin", suffix: "-nodeplugin-cr", fixture: "testdata/rook-ceph/nodeplugin-clusterroles.yaml",
		forbidden: nodeForbidden,
		removed:   map[string][]map[string]any{"rbd": kmsFive, "nvmeof": kmsFive, "cephfs": kmsFive, "nfs": nil},
		kept:      map[string]int{"rbd": 5, "nvmeof": 5, "cephfs": 4, "nfs": 1},
	},
	{
		name: "ctrlplugin", suffix: "-ctrlplugin-cr", fixture: "testdata/rook-ceph/ctrlplugin-clusterroles.yaml",
		forbidden: ctrlForbidden,
		removed: map[string][]map[string]any{
			"rbd": kmsFour, "nvmeof": kmsFour, "cephfs": kmsFour,
			"nfs": {rule([]string{""}, []string{"secrets"}, []string{"get"})},
		},
		kept: map[string]int{"rbd": 25, "nvmeof": 25, "cephfs": 23, "nfs": 18},
	},
}

// object is one Kubernetes object as a generic document. Doc has the
// metadata reduced to name (+ namespace), because the addon's label
// transformer adds labels the chart does not; Labels and Annotations keep
// the rest, so that a gate can still check them (rbacCheckMetadata).
type object struct {
	Kind, Name, Namespace string
	Labels, Annotations   map[string]string
	Doc                   map[string]any
}

// Rules returns the object's rules as generic maps.
func (o object) Rules() []map[string]any {
	seq, _ := o.Doc["rules"].([]any)
	rules := make([]map[string]any, 0, len(seq))
	for _, r := range seq {
		m, _ := r.(map[string]any)
		rules = append(rules, m)
	}
	return rules
}

// objKey is the key of an object in the map of decodeObjects: kind/name
// for a cluster-scoped object, kind/namespace/name for a namespaced one.
// Two objects of one kind and name in two namespaces get two keys.
func objKey(kind, ns, name string) string {
	if ns == "" {
		return kind + "/" + name
	}
	return kind + "/" + ns + "/" + name
}

// decodeObjects returns every object of a multi-document stream, keyed by
// objKey, with the metadata of Doc reduced to the name and the namespace
// (the addons' label transformers add labels the charts do not) and the
// labels and annotations in their own fields. decodeDocs fails the test on
// a decode error and on a key that comes twice.
func decodeObjects(t *testing.T, stream []byte) map[string]object {
	t.Helper()
	objs := map[string]object{}
	for _, d := range decodeDocs(t, stream) {
		meta, _ := d.Doc["metadata"].(map[string]any)
		name, _ := meta["name"].(string)
		ns, _ := meta["namespace"].(string)
		m := map[string]any{"name": name}
		if ns != "" {
			m["namespace"] = ns
		}
		d.Doc["metadata"] = m
		objs[d.Key] = object{
			Kind: d.Kind, Name: name, Namespace: ns, Doc: d.Doc,
			Labels: stringMap(meta["labels"]), Annotations: stringMap(meta["annotations"]),
		}
	}
	return objs
}

// stringMap returns a decoded labels or annotations map as strings (a
// value that is not a string keeps its YAML text, so a compare still sees
// it); a missing map is empty.
func stringMap(v any) map[string]string {
	m, _ := v.(map[string]any)
	out := make(map[string]string, len(m))
	for k, val := range m {
		if s, ok := val.(string); ok {
			out[k] = s
		} else {
			out[k] = fmt.Sprint(val)
		}
	}
	return out
}

// clusterRoles filters decoded objects to the ClusterRoles with a suffix.
func clusterRoles(objs map[string]object, suffix string) map[string]object {
	out := map[string]object{}
	for _, o := range objs {
		if o.Kind == "ClusterRole" && strings.HasSuffix(o.Name, suffix) {
			out[o.Name] = o
		}
	}
	return out
}

func sortedKeys[V any](m map[string]V) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
}

// canon is the canonical text of a generic document (yaml.v3 sorts map
// keys), used to compare rules as sets and to print diffs.
func canon(t *testing.T, doc any) string {
	t.Helper()
	out, err := yaml.Marshal(doc)
	if err != nil {
		t.Fatal(err)
	}
	return string(out)
}

func ruleSet(t *testing.T, rules []map[string]any) []string {
	t.Helper()
	set := make([]string, 0, len(rules))
	for _, r := range rules {
		set = append(set, canon(t, r))
	}
	sort.Strings(set)
	return set
}

// fixtureChartVersion reads the `# chart: <chart> <version>` header line
// of a fixture.
func fixtureChartVersion(t *testing.T, path, chart string) string {
	t.Helper()
	f, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	re := regexp.MustCompile(`^# chart: ` + regexp.QuoteMeta(chart) + ` (\S+)$`)
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		if m := re.FindStringSubmatch(sc.Text()); m != nil {
			return m[1]
		}
	}
	t.Fatalf("%s: no `# chart: %s <version>` header line", path, chart)
	return ""
}

// csiDrivers is the part of csi-drivers.yaml the test reads.
type csiDrivers struct {
	Chart   string `yaml:"chart"`
	Version string `yaml:"version"`
	Values  struct {
		Drivers map[string]struct {
			Name    string `yaml:"name"`
			Enabled bool   `yaml:"enabled"`
		} `yaml:"drivers"`
	} `yaml:"values"`
}

func readCSIDrivers(t *testing.T, addon string) csiDrivers {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join(addon, "csi-drivers.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	var spec csiDrivers
	if err := yaml.Unmarshal(raw, &spec); err != nil {
		t.Fatal(err)
	}
	if spec.Chart != "ceph-csi-drivers" || spec.Version == "" {
		t.Fatalf("csi-drivers.yaml: chart=%q version=%q", spec.Chart, spec.Version)
	}
	return spec
}

// normalizeDriverName is the chart's helper of the same name
// (_helpers.tpl: lower-case, "." -> "-").
func normalizeDriverName(name string) string {
	return strings.ReplaceAll(strings.ToLower(name), ".", "-")
}

// expectedNames derives, per chart driver type, the normalized driver names
// the chart renders for this addon: the name pinned in csi-drivers.yaml (or
// the chart default when none is pinned) and the chart default itself, which
// a fork of the addon can keep. The chart appends -nodeplugin-cr,
// -ctrlplugin-cr, -nodeplugin-sa, -ctrlplugin-sa to them.
func expectedNames(spec csiDrivers) map[string]string {
	names := map[string]string{} // normalized name -> driver type
	for _, typ := range chartDrivers {
		def := typ + ".csi.ceph.com"
		pinned := spec.Values.Drivers[typ].Name
		if pinned == "" {
			pinned = def
		}
		for _, n := range []string{pinned, def} {
			names[normalizeDriverName(n)] = typ
		}
	}
	return names
}

// withSuffix maps expectedNames to object names.
func withSuffix(names map[string]string, suffix string) map[string]string {
	out := map[string]string{}
	for n, typ := range names {
		out[n+suffix] = typ
	}
	return out
}

// patchEntry is one entry of the kustomization's patches block.
type patchEntry struct {
	Target struct {
		Kind string `yaml:"kind"`
		Name string `yaml:"name"`
	} `yaml:"target"`
	Patch string `yaml:"patch"`
}

// patchesNode returns the `patches:` mapping value of the addon's
// kustomization.yaml, untouched, and its decoded entries.
func patchesNode(t *testing.T, addon string) (*yaml.Node, []patchEntry) {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join(addon, "kustomization.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	var root yaml.Node
	if err := yaml.Unmarshal(raw, &root); err != nil {
		t.Fatal(err)
	}
	doc := root.Content[0]
	for i := 0; i+1 < len(doc.Content); i += 2 {
		if doc.Content[i].Value == "patches" {
			var entries []patchEntry
			if err := doc.Content[i+1].Decode(&entries); err != nil {
				t.Fatal(err)
			}
			return doc.Content[i+1], entries
		}
	}
	t.Fatal("kustomization.yaml: no patches: block")
	return nil, nil
}

// clusterRoleTargets compiles the ClusterRole targets (kustomize treats the
// name as a regular expression; the addon anchors it) and returns the
// `$patch: delete` entries by kind/name.
func clusterRoleTargets(t *testing.T, entries []patchEntry) (targets []*regexp.Regexp, deletes map[string]bool) {
	t.Helper()
	deletes = map[string]bool{}
	for _, e := range entries {
		if strings.Contains(e.Patch, "$patch: delete") {
			// A delete needs a target: without one kustomize fails when the
			// object is absent from the render. The body must name the same
			// object.
			var obj struct {
				Kind     string `yaml:"kind"`
				Metadata struct {
					Name string `yaml:"name"`
				} `yaml:"metadata"`
			}
			if err := yaml.Unmarshal([]byte(e.Patch), &obj); err != nil {
				t.Fatal(err)
			}
			if e.Target.Kind != obj.Kind || e.Target.Name != "^"+obj.Metadata.Name+"$" {
				t.Fatalf("$patch: delete for %s/%s has target %+v, want the same object, anchored", obj.Kind, obj.Metadata.Name, e.Target)
			}
			deletes[obj.Kind+"/"+obj.Metadata.Name] = true
			continue
		}
		if e.Target.Kind != "ClusterRole" {
			t.Fatalf("patch target kind %q, want ClusterRole", e.Target.Kind)
		}
		if !strings.HasPrefix(e.Target.Name, "^") || !strings.HasSuffix(e.Target.Name, "$") {
			t.Fatalf("patch target %q is not anchored", e.Target.Name)
		}
		targets = append(targets, regexp.MustCompile(e.Target.Name))
	}
	return targets, deletes
}

// requireRenderToolchain skips (fails on CI) when core would exec a
// kustomize that is not installed.
func requireRenderToolchain(t *testing.T, root string, what string) {
	t.Helper()
	if render.InProcessAvailable() {
		return
	}
	bin := filepath.Join(root, ".bin", "kustomize")
	if info, err := os.Stat(bin); err != nil || info.Mode()&0o111 == 0 {
		msg := "pinned kustomize not installed under .bin (b install): " + what + " skipped"
		if os.Getenv("CI") != "" {
			t.Fatalf("%s; on CI the toolchain must be installed before the Go tests (ci.yml: Install toolchain), the gate must not skip", msg)
		}
		t.Skip(msg)
	}
}

func projectPaths(root string) *config.Paths {
	return &config.Paths{Base: root, Bin: filepath.Join(root, ".bin")}
}

// renderPatched applies the addon's patches block to the fixtures through
// the render pipeline and returns the objects by kind/name.
func renderPatched(t *testing.T, root string, fixtures [][]byte, patches *yaml.Node) map[string]object {
	t.Helper()
	return decodeObjects(t, renderPatchedStream(t, root, fixtures, patches))
}

// renderPatchedStream is renderPatched without the decode: the rendered
// stream as it is, labels included.
func renderPatchedStream(t *testing.T, root string, fixtures [][]byte, patches *yaml.Node) []byte {
	t.Helper()
	rendered, err := renderPatchedErr(t, root, fixtures, patches)
	if err != nil {
		t.Fatalf("render of the patched fixtures failed: %v", err)
	}
	return rendered
}

// renderPatchedErr is renderPatchedStream for a render that can fail: it
// returns the error, with the stderr text of the render in it, so that a
// gate can assert why a render fails.
func renderPatchedErr(t *testing.T, root string, fixtures [][]byte, patches *yaml.Node) ([]byte, error) {
	t.Helper()
	dir := t.TempDir()
	var resources []*yaml.Node
	for i, fx := range fixtures {
		name := "fixture" + string(rune('a'+i)) + ".yaml"
		if err := os.WriteFile(filepath.Join(dir, name), fx, 0o644); err != nil {
			t.Fatal(err)
		}
		resources = append(resources, &yaml.Node{Kind: yaml.ScalarNode, Value: name})
	}
	kz := &yaml.Node{Kind: yaml.MappingNode, Content: []*yaml.Node{
		{Kind: yaml.ScalarNode, Value: "apiVersion"}, {Kind: yaml.ScalarNode, Value: "kustomize.config.k8s.io/v1beta1"},
		{Kind: yaml.ScalarNode, Value: "kind"}, {Kind: yaml.ScalarNode, Value: "Kustomization"},
		{Kind: yaml.ScalarNode, Value: "resources"}, {Kind: yaml.SequenceNode, Content: resources},
		{Kind: yaml.ScalarNode, Value: "patches"}, patches,
	}}
	out, err := yaml.Marshal(kz)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "kustomization.yaml"), out, 0o644); err != nil {
		t.Fatal(err)
	}
	var stderr strings.Builder
	rendered, err := render.Build(context.Background(), dir, render.Options{Paths: projectPaths(root), Stderr: &stderr})
	if err != nil {
		return nil, fmt.Errorf("%w\n%s", err, stderr.String())
	}
	return rendered, nil
}

// readObjects decodes one YAML file of the addon.
func readObjects(t *testing.T, path string) map[string]object {
	t.Helper()
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return decodeObjects(t, raw)
}

// stringsOf returns the strings of a decoded YAML sequence (a rule's
// resources, verbs, ...); other values are skipped.
func stringsOf(v any) []string {
	seq, _ := v.([]any)
	out := make([]string, 0, len(seq))
	for _, s := range seq {
		if str, ok := s.(string); ok {
			out = append(out, str)
		}
	}
	return out
}

// resourcesOf returns a rule's resources.
func resourcesOf(r map[string]any) []string { return stringsOf(r["resources"]) }

// grantsForbidden reports whether a rule grants one of the forbidden
// resources.
func grantsForbidden(r map[string]any, forbidden []string) bool {
	return slices.ContainsFunc(resourcesOf(r), func(res string) bool { return slices.Contains(forbidden, res) })
}

// cosiBindings returns every ClusterRoleBinding whose subjects name the
// COSI ServiceAccount in the Rook namespace, by subject and not by name:
// an upstream rename must not slip past the delete patch.
func cosiBindings(objs map[string]object) []object {
	var out []object
	for _, k := range sortedKeys(objs) {
		o := objs[k]
		if o.Kind != "ClusterRoleBinding" {
			continue
		}
		seq, _ := o.Doc["subjects"].([]any)
		for _, s := range seq {
			m, _ := s.(map[string]any)
			if m["kind"] == "ServiceAccount" && m["name"] == cosiSA && m["namespace"] == rookCephNS {
				out = append(out, o)
				break
			}
		}
	}
	return out
}

// withoutAddedLabels returns copies of objs without the labels that the
// addon's kustomization adds: a label goes only when its key and its value
// are a pair of added. Every other label stays (the chart's own labels,
// and a label with an added key but another value), so that a compare
// against an upstream fixture still sees it. The input objects do not
// change.
func withoutAddedLabels(objs []object, added map[string]string) []object {
	var out []object
	for _, o := range objs {
		labels := make(map[string]string, len(o.Labels))
		for k, v := range o.Labels {
			if a, ok := added[k]; ok && a == v {
				continue
			}
			labels[k] = v
		}
		o.Labels = labels
		out = append(out, o)
	}
	return out
}

// sameObjects reports whether a and b hold equal objects in the same
// order: the kind, the name, the namespace, the labels, the annotations
// and the document (the subjects and the roleRef of a binding). An empty
// map equals a missing one.
func sameObjects(a, b []object) bool {
	return slices.EqualFunc(a, b, func(x, y object) bool {
		return x.Kind == y.Kind && x.Name == y.Name && x.Namespace == y.Namespace &&
			maps.Equal(x.Labels, y.Labels) && maps.Equal(x.Annotations, y.Annotations) &&
			reflect.DeepEqual(x.Doc, y.Doc)
	})
}

// matchFixture compares rendered objects with an upstream fixture: the
// render without the labels of the addon's kustomization (added) must
// equal the fixture as whole objects (sameObjects). The fixture keeps the
// chart's own labels and none of the added ones. It returns the render as
// compared.
func matchFixture(rendered, fixture []object, added map[string]string) ([]object, bool) {
	got := withoutAddedLabels(rendered, added)
	return got, sameObjects(got, fixture)
}

// roleRefName returns a binding's roleRef name.
func roleRefName(b object) string {
	ref, _ := b.Doc["roleRef"].(map[string]any)
	n, _ := ref["name"].(string)
	return n
}

// subjectNames returns the ServiceAccount subject names of a binding, all
// of which must live in the Rook namespace.
func subjectNames(t *testing.T, b object) []string {
	t.Helper()
	seq, _ := b.Doc["subjects"].([]any)
	var names []string
	for _, s := range seq {
		m, _ := s.(map[string]any)
		if m["kind"] != "ServiceAccount" || m["namespace"] != rookCephNS {
			t.Errorf("%s/%s: subject %v is not a ServiceAccount in %s", b.Kind, b.Name, m, rookCephNS)
		}
		n, _ := m["name"].(string)
		names = append(names, n)
	}
	sort.Strings(names)
	return names
}

// ctrlplugin SA names for every expected driver name, sorted.
func ctrlpluginSANames(names map[string]string) []string {
	var out []string
	for n := range names {
		out = append(out, n+"-ctrlplugin-sa")
	}
	sort.Strings(out)
	return out
}

// checkPluginRoles asserts, for one plugin family, that roles (the effective
// render) equals the fixture with exactly the expected rules removed.
func checkPluginRoles(t *testing.T, p plugin, names map[string]string, fixture, roles map[string]object, kms []string) {
	t.Helper()
	expected := withSuffix(names, p.suffix)
	for _, name := range sortedKeys(expected) {
		typ := expected[name]
		got, ok := roles[name]
		if !ok {
			t.Errorf("%s: missing from the render", name)
			continue
		}
		for _, r := range got.Rules() {
			if grantsForbidden(r, p.forbidden) {
				t.Errorf("%s still grants %s", name, canon(t, r))
			}
		}
		// The effective role is the fixture role with exactly the expected
		// rules removed, order and every other field untouched.
		removedSet := ruleSet(t, p.removed[typ])
		var kept []any
		var removed []map[string]any
		for _, r := range fixture[name].Rules() {
			if slices.Contains(removedSet, canon(t, r)) {
				removed = append(removed, r)
			} else {
				kept = append(kept, r)
			}
		}
		if rs := ruleSet(t, removed); !reflect.DeepEqual(rs, removedSet) {
			t.Errorf("%s: the fixture carries %d of the %d rules the patch must remove: %v", name, len(removed), len(p.removed[typ]), rs)
		}
		if len(kept) != p.kept[typ] {
			t.Errorf("%s: %d rules kept, want %d", name, len(kept), p.kept[typ])
		}
		wantDoc := maps.Clone(fixture[name].Doc)
		wantDoc["rules"] = kept
		if !reflect.DeepEqual(got.Doc, wantDoc) {
			t.Errorf("%s: effective ClusterRole\n got: %s\nwant: %s", name, canon(t, got.Doc), canon(t, wantDoc))
		}
		// The patches change rules only: the labels and annotations stay
		// those of the chart, and none of them grants through aggregation.
		if !maps.Equal(got.Labels, fixture[name].Labels) || !maps.Equal(got.Annotations, fixture[name].Annotations) {
			t.Errorf("%s: labels %v annotations %v, the fixture has labels %v annotations %v", name, got.Labels, got.Annotations, fixture[name].Labels, fixture[name].Annotations)
		}
		rbacCheckMetadata(t, got)
		// What the patch removed is what rook-ceph-csi-kms with `kms: [all]`
		// gives back: the node plugin's five rules exactly; the controller
		// plugin's four (it keeps tokenreviews). Not for nfs: it has no KMS, and its
		// cluster-wide `secrets get` is replaced by the namespaced Role.
		if p.removed[typ] == nil || typ == "nfs" {
			continue
		}
		for _, r := range removedSet {
			if !slices.Contains(kms, r) {
				t.Errorf("%s: removed rule is not restored by rook-ceph-csi-kms: %s", name, r)
			}
		}
	}
}

func TestRookCephCSIRBACPatches(t *testing.T) {
	t.Parallel()
	root := testutil.RepoRoot(t)
	addon := filepath.Join(root, rookCephAddon)
	spec := readCSIDrivers(t, addon)
	names := expectedNames(spec)
	patches, entries := patchesNode(t, addon)
	targets, deletes := clusterRoleTargets(t, entries)

	// The chart binds the COSI ServiceAccount cluster-wide (the fixture
	// proves the unpatched render carries such a binding); the patches
	// must leave no ClusterRoleBinding with that subject, whatever its
	// name. The delete patch itself is checked for shape only.
	cosiRaw, err := os.ReadFile(cosiFixture)
	if err != nil {
		t.Fatal(err)
	}
	cosiFx := cosiBindings(decodeObjects(t, cosiRaw))
	if len(cosiFx) == 0 {
		t.Fatalf("%s: no ClusterRoleBinding binds %s/%s", cosiFixture, rookCephNS, cosiSA)
	}
	if pin, fix := chartPinVersion(t, addon, "rook-ceph"), fixtureChartVersion(t, cosiFixture, "rook-ceph"); pin != fix {
		t.Fatalf("chart.yaml pins rook-ceph %s but %s was rendered from %s: refresh it (see its header)", pin, cosiFixture, fix)
	}
	if len(deletes) == 0 {
		t.Errorf("no $patch: delete entry in the patches block")
	}

	fixtures := map[string]map[string]object{}
	raws := [][]byte{cosiRaw}
	for _, p := range plugins {
		// The fixture is the chart output at the pinned version. A bump of
		// the pin without a refreshed fixture would test the patch against
		// stale rules, so the two versions must agree.
		if fix := fixtureChartVersion(t, p.fixture, "ceph-csi-drivers"); spec.Version != fix {
			t.Fatalf("csi-drivers.yaml pins ceph-csi-drivers %s but %s was rendered from %s: refresh it (see its header)", spec.Version, p.fixture, fix)
		}
		raw, err := os.ReadFile(p.fixture)
		if err != nil {
			t.Fatal(err)
		}
		raws = append(raws, raw)
		fixtures[p.name] = clusterRoles(decodeObjects(t, raw), p.suffix)

		// The role names come from csi-drivers.yaml the way the chart
		// derives them. The fixture must carry exactly those roles. Every
		// role the patch covers on this side must be matched by exactly
		// one target (a target the chart never emits is a silent no-op for
		// kustomize), every other role by none.
		expected := withSuffix(names, p.suffix)
		if got, want := sortedKeys(fixtures[p.name]), sortedKeys(expected); !reflect.DeepEqual(got, want) {
			t.Fatalf("%s fixture ClusterRoles %v, want (derived from csi-drivers.yaml) %v", p.name, got, want)
		}
		for _, n := range sortedKeys(expected) {
			matches := 0
			for _, re := range targets {
				if re.MatchString(n) {
					matches++
				}
			}
			wantMatches := 0
			if p.removed[expected[n]] != nil {
				wantMatches = 1
			}
			if matches != wantMatches {
				t.Errorf("%s: matched by %d patch targets, want %d", n, matches, wantMatches)
			}
		}
	}
	allNames := map[string]bool{}
	for _, p := range plugins {
		for n := range withSuffix(names, p.suffix) {
			allNames[n] = true
		}
	}
	for _, re := range targets {
		if !slices.ContainsFunc(sortedKeys(allNames), re.MatchString) {
			t.Errorf("patch target %s matches no expected ClusterRole", re)
		}
	}

	// The controller plugin's namespaced Secret access: `get` on Rook's
	// provisioner secrets by name, bound to every expected ctrlplugin
	// ServiceAccount.
	rbac := readObjects(t, filepath.Join(addon, "ctrlplugin-secrets-rbac.yaml"))
	role, ok := rbac[objKey("Role", rookCephNS, ctrlSecretsRole)]
	if !ok || role.Namespace != rookCephNS {
		t.Fatalf("Role %s missing or not in %s: %v", ctrlSecretsRole, rookCephNS, sortedKeys(rbac))
	}
	wantRule := map[string]any{
		"apiGroups": toAny([]string{""}), "resources": toAny([]string{"secrets"}),
		"resourceNames": toAny([]string{"rook-csi-rbd-provisioner", "rook-csi-cephfs-provisioner"}),
		"verbs":         toAny([]string{"get"}),
	}
	if rules := role.Rules(); len(rules) != 1 || !reflect.DeepEqual(rules[0], wantRule) {
		t.Errorf("Role %s rules\n got: %s\nwant: %s", ctrlSecretsRole, canon(t, rules), canon(t, []any{wantRule}))
	}
	binding, ok := rbac[objKey("RoleBinding", rookCephNS, ctrlSecretsRole)]
	if !ok || binding.Namespace != rookCephNS {
		t.Fatalf("RoleBinding %s missing or not in %s", ctrlSecretsRole, rookCephNS)
	}
	if ref, _ := binding.Doc["roleRef"].(map[string]any); ref["kind"] != "Role" || ref["name"] != ctrlSecretsRole {
		t.Errorf("RoleBinding roleRef = %v", ref)
	}
	if got, want := subjectNames(t, binding), ctrlpluginSANames(names); !reflect.DeepEqual(got, want) {
		t.Errorf("RoleBinding subjects %v, want (derived from csi-drivers.yaml) %v", got, want)
	}
	if raw, err := os.ReadFile(filepath.Join(addon, "kustomization.yaml")); err != nil || !strings.Contains(string(raw), "- ctrlplugin-secrets-rbac.yaml") {
		t.Errorf("kustomization.yaml does not list ctrlplugin-secrets-rbac.yaml as a resource")
	}

	// rook-ceph-csi-kms with `kms: [all]` binds its ClusterRole to the node
	// plugin AND the controller plugin ServiceAccount of the rbd driver.
	// kmsAllFixture is what `all` renders (TestRookCephCSIKMSOptions).
	kmsObjs := readObjects(t, kmsAllFixture)
	kmsCR, ok := kmsObjs["ClusterRole/"+kmsRole]
	if !ok {
		t.Fatalf("rook-ceph-csi-kms: ClusterRole %s missing", kmsRole)
	}
	kms := ruleSet(t, kmsCR.Rules())
	if !reflect.DeepEqual(kms, ruleSet(t, kmsFive)) {
		t.Errorf("rook-ceph-csi-kms rules %v, want the five node plugin rules", kms)
	}
	var kmsCRB object
	for _, o := range kmsObjs {
		if o.Kind == "ClusterRoleBinding" {
			kmsCRB = o
		}
	}
	if got, want := subjectNames(t, kmsCRB), []string{"rook-ceph-rbd-csi-ceph-com-ctrlplugin-sa", "rook-ceph-rbd-csi-ceph-com-nodeplugin-sa"}; !reflect.DeepEqual(got, want) {
		t.Errorf("rook-ceph-csi-kms subjects %v, want %v", got, want)
	}
	if t.Failed() {
		t.FailNow()
	}

	requireRenderToolchain(t, root, "the rook-ceph RBAC render gate")
	rendered := renderPatched(t, root, raws, patches)
	for _, p := range plugins {
		checkPluginRoles(t, p, names, fixtures[p.name], clusterRoles(rendered, p.suffix), kms)
	}
	for _, b := range cosiBindings(rendered) {
		t.Errorf("ClusterRoleBinding/%s still binds %s/%s to ClusterRole %s after the patches", b.Name, rookCephNS, cosiSA, roleRefName(b))
	}
}

// TestRookCephFixturesMatchChart re-renders the pinned chart through the
// addon's own generator (khelm, so it downloads the chart) and diffs both
// fixtures against it as whole objects: the version header alone would let
// a fixture drift from what the chart really renders. It follows the fixture
// headers' recipe: the addon with its patches removed, every chart driver
// enabled, once with the addon's pinned driver names and once with the
// chart defaults. A third render is the addon exactly as shipped, which
// proves the COSI binding is gone, the Role and RoleBinding are in, and the
// rbd roles are narrowed end to end.
func TestRookCephFixturesMatchChart(t *testing.T) {
	t.Parallel()
	if os.Getenv("CI") == "" && os.Getenv(onlineTestsEnv) == "" {
		t.Skipf("downloads the pinned chart: runs on CI, or with %s=1", onlineTestsEnv)
	}
	root := testutil.RepoRoot(t)
	requireRenderToolchain(t, root, "the rook-ceph fixture gate")
	if !render.InProcessAvailable() {
		plugin := filepath.Join(config.KustomizePluginHome(projectPaths(root)), "khelm.mgoltzsche.github.com", "v2", "chartrenderer", "ChartRenderer")
		if _, err := os.Stat(plugin); err != nil {
			t.Fatalf("khelm exec plugin missing at %s (b install): the fixture gate cannot render the chart", plugin)
		}
	}
	addon := filepath.Join(root, rookCephAddon)
	names := expectedNames(readCSIDrivers(t, addon))

	renderCopy := func(mutate func(dir string)) map[string]object {
		dir := t.TempDir()
		if err := copyTree(addon, dir); err != nil {
			t.Fatal(err)
		}
		mutate(dir)
		var stderr strings.Builder
		out, err := render.Build(context.Background(), dir, render.Options{
			Paths:      projectPaths(root),
			EnableExec: true,
			Env:        []string{"KHELM_TRUST_ANY_REPO=true"},
			Stderr:     &stderr,
		})
		if err != nil {
			t.Fatalf("chart render failed: %v\n%s", err, stderr.String())
		}
		return decodeObjects(t, out)
	}

	chart := map[string]object{}
	for _, defaults := range []bool{false, true} {
		maps.Copy(chart, renderCopy(func(dir string) {
			stripPatches(t, filepath.Join(dir, "kustomization.yaml"))
			enableDrivers(t, filepath.Join(dir, "csi-drivers.yaml"), defaults)
		}))
	}
	for _, p := range plugins {
		raw, err := os.ReadFile(p.fixture)
		if err != nil {
			t.Fatal(err)
		}
		fixture := clusterRoles(decodeObjects(t, raw), p.suffix)
		got := clusterRoles(chart, p.suffix)
		if !reflect.DeepEqual(sortedKeys(got), sortedKeys(fixture)) {
			t.Fatalf("%s: chart renders %v, fixture has %v", p.name, sortedKeys(got), sortedKeys(fixture))
		}
		expected := withSuffix(names, p.suffix)
		for n, cr := range got {
			if !reflect.DeepEqual(cr.Doc, fixture[n].Doc) {
				t.Errorf("%s: the chart renders\n%s\nbut the fixture has\n%s\nrefresh %s", n, canon(t, cr.Doc), canon(t, fixture[n].Doc), p.fixture)
			}
			// A chart bump must not grow an unpatched role into the removed
			// set unnoticed.
			if p.removed[expected[n]] != nil {
				continue
			}
			for _, r := range cr.Rules() {
				if grantsForbidden(r, p.forbidden) {
					t.Errorf("%s: the chart now grants %s to a driver the addon does not patch", n, canon(t, r))
				}
			}
		}
	}

	// The COSI binding: the unpatched chart renders exactly the fixture's,
	// the chart's own labels included. The labels of the addon's
	// kustomization are not in the fixture: the compare drops them from the
	// render (TestRookCephFixtureCompareDropsOnlyAddedLabels).
	cosiRaw, err := os.ReadFile(cosiFixture)
	if err != nil {
		t.Fatal(err)
	}
	cosiFx := cosiBindings(decodeObjects(t, cosiRaw))
	if got, ok := matchFixture(cosiBindings(chart), cosiFx, kustomizationLabels(t, addon)); !ok {
		t.Errorf("the chart binds %s/%s with\n%s\nbut the fixture has\n%s\nrefresh %s", rookCephNS, cosiSA, canon(t, got), canon(t, cosiFx), cosiFixture)
	}

	// The addon as shipped: no binding of the COSI ServiceAccount, by
	// subject; the ClusterRole it referred to stays (only the binding goes).
	shipped := renderCopy(func(string) {})
	checkCSIOperator(t, root, shipped, readCSIDrivers(t, addon).Version)
	for _, b := range cosiBindings(shipped) {
		t.Errorf("the shipped render still binds %s/%s through ClusterRoleBinding/%s (roleRef %s)", rookCephNS, cosiSA, b.Name, roleRefName(b))
	}
	for _, b := range cosiFx {
		if _, ok := shipped["ClusterRole/"+roleRefName(b)]; !ok {
			t.Errorf("the shipped render lost ClusterRole/%s (only the binding is deleted)", roleRefName(b))
		}
	}
	for _, k := range []string{objKey("Role", rookCephNS, ctrlSecretsRole), objKey("RoleBinding", rookCephNS, ctrlSecretsRole)} {
		if o, ok := shipped[k]; !ok || o.Namespace != rookCephNS {
			t.Errorf("the shipped render lacks %s in %s", k, rookCephNS)
		}
	}
	for _, p := range plugins {
		name := "rook-ceph-rbd-csi-ceph-com" + p.suffix
		got, ok := shipped["ClusterRole/"+name]
		if !ok {
			t.Errorf("the shipped render lacks ClusterRole/%s", name)
			continue
		}
		if n := len(got.Rules()); n != p.kept["rbd"] {
			t.Errorf("%s: %d rules in the shipped render, want %d", name, n, p.kept["rbd"])
		}
		for _, r := range got.Rules() {
			if grantsForbidden(r, p.forbidden) {
				t.Errorf("%s still grants %s in the shipped render", name, canon(t, r))
			}
		}
	}
}

const (
	// csiOperatorDeployment is the Deployment of the ceph-csi-operator
	// subchart: its fullname (rook-ceph sets fullnameOverride ceph-csi) and
	// -controller-manager. The constant csiOperatorImage is the image of its
	// container manager, without the tag.
	csiOperatorDeployment = "ceph-csi-controller-manager"
	csiOperatorImage      = "quay.io/cephcsi/ceph-csi-operator"
)

// csiOperatorPluginDefaults maps an image tag of the ceph-csi-operator to its
// default cephcsi plugin image. The operator runs that image when no Driver
// and no OperatorConfig names one: imageDefaults["plugin"] in
// internal/controller/defaults.go of that release. A new operator image
// needs a new read of that file and a new entry here.
var csiOperatorPluginDefaults = map[string]string{
	"v1.1.0": "v3.18.1",
}

// csiGuideRE matches the sentence of the guide that names the plugin image,
// the operator image and the chart that installs the operator. The sentence
// is in the rook-ceph-csi-kms section of docs/guide/addons.md.
var csiGuideRE = regexp.MustCompile(`calls in ceph-csi\s+(v[0-9]+\.[0-9]+\.[0-9]+), and binds them only\s+` +
	`to the plugin that makes the call\. That is the\s+default plugin image of the operator image ` +
	`(v[0-9]+\.[0-9]+\.[0-9]+), which the\s+ceph-csi-operator chart ([0-9]+\.[0-9]+\.[0-9]+) installs\.`)

// checkCSIOperator checks the ceph-csi-operator of the shipped render. The
// subchart has the version of the ceph-csi-drivers pin: the addon keeps the
// two in lockstep, and the label helm.sh/chart holds the chart version. The
// guide names the operator image of the render, and the plugin image that
// this operator image runs by default (csiOperatorPluginDefaults).
func checkCSIOperator(t *testing.T, root string, shipped map[string]object, driversPin string) {
	t.Helper()
	dep, ok := shipped[objKey("Deployment", rookCephNS, csiOperatorDeployment)]
	if !ok {
		t.Errorf("the shipped render lacks Deployment %s/%s (the ceph-csi-operator subchart)", rookCephNS, csiOperatorDeployment)
		return
	}
	if got, want := dep.Labels["helm.sh/chart"], "ceph-csi-operator-"+driversPin; got != want {
		t.Errorf("the ceph-csi-operator subchart renders helm.sh/chart %q, want %q: csi-drivers.yaml pins ceph-csi-drivers %s, and the two move together",
			got, want, driversPin)
	}
	image := containerImage(dep.Doc, "manager")
	repo, tag, ok := strings.Cut(image, ":")
	if !ok || repo != csiOperatorImage {
		t.Errorf("the ceph-csi-operator runs the image %q, want %s:<tag>", image, csiOperatorImage)
		return
	}
	m := csiGuideRE.FindAllStringSubmatch(readDoc(t, root, guideAddons), -1)
	if len(m) != 1 {
		t.Errorf("%s/%s: %d matches of the sentence that names the CSI images, want 1: update csiGuideRE", docsDir, guideAddons, len(m))
		return
	}
	plugin, operator := m[0][1], m[0][2]
	if operator != tag {
		t.Errorf("%s/%s names the operator image %s, but the chart installs %s", docsDir, guideAddons, operator, tag)
	}
	def, ok := csiOperatorPluginDefaults[tag]
	if !ok {
		t.Errorf("the ceph-csi-operator image %s is not in csiOperatorPluginDefaults: read imageDefaults in internal/controller/defaults.go of that release", tag)
		return
	}
	if plugin != def {
		t.Errorf("%s/%s names the plugin image %s, but the operator image %s runs %s by default", docsDir, guideAddons, plugin, tag, def)
	}
}

// containerImage returns the image of the container name in the pod
// template of a Deployment document, or "" when it has no such container.
func containerImage(doc map[string]any, name string) string {
	spec, _ := doc["spec"].(map[string]any)
	tmpl, _ := spec["template"].(map[string]any)
	pod, _ := tmpl["spec"].(map[string]any)
	containers, _ := pod["containers"].([]any)
	for _, c := range containers {
		m, _ := c.(map[string]any)
		if n, _ := m["name"].(string); n == name {
			image, _ := m["image"].(string)
			return image
		}
	}
	return ""
}

// TestRookCephFixtureCompareDropsOnlyAddedLabels checks the compare of
// TestRookCephFixturesMatchChart (matchFixture) offline, with hand-built
// object pairs: the labels that the addon's kustomization adds (read from
// it) do not reach the compare, and every other part of an object does:
// the chart's own labels, the annotations, the name, the namespace, the
// subjects and the roleRef.
func TestRookCephFixtureCompareDropsOnlyAddedLabels(t *testing.T) {
	t.Parallel()
	addon := filepath.Join(testutil.RepoRoot(t), rookCephAddon)
	added := kustomizationLabels(t, addon)
	// The reader finds the labels: the name label is the addon directory
	// and the category label is the one that the addon list reads.
	if len(added) == 0 || added["lok8s.dev/name"] != filepath.Base(addon) || added["lok8s.dev/category"] != Category(addon) {
		t.Fatalf("kustomizationLabels(%s) = %v, want lok8s.dev/name %s and lok8s.dev/category %s", addon, added, filepath.Base(addon), Category(addon))
	}

	// fixture is the binding as the fixture file holds it: the chart's own
	// labels, no added label. render is the same binding as the addon
	// renders it: the added labels too.
	fixture := func(edit func(o *object)) []object {
		o := object{
			Kind: "ClusterRoleBinding", Name: "binding",
			Labels:      map[string]string{"app.kubernetes.io/name": "driver", "app.kubernetes.io/part-of": "storage"},
			Annotations: map[string]string{},
			Doc: map[string]any{
				"apiVersion": "rbac.authorization.k8s.io/v1",
				"kind":       "ClusterRoleBinding",
				"metadata":   map[string]any{"name": "binding"},
				"roleRef":    map[string]any{"apiGroup": "rbac.authorization.k8s.io", "kind": "ClusterRole", "name": "role"},
				"subjects":   []any{map[string]any{"kind": "ServiceAccount", "name": cosiSA, "namespace": rookCephNS}},
			},
		}
		if edit != nil {
			edit(&o)
		}
		return []object{o}
	}
	render := func(edit func(o *object)) []object {
		return fixture(func(o *object) {
			maps.Copy(o.Labels, added)
			if edit != nil {
				edit(o)
			}
		})
	}

	for _, tc := range []struct {
		name            string
		render, fixture []object
		match           bool
	}{
		{"a clean render matches", render(nil), fixture(nil), true},
		{"a chart label changed in the fixture", render(nil), fixture(func(o *object) { o.Labels["app.kubernetes.io/name"] = "other" }), false},
		{"a chart label missing from the render", render(func(o *object) { delete(o.Labels, "app.kubernetes.io/part-of") }), fixture(nil), false},
		{"an added key with another value stays", render(func(o *object) { o.Labels["lok8s.dev/name"] = "other" }), fixture(nil), false},
		{"an added label in the fixture", render(nil), fixture(func(o *object) { maps.Copy(o.Labels, added) }), false},
		{"an annotation differs", render(nil), fixture(func(o *object) { o.Annotations["note"] = "other" }), false},
		{"the roleRef differs", render(nil), fixture(func(o *object) { o.Doc["roleRef"].(map[string]any)["name"] = "other" }), false},
		{"a subject differs", render(nil), fixture(func(o *object) {
			o.Doc["subjects"] = []any{map[string]any{"kind": "ServiceAccount", "name": "other", "namespace": rookCephNS}}
		}), false},
		{"the name differs", render(nil), fixture(func(o *object) { o.Name = "other" }), false},
		{"the namespace differs", render(nil), fixture(func(o *object) { o.Namespace = "other" }), false},
		{"a binding more in the render", append(render(nil), render(nil)...), fixture(nil), false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			before := maps.Clone(tc.render[0].Labels)
			got, ok := matchFixture(tc.render, tc.fixture, added)
			if ok != tc.match {
				t.Errorf("match %v, want %v: the render as compared\n%s\nthe fixture\n%s", ok, tc.match, canon(t, got), canon(t, tc.fixture))
			}
			if !maps.Equal(tc.render[0].Labels, before) {
				t.Errorf("matchFixture changed the labels of the render from %v to %v", before, tc.render[0].Labels)
			}
		})
	}
}

// stripPatches removes the `patches:` key from a kustomization.yaml.
func stripPatches(t *testing.T, path string) {
	t.Helper()
	stripKey(t, path, "patches")
}

// stripKey removes a top-level key of a YAML file in place.
func stripKey(t *testing.T, path, key string) {
	t.Helper()
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var root yaml.Node
	if err := yaml.Unmarshal(raw, &root); err != nil {
		t.Fatal(err)
	}
	doc := root.Content[0]
	for i := 0; i+1 < len(doc.Content); i += 2 {
		if doc.Content[i].Value == key {
			doc.Content = append(doc.Content[:i], doc.Content[i+2:]...)
			break
		}
	}
	out, err := yaml.Marshal(&root)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, out, 0o644); err != nil {
		t.Fatal(err)
	}
}

// dropResource removes one entry from the `resources:` list of a
// kustomization.yaml.
func dropResource(t *testing.T, path, name string) {
	t.Helper()
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var root yaml.Node
	if err := yaml.Unmarshal(raw, &root); err != nil {
		t.Fatal(err)
	}
	doc := root.Content[0]
	found := false
	for i := 0; i+1 < len(doc.Content); i += 2 {
		if doc.Content[i].Value != "resources" {
			continue
		}
		seq := doc.Content[i+1]
		seq.Content = slices.DeleteFunc(seq.Content, func(n *yaml.Node) bool {
			if n.Value == name {
				found = true
				return true
			}
			return false
		})
	}
	if !found {
		t.Fatalf("%s: no resource %q", path, name)
	}
	out, err := yaml.Marshal(&root)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, out, 0o644); err != nil {
		t.Fatal(err)
	}
}

// enableDrivers sets drivers.<type>.enabled: true for every chart driver
// type in a csi-drivers.yaml; with defaults it also drops the name pins so
// the chart falls back to its default driver names.
func enableDrivers(t *testing.T, path string, defaults bool) {
	t.Helper()
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var doc map[string]any
	if err := yaml.Unmarshal(raw, &doc); err != nil {
		t.Fatal(err)
	}
	drivers := doc["values"].(map[string]any)["drivers"].(map[string]any)
	for _, typ := range chartDrivers {
		d, _ := drivers[typ].(map[string]any)
		if d == nil {
			d = map[string]any{}
		}
		d["enabled"] = true
		if defaults {
			delete(d, "name")
		}
		drivers[typ] = d
	}
	out, err := yaml.Marshal(doc)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, out, 0o644); err != nil {
		t.Fatal(err)
	}
}
