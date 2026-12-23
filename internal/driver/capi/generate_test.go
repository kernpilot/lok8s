package capi

// generate_test.go — the port of tests/unit/capi_test.bats: provider
// detection, resource generation (pinned against a golden rendered ONCE by
// the bash capi::generate — see the header in
// testdata/generate_hetzner.golden's provenance note below), credential
// Secrets, wait_ready, and the template-variable drift gates.
//
// GOLDEN PROVENANCE: testdata/generate_hetzner.golden is the byte-exact
// stdout of the BASH generator,
//
//	source .lok8s/{utils/{verbose,template,spec,credentials,provider}.sh,
//	       drivers/capi/generate}
//	capi::generate tests/fixtures/capi-cluster.lok8s.yaml hetzner
//
// captured read-only (no cluster commands run). Regenerate only when the
// templates or the bash generator change, from the bash — bash wins.

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"testing"

	"gopkg.in/yaml.v3"

	"github.com/kernpilot/lok8s/internal/assets"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/testutil"
	"github.com/kernpilot/lok8s/internal/ui"
)

func hetznerFixture(t *testing.T) string { return fixturePath(t, "capi-cluster.lok8s.yaml") }

// ── DetectProvider ────────────────────────────────────────

func TestDetectProviderExplicitName(t *testing.T) {
	t.Parallel()
	d, _, _ := testDriver(t)
	got, err := d.DetectProvider(hetznerFixture(t))
	if err != nil || got != "hetzner" {
		t.Fatalf("got %q, %v; want hetzner", got, err)
	}
}

func TestDetectProviderLegacyHcloud(t *testing.T) {
	t.Parallel()
	d, _, _ := testDriver(t)
	spec := writeSpec(t, d, "test.dev", "kind: Capi\nmetadata: {name: x}\nspec:\n  hcloud:\n    region: fsn1\n")
	got, err := d.DetectProvider(spec)
	if err != nil || got != "hetzner" {
		t.Fatalf("got %q, %v; want hetzner", got, err)
	}
}

func TestDetectProviderLegacyAWS(t *testing.T) {
	t.Parallel()
	d, _, _ := testDriver(t)
	spec := writeSpec(t, d, "test.dev", "kind: Capi\nmetadata: {name: x}\nspec:\n  aws:\n    region: eu-central-1\n")
	got, err := d.DetectProvider(spec)
	if err != nil || got != "aws" {
		t.Fatalf("got %q, %v; want aws", got, err)
	}
}

// spec.provider.name has the rule of `//` (name: false is no name). The
// legacy inference reads spec.hcloud and spec.aws with the rule of `yq -e`
// in provider::detect (yqsem.ExitStatus), as the KubeOne twin does: false
// and a null are no value, False and an alias are one. A merge key (<<)
// has the rule of yq --yaml-fix-merge-anchor-to-spec: a key of the map
// wins over a merged key, and the first merged map wins.
func TestDetectProviderReadsTheLegacyProviderAsYqDashE(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct {
		name, spec, want string
	}{
		{"hcloud false", "  hcloud: false\n", ""},
		{"hcloud null", "  hcloud: null\n", ""},
		{"hcloud False", "  hcloud: False\n", "hetzner"},
		{"hcloud an alias of false", "  extra: &f false\n  hcloud: *f\n", "hetzner"},
		{"hcloud false, aws a map", "  hcloud: false\n  aws: {region: x}\n", "aws"},
		{"aws false", "  aws: false\n", ""},
		{"aws FALSE", "  aws: FALSE\n", "aws"},
		{"name false", "  provider:\n    name: false\n", ""},
		{"name false, hcloud an empty map", "  provider:\n    name: false\n  hcloud: {}\n", "hetzner"},
		{"name a tagged no", "  provider:\n    name: !!bool no\n", ""},
		{"a merged name", "  p: &p {name: hetzner}\n  provider:\n    <<: *p\n", "hetzner"},
		{"a local name, then a merged name", "  p: &p {name: hetzner}\n  provider:\n    name: aws\n    <<: *p\n", "aws"},
		{"a local hcloud false, then a merged map", "  m: &m {hcloud: {}}\n  hcloud: false\n  <<: *m\n", ""},
		{"a merge list, the first map with hcloud false", "  a: &a {hcloud: false}\n  b: &b {hcloud: {}}\n  <<: [*a, *b]\n", ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			d, _, stderr := testDriver(t)
			spec := writeSpec(t, d, "test.dev", "kind: Capi\nmetadata: {name: x}\nspec:\n"+tc.spec)
			got, err := d.DetectProvider(spec)
			if tc.want == "" {
				if err == nil {
					t.Fatalf("got %q, want the error", got)
				}
				if !strings.Contains(stderr.String(), "No provider found in cluster spec") {
					t.Errorf("stderr = %q", stderr.String())
				}
				return
			}
			if err != nil || got != tc.want {
				t.Fatalf("got %q, %v; want %s", got, err, tc.want)
			}
		})
	}
}

