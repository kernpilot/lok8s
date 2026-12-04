package bootstrap

// helmhooks_test.go: the Helm hooks of an entry (helmhooks.go). The bats
// twins are in tests/unit/bootstrap_hooks_test.bats, with the same fixture
// and the same class cases (tests/fixtures/helm-hook-classes.txt).

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"maps"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync"
	"testing"
	"text/template"
	"time"

	"github.com/kernpilot/lok8s/internal/driver"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/kapply"
	"github.com/kernpilot/lok8s/internal/ui"
	"gopkg.in/yaml.v3"
	"helm.sh/helm/v3/pkg/releaseutil"
)

// hookFixture is the render of an entry: a ConfigMap with no hook, then one
// hook of each class, an empty hook value, and a ConfigMap with another
// annotation of Helm. Each object is valid: the fake API server
// (hookHandler.refuse) takes it. A value of the hook that is not a string
// is no hook (TestScanHooksEscapeAndValueTypes): the API server refuses
// such an annotation.
const hookFixture = `apiVersion: v1
kind: ConfigMap
metadata:
  name: plain
  namespace: mon
data:
  k: v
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
      containers:
      - name: patch
        image: example.com/patch:1
---
apiVersion: v1
kind: Pod
metadata:
  name: test-conn
  namespace: mon
  annotations:
    helm.sh/hook: test
spec:
  containers:
  - name: test
    image: example.com/test:1
---
apiVersion: batch/v1
kind: Job
metadata:
  name: cleanup
  namespace: mon
  annotations:
    helm.sh/hook: pre-delete
spec:
  template:
    spec:
      restartPolicy: Never
      containers:
      - name: cleanup
        image: example.com/cleanup:1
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
spec:
  group: example.com
  names:
    plural: things
    kind: Thing
  scope: Namespaced
  versions:
  - name: v1
    served: true
    storage: true
    schema:
      openAPIV3Schema:
        type: object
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
    helm.sh/hook-weight: "1"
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
	if !slices.Equal(s.hooks, want) || s.list || s.listHook || s.dup != "" {
		t.Errorf("scan:\n%+v\nwant:\n%+v", s, want)
	}
}

// hookClassCase is one case of tests/fixtures/helm-hook-classes.txt: raw
// is the text in double quotes, value the YAML string of it.
type hookClassCase struct {
	raw, value string
	want       hookClass
}

// hookClassCases reads the class cases that the Go and the bats tests
// share.
func hookClassCases(t *testing.T) []hookClassCase {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join("..", "..", "tests", "fixtures", "helm-hook-classes.txt"))
	if err != nil {
		t.Fatal(err)
	}
	var cases []hookClassCase
	for line := range strings.SplitSeq(strings.TrimSuffix(string(raw), "\n"), "\n") {
		if strings.HasPrefix(line, "#") {
			continue
		}
		i := strings.LastIndex(line, "|")
		if i < 0 {
			t.Fatalf("a case with no class: %q", line)
		}
		var value string
		if err := yaml.Unmarshal([]byte(`"`+line[:i]+`"`), &value); err != nil {
			t.Fatalf("%q: %v", line, err)
		}
		cases = append(cases, hookClassCase{raw: line[:i], value: value, want: hookClass(line[i+1:])})
	}
	// The count of the file: a file that lost its cases fails here.
	if len(cases) != 30 {
		t.Fatalf("%d class cases", len(cases))
	}
	return cases
}

// An event of an install or an upgrade makes a hook run; only the events
// of a test, a delete or a rollback leave it out; any event that Helm does
// not know leaves it out too (also next to known events). Each event is
// trimmed and in lower case. A value with a byte that is not ASCII is
// invalid. The scan of a manifest with the value gives the same class.
// bats: "Helm hooks: the class of each value of helm.sh/hook".
func TestClassifyHook(t *testing.T) {
	for _, tc := range hookClassCases(t) {
		if got := classifyHook(tc.value, "batch", "Job"); got != tc.want {
			t.Errorf("classifyHook(%q) = %s, want %s", tc.value, got, tc.want)
		}
		s, ok := scanHooks("apiVersion: batch/v1\nkind: Job\nmetadata:\n  name: x\n  annotations:\n    helm.sh/hook: \"" + tc.raw + "\"\n")
		if !ok || len(s.hooks) != 1 || s.hooks[0].class != tc.want {
			t.Errorf("the scan of %q gives %+v (ok %v), want %s", tc.raw, s.hooks, ok, tc.want)
		}
	}
}

// lo deletes a hook copy only for the kinds of hookDeletableKinds (the
// group and the kind in any case of its letters). A hook of an install or
// an upgrade of another kind is kept; the kind does not change the other
// classes. bats: "Helm hooks: lo deletes only the kinds of its list, in
// any case".
func TestClassifyHookDeletableKinds(t *testing.T) {
	for _, gk := range [][2]string{
		{"", "Pod"}, {"", "pod"}, {"", "ServiceAccount"}, {"", "SERVICEACCOUNT"}, {"", "ConfigMap"}, {"", "Secret"},
		{"batch", "Job"}, {"batch", "JOB"},
		{"rbac.authorization.k8s.io", "Role"}, {"rbac.authorization.k8s.io", "RoleBinding"},
		{"rbac.authorization.k8s.io", "ClusterRole"}, {"rbac.authorization.k8s.io", "clusterrolebinding"},
	} {
		for value, want := range map[string]hookClass{"post-upgrade": hookRun, "test": hookSkip, "pre-install,typo": hookUnknown} {
			if got := classifyHook(value, gk[0], gk[1]); got != want {
				t.Errorf("%q %s with %q is %s, not %s", gk[0], gk[1], value, got, want)
			}
		}
	}
	for _, gk := range [][2]string{
		{"apiextensions.k8s.io", "CustomResourceDefinition"}, {"", "Namespace"}, {"", "namespace"}, {"", "NAMESPACE"},
		{"", "PersistentVolumeClaim"}, {"", "persistentvolume"}, {"apps", "StatefulSet"}, {"apps", "Deployment"},
		{"", "Service"}, {"batch", "CronJob"}, {"", "Job"}, {"example.com", "Job"}, {"batch.example.com", "Job"},
		{"Batch", "Job"}, {"rbac.authorization.k8s.io", "Pod"}, {"", "Pods"}, {"", "ConfigMapList"}, {"", ""},
	} {
		for value, want := range map[string]hookClass{"post-upgrade": hookKept, "test": hookSkip, "pre-install,typo": hookUnknown} {
			if got := classifyHook(value, gk[0], gk[1]); got != want {
				t.Errorf("%q %s with %q is %s, not %s", gk[0], gk[1], value, got, want)
			}
		}
	}
	if len(hookDeletableKinds) != 9 {
		t.Errorf("the kinds that lo deletes: %v", hookDeletableKinds)
	}
}

// The bash tree deletes the same kinds (the jq function deletable of
// _BOOTSTRAP_HOOK_JQ_DEFS): the two lists have the same pairs.
func TestDeletableKindsMatchTheBashTwin(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", ".lok8s", "libs", "bootstrap"))
	if err != nil {
		t.Fatal(err)
	}
	var def []string
	for line := range strings.SplitSeq(string(raw), "\n") {
		if strings.HasPrefix(line, "def deletable($g): ") {
			def = append(def, line)
		}
	}
	if len(def) != 1 {
		t.Fatalf("%d lines def deletable", len(def))
	}
	bash := map[[2]string]bool{}
	for _, m := range regexp.MustCompile(`\["([^"]*)", "([^"]*)"\]`).FindAllStringSubmatch(def[0], -1) {
		bash[[2]string{m[1], m[2]}] = true
	}
	if !maps.Equal(bash, hookDeletableKinds) {
		t.Errorf("bash deletes %v, Go %v", bash, hookDeletableKinds)
	}
}

// The line of the copies that are gone names each copy, and each copy
// that can be gone; after the apply, each copy as one that can be missing,
// with the path to read. The line of a delete names the copy. bats: "Helm
// hooks: the line of the copies that are gone names each copy …".
func TestHookGoneText(t *testing.T) {
	job := hookCopy{apiVersion: "batch/v1", kind: "Job", namespace: "mon", name: "patch", uid: "u-1", resourceVersion: "42", hook: true,
		path: "/apis/batch/v1/namespaces/mon/jobs/patch"}
	cr := hookCopy{apiVersion: "rbac.authorization.k8s.io/v1", kind: "ClusterRole", name: "r", uid: "u-3", resourceVersion: "9", hook: true,
		path: "/apis/rbac.authorization.k8s.io/v1/clusterroles/r"}
	sa := hookCopy{apiVersion: "v1", kind: "ServiceAccount", namespace: "mon", name: "patch-sa", uid: "u-2", resourceVersion: "7", hook: true,
		path: "/api/v1/namespaces/mon/serviceaccounts/patch-sa"}
	for _, tc := range []struct {
		loss hookLoss
		want string
	}{
		{hookLoss{gone: []hookCopy{job, cr}},
			"bootstrap: mon: the live copies of the Helm hooks Job mon/patch, ClusterRole r are gone and lo did not create them again: run the entry again to create them"},
		{hookLoss{maybe: []hookCopy{job}},
			"bootstrap: mon: the live copies of the Helm hooks Job mon/patch can be gone (lo cannot tell from the result of the delete), and lo did not create them again: run the entry again to create them"},
		{hookLoss{gone: []hookCopy{job, cr}, maybe: []hookCopy{sa}},
			"bootstrap: mon: the live copies of the Helm hooks Job mon/patch, ClusterRole r are gone, the live copies of ServiceAccount mon/patch-sa can be gone (lo cannot tell from the result of the delete), and lo did not create them again: run the entry again to create them"},
		{hookLoss{gone: []hookCopy{job, cr}, maybe: []hookCopy{sa}, applied: true},
			"bootstrap: mon: lo deleted the live copies of the Helm hooks Job mon/patch, ClusterRole r, ServiceAccount mon/patch-sa, and the apply that creates them again failed, so they can be missing: " +
				"to check, read /apis/batch/v1/namespaces/mon/jobs/patch, /apis/rbac.authorization.k8s.io/v1/clusterroles/r, /api/v1/namespaces/mon/serviceaccounts/patch-sa with kubectl get --raw, and run the entry again to create them"},
	} {
		if got := hookGoneText("mon", tc.loss); got != tc.want {
			t.Errorf("got %q, want %q", got, tc.want)
		}
	}
	if !(hookLoss{}).empty() || (hookLoss{maybe: []hookCopy{job}}).empty() {
		t.Error("empty is wrong")
	}
	if got, want := hookDeleteText("mon", cr), "bootstrap: mon: Helm hook ClusterRole r: lo deletes the live copy, so that the apply creates it again (when the run stops before the apply, run the entry again)"; got != want {
		t.Errorf("got %q, want %q", got, want)
	}
}

// The classes of lo match what Helm v3.22.1 (the module of go.mod) does
// with the same value: a hook that Helm keeps runs when one of its events
// is an event of an install or an upgrade, else it is left out; a hook
// that Helm skips is unknown. lo refuses a value with a byte that is not
// ASCII.
func TestClassifyHookMatchesHelm(t *testing.T) {
	log.SetOutput(io.Discard) // Helm logs each hook that it skips
	t.Cleanup(func() { log.SetOutput(os.Stderr) })
	for _, tc := range hookClassCases(t) {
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
		if lo := classifyHook(tc.value, "batch", "Job"); len(generic) != 0 || helm != lo || lo != tc.want {
			t.Errorf("%q: Helm gives %s (%d hooks, %d other objects), lo %s, the case %s", tc.value, helm, len(hooks), len(generic), lo, tc.want)
		}
	}
}

// The name of a hook is escaped, and a value that is not a string is no
// hook. A map key that is not a string does not hide the annotation, the
// name or the namespace. bats: "Helm hooks: the name of a hook is
// escaped".
func TestScanHooksEscapeAndValueTypes(t *testing.T) {
	s, ok := scanHooks("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: \"a\\eb\\\\c\"\n  annotations:\n    helm.sh/hook: test\n")
	if !ok || len(s.hooks) != 1 || s.hooks[0].object != `ConfigMap a\x1bb\\c` {
		t.Errorf("hooks: %+v", s.hooks)
	}
	s, ok = scanHooks("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: n\n  annotations:\n    helm.sh/hook: [test]\n")
	if !ok || len(s.hooks) != 0 {
		t.Errorf("a list value is a hook: %+v", s.hooks)
	}
	s, ok = scanHooks("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: n\n  annotations:\n    helm.sh/hook: 1\n")
	if !ok || len(s.hooks) != 0 {
		t.Errorf("a number value is a hook: %+v", s.hooks)
	}
	s, ok = scanHooks("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: n\n  annotations:\n    1: x\n    helm.sh/hook: test\n")
	if !ok || len(s.hooks) != 1 || s.hooks[0].class != hookSkip {
		t.Errorf("a key that is not a string hides the hook: %+v", s.hooks)
	}
	s, ok = scanHooks("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  1: x\n  name: n\n  namespace: mon\n  annotations:\n    helm.sh/hook: test\n")
	if !ok || len(s.hooks) != 1 || s.hooks[0].label != "v1 ConfigMap mon/n" || s.hooks[0].object != "ConfigMap mon/n" {
		t.Errorf("a key that is not a string hides the name: %+v", s.hooks)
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
// hooks with an event that Helm does not know, and names each hook. The
// objects that it keeps have the content of the render (spec, data).
// bats: "Helm hooks: the plan leaves out the hooks of a test, a delete or
// a rollback, and names each hook".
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
	labels, kept, _, err := splitObjects(p.manifest)
	if err != nil {
		t.Fatal(err)
	}
	if want := []string{"v1 ConfigMap mon/plain", "batch/v1 Job mon/patch",
		"apiextensions.k8s.io/v1 CustomResourceDefinition things.example.com", "v1 ServiceAccount mon/patch-sa",
		"v1 ConfigMap mon/number"}; !slices.Equal(labels, want) {
		t.Errorf("the manifest holds %q", labels)
	}
	_, render, _, err := splitObjects(hookFixture)
	if err != nil {
		t.Fatal(err)
	}
	for _, l := range labels {
		if kept[l] != render[l] {
			t.Errorf("%s changed:\n%s\nthe render:\n%s", l, kept[l], render[l])
		}
	}
	if !strings.Contains(kept["batch/v1 Job mon/patch"], "restartPolicy: OnFailure") || !strings.Contains(kept["v1 ConfigMap mon/plain"], "k: v") {
		t.Errorf("the spec or the data is gone:\n%s", p.manifest)
	}
	want := `[debug] bootstrap: mon: Helm hook Job mon/patch: lo creates it again at each apply
[debug] bootstrap: mon: Helm hook Pod mon/test-conn: left out (lo does not run test, delete and rollback hooks)
[debug] bootstrap: mon: Helm hook Job mon/cleanup: left out (lo does not run test, delete and rollback hooks)
[warn] bootstrap: mon: Helm hook ConfigMap mon/old: Helm does not know one of its events, so lo leaves the hook out, as Helm does
[warn] bootstrap: mon: Helm hook CustomResourceDefinition things.example.com: lo does not delete an object of this kind, so it applies the hook in place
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

// hookJobDoc is a valid Job hook of an install.
const hookJobDoc = "apiVersion: batch/v1\nkind: Job\nmetadata:\n  name: patch\n  namespace: mon\n  annotations:\n    helm.sh/hook: pre-install\n" +
	"spec:\n  template:\n    spec:\n      restartPolicy: Never\n      containers:\n      - name: patch\n        image: example.com/patch:1\n"

// The plan refuses an entry, before any read or delete, with a List next
// to a hook or with a hook (on the List, on an item, in a List in an
// item), a hook value with a byte that is not ASCII, or two objects with
// one identity (the group, the kind in any case and the name, in one
// namespace or with no namespace on one of them) next to a hook. A List
// with no hook in an entry with no hook, and two objects with one identity
// in an entry with no hook, go on as before. A Namespace in lower case and
// a StatefulSet are kept, not created again. bats: "Helm hooks: the plan
// refuses …" cases.
func TestPlanHooksRefusals(t *testing.T) {
	const listItem = "apiVersion: v1\nkind: List\nitems:\n- apiVersion: batch/v1\n  kind: Job\n  metadata:\n    name: cleanup\n    annotations:\n      helm.sh/hook: pre-delete\n"
	const listSelf = "apiVersion: v1\nkind: List\nmetadata:\n  annotations:\n    helm.sh/hook: pre-install\nitems: []\n"
	const listNested = "apiVersion: v1\nkind: List\nitems:\n- apiVersion: v1\n  kind: List\n  items:\n  - apiVersion: v1\n    kind: Namespace\n    metadata:\n      name: production\n      annotations:\n        helm.sh/hook: pre-install\n"
	const listKind = "apiVersion: v1\nkind: ConfigMapList\nitems:\n- apiVersion: v1\n  kind: ConfigMap\n  metadata:\n    name: c\n    annotations:\n      helm.sh/hook: \"\"\n"
	const listPlain = "apiVersion: v1\nkind: List\nitems:\n- apiVersion: v1\n  kind: ConfigMap\n  metadata:\n    name: c\n"
	const job2 = "apiVersion: batch/v1\nkind: Job\nmetadata:\n  name: x\n  namespace: mon\nspec:\n  a: 1\n"
	const job2Other = "apiVersion: batch/v1beta1\nkind: job\nmetadata:\n  name: x\n  namespace: mon\nspec:\n  a: 2\n"
	const jobNoNS = "apiVersion: batch/v1\nkind: Job\nmetadata:\n  name: patch\nspec:\n  a: 3\n"
	const jobOtherNS = "apiVersion: batch/v1\nkind: Job\nmetadata:\n  name: patch\n  namespace: other\n"
	const jobOtherGroup = "apiVersion: example.com/v1\nkind: Job\nmetadata:\n  name: patch\n  namespace: mon\n"
	const testPod = "apiVersion: v1\nkind: Pod\nmetadata:\n  name: t\n  namespace: mon\n  annotations:\n    helm.sh/hook: test\n"
	const nbsp = "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: x\n  namespace: mon\n  annotations:\n    helm.sh/hook: \"\u00a0pre-delete\u00a0\"\n"
	const crole = "apiVersion: rbac.authorization.k8s.io/v1\nkind: ClusterRole\nmetadata:\n  name: r\n  annotations:\n    helm.sh/hook: pre-install\n"
	const crbPlain = "apiVersion: rbac.authorization.k8s.io/v1\nkind: ClusterRoleBinding\nmetadata:\n  name: operator\n  namespace: b\n"
	const listErr = "[error] bootstrap: mon: the manifest holds a List and a Helm hook, so lo does not apply the entry\n"
	for _, tc := range []struct {
		name, manifest, stderr string
		ok                     bool
	}{
		{"a hook on an item of a List", listItem, listErr, false},
		{"a hook on the List", listSelf, listErr, false},
		{"a hook in a List of an item", listNested, listErr, false},
		{"a hook on an item of a *List", listKind, listErr, false},
		{"a List with a hook next to other hooks", hookJobDoc + "---\n" + listItem, listErr, false},
		{"a List with no hook next to a hook", hookJobDoc + "---\n" + listPlain, listErr, false},
		{"a hook next to a List with no hook", listPlain + "---\n" + testPod, listErr, false},
		{"a List with no hook", listPlain, "", true},
		{"a byte that is not ASCII", hookJobDoc + "---\n" + nbsp,
			"[error] bootstrap: mon: Helm hook ConfigMap mon/x: the value of helm.sh/hook holds a character that is not ASCII, so lo does not apply the entry\n", false},
		{"two objects with one identity next to a hook", job2 + "---\n" + job2Other + "---\n" + testPod,
			"[error] bootstrap: mon: the manifest holds job mon/x two times, so lo does not apply the entry\n", false},
		{"two hooks with one identity", hookJobDoc + "---\n" + hookJobDoc,
			"[error] bootstrap: mon: the manifest holds Job mon/patch two times, so lo does not apply the entry\n", false},
		{"a hook and the same object with no namespace", hookJobDoc + "---\n" + jobNoNS,
			"[error] bootstrap: mon: the manifest holds Job patch two times, so lo does not apply the entry\n", false},
		{"an object with no namespace and the same hook", jobNoNS + "---\n" + hookJobDoc,
			"[error] bootstrap: mon: the manifest holds Job mon/patch two times, so lo does not apply the entry\n", false},
		{"two cluster-scoped hooks with one name", crole + "---\n" + crole,
			"[error] bootstrap: mon: the manifest holds ClusterRole r two times, so lo does not apply the entry\n", false},
		{"a cluster-scoped object and a hook with one name in two namespaces", crbPlain + "---\n" + hookCRB,
			"[error] bootstrap: mon: the manifest holds ClusterRoleBinding operator two times, so lo does not apply the entry\n", false},
		{"a cluster-scoped hook and an object with one name in two namespaces", hookCRB + "---\n" + strings.Replace(crbPlain, "kind: ClusterRoleBinding", "kind: clusterrolebinding", 1),
			"[error] bootstrap: mon: the manifest holds clusterrolebinding operator two times, so lo does not apply the entry\n", false},
		{"one name in two namespaces", hookJobDoc + "---\n" + jobOtherNS, "", true},
		{"one name and kind in two groups", hookJobDoc + "---\n" + jobOtherGroup, "", true},
		{"two objects with one identity and no hook", job2 + "---\n" + job2Other, "", true},
		{"two names", job2 + "---\n" + strings.Replace(job2Other, "name: x", "name: y", 1) + "---\n" + testPod, "", true},
		{"a Namespace in lower case", "apiVersion: v1\nkind: namespace\nmetadata:\n  name: production\n  annotations:\n    helm.sh/hook: pre-install\n",
			"[warn] bootstrap: mon: Helm hook namespace production: lo does not delete an object of this kind, so it applies the hook in place\n", true},
		{"a StatefulSet", "apiVersion: apps/v1\nkind: StatefulSet\nmetadata:\n  name: db\n  namespace: mon\n  annotations:\n    helm.sh/hook: post-upgrade\n",
			"[warn] bootstrap: mon: Helm hook StatefulSet mon/db: lo does not delete an object of this kind, so it applies the hook in place\n", true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Setenv("DEBUG", "")
			var errOut bytes.Buffer
			p, ok := planHooks(&errOut, "mon", tc.manifest)
			if ok != tc.ok || errOut.String() != tc.stderr {
				t.Errorf("ok %v, stderr:\n%s\nwant ok %v and:\n%s", ok, errOut.String(), tc.ok, tc.stderr)
			}
			if tc.ok && strings.HasPrefix(tc.name, "a ") && len(p.recreate) != 0 {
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
				{"batch/v1", "Job", "mon", "patch", "u-1", "42", true, ""},
				{"v1", "ServiceAccount", "mon", "patch-sa", "u-2", "7", false, ""},
				{"rbac.authorization.k8s.io/v1", "ClusterRole", "", "patch", "u-3", "9", true, ""},
				{"v1", "ConfigMap", "mon", "bare", "u-4", "1", false, ""},
			}},
		{"an empty List", `{"apiVersion":"v1","kind":"List","metadata":{"resourceVersion":""},"items":[]}`,
			"H\tv1\tList\t\t\t\t\t\n", nil},
		{"one object", job, "H\tbatch/v1\tJob\tmon\tpatch\tu-1\t42\thook\n", []hookCopy{{"batch/v1", "Job", "mon", "patch", "u-1", "42", true, ""}}},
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

// The bash tree holds the same jsonpath of the read of the field managers
// as the Go code (_BOOTSTRAP_CSA_OBJECT is csaObjectTemplate, and
// _BOOTSTRAP_CSA_TEMPLATE expands to csaTemplate): the two reads send the
// same argv, and each O line has the same 7 fields.
func TestCSATemplateMatchesTheBashTwin(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", ".lok8s", "libs", "bootstrap"))
	if err != nil {
		t.Fatal(err)
	}
	var objects, templates []string
	for line := range strings.SplitSeq(string(raw), "\n") {
		if v, ok := strings.CutPrefix(line, "_BOOTSTRAP_CSA_OBJECT='"); ok {
			objects = append(objects, strings.TrimSuffix(v, "'"))
		}
		if v, ok := strings.CutPrefix(line, `_BOOTSTRAP_CSA_TEMPLATE="`); ok {
			templates = append(templates, strings.TrimSuffix(v, `"`))
		}
	}
	if len(objects) != 1 || objects[0] != csaObjectTemplate {
		t.Fatalf("the bash object template:\n%q\nwant:\n%q", objects, csaObjectTemplate)
	}
	if len(templates) != 1 {
		t.Fatalf("the bash template is there %d times, want once: %q", len(templates), templates)
	}
	if got := strings.ReplaceAll(templates[0], "${_BOOTSTRAP_CSA_OBJECT}", objects[0]); got != csaTemplate {
		t.Errorf("the bash template expands to:\n%q\nwant:\n%q", got, csaTemplate)
	}
}

// The [warn] line of a live copy that came after a delete of lo earlier in
// the run: the text of the Go code (hookAfterDeleteText) and the K line of
// the bash tree (bootstrap::_hooks_recreate) are this literal text.
func TestHookAfterDeleteTextMatchesTheBashTwin(t *testing.T) {
	const want = "lo deleted the live copy earlier in this run, and this copy came after that delete " +
		"(for example from the apply that failed), so lo does not delete it again and the apply updates it in place"
	if hookAfterDeleteText != want {
		t.Errorf("hookAfterDeleteText = %q, want %q", hookAfterDeleteText, want)
	}
	raw, err := os.ReadFile(filepath.Join("..", "..", ".lok8s", "libs", "bootstrap"))
	if err != nil {
		t.Fatal(err)
	}
	line := `K) warn "bootstrap: ${_entry}: ${_o}: ` + want + `" ;;`
	if n := strings.Count(string(raw), line); n != 1 {
		t.Errorf("libs/bootstrap holds the line %q %d times, want once", line, n)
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
	job := hookCopy{"batch/v1", "Job", "mon", "patch", "u-1", "42", true, ""}
	d, ok := hookDeleteRequest(job, apiResource{"Job", "jobs", true})
	if !ok || d.path != "/apis/batch/v1/namespaces/mon/jobs/patch" ||
		d.body != `{"kind":"DeleteOptions","apiVersion":"v1","preconditions":{"uid":"u-1","resourceVersion":"42"},"propagationPolicy":"Background"}`+"\n" {
		t.Errorf("delete %+v ok %v", d, ok)
	}
	cr := hookCopy{"rbac.authorization.k8s.io/v1", "ClusterRole", "", "system:patch", "u-3", "9", true, ""}
	if d, ok := hookDeleteRequest(cr, apiResource{"ClusterRole", "clusterroles", false}); !ok || d.path != "/apis/rbac.authorization.k8s.io/v1/clusterroles/system:patch" {
		t.Errorf("delete %+v ok %v", d, ok)
	}
	sa := hookCopy{"v1", "ServiceAccount", "mon", "patch-sa", "u-2", "7", true, ""}
	if d, ok := hookDeleteRequest(sa, apiResource{"ServiceAccount", "serviceaccounts", true}); !ok || d.path != "/api/v1/namespaces/mon/serviceaccounts/patch-sa" {
		t.Errorf("delete %+v ok %v", d, ok)
	}
	for _, c := range []hookCopy{
		{"batch/v1", "Job", "mon", "a/b", "u", "1", true, ""},
		{"batch/v1", "Job", "mon", "a?b", "u", "1", true, ""},
		{"batch/v1", "Job", "mon", "..", "u", "1", true, ""},
		{"batch/v1", "Job", "m/n", "a", "u", "1", true, ""},
		{"batch/v1", "Job", "mon", "a", "", "1", true, ""},
		{"batch/v1", "Job", "mon", "a", "u", "", true, ""},
		{"batch/v1", "Job", "mon", "a", "u\"", "1", true, ""},
		{"Batch/v1", "Job", "mon", "a", "u", "1", true, ""},
		{"a/b/v1", "Job", "mon", "a", "u", "1", true, ""},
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

// The parse of discovery: an APIResourceList must have the groupVersion
// that lo asked for and the list resources, each item an object with a
// name and a kind (strings, not empty) and namespaced (a boolean); a
// subresource is not a kind. An APIGroup must have the name of the group
// and versions that are not empty, each with a version and its
// groupVersion. Another shape is no answer: lo must not read {} as a list
// with no kind (no live copy). bats: "Helm hooks: an answer of discovery
// of another shape stops the entry".
func TestParseDiscoveryShapes(t *testing.T) {
	if r, ok := parseResourceList(`{"kind":"APIResourceList","groupVersion":"batch/v1","resources":[{"name":"jobs","kind":"Job","namespaced":true},{"name":"jobs/status","kind":"Job","namespaced":true}]}`, "batch/v1"); !ok || !slices.Equal(r, []apiResource{{"Job", "jobs", true}}) {
		t.Errorf("list %+v ok %v", r, ok)
	}
	if r, ok := parseResourceList(`{"groupVersion":"v1","resources":[]}`, "v1"); !ok || len(r) != 0 {
		t.Errorf("an empty list %+v ok %v", r, ok)
	}
	for _, raw := range []string{
		`{}`, `{"resources":false}`, `{"resources":[]}`, `{"groupVersion":"batch/v1"}`, `{"groupVersion":"batch/v1","resources":null}`,
		`{"groupVersion":"batch/v2","resources":[]}`, `{"groupVersion":1,"resources":[]}`, `null`, `[]`, `"x"`, ``, `{`,
		`{"groupVersion":"batch/v1","resources":[null]}`,
		`{"groupVersion":"batch/v1","resources":["jobs"]}`,
		`{"groupVersion":"batch/v1","resources":[{"name":"jobs","kind":"Job"}]}`,
		`{"groupVersion":"batch/v1","resources":[{"name":"jobs","kind":"Job","namespaced":"true"}]}`,
		`{"groupVersion":"batch/v1","resources":[{"name":"","kind":"Job","namespaced":true}]}`,
		`{"groupVersion":"batch/v1","resources":[{"name":"jobs","kind":"","namespaced":true}]}`,
		`{"groupVersion":"batch/v1","resources":[{"name":"jobs","kind":1,"namespaced":true}]}`,
		`{"groupVersion":"batch/v1","resources":[{"name":"jobs/status","namespaced":true}]}`,
	} {
		if r, ok := parseResourceList(raw, "batch/v1"); ok {
			t.Errorf("%s reads as %+v", raw, r)
		}
	}
	if v, ok := parseGroup(`{"kind":"APIGroup","name":"example.com","versions":[{"groupVersion":"example.com/v1","version":"v1"},{"groupVersion":"example.com/v1beta1","version":"v1beta1"}]}`, "example.com"); !ok || !slices.Equal(v, []string{"v1", "v1beta1"}) {
		t.Errorf("group %v ok %v", v, ok)
	}
	for _, raw := range []string{
		`{}`, `{"versions":false}`, `{"name":"example.com"}`, `{"name":"example.com","versions":[]}`, `{"name":"other.com","versions":[{"groupVersion":"other.com/v1","version":"v1"}]}`,
		`{"versions":[{"groupVersion":"example.com/v1","version":"v1"}]}`, `null`, ``,
		`{"name":"example.com","versions":[null]}`,
		`{"name":"example.com","versions":[{"version":"v1"}]}`,
		`{"name":"example.com","versions":[{"groupVersion":"example.com/v2","version":"v1"}]}`,
		`{"name":"example.com","versions":[{"groupVersion":"example.com/V1","version":"V1"}]}`,
		`{"name":"example.com","versions":[{"groupVersion":"example.com/v1","version":1}]}`,
	} {
		if v, ok := parseGroup(raw, "example.com"); ok {
			t.Errorf("%s reads as %v", raw, v)
		}
	}
}

// hookAPIAnswer is the answer of kubectl get --raw <path>: out on stdout,
// or err on stderr with exit 1.
type hookAPIAnswer struct{ out, err string }

// hookStdAPI is the discovery of a cluster: the core group, batch, apps,
// apiextensions and rbac (with no Role: the cases of a kind at another
// version use it). Another path answers NotFound.
func hookStdAPI() map[string]hookAPIAnswer {
	return map[string]hookAPIAnswer{
		"/api/v1": {out: `{"kind":"APIResourceList","groupVersion":"v1","resources":[` +
			`{"name":"configmaps","kind":"ConfigMap","namespaced":true},{"name":"namespaces","kind":"Namespace","namespaced":false},` +
			`{"name":"namespaces/status","kind":"Namespace","namespaced":false},{"name":"pods","kind":"Pod","namespaced":true},` +
			`{"name":"persistentvolumeclaims","kind":"PersistentVolumeClaim","namespaced":true},{"name":"persistentvolumes","kind":"PersistentVolume","namespaced":false},` +
			`{"name":"serviceaccounts","kind":"ServiceAccount","namespaced":true},{"name":"serviceaccounts/token","kind":"TokenRequest","namespaced":true},` +
			`{"name":"secrets","kind":"Secret","namespaced":true},{"name":"services","kind":"Service","namespaced":true}]}`},
		"/apis/batch/v1": {out: `{"kind":"APIResourceList","groupVersion":"batch/v1","resources":[` +
			`{"name":"jobs","singularName":"job","kind":"Job","namespaced":true,"verbs":["delete"]},{"name":"jobs/status","kind":"Job","namespaced":true}]}`},
		"/apis/apps/v1": {out: `{"kind":"APIResourceList","groupVersion":"apps/v1","resources":[{"name":"statefulsets","kind":"StatefulSet","namespaced":true}]}`},
		"/apis/apiextensions.k8s.io/v1": {out: `{"kind":"APIResourceList","groupVersion":"apiextensions.k8s.io/v1","resources":[` +
			`{"name":"customresourcedefinitions","kind":"CustomResourceDefinition","namespaced":false}]}`},
		"/apis/rbac.authorization.k8s.io/v1": {out: `{"kind":"APIResourceList","groupVersion":"rbac.authorization.k8s.io/v1","resources":[` +
			`{"name":"clusterroles","kind":"ClusterRole","namespaced":false},{"name":"clusterrolebindings","kind":"ClusterRoleBinding","namespaced":false},` +
			`{"name":"rolebindings","kind":"RoleBinding","namespaced":true}]}`},
	}
}

const hookNotFound = "Error from server (NotFound): the server could not find the requested resource"

// hookDeleteOptions is what the fake reads from the stdin of a delete.
type hookDeleteOptions struct {
	Kind          string `json:"kind"`
	APIVersion    string `json:"apiVersion"`
	Preconditions struct {
		UID             string `json:"uid"`
		ResourceVersion string `json:"resourceVersion"`
	} `json:"preconditions"`
	PropagationPolicy string `json:"propagationPolicy"`
}

// hookObjectPath is the path of the delete of an object, for the kinds of
// the fixtures (the plural is the kind in lower case and an s).
func hookObjectPath(apiVersion, kind, namespace, name string) string {
	group, version, _ := splitAPIVersion(apiVersion)
	path := apiPath(group, version)
	if namespace != "" {
		path += "/namespaces/" + namespace
	}
	return path + "/" + asciiLower(kind) + "s/" + name
}

// hookFakePath is the path of the delete of the copy of an H line.
func hookFakePath(f []string) string {
	return hookObjectPath(f[1], f[2], f[3], f[4])
}

// hookHandler answers kubectl for the engine tests, as an API server with
// a state: get --raw <path> answers api (a missing path answers NotFound),
// the read of the live copies prints the lines of read whose copy is not
// deleted (with readErr on stderr it exits 1). A delete must have the args
// "-f -" and a DeleteOptions with the preconditions uid and
// resourceVersion and the policy Background on stdin, else it exits 9. The
// delete of a path in deleteErr prints it on stderr and exits 1; the delete
// of a path in lost deletes the copy and then exits 1 with an EOF (the
// answer is lost); another delete works. The copy stays deleted
// (deleted), also for a NotFound. The wait exits waitRC.
//
// A server dry run must have the args of the apply and --dry-run=server
// (apply --server-side --force-conflicts --dry-run=server -f -), else it
// exits 9. The read of a temporary name ("tmp-get": get -f -
// --ignore-not-found -o name) prints tmpOut (with tmpErr on stderr it
// exits 1). The dry run of a new copy ("copy-dry") is the dry run whose
// stdin is the stdin of the read of the temporary name before it: it must
// hold one object with a name that ends in hookDrySuffix (or -lodrx),
// else it exits 9 (badCopy); it prints copyErr and exits 1 when it is
// set. Another dry run ("apply-dry": the other objects, or one of them)
// prints batchErr and exits 1 when it is set and it holds more than one
// object, and prints dryErr["<namespace>/<name>"] (else dryErr[name]) and
// exits 1 for the first object with a key in dryErr. The dry runs and the
// apply refuse what an API server
// refuses (refuse): an object of a kind that the API (api, and the CRDs
// that an apply created) does not serve, an annotation that is not a
// string, and an invalid Job, Pod, CustomResourceDefinition or
// (Cluster)RoleBinding. They print the errors and exit 1, with hookCanary
// in the message. With race, the first apply prints hookRaceErr (a CRD
// that is not ready) and exits 1 (raced). The apply creates each object
// that it does not refuse (a deleted copy is live again, live), as
// kubectl goes on after an object that the server refuses; then it exits
// applyRC when it is set.
// The apply of an object whose key "<namespace>/<name>" is in immutable
// prints its value and exits 1 while the old copy is live, as a field
// that is immutable. replace --force -f - deletes each object of its stdin
// (replaced gets its key), then creates it: with createErr set, the server refuses the create (it
// prints createErr and exits 1), the object stays gone (refusedCreate),
// and the apply of it prints createErr and exits 1 too.
//
// The read of the field managers prints csaRead (with csaErr on stderr it
// exits 1), and the diff works. calls gets each call in order: "api
// <path>", "get" (the read of the live copies), "apply-dry", "tmp-get",
// "copy-dry", "delete <path>", "wait", "read" (the read of the field
// managers), "apply" or "diff". stdins gets the stdin of each call (by the
// name without the path), envs the Env of each call of the hooks. on, when
// set, runs at each call with its name.
type hookHandler struct {
	api              map[string]hookAPIAnswer
	read, readErr    string
	deleteErr        map[string]string
	lost             map[string]bool
	waitRC, applyRC  int
	batchErr         string
	dryErr           map[string]string
	tmpOut, tmpErr   string
	copyErr          string
	lastTmp          string
	csaRead, csaErr  string
	calls            []string
	stdins           map[string][]string
	envs             [][]string
	deleted          []string
	crds             []string
	on               func(call string)
	badDeleteRequest bool
	badCopy          bool
	immutable        map[string]string
	createErr        string
	replaced         []string
	recreated        []string
	refusedCreate    []string
	race, raced      bool
}

// hookKey is the key "<namespace>/<name>" of the object m.
func hookKey(m map[string]any) string {
	meta := hookField(m, "metadata")
	return stringField(meta, "namespace") + "/" + stringField(meta, "name")
}

// served reports whether the fake API serves the kind kind at apiVersion:
// its APIResourceList in api lists it, or an apply created its CRD.
func (h *hookHandler) served(apiVersion, kind string) bool {
	if slices.Contains(h.crds, apiVersion+" "+kind) {
		return true
	}
	group, version, ok := splitAPIVersion(apiVersion)
	if !ok {
		return false
	}
	a, found := h.api[apiPath(group, version)]
	if !found || a.err != "" {
		return false
	}
	res, ok := parseResourceList(a.out, groupVersion(group, version))
	if !ok {
		return false
	}
	_, ok = findKind(res, kind)
	return ok
}

// hookObjects are the objects of a stream, as maps.
func hookObjects(stream string) []map[string]any {
	var out []map[string]any
	dec := yaml.NewDecoder(strings.NewReader(stream))
	for {
		var node yaml.Node
		if dec.Decode(&node) != nil {
			return out
		}
		if m, isObject, err := decodeObject(&node); err == nil && isObject {
			out = append(out, m)
		}
	}
}

// hookPath reads the value at the keys path of v ("" when it is not there).
func hookField(v any, path ...string) any {
	for _, k := range path {
		v, _ = mapField(v, k)
	}
	return v
}

// invalid is the reason why an API server refuses the object m, or "".
func (h *hookHandler) invalid(m map[string]any) string {
	apiVersion, kind := stringField(m, "apiVersion"), stringField(m, "kind")
	if !h.served(apiVersion, kind) {
		return "no matches for kind"
	}
	if a, _ := hookField(m, "metadata", "annotations").(map[string]any); a != nil {
		for _, v := range a {
			if _, isString := v.(string); !isString {
				return "metadata.annotations: Invalid value: the value of an annotation must be a string"
			}
		}
	}
	group := apiGroup(apiVersion)
	containers := func(spec any) bool {
		c, _ := hookField(spec, "containers").([]any)
		return len(c) > 0
	}
	switch {
	case group == "batch" && kind == "Job":
		spec := hookField(m, "spec", "template", "spec")
		if rp, _ := hookField(spec, "restartPolicy").(string); rp != "Never" && rp != "OnFailure" {
			return `spec.template.spec.restartPolicy: Required value: valid values: "OnFailure", "Never"`
		}
		if !containers(spec) {
			return "spec.template.spec.containers: Required value"
		}
	case group == "" && kind == "Pod":
		if !containers(hookField(m, "spec")) {
			return "spec.containers: Required value"
		}
	case group == "" && kind == "Secret" && stringField(m, "type") == "kubernetes.io/tls":
		if stringField(hookField(m, "data"), "tls.crt") == "" {
			return "data[tls.crt]: Required value"
		}
	case group == "apiextensions.k8s.io" && kind == "CustomResourceDefinition":
		v, _ := hookField(m, "spec", "versions").([]any)
		if stringField(hookField(m, "spec"), "group") == "" || stringField(hookField(m, "spec", "names"), "plural") == "" || len(v) == 0 {
			return "spec: Required value"
		}
	case group == "rbac.authorization.k8s.io" && (kind == "RoleBinding" || kind == "ClusterRoleBinding"):
		ref := hookField(m, "roleRef")
		if k := stringField(ref, "kind"); (k != "Role" && k != "ClusterRole") || stringField(ref, "name") == "" || stringField(ref, "apiGroup") != "rbac.authorization.k8s.io" {
			return "roleRef.kind: Unsupported value"
		}
	}
	return ""
}

// refuse prints the error of each object of the stream that an API server
// refuses, as kubectl prints it, and returns the objects that it takes.
// It reports whether it refused one.
func (h *hookHandler) refuse(stderr io.Writer, stream string) (took []map[string]any, refused bool) {
	for _, m := range hookObjects(stream) {
		meta := hookField(m, "metadata")
		name := stringField(meta, "name")
		switch why := h.invalid(m); why {
		case "":
			took = append(took, m)
		case "no matches for kind":
			refused = true
			fmt.Fprintf(stderr, "error: resource mapping not found for name: %q namespace: %q from \"STDIN\": no matches for kind %q in version %q\nensure CRDs are installed first\n",
				name, stringField(meta, "namespace"), stringField(m, "kind"), stringField(m, "apiVersion"))
		default:
			refused = true
			fmt.Fprintf(stderr, "The %s %q is invalid: %s (%s)\n", stringField(m, "kind"), name, why, hookCanary)
		}
	}
	return took, refused
}

// create makes each object live: a deleted copy is live again, and a CRD
// serves its kind.
func (h *hookHandler) create(objs []map[string]any) {
	for _, m := range objs {
		apiVersion, kind := stringField(m, "apiVersion"), stringField(m, "kind")
		meta := hookField(m, "metadata")
		ns := objectNamespace(apiGroup(apiVersion), kind, stringField(meta, "namespace"))
		path := hookObjectPath(apiVersion, kind, ns, stringField(meta, "name"))
		h.deleted = slices.DeleteFunc(h.deleted, func(p string) bool { return p == path })
		if apiGroup(apiVersion) == "apiextensions.k8s.io" && kind == "CustomResourceDefinition" {
			spec := hookField(m, "spec")
			vs, _ := hookField(spec, "versions").([]any)
			for _, v := range vs {
				h.crds = append(h.crds, stringField(spec, "group")+"/"+stringField(v, "name")+" "+stringField(hookField(spec, "names"), "kind"))
			}
		}
	}
}

// live lists the copies of read that are live, as their paths.
func (h *hookHandler) live() []string {
	var out []string
	for line := range strings.SplitSeq(h.read, "\n") {
		if f := strings.Split(line, "\t"); len(f) == 8 && f[4] != "" && !slices.Contains(h.deleted, hookFakePath(f)) {
			out = append(out, hookFakePath(f))
		}
	}
	return out
}

func (h *hookHandler) handle(c execx.Cmd) error {
	verb := ""
	if len(c.Args) > 2 {
		verb = c.Args[2]
	}
	switch {
	case isFieldManagerRead(c):
		verb = "read"
	case verb == "get" && slices.Equal(c.Args[3:], []string{"-f", "-", "--ignore-not-found", "-o", "name"}):
		verb = "tmp-get"
	case verb == "apply" && slices.Contains(c.Args, "--dry-run=server"):
		verb = "apply-dry"
	}
	var stdin string
	if c.Stdin != nil {
		raw, _ := io.ReadAll(c.Stdin)
		stdin = string(raw)
	}
	if verb == "apply-dry" && h.lastTmp != "" && stdin == h.lastTmp {
		verb = "copy-dry"
	}
	call := verb
	if (verb == "get" || verb == "delete") && len(c.Args) > 4 && c.Args[3] == "--raw" {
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
		if h.stdins == nil {
			h.stdins = map[string][]string{}
		}
		h.stdins[verb] = append(h.stdins[verb], stdin)
	}
	dryArgs := []string{"apply", "--server-side", "--force-conflicts", "--dry-run=server", "-f", "-"}
	switch verb {
	case "read":
		fmt.Fprint(c.Stdout, h.csaRead)
		if h.csaErr != "" {
			fmt.Fprintln(c.Stderr, h.csaErr)
			return &rcError{1}
		}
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
		for line := range strings.SplitSeq(h.read, "\n") {
			if f := strings.Split(line, "\t"); len(f) == 8 && f[4] != "" && slices.Contains(h.deleted, hookFakePath(f)) {
				continue
			}
			if line != "" {
				fmt.Fprintln(c.Stdout, line)
			}
		}
		if h.readErr != "" {
			fmt.Fprintln(c.Stderr, h.readErr)
			return &rcError{1}
		}
	case "tmp-get":
		h.envs = append(h.envs, c.Env)
		h.lastTmp = stdin
		fmt.Fprint(c.Stdout, h.tmpOut)
		if h.tmpErr != "" {
			fmt.Fprintln(c.Stderr, h.tmpErr)
			return &rcError{1}
		}
	case "apply-dry":
		h.envs = append(h.envs, c.Env)
		if !slices.Equal(c.Args[2:], dryArgs) {
			return &rcError{9}
		}
		objs := hookObjects(stdin)
		if h.batchErr != "" && len(objs) > 1 {
			fmt.Fprintln(c.Stderr, h.batchErr)
			return &rcError{1}
		}
		for _, m := range objs {
			msg, found := h.dryErr[hookKey(m)]
			if !found {
				msg, found = h.dryErr[stringField(hookField(m, "metadata"), "name")]
			}
			if found {
				fmt.Fprintln(c.Stderr, msg)
				return &rcError{1}
			}
		}
		if _, refused := h.refuse(c.Stderr, stdin); refused {
			return &rcError{1}
		}
	case "copy-dry":
		h.envs = append(h.envs, c.Env)
		h.lastTmp = ""
		objs := hookObjects(stdin)
		if !slices.Equal(c.Args[2:], dryArgs) || len(objs) != 1 {
			h.badCopy = true
			return &rcError{9}
		}
		if name := stringField(hookField(objs[0], "metadata"), "name"); !strings.HasSuffix(name, hookDrySuffix) && !strings.HasSuffix(name, "-lodrx") {
			h.badCopy = true
			return &rcError{9}
		}
		if h.copyErr != "" {
			fmt.Fprintln(c.Stderr, h.copyErr)
			return &rcError{1}
		}
		if _, refused := h.refuse(c.Stderr, stdin); refused {
			return &rcError{1}
		}
	case "delete":
		h.envs = append(h.envs, c.Env)
		var o hookDeleteOptions
		if c.Stdin == nil || !slices.Equal(c.Args[5:], []string{"-f", "-"}) || json.Unmarshal([]byte(stdin), &o) != nil ||
			o.Kind != "DeleteOptions" || o.APIVersion != "v1" || o.Preconditions.UID == "" || o.Preconditions.ResourceVersion == "" ||
			o.PropagationPolicy != "Background" {
			h.badDeleteRequest = true
			fmt.Fprintln(c.Stderr, "the fake: no DeleteOptions on stdin")
			return &rcError{9}
		}
		path := c.Args[4]
		msg, found := h.deleteErr[path]
		if !found || strings.Contains(msg, "(NotFound)") || h.lost[path] {
			h.deleted = append(h.deleted, path)
		}
		if h.lost[path] {
			fmt.Fprintln(c.Stderr, `error: Delete "https://127.0.0.1:6443`+path+`": EOF`)
			return &rcError{1}
		}
		fmt.Fprintln(c.Stdout, `{"kind":"Job","data":"`+hookCanary+`"}`)
		if found {
			fmt.Fprintln(c.Stderr, msg)
			return &rcError{1}
		}
	case "wait":
		h.envs = append(h.envs, c.Env)
		if h.waitRC != 0 {
			return &rcError{h.waitRC}
		}
	case "apply":
		if h.race && !h.raced {
			h.raced = true
			fmt.Fprintln(c.Stderr, hookRaceErr)
			return &rcError{1}
		}
		// kubectl goes on after an object that the server refuses.
		took, refused := h.refuse(c.Stderr, stdin)
		took = slices.DeleteFunc(took, func(m map[string]any) bool {
			k := hookKey(m)
			msg, old := h.immutable[k]
			switch {
			case slices.Contains(h.refusedCreate, k):
				msg = h.createErr
			case !old || slices.Contains(h.recreated, k):
				return false
			}
			refused = true
			fmt.Fprintln(c.Stderr, msg)
			return true
		})
		h.create(took)
		if h.applyRC != 0 {
			fmt.Fprintln(c.Stderr, "Error from server (Invalid): CANARY-HOOK-APPLY")
			return &rcError{h.applyRC}
		}
		if refused {
			return &rcError{1}
		}
	case "replace":
		objs := hookObjects(stdin)
		if !slices.Equal(c.Args[2:], []string{"replace", "--force", "-f", "-"}) || len(objs) == 0 {
			return &rcError{9}
		}
		for _, m := range objs {
			h.replaced = append(h.replaced, hookKey(m))
		}
		if h.createErr != "" {
			for _, m := range objs {
				h.refusedCreate = append(h.refusedCreate, hookKey(m))
			}
			fmt.Fprintln(c.Stderr, h.createErr)
			return &rcError{1}
		}
		for _, m := range objs {
			h.recreated = append(h.recreated, hookKey(m))
		}
		h.create(objs)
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

// hookJobRead: only the Job of hookRead.
const hookJobRead = "H\tbatch/v1\tJob\tmon\tpatch\tu-1\t42\thook\n"

// hookReadTwo: both live copies are hooks.
const hookReadTwo = "H\tbatch/v1\tJob\tmon\tpatch\tu-1\t42\thook\nH\tv1\tServiceAccount\tmon\tpatch-sa\tu-2\t7\thook\n"

// The body of the delete of the Job of hookRead.
const hookJobDelete = `{"kind":"DeleteOptions","apiVersion":"v1","preconditions":{"uid":"u-1","resourceVersion":"42"},"propagationPolicy":"Background"}` + "\n"

// The path of the delete of the Job of hookRead, and of the
// ServiceAccount of hookReadTwo.
const (
	hookJobPath = "/apis/batch/v1/namespaces/mon/jobs/patch"
	hookSAPath  = "/api/v1/namespaces/mon/serviceaccounts/patch-sa"
)

// The line of the delete of the Job of hookRead, and of the
// ServiceAccount of hookReadTwo.
const (
	hookDelJob = "bootstrap: testcni: Helm hook Job mon/patch: lo deletes the live copy, so that the apply creates it again (when the run stops before the apply, run the entry again)\n"
	hookDelSA  = "bootstrap: testcni: Helm hook ServiceAccount mon/patch-sa: lo deletes the live copy, so that the apply creates it again (when the run stops before the apply, run the entry again)\n"
)

// The stderr of the entry of the fixture up to the reads, with DEBUG off.
const hookPlanWarns = `[warn] bootstrap: testcni: Helm hook ConfigMap mon/old: Helm does not know one of its events, so lo leaves the hook out, as Helm does
[warn] bootstrap: testcni: Helm hook CustomResourceDefinition things.example.com: lo does not delete an object of this kind, so it applies the hook in place
[warn] bootstrap: testcni: Helm hook ConfigMap mon/empty: Helm does not know one of its events, so lo leaves the hook out, as Helm does
`

// A real run checks the field managers, reads the API of each hook that it
// creates again, reads the live copies of these hooks, runs the server dry
// run of the other objects and of a new copy of each hook to delete (a
// read of the temporary name, then the dry run with the request of the
// apply: the YAML of the render with the temporary name in double quotes,
// each other value with its text and its style), deletes each copy with the annotation with
// the preconditions of the read after a line that names it, waits until
// it is gone, then applies the render without the hooks that it leaves
// out, and prints the counts after the apply. The apply creates the copy
// again. Each call of the hooks runs with the kubectl user defaults off,
// and lo prints no kubectl output. bats: "Helm hooks: lo deletes each live
// copy with the annotation, and names a live object without it".
func TestApplyOneCreatesTheHelmHooksAgain(t *testing.T) {
	e, f, job := hookJob(t, hookFixture)
	h := &hookHandler{api: hookStdAPI(), read: hookRead}
	f.handler = h.handle
	var errOut bytes.Buffer
	if rc := e.applyOne(t.Context(), job, io.Discard, &errOut); rc != 0 {
		t.Fatalf("rc = %d\n%s", rc, errOut.String())
	}
	if want := []string{"read", "api /apis/batch/v1", "api /api/v1", "get", "apply-dry", "tmp-get", "copy-dry", "delete " + hookJobPath, "wait", "apply"}; !slices.Equal(h.calls, want) {
		t.Fatalf("kubectl calls = %q, want %q", h.calls, want)
	}
	assertKubeRCOff(t, h.envs)
	if len(h.envs) != 8 {
		t.Errorf("%d calls of the hooks", len(h.envs))
	}
	other, _, _, err := splitObjects(h.stdins["apply-dry"][0])
	if want := []string{"v1 ConfigMap mon/plain", "apiextensions.k8s.io/v1 CustomResourceDefinition things.example.com",
		"v1 ServiceAccount mon/patch-sa", "v1 ConfigMap mon/number"}; err != nil || !slices.Equal(other, want) {
		t.Errorf("the dry run of the other objects got %q (%v), want %q", other, err, want)
	}
	if want := hookJobCopy; h.stdins["copy-dry"][0] != want || h.stdins["tmp-get"][0] != want {
		t.Errorf("the read of the temporary name got %q and the dry run of the new copy %q, want %q", h.stdins["tmp-get"], h.stdins["copy-dry"], want)
	}
	if !slices.Equal(h.live(), []string{hookJobPath, hookSAPath}) || h.badCopy {
		t.Errorf("live after the apply: %q", h.live())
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
	want := hookPlanWarns +
		"[warn] bootstrap: testcni: ServiceAccount mon/patch-sa: the live object is not a Helm hook, so lo does not delete it before the apply\n" +
		hookDelJob + "bootstrap: testcni: Helm hooks: 2 re-created, 4 left out\n"
	if errOut.String() != want {
		t.Errorf("stderr:\n%s\nwant:\n%s", errOut.String(), want)
	}
}

// hookJobCopy is the new copy of the Job of the fixture that the dry run
// sends: its YAML with the temporary name in double quotes. Each value
// keeps its text and its style; yq and Go indent the items of a list.
// bats: the same bytes.
const hookJobCopy = `apiVersion: batch/v1
kind: Job
metadata:
  name: "patch-lodry"
  namespace: mon
  annotations:
    helm.sh/hook: pre-install, Pre-Upgrade
    helm.sh/hook-delete-policy: before-hook-creation
spec:
  template:
    spec:
      restartPolicy: OnFailure
      containers:
        - name: patch
          image: example.com/patch:1
`

// An entry with no hook runs as before: no read of the API or of live
// copies, no delete, no line, and the read of the field managers and the
// apply get the render, byte for byte.
func TestApplyOneWithoutHelmHooksRunsAsBefore(t *testing.T) {
	const manifest = "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: plain\n  namespace: mon\n# a comment\ndata:\n  k: \"yes\"\n"
	e, f, job := hookJob(t, manifest)
	h := &hookHandler{api: hookStdAPI()}
	f.handler = h.handle
	var errOut bytes.Buffer
	if rc := e.applyOne(t.Context(), job, io.Discard, &errOut); rc != 0 || errOut.Len() != 0 {
		t.Fatalf("rc = %d, stderr:\n%s", rc, errOut.String())
	}
	if !slices.Equal(h.calls, []string{"read", "apply"}) {
		t.Errorf("kubectl calls = %v, want the read of the field managers and the apply", h.calls)
	}
	if h.stdins["apply"][0] != manifest || h.stdins["read"][0] != manifest {
		t.Errorf("the read got %q and the apply %q, want the render %q", h.stdins["read"][0], h.stdins["apply"][0], manifest)
	}
}

// hookRole is a Role hook at rbac v1beta1 (Kubernetes 1.22 does not
// serve it any more), before the Job hook of the fixture: its read of the
// API goes on to the group.
const hookRole = "apiVersion: rbac.authorization.k8s.io/v1beta1\nkind: Role\nmetadata:\n  name: t\n  namespace: mon\n  annotations:\n    helm.sh/hook: post-install\n---\n" + hookJobDoc

// withAPI is hookStdAPI with more answers.
func withAPI(more map[string]hookAPIAnswer) map[string]hookAPIAnswer {
	api := hookStdAPI()
	maps.Copy(api, more)
	return api
}

// The line of the copies that are gone, for the Job of hookRead, and the
// line of a Job that can be gone.
const (
	hookGoneJob  = "[error] bootstrap: testcni: the live copies of the Helm hooks Job mon/patch are gone and lo did not create them again: run the entry again to create them\n"
	hookMaybeJob = "[error] bootstrap: testcni: the live copies of the Helm hooks Job mon/patch can be gone (lo cannot tell from the result of the delete), and lo did not create them again: run the entry again to create them\n"
)

// The end of the [error] line of a dry run that failed, with the opt-in
// off.
const hookDryHidden = ". lo does not show the kubectl message: it can quote a value of the manifest. To see it, run again with LO_SHOW_SENSITIVE_OUTPUT=1\n"

// hookDryRole is the [error] line of the server dry run of the Role of
// hookRole, which the server does not serve: no CRD of the entry gives its
// kind.
const hookDryRole = "[error] bootstrap: testcni: Role mon/t: the server dry run failed (kubectl apply exited 1), so lo deletes no live copy of a Helm hook and does not apply the entry" + hookDryHidden

// hookAliasKeyDoc is a ConfigMap with the alias key *namespace: yq reads
// its namespace as a, kubectl as b. bats: the alias key of "Helm hooks: a
// server dry run that fails stops the entry before the first delete".
const hookAliasKeyDoc = "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: c\n  namespace: b\n  labels: {key: &namespace generateName}\n  *namespace : a\nimmutable: true\n"

// hookCRB is a ClusterRoleBinding hook with the namespace a in the
// manifest (kubectl drops it), and its live copy.
const (
	hookCRB     = "apiVersion: rbac.authorization.k8s.io/v1\nkind: ClusterRoleBinding\nmetadata:\n  name: operator\n  namespace: a\n  annotations:\n    helm.sh/hook: pre-install\nroleRef:\n  apiGroup: rbac.authorization.k8s.io\n  kind: ClusterRole\n  name: operator\nsubjects:\n- kind: ServiceAccount\n  name: operator\n  namespace: a\n"
	hookCRBRead = "H\trbac.authorization.k8s.io/v1\tClusterRoleBinding\t\toperator\tu-4\t5\thook\n"
	hookCRBPath = "/apis/rbac.authorization.k8s.io/v1/clusterrolebindings/operator"
)

// Each step of the hooks that fails stops the entry before its apply, and
// lo does not print the kubectl message: a read of the API that fails or
// that has an unknown shape, a kind that the server serves at another
// version only, each error of the read of the live copies (also a webhook
// error with a part of the output, and a missing CRD), a read of another
// shape, a live copy that answers no hook, a server dry run that fails (an
// invalid new copy of a hook Job or ClusterRoleBinding, an other object
// that the server refuses, named with no opt-in: no delete), an object
// with an alias key (the heal cannot know which object it is: no dry run,
// no delete), a read of the temporary name that fails or finds a live
// object, a precondition that
// fails, a delete or a wait that fails. A step after a delete names the
// copies that are gone, and a delete with another error, or with a lost
// answer, names the copy as one that can be gone; the apply that fails
// names them as copies that can be missing. No step prints the counts. A
// kind that the server does not serve at any version has no live copy,
// and the dry run of the other objects refuses it (the entry holds no
// CRD). A cluster-scoped hook is named with no namespace, also when the
// manifest gives it one. bats: the cases of each step.
func TestApplyOneHelmHookFailures(t *testing.T) {
	const (
		roleRead    = "H\tbatch/v1\tJob\tmon\tpatch\tu-1\t42\thook\n"
		readFail    = "[error] bootstrap: testcni: lo cannot read the live copies of the Helm hooks (kubectl get exited 1), so it does not apply the entry\n"
		shapeFail   = "[error] bootstrap: testcni: lo cannot read the live copies of the Helm hooks (the answer has an unknown shape), so it does not apply the entry\n"
		otherVer    = "[error] bootstrap: testcni: Helm hook Role mon/t: the server serves its kind at another version only, so lo cannot tell if a live copy exists and does not apply the entry\n"
		jobDelete   = "delete " + hookJobPath
		roleGroup   = `{"kind":"APIGroup","name":"rbac.authorization.k8s.io","versions":[{"groupVersion":"rbac.authorization.k8s.io/v1","version":"v1"}]}`
		roleGroup2  = `{"kind":"APIGroup","name":"rbac.authorization.k8s.io","versions":[{"groupVersion":"rbac.authorization.k8s.io/v1beta1","version":"v1beta1"},{"groupVersion":"rbac.authorization.k8s.io/v1","version":"v1"}]}`
		roleGroupV2 = `{"kind":"APIGroup","name":"rbac.authorization.k8s.io","versions":[{"groupVersion":"rbac.authorization.k8s.io/v2","version":"v2"}]}`
		roleV1      = `{"groupVersion":"rbac.authorization.k8s.io/v1","resources":[{"name":"roles","kind":"Role","namespaced":true}]}`
	)
	for _, tc := range []struct {
		name, manifest string
		h              hookHandler
		rc             int
		calls          []string
		stderr         string
	}{
		{"the read fails", hookFixture, hookHandler{api: hookStdAPI(), readErr: "Error from server (Forbidden): jobs is forbidden: CANARY-HOOK-READ"}, 1,
			[]string{"read", "api /apis/batch/v1", "api /api/v1", "get"}, readFail},
		{"a webhook error with a part of the output", hookFixture,
			hookHandler{api: hookStdAPI(), read: hookRead, readErr: "Error from server (InternalError): Internal error occurred: failed calling webhook \"CANARY-HOOK-READ\""}, 1,
			[]string{"read", "api /apis/batch/v1", "api /api/v1", "get"}, readFail},
		{"a missing CRD in the read", hookFixture,
			hookHandler{api: hookStdAPI(), read: hookRead, readErr: `error: resource mapping not found for name: "x" namespace: "": no matches for kind "Thing" in version "CANARY-HOOK-READ"`}, 1,
			[]string{"read", "api /apis/batch/v1", "api /api/v1", "get"}, readFail},
		{"a read of another shape", hookFixture, hookHandler{api: hookStdAPI(), read: "H\tbatch/v1\tJob\tmon\tpatch\thook\n"}, 1,
			[]string{"read", "api /apis/batch/v1", "api /api/v1", "get"}, shapeFail},
		{"a line with no name", hookFixture, hookHandler{api: hookStdAPI(), read: "H\tbatch/v1\tJob\tmon\t\tu-1\t42\thook\n"}, 1,
			[]string{"read", "api /apis/batch/v1", "api /api/v1", "get"}, shapeFail},
		{"the dry run of the other objects fails", hookFixture, hookHandler{api: hookStdAPI(), read: hookRead,
			dryErr: map[string]string{"plain": "The ConfigMap \"plain\" is invalid: data: Invalid value: CANARY-HOOK-READ"}}, 1,
			[]string{"read", "api /apis/batch/v1", "api /api/v1", "get", "apply-dry", "apply-dry"},
			"[error] bootstrap: testcni: ConfigMap mon/plain: the server dry run failed (kubectl apply exited 1), so lo deletes no live copy of a Helm hook and does not apply the entry" + hookDryHidden},
		{"the dry run of the second other object fails", hookFixture, hookHandler{api: hookStdAPI(), read: hookRead,
			dryErr: map[string]string{"things.example.com": "Error from server (Forbidden): CANARY-HOOK-READ"}}, 1,
			[]string{"read", "api /apis/batch/v1", "api /api/v1", "get", "apply-dry", "apply-dry", "apply-dry"},
			"[error] bootstrap: testcni: CustomResourceDefinition things.example.com: the server dry run failed (kubectl apply exited 1), so lo deletes no live copy of a Helm hook and does not apply the entry" + hookDryHidden},
		{"an invalid new copy of a hook Job", strings.Replace(hookJobDoc, "restartPolicy: Never", "restartPolicy: Always", 1),
			hookHandler{api: hookStdAPI(), read: roleRead}, 1,
			[]string{"read", "api /apis/batch/v1", "get", "tmp-get", "copy-dry"},
			"[error] bootstrap: testcni: Helm hook Job mon/patch: the server dry run of a new copy failed (kubectl apply exited 1), so lo deletes no live copy of a Helm hook and does not apply the entry" + hookDryHidden},
		{"an invalid new copy of a hook ClusterRoleBinding", strings.Replace(hookCRB, "kind: ClusterRole\n", "kind: Bad\n", 1),
			hookHandler{api: hookStdAPI(), read: hookCRBRead}, 1,
			[]string{"read", "api /apis/rbac.authorization.k8s.io/v1", "get", "tmp-get", "copy-dry"},
			"[error] bootstrap: testcni: Helm hook ClusterRoleBinding operator: the server dry run of a new copy failed (kubectl apply exited 1), so lo deletes no live copy of a Helm hook and does not apply the entry" + hookDryHidden},
		{"a live object with the temporary name", hookJobDoc, hookHandler{api: hookStdAPI(), read: roleRead, tmpOut: "job.batch/patch-lodry\n"}, 1,
			[]string{"read", "api /apis/batch/v1", "get", "tmp-get"},
			"[error] bootstrap: testcni: Helm hook Job mon/patch: a live object has the temporary name patch-lodry of the dry run, so lo deletes no live copy of a Helm hook and does not apply the entry\n"},
		{"the read of the temporary name fails", hookJobDoc, hookHandler{api: hookStdAPI(), read: roleRead, tmpErr: "Error from server (Forbidden): CANARY-HOOK-READ"}, 1,
			[]string{"read", "api /apis/batch/v1", "get", "tmp-get"},
			"[error] bootstrap: testcni: Helm hook Job mon/patch: lo cannot read the temporary name patch-lodry of the dry run (kubectl get exited 1), so lo deletes no live copy of a Helm hook and does not apply the entry\n"},
		{"an object with an alias key", hookJobDoc + "---\n" + hookAliasKeyDoc, hookHandler{api: hookStdAPI(), read: roleRead}, 1,
			[]string{"read", "api /apis/batch/v1", "get"},
			"[error] bootstrap: testcni: an object of the entry has a key that is an alias, a map or a list, so lo cannot know which object the heal of the apply recreates; lo deletes no live copy of a Helm hook and does not apply the entry\n"},
		{"a hook name that is an alias", "apiVersion: batch/v1\nkind: Job\nmetadata:\n  namespace: mon\n  labels:\n    app: &n patch\n  name: *n\n  annotations:\n    helm.sh/hook: pre-install\n" +
			"spec:\n  template:\n    spec:\n      restartPolicy: Never\n      containers:\n      - name: patch\n        image: example.com/patch:1\n",
			hookHandler{api: hookStdAPI(), read: roleRead}, 1,
			[]string{"read", "api /apis/batch/v1", "get"},
			"[error] bootstrap: testcni: Helm hook Job mon/patch: lo cannot build the dry run of a new copy (metadata.name must be one plain string, with no anchor, alias, tag or merge key), so lo deletes no live copy of a Helm hook and does not apply the entry\n"},
		{"a hook name with an anchor", strings.Replace(hookJobDoc, "  name: patch\n", "  name: &n patch\n", 1),
			hookHandler{api: hookStdAPI(), read: roleRead}, 1,
			[]string{"read", "api /apis/batch/v1", "get"},
			"[error] bootstrap: testcni: Helm hook Job mon/patch: lo cannot build the dry run of a new copy (metadata.name must be one plain string, with no anchor, alias, tag or merge key), so lo deletes no live copy of a Helm hook and does not apply the entry\n"},
		{"a cluster-scoped hook with a namespace at another version only", strings.Replace(hookCRB, "rbac.authorization.k8s.io/v1\n", "rbac.authorization.k8s.io/v1beta1\n", 1),
			hookHandler{api: withAPI(map[string]hookAPIAnswer{"/apis/rbac.authorization.k8s.io": {out: roleGroup2}})}, 1,
			[]string{"read", "api /apis/rbac.authorization.k8s.io/v1beta1", "api /apis/rbac.authorization.k8s.io", "api /apis/rbac.authorization.k8s.io/v1"},
			"[error] bootstrap: testcni: Helm hook ClusterRoleBinding operator: the server serves its kind at another version only, so lo cannot tell if a live copy exists and does not apply the entry\n"},
		{"a hook ClusterRoleBinding with a namespace", hookCRB, hookHandler{api: hookStdAPI(), read: hookCRBRead}, 0,
			[]string{"read", "api /apis/rbac.authorization.k8s.io/v1", "get", "tmp-get", "copy-dry", "delete " + hookCRBPath, "wait", "apply"},
			"bootstrap: testcni: Helm hooks: 1 re-created, 0 left out\n"},
		{"the delete fails", hookFixture, hookHandler{api: hookStdAPI(), read: hookRead,
			deleteErr: map[string]string{hookJobPath: "Error from server (Forbidden): CANARY-HOOK-READ"}}, 1,
			[]string{"read", "api /apis/batch/v1", "api /api/v1", "get", "apply-dry", "tmp-get", "copy-dry", jobDelete},
			hookDelJob + "[error] bootstrap: testcni: lo cannot delete the live copies of the Helm hooks (kubectl delete exited 1), so it does not apply the entry\n" + hookMaybeJob},
		{"the answer of the delete is lost", hookFixture, hookHandler{api: hookStdAPI(), read: hookRead, lost: map[string]bool{hookJobPath: true}}, 1,
			[]string{"read", "api /apis/batch/v1", "api /api/v1", "get", "apply-dry", "tmp-get", "copy-dry", jobDelete},
			hookDelJob + "[error] bootstrap: testcni: lo cannot delete the live copies of the Helm hooks (kubectl delete exited 1), so it does not apply the entry\n" + hookMaybeJob},
		{"a NotFound next to another error", hookFixture, hookHandler{api: hookStdAPI(), read: hookRead,
			deleteErr: map[string]string{hookJobPath: hookNotFound + "\nerror: CANARY-HOOK-READ"}}, 1,
			[]string{"read", "api /apis/batch/v1", "api /api/v1", "get", "apply-dry", "tmp-get", "copy-dry", jobDelete},
			"[error] bootstrap: testcni: lo cannot delete the live copies of the Helm hooks (kubectl delete exited 1), so it does not apply the entry\n" + hookMaybeJob},
		{"a precondition fails", hookFixture, hookHandler{api: hookStdAPI(), read: hookRead,
			deleteErr: map[string]string{hookJobPath: `Error from server (Conflict): Operation cannot be fulfilled on jobs.batch "patch": Precondition failed: UID in precondition: u-1, UID in object meta: CANARY-HOOK-READ`}}, 1,
			[]string{"read", "api /apis/batch/v1", "api /api/v1", "get", "apply-dry", "tmp-get", "copy-dry", jobDelete},
			hookDelJob + "[error] bootstrap: testcni: Job mon/patch: the live copy changed after the read, so lo does not delete it and does not apply the entry\n"},
		{"the wait fails", hookFixture, hookHandler{api: hookStdAPI(), read: hookRead, waitRC: 1}, 1,
			[]string{"read", "api /apis/batch/v1", "api /api/v1", "get", "apply-dry", "tmp-get", "copy-dry", jobDelete, "wait"},
			"[error] bootstrap: testcni: lo cannot wait until the live copies of the Helm hooks are gone (kubectl wait exited 1), so it does not apply the entry\n" + hookGoneJob},
		{"the apply fails", hookFixture, hookHandler{api: hookStdAPI(), read: hookRead, applyRC: 1}, 1,
			[]string{"read", "api /apis/batch/v1", "api /api/v1", "get", "apply-dry", "tmp-get", "copy-dry", jobDelete, "wait", "apply"},
			"[error] bootstrap: testcni apply failed (rc=1) — see above\n" + hookMissingJob},
		{"no live copy", hookFixture, hookHandler{api: hookStdAPI(), read: "H\tv1\tList\t\t\t\t\t\n"}, 0,
			[]string{"read", "api /apis/batch/v1", "api /api/v1", "get", "apply"}, "bootstrap: testcni: Helm hooks: 2 re-created, 4 left out\n"},
		{"a live copy that lo did not ask for", hookFixture,
			hookHandler{api: hookStdAPI(), read: hookRead + "H\trbac.authorization.k8s.io/v1\tClusterRole\t\tpatch\tu-3\t9\thook\n"}, 1,
			[]string{"read", "api /apis/batch/v1", "api /api/v1", "get"},
			"[error] bootstrap: testcni: the read gave ClusterRole patch, which lo did not ask for, so it does not apply the entry\n"},
		{"a live copy in another namespace", hookFixture,
			hookHandler{api: hookStdAPI(), read: "H\tbatch/v1\tJob\tother\tpatch\tu-1\t42\thook\n"}, 1,
			[]string{"read", "api /apis/batch/v1", "api /api/v1", "get"},
			"[error] bootstrap: testcni: the read gave Job other/patch, which lo did not ask for, so it does not apply the entry\n"},
		{"a live copy two times", hookFixture,
			hookHandler{api: hookStdAPI(), read: hookRead + "H\tbatch/v1\tJob\tmon\tpatch\tu-9\t43\thook\n"}, 1,
			[]string{"read", "api /apis/batch/v1", "api /api/v1", "get"},
			"[error] bootstrap: testcni: the read gave Job mon/patch, which lo did not ask for, so it does not apply the entry\n"},
		{"a live copy of the kind in lower case", hookFixture,
			hookHandler{api: hookStdAPI(), read: "H\tbatch/v1\tjob\tmon\tpatch\tu-1\t42\thook\n"}, 1,
			[]string{"read", "api /apis/batch/v1", "api /api/v1", "get"},
			"[error] bootstrap: testcni: the read gave job mon/patch, which lo did not ask for, so it does not apply the entry\n"},
		{"a live copy at another version", hookFixture,
			hookHandler{api: hookStdAPI(), read: "H\tbatch/v1beta1\tJob\tmon\tpatch\tu-1\t42\thook\n"}, 1,
			[]string{"read", "api /apis/batch/v1", "api /api/v1", "get"},
			"[error] bootstrap: testcni: the read gave Job mon/patch, which lo did not ask for, so it does not apply the entry\n"},
		{"a name that lo does not put into a path", strings.Replace(hookJobDoc, "name: patch", "name: a?b", 1),
			hookHandler{api: hookStdAPI(), read: "H\tbatch/v1\tJob\tmon\ta?b\tu-1\t42\thook\n"}, 1,
			[]string{"read", "api /apis/batch/v1", "get"},
			"[error] bootstrap: testcni: Job mon/a?b: lo cannot build the delete of the live copy, so it does not apply the entry\n"},
		{"a live copy with no uid", hookJobDoc,
			hookHandler{api: hookStdAPI(), read: "H\tbatch/v1\tJob\tmon\tpatch\t\t42\thook\n"}, 1,
			[]string{"read", "api /apis/batch/v1", "get"},
			"[error] bootstrap: testcni: Job mon/patch: lo cannot build the delete of the live copy, so it does not apply the entry\n"},
		{"a cluster-scoped live copy", "apiVersion: rbac.authorization.k8s.io/v1\nkind: ClusterRole\nmetadata:\n  name: system:patch\n  annotations:\n    helm.sh/hook: pre-install\n",
			hookHandler{api: hookStdAPI(), read: "H\trbac.authorization.k8s.io/v1\tClusterRole\t\tsystem:patch\tu-3\t9\thook\n"}, 0,
			[]string{"read", "api /apis/rbac.authorization.k8s.io/v1", "get", "tmp-get", "copy-dry", "delete /apis/rbac.authorization.k8s.io/v1/clusterroles/system:patch", "wait", "apply"},
			"bootstrap: testcni: Helm hooks: 1 re-created, 0 left out\n"},
		{"the read of the API fails", hookFixture,
			hookHandler{api: withAPI(map[string]hookAPIAnswer{"/apis/batch/v1": {err: "Error from server (ServiceUnavailable): CANARY-HOOK-READ"}})}, 1,
			[]string{"read", "api /apis/batch/v1"},
			"[error] bootstrap: testcni: lo cannot read the API /apis/batch/v1 (kubectl get --raw exited 1), so it does not apply the entry\n"},
		{"an answer of the API of another shape", hookFixture,
			hookHandler{api: withAPI(map[string]hookAPIAnswer{"/apis/batch/v1": {out: `["` + hookCanary + `"]`}})}, 1,
			[]string{"read", "api /apis/batch/v1"},
			"[error] bootstrap: testcni: lo cannot read the API /apis/batch/v1 (the answer has an unknown shape), so it does not apply the entry\n"},
		{"an empty answer of the API", hookFixture,
			hookHandler{api: withAPI(map[string]hookAPIAnswer{"/apis/batch/v1": {out: `{}`}})}, 1,
			[]string{"read", "api /apis/batch/v1"},
			"[error] bootstrap: testcni: lo cannot read the API /apis/batch/v1 (the answer has an unknown shape), so it does not apply the entry\n"},
		{"an answer of the API for another groupVersion", hookFixture,
			hookHandler{api: withAPI(map[string]hookAPIAnswer{"/apis/batch/v1": {out: `{"groupVersion":"batch/v2","resources":[]}`}})}, 1,
			[]string{"read", "api /apis/batch/v1"},
			"[error] bootstrap: testcni: lo cannot read the API /apis/batch/v1 (the answer has an unknown shape), so it does not apply the entry\n"},
		{"an empty answer of the group", hookRole,
			hookHandler{api: withAPI(map[string]hookAPIAnswer{"/apis/rbac.authorization.k8s.io": {out: `{"resources":false}`}}), read: roleRead}, 1,
			[]string{"read", "api /apis/rbac.authorization.k8s.io/v1beta1", "api /apis/rbac.authorization.k8s.io"},
			"[error] bootstrap: testcni: lo cannot read the API /apis/rbac.authorization.k8s.io (the answer has an unknown shape), so it does not apply the entry\n"},
		{"a kind that the server does not serve", hookRole, hookHandler{api: hookStdAPI(), read: roleRead}, 1,
			[]string{"read", "api /apis/rbac.authorization.k8s.io/v1beta1", "api /apis/rbac.authorization.k8s.io", "api /apis/batch/v1", "get", "apply-dry", "apply-dry"}, hookDryRole},
		{"a version that the server does not serve any more", hookRole,
			hookHandler{api: withAPI(map[string]hookAPIAnswer{"/apis/rbac.authorization.k8s.io": {out: roleGroup}, "/apis/rbac.authorization.k8s.io/v1": {out: roleV1}}), read: roleRead}, 1,
			[]string{"read", "api /apis/rbac.authorization.k8s.io/v1beta1", "api /apis/rbac.authorization.k8s.io", "api /apis/rbac.authorization.k8s.io/v1"}, otherVer},
		{"a kind at another version of a served version", hookRole,
			hookHandler{api: withAPI(map[string]hookAPIAnswer{
				"/apis/rbac.authorization.k8s.io/v1beta1": {out: `{"groupVersion":"rbac.authorization.k8s.io/v1beta1","resources":[{"name":"clusterroles","kind":"ClusterRole","namespaced":false}]}`},
				"/apis/rbac.authorization.k8s.io":         {out: roleGroup2},
				"/apis/rbac.authorization.k8s.io/v1":      {out: roleV1}}), read: roleRead}, 1,
			[]string{"read", "api /apis/rbac.authorization.k8s.io/v1beta1", "api /apis/rbac.authorization.k8s.io", "api /apis/rbac.authorization.k8s.io/v1"}, otherVer},
		{"a kind at no version of a served group", hookRole,
			hookHandler{api: withAPI(map[string]hookAPIAnswer{
				"/apis/rbac.authorization.k8s.io/v1beta1": {out: `{"groupVersion":"rbac.authorization.k8s.io/v1beta1","resources":[]}`},
				"/apis/rbac.authorization.k8s.io":         {out: roleGroup2}}), read: roleRead}, 1,
			[]string{"read", "api /apis/rbac.authorization.k8s.io/v1beta1", "api /apis/rbac.authorization.k8s.io", "api /apis/rbac.authorization.k8s.io/v1", "api /apis/batch/v1", "get", "apply-dry", "apply-dry"}, hookDryRole},
		{"a version of the group that the server does not serve", hookRole,
			hookHandler{api: withAPI(map[string]hookAPIAnswer{"/apis/rbac.authorization.k8s.io": {out: roleGroupV2}}), read: roleRead}, 1,
			[]string{"read", "api /apis/rbac.authorization.k8s.io/v1beta1", "api /apis/rbac.authorization.k8s.io", "api /apis/rbac.authorization.k8s.io/v2"},
			"[error] bootstrap: testcni: lo cannot read the API /apis/rbac.authorization.k8s.io/v2 (the server does not serve it), so it does not apply the entry\n"},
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
			if tc.rc != 0 && strings.Contains(errOut.String(), " re-created, ") {
				t.Errorf("a failed entry printed the counts:\n%s", errOut.String())
			}
			for _, leak := range []string{"CANARY", "\" deleted"} {
				if strings.Contains(errOut.String(), leak) {
					t.Errorf("lo printed the kubectl output %q:\n%s", leak, errOut.String())
				}
			}
			if h.badDeleteRequest || h.badCopy {
				t.Error("a delete came with no DeleteOptions on stdin, or a dry run of a new copy with no temporary name")
			}
			if i := slices.IndexFunc(h.calls, func(c string) bool { return strings.HasPrefix(c, "delete ") }); i >= 0 &&
				slices.ContainsFunc(h.calls[i:], func(c string) bool { return strings.HasSuffix(c, "-dry") || c == "tmp-get" }) {
				t.Errorf("a dry run after a delete: %q", h.calls)
			}
		})
	}
}

// A delete that the API server answers with NotFound found the copy gone:
// lo goes on with the next delete, the wait gets the copy too (it checks
// that the copy is gone), and the apply runs. bats: "Helm hooks: a delete
// that finds the copy gone goes on".
func TestApplyOneDeleteNotFoundGoesOn(t *testing.T) {
	t.Setenv("DEBUG", "1")
	e, f, job := hookJob(t, hookFixture)
	t.Setenv("DEBUG", "1")
	h := &hookHandler{api: hookStdAPI(), read: hookReadTwo,
		deleteErr: map[string]string{hookJobPath: `Warning: x` + "\n" + `Error from server (NotFound): jobs.batch "patch" not found`}}
	f.handler = h.handle
	var errOut bytes.Buffer
	if rc := e.applyOne(t.Context(), job, io.Discard, &errOut); rc != 0 {
		t.Fatalf("rc = %d\n%s", rc, errOut.String())
	}
	if want := []string{"read", "api /apis/batch/v1", "api /api/v1", "get", "apply-dry", "tmp-get", "copy-dry", "tmp-get", "copy-dry", "delete " + hookJobPath, "delete " + hookSAPath, "wait", "apply"}; !slices.Equal(h.calls, want) {
		t.Fatalf("kubectl calls = %q, want %q", h.calls, want)
	}
	if want := `{"apiVersion":"batch/v1","kind":"Job","metadata":{"name":"patch","namespace":"mon"}}` + "\n" +
		`{"apiVersion":"v1","kind":"ServiceAccount","metadata":{"name":"patch-sa","namespace":"mon"}}` + "\n"; h.stdins["wait"][0] != want {
		t.Errorf("the wait got %q, want %q", h.stdins["wait"][0], want)
	}
	for _, line := range []string{
		"[debug] bootstrap: testcni: Helm hook Job mon/patch: the live copy was gone at the delete\n",
		"[debug] bootstrap: testcni: Helm hook Job mon/patch: gone, the apply creates it again\n",
		"[debug] bootstrap: testcni: Helm hook ServiceAccount mon/patch-sa: gone, the apply creates it again\n",
		"bootstrap: testcni: Helm hooks: 2 re-created, 4 left out\n",
	} {
		if !strings.Contains(errOut.String(), line) {
			t.Errorf("stderr:\n%s\nwant the line %q", errOut.String(), line)
		}
	}
	if strings.Contains(errOut.String(), "[error]") || h.badDeleteRequest {
		t.Errorf("stderr:\n%s", errOut.String())
	}
}

// The delete checks the kind on the live copy, as the API server gave it,
// and its group: lo deletes no copy of a kind outside its list (a
// Namespace, a PersistentVolumeClaim, a PersistentVolume, a
// CustomResourceDefinition, a StatefulSet, a Job of another group). This
// is a backup test: no render gives such a plan, so the test gives the
// plan by hand. The guard of the render is the class test
// (TestClassifyHookDeletableKinds): the plan applies a hook of these kinds
// in place. bats: "Helm hooks: the delete refuses a kind that lo does not
// delete, as the server gave it".
func TestRecreateHooksRefusesAKeptKindOfTheServer(t *testing.T) {
	const thingJobs = `{"groupVersion":"example.com/v1","resources":[{"name":"jobs","kind":"Job","namespaced":true}]}`
	for _, tc := range []struct {
		apiVersion, kind, ns, name, api, line string
	}{
		{"v1", "namespace", "", "production", "/api/v1", "H\tv1\tNamespace\t\tproduction\tu-5\t3\thook\n"},
		{"v1", "PersistentVolumeClaim", "mon", "data", "/api/v1", "H\tv1\tPersistentVolumeClaim\tmon\tdata\tu-6\t4\thook\n"},
		{"v1", "PersistentVolume", "", "pv-1", "/api/v1", "H\tv1\tPersistentVolume\t\tpv-1\tu-7\t5\thook\n"},
		{"apiextensions.k8s.io/v1", "CustomResourceDefinition", "", "things.example.com", "/apis/apiextensions.k8s.io/v1",
			"H\tapiextensions.k8s.io/v1\tCustomResourceDefinition\t\tthings.example.com\tu-8\t6\thook\n"},
		{"apps/v1", "StatefulSet", "mon", "db", "/apis/apps/v1", "H\tapps/v1\tStatefulSet\tmon\tdb\tu-9\t7\thook\n"},
		{"example.com/v1", "Job", "mon", "patch", "/apis/example.com/v1", "H\texample.com/v1\tJob\tmon\tpatch\tu-10\t8\thook\n"},
	} {
		t.Run(tc.kind, func(t *testing.T) {
			meta := "  name: " + tc.name + "\n"
			if tc.ns != "" {
				meta += "  namespace: " + tc.ns + "\n"
			}
			manifest := "apiVersion: " + tc.apiVersion + "\nkind: " + tc.kind + "\nmetadata:\n" + meta + "  annotations:\n    helm.sh/hook: pre-install\n"
			e, f, job := hookJob(t, manifest)
			h := &hookHandler{api: withAPI(map[string]hookAPIAnswer{"/apis/example.com/v1": {out: thingJobs}}), read: tc.line}
			f.handler = h.handle
			label := tc.apiVersion + " " + tc.kind + " " + strings.TrimPrefix(tc.ns+"/"+tc.name, "/")
			var errOut bytes.Buffer
			target := hookTarget{entry: job.Name, kubeconfig: job.Kubeconfig, rendered: manifest, manifest: manifest, stderr: &errOut}
			if loss, _, ok := e.recreateHooks(t.Context(), target, hookPlan{recreate: []string{label}}); ok || !loss.empty() {
				t.Fatalf("the hook went on (loss %+v)", loss)
			}
			if want := []string{"api " + tc.api, "get"}; !slices.Equal(h.calls, want) {
				t.Errorf("kubectl calls = %q, want %q", h.calls, want)
			}
			c, _ := parseHookCopies(tc.line)
			if want := "[error] bootstrap: testcni: " + c[0].object() + ": lo does not delete an object of this kind, so it does not apply the entry\n"; errOut.String() != want {
				t.Errorf("stderr:\n%s\nwant %q", errOut.String(), want)
			}
		})
	}
}

// The re-apply of a parked entry: the first run deletes the copies of
// hookReadTwo and keeps them in the memory of the entry (hookTarget.gone).
// The apply that failed created them again: the Job with a new uid. The
// second run keeps that copy with a [warn] line and does not delete it, and
// it deletes the ServiceAccount, whose uid is the uid of the memory, as
// before. With no memory, the run deletes both. bats: "Helm hooks: a
// re-apply keeps a copy that came after its delete in this run".
func TestRecreateHooksKeepsACopyAfterItsDelete(t *testing.T) {
	const again = "H\tbatch/v1\tJob\tmon\tpatch\tu-11\t50\thook\nH\tv1\tServiceAccount\tmon\tpatch-sa\tu-2\t7\thook\n"
	const kept = "[warn] bootstrap: testcni: Job mon/patch: " + hookAfterDeleteText + "\n"
	both := []string{"api /apis/batch/v1", "api /api/v1", "get", "apply-dry", "tmp-get", "copy-dry", "tmp-get", "copy-dry",
		"delete " + hookJobPath, "delete " + hookSAPath, "wait"}
	e, f, job := hookJob(t, hookFixture)
	p, _ := planHooks(io.Discard, job.Name, hookFixture)
	run := func(read string, memory *[]hookCopy) (calls []string, stderr string) {
		t.Helper()
		h := &hookHandler{api: hookStdAPI(), read: read}
		f.handler = h.handle
		var errOut bytes.Buffer
		target := hookTarget{entry: job.Name, kubeconfig: job.Kubeconfig, rendered: hookFixture, manifest: p.manifest, stderr: &errOut, gone: memory}
		if loss, _, ok := e.recreateHooks(t.Context(), target, p); !ok {
			t.Fatalf("the hooks failed (loss %+v):\n%s", loss, errOut.String())
		}
		return h.calls, errOut.String()
	}
	var gone []hookCopy
	if calls, _ := run(hookReadTwo, &gone); !slices.Equal(calls, both) {
		t.Fatalf("the first run: kubectl calls = %q, want %q", calls, both)
	}
	var uids []string
	for _, c := range gone {
		uids = append(uids, c.object()+" "+c.uid)
	}
	if want := []string{"Job mon/patch u-1", "ServiceAccount mon/patch-sa u-2"}; !slices.Equal(uids, want) {
		t.Fatalf("the memory holds %q, want %q", uids, want)
	}
	calls, stderr := run(again, &gone)
	if want := []string{"api /apis/batch/v1", "api /api/v1", "get", "apply-dry", "tmp-get", "copy-dry", "delete " + hookSAPath, "wait"}; !slices.Equal(calls, want) {
		t.Errorf("the second run: kubectl calls = %q, want %q", calls, want)
	}
	if !strings.Contains(stderr, kept) {
		t.Errorf("the second run: stderr:\n%s\nwant the line %q", stderr, kept)
	}
	calls, stderr = run(again, nil)
	if !slices.Equal(calls, both) {
		t.Errorf("no memory: kubectl calls = %q, want %q", calls, both)
	}
	if strings.Contains(stderr, hookAfterDeleteText) {
		t.Errorf("no memory: stderr:\n%s", stderr)
	}
}

// applyOne gives the memory of the job (Job.hooksGone) to the hooks
// (hookTarget.gone). The first applyOne deletes the copies of hookReadTwo,
// and the memory of the job then holds them. The second applyOne, with the
// same job, finds the Job with a new uid: it keeps that copy with a [warn]
// line and deletes only the ServiceAccount, whose uid is the uid of the
// memory. The scheduler gives each run of an entry the same memory
// (TestParkedReapplyGetsTheHookMemory).
func TestApplyOneGivesTheJobMemoryToTheHooks(t *testing.T) {
	const again = "H\tbatch/v1\tJob\tmon\tpatch\tu-11\t50\thook\nH\tv1\tServiceAccount\tmon\tpatch-sa\tu-2\t7\thook\n"
	const kept = "[warn] bootstrap: testcni: Job mon/patch: " + hookAfterDeleteText + "\n"
	e, f, job := hookJob(t, hookFixture)
	var gone []hookCopy
	job.hooksGone = &gone
	run := func(read string) (calls []string, stderr string) {
		t.Helper()
		h := &hookHandler{api: hookStdAPI(), read: read}
		f.handler = h.handle
		var errOut bytes.Buffer
		if rc := e.applyOne(t.Context(), job, io.Discard, &errOut); rc != 0 {
			t.Fatalf("rc = %d\n%s", rc, errOut.String())
		}
		return h.calls, errOut.String()
	}
	calls, _ := run(hookReadTwo)
	if !slices.Contains(calls, "delete "+hookJobPath) || !slices.Contains(calls, "delete "+hookSAPath) {
		t.Fatalf("the first applyOne: kubectl calls = %q, want both deletes", calls)
	}
	var uids []string
	for _, c := range gone {
		uids = append(uids, c.object()+" "+c.uid)
	}
	if want := []string{"Job mon/patch u-1", "ServiceAccount mon/patch-sa u-2"}; !slices.Equal(uids, want) {
		t.Fatalf("the memory of the job holds %q, want %q", uids, want)
	}
	calls, stderr := run(again)
	if slices.Contains(calls, "delete "+hookJobPath) || !slices.Contains(calls, "delete "+hookSAPath) {
		t.Errorf("the second applyOne: kubectl calls = %q, want the delete of the ServiceAccount only", calls)
	}
	if !strings.Contains(stderr, kept) {
		t.Errorf("the second applyOne: stderr:\n%s\nwant the line %q", stderr, kept)
	}
}

// A cancel stops the hooks with no [error] line of a step (the run
// reports the cancel), and no call comes after it: no delete after a
// cancel in the read of the API or of the live copies or in a dry run, no
// wait after a cancel in a delete. The copies that are gone come back to
// the caller: at a cancel in the delete, the copy of that delete can be
// gone (lo cannot tell).
func TestRecreateHooksCancel(t *testing.T) {
	for at, want := range map[string][2]int{"api /apis/batch/v1": {0, 0}, "get": {0, 0}, "apply-dry": {0, 0}, "tmp-get": {0, 0}, "copy-dry": {0, 0},
		"delete " + hookJobPath: {0, 1}, "wait": {1, 0}} {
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
			loss, _, ok := e.recreateHooks(ctx, hookTarget{entry: job.Name, kubeconfig: job.Kubeconfig, rendered: hookFixture, manifest: p.manifest, stderr: &errOut}, p)
			if ok {
				t.Fatal("a cancelled step went on")
			}
			if len(loss.gone) != want[0] || len(loss.maybe) != want[1] {
				t.Errorf("loss %+v, want %d gone and %d that can be gone", loss, want[0], want[1])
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

// A cancel after a delete: the entry fails, names the copies that are
// gone (a cancel at the wait) or that can be gone (a cancel at the
// delete), and prints no counts. The line of each delete and the line of
// the copies go to the stderr of the run (Job.Live), not to the stderr of
// the entry.
func TestApplyOneCancelNamesTheGoneCopies(t *testing.T) {
	const notHook = "[warn] bootstrap: testcni: ServiceAccount mon/patch-sa: the live object is not a Helm hook, so lo does not delete it before the apply\n"
	for at, want := range map[string]string{"wait": hookDelJob + hookGoneJob, "delete " + hookJobPath: hookDelJob + hookMaybeJob} {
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
			var errOut, live bytes.Buffer
			job.Live = &live
			if rc := e.applyOne(ctx, job, io.Discard, &errOut); rc != 1 {
				t.Fatalf("rc = %d\n%s", rc, errOut.String())
			}
			if !strings.HasSuffix(errOut.String(), notHook) || live.String() != want {
				t.Errorf("stderr:\n%s\nlive:\n%s\nwant live:\n%s", errOut.String(), live.String(), want)
			}
			if slices.Contains(h.calls, "apply") {
				t.Errorf("kubectl calls = %q", h.calls)
			}
		})
	}
}

// Two live copies to delete: lo checks both, and runs the dry run of both
// new copies, before the first delete, and a precondition that fails on
// the second stops the entry with no wait; the [error] line names the
// first copy, which is gone. The fake keeps it gone: a new run reads the
// second copy only, deletes it, and the apply creates both. The fake then
// holds both live copies again. bats: "Helm hooks: lo checks all live
// copies before the first delete …".
func TestApplyOneTwoDeletesAndARunAgain(t *testing.T) {
	e, f, job := hookJob(t, hookFixture)
	h := &hookHandler{api: hookStdAPI(), read: hookReadTwo,
		deleteErr: map[string]string{hookSAPath: "Warning: x\nError from server (Conflict): Precondition failed"}}
	f.handler = h.handle
	var errOut bytes.Buffer
	if rc := e.applyOne(t.Context(), job, io.Discard, &errOut); rc != 1 {
		t.Fatalf("rc = %d\n%s", rc, errOut.String())
	}
	if want := []string{"read", "api /apis/batch/v1", "api /api/v1", "get", "apply-dry", "tmp-get", "copy-dry", "tmp-get", "copy-dry", "delete " + hookJobPath, "delete " + hookSAPath}; !slices.Equal(h.calls, want) {
		t.Errorf("kubectl calls = %q, want %q", h.calls, want)
	}
	if want := `{"kind":"DeleteOptions","apiVersion":"v1","preconditions":{"uid":"u-2","resourceVersion":"7"},"propagationPolicy":"Background"}` + "\n"; h.stdins["delete"][1] != want {
		t.Errorf("the second delete got %q", h.stdins["delete"][1])
	}
	if want := hookPlanWarns + hookDelJob + hookDelSA +
		"[error] bootstrap: testcni: ServiceAccount mon/patch-sa: the live copy changed after the read, so lo does not delete it and does not apply the entry\n" +
		hookGoneJob; errOut.String() != want {
		t.Errorf("stderr:\n%s\nwant:\n%s", errOut.String(), want)
	}
	if !slices.Equal(h.deleted, []string{hookJobPath}) || !slices.Equal(h.live(), []string{hookSAPath}) {
		t.Errorf("deleted %q, live %q", h.deleted, h.live())
	}
	// The run again: the Job copy stays gone.
	h.deleteErr, h.calls, h.stdins = nil, nil, nil
	errOut.Reset()
	if rc := e.applyOne(t.Context(), job, io.Discard, &errOut); rc != 0 {
		t.Fatalf("the run again: rc = %d\n%s", rc, errOut.String())
	}
	if want := []string{"read", "api /apis/batch/v1", "api /api/v1", "get", "apply-dry", "tmp-get", "copy-dry", "delete " + hookSAPath, "wait", "apply"}; !slices.Equal(h.calls, want) {
		t.Errorf("the run again: kubectl calls = %q, want %q", h.calls, want)
	}
	if want := `{"apiVersion":"v1","kind":"ServiceAccount","metadata":{"name":"patch-sa","namespace":"mon"}}` + "\n"; h.stdins["wait"][0] != want {
		t.Errorf("the run again: the wait got %q", h.stdins["wait"][0])
	}
	if applied, _, _, err := splitObjects(h.stdins["apply"][0]); err != nil || !slices.Contains(applied, "batch/v1 Job mon/patch") || !slices.Contains(applied, "v1 ServiceAccount mon/patch-sa") {
		t.Errorf("the run again: the apply got %q (%v)", applied, err)
	}
	if want := hookPlanWarns + hookDelSA + "bootstrap: testcni: Helm hooks: 2 re-created, 4 left out\n"; errOut.String() != want {
		t.Errorf("the run again: stderr:\n%s\nwant:\n%s", errOut.String(), want)
	}
	// Both objects are live again: a read of the live copies gives both.
	if !slices.Equal(h.live(), []string{hookJobPath, hookSAPath}) || len(h.deleted) != 0 {
		t.Errorf("the run again: live %q, deleted %q", h.live(), h.deleted)
	}
	h.calls = nil
	if err := h.handle(execx.Cmd{Name: "kubectl", Args: []string{"--kubeconfig", job.Kubeconfig, "get", "-f", "-"}, Stdin: strings.NewReader(""), Stdout: &errOut, Stderr: io.Discard}); err != nil {
		t.Fatal(err)
	}
	if h.badDeleteRequest || h.badCopy {
		t.Error("a delete came with no DeleteOptions on stdin, or a dry run of a new copy with no temporary name")
	}
}

// hookSAServerSide is the read of the field managers of the
// ServiceAccount of hookReadTwo: a server-side writer, with the uid and the
// resourceVersion of the read of the live copies.
const hookSAServerSide = "O\tv1\tServiceAccount\tmon\tpatch-sa\tu-2\t7\nM\tkubectl\tApply\t\tv1\t\t\n"

// --skip-client-side-owned checks the field managers before the first
// delete: lo deletes no live copy of a hook that a client-side writer owns
// and leaves it out of the read of the live copies and of the apply. A
// read of the field managers that fails stops the entry before any call
// of the hooks. bats and parity: the ownership case.
func TestApplyOneSkipClientSideOwnedHook(t *testing.T) {
	const jobOwned = "O\tbatch/v1\tJob\tmon\tpatch\tu-1\t42\n" +
		"M\tkubectl-client-side-apply\tUpdate\t\tbatch/v1\t\t{\"f:kubectl.kubernetes.io/last-applied-configuration\":{}}\n"
	t.Run("the owned hook is left out", func(t *testing.T) {
		e, f, job := hookJob(t, hookFixture)
		e.Options.SkipClientSideOwned = true
		h := &hookHandler{api: hookStdAPI(), read: "H\tv1\tServiceAccount\tmon\tpatch-sa\tu-2\t7\thook\n", csaRead: jobOwned + hookSAServerSide}
		f.handler = h.handle
		var errOut bytes.Buffer
		if rc := e.applyOne(t.Context(), job, io.Discard, &errOut); rc != 0 {
			t.Fatalf("rc = %d\n%s", rc, errOut.String())
		}
		if want := []string{"read", "api /api/v1", "get", "apply-dry", "tmp-get", "copy-dry", "delete " + hookSAPath, "wait", "apply"}; !slices.Equal(h.calls, want) {
			t.Errorf("kubectl calls = %q, want %q", h.calls, want)
		}
		if other, _, _, err := splitObjects(h.stdins["apply-dry"][0]); err != nil || slices.Contains(other, "batch/v1 Job mon/patch") || slices.Contains(other, "v1 ServiceAccount mon/patch-sa") {
			t.Errorf("the dry run of the other objects got %q (%v)", other, err)
		}
		if labels, _, _, err := splitObjects(h.stdins["get"][0]); err != nil || !slices.Equal(labels, []string{"v1 ServiceAccount mon/patch-sa"}) {
			t.Errorf("the read got %q (%v)", labels, err)
		}
		if applied, _, _, err := splitObjects(h.stdins["apply"][0]); err != nil || slices.Contains(applied, "batch/v1 Job mon/patch") || !slices.Contains(applied, "v1 ServiceAccount mon/patch-sa") {
			t.Errorf("the apply got %q (%v)", applied, err)
		}
		want := hookPlanWarns +
			"[warn] bootstrap: testcni: Job mon/patch: left out of the apply (--skip-client-side-owned): a client-side writer (kubectl-client-side-apply) owns fields\n" +
			hookDelSA + "bootstrap: testcni: Helm hooks: 1 re-created, 4 left out\n"
		if errOut.String() != want {
			t.Errorf("stderr:\n%s\nwant:\n%s", errOut.String(), want)
		}
	})
	t.Run("the read of the field managers fails", func(t *testing.T) {
		e, f, job := hookJob(t, hookFixture)
		e.Options.SkipClientSideOwned = true
		h := &hookHandler{api: hookStdAPI(), read: hookRead, csaErr: "Error from server (Forbidden): CANARY-HOOK-READ"}
		f.handler = h.handle
		var errOut bytes.Buffer
		if rc := e.applyOne(t.Context(), job, io.Discard, &errOut); rc != 1 {
			t.Fatalf("rc = %d\n%s", rc, errOut.String())
		}
		if !slices.Equal(h.calls, []string{"read"}) {
			t.Errorf("kubectl calls = %q, want the read of the field managers only", h.calls)
		}
		if !strings.HasSuffix(errOut.String(), "so --skip-client-side-owned cannot find the objects to leave out\n") {
			t.Errorf("stderr:\n%s", errOut.String())
		}
	})
	t.Run("without the flag the owned hook is named and created again", func(t *testing.T) {
		e, f, job := hookJob(t, hookFixture)
		h := &hookHandler{api: hookStdAPI(), read: hookRead, csaRead: jobOwned}
		f.handler = h.handle
		var errOut bytes.Buffer
		if rc := e.applyOne(t.Context(), job, io.Discard, &errOut); rc != 0 {
			t.Fatalf("rc = %d\n%s", rc, errOut.String())
		}
		if want := []string{"read", "api /apis/batch/v1", "api /api/v1", "get", "apply-dry", "tmp-get", "copy-dry", "delete " + hookJobPath, "wait", "apply"}; !slices.Equal(h.calls, want) {
			t.Errorf("kubectl calls = %q, want %q", h.calls, want)
		}
		if !strings.Contains(errOut.String(), "[warn] bootstrap: testcni: Job mon/patch: a client-side writer (kubectl-client-side-apply) owns fields") {
			t.Errorf("stderr:\n%s", errOut.String())
		}
	})
}

// An entry with hooks that lo leaves out and an object without a hook:
// the apply gets the object only, and no call reads the API or live
// copies.
func TestApplyOneOnlyHooksThatLoLeavesOut(t *testing.T) {
	e, f, job := hookJob(t, "apiVersion: v1\nkind: Pod\nmetadata:\n  name: test-conn\n  annotations:\n    helm.sh/hook: test\n---\n"+
		"apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: keep\n---\napiVersion: batch/v1\nkind: Job\nmetadata:\n  name: odd\n  annotations:\n    helm.sh/hook: pre-install,typo\n")
	h := &hookHandler{api: hookStdAPI()}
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
// call at all, and the line of the counts.
func TestApplyOneNothingLeft(t *testing.T) {
	e, f, job := hookJob(t, "apiVersion: v1\nkind: Pod\nmetadata:\n  name: test-conn\n  annotations:\n    helm.sh/hook: test\n")
	h := &hookHandler{api: hookStdAPI()}
	f.handler = h.handle
	var errOut bytes.Buffer
	if rc := e.applyOne(t.Context(), job, io.Discard, &errOut); rc != 0 || len(h.calls) != 0 {
		t.Fatalf("rc = %d, calls %v\n%s", rc, h.calls, errOut.String())
	}
	if want := "bootstrap: testcni: Helm hooks: 0 re-created, 1 left out\n"; errOut.String() != want {
		t.Errorf("stderr:\n%s\nwant %q", errOut.String(), want)
	}
}

// A refusal of the plan stops the entry before any call.
func TestApplyOnePlanRefusalCallsNothing(t *testing.T) {
	for _, manifest := range []string{hookJobDoc + "---\n" + hookJobDoc,
		hookJobDoc + "---\napiVersion: v1\nkind: List\nitems: []\n",
		hookJobDoc + "---\napiVersion: batch/v1\nkind: Job\nmetadata:\n  name: patch\n"} {
		e, f, job := hookJob(t, manifest)
		h := &hookHandler{api: hookStdAPI()}
		f.handler = h.handle
		var errOut bytes.Buffer
		if rc := e.applyOne(t.Context(), job, io.Discard, &errOut); rc != 1 || len(h.calls) != 0 {
			t.Fatalf("rc = %d, calls %v\n%s", rc, h.calls, errOut.String())
		}
	}
}

// A dry run reads and deletes nothing for the hooks: it diffs the render
// without the hooks that the real run creates again or leaves out, and
// counts them on the line of the entry. It cannot see a live object
// without the annotation, which the real run applies in place: with a hook
// that the real run creates again, a diff with no change is inconclusive
// (rc 2). With only hooks that lo leaves out, it is unchanged. With
// --no-diff the line is "rendered" alone: a gate that renders each entry
// reads that word.
func TestDryRunLeavesTheHelmHooksOutOfTheDiff(t *testing.T) {
	for _, tc := range []struct {
		name, manifest, line string
		diffed               []string
		code                 int
		noDiff               bool
	}{
		{"hooks created again", hookFixture,
			"bootstrap dry-run: testcni: inconclusive (Helm hooks not diffed) (Helm hooks: 2 re-created, 4 left out)\n",
			[]string{"v1 ConfigMap mon/plain", "apiextensions.k8s.io/v1 CustomResourceDefinition things.example.com", "v1 ConfigMap mon/number"}, 2, false},
		{"a hook ConfigMap with new data", "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: patch\n  namespace: mon\n  annotations:\n    helm.sh/hook: pre-install\ndata:\n  k: new\n",
			"bootstrap dry-run: testcni: inconclusive (Helm hooks not diffed) (Helm hooks: 1 re-created, 0 left out)\n", nil, 2, false},
		{"hooks left out only", "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: plain\n---\napiVersion: v1\nkind: Pod\nmetadata:\n  name: t\n  annotations:\n    helm.sh/hook: test\n",
			"bootstrap dry-run: testcni: unchanged (Helm hooks: 0 re-created, 1 left out)\n", []string{"v1 ConfigMap plain"}, 0, false},
		{"--no-diff", hookFixture, "bootstrap dry-run: testcni: rendered\n", nil, 0, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Setenv("DEBUG", "")
			e, f, spec, kc := dryEngine(t, "testcni")
			e.Options.NoDiff = tc.noDiff
			f.manifest = tc.manifest
			h := &hookHandler{api: hookStdAPI()}
			f.handler = h.handle
			err := e.Apply(t.Context(), "test.lok8s.dev", spec, kc)
			var ee *driver.ExitError
			switch {
			case tc.code == 0 && err != nil, tc.code != 0 && (!errors.As(err, &ee) || ee.Code != tc.code):
				t.Fatalf("err = %v, want code %d\n%s", err, tc.code, stderrOf(e))
			}
			for _, c := range h.calls {
				if c != "read" && c != "diff" || tc.noDiff {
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
// non-repeatable one, with both counts. A result with no hook, and a
// result "rendered" (--no-diff), have no mark. The reason of a dry run
// that did not diff the hooks.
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
		{dryResult{status: dryRendered, hooksRecreated: 1, hooksLeftOut: 4}, "rendered"},
		{dryResult{status: dryUnchanged}, "unchanged"},
	} {
		if got := tc.r.render(ui.Style{}); got != tc.want {
			t.Errorf("render = %q, want %q", got, tc.want)
		}
	}
}

// objectLabel reads the metadata with mapField: a key that is not a
// string does not hide the name or the namespace (the bash twin reads
// them too).
func TestObjectLabelWithAKeyThatIsNotAString(t *testing.T) {
	doc := map[string]any{"apiVersion": "v1", "kind": "ConfigMap", "metadata": map[any]any{1: "x", "name": "n", "namespace": "mon"}}
	if got := objectLabel(doc); got != "v1 ConfigMap mon/n" {
		t.Errorf("objectLabel = %q", got)
	}
}

// The bash tree drops the namespace of the same kinds (the jq function
// clusterscoped of _BOOTSTRAP_HOOK_SCOPE_JQ): the two lists have the same
// pairs.
func TestClusterScopedKindsMatchTheBashTwin(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", ".lok8s", "libs", "bootstrap"))
	if err != nil {
		t.Fatal(err)
	}
	var def []string
	for line := range strings.SplitSeq(string(raw), "\n") {
		if strings.HasPrefix(line, "def clusterscoped($g): ") {
			def = append(def, line)
		}
	}
	if len(def) != 1 {
		t.Fatalf("%d lines def clusterscoped", len(def))
	}
	bash := map[[2]string]bool{}
	for _, m := range regexp.MustCompile(`\["([^"]*)", "([^"]*)"\]`).FindAllStringSubmatch(def[0], -1) {
		bash[[2]string{m[1], m[2]}] = true
	}
	if !maps.Equal(bash, clusterScopedKinds) {
		t.Errorf("bash drops the namespace of %v, Go %v", bash, clusterScopedKinds)
	}
	for _, tc := range [][4]string{
		{"rbac.authorization.k8s.io", "ClusterRoleBinding", "a", ""}, {"rbac.authorization.k8s.io", "clusterrolebinding", "a", ""},
		{"", "Namespace", "x", ""}, {"rbac.authorization.k8s.io", "RoleBinding", "a", "a"}, {"example.com", "ClusterRoleBinding", "a", "a"},
		{"", "ConfigMap", "", ""},
	} {
		if got := objectNamespace(tc[0], tc[1], tc[2]); got != tc[3] {
			t.Errorf("objectNamespace(%q, %q, %q) = %q, want %q", tc[0], tc[1], tc[2], got, tc[3])
		}
	}
}

// The check of the field managers drops the namespace of a cluster-scoped
// kind too: the live ClusterRoleBinding (no namespace) matches its object
// of the manifest (the namespace a) exactly. A key of the metadata that is
// not a string does not hide the name, the namespace, the labels or the
// annotations (the bash twin reads them after yq writes the keys as
// strings).
func TestManifestObjectsDropTheNamespaceOfAClusterScopedKind(t *testing.T) {
	docs, ok := manifestObjects(hookCRB + "---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  1: x\n  name: n\n  namespace: mon\n  labels:\n    2: y\n    app: z\n  annotations:\n    true: t\n")
	if !ok || len(docs) != 2 {
		t.Fatalf("docs %+v (%v)", docs, ok)
	}
	if docs[0].namespace != "" || docs[0].label != "rbac.authorization.k8s.io/v1 ClusterRoleBinding a/operator" {
		t.Errorf("the ClusterRoleBinding: %+v", docs[0])
	}
	d, labels, found := matchManifest(docs, liveObject{group: "rbac.authorization.k8s.io", kind: "ClusterRoleBinding", name: "operator"})
	if !found || d.label != docs[0].label || !slices.Equal(labels, []string{docs[0].label}) {
		t.Errorf("match %+v %q (%v)", d, labels, found)
	}
	if c := docs[1]; c.name != "n" || c.namespace != "mon" || !slices.Equal(c.labels, []string{"2", "app"}) || !slices.Equal(c.annotations, []string{"true"}) {
		t.Errorf("the ConfigMap: %+v", c)
	}
}

// --skip-client-side-owned and a ClusterRoleBinding with a namespace in
// the manifest. Two ClusterRoleBindings with one name in the namespaces a
// and b are one object, also when only the second is a hook: the entry
// fails before any call, so lo deletes nothing. One hook
// ClusterRoleBinding that a client-side writer owns: lo leaves it out and
// deletes no live copy. bats and parity: the cluster-scoped cases.
func TestApplyOneSkipClientSideOwnedClusterScoped(t *testing.T) {
	const owned = "O\trbac.authorization.k8s.io/v1\tClusterRoleBinding\t\toperator\tu-4\t5\n" +
		"M\tkubectl-client-side-apply\tUpdate\t\trbac.authorization.k8s.io/v1\t\t{\"f:kubectl.kubernetes.io/last-applied-configuration\":{}}\n"
	t.Run("two objects in two namespaces", func(t *testing.T) {
		e, f, job := hookJob(t, strings.Replace(hookCRB, "helm.sh/hook: pre-install", "x: y", 1)+"---\n"+strings.Replace(hookCRB, "namespace: a\n  annotations", "namespace: b\n  annotations", 1))
		e.Options.SkipClientSideOwned = true
		h := &hookHandler{api: hookStdAPI(), read: hookCRBRead, csaRead: owned}
		f.handler = h.handle
		var errOut bytes.Buffer
		if rc := e.applyOne(t.Context(), job, io.Discard, &errOut); rc != 1 || len(h.calls) != 0 {
			t.Fatalf("rc = %d, calls %q\n%s", rc, h.calls, errOut.String())
		}
		if want := "[error] bootstrap: testcni: the manifest holds ClusterRoleBinding operator two times, so lo does not apply the entry\n"; errOut.String() != want {
			t.Errorf("stderr:\n%s\nwant %q", errOut.String(), want)
		}
	})
	t.Run("one owned hook", func(t *testing.T) {
		e, f, job := hookJob(t, hookCRB)
		e.Options.SkipClientSideOwned = true
		h := &hookHandler{api: hookStdAPI(), read: hookCRBRead, csaRead: owned}
		f.handler = h.handle
		var errOut bytes.Buffer
		if rc := e.applyOne(t.Context(), job, io.Discard, &errOut); rc != 0 {
			t.Fatalf("rc = %d\n%s", rc, errOut.String())
		}
		if !slices.Equal(h.calls, []string{"read"}) || len(h.deleted) != 0 {
			t.Errorf("kubectl calls = %q, deleted %q", h.calls, h.deleted)
		}
		if want := "[warn] bootstrap: testcni: ClusterRoleBinding operator: left out of the apply (--skip-client-side-owned): a client-side writer (kubectl-client-side-apply) owns fields\n"; !strings.HasPrefix(errOut.String(), want) {
			t.Errorf("stderr:\n%s\nwant the start %q", errOut.String(), want)
		}
	})
}

// Under --skip-client-side-owned the delete of a live copy takes its
// preconditions from the read that checked its field managers: lo deletes
// the copy only when the read of the live copies gives the uid and the
// resourceVersion of that read. A client-side writer that writes the hook
// between the two reads (the fake changes the managedFields and the
// resourceVersion after the read of the field managers), a copy with
// another uid, or a copy that the check did not read stops the entry
// before the dry run and any delete. bats: "Helm hooks: under
// --skip-client-side-owned the delete takes its preconditions from the
// check of the field managers".
func TestApplyOneSkipClientSideOwnedOneRead(t *testing.T) {
	const serverSide = "O\tbatch/v1\tJob\tmon\tpatch\tu-1\t42\nM\tkubectl\tApply\t\tbatch/v1\t\t\n"
	changed := "[error] bootstrap: testcni: Job mon/patch: the live copy changed after the check of the field managers, so lo does not delete it and does not apply the entry\n"
	for _, tc := range []struct {
		name, csaRead, read, after string
		rc                         int
		end                        string
	}{
		{"the same copy", serverSide, hookJobLine("u-1", "42"), "", 0, "bootstrap: testcni: Helm hooks: 1 re-created, 0 left out\n"},
		{"a client-side write between the reads", serverSide, hookJobLine("u-1", "42"), hookJobLine("u-1", "43"), 1, changed},
		{"another uid", serverSide, hookJobLine("u-9", "42"), "", 1, changed},
		{"a copy that the check did not read", "", hookJobLine("u-1", "42"), "", 1,
			"[error] bootstrap: testcni: Job mon/patch: the check of the field managers did not read the live copy, so lo does not delete it and does not apply the entry\n"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			e, f, job := hookJob(t, hookJobDoc)
			e.Options.SkipClientSideOwned = true
			h := &hookHandler{api: hookStdAPI(), read: tc.read, csaRead: tc.csaRead}
			h.on = func(call string) {
				// A client-side writer takes the Job after the read of
				// the field managers (the next call): its managedFields
				// and its resourceVersion change.
				if call == "api /apis/batch/v1" && tc.after != "" {
					h.csaRead = "O\tbatch/v1\tJob\tmon\tpatch\tu-1\t43\n" +
						"M\tkubectl-client-side-apply\tUpdate\t\tbatch/v1\t\t{\"f:kubectl.kubernetes.io/last-applied-configuration\":{}}\n"
					h.read = tc.after
				}
			}
			f.handler = h.handle
			var errOut bytes.Buffer
			if rc := e.applyOne(t.Context(), job, io.Discard, &errOut); rc != tc.rc || !strings.HasSuffix(errOut.String(), tc.end) {
				t.Fatalf("rc = %d, want %d, stderr:\n%s\nwant the end %q", rc, tc.rc, errOut.String(), tc.end)
			}
			if tc.rc != 0 {
				if want := []string{"read", "api /apis/batch/v1", "get"}; !slices.Equal(h.calls, want) || len(h.deleted) != 0 {
					t.Errorf("kubectl calls = %q, want %q, deleted %q", h.calls, want, h.deleted)
				}
				return
			}
			if h.stdins["delete"][0] != hookJobDelete {
				t.Errorf("the delete got %q, want %q", h.stdins["delete"][0], hookJobDelete)
			}
		})
	}
}

// hookJobLine is the line of the read of the live copies for the Job of
// hookJobDoc, with its uid and resourceVersion.
func hookJobLine(uid, rv string) string {
	return "H\tbatch/v1\tJob\tmon\tpatch\t" + uid + "\t" + rv + "\thook\n"
}

// --skip-client-side-owned and one ClusterRoleBinding of a client-side
// writer that the manifest names in the namespaces a and b (an entry with
// no hook: kubectl drops the namespace and applies both to the one live
// object). lo leaves both documents out of the apply, and names the object
// once. bats: "_apply_one: --skip-client-side-owned leaves out each
// document of one cluster-scoped object".
func TestApplyOneSkipClientSideOwnedEachDocument(t *testing.T) {
	const crb = "apiVersion: rbac.authorization.k8s.io/v1\nkind: ClusterRoleBinding\nmetadata:\n  name: operator\n  namespace: a\n" +
		"roleRef:\n  apiGroup: rbac.authorization.k8s.io\n  kind: ClusterRole\n  name: operator\n"
	e, f, job := hookJob(t, hookDocs(crb, strings.Replace(crb, "namespace: a", "namespace: b", 1), "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: keep\n"))
	e.Options.SkipClientSideOwned = true
	h := &hookHandler{api: hookStdAPI(), csaRead: "O\trbac.authorization.k8s.io/v1\tClusterRoleBinding\t\toperator\tu-4\t5\n" +
		"M\tkubectl-client-side-apply\tUpdate\t\trbac.authorization.k8s.io/v1\t\t{\"f:kubectl.kubernetes.io/last-applied-configuration\":{}}\n"}
	f.handler = h.handle
	var errOut bytes.Buffer
	if rc := e.applyOne(t.Context(), job, io.Discard, &errOut); rc != 0 {
		t.Fatalf("rc = %d\n%s", rc, errOut.String())
	}
	if applied, _, _, err := splitObjects(h.stdins["apply"][0]); err != nil || !slices.Equal(applied, []string{"v1 ConfigMap keep"}) {
		t.Errorf("the apply got %q (%v)", applied, err)
	}
	if want := "[warn] bootstrap: testcni: ClusterRoleBinding operator: left out of the apply (--skip-client-side-owned): a client-side writer (kubectl-client-side-apply) owns fields\n"; errOut.String() != want {
		t.Errorf("stderr:\n%s\nwant %q", errOut.String(), want)
	}
}

// The objects of the tests of the verdicts of the dry run: a CRD of the
// kind Thing (example.com, served at v1 and at v1alpha1, which it does
// not store, not at v1beta1), an object of that kind, a Namespace, a Service, a ConfigMap and a Secret (TLS, with
// its keys).
const (
	hookCRD = "apiVersion: apiextensions.k8s.io/v1\nkind: CustomResourceDefinition\nmetadata:\n  name: things.example.com\n" +
		"spec:\n  group: example.com\n  names:\n    plural: things\n    kind: Thing\n  scope: Namespaced\n" +
		"  versions:\n  - name: v1\n    served: true\n    storage: true\n    schema:\n      openAPIV3Schema:\n        type: object\n" +
		"  - name: v1beta1\n    served: false\n    storage: false\n" +
		"  - name: v1alpha1\n    served: true\n    storage: false\n"
	hookThing  = "apiVersion: example.com/v1\nkind: Thing\nmetadata:\n  name: one\n  namespace: mon\n"
	hookNSNew  = "apiVersion: v1\nkind: Namespace\nmetadata:\n  name: new\n"
	hookSvc    = "apiVersion: v1\nkind: Service\nmetadata:\n  name: hook-svc\n  namespace: mon\nspec:\n  ports:\n  - port: 443\n"
	hookCM     = "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: c\n  namespace: mon\n"
	hookSecret = "apiVersion: v1\nkind: Secret\nmetadata:\n  name: c\n  namespace: mon\ntype: kubernetes.io/tls\ndata:\n  tls.crt: eA==\n  tls.key: eA==\n"
	// hookWebhookErr: the server cannot call the webhook of the Service
	// mon/hook-svc.
	hookWebhookErr = `Error from server (InternalError): Internal error occurred: failed calling webhook "v.example.com": failed to call webhook: ` +
		`Post "https://hook-svc.mon.svc:443/validate?timeout=10s": dial tcp 10.0.0.1:443: connect: connection refused`
	hookImmutableErr = `The Secret "c" is invalid: type: Invalid value: "kubernetes.io/tls": field is immutable`
	// hookSealedSecret is hookSecret with immutable: true; hookSealedErr is
	// the error of a change of its data.
	hookSealedSecret = hookSecret + "immutable: true\n"
	hookSealedErr    = "The Secret \"c\" is invalid: data: Forbidden: field is immutable when `immutable` is set"
)

// hookDocs joins the documents of a manifest.
func hookDocs(docs ...string) string {
	return strings.Join(docs, "---\n")
}

// hookDryExcused is the [warn] line of an object whose dry run lo excuses.
func hookDryExcused(object string) string {
	return "[warn] bootstrap: testcni: " + object + ": the server dry run found a missing CRD or namespace that the entry creates, " +
		"or a webhook whose Service the entry creates: the apply waits for these, so lo goes on\n"
}

// hookDryError is the [error] line of an object whose dry run makes the
// entry fail, with the opt-in off.
func hookDryError(object, why string) string {
	return "[error] bootstrap: testcni: " + object + ": " + why + "lo deletes no live copy of a Helm hook and does not apply the entry" + hookDryHidden
}

// hookMissingJob is the [error] line of an entry whose apply failed after
// the delete of the Job of hookRead.
const hookMissingJob = "[error] bootstrap: testcni: lo deleted the live copies of the Helm hooks Job mon/patch, and the apply that creates them again failed, " +
	"so they can be missing: to check, read " + hookJobPath + " with kubectl get --raw, and run the entry again to create them\n"

// The server dry run of the other objects finds each object that fails
// (a dry run of each object alone), names it with no opt-in, and gives it
// a verdict from the causes of its error (dryClassify): an object is
// excused only when each cause is. A missing kind is excused only when the
// entry holds the CRD of that group and kind; a missing namespace only
// when it holds that Namespace; a webhook that the server cannot call only
// when it holds its Service. A field that is immutable is excused only
// with force: the heal of the apply recreates the object, so lo dry-runs a
// new copy of it under a temporary name, as a hook (a TLS Secret with no
// key fails there). Without force, and for a terminating object or a
// webhook whose Service the entry does not hold, the entry fails before
// any delete with a line that says what to do. An excused object can
// still make the apply fail: the entry then names the deleted copies as
// copies that can be missing, and the apply created them again (kubectl
// goes on after an object that the server refuses). bats: "Helm hooks: the
// verdicts of the dry run of the other objects …".
func TestHookDryRunVerdicts(t *testing.T) {
	const thingErr = "Thing mon/one"
	for _, tc := range []struct {
		name, manifest string
		dryErr         map[string]string
		force          bool
		// err is the [error] line (no delete); else lines are lines of
		// stderr, and the entry deletes the Job and applies.
		err   string
		lines []string
		// copies are the reads of the temporary names, in order.
		copies []string
	}{
		{name: "a missing CRD that the entry creates", manifest: hookDocs(hookJobDoc, hookCRD, hookThing),
			lines: []string{hookDryExcused(thingErr)}, copies: []string{"patch-lodry"}},
		{name: "a missing CRD of another kind", manifest: hookDocs(hookJobDoc, hookCRD, strings.Replace(hookThing, "kind: Thing", "kind: Other", 1)),
			err: hookDryError("Other mon/one", "the server dry run failed (kubectl apply exited 1), so ")},
		{name: "a missing CRD with no CRD", manifest: hookDocs(hookJobDoc, hookThing),
			err: hookDryError(thingErr, "the server dry run failed (kubectl apply exited 1), so ")},
		{name: "a missing namespace that the entry creates", manifest: hookDocs(hookJobDoc, hookNSNew, strings.Replace(hookCM, "namespace: mon", "namespace: new", 1)),
			dryErr: map[string]string{"c": `Error from server (NotFound): namespaces "new" not found`},
			lines:  []string{hookDryExcused("ConfigMap new/c")}, copies: []string{"patch-lodry"}},
		{name: "a missing namespace that the entry does not create", manifest: hookDocs(hookJobDoc, strings.Replace(hookCM, "namespace: mon", "namespace: new", 1)),
			dryErr: map[string]string{"c": `Error from server (NotFound): namespaces "new" not found`},
			err:    hookDryError("ConfigMap new/c", "the server dry run failed (kubectl apply exited 1), so ")},
		{name: "a missing namespace that the entry creates next to another error", manifest: hookDocs(hookJobDoc, hookNSNew, strings.Replace(hookCM, "namespace: mon", "namespace: new", 1)),
			dryErr: map[string]string{"c": `Error from server (NotFound): namespaces "new" not found` + "\nError from server (Forbidden): " + hookCanary},
			err:    hookDryError("ConfigMap new/c", "the server dry run failed (kubectl apply exited 1), so ")},
		{name: "a webhook whose Service the entry creates", manifest: hookDocs(hookJobDoc, hookSvc, hookCM),
			dryErr: map[string]string{"c": "Warning: x\n" + hookWebhookErr},
			lines:  []string{hookDryExcused("ConfigMap mon/c")}, copies: []string{"patch-lodry"}},
		{name: "a webhook whose Service the entry does not create", manifest: hookDocs(hookJobDoc, hookCM),
			dryErr: map[string]string{"c": hookWebhookErr},
			err: hookDryError("ConfigMap mon/c", "the server dry run cannot call the webhook v.example.com, and the entry does not create its Service: "+
				"wait until the webhook serves, then run the entry again; ")},
		{name: "a terminating object", manifest: hookDocs(hookJobDoc, hookCM),
			dryErr: map[string]string{"c": "Error from server (Forbidden): unable to create new content in namespace mon because it is being terminated"},
			err:    hookDryError("ConfigMap mon/c", "the object or its namespace is terminating (the server dry run): wait until it is gone, then run the entry again; ")},
		{name: "a field that is immutable, with no force", manifest: hookDocs(hookJobDoc, hookSecret),
			dryErr: map[string]string{"c": hookImmutableErr},
			err: hookDryError("Secret mon/c", "a field is immutable (the server dry run), so only a recreate can change the object: "+
				"run again with --force-recreate, or answer yes at the prompt; ")},
		{name: "a field that is immutable, with force", manifest: hookDocs(hookJobDoc, hookSecret), force: true,
			dryErr: map[string]string{"c": hookImmutableErr},
			lines: []string{"[warn] bootstrap: testcni: Secret mon/c: a field cannot change in place, and the apply recreates the object (--force-recreate): " +
				"lo dry-runs a new copy under a temporary name\n"},
			copies: []string{"patch-lodry", "c-lodry"}},
		{name: "a field that is immutable, with force, and a new copy that the server refuses", manifest: hookDocs(hookJobDoc, strings.TrimSuffix(hookSecret, "data:\n  tls.crt: eA==\n  tls.key: eA==\n")), force: true,
			dryErr: map[string]string{"c": hookImmutableErr},
			err:    hookDryError("Secret mon/c", "the server dry run of a new copy failed (kubectl apply exited 1), so ")},
		{name: "a field that is immutable, with force, in an error of another object", manifest: hookDocs(hookJobDoc, hookSecret), force: true,
			dryErr: map[string]string{"c": strings.Replace(hookImmutableErr, `"c"`, `"other"`, 1)},
			err:    hookDryError("Secret mon/c", "the server dry run failed (kubectl apply exited 1), so ")},
		{name: "a sealed Secret, with no force", manifest: hookDocs(hookJobDoc, hookSealedSecret),
			dryErr: map[string]string{"c": hookSealedErr},
			err: hookDryError("Secret mon/c", "a field is immutable (the server dry run), so only a recreate can change the object: "+
				"run again with --force-recreate, or answer yes at the prompt; ")},
		{name: "a sealed Secret, with force", manifest: hookDocs(hookJobDoc, hookSealedSecret), force: true,
			dryErr: map[string]string{"c": hookSealedErr},
			lines: []string{"[warn] bootstrap: testcni: Secret mon/c: a field cannot change in place, and the apply recreates the object (--force-recreate): " +
				"lo dry-runs a new copy under a temporary name\n"},
			copies: []string{"patch-lodry", "c-lodry"}},
		{name: "a CRD version that the CRD does not serve", manifest: hookDocs(hookJobDoc, hookCRD, strings.Replace(hookThing, "example.com/v1", "example.com/v1beta1", 1)),
			err: hookDryError("Thing mon/one", "the server dry run failed (kubectl apply exited 1), so ")},
		{name: "a CRD version that the CRD serves and does not store", manifest: hookDocs(hookJobDoc, hookCRD, strings.Replace(hookThing, "example.com/v1", "example.com/v1alpha1", 1)),
			lines: []string{hookDryExcused(thingErr)}, copies: []string{"patch-lodry"}},
		{name: "a Secret from Opaque to TLS with no key, with force", manifest: hookDocs(hookJobDoc, strings.TrimSuffix(hookSecret, "data:\n  tls.crt: eA==\n  tls.key: eA==\n")), force: true,
			dryErr: map[string]string{"c": `The Secret "c" is invalid: ` + "\n" + `* type: Invalid value: "kubernetes.io/tls": field is immutable` + "\n* data[tls.crt]: Required value\n* data[tls.key]: Required value"},
			err:    hookDryError("Secret mon/c", "the server dry run failed (kubectl apply exited 1), so ")},
	} {
		for _, applyFails := range []bool{false, true} {
			if tc.err != "" && applyFails {
				continue
			}
			t.Run(fmt.Sprintf("%s (the apply fails: %v)", tc.name, applyFails), func(t *testing.T) {
				e, f, job := hookJob(t, tc.manifest)
				job.Force = tc.force
				h := &hookHandler{api: hookStdAPI(), read: "H\tbatch/v1\tJob\tmon\tpatch\tu-1\t42\thook\n", dryErr: tc.dryErr}
				if applyFails {
					h.applyRC = 1
				}
				f.handler = h.handle
				var errOut bytes.Buffer
				rc := e.applyOne(t.Context(), job, io.Discard, &errOut)
				deleted := slices.Contains(h.calls, "delete "+hookJobPath)
				if tc.err != "" {
					if rc != 1 || deleted || !strings.HasSuffix(errOut.String(), tc.err) {
						t.Errorf("rc = %d, kubectl calls %q, stderr:\n%s\nwant the end %q", rc, h.calls, errOut.String(), tc.err)
					}
				} else {
					wantRC, end := 0, "bootstrap: testcni: Helm hooks: 1 re-created, 0 left out\n"
					if applyFails {
						wantRC, end = 1, hookMissingJob
					}
					if rc != wantRC || !deleted || !strings.HasSuffix(errOut.String(), end) {
						t.Errorf("rc = %d, kubectl calls %q, stderr:\n%s\nwant the end %q", rc, h.calls, errOut.String(), end)
					}
					for _, line := range tc.lines {
						if !strings.Contains(errOut.String(), line) {
							t.Errorf("stderr:\n%s\nwant the line %q", errOut.String(), line)
						}
					}
					// The apply created the Job again, also when it failed.
					if !slices.Contains(h.live(), hookJobPath) {
						t.Errorf("live %q", h.live())
					}
				}
				var tmp []string
				for _, s := range h.stdins["tmp-get"] {
					tmp = append(tmp, stringField(hookField(hookObjects(s)[0], "metadata"), "name"))
				}
				if tc.err == "" && !slices.Equal(tmp, tc.copies) {
					t.Errorf("the reads of the temporary names got %q, want %q", tmp, tc.copies)
				}
				if i := slices.IndexFunc(h.calls, func(c string) bool { return strings.HasPrefix(c, "delete ") }); i >= 0 &&
					slices.ContainsFunc(h.calls[i:], func(c string) bool { return strings.HasSuffix(c, "-dry") || c == "tmp-get" }) {
					t.Errorf("a dry run after a delete: %q", h.calls)
				}
				if strings.Contains(errOut.String(), "CANARY") || h.badCopy {
					t.Errorf("lo printed the kubectl output, or a bad dry run of a new copy:\n%s", errOut.String())
				}
			})
		}
	}
}

// hookTwoCM holds the ConfigMap c (sealed) in the namespaces mon and
// other; hookSealedCMErr is the error of a change of the data of a sealed
// ConfigMap c. kubectl names the object with no namespace.
const (
	hookTwoCM = "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: c\n  namespace: mon\nimmutable: true\ndata:\n  k: new\n" +
		"---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: c\n  namespace: other\nimmutable: true\ndata:\n  k: new\n"
	hookSealedCMErr = "The ConfigMap \"c\" is invalid: data: Forbidden: field is immutable when `immutable` is set"
	// hookRaceErr is the error of an apply before a CRD is ready: the
	// entry applies again.
	hookRaceErr = "error: resource mapping not found for name: \"one\" namespace: \"mon\" from \"STDIN\": no matches for kind \"Thing\" in version \"example.com/v1\"\n" +
		"ensure CRDs are installed first"
)

// The heal of the apply recreates only the objects that the hook path
// gave the verdict replace and whose new copy passed the server dry run:
// the scope is the identity (apiVersion, kind, namespace, name), not the
// kind and the name of the error. The fake goes through the real
// immutable failure of the apply, the delete of replace --force and the
// create. Cases:
//   - mon/c is immutable, other/c is not: replace --force deletes mon/c
//     only, and the entry works.
//   - the server refuses the create after the delete: the entry fails
//     with the line of the failed apply and names the deleted hooks.
//   - the dry run passed (no verdict replace) but the apply is
//     immutable: the heal recreates nothing (the fixed line of kapply),
//     and the entry fails as blocked.
//   - an entry that deletes no hook (no dry run): the heal recreates each
//     object with the kind and the name of the error, as before.
//   - the first apply hits a CRD that is not ready: lo applies again (the
//     retry) with the same scope.
//
// bats: "Helm hooks: the heal recreates only the objects that the dry run
// checked".
func TestHookHealScope(t *testing.T) {
	const created = "Error from server (Forbidden): admission webhook \"deny.example.com\" denied the request: " + hookCanary
	const blocked = "[error] bootstrap: testcni has objects blocked by an immutable/terminating conflict — see above (try: lo up --force-recreate)\n"
	for _, tc := range []struct {
		name      string
		read      string
		dryErr    map[string]string
		createErr string
		replaced  []string
		rc        int
		end       string
		unchecked bool
		race      bool
	}{
		{name: "one of two namespaces", read: hookJobRead, dryErr: map[string]string{"mon/c": hookSealedCMErr},
			replaced: []string{"mon/c"}, end: "bootstrap: testcni: Helm hooks: 1 re-created, 0 left out\n"},
		{name: "a refused create", read: hookJobRead, dryErr: map[string]string{"mon/c": hookSealedCMErr}, createErr: created,
			replaced: []string{"mon/c"}, rc: 1, end: "[error] bootstrap: testcni apply failed (rc=1) — see above\n" + hookMissingJob},
		{name: "no verdict replace", read: hookJobRead,
			rc: 1, end: blocked + hookMissingJob, unchecked: true},
		{name: "no hook to delete", read: "H\tv1\tList\t\t\t\t\t\n",
			replaced: []string{"mon/c", "other/c"}, end: "bootstrap: testcni: Helm hooks: 1 re-created, 0 left out\n"},
		{name: "a race before the heal", read: hookJobRead, dryErr: map[string]string{"mon/c": hookSealedCMErr}, race: true,
			replaced: []string{"mon/c"}, end: "bootstrap: testcni: Helm hooks: 1 re-created, 0 left out\n"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			e, f, job := hookJob(t, hookDocs(hookJobDoc, hookTwoCM))
			job.Force = true
			h := &hookHandler{api: hookStdAPI(), read: tc.read, dryErr: tc.dryErr, createErr: tc.createErr,
				immutable: map[string]string{"mon/c": hookSealedCMErr}, race: tc.race}
			f.handler = h.handle
			var errOut bytes.Buffer
			rc := e.applyOne(t.Context(), job, io.Discard, &errOut)
			if rc != tc.rc || !strings.HasSuffix(errOut.String(), tc.end) {
				t.Errorf("rc = %d, kubectl calls %q, stderr:\n%s\nwant rc %d and the end %q", rc, h.calls, errOut.String(), tc.rc, tc.end)
			}
			// The delete scope: the objects of the stdin of replace --force.
			if !slices.Equal(h.replaced, tc.replaced) {
				t.Errorf("replace --force deleted %q, want %q", h.replaced, tc.replaced)
			}
			if got := strings.Contains(errOut.String(), kapply.UncheckedImmutableText); got != tc.unchecked {
				t.Errorf("the line %q: %v, want %v:\n%s", kapply.UncheckedImmutableText, got, tc.unchecked, errOut.String())
			}
			if n := len(slices.DeleteFunc(slices.Clone(h.calls), func(c string) bool { return c != "apply" })); tc.race && (!h.raced || n < 3) {
				t.Errorf("no apply again after the race: %q", h.calls)
			}
			if strings.Contains(errOut.String(), "CANARY") || h.badCopy {
				t.Errorf("lo printed the kubectl output, or a bad dry run of a new copy:\n%s", errOut.String())
			}
		})
	}
}

// When the dry run of the other objects fails, the dry run of each object
// alone gets the bytes of the object in the apply. The ConfigMap keep ends
// with a block with the indicator |+ and three line breaks before the
// next document. bats: "Helm hooks: the dry run of each other object alone
// gets the bytes of the apply".
func TestHookDryOtherGetsTheBytesOfTheApply(t *testing.T) {
	const keep = "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: keep\n  namespace: mon\ndata:\n  k: |+\n    a\n\n\n"
	e, f, job := hookJob(t, hookDocs(hookJobDoc, keep, hookSvc))
	h := &hookHandler{api: hookStdAPI(), read: hookJobRead, batchErr: "Error from server (Forbidden): " + hookCanary}
	f.handler = h.handle
	var errOut bytes.Buffer
	if rc := e.applyOne(t.Context(), job, io.Discard, &errOut); rc != 1 {
		t.Fatalf("rc = %d\n%s", rc, errOut.String())
	}
	if dry := h.stdins["apply-dry"]; len(dry) != 3 || dry[1] != keep {
		t.Errorf("the dry runs of the other objects got %q, want the second to be %q", dry, keep)
	}
}

// The dry run of the other objects runs once for all of them, and only
// when it fails once for each object: an object that fails alone is named;
// when each object works alone, the entry fails too (lo cannot tell what
// failed). bats: "Helm hooks: the dry run of the other objects runs each
// object alone only when it fails".
func TestHookDryRunEachObjectAlone(t *testing.T) {
	t.Run("the dry run of all of them works", func(t *testing.T) {
		e, f, job := hookJob(t, hookDocs(hookJobDoc, hookCM, hookSvc))
		h := &hookHandler{api: hookStdAPI(), read: "H\tbatch/v1\tJob\tmon\tpatch\tu-1\t42\thook\n"}
		f.handler = h.handle
		if rc := e.applyOne(t.Context(), job, io.Discard, io.Discard); rc != 0 {
			t.Fatalf("rc = %d", rc)
		}
		if n := len(h.stdins["apply-dry"]); n != 1 {
			t.Errorf("%d dry runs of the other objects", n)
		}
	})
	t.Run("each object alone works", func(t *testing.T) {
		e, f, job := hookJob(t, hookDocs(hookJobDoc, hookCM, hookSvc))
		h := &hookHandler{api: hookStdAPI(), read: "H\tbatch/v1\tJob\tmon\tpatch\tu-1\t42\thook\n", batchErr: "Error from server (Forbidden): " + hookCanary}
		f.handler = h.handle
		var errOut bytes.Buffer
		if rc := e.applyOne(t.Context(), job, io.Discard, &errOut); rc != 1 {
			t.Fatalf("rc = %d\n%s", rc, errOut.String())
		}
		var one []string
		for _, s := range h.stdins["apply-dry"][1:] {
			labels, _, _, err := splitObjects(s)
			if err != nil || len(labels) != 1 {
				t.Fatalf("a dry run of one object got %q (%v)", labels, err)
			}
			one = append(one, labels[0])
		}
		if want := []string{"v1 ConfigMap mon/c", "v1 Service mon/hook-svc"}; !slices.Equal(one, want) {
			t.Errorf("the dry runs of one object got %q, want %q", one, want)
		}
		if want := "[error] bootstrap: testcni: the server dry run of the other objects of the entry failed (kubectl apply exited 1), " +
			"and the dry run of each object alone worked, so lo deletes no live copy of a Helm hook and does not apply the entry\n"; errOut.String() != want {
			t.Errorf("stderr:\n%s\nwant %q", errOut.String(), want)
		}
	})
}

// The verdicts of the cases of tests/fixtures/helm-hook-dry-errors.txt,
// with the context of the entry that holds the CRD of Thing (example.com,
// served at v1 and v1alpha1), the Namespace new and the Service mon/hook-svc.
// bats: "Helm hooks: the verdict of each case of the dry run".
func TestDryClassifyCases(t *testing.T) {
	c := newDryContext(hookDocs(hookCRD, hookNSNew, hookSvc, hookCM))
	if want := (dryContext{crds: map[[3]string]bool{{"example.com", "Thing", "v1"}: true, {"example.com", "Thing", "v1alpha1"}: true}, namespaces: map[string]bool{"new": true},
		services: map[[2]string]bool{{"mon", "hook-svc"}: true}}); !maps.Equal(c.crds, want.crds) || !maps.Equal(c.namespaces, want.namespaces) || !maps.Equal(c.services, want.services) {
		t.Fatalf("context %+v, want %+v", c, want)
	}
	cases := hookDryCases(t)
	for _, tc := range cases {
		v, webhook := dryClassify(tc.stderr, c, tc.force)
		got := string(v)
		if v == dryWebhook {
			got += ":" + webhook
		}
		if got != tc.want {
			t.Errorf("force %v, %q: %s, want %s", tc.force, tc.stderr, got, tc.want)
		}
	}
}

// hookDryCase is one case of tests/fixtures/helm-hook-dry-errors.txt.
type hookDryCase struct {
	force        bool
	want, stderr string
}

// hookDryCases reads the cases of the dry run that the Go and the bats
// tests share.
func hookDryCases(t *testing.T) []hookDryCase {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join("..", "..", "tests", "fixtures", "helm-hook-dry-errors.txt"))
	if err != nil {
		t.Fatal(err)
	}
	var cases []hookDryCase
	for line := range strings.SplitSeq(strings.TrimSuffix(string(raw), "\n"), "\n") {
		if strings.HasPrefix(line, "#") {
			continue
		}
		f := strings.SplitN(line, "|", 3)
		if len(f) != 3 || (f[0] != "0" && f[0] != "1") {
			t.Fatalf("a case of another shape: %q", line)
		}
		var stderr string
		if err := yaml.Unmarshal([]byte(`"`+f[2]+`"`), &stderr); err != nil {
			t.Fatalf("%q: %v", line, err)
		}
		cases = append(cases, hookDryCase{force: f[0] == "1", want: f[1], stderr: stderr})
	}
	// The count of the file: a file that lost its cases fails here.
	if len(cases) != 53 {
		t.Fatalf("%d cases of the dry run", len(cases))
	}
	return cases
}

// The expressions of dryClassify are the expressions of the bash twin
// (_BOOTSTRAP_DRY_*_RE), the same text, and the context reads the same
// kinds (bootstrap::_dry_context). A bash expression is single-quoted
// text, and the expression of the heal (_KAPPLY_HEAL_OBJECT_RE of
// utils/kapply.sh, the text of kapply.HealObjectExpr) where it holds
// "${_KAPPLY_HEAL_OBJECT_RE}". The text is the same; the behavior is the
// same too: the cases of helm-hook-dry-errors.txt (a no-break space and a
// vertical tab in a cause) run in both implementations (TestDryClassifyCases
// and its bats twin).
func TestDryExpressionsMatchTheBashTwin(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", ".lok8s", "libs", "bootstrap"))
	if err != nil {
		t.Fatal(err)
	}
	kraw, err := os.ReadFile(filepath.Join("..", "..", ".lok8s", "utils", "kapply.sh"))
	if err != nil {
		t.Fatal(err)
	}
	m := regexp.MustCompile(`(?m)^_KAPPLY_HEAL_OBJECT_RE='([^']*)'$`).FindStringSubmatch(string(kraw))
	if m == nil || m[1] != kapply.HealObjectExpr {
		t.Fatalf("_KAPPLY_HEAL_OBJECT_RE %q, want the text of kapply.HealObjectExpr %q", m, kapply.HealObjectExpr)
	}
	part := regexp.MustCompile(`'([^']*)'|"\$\{_KAPPLY_HEAL_OBJECT_RE\}"`)
	bash := map[string]string{}
	for _, line := range regexp.MustCompile(`(?m)^_BOOTSTRAP_DRY_([A-Z]+)_RE=(.*)$`).FindAllStringSubmatch(string(raw), -1) {
		var text strings.Builder
		rest := line[2]
		for rest != "" {
			loc := part.FindStringSubmatchIndex(rest)
			if loc == nil || loc[0] != 0 {
				t.Fatalf("_BOOTSTRAP_DRY_%s_RE: a part of another shape: %q", line[1], rest)
			}
			if loc[2] >= 0 {
				text.WriteString(rest[loc[2]:loc[3]])
			} else {
				text.WriteString(m[1])
			}
			rest = rest[loc[1]:]
		}
		bash[line[1]] = text.String()
	}
	goRe := map[string]string{
		"CRD": dryCRDRe.String(), "HINT": dryHintRe.String(), "NAMESPACE": dryNamespaceRe.String(), "WEBHOOK": dryWebhookRe.String(),
		"TERMINATING": dryTerminatingRe.String(), "INVALID": dryInvalidRe.String(), "CAUSE": dryCauseRe.String(),
		"IMMUTABLE": dryImmutableRe.String(), "HEADER": dryHeaderRe.String(), "BULLET": dryBulletRe.String(),
	}
	if !maps.Equal(bash, goRe) {
		t.Errorf("bash:\n%q\nGo:\n%q", bash, goRe)
	}
	for _, want := range []string{`select(.g == "apiextensions.k8s.io" and .k == "CustomResourceDefinition")`,
		`select(f("served") == true)`, `select(.g == "" and .k == "Namespace")`, `select(.g == "" and .k == "Service")`} {
		if !strings.Contains(string(raw), want) {
			t.Errorf("bootstrap::_dry_context does not read %s", want)
		}
	}
}

// Under LO_SHOW_SENSITIVE_OUTPUT=1 the [error] line of a dry run that
// failed comes after a [warn] line and the kubectl message.
func TestHookDryRunShowsTheMessageUnderTheOptIn(t *testing.T) {
	t.Setenv("LO_SHOW_SENSITIVE_OUTPUT", "1")
	e, f, job := hookJob(t, strings.Replace(hookJobDoc, "restartPolicy: Never", "restartPolicy: Always", 1))
	h := &hookHandler{api: hookStdAPI(), read: "H\tbatch/v1\tJob\tmon\tpatch\tu-1\t42\thook\n"}
	f.handler = h.handle
	var errOut bytes.Buffer
	if rc := e.applyOne(t.Context(), job, io.Discard, &errOut); rc != 1 {
		t.Fatalf("rc = %d\n%s", rc, errOut.String())
	}
	want := "[warn] bootstrap: testcni: LO_SHOW_SENSITIVE_OUTPUT=1: lo shows the kubectl message of the dry run, which can quote a value of the manifest\n" +
		`The Job "patch-lodry" is invalid: spec.template.spec.restartPolicy: Required value: valid values: "OnFailure", "Never" (` + hookCanary + ")\n" +
		"[error] bootstrap: testcni: Helm hook Job mon/patch: the server dry run of a new copy failed (kubectl apply exited 1), so lo deletes no live copy of a Helm hook and does not apply the entry\n"
	if !strings.HasSuffix(errOut.String(), want) || slices.ContainsFunc(h.calls, func(c string) bool { return strings.HasPrefix(c, "delete ") }) {
		t.Errorf("kubectl calls %q, stderr:\n%s\nwant the end:\n%s", h.calls, errOut.String(), want)
	}
}

// LO_SHOW_SENSITIVE_OUTPUT=1 does not change the verdict of the dry run of
// the other objects of an entry with Helm hooks, or the park decision of
// the scheduler. One fixed input goes through the real hook path
// (applyOne, dryClassify: the dry run of the Secret fails) and the real
// scheduler, with the opt-in on and off. The kubectl message goes to the
// stderr of the run (Job.Live), and the scheduler parks an entry on its
// own output. A terminating object and a failed dry run whose message
// names an immutable field do not park; the [error] line of a field that
// is immutable (no force) parks, as the prompt of the line says. bats:
// "Helm hooks: LO_SHOW_SENSITIVE_OUTPUT=1 does not change the verdict or
// the park".
func TestHookDryRunOptInKeepsThePark(t *testing.T) {
	const head = "[error] bootstrap: testcni: Secret mon/c: "
	for _, tc := range []struct {
		name, line, msg string
		park            bool
	}{
		{"terminating", head + "the object or its namespace is terminating (the server dry run): wait until it is gone, then run the entry again; " + dryNoDelete,
			"Error from server (Forbidden): unable to create new content in namespace mon because it is being terminated", false},
		{"failed", head + "the server dry run failed (kubectl apply exited 1), so " + dryNoDelete,
			`The Secret "c" is invalid: ` + "\n" + `* type: Invalid value: "kubernetes.io/tls": field is immutable` + "\n* data[tls.crt]: Required value", false},
		{"immutable", head + "a field is immutable (the server dry run), so only a recreate can change the object: run again with --force-recreate, or answer yes at the prompt; " + dryNoDelete,
			hookImmutableErr, true},
	} {
		for _, optIn := range []bool{false, true} {
			t.Run(fmt.Sprintf("%s (opt-in: %v)", tc.name, optIn), func(t *testing.T) {
				he, f, hjob := hookJob(t, hookDocs(hookJobDoc, hookSecret))
				setDebug(t, false)
				if optIn {
					t.Setenv(kapply.ShowSensitiveEnv, "1")
				} else {
					t.Setenv(kapply.ShowSensitiveEnv, "")
				}
				h := &hookHandler{api: hookStdAPI(), read: hookJobRead, dryErr: map[string]string{"c": tc.msg}}
				f.handler = h.handle
				e, _, spec, kc, _ := schedEngine(t, "a")
				e.ApplyOne = func(ctx context.Context, job Job, stdout, stderr io.Writer) int {
					j := hjob
					j.Private, j.Live, j.Force, j.NonInteractive = job.Private, job.Live, job.Force, job.NonInteractive
					return he.applyOne(ctx, j, stdout, stderr)
				}
				if err := e.Apply(t.Context(), "test.lok8s.dev", spec, kc); err == nil {
					t.Fatal("the entry did not fail")
				}
				out := outputOf(e)
				if !strings.Contains(out, tc.line) {
					t.Errorf("no verdict line %q:\n%s", tc.line, out)
				}
				if parked := strings.Contains(out, "will confirm at the end"); parked != tc.park {
					t.Errorf("parked = %v, want %v:\n%s", parked, tc.park, out)
				}
				if shown := strings.Contains(out, tc.msg); shown != optIn {
					t.Errorf("the message shown = %v, want %v:\n%s", shown, optIn, out)
				}
				if slices.ContainsFunc(h.calls, func(c string) bool { return strings.HasPrefix(c, "delete ") }) {
					t.Errorf("a delete: %q", h.calls)
				}
			})
		}
	}
}

// The temporary name of the dry run of a new copy has the length of the
// name: its end becomes -lodry (a - or . before it becomes x); a name of
// at most 6 characters gets -lodry after it; a name that would not change
// ends with x. bats: "Helm hooks: the temporary name of the dry run …".
func TestHookDryName(t *testing.T) {
	for name, want := range map[string]string{
		"patch": "patch-lodry", "abcdef": "abcdef-lodry", "abcdefg": "a-lodry", "cilium-sa": "cil-lodry",
		"ab-cdefgh": "abx-lodry", "a.bcdefg": "ax-lodry", "x-lodry": "x-lodrx", "-lodry": "-lodry-lodry",
		strings.Repeat("x", 63): strings.Repeat("x", 57) + "-lodry",
	} {
		if got := hookDryName(name); got != want || (len(name) > 6 && len(got) != len(name)) {
			t.Errorf("hookDryName(%q) = %q, want %q", name, got, want)
		}
	}
}

// dryCopyDoc changes only metadata.name (to the temporary name, in double
// quotes): each value keeps its text and its style (an octal 0755 and a
// YAML 1.1 bool yes stay as they are), a comment stays, a last value in a
// block with |+ keeps its final line breaks. It refuses a name that it
// cannot change alone: an alias, an anchor, a tag (also on a flow map), a
// merge key, a key two times, a block, a name that is not an ASCII string,
// a document that is not one object. The cases are those of
// tests/fixtures/helm-hook-copy-docs.yaml. bats: "Helm hooks: the dry run
// of a new copy keeps the YAML …" (the same file).
func TestDryCopyDoc(t *testing.T) {
	for _, tc := range hookCopyDocs(t) {
		obj, tmp, ok := dryCopyDoc(tc.Doc)
		if ok != (tc.Copy != "") || obj != tc.Copy || (ok && tmp != tc.Tmp) {
			t.Errorf("dryCopyDoc(%q) = %q, %q, %v, want %q, %q", tc.Doc, obj, tmp, ok, tc.Copy, tc.Tmp)
		}
	}
}

// hookCopyDoc is one case of tests/fixtures/helm-hook-copy-docs.yaml: the
// document, its copy ("" when lo refuses it) and the temporary name.
type hookCopyDoc struct {
	Doc  string `yaml:"doc"`
	Copy string `yaml:"copy"`
	Tmp  string `yaml:"tmp"`
}

// hookCopyDocs reads the cases of the dry run of a new copy that the Go
// and the bats tests share.
func hookCopyDocs(t *testing.T) []hookCopyDoc {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join("..", "..", "tests", "fixtures", "helm-hook-copy-docs.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	var cases []hookCopyDoc
	if err := yaml.Unmarshal(raw, &cases); err != nil {
		t.Fatal(err)
	}
	// The count of the file: a file that lost its cases fails here.
	if len(cases) != 25 {
		t.Fatalf("%d cases of the copy", len(cases))
	}
	return cases
}

// hookCopyCase is the case of hookCopyDocs whose temporary name is tmp.
func hookCopyCase(t *testing.T, tmp string) hookCopyDoc {
	t.Helper()
	for _, c := range hookCopyDocs(t) {
		if c.Tmp == tmp {
			return c
		}
	}
	t.Fatalf("no case %s", tmp)
	return hookCopyDoc{}
}

// The dry run of a new copy gets the bytes of the apply: the hook
// ConfigMap keep of the fixture ends with a block with the indicator |+
// and three line breaks before the next document. The copy of the dry run
// is the copy of the fixture, and it equals the document of the apply
// byte for byte, apart from the name. The read of the live copies gets the
// document too. bats: "Helm hooks: the dry run of a new copy gets the
// bytes of the apply".
func TestHookDryCopyGetsTheBytesOfTheApply(t *testing.T) {
	keep := hookCopyCase(t, "keep-lodry")
	e, f, job := hookJob(t, hookDocs(keep.Doc, hookCM))
	h := &hookHandler{api: hookStdAPI(), read: "H\tv1\tConfigMap\tmon\tkeep\tu-5\t3\thook\n"}
	f.handler = h.handle
	var errOut bytes.Buffer
	if rc := e.applyOne(t.Context(), job, io.Discard, &errOut); rc != 0 {
		t.Fatalf("rc = %d, kubectl calls %q, stderr:\n%s", rc, h.calls, errOut.String())
	}
	if got := h.stdins["copy-dry"]; !slices.Equal(got, []string{keep.Copy}) {
		t.Errorf("the dry run of the new copy got %q, want %q", got, keep.Copy)
	}
	if got := h.stdins["get"]; !slices.Equal(got, []string{keep.Doc}) {
		t.Errorf("the read of the live copies got %q, want %q", got, keep.Doc)
	}
	if strings.Replace(keep.Copy, `"keep-lodry"`, "keep", 1) != keep.Doc {
		t.Errorf("the copy of the fixture is not the document apart from the name")
	}
	if got := h.stdins["apply"]; len(got) != 1 || !strings.Contains(got[0], keep.Doc+"---\n") {
		t.Errorf("the apply got %q, want the bytes %q before the next document", got, keep.Doc)
	}
}

// A key two times in a map: the last pair wins, in the plan as in the
// bash twin (yq, then jq) and kubectl: the hook value pre-install after
// test makes a hook that lo creates again, and the name patch after old
// names it. bats: "Helm hooks: a key two times …".
func TestPlanHooksKeyTwoTimes(t *testing.T) {
	t.Setenv("DEBUG", "")
	manifest := strings.Replace(hookJobDoc, "  name: patch\n", "  name: old\n  name: patch\n", 1)
	manifest = strings.Replace(manifest, "    helm.sh/hook: pre-install\n", "    helm.sh/hook: test\n    helm.sh/hook: pre-install\n", 1)
	p, ok := planHooks(io.Discard, "mon", manifest)
	if !ok || !slices.Equal(p.recreate, []string{"batch/v1 Job mon/patch"}) || len(p.leftOut) != 0 {
		t.Errorf("plan %+v (%v)", p, ok)
	}
}

// A lost answer of a delete (EOF after the server deleted the copy): the
// entry fails and names the copy as one that can be gone. The fake deleted
// it: a new run finds no live copy, deletes nothing, and the apply creates
// the copy again.
func TestApplyOneLostDeleteAnswerAndARunAgain(t *testing.T) {
	e, f, job := hookJob(t, hookFixture)
	h := &hookHandler{api: hookStdAPI(), read: hookRead, lost: map[string]bool{hookJobPath: true}}
	f.handler = h.handle
	var errOut bytes.Buffer
	if rc := e.applyOne(t.Context(), job, io.Discard, &errOut); rc != 1 {
		t.Fatalf("rc = %d\n%s", rc, errOut.String())
	}
	if want := hookDelJob + "[error] bootstrap: testcni: lo cannot delete the live copies of the Helm hooks (kubectl delete exited 1), so it does not apply the entry\n" + hookMaybeJob; !strings.HasSuffix(errOut.String(), want) {
		t.Errorf("stderr:\n%s\nwant the end:\n%s", errOut.String(), want)
	}
	if !slices.Equal(h.live(), []string{hookSAPath}) {
		t.Errorf("live %q", h.live())
	}
	h.lost, h.calls = nil, nil
	errOut.Reset()
	if rc := e.applyOne(t.Context(), job, io.Discard, &errOut); rc != 0 {
		t.Fatalf("the run again: rc = %d\n%s", rc, errOut.String())
	}
	if want := []string{"read", "api /apis/batch/v1", "api /api/v1", "get", "apply"}; !slices.Equal(h.calls, want) {
		t.Errorf("the run again: kubectl calls = %q, want %q", h.calls, want)
	}
	if !slices.Equal(h.live(), []string{hookJobPath, hookSAPath}) {
		t.Errorf("the run again: live %q", h.live())
	}
}

// syncBuffer is a buffer that the jobs of the scheduler and the test
// share.
type syncBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (s *syncBuffer) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.Write(p)
}

func (s *syncBuffer) String() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.String()
}

// A cancel of the run after a delete, through the scheduler: the run
// returns on the cancel and drops the buffer of the entry, but the line of
// the delete is on the stderr of the run when Apply returns, and the line
// of the copy that can be gone follows when the entry ends. bats: "Helm
// hooks: a cancel of the scheduler after a delete …".
func TestApplyCancelKeepsTheLineOfTheDelete(t *testing.T) {
	t.Setenv("DEBUG", "")
	e, f, _, _, p := testEngine(t)
	writeStackAddon(t, p)
	spec := writeClusterSpec(t, p, "testcni")
	kc := writeKubeconfig(t, p)
	f.manifest = hookFixture
	var errOut syncBuffer
	e.Stderr = &errOut
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	h := &hookHandler{api: hookStdAPI(), read: hookRead, on: func(call string) {
		if call == "delete "+hookJobPath {
			cancel()
		}
	}}
	f.handler = h.handle
	if err := e.Apply(ctx, "test.lok8s.dev", spec, kc); !errors.Is(err, context.Canceled) {
		t.Fatalf("Apply = %v, want context.Canceled", err)
	}
	if !strings.Contains(errOut.String(), hookDelJob) {
		t.Errorf("stderr of the run:\n%s\nwant the line %q", errOut.String(), hookDelJob)
	}
	if strings.Contains(errOut.String(), "the live object is not a Helm hook") {
		t.Errorf("the scheduler printed the buffer of the entry after the cancel:\n%s", errOut.String())
	}
	deadline := time.Now().Add(5 * time.Second)
	for !strings.Contains(errOut.String(), hookMaybeJob) && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if !strings.HasSuffix(errOut.String(), hookDelJob+hookMaybeJob) {
		t.Errorf("stderr of the run:\n%s\nwant the end %q", errOut.String(), hookDelJob+hookMaybeJob)
	}
	if slices.Contains(h.calls, "wait") || slices.Contains(h.calls, "apply") {
		t.Errorf("kubectl calls = %q", h.calls)
	}
}
