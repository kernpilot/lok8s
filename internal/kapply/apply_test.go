package kapply

// apply_test.go — the Go port of tests/unit/kapply_test.bats (apply/heal
// half): server-side apply with bounded, opt-in self-healing for the two
// states a plain apply can't reconcile. HERMETIC: every kubectl runs
// through the fake runner — no live cluster is ever touched.

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/kernpilot/lok8s/internal/clock"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/yqsem"
)

// rcError carries a fake subprocess exit code (exitCode() reads it via the
// ExitCode() interface, like a real *exec.ExitError).
type rcError struct{ code int }

func (e *rcError) Error() string { return fmt.Sprintf("exit status %d", e.code) }
func (e *rcError) ExitCode() int { return e.code }

// fakeKubectl mirrors the bats kubectl stub: log every call; drive `apply`
// via applyOut (stdout), applyErr (stderr) and applyRC, and `get` via
// getOut; replace/patch just succeed.
type fakeKubectl struct {
	calls    []string
	envs     [][]string // the Env of each call, in call order
	stdins   []string   // the stdin of each call, in call order
	applyOut string
	applyErr string
	applyRC  int
	getOut   string
}

func (f *fakeKubectl) Run(ctx context.Context, c execx.Cmd) error {
	line := c.Name + " " + strings.Join(c.Args, " ")
	f.calls = append(f.calls, line)
	f.envs = append(f.envs, c.Env)
	in := ""
	if c.Stdin != nil {
		b, _ := io.ReadAll(c.Stdin)
		in = string(b)
	}
	f.stdins = append(f.stdins, in)
	args := verbArgs(c.Args)
	if len(args) == 0 {
		return nil
	}
	switch args[0] {
	case "apply":
		if f.applyOut != "" && c.Stdout != nil {
			fmt.Fprintln(c.Stdout, f.applyOut)
		}
		if f.applyErr != "" && c.Stderr != nil {
			fmt.Fprintln(c.Stderr, f.applyErr)
		}
		if f.applyRC != 0 {
			return &rcError{f.applyRC}
		}
		return nil
	case "get":
		if c.Stdout != nil {
			fmt.Fprintln(c.Stdout, f.getOut)
		}
		return nil
	default:
		return nil
	}
}

func (f *fakeKubectl) log() string { return strings.Join(f.calls, "\n") }

// verbArgs drops the leading global flags of a call (--kubeconfig <path>,
// --server <url>, --server=<url>), like the bats stub's cmd probe, so the
// fake sees the subcommand.
func verbArgs(args []string) []string {
	for len(args) > 0 {
		switch {
		case len(args) >= 2 && (args[0] == "--kubeconfig" || args[0] == "--server"):
			args = args[2:]
		case strings.HasPrefix(args[0], "--server="):
			args = args[1:]
		default:
			return args
		}
	}
	return args
}

const deployManifest = `apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
  namespace: default
spec:
  selector:
    matchLabels: {app: web}`

const secretManifest = `apiVersion: v1
kind: Secret
metadata:
  name: zitadel-credentials
  namespace: zitadel
immutable: true
data: {}`

const crManifest = `apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: db
  namespace: data
spec:
  instances: 1`

func testApplier(f *fakeKubectl) (*Applier, *bytes.Buffer, *bytes.Buffer) {
	var out, errOut bytes.Buffer
	a := &Applier{
		Runner: f, Stdout: &out, Stderr: &errOut,
		NonInteractive: true, // the bats setup exports LOK8S_NONINTERACTIVE=1
		NsWait:         0,
		Sleep:          clock.NoSleep,
		PollInterval:   time.Nanosecond,
	}
	return a, &out, &errOut
}

func TestCleanApplyNoHealing(t *testing.T) {
	f := &fakeKubectl{}
	a, _, _ := testApplier(f)
	_, rc := a.Apply(t.Context(), "resources", deployManifest)
	if rc != 0 {
		t.Fatalf("rc = %d, want 0", rc)
	}
	if !strings.Contains(f.log(), "apply --server-side") {
		t.Errorf("no server-side apply in log:\n%s", f.log())
	}
	if strings.Contains(f.log(), "replace --force") {
		t.Errorf("unexpected heal in log:\n%s", f.log())
	}
}