func TestDetectProviderFailsForUnknown(t *testing.T) {
	t.Parallel()
	d, _, stderr := testDriver(t)
	spec := writeSpec(t, d, "test.dev", "kind: Capi\nmetadata: {name: x}\nspec:\n  kubernetes:\n    version: v1.31.10\n")
	if _, err := d.DetectProvider(spec); err == nil {
		t.Fatal("expected error")
	}
	if !strings.Contains(stderr.String(), "No provider found in cluster spec") {
		t.Fatalf("stderr = %q", stderr.String())
	}
}

// ── Generate ──────────────────────────────────────────────

func TestGenerateMatchesBashGolden(t *testing.T) {
	d, _, _ := testDriver(t)
	got, err := d.Generate(hetznerFixture(t), "hetzner")
	if err != nil {
		t.Fatal(err)
	}
	testutil.Golden(t, filepath.Join("testdata", "generate_hetzner.golden"), got, *update)
	if t.Failed() {
		t.FailNow()
	}
	// The bats content pins, kept as belt-and-braces over the byte pin.
	for _, want := range []string{"kind: Cluster", "kind: KubeadmControlPlane", "kind: HetznerCluster", "kind: MachineDeployment"} {
		if !strings.Contains(got, want) {
			t.Errorf("missing %q", want)
		}
	}
	// The rewritten generator targets hcloud only; the hcloud output must
	// never contain a bare-metal template.
	if strings.Contains(got, "HetznerBareMetalMachineTemplate") {
		t.Error("hrobot template rendered (hcloud only)")
	}
}

func TestGenerateLeavesProcessEnvUntouched(t *testing.T) {
	// The bash confined the exports to a subshell so
	// CLUSTER_NAME / K8S_VERSION never leak (they are read by the kubeone
	// driver; a leaked value renders the WRONG cluster on the next call in
	// the same process). The Go render never touches the process env — pin
	// exactly that.
	for _, v := range TemplateVars {
		if err := os.Unsetenv(v); err != nil {
			t.Fatal(err)
		}
	}
	d, _, _ := testDriver(t)
	out, err := d.Generate(hetznerFixture(t), "hetzner")
	if err != nil {
		t.Fatal(err)
	}
	// Positive control: the render really used the values.
	if !strings.Contains(out, "name: test-production") {
		t.Fatalf("the render produced nothing recognisable")
	}
	for _, v := range TemplateVars {
		if got, set := os.LookupEnv(v); set {
			t.Errorf("Generate leaked %s=%q into the process environment", v, got)
		}
	}
}

