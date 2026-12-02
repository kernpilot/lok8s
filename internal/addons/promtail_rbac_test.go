package addons

// promtail_rbac_test.go: the gate for the RBAC patch of the promtail addon.
// The ClusterRole of the chart grants get, list and watch on nodes/proxy,
// and the chart has no value that changes its rule. promtail does not use
// nodes/proxy: it reads the log files of its own node from a host path, and
// it finds the pods with kubernetes_sd_configs role pod. The addon replaces
// the rule with a JSON patch: a `test` op holds the rule of the chart, and a
// `replace` op sets the same rule without nodes/proxy.
//
// TestPromtailRBAC is offline. It renders the addon's patches over a
// committed fixture of the chart's RBAC objects through internal/render and
// checks (a) the exact rule of the patched ClusterRole, (b) that no Role or
// ClusterRole of the render grants a proxy subresource, and (c) that the
// render fails on the `test` op when the chart has another rule. The fixture
// is written by hand from the chart templates. TestPromtailFixtureMatchesChart
// renders the chart itself (khelm, online) and diffs the fixture against it,
// the labels and the annotations included; it runs on CI and with
// LOK8S_ONLINE_TESTS=1.

import (
	"context"
	"fmt"
	"maps"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/config"
	"github.com/kernpilot/lok8s/internal/render"
	"github.com/kernpilot/lok8s/internal/testutil"
	"gopkg.in/yaml.v3"
)

const (
	promtailAddon   = "internal/assets/lok8s/addons/promtail"
	promtailFixture = "testdata/promtail/chart-render.yaml"
	// promtailName is the name of the chart's ServiceAccount, ClusterRole
	// and ClusterRoleBinding: the fullname of release promtail.
	promtailName = "promtail"
	// promtailNS is the namespace of the ChartRenderer and of the
	// kustomization's namespace transformer.
	promtailNS = "monitoring"
	// jsonPatchTestFailed is the error text of a failed `test` op on /rules
	// (gopkg.in/evanphx/json-patch.v4, the JSON patch library of the
	// kustomize API).
	jsonPatchTestFailed = "testing value /rules failed: test failed"
)

var (
	// promtailChartRules is the rule of the chart's ClusterRole
	// (templates/clusterrole.yaml): the value of the patch's `test` op.
	promtailChartRules = []map[string]any{
		rule([]string{""}, []string{"nodes", "nodes/proxy", "services", "endpoints", "pods"}, []string{"get", "watch", "list"}),
	}
	// promtailRules is the rule of the patched ClusterRole: the chart's
	// rule without nodes/proxy.
	promtailRules = []map[string]any{
		rule([]string{""}, []string{"nodes", "services", "endpoints", "pods"}, []string{"get", "watch", "list"}),
	}
	// rbacKinds are the kinds that the fixture keeps of a chart render.
	rbacKinds = []string{"ServiceAccount", "Role", "ClusterRole", "RoleBinding", "ClusterRoleBinding"}
)

// promtailRuleProblems lists how the rules of ClusterRole/promtail in a
// render differ from promtailRules. A render without that ClusterRole is a
// problem too.
func promtailRuleProblems(t *testing.T, objs map[string]object) []string {
	t.Helper()
	cr, ok := objs[objKey("ClusterRole", "", promtailName)]
	if !ok {
		return []string{fmt.Sprintf("no ClusterRole/%s in the render: have %v", promtailName, sortedKeys(objs))}
	}
	if got, want := canon(t, cr.Rules()), canon(t, promtailRules); got != want {
		return []string{fmt.Sprintf("ClusterRole/%s rules:\n got: %swant: %s", promtailName, got, want)}
	}
	return nil
}

