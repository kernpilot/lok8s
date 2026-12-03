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
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"text/template"

	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/ui"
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
func TestHookObjectsOfTheFixture(t *testing.T) {
	got, ok := hookObjects(hookFixture)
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
	if !slices.Equal(got, want) {
		t.Errorf("hooks:\n%+v\nwant:\n%+v", got, want)
	}
}

// An event of an install or an upgrade wins next to other events; only
// the events of a test, a delete or a rollback leave a hook out; each
// event is trimmed and in lower case. A kind that lo never deletes keeps a
// hook of an install or an upgrade. bats: "Helm hooks: an event of an
// install or an upgrade wins next to other events, and only test, delete
// and rollback events leave a hook out", and "a hook of a kind that lo
// never deletes is kept, only with an event of an install or an upgrade".
func TestClassifyHook(t *testing.T) {
	for _, tc := range []struct {
		value string
		want  hookClass
	}{
		{"pre-install", hookRun}, {"post-install", hookRun}, {"pre-upgrade", hookRun}, {"post-upgrade", hookRun},
		{"test,pre-upgrade", hookRun}, {"crd-install,post-install", hookRun},
		{"test", hookSkip}, {"test-success", hookSkip}, {"test-failure", hookSkip},
		{"pre-delete", hookSkip}, {"post-delete", hookSkip}, {"pre-rollback", hookSkip}, {"post-rollback", hookSkip},
		{"test,pre-delete,post-rollback", hookSkip}, {"  PRE-DELETE\t", hookSkip}, {"pre-install, Pre-Upgrade", hookRun},
		{"test,crd-install", hookUnknown}, {"crd-install", hookUnknown}, {",", hookUnknown},
		{"pre-install-x", hookUnknown}, {"", hookUnknown},
	} {
		if got := classifyHook(tc.value, "Job"); got != tc.want {
			t.Errorf("classifyHook(%q) = %s, want %s", tc.value, got, tc.want)
		}
	}
	for kind := range hookKeptKinds {
		if got := classifyHook("post-upgrade", kind); got != hookKept {
			t.Errorf("%s with post-upgrade is %s, not kept", kind, got)
		}
		if got := classifyHook("test", kind); got != hookSkip {
			t.Errorf("%s with test is %s, not skip", kind, got)
		}
	}
	if len(hookKeptKinds) != 4 {
		t.Errorf("the kinds that lo never deletes: %v", hookKeptKinds)
	}
}

// The name of a hook is escaped, and a value that is not a string is no
// hook. A map key that is not a string does not hide the annotation.
// bats: "Helm hooks: the name of a hook is escaped".
func TestHookObjectsEscapeAndValueTypes(t *testing.T) {
	got, ok := hookObjects("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: \"a\\eb\\\\c\"\n  annotations:\n    helm.sh/hook: test\n")
	if !ok || len(got) != 1 || got[0].object != `ConfigMap a\x1bb\\c` {
		t.Errorf("hooks: %+v", got)
	}
	got, ok = hookObjects("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: n\n  annotations:\n    helm.sh/hook: [test]\n")
	if !ok || len(got) != 0 {
		t.Errorf("a list value is a hook: %+v", got)
	}
	got, ok = hookObjects("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: n\n  annotations:\n    1: x\n    helm.sh/hook: test\n")
	if !ok || len(got) != 1 || got[0].class != hookSkip {
		t.Errorf("a key that is not a string hides the hook: %+v", got)
	}
	if _, ok := hookObjects("a: [\n"); ok {
		t.Error("a manifest that does not parse reads as ok")
	}
}

// A manifest with no hook gets no line, and the plan keeps the render as
// it is (the same string). A manifest that does not parse gets a [debug]
// line only. bats: "Helm hooks: a manifest with no hook gets no line, and
// the plan keeps it byte for byte", and "a manifest that does not parse is
// no failure, and gets a debug line only".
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
}

