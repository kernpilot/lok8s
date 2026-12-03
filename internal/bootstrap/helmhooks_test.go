package bootstrap

// helmhooks_test.go: the Helm hooks of an entry (helmhooks.go). The bats
// twins are in tests/unit/bootstrap_hooks_test.bats, with the same fixture.

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"text/template"

	"github.com/kernpilot/lok8s/internal/driver"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/ui"
	"helm.sh/helm/v3/pkg/releaseutil"
)

// hookFixture is the render of an entry: a ConfigMap with no hook, then one
// hook of each class, an empty hook value, and a value that is not a
// string.
const hookFixture = `apiVersion: v1
kind: ConfigMap
metadata:
  name: plain
  namespace: mon
---
apiVersion: batch/v1
kind: Job
metadata:
  name: patch
  namespace: mon
  annotations:
    helm.sh/hook: pre-install, Pre-Upgrade
    helm.sh/hook-delete-policy: before-hook-creation
spec:
  template:
    spec:
      restartPolicy: OnFailure
---
apiVersion: v1
kind: Pod
metadata:
  name: test-conn
  namespace: mon
  annotations:
    helm.sh/hook: test
---
apiVersion: batch/v1
kind: Job
metadata:
  name: cleanup
  namespace: mon
  annotations:
    helm.sh/hook: pre-delete
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: old
  namespace: mon
  annotations:
    helm.sh/hook: crd-install
---
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: things.example.com
  annotations:
    helm.sh/hook: pre-install
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: patch-sa
  namespace: mon
  annotations:
    helm.sh/hook: "post-install,post-upgrade"
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: empty
  namespace: mon
  annotations:
    helm.sh/hook: ""
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: number
  namespace: mon
  annotations:
    helm.sh/hook: 1
`

// Each hook of the fixture gets its class, its name and its label, in the
// order of the render. bats: "Helm hooks: each hook gets its class, its
// name and its label, in the order of the render".
func TestScanHooksOfTheFixture(t *testing.T) {
	s, ok := scanHooks(hookFixture)
	if !ok {
		t.Fatal("the fixture does not parse")
	}
	want := []hookObject{
		{"batch/v1 Job mon/patch", "Job mon/patch", hookRun},
		{"v1 Pod mon/test-conn", "Pod mon/test-conn", hookSkip},
		{"batch/v1 Job mon/cleanup", "Job mon/cleanup", hookSkip},
		{"v1 ConfigMap mon/old", "ConfigMap mon/old", hookUnknown},
		{"apiextensions.k8s.io/v1 CustomResourceDefinition things.example.com", "CustomResourceDefinition things.example.com", hookKept},
		{"v1 ServiceAccount mon/patch-sa", "ServiceAccount mon/patch-sa", hookRun},
		{"v1 ConfigMap mon/empty", "ConfigMap mon/empty", hookUnknown},
	}
	if !slices.Equal(s.hooks, want) || s.list || s.dup != "" {
		t.Errorf("scan:\n%+v\nwant:\n%+v", s, want)
	}
}

// hookClassCases are the values of the class tests: Go and bats ("Helm
// hooks: the class of each value of helm.sh/hook").
var hookClassCases = []struct {
	value string
	want  hookClass
}{
	{"pre-install", hookRun}, {"post-install", hookRun}, {"pre-upgrade", hookRun}, {"post-upgrade", hookRun},
	{"test,pre-upgrade", hookRun}, {"pre-install, Pre-Upgrade", hookRun}, {"\tPOST-INSTALL \v", hookRun},
	{"test", hookSkip}, {"test-success", hookSkip}, {"pre-delete", hookSkip}, {"post-delete", hookSkip},
	{"pre-rollback", hookSkip}, {"post-rollback", hookSkip}, {"test,pre-delete,post-rollback", hookSkip},
	{"  PRE-DELETE\t", hookSkip},
	// Helm skips the whole hook for any event that it does not know.
	{"test-failure", hookUnknown}, {"crd-install", hookUnknown}, {"crd-install,post-install", hookUnknown},
	{"pre-install,typo", hookUnknown}, {"pre-delete,typo", hookUnknown}, {"test,crd-install", hookUnknown},
	{",", hookUnknown}, {"pre-install,", hookUnknown}, {"pre-install-x", hookUnknown}, {"", hookUnknown},
	{"pre_install", hookUnknown}, {"pre-install\x00", hookUnknown},
	// A byte that is not ASCII: Helm trims a no-break space, lo refuses.
	{"\u00a0pre-delete\u00a0", hookInvalid}, {"pre-install,\u00e9", hookInvalid}, {"PRE-\u0130NSTALL", hookInvalid},
}

// An event of an install or an upgrade makes a hook run; only the events
// of a test, a delete or a rollback leave it out; any event that Helm does
// not know leaves it out too (also next to known events). Each event is
// trimmed and in lower case. A value with a byte that is not ASCII is
// invalid. bats: "Helm hooks: the class of each value of helm.sh/hook".
func TestClassifyHook(t *testing.T) {
	for _, tc := range hookClassCases {
		if got := classifyHook(tc.value, "Job"); got != tc.want {
			t.Errorf("classifyHook(%q) = %s, want %s", tc.value, got, tc.want)
		}
	}
}

// A kind that lo never deletes keeps a hook of an install or an upgrade,
// in any case of its letters; it does not change the other classes. bats:
// "Helm hooks: a hook of a kind that lo never deletes is kept, in any case".
func TestClassifyHookKeptKinds(t *testing.T) {
	for _, kind := range []string{"CustomResourceDefinition", "Namespace", "PersistentVolumeClaim", "PersistentVolume",
		"namespace", "NAMESPACE", "nameSpace", "customresourcedefinition", "persistentvolumeclaim", "PERSISTENTVOLUME"} {
		for value, want := range map[string]hookClass{"post-upgrade": hookKept, "test": hookSkip, "pre-install,typo": hookUnknown} {
			if got := classifyHook(value, kind); got != want {
				t.Errorf("%s with %q is %s, not %s", kind, value, got, want)
			}
		}
	}
	for _, kind := range []string{"Job", "Namespaces", "NamespaceClaim", ""} {
		if keptKind(kind) {
			t.Errorf("keptKind(%q) is true", kind)
		}
	}
	if len(hookKeptKinds) != 4 {
		t.Errorf("the kinds that lo never deletes: %v", hookKeptKinds)
	}
}

// The classes match what Helm v3.22.1 (the module of go.mod) does with the
// same value: a hook that Helm keeps runs when one of its events is an
// event of an install or an upgrade, else it is left out; a hook that Helm
// skips is unknown. lo refuses a value with a byte that is not ASCII.
func TestClassifyHookMatchesHelm(t *testing.T) {
	log.SetOutput(io.Discard) // Helm logs each hook that it skips
	t.Cleanup(func() { log.SetOutput(os.Stderr) })
	for _, tc := range hookClassCases {
		if tc.want == hookInvalid || strings.ContainsRune(tc.value, 0) {
			continue
		}
		value, _ := json.Marshal(tc.value)
		manifest := "apiVersion: batch/v1\nkind: Job\nmetadata:\n  name: x\n  annotations:\n    helm.sh/hook: " + string(value) + "\n"
		hooks, generic, err := releaseutil.SortManifests(map[string]string{"t.yaml": manifest}, nil, releaseutil.InstallOrder)
		if err != nil {
			t.Fatalf("%q: %v", tc.value, err)
		}
		helm := hookUnknown
		if len(hooks) == 1 {
			helm = hookSkip
			for _, ev := range hooks[0].Events {
				if hookRunEvents[string(ev)] {
					helm = hookRun
				}
			}
		}
		if len(generic) != 0 || helm != tc.want {
			t.Errorf("%q: Helm gives %s (%d hooks, %d other objects), lo %s", tc.value, helm, len(hooks), len(generic), tc.want)
		}
	}
}