// proxyGrantProblems lists each resource of a Role or ClusterRole rule that
// grants a proxy subresource. RBAC matches the resource "*" to every
// resource and subresource, and "*/proxy" to the proxy subresource of every
// resource.
func proxyGrantProblems(objs map[string]object) []string {
	var out []string
	for _, k := range sortedKeys(objs) {
		o := objs[k]
		if o.Kind != "Role" && o.Kind != "ClusterRole" {
			continue
		}
		for i, r := range o.Rules() {
			for _, res := range resourcesOf(r) {
				if res == "*" || strings.HasSuffix(res, "/proxy") {
					out = append(out, fmt.Sprintf("%s rule %d grants %s", k, i, res))
				}
			}
		}
	}
	return out
}

// promtailBindingProblems lists what is wrong with the ClusterRoleBinding of
// a render: it must bind exactly the chart's ServiceAccount to
// ClusterRole/promtail, and that ServiceAccount must be in the render.
func promtailBindingProblems(objs map[string]object) []string {
	b, ok := objs[objKey("ClusterRoleBinding", "", promtailName)]
	if !ok {
		return []string{fmt.Sprintf("no ClusterRoleBinding/%s in the render", promtailName)}
	}
	var out []string
	wantRef := map[string]any{"apiGroup": "rbac.authorization.k8s.io", "kind": "ClusterRole", "name": promtailName}
	if !reflect.DeepEqual(b.Doc["roleRef"], wantRef) {
		out = append(out, fmt.Sprintf("ClusterRoleBinding/%s roleRef %v, want %v", promtailName, b.Doc["roleRef"], wantRef))
	}
	wantSubjects := []any{map[string]any{"kind": "ServiceAccount", "name": promtailName, "namespace": promtailNS}}
	if !reflect.DeepEqual(b.Doc["subjects"], wantSubjects) {
		out = append(out, fmt.Sprintf("ClusterRoleBinding/%s subjects %v, want %v", promtailName, b.Doc["subjects"], wantSubjects))
	}
	if _, ok := objs[objKey("ServiceAccount", promtailNS, promtailName)]; !ok {
		out = append(out, fmt.Sprintf("no ServiceAccount %s/%s in the render", promtailNS, promtailName))
	}
	return out
}

// errorAll reports each problem as a test error.
func errorAll(t *testing.T, problems []string) {
	t.Helper()
	for _, p := range problems {
		t.Error(p)
	}
}

// checkPromtailPatch asserts that the kustomization has one patch: a JSON
// patch on every ClusterRole (the target has the kind only, so that a
// fullnameOverride cannot skip it) that tests /rules for the chart's rule
// and then replaces /rules with promtailRules.
func checkPromtailPatch(t *testing.T, patches *yaml.Node) {
	t.Helper()
	var entries []struct {
		Target map[string]any `yaml:"target"`
		Patch  string         `yaml:"patch"`
	}
	if err := patches.Decode(&entries); err != nil {
		t.Fatal(err)
	}
	if len(entries) != 1 {
		t.Fatalf("kustomization.yaml has %d patches, want the one JSON patch of the ClusterRole rules", len(entries))
	}
	e := entries[0]
	if want := map[string]any{"kind": "ClusterRole"}; !reflect.DeepEqual(e.Target, want) {
		t.Errorf("patch target %v, want %v and nothing else", e.Target, want)
	}
	var ops []struct {
		Op    string `yaml:"op"`
		Path  string `yaml:"path"`
		Value any    `yaml:"value"`
	}
	if err := yaml.Unmarshal([]byte(e.Patch), &ops); err != nil {
		t.Fatalf("the patch is not a JSON patch: %v\n%s", err, e.Patch)
	}
	want := []struct {
		op    string
		value []map[string]any
	}{{"test", promtailChartRules}, {"replace", promtailRules}}
	if len(ops) != len(want) {
		t.Fatalf("the patch has %d ops, want test and replace of /rules:\n%s", len(ops), e.Patch)
	}
	for i, w := range want {
		if ops[i].Op != w.op || ops[i].Path != "/rules" || canon(t, ops[i].Value) != canon(t, w.value) {
			t.Errorf("patch op %d: %s %s %s, want %s /rules %s", i, ops[i].Op, ops[i].Path, canon(t, ops[i].Value), w.op, canon(t, w.value))
		}
	}
}

