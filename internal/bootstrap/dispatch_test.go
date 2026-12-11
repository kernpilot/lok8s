package bootstrap

// dispatch_test.go — the Go port of the bootstrap::dispatch bats block (the
// standalone `lo bootstrap` core): driver export ordering, the reconcile
// gate, and the guards that keep untrusted spec values away from driver
// resolution. Plus the bootstrap::apply seam of the operator (ApplyHook).

import (
	"context"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/driver"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/testutil"
	"github.com/kernpilot/lok8s/internal/yqsem"
	"gopkg.in/yaml.v3"
)

// fakeDriver implements the Driver contract; withExport adds the optional
// Exporter hook (the bats fake driver wrote driver::export into main).
type fakeDriver struct{}

func (d *fakeDriver) Provision(ctx context.Context, domain string) error { return nil }
func (d *fakeDriver) Destroy(ctx context.Context, domain string) error   { return nil }
func (d *fakeDriver) Status(ctx context.Context, domain string) (string, error) {
	return "Running", nil
}
func (d *fakeDriver) Kubeconfig(ctx context.Context, domain string) (string, error) {
	return "", nil
}

type fakeExportingDriver struct{ fakeDriver }

func (d *fakeExportingDriver) Export(ctx context.Context, domain string) error {
	// The driver contract: driver::export "<domain>" exports LOK8S_SPEC_*.
	os.Setenv("LOK8S_SPEC_CLUSTER_DOMAIN", domain)
	return nil
}

func dispatcherFixture(t *testing.T, drv driver.Driver, kind string) (*Dispatcher, *Engine, *strings.Builder) {
	t.Helper()
	e, _, _, _, p := testEngine(t)
	var errBuf strings.Builder
	e.Stderr = &errBuf
	mkChartAddon(t, p, "testcni")
	writeClusterSpec(t, p, "testcni")
	writeKubeconfig(t, p)
	d := &Dispatcher{Engine: e}
	if drv != nil {
		d.Drivers = func(name string) (driver.Factory, bool) {
			if name != kind {
				return nil, false
			}
			return func(deps *driver.Deps) (driver.Driver, error) { return drv, nil }, true
		}
	} else {
		d.Drivers = func(name string) (driver.Factory, bool) { return nil, false }
	}
	return d, e, &errBuf
}

func TestDispatchRunsDriverExportBeforeApply(t *testing.T) {
	// Regression pin: the standalone path must run driver::export BEFORE
	// Apply, so spec.bootstrap addons' ${LOK8S_SPEC_*} refs substitute
	// (the friction-log empty-render bug).
	t.Setenv("LOK8S_SPEC_CLUSTER_DOMAIN", "")
	t.Setenv("LOK8S_BOOTSTRAP_ONLY", "")
	d, e, _ := dispatcherFixture(t, &fakeExportingDriver{}, "lo")
	var seenDomain, seenGate string
	e.ApplyOne = func(ctx context.Context, job Job, stdout, stderr io.Writer) int {
		seenDomain = os.Getenv("LOK8S_SPEC_CLUSTER_DOMAIN")
		seenGate = os.Getenv("LOK8S_BOOTSTRAP_ONLY")
		return 0
	}
	if err := d.Dispatch(t.Context(), "test.lok8s.dev"); err != nil {
		t.Fatalf("Dispatch: %v", err)
	}
	if seenDomain != "test.lok8s.dev" {
		t.Errorf("LOK8S_SPEC_CLUSTER_DOMAIN = %q at apply time (the empty-render regression)", seenDomain)
	}
	// Standalone `lo bootstrap` runs in reconcile mode (=1) — else it
	// silently skips cilium on KubeOne.
	if seenGate != "1" {
		t.Errorf("LOK8S_BOOTSTRAP_ONLY = %q at apply time, want 1", seenGate)
	}
}