// The name of a hook is escaped, and a value that is not a string is no
// hook. A map key that is not a string does not hide the annotation.
// bats: "Helm hooks: the name of a hook is escaped".
func TestScanHooksEscapeAndValueTypes(t *testing.T) {
	s, ok := scanHooks("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: \"a\\eb\\\\c\"\n  annotations:\n    helm.sh/hook: test\n")
	if !ok || len(s.hooks) != 1 || s.hooks[0].object != `ConfigMap a\x1bb\\c` {
		t.Errorf("hooks: %+v", s.hooks)
	}
	s, ok = scanHooks("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: n\n  annotations:\n    helm.sh/hook: [test]\n")
	if !ok || len(s.hooks) != 0 {
		t.Errorf("a list value is a hook: %+v", s.hooks)
	}
	s, ok = scanHooks("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: n\n  annotations:\n    1: x\n    helm.sh/hook: test\n")
	if !ok || len(s.hooks) != 1 || s.hooks[0].class != hookSkip {
		t.Errorf("a key that is not a string hides the hook: %+v", s.hooks)
	}
	if _, ok := scanHooks("a: [\n"); ok {
		t.Error("a manifest that does not parse reads as ok")
	}
}

// A manifest with no hook gets no line, and the plan keeps the render as
// it is (the same string). A manifest that does not parse gets a [debug]
// line only, unless it holds the text helm.sh/hook: then the entry fails.
// bats: "Helm hooks: a manifest with no hook gets no line, and the plan
// keeps it byte for byte", and "a manifest that does not parse".
func TestPlanHooksWithoutHooks(t *testing.T) {
	t.Setenv("DEBUG", "1")
	const manifest = "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: plain\n  # a comment\ndata:\n  k: \"yes\"\n\n"
	var errOut bytes.Buffer
	p, ok := planHooks(&errOut, "mon", manifest)
	if !ok || p.manifest != manifest || len(p.recreate)+len(p.leftOut) != 0 || errOut.Len() != 0 {
		t.Errorf("plan %+v ok %v, stderr:\n%s", p, ok, errOut.String())
	}
	errOut.Reset()
	p, ok = planHooks(&errOut, "mon", "a: [\n")
	if !ok || p.manifest != "a: [\n" || len(p.recreate)+len(p.leftOut) != 0 {
		t.Errorf("plan %+v ok %v", p, ok)
	}
	if want := "[debug] bootstrap: mon: lo cannot read the objects of the manifest, so it does not look for Helm hooks\n"; errOut.String() != want {
		t.Errorf("stderr:\n%s\nwant %q", errOut.String(), want)
	}
	errOut.Reset()
	if _, ok = planHooks(&errOut, "mon", "metadata:\n  annotations:\n    helm.sh/hook: pre-delete\n  a: [\n"); ok {
		t.Error("a manifest with helm.sh/hook that does not parse is applied")
	}
	if want := "[error] bootstrap: mon: lo cannot read the objects of the manifest, and the manifest holds the text helm.sh/hook, so lo does not apply the entry\n"; errOut.String() != want {
		t.Errorf("stderr:\n%s\nwant %q", errOut.String(), want)
	}
}

// The plan leaves out the hooks of a test, a delete or a rollback and the
// hooks with an event that Helm does not know, and names each hook. bats:
// "Helm hooks: the plan leaves out the hooks of a test, a delete or a
// rollback, and names each hook".
func TestPlanHooksOfTheFixture(t *testing.T) {
	t.Setenv("DEBUG", "1")
	var errOut bytes.Buffer
	p, ok := planHooks(&errOut, "mon", hookFixture)
	if !ok {
		t.Fatalf("plan failed:\n%s", errOut.String())
	}
	if !slices.Equal(p.recreate, []string{"batch/v1 Job mon/patch", "v1 ServiceAccount mon/patch-sa"}) ||
		!slices.Equal(p.leftOut, []string{"v1 Pod mon/test-conn", "batch/v1 Job mon/cleanup", "v1 ConfigMap mon/old", "v1 ConfigMap mon/empty"}) {
		t.Errorf("recreate %q, left out %q", p.recreate, p.leftOut)
	}
	labels, _, _, err := splitObjects(p.manifest)
	if err != nil {
		t.Fatal(err)
	}
	if want := []string{"v1 ConfigMap mon/plain", "batch/v1 Job mon/patch",
		"apiextensions.k8s.io/v1 CustomResourceDefinition things.example.com", "v1 ServiceAccount mon/patch-sa",
		"v1 ConfigMap mon/number"}; !slices.Equal(labels, want) {
		t.Errorf("the manifest holds %q", labels)
	}
	want := `[debug] bootstrap: mon: Helm hook Job mon/patch: lo creates it again at each apply
[debug] bootstrap: mon: Helm hook Pod mon/test-conn: left out (lo does not run test, delete and rollback hooks)
[debug] bootstrap: mon: Helm hook Job mon/cleanup: left out (lo does not run test, delete and rollback hooks)
[warn] bootstrap: mon: Helm hook ConfigMap mon/old: Helm does not know one of its events, so lo leaves the hook out, as Helm does
[warn] bootstrap: mon: Helm hook CustomResourceDefinition things.example.com: lo never deletes an object of this kind, so it applies the object in place
[debug] bootstrap: mon: Helm hook ServiceAccount mon/patch-sa: lo creates it again at each apply
[warn] bootstrap: mon: Helm hook ConfigMap mon/empty: Helm does not know one of its events, so lo leaves the hook out, as Helm does
`
	if errOut.String() != want {
		t.Errorf("stderr:\n%s\nwant:\n%s", errOut.String(), want)
	}
	if got := hookCountsText("mon", p); got != "bootstrap: mon: Helm hooks: 2 re-created, 4 left out" {
		t.Errorf("the counts line: %q", got)
	}
}

// hookJobDoc is a Job hook of an install, for the refusal cases.
const hookJobDoc = "apiVersion: batch/v1\nkind: Job\nmetadata:\n  name: patch\n  namespace: mon\n  annotations:\n    helm.sh/hook: pre-install\n"