// Without a local template tree the embedded templates are ejected into
// the project on first use (the "template directory not found" path is
// unreachable with the templates in the binary) and the render is the same.
func TestGenerateEjectsTemplatesOnFirstUse(t *testing.T) {
	d, _, stderr := testDriver(t)
	d.deps.Paths.Lok8s = filepath.Join(t.TempDir(), "nolok8s")
	out, err := d.Generate(hetznerFixture(t), "hetzner")
	if err != nil {
		t.Fatalf("Generate: %v\n%s", err, stderr.String())
	}
	tmpl := filepath.Join(d.deps.Paths.Lok8s, "drivers", "capi", "cluster")
	if _, err := os.Stat(filepath.Join(tmpl, "core", "cluster.yaml")); err != nil {
		t.Fatalf("templates not ejected: %v", err)
	}
	if _, err := os.Stat(filepath.Join(tmpl, assets.MarkerFile)); err != nil {
		t.Fatal("no .lo-origin marker on the ejected template tree")
	}
	// Same bytes as a render over the repo's own tree.
	d2, _, _ := testDriver(t)
	d2.deps.Paths.Lok8s = repoLok8s(t)
	want, err := d2.Generate(hetznerFixture(t), "hetzner")
	if err != nil {
		t.Fatal(err)
	}
	if out != want {
		t.Fatal("render from the ejected templates differs from the repo tree's")
	}
}

func TestGenerateFailsForUnsupportedProvider(t *testing.T) {
	for _, provider := range []string{"gcp", "aws"} {
		d, _, stderr := testDriver(t)
		if _, err := d.Generate(hetznerFixture(t), provider); err == nil {
			t.Fatalf("%s: expected error", provider)
		}
		if !strings.Contains(stderr.String(), "not supported yet") {
			t.Fatalf("%s: stderr = %q", provider, stderr.String())
		}
	}
}

func TestGenerateRequiresSSHKeyName(t *testing.T) {
	d, _, stderr := testDriver(t)
	spec := writeSpec(t, d, "test.dev", `kind: Capi
metadata: {name: nokey}
spec:
  kubernetes: {version: v1.31.10}
  cluster: {domain: nokey.dev}
  provider:
    name: hetzner
    config: {region: fsn1}
`)
	if _, err := d.Generate(spec, "hetzner"); err == nil {
		t.Fatal("expected error")
	}
	if !strings.Contains(stderr.String(), "spec.provider.config.sshKeyName is required for the hetzner CAPI provider") {
		t.Fatalf("stderr = %q", stderr.String())
	}
}

func TestGenerateFailsOnBadPoolNameWithoutPartialStream(t *testing.T) {
	// The dispatch runs the driver with errexit-off semantics, so an
	// unguarded render once flowed on as a control plane with no workers.
	d, _, _ := testDriver(t)
	raw, err := os.ReadFile(hetznerFixture(t))
	if err != nil {
		t.Fatal(err)
	}
	bad := strings.Replace(string(raw), "  workers:\n    general:", "  workers:\n    \"-nope\":", 1)
	if bad == string(raw) {
		t.Fatal("fixture edit did not apply")
	}
	spec := writeSpec(t, d, "test.dev", bad)
	out, err := d.Generate(spec, "hetzner")
	if err == nil {
		t.Fatal("expected error")
	}
	if strings.Contains(out, "kind: Cluster") {
		t.Fatal("a partial manifest stream escaped the failed render")
	}
}

// The pool names are read as the bash reads them (spec::pool_list): a
// spec.workers that the bash cannot read whole stops the render.
func TestGenerateRefusesUnreadableWorkers(t *testing.T) {
	raw, err := os.ReadFile(hetznerFixture(t))
	if err != nil {
		t.Fatal(err)
	}
	const old = "  workers:\n    general:"
	for name, edit := range map[string][2]string{
		"an alias":            {"w: &w {general: {type: cax11}}\n", "  workers: *w\n  unused:\n    general:"},
		"a list":              {"", "  workers: [general]\n  unused:\n    general:"},
		"a text":              {"", "  workers: general\n  unused:\n    general:"},
		"one name text twice": {"", "  workers:\n    1: {type: cax11}\n    \"1\": {type: cax11}\n    general:"},
		"a NUL in a name":     {"", "  workers:\n    \"pool-b\\0\": {type: cax11}\n    general:"},
		"an alias as a name":  {"k: &k pool-b\n", "  workers:\n    *k : {type: cax11}\n    general:"},
		"workers twice":       {"", "  workers: {}\n  workers:\n    general:"},
	} {
		t.Run(name, func(t *testing.T) {
			d, _, stderr := testDriver(t)
			bad := strings.Replace(string(raw), old, edit[1], 1)
			if bad == string(raw) {
				t.Fatal("fixture edit did not apply")
			}
			spec := writeSpec(t, d, "test.dev", edit[0]+bad)
			out, err := d.Generate(spec, "hetzner")
			if err == nil {
				t.Fatal("expected error")
			}
			if out != "" {
				t.Fatalf("a stream escaped the refused read: %q", out)
			}
			if !strings.Contains(stderr.String(), "cannot read the worker pools (spec.workers) of "+spec) {
				t.Errorf("stderr = %q", stderr.String())
			}
		})
	}
}