// promtailPatchesWithoutTest returns a copy of the patches block without
// the `test` ops. Each entry keeps its target.
func promtailPatchesWithoutTest(t *testing.T, patches *yaml.Node) *yaml.Node {
	t.Helper()
	var entries []map[string]any
	if err := patches.Decode(&entries); err != nil {
		t.Fatal(err)
	}
	for _, e := range entries {
		body, _ := e["patch"].(string)
		var ops []map[string]any
		if err := yaml.Unmarshal([]byte(body), &ops); err != nil {
			t.Fatal(err)
		}
		ops = slices.DeleteFunc(ops, func(op map[string]any) bool { return op["op"] == "test" })
		out, err := yaml.Marshal(ops)
		if err != nil {
			t.Fatal(err)
		}
		e["patch"] = string(out)
	}
	var n yaml.Node
	if err := n.Encode(entries); err != nil {
		t.Fatal(err)
	}
	return &n
}

// promtailChartChanges are changes that a chart bump can make to the RBAC
// objects of the fixture. The patch's `test` op must fail the render on each.
var promtailChartChanges = []struct {
	name   string
	change func(t *testing.T, docs []map[string]any) []map[string]any
}{
	{"a chart rule with one more resource", func(t *testing.T, docs []map[string]any) []map[string]any {
		t.Helper()
		for _, d := range docs {
			if d["kind"] != "ClusterRole" {
				continue
			}
			rules, _ := d["rules"].([]any)
			if len(rules) == 0 {
				t.Fatalf("the fixture's ClusterRole has no rules: %v", d)
			}
			r, _ := rules[0].(map[string]any)
			res, _ := r["resources"].([]any)
			r["resources"] = slices.Concat(res, []any{"secrets"})
		}
		return docs
	}},
	{"a second ClusterRole with another rule", func(t *testing.T, docs []map[string]any) []map[string]any {
		t.Helper()
		return append(docs, map[string]any{
			"apiVersion": "rbac.authorization.k8s.io/v1",
			"kind":       "ClusterRole",
			"metadata":   map[string]any{"name": promtailName + "-extra"},
			"rules":      []any{rule([]string{""}, []string{"configmaps"}, []string{"get"})},
		})
	}},
}

// promtailChanged returns the fixture stream with one chart change.
func promtailChanged(t *testing.T, fixture []byte, change func(t *testing.T, docs []map[string]any) []map[string]any) []byte {
	t.Helper()
	var docs []map[string]any
	for _, d := range decodeDocs(t, fixture) {
		docs = append(docs, d.Doc)
	}
	var out strings.Builder
	for _, d := range change(t, docs) {
		raw, err := yaml.Marshal(d)
		if err != nil {
			t.Fatal(err)
		}
		out.WriteString("---\n")
		out.Write(raw)
	}
	return []byte(out.String())
}

// withoutRules returns a copy of a document without its rules.
func withoutRules(doc map[string]any) map[string]any {
	out := maps.Clone(doc)
	delete(out, "rules")
	return out
}

// wholeDoc returns the document as it is: fixtureDiff compares all of it.
func wholeDoc(doc map[string]any) map[string]any { return doc }

// fixtureDiff lists each object of a render that is not equal to its object
// in the fixture: the render and the fixture hold the same keys, and each
// pair is equal as whole objects (sameObjects: the document, the labels and
// the annotations). decodeObjects moves the labels and the annotations out
// of the document, so a compare of the documents alone does not see them.
// The render loses the labels of added first (withoutAddedLabels: the
// addon's kustomization adds them, and the fixture leaves them out). docOf
// picks the part of each document to compare.
func fixtureDiff(t *testing.T, rendered, fixture map[string]object, added map[string]string, docOf func(map[string]any) map[string]any) []string {
	t.Helper()
	if got, want := sortedKeys(rendered), sortedKeys(fixture); !reflect.DeepEqual(got, want) {
		return []string{fmt.Sprintf("the render holds %v, the fixture has %v", got, want)}
	}
	var out []string
	for _, k := range sortedKeys(rendered) {
		got := withoutAddedLabels([]object{rendered[k]}, added)[0]
		want := fixture[k]
		got.Doc, want.Doc = docOf(got.Doc), docOf(want.Doc)
		if !sameObjects([]object{got}, []object{want}) {
			out = append(out, fmt.Sprintf("%s:\n got: labels %v annotations %v\n%s want: labels %v annotations %v\n%s",
				k, got.Labels, got.Annotations, canon(t, got.Doc), want.Labels, want.Annotations, canon(t, want.Doc)))
		}
	}
	return out
}