// The plan refuses an entry, before any read or delete, with a List that
// carries a hook (on the List, on an item, in a List in an item), a hook
// value with a byte that is not ASCII, or two objects with one identity
// (the group, the kind in any case, the namespace and the name) next to a
// hook. A List with no hook, and two objects with one identity in an entry
// with no hook, go on as before. A Namespace in lower case is kept, not
// created again. bats: "Helm hooks: the plan refuses …" cases.
func TestPlanHooksRefusals(t *testing.T) {
	const listItem = "apiVersion: v1\nkind: List\nitems:\n- apiVersion: batch/v1\n  kind: Job\n  metadata:\n    name: cleanup\n    annotations:\n      helm.sh/hook: pre-delete\n"
	const listSelf = "apiVersion: v1\nkind: List\nmetadata:\n  annotations:\n    helm.sh/hook: pre-install\nitems: []\n"
	const listNested = "apiVersion: v1\nkind: List\nitems:\n- apiVersion: v1\n  kind: List\n  items:\n  - apiVersion: v1\n    kind: Namespace\n    metadata:\n      name: production\n      annotations:\n        helm.sh/hook: pre-install\n"
	const listKind = "apiVersion: v1\nkind: ConfigMapList\nitems:\n- apiVersion: v1\n  kind: ConfigMap\n  metadata:\n    name: c\n    annotations:\n      helm.sh/hook: \"\"\n"
	const listPlain = "apiVersion: v1\nkind: List\nitems:\n- apiVersion: v1\n  kind: ConfigMap\n  metadata:\n    name: c\n"
	const job2 = "apiVersion: batch/v1\nkind: Job\nmetadata:\n  name: x\n  namespace: mon\nspec:\n  a: 1\n"
	const job2Other = "apiVersion: batch/v1beta1\nkind: job\nmetadata:\n  name: x\n  namespace: mon\nspec:\n  a: 2\n"
	const testPod = "apiVersion: v1\nkind: Pod\nmetadata:\n  name: t\n  namespace: mon\n  annotations:\n    helm.sh/hook: test\n"
	const nbsp = "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: x\n  namespace: mon\n  annotations:\n    helm.sh/hook: \"\u00a0pre-delete\u00a0\"\n"
	const listErr = "[error] bootstrap: mon: the manifest holds a List with a Helm hook, so lo does not apply the entry\n"
	for _, tc := range []struct {
		name, manifest, stderr string
		ok                     bool
	}{
		{"a hook on an item of a List", listItem, listErr, false},
		{"a hook on the List", listSelf, listErr, false},
		{"a hook in a List of an item", listNested, listErr, false},
		{"a hook on an item of a *List", listKind, listErr, false},
		{"a List with a hook next to other hooks", hookJobDoc + "---\n" + listItem, listErr, false},
		{"a List with no hook", listPlain, "", true},
		{"a byte that is not ASCII", hookJobDoc + "---\n" + nbsp,
			"[error] bootstrap: mon: Helm hook ConfigMap mon/x: the value of helm.sh/hook holds a character that is not ASCII, so lo does not apply the entry\n", false},
		{"two objects with one identity next to a hook", job2 + "---\n" + job2Other + "---\n" + testPod,
			"[error] bootstrap: mon: the manifest holds job mon/x two times, so lo does not apply the entry\n", false},
		{"two hooks with one identity", hookJobDoc + "---\n" + hookJobDoc,
			"[error] bootstrap: mon: the manifest holds Job mon/patch two times, so lo does not apply the entry\n", false},
		{"two objects with one identity and no hook", job2 + "---\n" + job2Other, "", true},
		{"two names", job2 + "---\n" + strings.Replace(job2Other, "name: x", "name: y", 1) + "---\n" + testPod, "", true},
		{"a Namespace in lower case", "apiVersion: v1\nkind: namespace\nmetadata:\n  name: production\n  annotations:\n    helm.sh/hook: pre-install\n",
			"[warn] bootstrap: mon: Helm hook namespace production: lo never deletes an object of this kind, so it applies the object in place\n", true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Setenv("DEBUG", "")
			var errOut bytes.Buffer
			p, ok := planHooks(&errOut, "mon", tc.manifest)
			if ok != tc.ok || errOut.String() != tc.stderr {
				t.Errorf("ok %v, stderr:\n%s\nwant ok %v and:\n%s", ok, errOut.String(), tc.ok, tc.stderr)
			}
			if tc.ok && len(p.recreate) != 0 {
				t.Errorf("recreate %q", p.recreate)
			}
		})
	}
}

// hookCanary is a value in the live objects of the template fixtures. The
// read must never carry it: it gets names, the uid, the resourceVersion
// and a mark, never a value.
const hookCanary = "CANARY-HOOK-VALUE-0727"

// evalHookTemplate runs hookTemplate the way kubectl get -o go-template
// does (k8s.io/cli-runtime printers.GoTemplatePrinter): text/template over
// the object as JSON data, with missing keys allowed
// (--allow-missing-template-keys defaults to true: missingkey=default).
func evalHookTemplate(t *testing.T, object string) string {
	t.Helper()
	var data map[string]any
	if err := json.Unmarshal([]byte(object), &data); err != nil {
		t.Fatalf("fixture: %v", err)
	}
	tmpl, err := template.New("output").Option("missingkey=default").Parse(hookTemplate)
	if err != nil {
		t.Fatalf("the template does not parse: %v", err)
	}
	var buf bytes.Buffer
	if err := tmpl.Execute(&buf, data); err != nil {
		t.Fatalf("the template does not run: %v", err)
	}
	return buf.String()
}

// The template reads a List (what kubectl get -f - prints for a stdin) and
// one object outside a List. A live copy with the annotation helm.sh/hook
// gets the mark, also with an empty value; a copy with other annotations
// or with none gets no mark. A cluster-scoped copy has no namespace. The
// output holds no value of the object.
func TestHookTemplateReadsBothShapes(t *testing.T) {
	job := `{"apiVersion":"batch/v1","kind":"Job","metadata":{"name":"patch","namespace":"mon","uid":"u-1","resourceVersion":"42",
	 "annotations":{"helm.sh/hook":"pre-install,pre-upgrade","note":"` + hookCanary + `"}},"spec":{"x":"` + hookCanary + `"}}`
	sa := `{"apiVersion":"v1","kind":"ServiceAccount","metadata":{"name":"patch-sa","namespace":"mon","uid":"u-2","resourceVersion":"7","annotations":{"other":"` + hookCanary + `"}}}`
	cr := `{"apiVersion":"rbac.authorization.k8s.io/v1","kind":"ClusterRole","metadata":{"name":"patch","uid":"u-3","resourceVersion":"9","annotations":{"helm.sh/hook":""}}}`
	bare := `{"apiVersion":"v1","kind":"ConfigMap","metadata":{"name":"bare","namespace":"mon","uid":"u-4","resourceVersion":"1"},"data":{"k":"` + hookCanary + `"}}`
	for _, tc := range []struct {
		name, object, want string
		copies             []hookCopy
	}{
		{"a List", `{"apiVersion":"v1","kind":"List","metadata":{"resourceVersion":""},"items":[` + job + `,` + sa + `,` + cr + `,` + bare + `]}`,
			"H\tbatch/v1\tJob\tmon\tpatch\tu-1\t42\thook\n" +
				"H\tv1\tServiceAccount\tmon\tpatch-sa\tu-2\t7\t\n" +
				"H\trbac.authorization.k8s.io/v1\tClusterRole\t\tpatch\tu-3\t9\thook\n" +
				"H\tv1\tConfigMap\tmon\tbare\tu-4\t1\t\n",
			[]hookCopy{
				{"batch/v1", "Job", "mon", "patch", "u-1", "42", true},
				{"v1", "ServiceAccount", "mon", "patch-sa", "u-2", "7", false},
				{"rbac.authorization.k8s.io/v1", "ClusterRole", "", "patch", "u-3", "9", true},
				{"v1", "ConfigMap", "mon", "bare", "u-4", "1", false},
			}},
		{"an empty List", `{"apiVersion":"v1","kind":"List","metadata":{"resourceVersion":""},"items":[]}`,
			"H\tv1\tList\t\t\t\t\t\n", nil},
		{"one object", job, "H\tbatch/v1\tJob\tmon\tpatch\tu-1\t42\thook\n", []hookCopy{{"batch/v1", "Job", "mon", "patch", "u-1", "42", true}}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			got := evalHookTemplate(t, tc.object)
			if got != tc.want {
				t.Fatalf("output:\n%q\nwant:\n%q", got, tc.want)
			}
			if strings.Contains(got, hookCanary) {
				t.Fatal("the read carries a value of the object")
			}
			if copies, ok := parseHookCopies(got); !ok || !slices.Equal(copies, tc.copies) {
				t.Errorf("parsed %+v (ok %v), want %+v", copies, ok, tc.copies)
			}
		})
	}
}