// ── Placement groups ──────────────────────────────────────

func TestGeneratePlacementGroups(t *testing.T) {
	d, _, _ := testDriver(t)
	raw, err := os.ReadFile(hetznerFixture(t))
	if err != nil {
		t.Fatal(err)
	}
	pg := strings.Replace(string(raw), "    config:\n", "    config:\n      placementGroups: true\n", 1)
	if pg == string(raw) {
		t.Fatal("fixture edit did not apply")
	}
	spec := writeSpec(t, d, "test.dev", pg)
	out, err := d.Generate(spec, "hetzner")
	if err != nil {
		t.Fatal(err)
	}
	docs := yamlDocs(t, out)
	var hetznerCluster, cpTmpl, workerTmpl map[string]any
	for _, doc := range docs {
		kind, _ := doc["kind"].(string)
		name := docName(doc)
		switch {
		case kind == "HetznerCluster":
			hetznerCluster = doc
		case kind == "HCloudMachineTemplate" && strings.HasSuffix(name, "-control-plane"):
			cpTmpl = doc
		case kind == "HCloudMachineTemplate":
			workerTmpl = doc
		}
	}
	pgList, _ := dig(hetznerCluster, "spec", "hcloudPlacementGroups").([]any)
	if len(pgList) != 2 {
		t.Fatalf("hcloudPlacementGroups = %v", pgList)
	}
	for i, want := range []map[string]string{
		{"name": "control-plane", "type": "spread"},
		{"name": "workers", "type": "spread"},
	} {
		got, _ := pgList[i].(map[string]any)
		for k, v := range want {
			if got[k] != v {
				t.Errorf("placement group %d: %s = %v, want %s", i, k, got[k], v)
			}
		}
	}
	if got := dig(cpTmpl, "spec", "template", "spec", "placementGroupName"); got != "control-plane" {
		t.Errorf("control-plane template placementGroupName = %v", got)
	}
	if got := dig(workerTmpl, "spec", "template", "spec", "placementGroupName"); got != "workers" {
		t.Errorf("worker template placementGroupName = %v", got)
	}

	// The documents the yq expression does NOT touch stay byte-identical to
	// the plain golden (the bash pipe left them untouched too).
	golden, err := os.ReadFile(filepath.Join("testdata", "generate_hetzner.golden"))
	if err != nil {
		t.Fatal(err)
	}
	plainDocs := strings.Split(strings.TrimSuffix(string(golden), "\n"), "\n---\n")
	pgDocs := strings.Split(strings.TrimSuffix(out, "\n"), "\n---\n")
	if len(plainDocs) != 7 || len(pgDocs) != 7 {
		t.Fatalf("doc counts: plain=%d pg=%d, want 7", len(plainDocs), len(pgDocs))
	}
	for _, i := range []int{0, 2, 4, 5} { // Cluster, KCP, MachineDeployment, KubeadmConfigTemplate
		if plainDocs[i] != pgDocs[i] {
			t.Errorf("untouched doc %d was reformatted by the placement-group injection", i)
		}
	}
}