// The standalone `lo bootstrap --dry-run` path
// must set LOK8S_BOOTSTRAP_DRYRUN BEFORE driver::export runs too — Export
// can write project state of its own (the Lo driver's .registries.json),
// and that write happens here, not inside Engine.Apply.
type dryRunEnvExportingDriver struct {
	fakeDriver
	seenDryRun *string
}

func (d *dryRunEnvExportingDriver) Export(ctx context.Context, domain string) error {
	*d.seenDryRun = os.Getenv("LOK8S_BOOTSTRAP_DRYRUN")
	return nil
}

func TestDispatchBootstrapDryRunSetsEnvBeforeExport(t *testing.T) {
	t.Setenv("LOK8S_BOOTSTRAP_DRYRUN", "")
	var seenDryRun string
	d, e, _ := dispatcherFixture(t, &dryRunEnvExportingDriver{seenDryRun: &seenDryRun}, "lo")
	e.Options.DryRun = true
	if err := d.Dispatch(t.Context(), "test.lok8s.dev"); err != nil {
		t.Fatalf("Dispatch: %v", err)
	}
	if seenDryRun != "1" {
		t.Errorf("LOK8S_BOOTSTRAP_DRYRUN during Export = %q, want 1", seenDryRun)
	}
	if os.Getenv("LOK8S_BOOTSTRAP_DRYRUN") != "" {
		t.Error("LOK8S_BOOTSTRAP_DRYRUN leaked past Dispatch")
	}
}

func TestDispatchToleratesDriverWithoutExport(t *testing.T) {
	d, e, _ := dispatcherFixture(t, &fakeDriver{}, "lo")
	applied := false
	e.ApplyOne = func(ctx context.Context, job Job, stdout, stderr io.Writer) int {
		applied = true
		return 0
	}
	if err := d.Dispatch(t.Context(), "test.lok8s.dev"); err != nil {
		t.Fatalf("Dispatch: %v", err)
	}
	if !applied {
		t.Error("apply never reached")
	}
}

func TestDispatchFailsOnUnknownDriverKind(t *testing.T) {
	d, e, errBuf := dispatcherFixture(t, nil, "")
	spec := filepath.Join(e.Paths.Clusters, "test.lok8s.dev", "cluster.lok8s.yaml")
	testutil.WriteFile(t, spec, "apiVersion: cluster.lok8s.dev/v1beta1\nkind: Bogus\nmetadata:\n  name: e2e-test\nspec:\n  bootstrap:\n    - testcni\n")
	e.ApplyOne = func(ctx context.Context, job Job, stdout, stderr io.Writer) int {
		t.Error("apply must not run")
		return 0
	}
	if err := d.Dispatch(t.Context(), "test.lok8s.dev"); err == nil {
		t.Fatal("expected failure")
	}
	if !strings.Contains(errBuf.String(), "Unknown cluster kind: bogus") {
		t.Errorf("stderr = %q", errBuf.String())
	}
}

func TestDispatchRejectsPathTraversalDomain(t *testing.T) {
	d, _, errBuf := dispatcherFixture(t, &fakeDriver{}, "lo")
	if err := d.Dispatch(t.Context(), "../../../etc"); err == nil {
		t.Fatal("expected failure")
	}
	if !strings.Contains(errBuf.String(), "invalid domain name") {
		t.Errorf("stderr = %q", errBuf.String())
	}
}

func TestDispatchRejectsMaliciousClusterKind(t *testing.T) {
	// A crafted spec whose kind traverses out of drivers/ must be rejected
	// BEFORE any driver code resolves.
	d, e, errBuf := dispatcherFixture(t, &fakeDriver{}, "lo")
	spec := filepath.Join(e.Paths.Clusters, "test.lok8s.dev", "cluster.lok8s.yaml")
	testutil.WriteFile(t, spec, "apiVersion: cluster.lok8s.dev/v1beta1\nkind: ../../../tmp/evil\nmetadata:\n  name: e2e-test\n")
	e.ApplyOne = func(ctx context.Context, job Job, stdout, stderr io.Writer) int {
		t.Error("apply must not run")
		return 0
	}
	if err := d.Dispatch(t.Context(), "test.lok8s.dev"); err == nil {
		t.Fatal("expected failure")
	}
	if !strings.Contains(errBuf.String(), "invalid cluster kind") {
		t.Errorf("stderr = %q", errBuf.String())
	}
}