// A read with a line of another shape, or a line with no name that is not
// the line of an empty List, is no read: lo does not know what is live.
// bats: "Helm hooks: a read of another shape stops the entry".
func TestParseHookCopiesRefusesOtherShapes(t *testing.T) {
	for _, out := range []string{
		"H\tbatch/v1\tJob\tmon\tpatch\tu-1\thook\n",              // seven fields
		"H\tbatch/v1\tJob\tmon\tpatch\tu-1\t42\thook\tx\n",       // nine fields
		"X\tbatch/v1\tJob\tmon\tpatch\tu-1\t42\thook\n",          // not H
		"H\tbatch/v1\tJob\tmon\t\tu-1\t42\thook\n",               // no name
		"H\tv1\tList\t\t\tu-1\t\t\n",                             // a List line with a uid
		"<no value>\n",                                           // a missing key
		"H\tbatch/v1\tJob\tmon\tpatch\tu-1\t42\thook\ntruncated", // a cut line
	} {
		if copies, ok := parseHookCopies(out); ok {
			t.Errorf("%q reads as %+v", out, copies)
		}
	}
	if copies, ok := parseHookCopies(""); !ok || copies != nil {
		t.Errorf("no output reads as %+v %v", copies, ok)
	}
}

// The bash tree holds the same template as the Go code
// (_BOOTSTRAP_HOOK_TEMPLATE): the two reads send the same argv.
func TestHookTemplateMatchesTheBashTwin(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", ".lok8s", "libs", "bootstrap"))
	if err != nil {
		t.Fatal(err)
	}
	var found []string
	for line := range strings.SplitSeq(string(raw), "\n") {
		if v, ok := strings.CutPrefix(line, "_BOOTSTRAP_HOOK_TEMPLATE='"); ok {
			found = append(found, strings.TrimSuffix(v, "'"))
		}
	}
	if len(found) != 1 || found[0] != hookTemplate {
		t.Errorf("the bash template:\n%q\nwant:\n%q", found, hookTemplate)
	}
}

// The delete of a live copy: the path from the API resource (core and
// named group, namespaced and cluster-scoped), the DeleteOptions with the
// preconditions uid and resourceVersion of the read. A word that lo does
// not put into a path, or an empty uid or resourceVersion, builds no
// delete. The wait gets one JSON document for each copy. bats: "Helm
// hooks: the delete of a live copy has its path and its preconditions".
// The stdin of the wait has no "---" line: kubectl v1.31 fails to parse a
// JSON stream with one.
func TestHookDeleteRequest(t *testing.T) {
	job := hookCopy{"batch/v1", "Job", "mon", "patch", "u-1", "42", true}
	d, ok := hookDeleteRequest(job, apiResource{"Job", "jobs", true})
	if !ok || d.path != "/apis/batch/v1/namespaces/mon/jobs/patch" ||
		d.body != `{"kind":"DeleteOptions","apiVersion":"v1","preconditions":{"uid":"u-1","resourceVersion":"42"},"propagationPolicy":"Background"}`+"\n" {
		t.Errorf("delete %+v ok %v", d, ok)
	}
	cr := hookCopy{"rbac.authorization.k8s.io/v1", "ClusterRole", "", "system:patch", "u-3", "9", true}
	if d, ok := hookDeleteRequest(cr, apiResource{"ClusterRole", "clusterroles", false}); !ok || d.path != "/apis/rbac.authorization.k8s.io/v1/clusterroles/system:patch" {
		t.Errorf("delete %+v ok %v", d, ok)
	}
	sa := hookCopy{"v1", "ServiceAccount", "mon", "patch-sa", "u-2", "7", true}
	if d, ok := hookDeleteRequest(sa, apiResource{"ServiceAccount", "serviceaccounts", true}); !ok || d.path != "/api/v1/namespaces/mon/serviceaccounts/patch-sa" {
		t.Errorf("delete %+v ok %v", d, ok)
	}
	for _, c := range []hookCopy{
		{"batch/v1", "Job", "mon", "a/b", "u", "1", true},
		{"batch/v1", "Job", "mon", "a?b", "u", "1", true},
		{"batch/v1", "Job", "mon", "..", "u", "1", true},
		{"batch/v1", "Job", "m/n", "a", "u", "1", true},
		{"batch/v1", "Job", "mon", "a", "", "1", true},
		{"batch/v1", "Job", "mon", "a", "u", "", true},
		{"batch/v1", "Job", "mon", "a", "u\"", "1", true},
		{"Batch/v1", "Job", "mon", "a", "u", "1", true},
		{"a/b/v1", "Job", "mon", "a", "u", "1", true},
	} {
		if d, ok := hookDeleteRequest(c, apiResource{"Job", "jobs", true}); ok {
			t.Errorf("%+v builds %+v", c, d)
		}
	}
	if _, ok := hookDeleteRequest(job, apiResource{"Job", "jobs/x", true}); ok {
		t.Error("a plural with a slash builds a delete")
	}
	want := `{"apiVersion":"batch/v1","kind":"Job","metadata":{"name":"patch","namespace":"mon"}}
{"apiVersion":"rbac.authorization.k8s.io/v1","kind":"ClusterRole","metadata":{"name":"system:patch"}}
`
	if got := hookWaitManifest([]hookCopy{job, cr}); got != want {
		t.Errorf("wait stdin:\n%s\nwant:\n%s", got, want)
	}
}

// hookAPIAnswer is the answer of kubectl get --raw <path>: out on stdout,
// or err on stderr with exit 1.
type hookAPIAnswer struct{ out, err string }

// hookStdAPI is the discovery of a cluster: the core group, batch,
// apiextensions and rbac. Another path answers NotFound.
func hookStdAPI() map[string]hookAPIAnswer {
	return map[string]hookAPIAnswer{
		"/api/v1": {out: `{"kind":"APIResourceList","groupVersion":"v1","resources":[` +
			`{"name":"configmaps","kind":"ConfigMap","namespaced":true},{"name":"namespaces","kind":"Namespace","namespaced":false},` +
			`{"name":"namespaces/status","kind":"Namespace","namespaced":false},{"name":"pods","kind":"Pod","namespaced":true},` +
			`{"name":"serviceaccounts","kind":"ServiceAccount","namespaced":true},{"name":"serviceaccounts/token","kind":"TokenRequest","namespaced":true}]}`},
		"/apis/batch/v1": {out: `{"kind":"APIResourceList","groupVersion":"batch/v1","resources":[` +
			`{"name":"jobs","singularName":"job","kind":"Job","namespaced":true,"verbs":["delete"]},{"name":"jobs/status","kind":"Job","namespaced":true}]}`},
		"/apis/rbac.authorization.k8s.io/v1": {out: `{"resources":[{"name":"clusterroles","kind":"ClusterRole","namespaced":false}]}`},
	}
}

const hookNotFound = "Error from server (NotFound): the server could not find the requested resource"

// hookHandler answers kubectl for the engine tests: get --raw <path>
// answers api (a missing path answers NotFound), the read of the live
// copies prints read (with readErr on stderr it exits 1), a delete of a
// path in deleteErr prints it on stderr and exits 1, the wait exits
// waitRC, the read of the field managers finds no live object, and the
// apply and the diff work. calls gets each call in order: "api <path>",
// "get" (the read of the live copies), "delete <path>", "wait", "read"
// (the read of the field managers), "apply" or "diff". stdins gets the
// stdin of each verb, envs the Env of each call of the hooks. on, when
// set, runs at each call with its name.
type hookHandler struct {
	api           map[string]hookAPIAnswer
	read, readErr string
	deleteErr     map[string]string
	waitRC        int
	calls         []string
	stdins        map[string][]string
	envs          [][]string
	on            func(call string)
}