func TestImmutableWithoutForceFailsFastWithHint(t *testing.T) {
	f := &fakeKubectl{applyRC: 1,
		applyOut: `Error from server (Invalid): Deployment.apps "web" is invalid: spec.selector: field is immutable`}
	a, _, errOut := testApplier(f)
	_, rc := a.Apply(t.Context(), "resources", deployManifest)
	if rc == 0 {
		t.Fatal("expected failure")
	}
	if !strings.Contains(errOut.String(), "force-recreate") {
		t.Errorf("missing force-recreate hint:\n%s", errOut.String())
	}
	if strings.Contains(f.log(), "replace --force") {
		t.Errorf("healed without consent:\n%s", f.log())
	}
}

func TestImmutableWithForceRecreatesAndReapplies(t *testing.T) {
	f := &fakeKubectl{applyRC: 1,
		applyOut: `Error from server (Invalid): Deployment.apps "web" is invalid: spec.selector: field is immutable`}
	a, _, _ := testApplier(f)
	a.ForceRecreate = true
	a.Apply(t.Context(), "resources", deployManifest)
	if !strings.Contains(f.log(), "replace --force") {
		t.Fatalf("no recreate in log:\n%s", f.log())
	}
	// healed → re-applied: two apply calls total
	if n := strings.Count(f.log(), "apply --server-side"); n != 2 {
		t.Errorf("apply count = %d, want 2\n%s", n, f.log())
	}
}

func TestSealedSecretForceRecreateWarnsReKey(t *testing.T) {
	f := &fakeKubectl{applyRC: 1,
		applyOut: "Error from server (Invalid): Secret \"zitadel-credentials\" is invalid: data: Forbidden: field is immutable when `immutable` is set"}
	a, _, errOut := testApplier(f)
	a.ForceRecreate = true
	a.Apply(t.Context(), "resources", secretManifest)
	if !strings.Contains(errOut.String(), "RE-KEYING sealed Secret/zitadel-credentials") {
		t.Errorf("missing RE-KEY warning:\n%s", errOut.String())
	}
	if !strings.Contains(f.log(), "replace --force") {
		t.Errorf("no recreate in log:\n%s", f.log())
	}
}

func TestSealedSecretDeclinedNonInteractiveKept(t *testing.T) {
	// Reaching healImmutable without the flag and without a tty must NOT
	// re-key the Secret — the crown-jewel confirm refuses, object kept.
	f := &fakeKubectl{}
	a, _, errOut := testApplier(f)
	err := `Error from server (Invalid): Secret "zitadel-credentials" is invalid: data: Forbidden: field is immutable`
	a.healImmutable(t.Context(), secretManifest, err, nil)
	if !strings.Contains(errOut.String(), "keeping sealed Secret/zitadel-credentials") {
		t.Errorf("missing keep notice:\n%s", errOut.String())
	}
	if strings.Contains(f.log(), "replace --force") {
		t.Errorf("secret was recreated:\n%s", f.log())
	}
}

func TestUnsealedSecretGenericHealNoReKeyPrompt(t *testing.T) {
	// A plain Secret can hit "field is immutable" too (e.g. a type:
	// change). Only the manifest's immutable: true earns the pointed
	// RE-KEY treatment.
	f := &fakeKubectl{applyRC: 1,
		applyOut: `Error from server (Invalid): Secret "plain-creds" is invalid: type: field is immutable`}
	a, _, errOut := testApplier(f)
	a.ForceRecreate = true
	plain := "apiVersion: v1\nkind: Secret\nmetadata:\n  name: plain-creds\n  namespace: default\ndata: {}"
	a.Apply(t.Context(), "resources", plain)
	if strings.Contains(errOut.String(), "RE-KEYING") {
		t.Errorf("unexpected re-key drama:\n%s", errOut.String())
	}
	if !strings.Contains(f.log(), "replace --force") {
		t.Errorf("no generic heal:\n%s", f.log())
	}
}