// The plan leaves out the hooks of a test, a delete or a rollback, and
// names each hook. bats: "Helm hooks: the plan leaves out the hooks of a
// test, a delete or a rollback, and names each hook".
func TestPlanHooksOfTheFixture(t *testing.T) {
	t.Setenv("DEBUG", "1")
	var errOut bytes.Buffer
	p, ok := planHooks(&errOut, "mon", hookFixture)
	if !ok {
		t.Fatalf("plan failed:\n%s", errOut.String())
	}
	if !slices.Equal(p.recreate, []string{"batch/v1 Job mon/patch", "v1 ServiceAccount mon/patch-sa"}) ||
		!slices.Equal(p.leftOut, []string{"v1 Pod mon/test-conn", "batch/v1 Job mon/cleanup"}) {
		t.Errorf("recreate %q, left out %q", p.recreate, p.leftOut)
	}
	labels, _, _, err := splitObjects(p.manifest)
	if err != nil {
		t.Fatal(err)
	}
	if want := []string{"v1 ConfigMap mon/plain", "batch/v1 Job mon/patch", "v1 ConfigMap mon/old",
		"apiextensions.k8s.io/v1 CustomResourceDefinition things.example.com", "v1 ServiceAccount mon/patch-sa",
		"v1 ConfigMap mon/empty", "v1 ConfigMap mon/number"}; !slices.Equal(labels, want) {
		t.Errorf("the manifest holds %q", labels)
	}
	want := `[debug] bootstrap: mon: Helm hook Job mon/patch: lo creates it again at each apply
[debug] bootstrap: mon: Helm hook Pod mon/test-conn: left out (lo does not run test, delete and rollback hooks)
[debug] bootstrap: mon: Helm hook Job mon/cleanup: left out (lo does not run test, delete and rollback hooks)
[warn] bootstrap: mon: Helm hook ConfigMap mon/old: lo does not know its event, so it applies the object as an object without a hook
[warn] bootstrap: mon: Helm hook CustomResourceDefinition things.example.com: lo never deletes an object of this kind, so it applies the object in place
[debug] bootstrap: mon: Helm hook ServiceAccount mon/patch-sa: lo creates it again at each apply
[warn] bootstrap: mon: Helm hook ConfigMap mon/empty: lo does not know its event, so it applies the object as an object without a hook
`
	if errOut.String() != want {
		t.Errorf("stderr:\n%s\nwant:\n%s", errOut.String(), want)
	}
	if got := hookCountsText("mon", p); got != "bootstrap: mon: Helm hooks: 2 re-created, 2 left out" {
		t.Errorf("the counts line: %q", got)
	}
}

// hookCanary is a value in the live objects of the template fixtures. The
// read must never carry it: it gets names and a mark, never a value.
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
	job := `{"apiVersion":"batch/v1","kind":"Job","metadata":{"name":"patch","namespace":"mon",
	 "annotations":{"helm.sh/hook":"pre-install,pre-upgrade","note":"` + hookCanary + `"}},"spec":{"x":"` + hookCanary + `"}}`
	sa := `{"apiVersion":"v1","kind":"ServiceAccount","metadata":{"name":"patch-sa","namespace":"mon","annotations":{"other":"` + hookCanary + `"}}}`
	cr := `{"apiVersion":"rbac.authorization.k8s.io/v1","kind":"ClusterRole","metadata":{"name":"patch","annotations":{"helm.sh/hook":""}}}`
	bare := `{"apiVersion":"v1","kind":"ConfigMap","metadata":{"name":"bare","namespace":"mon"},"data":{"k":"` + hookCanary + `"}}`
	for _, tc := range []struct {
		name, object, want string
		copies             []hookCopy
	}{
		{"a List", `{"apiVersion":"v1","kind":"List","metadata":{"resourceVersion":""},"items":[` + job + `,` + sa + `,` + cr + `,` + bare + `]}`,
			"H\tbatch/v1\tJob\tmon\tpatch\thook\n" +
				"H\tv1\tServiceAccount\tmon\tpatch-sa\t\n" +
				"H\trbac.authorization.k8s.io/v1\tClusterRole\t\tpatch\thook\n" +
				"H\tv1\tConfigMap\tmon\tbare\t\n",
			[]hookCopy{
				{"batch/v1", "Job", "mon", "patch", true},
				{"v1", "ServiceAccount", "mon", "patch-sa", false},
				{"rbac.authorization.k8s.io/v1", "ClusterRole", "", "patch", true},
				{"v1", "ConfigMap", "mon", "bare", false},
			}},
		{"an empty List", `{"apiVersion":"v1","kind":"List","metadata":{"resourceVersion":""},"items":[]}`,
			"H\tv1\tList\t\t\t\n", nil},
		{"one object", job, "H\tbatch/v1\tJob\tmon\tpatch\thook\n", []hookCopy{{"batch/v1", "Job", "mon", "patch", true}}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			got := evalHookTemplate(t, tc.object)
			if got != tc.want {
				t.Fatalf("output:\n%q\nwant:\n%q", got, tc.want)
			}
			if strings.Contains(got, hookCanary) {
				t.Fatal("the read carries a value of the object")
			}
			if copies := parseHookCopies(got); !slices.Equal(copies, tc.copies) {
				t.Errorf("parsed %+v, want %+v", copies, tc.copies)
			}
		})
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