func TestPromtailRBAC(t *testing.T) {
	t.Parallel()
	root := testutil.RepoRoot(t)
	addon := filepath.Join(root, promtailAddon)
	if pin, fix := chartPinVersion(t, addon, "promtail"), fixtureChartVersion(t, promtailFixture, "promtail"); pin != fix {
		t.Fatalf("chart.yaml pins promtail %s but %s was written for %s: refresh it (see its header)", pin, promtailFixture, fix)
	}
	fixtureRaw, err := os.ReadFile(promtailFixture)
	if err != nil {
		t.Fatal(err)
	}
	fixture := decodeObjects(t, fixtureRaw)
	wantKeys := []string{
		objKey("ClusterRole", "", promtailName),
		objKey("ClusterRoleBinding", "", promtailName),
		objKey("ServiceAccount", promtailNS, promtailName),
	}
	if got := sortedKeys(fixture); !reflect.DeepEqual(got, wantKeys) {
		t.Fatalf("%s holds %v, want %v", promtailFixture, got, wantKeys)
	}
	// The fixture holds the rule that the `test` op holds, and the checks
	// flag it: a check that passes on the chart's rule proves nothing.
	if got, want := canon(t, fixture[wantKeys[0]].Rules()), canon(t, promtailChartRules); got != want {
		t.Fatalf("%s: ClusterRole/%s rules\n got: %swant (promtailChartRules): %s", promtailFixture, promtailName, got, want)
	}
	if p := promtailBindingProblems(fixture); len(p) != 0 {
		t.Fatalf("%s: %v", promtailFixture, p)
	}
	if len(promtailRuleProblems(t, fixture)) == 0 || len(proxyGrantProblems(fixture)) == 0 {
		t.Fatalf("the rule checks do not flag the chart's rule in %s", promtailFixture)
	}
	patches, _ := patchesNode(t, addon)

	t.Run("the patch tests the chart rule and replaces it without nodes/proxy", func(t *testing.T) {
		checkPromtailPatch(t, patches)
	})

	requireRenderToolchain(t, root, "the promtail RBAC render gate")

	t.Run("the patched render grants the rule without nodes/proxy and nothing else changes", func(t *testing.T) {
		rendered := renderPatched(t, root, [][]byte{fixtureRaw}, patches)
		errorAll(t, promtailRuleProblems(t, rendered))
		errorAll(t, proxyGrantProblems(rendered))
		errorAll(t, promtailBindingProblems(rendered))
		if !reflect.DeepEqual(sortedKeys(rendered), wantKeys) {
			t.Fatalf("the render holds %v, want %v", sortedKeys(rendered), wantKeys)
		}
		// The render of this test has no label transformer: it adds no label.
		for _, d := range fixtureDiff(t, rendered, fixture, nil, withoutRules) {
			t.Errorf("changed in the render (rules aside): %s", d)
		}
	})

	t.Run("the render fails on the test op when the chart changes its RBAC", func(t *testing.T) {
		noTest := promtailPatchesWithoutTest(t, patches)
		for _, c := range promtailChartChanges {
			t.Run(c.name, func(t *testing.T) {
				changed := promtailChanged(t, fixtureRaw, c.change)
				if _, err := renderPatchedErr(t, root, [][]byte{changed}, patches); err == nil {
					t.Errorf("the render succeeds: the patch must fail on its test op")
				} else if !strings.Contains(err.Error(), jsonPatchTestFailed) {
					t.Errorf("the render fails, but not on the test op (want %q):\n%v", jsonPatchTestFailed, err)
				}
				// The control: the same stream renders with the patch
				// without its test op, so the failure above comes from the
				// test op and not from the stream.
				rendered, err := renderPatchedErr(t, root, [][]byte{changed}, noTest)
				if err != nil {
					t.Fatalf("the changed fixture does not render with the patch without its test op: %v", err)
				}
				errorAll(t, promtailRuleProblems(t, decodeObjects(t, rendered)))
			})
		}
	})
}