func (h *hookHandler) handle(c execx.Cmd) error {
	verb := ""
	if len(c.Args) > 2 {
		verb = c.Args[2]
	}
	call := verb
	switch {
	case isFieldManagerRead(c):
		verb, call = "read", "read"
	case (verb == "get" || verb == "delete") && len(c.Args) > 4 && c.Args[3] == "--raw":
		if verb == "get" {
			verb = "api"
		}
		call = verb + " " + c.Args[4]
	}
	h.calls = append(h.calls, call)
	if h.on != nil {
		h.on(call)
	}
	if c.Stdin != nil {
		raw, _ := io.ReadAll(c.Stdin)
		if h.stdins == nil {
			h.stdins = map[string][]string{}
		}
		h.stdins[verb] = append(h.stdins[verb], string(raw))
	}
	switch verb {
	case "api":
		h.envs = append(h.envs, c.Env)
		a, found := h.api[c.Args[4]]
		if !found {
			a = hookAPIAnswer{err: hookNotFound}
		}
		fmt.Fprint(c.Stdout, a.out)
		if a.err != "" {
			fmt.Fprintln(c.Stderr, a.err)
			return &rcError{1}
		}
	case "get":
		h.envs = append(h.envs, c.Env)
		fmt.Fprint(c.Stdout, h.read)
		if h.readErr != "" {
			fmt.Fprintln(c.Stderr, h.readErr)
			return &rcError{1}
		}
	case "delete":
		h.envs = append(h.envs, c.Env)
		fmt.Fprintln(c.Stdout, `{"kind":"Job","data":"`+hookCanary+`"}`)
		if msg, found := h.deleteErr[c.Args[4]]; found {
			fmt.Fprintln(c.Stderr, msg)
			return &rcError{1}
		}
	case "wait":
		h.envs = append(h.envs, c.Env)
		if h.waitRC != 0 {
			return &rcError{h.waitRC}
		}
	}
	return nil
}

// hookJob is an entry that renders manifest, with DEBUG off: the tests
// compare stderr line for line.
func hookJob(t *testing.T, manifest string) (*Engine, *fakeRunner, Job) {
	t.Helper()
	t.Setenv("DEBUG", "")
	e, f, _, _, p := testEngine(t)
	writeStackAddon(t, p)
	f.manifest = manifest
	kc := writeKubeconfig(t, p)
	return e, f, Job{Name: "testcni", Dir: filepath.Join(p.Lok8s, "addons", "testcni"), Kubeconfig: kc}
}

// The live read of the fixture: the Job is a hook, the ServiceAccount of
// the same name is not.
const hookRead = "H\tbatch/v1\tJob\tmon\tpatch\tu-1\t42\thook\nH\tv1\tServiceAccount\tmon\tpatch-sa\tu-2\t7\t\n"

// The body of the delete of the Job of hookRead.
const hookJobDelete = `{"kind":"DeleteOptions","apiVersion":"v1","preconditions":{"uid":"u-1","resourceVersion":"42"},"propagationPolicy":"Background"}` + "\n"

// A real run reads the API of each hook that it creates again, reads the
// live copies of these hooks, deletes each copy with the annotation with
// the preconditions of the read, waits until it is gone, then checks the
// field managers and applies the render without the hooks that it leaves
// out. Each call of the hooks runs with the kubectl user defaults off, and
// lo prints no kubectl output. bats: "Helm hooks: lo deletes each live
// copy with the annotation, and names a live object without it".
func TestApplyOneCreatesTheHelmHooksAgain(t *testing.T) {
	e, f, job := hookJob(t, hookFixture)
	h := &hookHandler{api: hookStdAPI(), read: hookRead}
	f.handler = h.handle
	var errOut bytes.Buffer
	if rc := e.applyOne(t.Context(), job, io.Discard, &errOut); rc != 0 {
		t.Fatalf("rc = %d\n%s", rc, errOut.String())
	}
	if want := []string{"api /apis/batch/v1", "api /api/v1", "get", "delete /apis/batch/v1/namespaces/mon/jobs/patch", "wait", "read", "apply"}; !slices.Equal(h.calls, want) {
		t.Fatalf("kubectl calls = %q, want %q", h.calls, want)
	}
	assertKubeRCOff(t, h.envs)
	if len(h.envs) != 5 {
		t.Errorf("%d calls of the hooks", len(h.envs))
	}
	getLabels, _, _, err := splitObjects(h.stdins["get"][0])
	if err != nil || !slices.Equal(getLabels, []string{"batch/v1 Job mon/patch", "v1 ServiceAccount mon/patch-sa"}) {
		t.Errorf("the read got %q (%v)", getLabels, err)
	}
	if h.stdins["delete"][0] != hookJobDelete {
		t.Errorf("the delete got %q, want %q", h.stdins["delete"][0], hookJobDelete)
	}
	if want := `{"apiVersion":"batch/v1","kind":"Job","metadata":{"name":"patch","namespace":"mon"}}` + "\n"; h.stdins["wait"][0] != want {
		t.Errorf("the wait got %q, want %q", h.stdins["wait"][0], want)
	}
	applied, _, _, err := splitObjects(h.stdins["apply"][0])
	if want := []string{"v1 ConfigMap mon/plain", "batch/v1 Job mon/patch", "apiextensions.k8s.io/v1 CustomResourceDefinition things.example.com",
		"v1 ServiceAccount mon/patch-sa", "v1 ConfigMap mon/number"}; err != nil || !slices.Equal(applied, want) {
		t.Errorf("the apply got %q (%v), want %q", applied, err, want)
	}
	if h.stdins["read"][0] != h.stdins["apply"][0] {
		t.Error("the read of the field managers and the apply got two manifests")
	}
	want := `[warn] bootstrap: testcni: Helm hook ConfigMap mon/old: Helm does not know one of its events, so lo leaves the hook out, as Helm does
[warn] bootstrap: testcni: Helm hook CustomResourceDefinition things.example.com: lo never deletes an object of this kind, so it applies the object in place
[warn] bootstrap: testcni: Helm hook ConfigMap mon/empty: Helm does not know one of its events, so lo leaves the hook out, as Helm does
bootstrap: testcni: Helm hooks: 2 re-created, 4 left out
[warn] bootstrap: testcni: ServiceAccount mon/patch-sa: the live object is not a Helm hook, so lo does not delete it before the apply
`
	if errOut.String() != want {
		t.Errorf("stderr:\n%s\nwant:\n%s", errOut.String(), want)
	}
}

// An entry with no hook runs as before: no read of the API or of live
// copies, no delete, no line, and the read of the field managers and the
// apply get the render.
func TestApplyOneWithoutHelmHooksRunsAsBefore(t *testing.T) {
	e, f, job := hookJob(t, "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: plain\n  namespace: mon\n")
	h := &hookHandler{}
	f.handler = h.handle
	var errOut bytes.Buffer
	if rc := e.applyOne(t.Context(), job, io.Discard, &errOut); rc != 0 || errOut.Len() != 0 {
		t.Fatalf("rc = %d, stderr:\n%s", rc, errOut.String())
	}
	if !slices.Equal(h.calls, []string{"read", "apply"}) {
		t.Errorf("kubectl calls = %v, want the read of the field managers and the apply", h.calls)
	}
}

// hookThing is a hook of a custom kind at v1beta1, before the Job hook of
// the fixture.
const hookThing = "apiVersion: example.com/v1beta1\nkind: Thing\nmetadata:\n  name: t\n  namespace: mon\n  annotations:\n    helm.sh/hook: post-install\n---\n" + hookJobDoc

// withAPI is hookStdAPI with more answers.
func withAPI(more map[string]hookAPIAnswer) map[string]hookAPIAnswer {
	api := hookStdAPI()
	for k, v := range more {
		api[k] = v
	}
	return api
}