// The one-document rule (domain.CheckSpecLayout): a spec file with a second
// document stops `lo bootstrap` before the driver export and the apply, with
// one [error] line that names the lines to remove. Bash twin:
// "bootstrap::dispatch refuses a spec file with a second document".
func TestDispatchRefusesASecondDocument(t *testing.T) {
	t.Setenv("LOK8S_SPEC_CLUSTER_DOMAIN", "")
	d, e, errBuf := dispatcherFixture(t, &fakeExportingDriver{}, "lo")
	spec := filepath.Join(e.Paths.Clusters, "test.lok8s.dev", "cluster.lok8s.yaml")
	testutil.WriteFile(t, spec, "apiVersion: cluster.lok8s.dev/v1beta1\nkind: Lo\nmetadata:\n  name: e2e-test\nspec:\n  bootstrap:\n    - testcni\n---\nkind: KubeOne\n")
	e.ApplyOne = func(ctx context.Context, job Job, stdout, stderr io.Writer) int {
		t.Error("apply must not run")
		return 0
	}
	if err := d.Dispatch(t.Context(), "test.lok8s.dev"); err == nil {
		t.Fatal("expected failure")
	}
	if os.Getenv("LOK8S_SPEC_CLUSTER_DOMAIN") != "" {
		t.Error("the driver export ran")
	}
	want := "[error] " + spec + " holds more than one YAML document. Remove lines 8 to 9 (the '---' at line 8 and everything after it).\n"
	if errBuf.String() != want {
		t.Errorf("stderr = %q\nwant     %q", errBuf.String(), want)
	}
}