func TestProxyGrantProblemsFlagsEachProxyGrant(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct {
		name     string
		kind     string
		resource string
		flagged  bool
	}{
		{"a ClusterRole rule on nodes/proxy is flagged", "ClusterRole", "nodes/proxy", true},
		{"a Role rule on pods/proxy is flagged", "Role", "pods/proxy", true},
		{"a rule on */proxy is flagged", "ClusterRole", "*/proxy", true},
		{"a rule on * is flagged", "ClusterRole", "*", true},
		{"a rule on nodes is not flagged", "ClusterRole", "nodes", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			objs := map[string]object{objKey(tc.kind, "", "x"): {
				Kind: tc.kind, Name: "x",
				Doc: map[string]any{"rules": []any{rule([]string{""}, []string{"pods", tc.resource}, []string{"get"})}},
			}}
			if got := proxyGrantProblems(objs); (len(got) != 0) != tc.flagged {
				t.Errorf("proxyGrantProblems = %v, want flagged %v", got, tc.flagged)
			}
		})
	}
}

// TestFixtureDiffComparesLabelsAndAnnotations checks fixtureDiff offline, the
// compare of TestPromtailFixtureMatchesChart (the whole document) and of
// TestPromtailRBAC (the document without its rules): a label, an annotation or
// a document field that only the render or only the fixture holds is a diff,
// and so is one with another key or another value. A label that the addon's
// kustomization adds is not a diff on the render, but only with the same key
// and value; on the fixture it is a diff. An object that only one side holds
// is a diff of the key sets, and each changed object gives its own diff.
func TestFixtureDiffComparesLabelsAndAnnotations(t *testing.T) {
	t.Parallel()
	fixture := readObjects(t, promtailFixture)
	cr := objKey("ClusterRole", "", promtailName)
	if len(fixture[cr].Labels) == 0 {
		t.Fatalf("%s: ClusterRole/%s has no labels, so this test proves nothing", promtailFixture, promtailName)
	}
	added := map[string]string{"lok8s.dev/name": "promtail"}
	// objects returns a copy of the fixture: each object with the labels of
	// add, and the ClusterRole changed by change.
	objects := func(add map[string]string, change func(o *object)) map[string]object {
		out := map[string]object{}
		for k, o := range fixture {
			o.Labels, o.Annotations = maps.Clone(o.Labels), maps.Clone(o.Annotations)
			if o.Labels == nil {
				o.Labels = map[string]string{}
			}
			if o.Annotations == nil {
				o.Annotations = map[string]string{}
			}
			maps.Copy(o.Labels, add)
			if k == cr && change != nil {
				change(&o)
			}
			out[k] = o
		}
		return out
	}
	cases := []struct {
		name              string
		rendered, fixture map[string]object
		// want is a text that the one diff of the ClusterRole holds; empty
		// means no diff.
		want string
	}{
		{"the render with only the added labels equals the fixture", objects(added, nil), objects(nil, nil), ""},
		{"one more label on the ClusterRole of the fixture is a diff", objects(added, nil),
			objects(nil, func(o *object) { o.Labels["extra"] = "x" }), "extra:x"},
		{"one more label on the ClusterRole of the render is a diff",
			objects(added, func(o *object) { o.Labels["extra"] = "y" }), objects(nil, nil), "extra:y"},
		{"a chart label missing from the ClusterRole of the render is a diff",
			objects(added, func(o *object) { delete(o.Labels, "helm.sh/chart") }), objects(nil, nil), "helm.sh/chart:"},
		{"a chart label with another value on the ClusterRole of the render is a diff",
			objects(added, func(o *object) { o.Labels["helm.sh/chart"] = "promtail-0.0.0" }), objects(nil, nil),
			"helm.sh/chart:promtail-0.0.0"},
		{"a label with an added key and another value on the ClusterRole of the render is a diff",
			objects(added, func(o *object) { o.Labels["lok8s.dev/name"] = "other" }), objects(nil, nil),
			"lok8s.dev/name:other"},
		{"one more annotation on the ClusterRole of the render is a diff",
			objects(added, func(o *object) { o.Annotations["note"] = "x" }), objects(nil, nil), "note:x"},
		{"one more annotation on the ClusterRole of the fixture is a diff", objects(added, nil),
			objects(nil, func(o *object) { o.Annotations["note"] = "y" }), "note:y"},
		{"an annotation with another value on the ClusterRole of the render is a diff",
			objects(added, func(o *object) { o.Annotations["note"] = "b" }),
			objects(nil, func(o *object) { o.Annotations["note"] = "a" }), "note:b"},
		{"a label with another key and the same value on the ClusterRole of the render is a diff",
			objects(added, func(o *object) { o.Labels["left"] = "x" }),
			objects(nil, func(o *object) { o.Labels["right"] = "x" }), "left:x"},
		{"an annotation with another key and the same value on the ClusterRole of the render is a diff",
			objects(added, func(o *object) { o.Annotations["left"] = "x" }),
			objects(nil, func(o *object) { o.Annotations["right"] = "x" }), "left:x"},
		{"an added label on the ClusterRole of the fixture is a diff", objects(added, nil),
			objects(nil, func(o *object) { o.Labels["lok8s.dev/name"] = "promtail" }), "lok8s.dev/name:promtail"},
		{"one more field in the document of the ClusterRole of the render is a diff",
			objects(added, func(o *object) { o.Doc = maps.Clone(o.Doc); o.Doc["extraField"] = "x" }), objects(nil, nil),
			"extraField: x"},
	}
	// Each case runs with both parts of the document that the callers
	// compare: the whole document (the online fixture test) and the document
	// without its rules (the offline patched render).
	for _, doc := range []struct {
		name  string
		docOf func(map[string]any) map[string]any
	}{{"whole document", wholeDoc}, {"document without rules", withoutRules}} {
		for _, tc := range cases {
			t.Run(tc.name+" ("+doc.name+")", func(t *testing.T) {
				t.Parallel()
				diff := fixtureDiff(t, tc.rendered, tc.fixture, added, doc.docOf)
				switch {
				case tc.want == "" && len(diff) != 0:
					t.Errorf("fixtureDiff = %v, want no diff", diff)
				case tc.want != "" && (len(diff) != 1 || !strings.HasPrefix(diff[0], cr+":") || !strings.Contains(diff[0], tc.want)):
					t.Errorf("fixtureDiff = %v, want one diff of %s that holds %q", diff, cr, tc.want)
				}
			})
		}
	}
	// Other rules are a diff of the whole document only: the patched render
	// compares the document without its rules, because the patch changes them.
	t.Run("other rules on the ClusterRole of the render are a diff of the whole document only", func(t *testing.T) {
		t.Parallel()
		rendered := objects(added, func(o *object) { o.Doc = maps.Clone(o.Doc); o.Doc["rules"] = []any{} })
		if diff := fixtureDiff(t, rendered, objects(nil, nil), added, wholeDoc); len(diff) != 1 ||
			!strings.HasPrefix(diff[0], cr+":") || !strings.Contains(diff[0], "rules: []") {
			t.Errorf("whole document: fixtureDiff = %v, want one diff of %s that holds %q", diff, cr, "rules: []")
		}
		if diff := fixtureDiff(t, rendered, objects(nil, nil), added, withoutRules); len(diff) != 0 {
			t.Errorf("document without rules: fixtureDiff = %v, want no diff", diff)
		}
	})
	// The key sets and each object: a render without an object of the
	// fixture is a diff of the key sets, and a change in two objects gives a
	// diff of each.
	keys := sortedKeys(fixture)
	if len(keys) < 2 {
		t.Fatalf("%s holds %d objects, want at least 2", promtailFixture, len(keys))
	}
	other := keys[len(keys)-1]
	if other == cr {
		other = keys[0]
	}
	t.Run("a render without an object of the fixture is a diff of the key sets", func(t *testing.T) {
		t.Parallel()
		rendered := objects(added, nil)
		delete(rendered, other)
		if diff := fixtureDiff(t, rendered, objects(nil, nil), added, wholeDoc); len(diff) != 1 ||
			!strings.HasPrefix(diff[0], "the render holds ") {
			t.Errorf("fixtureDiff = %v, want one diff of the key sets", diff)
		}
	})
	t.Run("a change in two objects gives a diff of each", func(t *testing.T) {
		t.Parallel()
		rendered := objects(added, func(o *object) { o.Labels["extra"] = "x" })
		o := rendered[other]
		o.Labels = maps.Clone(o.Labels)
		o.Labels["extra"] = "y"
		rendered[other] = o
		diff := fixtureDiff(t, rendered, objects(nil, nil), added, wholeDoc)
		of := func(k string) bool {
			return slices.ContainsFunc(diff, func(d string) bool { return strings.HasPrefix(d, k+":") })
		}
		if len(diff) != 2 || !of(cr) || !of(other) {
			t.Errorf("fixtureDiff = %v, want a diff of %s and of %s", diff, cr, other)
		}
	})
}