func TestSealedSecretInteractiveDeclineKeeps(t *testing.T) {
	// The REACHABLE decline: an interactive operator answered y to the
	// generic heal prompt, then n to the crown-jewel confirm.
	f := &fakeKubectl{}
	a, _, errOut := testApplier(f)
	a.Interactive = func() bool { return true }
	a.Ask = func(string) bool { return false } // operator answers "n"
	err := `Error from server (Invalid): Secret "zitadel-credentials" is invalid: data: Forbidden: field is immutable`
	a.healImmutable(t.Context(), secretManifest, err, nil)
	if !strings.Contains(errOut.String(), "keeping sealed Secret/zitadel-credentials") {
		t.Errorf("missing keep notice:\n%s", errOut.String())
	}
	if strings.Contains(f.log(), "replace --force") {
		t.Errorf("secret was recreated:\n%s", f.log())
	}
}

func TestSealedSecretInteractiveAcceptRecreates(t *testing.T) {
	f := &fakeKubectl{}
	a, _, errOut := testApplier(f)
	a.Interactive = func() bool { return true }
	a.Ask = func(string) bool { return true } // operator answers "y"
	err := `Error from server (Invalid): Secret "zitadel-credentials" is invalid: data: Forbidden: field is immutable`
	a.healImmutable(t.Context(), secretManifest, err, nil)
	if !strings.Contains(errOut.String(), "recreating immutable Secret/zitadel-credentials") {
		t.Errorf("missing recreate notice:\n%s", errOut.String())
	}
	if !strings.Contains(f.log(), "replace --force") {
		t.Errorf("no recreate call:\n%s", f.log())
	}
}

// The kind and the name of an immutable-field error come from kubectl's
// error text, which an admission webhook can write. A name that is in no
// manifest object is not healed and no part of it is printed: one fixed
// line instead. A manifest object named next to it is healed as before.
func TestImmutableHealSkipsANameThatIsInNoManifestObject(t *testing.T) {
	f := &fakeKubectl{applyRC: 1,
		applyOut: "Error from server (Invalid): Deployment.apps \"" + canaryValue + "\" is invalid: spec.selector: field is immutable\n" +
			"Error from server (Invalid): Deployment.apps \"web\" is invalid: spec.selector: field is immutable"}
	a, out, errOut := testApplier(f)
	a.ForceRecreate = true
	a.Apply(t.Context(), "resources", deployManifest)
	refuteText(t, out.String()+errOut.String(), canaryValue)
	if !strings.Contains(errOut.String(), UnmatchedImmutableText) {
		t.Errorf("no fixed line %q:\n%s", UnmatchedImmutableText, errOut.String())
	}
	if n := strings.Count(f.log(), "replace --force"); n != 1 {
		t.Errorf("replace calls = %d, want 1 (the manifest object only):\n%s", n, f.log())
	}
	if !strings.Contains(errOut.String(), "recreating immutable Deployment/web") {
		t.Errorf("the manifest object was not healed:\n%s", errOut.String())
	}
}

// healScopeDoc is a manifest object with the label id (the tests find
// the object in the stdin of replace by it).
func healScopeDoc(id, apiVersion, kind, meta string) string {
	return "apiVersion: " + apiVersion + "\nkind: " + kind + "\nmetadata:\n  labels: {id: " + id + "}\n" + meta + "immutable: true\n"
}

// healScopeManifest holds two ConfigMaps with one kind and name in two
// namespaces (the ids a and b). The immutable-field error names "c"
// without a namespace.
var healScopeManifest = healScopeDoc("a", "v1", "ConfigMap", "  name: c\n  namespace: a\n") + "---\n" +
	healScopeDoc("b", "v1", "ConfigMap", "  name: c\n  namespace: b\n")

// aliasKeyDoc is the ConfigMap b/c with the id k and the alias key
// *namespace: a path read of yq (and yqsem.LookupMerged) reads its
// namespace as a, explode and kubectl read the key as generateName.
const aliasKeyDoc = "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: c\n  namespace: b\n  labels: {id: k, key: &namespace generateName}\n  *namespace : a\nimmutable: true\n"