// The name gives the kubeconfig of the run (.kubeconfig/<name>.yaml). No
// name, an empty name and the name null stop `lo bootstrap` before the driver
// lookup, the driver export and the apply: the kubeconfig would be
// .kubeconfig/.yaml or .kubeconfig/null.yaml, one file for all specs with no
// name. A merge key or an alias key (domain.IsMergeKey) in the top mapping
// or in metadata gives no name too, and the line names that key. A spec that
// does not parse stops it with the line of the bash read that fails. Bash
// twins: "bootstrap::dispatch refuses a spec with no metadata.name" and
// "bootstrap::dispatch names a merge key on the path of the name".
func TestDispatchRefusesASpecWithNoName(t *testing.T) {
	const tail = "spec:\n  bootstrap:\n    - testcni\n"
	for _, tc := range []struct {
		name, src string
		parses    bool
		merge     string // the place of the merge key or the alias key in the line, "" = no name, "hidden" = the line of an alias in a spec with a key twice
	}{
		{"no metadata", "kind: Lo\n" + tail, true, ""},
		{"a null name", "kind: Lo\nmetadata:\n  name: ~\n" + tail, true, ""},
		{"an empty name", "kind: Lo\nmetadata:\n  name: \"\"\n" + tail, true, ""},
		{"the name null", "kind: Lo\nmetadata:\n  name: \"null\"\n" + tail, true, ""},
		{"a mapping as the name", "kind: Lo\nmetadata:\n  name: {a: b}\n" + tail, true, ""},
		{"a list as the name", "kind: Lo\nmetadata:\n  name: [a]\n" + tail, true, ""},
		{"an alias of a null as the name", "x: &e ~\nkind: Lo\nmetadata:\n  name: *e\n" + tail, true, ""},
		{"a list as metadata", "kind: Lo\nmetadata: [x]\n" + tail, true, ""},
		{"a merge key in metadata", "b: &b {name: e2e-test}\nkind: Lo\nmetadata: {<<: *b}\n" + tail, true, "in metadata"},
		{"a merge key in metadata and a name", "b: &b {x: 1}\nkind: Lo\nmetadata: {<<: *b, name: e2e-test}\n" + tail, true, "in metadata"},
		{"a merge key in the top mapping", "b: &b {metadata: {name: e2e-test}}\n<<: *b\nkind: Lo\n" + tail, true, "at the top of the file"},
		{"a merge key in the top mapping and a name", "b: &b {x: 1}\n<<: *b\nkind: Lo\nmetadata:\n  name: e2e-test\n" + tail, true, "at the top of the file"},
		{"a merge key in the top mapping and in metadata", "b: &b {x: 1}\n<<: *b\nkind: Lo\nmetadata: {<<: *b, name: e2e-test}\n" + tail, true, "at the top of the file"},
		// An alias key counts whatever it names: yq matches it by its own
		// name, yaml.v3 by the text that it names.
		{"an alias as the key of the name", "k: &k name\nkind: Lo\nmetadata: {*k : e2e-test}\n" + tail, true, "in metadata"},
		{"an alias key with the name name", "x: &name other\nkind: Lo\nmetadata: {*name : e2e-test}\n" + tail, true, "in metadata"},
		{"an alias key with the name metadata", "x: &metadata {name: other}\nkind: Lo\n*metadata : {name: e2e-test}\n" + tail, true, "at the top of the file"},
		// An alias on the path of the name in a spec with a key name twice:
		// the bash twin finds the anchor with yq's `...`, which skips the
		// earlier entry of o.m, and read the name one where yaml.v3 reads
		// e2e-test. A merge key at the top comes first. The alias line comes
		// before a merge key in metadata, which the bash twin finds through
		// the alias.
		{"an alias as metadata in a spec with a key twice", "a: &m {name: one}\no: {m: &m {name: e2e-test}, m: 1}\nkind: Lo\nmetadata: *m\n" + tail, true, "hidden"},
		{"an alias as the name in a spec with a key twice", "a: &n one\no: {m: &n e2e-test, m: 1}\nkind: Lo\nmetadata:\n  name: *n\n" + tail, true, "hidden"},
		{"an alias as metadata to a merge key in a spec with a key twice", "a: &m {<<: {name: one}}\no: {m: &m {name: e2e-test}, m: 1}\nkind: Lo\nmetadata: *m\n" + tail, true, "hidden"},
		{"a merge key in the top mapping and an alias as metadata in a spec with a key twice", "b: &b {x: 1}\n<<: *b\no: {k: 1, k: 2}\nkind: Lo\nmetadata: *b\n" + tail, true, "at the top of the file"},
		{"a list as the document", "- kind: Lo\n", true, ""},
		{"a spec that does not parse", "kind: Lo\nmetadata: [\n", false, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			d, e, errBuf := dispatcherFixture(t, nil, "")
			spec := filepath.Join(e.Paths.Clusters, "test.lok8s.dev", "cluster.lok8s.yaml")
			testutil.WriteFile(t, spec, tc.src)
			lookups := 0
			d.Drivers = func(string) (driver.Factory, bool) {
				lookups++
				return nil, false
			}
			e.ApplyOne = func(context.Context, Job, io.Writer, io.Writer) int {
				t.Error("apply must not run")
				return 0
			}
			if err := d.Dispatch(t.Context(), "test.lok8s.dev"); err == nil {
				t.Fatal("expected failure")
			}
			// The lookup comes before the factory, the driver export and
			// the apply.
			if lookups != 0 {
				t.Errorf("the driver lookup ran %d times", lookups)
			}
			want := "[error] bootstrap: cluster spec has no metadata.name (" + spec + ")\n"
			if tc.merge == "hidden" {
				want = "[error] bootstrap: cluster spec has an alias on the path to metadata.name in a file that has a key twice in one mapping, so lo does not read metadata.name (" + spec + "). Write metadata.name without an alias, or write each key once.\n"
			} else if tc.merge != "" {
				want = "[error] bootstrap: cluster spec has a merge key (<<) or an alias key " + tc.merge + ", so lo does not read metadata.name (" + spec + "). Remove the merge key or the alias key.\n"
			}
			if !tc.parses {
				want = "[error] bootstrap: failed to read " + spec + "\n"
			}
			if errBuf.String() != want {
				t.Errorf("stderr = %q\nwant     %q", errBuf.String(), want)
			}
		})
	}
}