// TestPromtailFixtureMatchesChart renders the pinned chart through the
// addon's own generator (khelm, so it downloads the chart): the RBAC objects
// of the addon without its patch must equal the fixture, and the addon as
// shipped must grant the rule without nodes/proxy.
func TestPromtailFixtureMatchesChart(t *testing.T) {
	t.Parallel()
	if os.Getenv("CI") == "" && os.Getenv(onlineTestsEnv) == "" {
		t.Skipf("downloads the pinned chart: runs on CI, or with %s=1", onlineTestsEnv)
	}
	root := testutil.RepoRoot(t)
	requireRenderToolchain(t, root, "the promtail fixture gate")
	if !render.InProcessAvailable() {
		plugin := filepath.Join(config.KustomizePluginHome(projectPaths(root)), "khelm.mgoltzsche.github.com", "v2", "chartrenderer", "ChartRenderer")
		if _, err := os.Stat(plugin); err != nil {
			t.Fatalf("khelm exec plugin missing at %s (b install): the fixture gate cannot render the chart", plugin)
		}
	}
	addon := filepath.Join(root, promtailAddon)
	fixture := readObjects(t, promtailFixture)

	renderDir := func(mutate func(dir string)) map[string]object {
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
			t.Fatalf("render of %s failed: %v\n%s", addon, err, stderr.String())
		}
		return decodeObjects(t, out)
	}

	// The fixture recipe: the addon without its patch, the RBAC objects only.
	chart := map[string]object{}
	for k, o := range renderDir(func(dir string) { stripPatches(t, filepath.Join(dir, "kustomization.yaml")) }) {
		if slices.Contains(rbacKinds, o.Kind) {
			chart[k] = o
		}
	}
	for _, d := range fixtureDiff(t, chart, fixture, kustomizationLabels(t, addon), wholeDoc) {
		t.Errorf("the chart render differs from %s (refresh it): %s", promtailFixture, d)
	}

	// The addon as shipped.
	shipped := renderDir(func(string) {})
	errorAll(t, promtailRuleProblems(t, shipped))
	errorAll(t, proxyGrantProblems(shipped))
	errorAll(t, promtailBindingProblems(shipped))
}