// Each step of the hooks that fails stops the entry before its apply, and
// lo does not print the kubectl message: a read of the API that fails or
// that has an unknown shape, a kind that the server serves at another
// version only, each error of the read of the live copies (also a webhook
// error with a part of the output, and a missing CRD), a read of another
// shape, a live copy that answers no hook, a precondition that fails, a
// delete or a wait that fails. A kind that the server does not serve at
// any version has no live copy. bats: the cases of each step.
func TestApplyOneHelmHookFailures(t *testing.T) {
	const (
		thingRead  = "H\tbatch/v1\tJob\tmon\tpatch\tu-1\t42\thook\n"
		readFail   = "[error] bootstrap: testcni: lo cannot read the live copies of the Helm hooks (kubectl get exited 1), so it does not apply the entry\n"
		shapeFail  = "[error] bootstrap: testcni: lo cannot read the live copies of the Helm hooks (the answer has an unknown shape), so it does not apply the entry\n"
		otherVer   = "[error] bootstrap: testcni: Helm hook Thing mon/t: the server serves its kind at another version only, so lo cannot tell if a live copy exists and does not apply the entry\n"
		jobDelete  = "delete /apis/batch/v1/namespaces/mon/jobs/patch"
		thingGroup = `{"kind":"APIGroup","name":"example.com","versions":[{"groupVersion":"example.com/v1","version":"v1"}]}`
		thingV1    = `{"resources":[{"name":"things","kind":"Thing","namespaced":true}]}`
	)
	for _, tc := range []struct {
		name, manifest string
		h              hookHandler
		rc             int
		calls          []string
		stderr         string
	}{
		{"the read fails", hookFixture, hookHandler{api: hookStdAPI(), readErr: "Error from server (Forbidden): jobs is forbidden: CANARY-HOOK-READ"}, 1,
			[]string{"api /apis/batch/v1", "api /api/v1", "get"}, readFail},
		{"a webhook error with a part of the output", hookFixture,
			hookHandler{api: hookStdAPI(), read: hookRead, readErr: "Error from server (InternalError): Internal error occurred: failed calling webhook \"CANARY-HOOK-READ\""}, 1,
			[]string{"api /apis/batch/v1", "api /api/v1", "get"}, readFail},
		{"a missing CRD in the read", hookFixture,
			hookHandler{api: hookStdAPI(), read: hookRead, readErr: `error: resource mapping not found for name: "x" namespace: "": no matches for kind "Thing" in version "CANARY-HOOK-READ"`}, 1,
			[]string{"api /apis/batch/v1", "api /api/v1", "get"}, readFail},
		{"a read of another shape", hookFixture, hookHandler{api: hookStdAPI(), read: "H\tbatch/v1\tJob\tmon\tpatch\thook\n"}, 1,
			[]string{"api /apis/batch/v1", "api /api/v1", "get"}, shapeFail},
		{"a line with no name", hookFixture, hookHandler{api: hookStdAPI(), read: "H\tbatch/v1\tJob\tmon\t\tu-1\t42\thook\n"}, 1,
			[]string{"api /apis/batch/v1", "api /api/v1", "get"}, shapeFail},
		{"the delete fails", hookFixture, hookHandler{api: hookStdAPI(), read: hookRead,
			deleteErr: map[string]string{"/apis/batch/v1/namespaces/mon/jobs/patch": "Error from server (Forbidden): CANARY-HOOK-READ"}}, 1,
			[]string{"api /apis/batch/v1", "api /api/v1", "get", jobDelete},
			"[error] bootstrap: testcni: lo cannot delete the live copies of the Helm hooks (kubectl delete exited 1), so it does not apply the entry\n"},
		{"a precondition fails", hookFixture, hookHandler{api: hookStdAPI(), read: hookRead,
			deleteErr: map[string]string{"/apis/batch/v1/namespaces/mon/jobs/patch": `Error from server (Conflict): Operation cannot be fulfilled on jobs.batch "patch": Precondition failed: UID in precondition: u-1, UID in object meta: CANARY-HOOK-READ`}}, 1,
			[]string{"api /apis/batch/v1", "api /api/v1", "get", jobDelete},
			"[error] bootstrap: testcni: Job mon/patch: the live copy changed after the read, so lo does not delete it and does not apply the entry\n"},
		{"the wait fails", hookFixture, hookHandler{api: hookStdAPI(), read: hookRead, waitRC: 1}, 1,
			[]string{"api /apis/batch/v1", "api /api/v1", "get", jobDelete, "wait"},
			"[error] bootstrap: testcni: lo cannot wait until the live copies of the Helm hooks are gone (kubectl wait exited 1), so it does not apply the entry\n"},
		{"no live copy", hookFixture, hookHandler{api: hookStdAPI(), read: "H\tv1\tList\t\t\t\t\t\n"}, 0,
			[]string{"api /apis/batch/v1", "api /api/v1", "get", "read", "apply"}, ""},
		{"a live copy that lo did not ask for", hookFixture,
			hookHandler{api: hookStdAPI(), read: hookRead + "H\trbac.authorization.k8s.io/v1\tClusterRole\t\tpatch\tu-3\t9\thook\n"}, 1,
			[]string{"api /apis/batch/v1", "api /api/v1", "get"},
			"[error] bootstrap: testcni: the read gave ClusterRole patch, which lo did not ask for, so it does not apply the entry\n"},
		{"a live copy in another namespace", hookFixture,
			hookHandler{api: hookStdAPI(), read: "H\tbatch/v1\tJob\tother\tpatch\tu-1\t42\thook\n"}, 1,
			[]string{"api /apis/batch/v1", "api /api/v1", "get"},
			"[error] bootstrap: testcni: the read gave Job other/patch, which lo did not ask for, so it does not apply the entry\n"},
		{"a live copy two times", hookFixture,
			hookHandler{api: hookStdAPI(), read: hookRead + "H\tbatch/v1\tJob\tmon\tpatch\tu-9\t43\thook\n"}, 1,
			[]string{"api /apis/batch/v1", "api /api/v1", "get"},
			"[error] bootstrap: testcni: the read gave Job mon/patch, which lo did not ask for, so it does not apply the entry\n"},
		{"a live copy of the kind in lower case", hookFixture,
			hookHandler{api: hookStdAPI(), read: "H\tbatch/v1\tjob\tmon\tpatch\tu-1\t42\thook\n"}, 1,
			[]string{"api /apis/batch/v1", "api /api/v1", "get"},
			"[error] bootstrap: testcni: the read gave job mon/patch, which lo did not ask for, so it does not apply the entry\n"},
		{"a live copy at another version", hookFixture,
			hookHandler{api: hookStdAPI(), read: "H\tbatch/v1beta1\tJob\tmon\tpatch\tu-1\t42\thook\n"}, 1,
			[]string{"api /apis/batch/v1", "api /api/v1", "get"},
			"[error] bootstrap: testcni: the read gave Job mon/patch, which lo did not ask for, so it does not apply the entry\n"},
		{"a name that lo does not put into a path", strings.Replace(hookJobDoc, "name: patch", "name: a?b", 1),
			hookHandler{api: hookStdAPI(), read: "H\tbatch/v1\tJob\tmon\ta?b\tu-1\t42\thook\n"}, 1,
			[]string{"api /apis/batch/v1", "get"},
			"[error] bootstrap: testcni: Job mon/a?b: lo cannot build the delete of the live copy, so it does not apply the entry\n"},
		{"a live copy with no uid", hookJobDoc,
			hookHandler{api: hookStdAPI(), read: "H\tbatch/v1\tJob\tmon\tpatch\t\t42\thook\n"}, 1,
			[]string{"api /apis/batch/v1", "get"},
			"[error] bootstrap: testcni: Job mon/patch: lo cannot build the delete of the live copy, so it does not apply the entry\n"},
		{"a cluster-scoped live copy", "apiVersion: rbac.authorization.k8s.io/v1\nkind: ClusterRole\nmetadata:\n  name: system:patch\n  annotations:\n    helm.sh/hook: pre-install\n",
			hookHandler{api: hookStdAPI(), read: "H\trbac.authorization.k8s.io/v1\tClusterRole\t\tsystem:patch\tu-3\t9\thook\n"}, 0,
			[]string{"api /apis/rbac.authorization.k8s.io/v1", "get", "delete /apis/rbac.authorization.k8s.io/v1/clusterroles/system:patch", "wait", "read", "apply"}, ""},
		{"the read of the API fails", hookFixture,
			hookHandler{api: withAPI(map[string]hookAPIAnswer{"/apis/batch/v1": {err: "Error from server (ServiceUnavailable): CANARY-HOOK-READ"}})}, 1,
			[]string{"api /apis/batch/v1"},
			"[error] bootstrap: testcni: lo cannot read the API /apis/batch/v1 (kubectl get --raw exited 1), so it does not apply the entry\n"},
		{"an answer of the API of another shape", hookFixture,
			hookHandler{api: withAPI(map[string]hookAPIAnswer{"/apis/batch/v1": {out: `["` + hookCanary + `"]`}})}, 1,
			[]string{"api /apis/batch/v1"},
			"[error] bootstrap: testcni: lo cannot read the API /apis/batch/v1 (the answer has an unknown shape), so it does not apply the entry\n"},
		{"a kind that the server does not serve", hookThing, hookHandler{api: hookStdAPI(), read: thingRead}, 0,
			[]string{"api /apis/example.com/v1beta1", "api /apis/example.com", "api /apis/batch/v1", "get", jobDelete, "wait", "read", "apply"}, ""},
		{"a version that the server does not serve any more", hookThing,
			hookHandler{api: withAPI(map[string]hookAPIAnswer{"/apis/example.com": {out: thingGroup}, "/apis/example.com/v1": {out: thingV1}}), read: thingRead}, 1,
			[]string{"api /apis/example.com/v1beta1", "api /apis/example.com", "api /apis/example.com/v1"}, otherVer},
		{"a kind at another version of a served version", hookThing,
			hookHandler{api: withAPI(map[string]hookAPIAnswer{
				"/apis/example.com/v1beta1": {out: `{"resources":[{"name":"others","kind":"Other","namespaced":true}]}`},
				"/apis/example.com":         {out: `{"versions":[{"version":"v1beta1"},{"version":"v1"}]}`},
				"/apis/example.com/v1":      {out: thingV1}}), read: thingRead}, 1,
			[]string{"api /apis/example.com/v1beta1", "api /apis/example.com", "api /apis/example.com/v1"}, otherVer},
		{"a kind at no version of a served group", hookThing,
			hookHandler{api: withAPI(map[string]hookAPIAnswer{
				"/apis/example.com/v1beta1": {out: `{"resources":[]}`},
				"/apis/example.com":         {out: `{"versions":[{"version":"v1beta1"},{"version":"v1"}]}`},
				"/apis/example.com/v1":      {out: `{"resources":[{"name":"others","kind":"Other","namespaced":true}]}`}}), read: thingRead}, 0,
			[]string{"api /apis/example.com/v1beta1", "api /apis/example.com", "api /apis/example.com/v1", "api /apis/batch/v1", "get", jobDelete, "wait", "read", "apply"}, ""},
		{"a version of the group that the server does not serve", hookThing,
			hookHandler{api: withAPI(map[string]hookAPIAnswer{"/apis/example.com": {out: thingGroup}}), read: thingRead}, 1,
			[]string{"api /apis/example.com/v1beta1", "api /apis/example.com", "api /apis/example.com/v1"},
			"[error] bootstrap: testcni: lo cannot read the API /apis/example.com/v1 (the server does not serve it), so it does not apply the entry\n"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			e, f, job := hookJob(t, tc.manifest)
			h := tc.h
			f.handler = h.handle
			var errOut bytes.Buffer
			if rc := e.applyOne(t.Context(), job, io.Discard, &errOut); rc != tc.rc {
				t.Fatalf("rc = %d, want %d\n%s", rc, tc.rc, errOut.String())
			}
			if !slices.Equal(h.calls, tc.calls) {
				t.Errorf("kubectl calls = %q, want %q", h.calls, tc.calls)
			}
			if !strings.HasSuffix(errOut.String(), tc.stderr) {
				t.Errorf("stderr:\n%s\nwant the end %q", errOut.String(), tc.stderr)
			}
			for _, leak := range []string{"CANARY", "Thing\"", "deleted"} {
				if strings.Contains(errOut.String(), leak) {
					t.Errorf("lo printed the kubectl output %q:\n%s", leak, errOut.String())
				}
			}
		})
	}
}