// specMetadataName reads the name as the name read of bootstrap::dispatch
// does with yq: an alias as metadata or as the name counts with the node
// that it names, a key matches by its own text, an alias key in the top
// mapping or in metadata gives no name (domain.IsMergeKey), and of two keys
// with the same text the last one counts. Each answer here is the output of
// the pinned yq for the same file. Bash twin (the alias as the name):
// "bootstrap::dispatch reads an alias as the name as the node that it
// names". An alias on the path in a spec with a key name twice gives no
// name (nameAliasHidden), and a key twice or an alias off the path reads
// the name. Bash twins: "bootstrap::dispatch refuses an alias on the path
// of the name in a spec with a key name twice" and "bootstrap::dispatch
// reads the name in a spec with a key name twice and no alias on the
// path".
func TestSpecMetadataName(t *testing.T) {
	for _, tc := range []struct{ name, src, want string }{
		{"a name", "kind: Lo\nmetadata:\n  name: e2e-test\n", "e2e-test"},
		{"a number as the name", "kind: Lo\nmetadata:\n  name: 12\n", "12"},
		{"the name null", "kind: Lo\nmetadata:\n  name: \"null\"\n", "null"},
		{"an alias as the name", "x: &n e2e-test\nkind: Lo\nmetadata:\n  name: *n\n", "e2e-test"},
		{"an alias as metadata", "x: &m {name: e2e-test}\nkind: Lo\nmetadata: *m\n", "e2e-test"},
		{"two name keys", "kind: Lo\nmetadata:\n  name: other\n  name: e2e-test\n", "e2e-test"},
		{"two metadata keys", "kind: Lo\nmetadata: {name: other}\nmetadata: {name: e2e-test}\n", "e2e-test"},
		{"an alias key with the name name", "x: &name other\nkind: Lo\nmetadata: {*name : e2e-test}\n", ""},
		{"an alias key with the name metadata", "x: &metadata {name: other}\nkind: Lo\n*metadata : {name: e2e-test}\n", ""},
		{"an alias key that names the key name", "k: &k name\nkind: Lo\nmetadata: {*k : e2e-test}\n", ""},
		{"an alias key next to the name", "x: &k other\nkind: Lo\nmetadata: {*k : a, name: e2e-test}\n", ""},
		{"an alias key below metadata", "kind: Lo\nmetadata:\n  name: e2e-test\n  labels: {a: &k b, *k : c}\n", "e2e-test"},
		{"no metadata", "kind: Lo\n", ""},
		{"a null name", "kind: Lo\nmetadata:\n  name: ~\n", ""},
		{"a null name with a tag", "kind: Lo\nmetadata:\n  name: !!null \"\"\n", ""},
		{"an empty name", "kind: Lo\nmetadata:\n  name: \"\"\n", ""},
		{"a mapping as the name", "kind: Lo\nmetadata:\n  name: {a: b}\n", ""},
		{"a merge key in metadata", "b: &b {name: e2e-test}\nkind: Lo\nmetadata: {<<: *b}\n", ""},
		{"a merge key in the top mapping", "b: &b {metadata: {name: e2e-test}}\n<<: *b\nkind: Lo\n", ""},
		{"a list as metadata", "kind: Lo\nmetadata: [x]\n", ""},
		{"a list as the document", "- kind: Lo\n", ""},
		{"no document", "# only a comment\n", ""},
		{"an alias as metadata in a spec with a key twice", "a: &m {name: one}\no: {m: &m {name: e2e-test}, m: 1}\nkind: Lo\nmetadata: *m\n", ""},
		{"an alias as the name in a spec with a key twice", "a: &n one\no: {m: &n e2e-test, m: 1}\nkind: Lo\nmetadata:\n  name: *n\n", ""},
		{"a key twice and no alias", "o: {k: 1, k: 2}\nkind: Lo\nmetadata:\n  name: e2e-test\n", "e2e-test"},
		{"a key twice and an alias below metadata", "l: &l {a: b}\no: {k: 1, k: 2}\nkind: Lo\nmetadata:\n  name: e2e-test\n  labels: *l\n", "e2e-test"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			docs, err := yqsem.ParseDocs([]byte(tc.src))
			if err != nil {
				t.Fatalf("ParseDocs: %v", err)
			}
			var doc *yaml.Node
			if len(docs) > 0 {
				doc = docs[0]
			}
			if got := specMetadataName(doc); got != tc.want {
				t.Errorf("specMetadataName = %q, want %q", got, tc.want)
			}
		})
	}
}