// The stdin of replace --force has the bytes of the yq selection that the
// bash twin sends (kapply::_heal_immutable): no "---" line before the
// first document, one between two documents, and each document ends with
// one line break. hack/parity-orchestrate.sh compares the stdin of both
// trees (the scoped heal).
func TestRecreateStdinHasTheSeparatorsOfYq(t *testing.T) {
	a := healScopeDoc("a", "v1", "ConfigMap", "  name: c\n  namespace: a\n")
	b := healScopeDoc("b", "v1", "ConfigMap", "  name: c\n  namespace: b\n")
	for _, tc := range []struct{ name, manifest, want string }{
		{"one document", a, a},
		{"two documents with one kind and name", a + "---\n" + b, a + "---\n" + b},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f := &fakeKubectl{applyRC: 1, applyOut: healScopeErr("ConfigMap")}
			ap, _, _ := testApplier(f)
			ap.ForceRecreate = true
			ap.Apply(t.Context(), "resources", tc.manifest)
			n := 0
			for i, c := range f.calls {
				if !strings.Contains(c, " replace --force -f -") {
					continue
				}
				n++
				if f.stdins[i] != tc.want {
					t.Errorf("the stdin of replace --force:\n%q\nwant:\n%q", f.stdins[i], tc.want)
				}
			}
			if n == 0 {
				t.Fatalf("no replace --force:\n%s", f.log())
			}
		})
	}
}

// healScopeErr is the immutable-field error of the object with the kind
// kind (with its group) and the name c.
func healScopeErr(kind string) string {
	return "Error from server (Invalid): " + kind + " \"c\" is invalid: data: Forbidden: field is immutable when `immutable` is set"
}