func yamlDocs(t *testing.T, stream string) []map[string]any {
	t.Helper()
	var docs []map[string]any
	dec := yaml.NewDecoder(strings.NewReader(stream))
	for {
		var doc map[string]any
		if err := dec.Decode(&doc); err != nil {
			break
		}
		if doc != nil {
			docs = append(docs, doc)
		}
	}
	if len(docs) == 0 {
		t.Fatal("no YAML documents parsed")
	}
	return docs
}

func docName(doc map[string]any) string {
	meta, _ := doc["metadata"].(map[string]any)
	name, _ := meta["name"].(string)
	return name
}

func dig(m map[string]any, path ...string) any {
	var cur any = m
	for _, key := range path {
		mm, ok := cur.(map[string]any)
		if !ok {
			return nil
		}
		cur = mm[key]
	}
	return cur
}

// ── Template-variable drift gates (both ways) ─────────────

// renderedTemplates extracts the template files Generate actually feeds to
// the envsubst, read out of the driver SOURCE rather than restated here
// (restating them would be a third copy of the same fact — the bats gate
// derived them the same way from the bash source).
func renderedTemplates(t *testing.T) []string {
	t.Helper()
	src, err := os.ReadFile("generate.go")
	if err != nil {
		t.Fatal(err)
	}
	root := filepath.Join(repoLok8s(t), "drivers", "capi", "cluster")
	re := regexp.MustCompile(`filepath\.Join\((core|prov), "([A-Za-z0-9._-]+\.yaml)"\)`)
	seen := map[string]bool{}
	var tpls []string
	for _, m := range re.FindAllStringSubmatch(string(src), -1) {
		dir := filepath.Join(root, "core")
		if m[1] == "prov" {
			dir = filepath.Join(root, "providers", "hetzner")
		}
		p := filepath.Join(dir, m[2])
		if !seen[p] {
			seen[p] = true
			tpls = append(tpls, p)
		}
	}
	sort.Strings(tpls)
	return tpls
}

var placeholderRe = regexp.MustCompile(`\$\{[A-Z_][A-Z0-9_]*\}`)

// templatePlaceholders is every ${VAR} placeholder in the rendered
// templates. The cloud-init's own variables are written UNBRACED ($ARCH,
// $RUNC, $CONTAINERD, $KUBERNETES_VERSION) exactly so the whitelist can
// pass them through, which is what makes the braced form a reliable marker
// for "a lok8s template variable".
func templatePlaceholders(t *testing.T, tpls []string) []string {
	t.Helper()
	seen := map[string]bool{}
	var out []string
	for _, tpl := range tpls {
		raw, err := os.ReadFile(tpl)
		if err != nil {
			t.Fatalf("extracted a path that is not a template: %s (%v)", tpl, err)
		}
		for _, m := range placeholderRe.FindAllString(string(raw), -1) {
			name := strings.Trim(m, "${}")
			if !seen[name] {
				seen[name] = true
				out = append(out, name)
			}
		}
	}
	sort.Strings(out)
	return out
}

func TestRenderedTemplatesAreDiscoverable(t *testing.T) {
	t.Parallel()
	// ANTI-VACUITY for the two gates below: both compare a list against a
	// set derived from these files, and both pass trivially if the set is
	// empty.
	tpls := renderedTemplates(t)
	if len(tpls) < 7 {
		t.Fatalf("found only %d rendered template(s) in the driver source — the extraction is stale: %v", len(tpls), tpls)
	}
	phs := templatePlaceholders(t, tpls)
	if len(phs) < 10 {
		t.Fatalf("only %d placeholder(s) across %d templates — the placeholder sweep is broken", len(phs), len(tpls))
	}
}

func TestEveryPlaceholderIsInTemplateVars(t *testing.T) {
	t.Parallel()
	// THE gate the list's own comment promises. A placeholder that is not
	// on the whitelist is not substituted, so its literal ${NAME} is
	// applied to the management cluster — the exact failure the list exists
	// to prevent.
	listed := map[string]bool{}
	for _, v := range TemplateVars {
		listed[v] = true
	}
	var untracked []string
	for _, ph := range templatePlaceholders(t, renderedTemplates(t)) {
		if !listed[ph] {
			untracked = append(untracked, ph)
		}
	}
	if len(untracked) > 0 {
		t.Fatalf("these placeholders are rendered but not in TemplateVars (the literal text would be applied): %v", untracked)
	}
}