// The delete checks the kind on the live copy, as the API server gave it:
// a hook that the render writes as "namespace" (kubectl maps a kind in
// lower case) answers with the live Namespace, and lo does not delete it.
// The plan never gives such a hook (it compares the kinds in any case), so
// this test gives the plan by hand. bats: "Helm hooks: the delete refuses
// a kind that lo never deletes, as the server gave it".
func TestRecreateHooksRefusesAKeptKindOfTheServer(t *testing.T) {
	const ns = "apiVersion: v1\nkind: namespace\nmetadata:\n  name: production\n  annotations:\n    helm.sh/hook: pre-install\n"
	e, f, job := hookJob(t, ns)
	h := &hookHandler{api: hookStdAPI(), read: "H\tv1\tNamespace\t\tproduction\tu-5\t3\thook\n"}
	f.handler = h.handle
	var errOut bytes.Buffer
	if e.recreateHooks(t.Context(), &errOut, job.Name, job.Kubeconfig, ns, hookPlan{recreate: []string{"v1 namespace production"}}) {
		t.Fatal("the hook went on")
	}
	if want := []string{"api /api/v1", "get"}; !slices.Equal(h.calls, want) {
		t.Errorf("kubectl calls = %q, want %q", h.calls, want)
	}
	if want := "[error] bootstrap: testcni: Namespace production: lo never deletes an object of this kind, so it does not apply the entry\n"; errOut.String() != want {
		t.Errorf("stderr:\n%s\nwant %q", errOut.String(), want)
	}
}

// A cancel stops the hooks with no [error] line (the run reports the
// cancel), and no call comes after it: no delete after a cancel in the
// read of the API or of the live copies, no wait after a cancel in a
// delete.
func TestRecreateHooksCancel(t *testing.T) {
	for _, at := range []string{"api /apis/batch/v1", "get", "delete /apis/batch/v1/namespaces/mon/jobs/patch", "wait"} {
		t.Run(at, func(t *testing.T) {
			e, f, job := hookJob(t, hookFixture)
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			h := &hookHandler{api: hookStdAPI(), read: hookRead, on: func(call string) {
				if call == at {
					cancel()
				}
			}}
			f.handler = h.handle
			p, _ := planHooks(io.Discard, job.Name, hookFixture)
			var errOut bytes.Buffer
			if e.recreateHooks(ctx, &errOut, job.Name, job.Kubeconfig, hookFixture, p) {
				t.Fatal("a cancelled step went on")
			}
			if strings.Contains(errOut.String(), "[error]") {
				t.Errorf("stderr:\n%s", errOut.String())
			}
			if h.calls[len(h.calls)-1] != at {
				t.Errorf("kubectl calls = %q: a call after the cancel at %q", h.calls, at)
			}
		})
	}
}

// Two live copies to delete: lo checks both before the first delete, and
// a precondition that fails on the second stops the entry with no wait.
func TestRecreateHooksTwoDeletes(t *testing.T) {
	e, f, job := hookJob(t, hookFixture)
	h := &hookHandler{api: hookStdAPI(), read: "H\tbatch/v1\tJob\tmon\tpatch\tu-1\t42\thook\nH\tv1\tServiceAccount\tmon\tpatch-sa\tu-2\t7\thook\n",
		deleteErr: map[string]string{"/api/v1/namespaces/mon/serviceaccounts/patch-sa": "Warning: x\nError from server (Conflict): Precondition failed"}}
	f.handler = h.handle
	p, _ := planHooks(io.Discard, job.Name, hookFixture)
	var errOut bytes.Buffer
	if e.recreateHooks(t.Context(), &errOut, job.Name, job.Kubeconfig, hookFixture, p) {
		t.Fatal("the hooks went on")
	}
	if want := []string{"api /apis/batch/v1", "api /api/v1", "get", "delete /apis/batch/v1/namespaces/mon/jobs/patch", "delete /api/v1/namespaces/mon/serviceaccounts/patch-sa"}; !slices.Equal(h.calls, want) {
		t.Errorf("kubectl calls = %q, want %q", h.calls, want)
	}
	if want := `{"kind":"DeleteOptions","apiVersion":"v1","preconditions":{"uid":"u-2","resourceVersion":"7"},"propagationPolicy":"Background"}` + "\n"; h.stdins["delete"][1] != want {
		t.Errorf("the second delete got %q", h.stdins["delete"][1])
	}
	if want := "[error] bootstrap: testcni: ServiceAccount mon/patch-sa: the live copy changed after the read, so lo does not delete it and does not apply the entry\n"; errOut.String() != want {
		t.Errorf("stderr:\n%s\nwant %q", errOut.String(), want)
	}
}