// The delete gets one JSON document for each live copy, separated by
// "---" lines; a cluster-scoped copy has no namespace. bats: "Helm hooks:
// the delete gets one document for each live copy, and a cluster-scoped
// copy has no namespace".
func TestHookDeleteManifest(t *testing.T) {
	got := hookDeleteManifest([]hookCopy{
		{"batch/v1", "Job", "mon", "patch", true},
		{"v1", "ServiceAccount", "mon", "patch-sa", true},
		{"rbac.authorization.k8s.io/v1", "ClusterRole", "", "patch", true},
	})
	want := `{"apiVersion":"batch/v1","kind":"Job","metadata":{"name":"patch","namespace":"mon"}}
---
{"apiVersion":"v1","kind":"ServiceAccount","metadata":{"name":"patch-sa","namespace":"mon"}}
---
{"apiVersion":"rbac.authorization.k8s.io/v1","kind":"ClusterRole","metadata":{"name":"patch"}}
`
	if got != want {
		t.Errorf("delete stdin:\n%s\nwant:\n%s", got, want)
	}
}

// hookHandler answers kubectl for the engine tests: the read of the live
// copies prints read (with readErr on stderr it exits 1), the delete exits
// deleteRC, the read of the field managers finds no live object, and the
// apply and the diff work. calls gets each verb ("read" for the read of
// the field managers), stdins the stdin of each verb, envs the Env of the
// read of the live copies and of the delete.
type hookHandler struct {
	read, readErr string
	deleteRC      int
	calls         []string
	stdins        map[string][]string
	envs          [][]string
}