// With a HealScope the heal recreates only the objects of the scope (the
// identities whose new copy passed a server dry run), not each object with
// the kind and the name of the error. The identity is exact: the
// apiVersion (two groups with one kind), the kind (in another case), the
// namespace (a cluster-scoped object beside a namespaced one with the same
// name). It reads an alias and a merge key (<<) of the namespace, and an
// object with a part that is not a string has no identity: a scope with
// the "" of that part does not hold it. The recreated copy keeps an anchor
// of the metadata that the data uses. An object with an alias key
// (aliasKeyDoc) has no identity: yq reads its namespace as a, kubectl as
// b, and the heal recreates it for no scope. When the scope holds no object
// with the kind and the name, the fixed line UncheckedImmutableText says
// so. nil keeps the old behavior: each object with the kind and the name.
// The bats twin is "kapply: --heal-only recreates only the objects of the
// scope".
func TestImmutableHealScopeRecreatesOnlyTheScope(t *testing.T) {
	gwGroup := healScopeDoc("g1", "gateway.networking.k8s.io/v1", "Gateway", "  name: c\n  namespace: n\n") + "---\n" +
		healScopeDoc("g2", "networking.istio.io/v1", "Gateway", "  name: c\n  namespace: n\n")
	cluster := healScopeDoc("cl", "example.com/v1", "Thing", "  name: c\n") + "---\n" +
		healScopeDoc("ns", "example.com/v1", "Thing", "  name: c\n  namespace: a\n")
	alias := healScopeDoc("a", "v1", "ConfigMap", "  name: c\n  namespace: a\n") + "---\n" +
		"apiVersion: v1\nkind: ConfigMap\nmetadata:\n  labels: {id: &n b}\n  name: c\n  namespace: *n\ndata: {x: *n}\nimmutable: true\n"
	merged := healScopeDoc("m", "v1", "ConfigMap", "  name: c\n  <<: {namespace: b}\n") + "---\n" +
		healScopeDoc("d", "v1", "ConfigMap", "  name: c\n")
	notString := healScopeDoc("i", "v1", "ConfigMap", "  name: c\n  namespace: 7\n")
	aliasKey := healScopeDoc("a", "v1", "ConfigMap", "  name: c\n  namespace: a\n") + "---\n" + aliasKeyDoc
	scopeA := NewHealScope("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: c\n  namespace: a\n")
	scopeB := NewHealScope("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: c\n  namespace: b\n")
	cm := HealKey{APIVersion: "v1", Kind: "ConfigMap", Name: "c"}
	for _, tc := range []struct {
		name, manifest, out string
		scope               HealScope
		replaced            []string // the ids in the replace stdin
		unchecked           bool
	}{
		{"scope a/c", healScopeManifest, healScopeErr("ConfigMap"),
			NewHealScope("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: c\n  namespace: a\n"), []string{"a"}, false},
		{"empty scope", healScopeManifest, healScopeErr("ConfigMap"), NewHealScope(), nil, true},
		{"nil scope", healScopeManifest, healScopeErr("ConfigMap"), nil, []string{"a", "b"}, false},
		{"two groups", gwGroup, healScopeErr("Gateway.gateway.networking.k8s.io"),
			HealScope{{APIVersion: "gateway.networking.k8s.io/v1", Kind: "Gateway", Namespace: "n", Name: "c"}: true}, []string{"g1"}, false},
		{"a kind in another case", healScopeManifest, healScopeErr("ConfigMap"),
			HealScope{{APIVersion: "v1", Kind: "configmap", Namespace: "a", Name: "c"}: true}, nil, true},
		{"cluster-scoped beside namespaced", cluster, healScopeErr("Thing.example.com"),
			HealScope{{APIVersion: "example.com/v1", Kind: "Thing", Name: "c"}: true}, []string{"cl"}, false},
		{"an alias namespace", alias, healScopeErr("ConfigMap"),
			NewHealScope("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: c\n  namespace: b\n"), []string{"b"}, false},
		{"a merged namespace", merged, healScopeErr("ConfigMap"), HealScope{cm: true}, []string{"d"}, false},
		{"a namespace that is not a string", notString, healScopeErr("ConfigMap"), HealScope{cm: true}, nil, true},
		{"its own scope", notString, healScopeErr("ConfigMap"), NewHealScope(notString), nil, true},
		{"an alias key, the scope of a/c", aliasKey, healScopeErr("ConfigMap"), scopeA, []string{"a"}, false},
		{"an alias key, the scope of b/c", aliasKey, healScopeErr("ConfigMap"), scopeB, nil, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f := &fakeKubectl{applyRC: 1, applyOut: tc.out}
			a, _, errOut := testApplier(f)
			a.ForceRecreate = true
			a.HealScope = tc.scope
			a.Apply(t.Context(), "resources", tc.manifest)
			var ids []string
			for i, c := range f.calls {
				if strings.Contains(c, " replace --force -f -") {
					for _, d := range parseManifestDocs(f.stdins[i]) {
						ids = append(ids, yqsem.Scalar(yqsem.Lookup(d.node, "metadata", "labels", "id")))
					}
				}
			}
			slices.Sort(ids)
			if !slices.Equal(ids, tc.replaced) {
				t.Errorf("replace --force got the ids %q, want %q:\n%s", ids, tc.replaced, f.log())
			}
			if got := strings.Contains(errOut.String(), UncheckedImmutableText); got != tc.unchecked {
				t.Errorf("unchecked line = %v, want %v:\n%s", got, tc.unchecked, errOut.String())
			}
		})
	}
}

// NewHealScope keys an object by apiVersion, kind, namespace and name. It
// reads an alias and a merge key (<<) the way yq reads a path with
// --yaml-fix-merge-anchor-to-spec: a key of the map wins over a merged
// one. A missing or null part is "". A document whose metadata is not a
// map, with a part that is not a string, or with a key that is not a
// scalar (in the metadata or not), is not in the scope. bats:
// "kapply: heal_scope keys each object as the Go twin does" (the same
// documents, healKeyDocs).
func TestNewHealScopeKeys(t *testing.T) {
	t.Parallel()
	s := NewHealScope(healKeyDocs(t),
		"apiVersion: apps/v1\nkind: Deployment\nmetadata: {name: d}\n")
	want := HealScope{
		{APIVersion: "v1", Kind: "ConfigMap", Namespace: "a", Name: "c"}:   true,
		{APIVersion: "v1", Kind: "ConfigMap", Namespace: "b", Name: "al"}:  true,
		{APIVersion: "v1", Kind: "ConfigMap", Namespace: "n", Name: "ak"}:  true,
		{APIVersion: "v1", Kind: "ConfigMap", Namespace: "b", Name: "mg"}:  true,
		{APIVersion: "v1", Kind: "ConfigMap", Namespace: "d", Name: "own"}: true,
		{APIVersion: "v1", Kind: "Namespace", Name: "nul"}:                 true,
		{Kind: "Namespace", Name: "nov"}:                                   true,
		{APIVersion: "apps/v1", Kind: "Deployment", Name: "d"}:             true,
	}
	if !maps.Equal(s, want) {
		t.Errorf("NewHealScope = %v, want %v", s, want)
	}
	if NewHealScope() == nil {
		t.Error("NewHealScope() is nil, want an empty scope")
	}
	// Each document alone: the fixture holds 19 documents, the first 7 have
	// one identity each, and the other 12 have none. A document that is not
	// in the scope changes no key of the scope above, so this count is what
	// keeps each of them in the fixture.
	docs := strings.Split(healKeyDocs(t), "\n---\n")
	if len(docs) != 19 {
		t.Fatalf("the fixture holds %d documents, want 19", len(docs))
	}
	for i, doc := range docs {
		ids := 0
		if i < 7 {
			ids = 1
		}
		if got := NewHealScope(strings.TrimSuffix(doc, "\n") + "\n"); len(got) != ids {
			t.Errorf("document %d alone: NewHealScope = %v, want %d identities\n%s", i+1, got, ids, doc)
		}
	}
}