// An entry with hooks that lo leaves out and an object without a hook:
// the apply gets the object only, and no call reads the API or live
// copies.
func TestApplyOneOnlyHooksThatLoLeavesOut(t *testing.T) {
	e, f, job := hookJob(t, "apiVersion: v1\nkind: Pod\nmetadata:\n  name: test-conn\n  annotations:\n    helm.sh/hook: test\n---\n"+
		"apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: keep\n---\napiVersion: batch/v1\nkind: Job\nmetadata:\n  name: odd\n  annotations:\n    helm.sh/hook: pre-install,typo\n")
	h := &hookHandler{}
	f.handler = h.handle
	var errOut bytes.Buffer
	if rc := e.applyOne(t.Context(), job, io.Discard, &errOut); rc != 0 {
		t.Fatalf("rc = %d\n%s", rc, errOut.String())
	}
	if !slices.Equal(h.calls, []string{"read", "apply"}) {
		t.Errorf("kubectl calls = %v, want the read of the field managers and the apply", h.calls)
	}
	if applied, _, _, err := splitObjects(h.stdins["apply"][0]); err != nil || !slices.Equal(applied, []string{"v1 ConfigMap keep"}) {
		t.Errorf("the apply got %q (%v)", applied, err)
	}
	want := "[warn] bootstrap: testcni: Helm hook Job odd: Helm does not know one of its events, so lo leaves the hook out, as Helm does\n" +
		"bootstrap: testcni: Helm hooks: 0 re-created, 2 left out\n"
	if errOut.String() != want {
		t.Errorf("stderr:\n%s\nwant %q", errOut.String(), want)
	}
}

// An entry with only hooks that lo leaves out has nothing to apply: no
// call at all.
func TestApplyOneNothingLeft(t *testing.T) {
	e, f, job := hookJob(t, "apiVersion: v1\nkind: Pod\nmetadata:\n  name: test-conn\n  annotations:\n    helm.sh/hook: test\n")
	h := &hookHandler{}
	f.handler = h.handle
	var errOut bytes.Buffer
	if rc := e.applyOne(t.Context(), job, io.Discard, &errOut); rc != 0 || len(h.calls) != 0 {
		t.Fatalf("rc = %d, calls %v\n%s", rc, h.calls, errOut.String())
	}
}

// A refusal of the plan stops the entry before any call.
func TestApplyOnePlanRefusalCallsNothing(t *testing.T) {
	e, f, job := hookJob(t, hookJobDoc+"---\n"+hookJobDoc)
	h := &hookHandler{api: hookStdAPI()}
	f.handler = h.handle
	var errOut bytes.Buffer
	if rc := e.applyOne(t.Context(), job, io.Discard, &errOut); rc != 1 || len(h.calls) != 0 {
		t.Fatalf("rc = %d, calls %v\n%s", rc, h.calls, errOut.String())
	}
}

// A dry run reads and deletes nothing for the hooks: it diffs the render
// without the hooks that the real run creates again or leaves out, and
// counts them on the line of the entry. It cannot see a live object
// without the annotation, which the real run applies in place: with a hook
// that the real run creates again, a diff with no change is inconclusive
// (rc 2). With only hooks that lo leaves out, it is unchanged.
func TestDryRunLeavesTheHelmHooksOutOfTheDiff(t *testing.T) {
	for _, tc := range []struct {
		name, manifest, line string
		diffed               []string
		code                 int
	}{
		{"hooks created again", hookFixture,
			"bootstrap dry-run: testcni: inconclusive (Helm hooks not diffed) (Helm hooks: 2 re-created, 4 left out)\n",
			[]string{"v1 ConfigMap mon/plain", "apiextensions.k8s.io/v1 CustomResourceDefinition things.example.com", "v1 ConfigMap mon/number"}, 2},
		{"a hook ConfigMap with new data", "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: patch\n  namespace: mon\n  annotations:\n    helm.sh/hook: pre-install\ndata:\n  k: new\n",
			"bootstrap dry-run: testcni: inconclusive (Helm hooks not diffed) (Helm hooks: 1 re-created, 0 left out)\n", nil, 2},
		{"hooks left out only", "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: plain\n---\napiVersion: v1\nkind: Pod\nmetadata:\n  name: t\n  annotations:\n    helm.sh/hook: test\n",
			"bootstrap dry-run: testcni: unchanged (Helm hooks: 0 re-created, 1 left out)\n", []string{"v1 ConfigMap plain"}, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Setenv("DEBUG", "")
			e, f, spec, kc := dryEngine(t, "testcni")
			f.manifest = tc.manifest
			h := &hookHandler{}
			f.handler = h.handle
			err := e.Apply(t.Context(), "test.lok8s.dev", spec, kc)
			var ee *driver.ExitError
			switch {
			case tc.code == 0 && err != nil, tc.code != 0 && (!errors.As(err, &ee) || ee.Code != tc.code):
				t.Fatalf("err = %v, want code %d\n%s", err, tc.code, stderrOf(e))
			}
			for _, c := range h.calls {
				if c != "read" && c != "diff" {
					t.Errorf("the dry run made the call %q", c)
				}
			}
			if !strings.Contains(stdoutOf(e), tc.line) {
				t.Errorf("stdout:\n%s\nwant %q", stdoutOf(e), tc.line)
			}
			if tc.diffed != nil {
				diffed, _, _, err := splitObjects(h.stdins["diff"][0])
				if err != nil || !slices.Equal(diffed, tc.diffed) {
					t.Errorf("the diff got %q (%v), want %q", diffed, err, tc.diffed)
				}
			}
			if strings.Contains(stderrOf(e), "re-created, ") {
				t.Errorf("the dry run printed the line of the real run:\n%s", stderrOf(e))
			}
		})
	}
}

// The mark of the counts, after the client-side marks and before the
// non-repeatable one, with both counts. A result with no hook has no mark.
// The reason of a dry run that did not diff the hooks.
func TestDryResultRendersTheHelmHookCounts(t *testing.T) {
	for _, tc := range []struct {
		r    dryResult
		want string
	}{
		{dryResult{status: dryDiffers, clientSide: 1, hooksRecreated: 3, hooksLeftOut: 2, nonRepeatable: true},
			"differs (client-side owned: 1) (Helm hooks: 3 re-created, 2 left out) (non-repeatable)"},
		{dryResult{status: dryUnchanged, hooksLeftOut: 5}, "unchanged (Helm hooks: 0 re-created, 5 left out)"},
		{dryResult{status: dryInconclusive, reason: reasonHooksNotDiffed, hooksRecreated: 1, hooksLeftOut: 4},
			"inconclusive (Helm hooks not diffed) (Helm hooks: 1 re-created, 4 left out)"},
		{dryResult{status: dryUnchanged}, "unchanged"},
	} {
		if got := tc.r.render(ui.Style{}); got != tc.want {
			t.Errorf("render = %q, want %q", got, tc.want)
		}
	}
}