func TestDispatchMissingSpecFails(t *testing.T) {
	d, _, errBuf := dispatcherFixture(t, &fakeDriver{}, "lo")
	if err := d.Dispatch(t.Context(), "no-such.domain"); err == nil {
		t.Fatal("expected failure")
	}
	if !strings.Contains(errBuf.String(), "cluster spec not found") {
		t.Errorf("stderr = %q", errBuf.String())
	}
}

func TestDispatchInventoryPublishRunsAfterApply(t *testing.T) {
	d, e, _ := dispatcherFixture(t, &fakeDriver{}, "lo")
	order := &eventLog{}
	e.ApplyOne = func(ctx context.Context, job Job, stdout, stderr io.Writer) int {
		order.add("apply")
		return 0
	}
	d.InventoryPublish = func(ctx context.Context, domain, clusterYAML, kubeconfig string) {
		order.add("inventory " + domain)
	}
	if err := d.Dispatch(t.Context(), "test.lok8s.dev"); err != nil {
		t.Fatalf("Dispatch: %v", err)
	}
	if order.pos("apply") == 0 || order.pos("inventory test.lok8s.dev") < order.pos("apply") {
		t.Errorf("inventory did not follow apply: %v", order.events)
	}
}

// --- the bootstrap::apply seam of the operator (ApplyHook) -------------------

func TestApplyHookRunsTheEngine(t *testing.T) {
	p := testPaths(t)
	hook := ApplyHook(p, runnerFunc(func(ctx context.Context, c execx.Cmd) error { return nil }),
		io.Discard, io.Discard, Options{})
	// Functional smoke: the hook runs the real engine (missing kubeconfig →
	// the bash error path).
	spec := filepath.Join(p.Clusters, "test.lok8s.dev", "cluster.lok8s.yaml")
	testutil.WriteFile(t, spec, "kind: Lo\nmetadata:\n  name: x\nspec:\n  bootstrap: []\n")
	if err := hook(t.Context(), "test.lok8s.dev", spec, "/nope/kubeconfig.yaml"); err == nil {
		t.Fatal("missing kubeconfig must error through the hook")
	}
	// And the no-op path succeeds (empty bootstrap, kubeconfig present).
	kc := filepath.Join(p.Base, ".kubeconfig", "x.yaml")
	testutil.WriteFile(t, kc, "")
	if err := hook(t.Context(), "test.lok8s.dev", spec, kc); err != nil {
		t.Fatalf("hook no-op failed: %v", err)
	}
}