func TestEveryTemplateVarIsUsed(t *testing.T) {
	t.Parallel()
	// The other direction. A name left behind after a template drops it is
	// carried for nothing and reads as a live contract to the next author.
	used := map[string]bool{}
	for _, ph := range templatePlaceholders(t, renderedTemplates(t)) {
		used[ph] = true
	}
	var dead []string
	for _, v := range TemplateVars {
		if !used[v] {
			dead = append(dead, v)
		}
	}
	if len(dead) > 0 {
		t.Fatalf("these TemplateVars entries appear in no rendered template: %v", dead)
	}
}

// ── EnsureCredentialsSecret ───────────────────────────────

func TestEnsureCredentialsHetznerSecret(t *testing.T) {
	t.Setenv("HCLOUD_TOKEN", "test-token")
	t.Setenv("HROBOT_USER", "")
	t.Setenv("HROBOT_PASSWORD", "")
	d, runner, _ := testDriver(t)
	if err := d.EnsureCredentialsSecret(t.Context(), hetznerFixture(t), "hetzner", "/tmp/kubeconfig.yaml"); err != nil {
		t.Fatal(err)
	}
	if len(runner.calls) != 2 {
		t.Fatalf("calls = %d, want create|apply pair", len(runner.calls))
	}
	create := argvLine(runner.calls[0])
	for _, want := range []string{
		"kubectl create secret generic test-production-credentials",
		"--namespace capi-system",
		"--kubeconfig /tmp/kubeconfig.yaml",
		"--from-env-file=/dev/stdin",
		"--dry-run=client -o yaml",
	} {
		if !strings.Contains(create, want) {
			t.Errorf("create argv missing %q:\n%s", want, create)
		}
	}
	// The token travels on stdin, never on argv.
	if strings.Contains(create, "test-token") || strings.Contains(create, "--from-literal") {
		t.Errorf("credentials on argv:\n%s", create)
	}
	if want := "hcloud-token=test-token\nrobot-user=\nrobot-password=\n"; runner.stdins[0] != want {
		t.Errorf("env file on stdin = %q, want %q", runner.stdins[0], want)
	}
	if got := argvLine(runner.calls[1]); got != "kubectl apply --kubeconfig /tmp/kubeconfig.yaml -f -" {
		t.Errorf("apply argv = %q", got)
	}
}

// A value with a CR or LF would end its env-file line and start another
// key, so the Secret is never built from it.
func TestEnsureCredentialsRefusesNewlineInValue(t *testing.T) {
	t.Setenv("HCLOUD_TOKEN", "test-token")
	t.Setenv("HROBOT_USER", "")
	t.Setenv("HROBOT_PASSWORD", "pw\nhcloud-token=stolen")
	d, runner, stderr := testDriver(t)
	if err := d.EnsureCredentialsSecret(t.Context(), hetznerFixture(t), "hetzner", "/tmp/kubeconfig.yaml"); err == nil {
		t.Fatal("expected an error")
	}
	if !strings.Contains(stderr.String(), "environment variable HROBOT_PASSWORD must not contain a newline") {
		t.Fatalf("stderr = %q", stderr.String())
	}
	if len(runner.calls) != 0 {
		t.Fatal("kubectl must not run with a value that breaks the env file")
	}
}