func (h *hookHandler) handle(c execx.Cmd) error {
	verb := ""
	if len(c.Args) > 2 {
		verb = c.Args[2]
	}
	if isFieldManagerRead(c) {
		verb = "read"
	}
	h.calls = append(h.calls, verb)
	if c.Stdin != nil {
		raw, _ := io.ReadAll(c.Stdin)
		if h.stdins == nil {
			h.stdins = map[string][]string{}
		}
		h.stdins[verb] = append(h.stdins[verb], string(raw))
	}
	switch verb {
	case "get":
		h.envs = append(h.envs, c.Env)
		fmt.Fprint(c.Stdout, h.read)
		if h.readErr != "" {
			fmt.Fprintln(c.Stderr, h.readErr)
			return &rcError{1}
		}
	case "delete":
		h.envs = append(h.envs, c.Env)
		fmt.Fprintln(c.Stdout, `job.batch "patch" deleted`)
		if h.deleteRC != 0 {
			return &rcError{h.deleteRC}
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
// the same name is not, and the List line has no name.
const hookRead = "H\tbatch/v1\tJob\tmon\tpatch\thook\nH\tv1\tServiceAccount\tmon\tpatch-sa\t\nH\tv1\tList\t\t\t\n"

// A real run reads the live copies of the hooks that it creates again,
// deletes each copy with the annotation, then checks the field managers
// and applies the render without the hooks that it leaves out. The read
// and the delete run with the kubectl user defaults off. bats: "Helm
// hooks: lo deletes each live copy with the annotation, and names a live
// object without it".
func TestApplyOneCreatesTheHelmHooksAgain(t *testing.T) {
	e, f, job := hookJob(t, hookFixture)
	h := &hookHandler{read: hookRead}
	f.handler = h.handle
	var errOut bytes.Buffer
	if rc := e.applyOne(t.Context(), job, io.Discard, &errOut); rc != 0 {
		t.Fatalf("rc = %d\n%s", rc, errOut.String())
	}
	if !slices.Equal(h.calls, []string{"get", "delete", "read", "apply"}) {
		t.Fatalf("kubectl calls = %v, want the read of the live copies, the delete, the read of the field managers, the apply", h.calls)
	}
	assertKubeRCOff(t, h.envs)
	getLabels, _, _, err := splitObjects(h.stdins["get"][0])
	if err != nil || !slices.Equal(getLabels, []string{"batch/v1 Job mon/patch", "v1 ServiceAccount mon/patch-sa"}) {
		t.Errorf("the read got %q (%v)", getLabels, err)
	}
	if want := `{"apiVersion":"batch/v1","kind":"Job","metadata":{"name":"patch","namespace":"mon"}}` + "\n"; h.stdins["delete"][0] != want {
		t.Errorf("the delete got %q, want %q", h.stdins["delete"][0], want)
	}
	applied, _, _, err := splitObjects(h.stdins["apply"][0])
	if err != nil || slices.Contains(applied, "v1 Pod mon/test-conn") || slices.Contains(applied, "batch/v1 Job mon/cleanup") ||
		!slices.Contains(applied, "batch/v1 Job mon/patch") || !slices.Contains(applied, "v1 ConfigMap mon/plain") ||
		len(applied) != 7 {
		t.Errorf("the apply got %q (%v)", applied, err)
	}
	if h.stdins["read"][0] != h.stdins["apply"][0] {
		t.Error("the read of the field managers and the apply got two manifests")
	}
	want := `[warn] bootstrap: testcni: Helm hook ConfigMap mon/old: lo does not know its event, so it applies the object as an object without a hook
[warn] bootstrap: testcni: Helm hook CustomResourceDefinition things.example.com: lo never deletes an object of this kind, so it applies the object in place
[warn] bootstrap: testcni: Helm hook ConfigMap mon/empty: lo does not know its event, so it applies the object as an object without a hook
bootstrap: testcni: Helm hooks: 2 re-created, 2 left out
[warn] bootstrap: testcni: ServiceAccount mon/patch-sa: the live object is not a Helm hook, so lo does not delete it before the apply
`
	if errOut.String() != want {
		t.Errorf("stderr:\n%s\nwant:\n%s", errOut.String(), want)
	}
}

// An entry with no hook runs as before: no read of live copies, no delete,
// no line, and the read of the field managers and the apply get the
// render.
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

// A read of the live copies that fails, or a delete that fails, stops the
// entry before its apply, and lo does not print the kubectl message. A
// read that fails only for a missing CRD loses nothing. No live copy: no
// delete. bats: the "a read that fails", "a read that fails only for a
// missing CRD", "a delete that fails" and "no live copy" cases.
func TestApplyOneHelmHookFailures(t *testing.T) {
	for _, tc := range []struct {
		name      string
		h         hookHandler
		rc        int
		calls     []string
		stderrHas string
	}{
		{"the read fails", hookHandler{readErr: "Error from server (Forbidden): jobs is forbidden: CANARY-HOOK-READ"}, 1,
			[]string{"get"}, "[error] bootstrap: testcni: lo cannot read the live copies of the Helm hooks (kubectl get exited 1), so it does not apply the entry\n"},
		{"the delete fails", hookHandler{read: hookRead, deleteRC: 1}, 1,
			[]string{"get", "delete"}, "[error] bootstrap: testcni: lo cannot delete the live copies of the Helm hooks (kubectl delete exited 1), so it does not apply the entry\n"},
		{"a missing CRD only", hookHandler{read: hookRead, readErr: `error: resource mapping not found for name: "x" namespace: "": no matches for kind "Thing"`}, 0,
			[]string{"get", "delete", "read", "apply"}, ""},
		{"no live copy", hookHandler{read: "H\tv1\tList\t\t\t\n"}, 0,
			[]string{"get", "read", "apply"}, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			e, f, job := hookJob(t, hookFixture)
			h := tc.h
			f.handler = h.handle
			var errOut bytes.Buffer
			if rc := e.applyOne(t.Context(), job, io.Discard, &errOut); rc != tc.rc {
				t.Fatalf("rc = %d, want %d\n%s", rc, tc.rc, errOut.String())
			}
			if !slices.Equal(h.calls, tc.calls) {
				t.Errorf("kubectl calls = %v, want %v", h.calls, tc.calls)
			}
			if !strings.Contains(errOut.String(), tc.stderrHas) {
				t.Errorf("stderr:\n%s\nwant %q", errOut.String(), tc.stderrHas)
			}
			for _, leak := range []string{"CANARY-HOOK-READ", "deleted", "Thing"} {
				if strings.Contains(errOut.String(), leak) {
					t.Errorf("lo printed the kubectl output %q:\n%s", leak, errOut.String())
				}
			}
		})
	}
}

// A cancel during the read of the live copies stops the entry with no line
// of its own: the run reports the cancel.
func TestRecreateHooksCancelledRead(t *testing.T) {
	e, f, job := hookJob(t, hookFixture)
	ctx, cancel := context.WithCancel(t.Context())
	f.handler = func(c execx.Cmd) error {
		cancel()
		return errors.New("signal: killed")
	}
	p, _ := planHooks(io.Discard, job.Name, hookFixture)
	var errOut bytes.Buffer
	if e.recreateHooks(ctx, &errOut, job.Name, job.Kubeconfig, hookFixture, p) {
		t.Fatal("a cancelled read went on")
	}
	if errOut.Len() != 0 {
		t.Errorf("stderr:\n%s", errOut.String())
	}
}

// An entry with only hooks that lo leaves out has nothing to apply: no
// read and no apply.
func TestApplyOneOnlyHooksThatLoLeavesOut(t *testing.T) {
	e, f, job := hookJob(t, "apiVersion: v1\nkind: Pod\nmetadata:\n  name: test-conn\n  annotations:\n    helm.sh/hook: test\n")
	h := &hookHandler{}
	f.handler = h.handle
	var errOut bytes.Buffer
	if rc := e.applyOne(t.Context(), job, io.Discard, &errOut); rc != 0 {
		t.Fatalf("rc = %d\n%s", rc, errOut.String())
	}
	if len(h.calls) != 0 {
		t.Errorf("kubectl calls = %v, want none", h.calls)
	}
	if want := "bootstrap: testcni: Helm hooks: 0 re-created, 1 left out\n"; errOut.String() != want {
		t.Errorf("stderr:\n%s\nwant %q", errOut.String(), want)
	}
}

// A dry run reads and deletes nothing: it diffs the render without the
// hooks that the real run creates again or leaves out, and counts them on
// the line of the entry. The hooks alone do not make the entry differ.
func TestDryRunLeavesTheHelmHooksOutOfTheDiff(t *testing.T) {
	t.Setenv("DEBUG", "")
	e, f, spec, kc := dryEngine(t, "testcni")
	f.manifest = hookFixture
	h := &hookHandler{}
	f.handler = h.handle
	if err := e.Apply(t.Context(), "test.lok8s.dev", spec, kc); err != nil {
		t.Fatalf("err = %v\n%s", err, stderrOf(e))
	}
	if !slices.Equal(h.calls, []string{"read", "diff"}) {
		t.Errorf("kubectl calls = %v, want the read of the field managers and the diff", h.calls)
	}
	diffed, _, _, err := splitObjects(h.stdins["diff"][0])
	want := []string{"v1 ConfigMap mon/plain", "v1 ConfigMap mon/old", "apiextensions.k8s.io/v1 CustomResourceDefinition things.example.com",
		"v1 ConfigMap mon/empty", "v1 ConfigMap mon/number"}
	if err != nil || !slices.Equal(diffed, want) {
		t.Errorf("the diff got %q (%v), want %q", diffed, err, want)
	}
	if line := "bootstrap dry-run: testcni: unchanged (Helm hooks: 2 re-created, 2 left out)\n"; !strings.Contains(stdoutOf(e), line) {
		t.Errorf("stdout:\n%s\nwant %q", stdoutOf(e), line)
	}
	if strings.Contains(stderrOf(e), "Helm hooks: 2 re-created") {
		t.Errorf("the dry run printed the line of the real run:\n%s", stderrOf(e))
	}
}

// The mark of the counts, after the client-side marks and before the
// non-repeatable one. A result with no hook has no mark.
func TestDryResultRendersTheHelmHookCounts(t *testing.T) {
	r := dryResult{status: dryDiffers, clientSide: 1, hooksRecreated: 3, hooksLeftOut: 0, nonRepeatable: true}
	if got := r.render(ui.Style{}); got != "differs (client-side owned: 1) (Helm hooks: 3 re-created, 0 left out) (non-repeatable)" {
		t.Errorf("render = %q", got)
	}
	if got := (dryResult{status: dryUnchanged}).render(ui.Style{}); got != "unchanged" {
		t.Errorf("render with no hook = %q", got)
	}
}