// healKeyDocs are the documents of TestNewHealScopeKeys and of its bats
// twin, in one file that both read (tests/fixtures/heal-key-docs.yaml): a
// plain object, an alias of the namespace and of the kind, a merge key, a
// key of the map next to a merge key, a null namespace, no apiVersion, and
// the documents with no identity (a name 7, a namespace false or a map, an
// alias to false, a tag, metadata that is a number or missing, a list, a
// scalar, an alias key in the metadata or in the data, a list as a key).
func healKeyDocs(t *testing.T) string {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join("..", "..", "tests", "fixtures", "heal-key-docs.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	return string(raw)
}

// NonScalarKey is true for a document with a key that is an alias, a map
// or a list at any level (also outside the metadata, and in a map that a
// merge key names), and for a manifest that does not parse. An alias value
// is not a key. bats: "kapply: non_scalar_key reads each key of each
// document".
func TestNonScalarKey(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct {
		name, manifest string
		want           bool
	}{
		{"plain keys", "a: 1\n---\nb: [c, {d: e}]\n", false},
		{"no document", "", false},
		{"an alias value", "a: &x 1\nb: *x\n", false},
		{"an alias key", aliasKeyDoc, true},
		{"a list as a key", "m:\n  ? [x]\n  : 1\n", true},
		{"a map as a key", "m:\n  ? {x: 1}\n  : 1\n", true},
		{"an alias key in a list of the second document", "a: 1\n---\na: &x k\nl:\n- {*x : 1}\n", true},
		{"an alias key in a map that a merge key names", "x: &x k\ns: &s {*x : 1}\nmetadata:\n  <<: *s\n", true},
		{"no YAML", "a: [\n", true},
	} {
		if got := NonScalarKey(tc.manifest); got != tc.want {
			t.Errorf("%s: NonScalarKey = %v, want %v", tc.name, got, tc.want)
		}
	}
}

// Heals matches the whole kind and the whole name of an error: an error
// that names ab does not name a. bats: "kapply: heals matches the whole
// kind and name of the error".
func TestHeals(t *testing.T) {
	t.Parallel()
	out := "Error from server (Invalid): ConfigMap \"ab\" is invalid: data: Forbidden: field is immutable when `immutable` is set"
	for _, tc := range []struct {
		out, kind, name string
		want            bool
	}{
		{out, "ConfigMap", "ab", true},
		{out, "ConfigMap", "a", false},
		{out, "Config", "ab", false},
		{strings.Replace(out, `"ab"`, `"a"`, 1), "ConfigMap", "ab", false},
	} {
		if got := Heals(tc.out, tc.kind, tc.name); got != tc.want {
			t.Errorf("Heals(%q, %q, %q) = %v, want %v", tc.out, tc.kind, tc.name, got, tc.want)
		}
	}
}

// The object line of the heal comes from the manifest values, with the
// control bytes escaped (EscapeText).
func TestImmutableHealPrintsTheManifestNameEscaped(t *testing.T) {
	manifest := "apiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: \"we\\eb\"\n  namespace: default\n"
	f := &fakeKubectl{applyRC: 1,
		applyOut: "Error from server (Invalid): Deployment.apps \"we\x1bb\" is invalid: spec.selector: field is immutable"}
	a, _, errOut := testApplier(f)
	a.ForceRecreate = true
	a.Apply(t.Context(), "resources", manifest)
	if !strings.Contains(errOut.String(), `recreating immutable Deployment/we\x1bb`) {
		t.Errorf("no escaped object line:\n%q", errOut.String())
	}
	if strings.Contains(errOut.String(), "\x1b") {
		t.Errorf("a raw ESC byte was printed:\n%q", errOut.String())
	}
	if !strings.Contains(f.log(), "replace --force") {
		t.Errorf("no recreate call:\n%s", f.log())
	}
}

func TestEscapeText(t *testing.T) {
	t.Parallel()
	for in, want := range map[string]string{
		"web":         "web",
		"we\x1bb":     `we\x1bb`,
		"a\\b":        `a\\b`,
		"tab\there":   `tab\x09here`,
		"nl\n":        `nl\x0a`,
		"del\x7f":     `del\x7f`,
		"\x1b[31mred": `\x1b[31mred`,
		"é":           "é",
	} {
		if got := EscapeText(in); got != want {
			t.Errorf("EscapeText(%q) = %q, want %q", in, got, want)
		}
	}
}

func TestStuckTerminatingForceClearsCRFinalizers(t *testing.T) {
	f := &fakeKubectl{applyRC: 1,
		applyOut: `Error from server: object is being deleted: clusters.postgresql.cnpg.io "db" already exists`,
		getOut:   "2026-01-01T00:00:00Z"} // non-empty deletionTimestamp
	a, _, _ := testApplier(f)
	a.ForceRecreate = true
	a.Apply(t.Context(), "resources", crManifest)
	if !strings.Contains(f.log(), "patch Cluster db") {
		t.Errorf("no CR patch:\n%s", f.log())
	}
	if !strings.Contains(f.log(), "finalizers") {
		t.Errorf("no finalizer clear:\n%s", f.log())
	}
}

// The finalizer patch of the heal (a stuck-Terminating manifest object) is
// a write: it runs with the kubectl user defaults off, also though its
// patch comes from the argv. A kuberc default such as --dry-run=client
// would make it report success and clear nothing. The probe (get) is a
// read and keeps the kuberc of the user. The bats twin is "heal: each
// finalizer patch runs with KUBERC=off" in kapply_test.bats.
func TestStuckTerminatingFinalizerPatchRunsWithKubeRCOff(t *testing.T) {
	f := &fakeKubectl{applyRC: 1,
		applyOut: `Error from server: object is being deleted: clusters.postgresql.cnpg.io "db" already exists`,
		getOut:   "2026-01-01T00:00:00Z"}
	a, _, _ := testApplier(f)
	a.ForceRecreate = true
	a.Apply(t.Context(), "resources", crManifest)
	patches := 0
	for i, line := range f.calls {
		args := verbArgs(strings.Fields(line)[1:])
		if len(args) == 0 {
			continue
		}
		off := execx.KubeRCIsOff(f.envs[i])
		switch args[0] {
		case "patch":
			patches++
			if !off {
				t.Errorf("%s runs without %s (Env %q)", line, execx.KubeRCOff, f.envs[i])
			}
		case "get":
			if off {
				t.Errorf("%s: a read runs with %s", line, execx.KubeRCOff)
			}
		}
	}
	if patches != 1 {
		t.Errorf("%d finalizer patches, want 1:\n%s", patches, f.log())
	}
}

// A global flag of the caller with a separate value before the subcommand
// (--server <url> apply) must not drop the override of the kubectl user
// defaults: each write of Apply from stdin (the apply passes, the replace
// of the immutable heal, the replace of the namespace finalize) runs with
// KUBERC=off, and the reads (get) run without it. The Env is set at each
// call, not guessed from the arguments.
func TestApplyWritesRunWithKubeRCOffAfterAServerFlag(t *testing.T) {
	for _, flags := range [][]string{
		{"--server", "https://203.0.113.1:6443"},
		{"--server=https://203.0.113.1:6443"},
	} {
		t.Run(strings.Join(flags, " "), func(t *testing.T) {
			f := &fakeKubectl{applyRC: 1,
				applyOut: "Error from server (Invalid): Deployment.apps \"web\" is invalid: spec.selector: field is immutable\n" +
					"Error from server (Forbidden): configmaps \"ca-bundle\" is forbidden: unable to create new content in namespace kubermatic because it is being terminated",
				getOut: "2026-01-01T00:00:00Z"}
			a, _, _ := testApplier(f)
			a.ForceRecreate = true
			a.Apply(t.Context(), "resources", deployManifest, flags...)
			seen := map[string]int{}
			for i, line := range f.calls {
				args := verbArgs(strings.Fields(line)[1:])
				if len(args) < 2 {
					continue
				}
				verb := args[0]
				if verb == "replace" {
					verb += " " + args[1]
				}
				seen[verb]++
				off := execx.KubeRCIsOff(f.envs[i])
				switch verb {
				case "apply", "replace --force", "replace --raw":
					if !off {
						t.Errorf("%s runs without %s (Env %q)", line, execx.KubeRCOff, f.envs[i])
					}
				case "get":
					if off {
						t.Errorf("%s: a read runs with %s", line, execx.KubeRCOff)
					}
				}
			}
			for verb, want := range map[string]int{"apply": 2, "replace --force": 1, "replace --raw": 1} {
				if seen[verb] != want {
					t.Errorf("%s calls = %d, want %d:\n%s", verb, seen[verb], want, f.log())
				}
			}
			if !strings.Contains(f.log(), "kubectl "+strings.Join(flags, " ")+" replace --force -f -") {
				t.Errorf("the flags of the caller are not in front of the replace:\n%s", f.log())
			}
		})
	}
}

func TestStuckTerminatingNamespace403ForceFinalizesAndReapplies(t *testing.T) {
	// The wedged object is the NAMESPACE itself — named only in the 403
	// text, not in the manifest. Heal = drop spec.finalizers via
	// /finalize, then re-apply.
	f := &fakeKubectl{applyRC: 1,
		applyOut: `Error from server (Forbidden): configmaps "ca-bundle" is forbidden: unable to create new content in namespace kubermatic because it is being terminated`,
		getOut:   "2026-01-01T00:00:00Z"}
	a, _, _ := testApplier(f)
	a.ForceRecreate = true
	a.NsWait = 0 // don't poll-wait in the unit test
	a.Apply(t.Context(), "resources", deployManifest)
	if !strings.Contains(f.log(), "replace --raw /api/v1/namespaces/kubermatic/finalize") {
		t.Fatalf("no /finalize call:\n%s", f.log())
	}
	if n := strings.Count(f.log(), "apply --server-side"); n != 2 {
		t.Errorf("apply count = %d, want 2\n%s", n, f.log())
	}
}

func TestFinalizeNamespaceDeclinedNeverCallsFinalize(t *testing.T) {
	// Reaching finalizeNamespace without the flag and without a tty must
	// NOT nuke the namespace — the extra confirm refuses, heal skipped.
	f := &fakeKubectl{getOut: "2026-01-01T00:00:00Z"} // ns is terminating
	a, _, _ := testApplier(f)
	a.finalizeNamespace(t.Context(), "kubermatic", nil)
	if strings.Contains(f.log(), "finalize") {
		t.Errorf("destructive /finalize call happened:\n%s", f.log())
	}
}

func TestUnknownErrorPassedThroughNoHealing(t *testing.T) {
	f := &fakeKubectl{applyRC: 1,
		applyOut: "error: unable to connect to the server: connection refused"}
	a, _, _ := testApplier(f)
	a.ForceRecreate = true
	_, rc := a.Apply(t.Context(), "resources", deployManifest)
	if rc == 0 {
		t.Fatal("expected failure")
	}
	if strings.Contains(f.log(), "replace --force") || strings.Contains(f.log(), "patch") {
		t.Errorf("unexpected healing:\n%s", f.log())
	}
}