// The Robot credentials in the env file, as capi::_credential_env_file
// takes them: a CR or an LF is refused with the newline line of the bash
// twin, before kubectl runs. A tab or a DEL stays inside its line (kubectl
// keeps it in the value), and both twins pass it on. The subtests are
// named by a label, never by a value.
func TestEnsureCredentialsRobotControlCharacters(t *testing.T) {
	keys := map[string]string{"HROBOT_USER": "robot-user", "HROBOT_PASSWORD": "robot-password"}
	forms := []struct {
		label  string
		value  func(key string) string
		refuse bool
	}{
		{"CR", func(key string) string { return key + "-not-real\r" }, true},
		{"LF", func(key string) string { return key + "-not\nreal" }, true},
		{"TAB", func(key string) string { return key + "-not\treal" }, false},
		{"DEL", func(key string) string { return key + "-not-real\x7f" }, false},
	}
	for _, name := range []string{"HROBOT_USER", "HROBOT_PASSWORD"} {
		key := keys[name]
		for _, form := range forms {
			value := form.value(key)
			t.Run(name+"/"+form.label, func(t *testing.T) {
				t.Setenv("HCLOUD_TOKEN", "test-token")
				t.Setenv("HROBOT_USER", "robot-user-not-real")
				t.Setenv("HROBOT_PASSWORD", "robot-password-not-real")
				t.Setenv(name, value)
				d, runner, stderr := testDriver(t)
				err := d.EnsureCredentialsSecret(t.Context(), hetznerFixture(t), "hetzner", "/tmp/kubeconfig.yaml")
				if form.refuse {
					if !errors.Is(err, ui.ErrHandled) {
						t.Fatalf("error %v, want ErrHandled", err)
					}
					if got, want := err.Error(), "credentials: "+name+" contains a newline"; got != want {
						t.Errorf("error %q, want %q", got, want)
					}
					if got, want := stderr.String(), "[error] environment variable "+name+" must not contain a newline\n"; got != want {
						t.Errorf("stderr %q, want %q", got, want)
					}
					if strings.Contains(stderr.String()+err.Error(), key) {
						t.Errorf("the output holds the value: %q %v", stderr.String(), err)
					}
					if len(runner.calls) != 0 {
						t.Errorf("kubectl ran: %d calls", len(runner.calls))
					}
					return
				}
				if err != nil || stderr.Len() != 0 {
					t.Fatalf("a %s was refused: %v %q", form.label, err, stderr.String())
				}
				if len(runner.calls) != 2 || !strings.Contains(runner.stdins[0], "\n"+key+"="+value+"\n") {
					t.Errorf("calls %d, env file %q", len(runner.calls), runner.stdins)
				}
			})
		}
	}
}

// pipefail: a failed create is the function's status when the apply
// passes; the apply still runs, as the second half of the pipeline did.
func TestEnsureCredentialsCreateFailurePropagates(t *testing.T) {
	t.Setenv("HCLOUD_TOKEN", "test-token")
	t.Setenv("HROBOT_USER", "")
	t.Setenv("HROBOT_PASSWORD", "")
	d, runner, _ := testDriver(t)
	createErr := errors.New("create: rc 1")
	runner.handler = func(c execx.Cmd, _ string) error {
		if c.Args[0] == "create" {
			return createErr
		}
		return nil
	}
	err := d.EnsureCredentialsSecret(t.Context(), hetznerFixture(t), "hetzner", "/tmp/kubeconfig.yaml")
	if !errors.Is(err, createErr) {
		t.Fatalf("err = %v, want the create's", err)
	}
	if len(runner.calls) != 2 || runner.calls[1].Args[0] != "apply" {
		t.Fatalf("the apply must still run after a failed create: %d calls", len(runner.calls))
	}
}

func TestEnsureCredentialsUnknownProvider(t *testing.T) {
	d, runner, stderr := testDriver(t)
	if err := d.EnsureCredentialsSecret(t.Context(), hetznerFixture(t), "gcp", "/tmp/kubeconfig.yaml"); err == nil {
		t.Fatal("expected error")
	}
	if !strings.Contains(stderr.String(), "unknown provider 'gcp' for credential check") {
		t.Fatalf("stderr = %q", stderr.String())
	}
	if len(runner.calls) != 0 {
		t.Fatal("no kubectl call may happen for an unknown provider")
	}
}

func TestEnsureCredentialsAWSSecret(t *testing.T) {
	t.Setenv("AWS_ACCESS_KEY_ID", "AKIAIOSFODNN7EXAMPLE")
	t.Setenv("AWS_SECRET_ACCESS_KEY", "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY")
	t.Setenv("AWS_REGION", "eu-central-1")
	d, runner, _ := testDriver(t)
	if err := d.EnsureCredentialsSecret(t.Context(), hetznerFixture(t), "aws", "/tmp/kubeconfig.yaml"); err != nil {
		t.Fatal(err)
	}
	create := argvLine(runner.calls[0])
	if !strings.Contains(create, "--from-env-file=/dev/stdin") || strings.Contains(create, "AKIAIOSFODNN7EXAMPLE") || strings.Contains(create, "wJalrXUtnFEMI") {
		t.Errorf("credentials must travel on stdin, not argv:\n%s", create)
	}
	if want := "access-key-id=AKIAIOSFODNN7EXAMPLE\nsecret-access-key=wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY\nregion=eu-central-1\n"; runner.stdins[0] != want {
		t.Errorf("env file on stdin = %q, want %q", runner.stdins[0], want)
	}
}

func TestEnsureCredentialsAWSMissingKey(t *testing.T) {
	t.Setenv("AWS_ACCESS_KEY_ID", "")
	t.Setenv("AWS_SECRET_ACCESS_KEY", "")
	t.Setenv("AWS_REGION", "")
	d, _, stderr := testDriver(t)
	if err := d.EnsureCredentialsSecret(t.Context(), hetznerFixture(t), "aws", "/tmp/kubeconfig.yaml"); err == nil {
		t.Fatal("expected error")
	}
	if !strings.Contains(stderr.String(), "AWS_ACCESS_KEY_ID") {
		t.Fatalf("stderr = %q", stderr.String())
	}
}

// ── WaitReady ─────────────────────────────────────────────

func TestWaitReadyProvisioned(t *testing.T) {
	d, runner, _ := testDriver(t)
	runner.handler = func(c execx.Cmd, stdin string) error {
		if c.Stdout != nil {
			c.Stdout.Write([]byte("Provisioned"))
		}
		return nil
	}
	if err := d.WaitReady(t.Context(), "/tmp/kubeconfig.yaml", "test-cluster", "", 5); err != nil {
		t.Fatal(err)
	}
	want := "kubectl get cluster test-cluster --namespace default --kubeconfig /tmp/kubeconfig.yaml -o jsonpath={.status.phase}"
	if got := argvLine(runner.calls[0]); got != want {
		t.Errorf("argv = %q\nwant  %q", got, want)
	}
}

func TestWaitReadyTimesOut(t *testing.T) {
	d, runner, stderr := testDriver(t)
	runner.handler = func(c execx.Cmd, stdin string) error {
		if c.Stdout != nil {
			c.Stdout.Write([]byte("Pending"))
		}
		return nil
	}
	if err := d.WaitReady(t.Context(), "/tmp/kubeconfig.yaml", "test-cluster", "", 1); err == nil {
		t.Fatal("expected timeout error")
	}
	if !strings.Contains(stderr.String(), "Timed out waiting for cluster test-cluster (1s)") {
		t.Fatalf("stderr = %q", stderr.String())
	}
}

// A cancelled context ends the wait loop through the sleep seam: no
// remaining polls, no timeout line, the context error comes back.
func TestWaitReadyStopsOnCancel(t *testing.T) {
	d, runner, stderr := testDriver(t)
	runner.handler = func(c execx.Cmd, stdin string) error {
		if c.Stdout != nil {
			c.Stdout.Write([]byte("Pending"))
		}
		return nil
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	err := d.WaitReady(ctx, "/tmp/kubeconfig.yaml", "test-cluster", "", 600)
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("err = %v, want context.Canceled", err)
	}
	if len(runner.calls) != 1 {
		t.Errorf("polls after the cancel: %d calls, want 1", len(runner.calls))
	}
	if strings.Contains(stderr.String(), "Timed out") {
		t.Errorf("a cancel is not a timeout: %q", stderr.String())
	}
}
