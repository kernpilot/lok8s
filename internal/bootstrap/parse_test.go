package bootstrap

// parse_test.go — the Go port of the _resolve_entries + _parse_entry halves
// of tests/unit/bootstrap_test.bats: entry resolution (per-driver default
// policy) and the entry parser (both schemas, every validation rejection),
// with the bash error strings pinned exactly.

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/config"
	"github.com/kernpilot/lok8s/internal/fsutil"
	"github.com/kernpilot/lok8s/internal/testutil"
	"github.com/kernpilot/lok8s/internal/yqsem"
)

func testPaths(t *testing.T) *config.Paths {
	t.Helper()
	base := t.TempDir()
	p := &config.Paths{
		Base:     base,
		Bin:      filepath.Join(base, ".bin"),
		Lok8s:    filepath.Join(base, ".lok8s"),
		Clusters: filepath.Join(base, "clusters"),
	}
	for _, d := range []string{p.Lok8s + "/addons", p.Clusters + "/test.lok8s.dev"} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	return p
}

// mkChartAddon lays down the minimal chart addon the bats setup created
// (testcni with chart.yaml), so `values:`/`valueFiles:` are legal on it.
func mkChartAddon(t *testing.T, p *config.Paths, name string) string {
	t.Helper()
	dir := filepath.Join(p.Lok8s, "addons", name)
	testutil.WriteFile(t, filepath.Join(dir, "chart.yaml"),
		"apiVersion: khelm.mgoltzsche.github.com/v2\nkind: ChartRenderer\nmetadata:\n  name: "+name+"\nvalueFiles:\n  - values.yaml\n")
	return dir
}

// --- bootstrap::_resolve_entries -------------------------------------------

func resolveFromSpec(t *testing.T, spec, kind string) []string {
	t.Helper()
	f := filepath.Join(t.TempDir(), "cluster.lok8s.yaml")
	testutil.WriteFile(t, f, spec)
	entries, err := ResolveEntries(f, kind)
	if err != nil {
		t.Fatalf("ResolveEntries: %v", err)
	}
	return entries
}

func TestResolveEntriesExplicitListInOrder(t *testing.T) {
	t.Parallel()
	got := resolveFromSpec(t, "kind: Lo\nspec:\n  bootstrap: [cilium, ./targets/foo, /abs/bar]\n", "lo")
	want := []string{`"cilium"`, `"./targets/foo"`, `"/abs/bar"`}
	if strings.Join(got, "\n") != strings.Join(want, "\n") {
		t.Errorf("got %v, want %v", got, want)
	}
}

func TestResolveEntriesDropsCommentsKeepsBlockMaps(t *testing.T) {
	t.Parallel()
	// Comments must not become bogus addon names; a BLOCK-style map entry
	// must survive as ONE compact-JSON element.
	got := resolveFromSpec(t, `kind: Capi
spec:
  # leading comment
  bootstrap:
    - cilium
    # a comment between entries
    - ccm:
        networking:
          enabled: true
`, "capi")
	if len(got) != 2 {
		t.Fatalf("got %d entries: %v", len(got), got)
	}
	if got[0] != `"cilium"` {
		t.Errorf("entry 0 = %q", got[0])
	}
	if got[1] != `{"ccm":{"networking":{"enabled":true}}}` {
		t.Errorf("entry 1 = %q", got[1])
	}
}

func TestResolveEntriesExplicitEmptyOptsOut(t *testing.T) {
	t.Parallel()
	if got := resolveFromSpec(t, "kind: Lo\nspec:\n  bootstrap: []\n", "lo"); len(got) != 0 {
		t.Errorf("explicit [] must opt out, got %v", got)
	}
}

// A merge key on the path to spec.bootstrap is the error of the form check
// of the apply paths, also next to an own spec.bootstrap and when spec
// holds only the merge key: yq follows it to spec.bootstrap and Lookup
// does not, so lo reads no entry from such a spec. A merge key twice in one
// mapping is a key twice, which the check names first, for the whole file.
// Bash twin: "_resolve_entries: a merge key on the path to spec.bootstrap
// is the error of the form check".
func TestResolveEntriesRefusesAMergeKeyOnThePath(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct{ src, problem string }{
		{"kind: Lo\nspec:\n  <<: {bootstrap: [a]}\n", yqsem.FormMergeKey},
		{"kind: Lo\nspec:\n  bootstrap: []\n  <<: {bootstrap: [a]}\n", yqsem.FormMergeKey},
		{"kind: Lo\nspec:\n  <<: {bootstrap: [a]}\n  bootstrap: [cilium]\n", yqsem.FormMergeKey},
		{"kind: Lo\n<<: {spec: {bootstrap: [a]}}\n", yqsem.FormMergeKey},
		{"kind: Lo\nspec:\n  <<: {x: 1}\n  <<: {y: 2}\n  bootstrap: []\n", yqsem.FormUnreadable},
	} {
		f := filepath.Join(t.TempDir(), "cluster.lok8s.yaml")
		testutil.WriteFile(t, f, tc.src)
		got, err := ResolveEntries(f, "lo")
		var ee *EntriesError
		if !errors.As(err, &ee) || ee.Problem != tc.problem || ee.Spec != f || got != nil {
			t.Errorf("%q: entries %v, error %v; want the error of %q", tc.src, got, err, tc.problem)
			continue
		}
		if want := "bootstrap: " + f + " holds " + tc.problem + ", which lo does not stack"; err.Error() != want {
			t.Errorf("%q: error %q, want %q", tc.src, err, want)
		}
	}
}

// TestResolveEntriesRefusesADocumentOrASpecThatIsNotAMapping: a document
// or a spec that is a list or a scalar is the error of the form check of
// the apply paths, never the default of the driver: such a node holds no
// spec.bootstrap, and yq cannot index a list in bash. A null spec reads as
// no spec.bootstrap (the default). Bash twin: "_resolve_entries: a
// document or a spec that is not a mapping is the error of the form
// check".
func TestResolveEntriesRefusesADocumentOrASpecThatIsNotAMapping(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct{ src, problem string }{
		{"- kind: Lo\n", yqsem.FormRoot},
		{"x\n", yqsem.FormRoot},
		{"kind: Lo\nspec: [a]\n", yqsem.FormSpec},
		{"kind: Lo\nspec: x\n", yqsem.FormSpec},
		{"kind: Lo\nspec: 5\n", yqsem.FormSpec},
	} {
		f := filepath.Join(t.TempDir(), "cluster.lok8s.yaml")
		testutil.WriteFile(t, f, tc.src)
		got, err := ResolveEntries(f, "lo")
		var ee *EntriesError
		if !errors.As(err, &ee) || ee.Problem != tc.problem || ee.Spec != f || got != nil {
			t.Errorf("%q: entries %v, error %v; want the error of %q", tc.src, got, err, tc.problem)
			continue
		}
		if want := "bootstrap: " + f + " holds " + tc.problem + ", which lo does not stack"; err.Error() != want {
			t.Errorf("%q: error %q, want %q", tc.src, err, want)
		}
	}
	if got := resolveFromSpec(t, "kind: Lo\nspec: ~\n", "lo"); len(got) != 1 || got[0] != "cilium" {
		t.Errorf("a null spec: got %v, want [cilium]", got)
	}
}

func TestResolveEntriesAbsentDefaultsToCiliumForLo(t *testing.T) {
	t.Parallel()
	got := resolveFromSpec(t, "kind: Lo\nspec:\n  network: {cidr: 10.0.0.0/16}\n", "lo")
	if len(got) != 1 || got[0] != "cilium" {
		t.Errorf("got %v, want [cilium]", got)
	}
	// An empty file has no spec.bootstrap, and the form check finds no
	// form in it (bats twin: the last check of "_resolve_entries: a read
	// that does not give every entry in full is an error").
	if got := resolveFromSpec(t, "", "lo"); len(got) != 1 || got[0] != "cilium" {
		t.Errorf("empty file: got %v, want [cilium]", got)
	}
}

func TestResolveEntriesAbsentIsEmptyForManagedDrivers(t *testing.T) {
	t.Parallel()
	// KubeOne deploys its own cilium during apply; Capi/Kkp bring their CNI
	// from the management cluster (a blanket default caused stray cilium
	// applies on managed clusters).
	for _, kind := range []string{"kubeone", "capi", "kkp"} {
		if got := resolveFromSpec(t, "kind: X\nspec:\n  provider: {name: hetzner}\n", kind); len(got) != 0 {
			t.Errorf("kind %s: got %v, want empty", kind, got)
		}
	}
}

// TestResolveEntriesRefusesAValueThatJSONCannotHold: bash reads the entries
// as JSON, and yq cannot write a .nan or .inf float there. The form check
// of the apply paths refuses each such value first, by its form: a plain
// .nan or .inf in any case (also .Nan, which YAML reads as a string), a
// tag, an alias, and a plain key .nan (the bats twin:
// "bootstrap::_resolve_entries fails on a value that JSON cannot hold"). A
// quoted ".nan" is a string and passes.
func TestResolveEntriesRefusesAValueThatJSONCannotHold(t *testing.T) {
	t.Parallel()
	const tmpl = "kind: Lo\nspec:\n  bootstrap:\n    - cilium: {values: {a: %s}}\n"
	write := func(spec string) string {
		f := filepath.Join(t.TempDir(), "cluster.lok8s.yaml")
		testutil.WriteFile(t, f, spec)
		return f
	}
	type refusal struct{ spec, problem string }
	refused := []refusal{}
	for _, v := range []string{".nan", ".NaN", ".inf", "-.Inf", "+.INF", "[1, .nan]", "{b: .inf}", ".Nan"} {
		refused = append(refused, refusal{fmt.Sprintf(tmpl, v), yqsem.FormNonFinite})
	}
	refused = append(refused,
		refusal{fmt.Sprintf(tmpl, "!!float .nan"), yqsem.FormTag},
		refusal{fmt.Sprintf(tmpl, "{.nan: 1}"), yqsem.FormPlainKey},
		refusal{"kind: Lo\nx: &n .nan\nspec:\n  bootstrap:\n    - cilium: {values: {a: *n}}\n", yqsem.FormAnchor},
	)
	for _, r := range refused {
		f := write(r.spec)
		_, err := ResolveEntries(f, "lo")
		if want := "bootstrap: " + f + " holds " + r.problem + ", which lo does not stack"; err == nil || err.Error() != want {
			t.Errorf("error = %v, want %q, for:\n%s", err, want, r.spec)
		}
	}
	if _, err := ResolveEntries(write(fmt.Sprintf(tmpl, `".nan"`)), "lo"); err != nil {
		t.Errorf(`value ".nan": %v`, err)
	}
}

// --- bootstrap::_parse_entry ------------------------------------------------

func mustParse(t *testing.T, p *config.Paths, entry string) *Entry {
	t.Helper()
	var errBuf bytes.Buffer
	e, err := ParseEntry(p, &errBuf, "test.lok8s.dev", entry)
	if err != nil {
		t.Fatalf("ParseEntry(%q): %v\nstderr: %s", entry, err, errBuf.String())
	}
	return e
}

func mustFail(t *testing.T, p *config.Paths, entry, wantMsg string) {
	t.Helper()
	var errBuf bytes.Buffer
	_, err := ParseEntry(p, &errBuf, "test.lok8s.dev", entry)
	if err == nil {
		t.Fatalf("ParseEntry(%q) succeeded, want error containing %q", entry, wantMsg)
	}
	if !strings.Contains(errBuf.String(), wantMsg) {
		t.Errorf("ParseEntry(%q) stderr = %q, want substring %q", entry, errBuf.String(), wantMsg)
	}
}

func TestParseEntryBareName(t *testing.T) {
	p := testPaths(t)
	e := mustParse(t, p, `"cilium"`)
	// The fixture holds no cilium: the parser peeks at the embedded copy
	// (temp dir, nothing written into the project) and flags it builtin.
	if e.Name != "cilium" || !e.Builtin || filepath.Base(e.Dir) != "cilium" || !fsutil.DirExists(e.Dir) || strings.HasPrefix(e.Dir, p.Lok8s) {
		t.Errorf("name/dir/builtin = %q/%q/%v", e.Name, e.Dir, e.Builtin)
	}
	if fsutil.DirExists(p.Lok8s + "/addons/cilium") {
		t.Error("ParseEntry ejected into the project")
	}
	if e.Inline != "" || e.EnvLines != "" || e.Wait || len(e.Deps) != 0 || e.Explicit {
		t.Errorf("unexpected fields: %+v", e)
	}
	// A name the binary does not ship resolves to its would-be local dir
	// (the bash path), so "not found" keeps its wording.
	e = mustParse(t, p, `"nope"`)
	if !e.Builtin || e.Dir != p.Lok8s+"/addons/nope" {
		t.Errorf("unknown addon dir = %q builtin=%v", e.Dir, e.Builtin)
	}
}

func TestParseEntryBareNameLocalCopyWins(t *testing.T) {
	p := testPaths(t)
	os.MkdirAll(p.Lok8s+"/addons/cilium", 0o755)
	os.WriteFile(p.Lok8s+"/addons/cilium/chart.yaml", []byte("kind: ChartRenderer\n"), 0o644)
	e := mustParse(t, p, `"cilium"`)
	if e.Dir != p.Lok8s+"/addons/cilium" || !e.Builtin {
		t.Errorf("local copy did not win: %q builtin=%v", e.Dir, e.Builtin)
	}
}

func TestParseEntryDefaultBareWordEntry(t *testing.T) {
	// The lo default rides through as the bare word `cilium` (no JSON
	// quoting) — the parser must treat it identically to "cilium".
	p := testPaths(t)
	e := mustParse(t, p, "cilium")
	if e.Name != "cilium" || !e.Builtin || filepath.Base(e.Dir) != "cilium" || !fsutil.DirExists(e.Dir) {
		t.Errorf("name/dir = %q/%q", e.Name, e.Dir)
	}
}

func TestParseEntryRelativePath(t *testing.T) {
	p := testPaths(t)
	e := mustParse(t, p, `"./targets/foo"`)
	if e.Name != "foo" {
		t.Errorf("name = %q", e.Name)
	}
	// The un-normalized /./ join is the bash contract.
	if e.Dir != p.Clusters+"/test.lok8s.dev/./targets/foo" {
		t.Errorf("dir = %q", e.Dir)
	}
}

func TestParseEntryAbsolutePathUnderBase(t *testing.T) {
	p := testPaths(t)
	e := mustParse(t, p, `"/abs/bar"`)
	if e.Name != "bar" || e.Dir != p.Base+"/abs/bar" {
		t.Errorf("name/dir = %q/%q", e.Name, e.Dir)
	}
}

func TestParseEntryValuesMap(t *testing.T) {
	p := testPaths(t)
	mkChartAddon(t, p, "testcni")
	e := mustParse(t, p, `{"testcni":{"values":{"shared_all":"inline","nested":{"k":1}}}}`)
	if e.Name != "testcni" {
		t.Errorf("name = %q", e.Name)
	}
	if !strings.Contains(e.Inline, "shared_all: inline") && !strings.Contains(e.Inline, `shared_all: "inline"`) {
		t.Errorf("inline = %q", e.Inline)
	}
	if !strings.Contains(e.Inline, "k: 1") {
		t.Errorf("inline nested lost: %q", e.Inline)
	}
	if e.EnvLines != "" || e.Wait || len(e.Deps) != 0 {
		t.Errorf("unexpected fields: %+v", e)
	}
}

func TestParseEntryValuesEnvWait(t *testing.T) {
	p := testPaths(t)
	mkChartAddon(t, p, "testcni")
	e := mustParse(t, p, `{"testcni":{"values":{"a":1},"env":{"LOK8S_USER_FOO":"bar","LOK8S_USER_BAZ":"qux"},"wait":true}}`)
	if !e.Wait {
		t.Error("wait not parsed")
	}
	for _, want := range []string{"LOK8S_USER_FOO=bar", "LOK8S_USER_BAZ=qux"} {
		found := false
		for l := range strings.SplitSeq(e.EnvLines, "\n") {
			if l == want {
				found = true
			}
		}
		if !found {
			t.Errorf("env line %q missing from %q", want, e.EnvLines)
		}
	}
}

func TestParseEntryLegacyWholeMapIsHelmValues(t *testing.T) {
	p := testPaths(t)
	mkChartAddon(t, p, "testcni")
	e := mustParse(t, p, `{"testcni":{"encryption":{"enabled":true}}}`)
	if !strings.Contains(e.Inline, "enabled: true") {
		t.Errorf("legacy values lost: %q", e.Inline)
	}
	if e.EnvLines != "" || e.Wait || len(e.Deps) != 0 {
		t.Errorf("unexpected fields: %+v", e)
	}
}

// The inline values lose only the line end of their last line, which the
// render writes again: the newlines before it belong to a keep-chomped last
// value (`|+`). The bats twin is "_parse_entry keeps the trailing newlines
// of a multi-line last value" in tests/unit/bootstrap_test.bats.
func TestParseEntryInlineValuesKeepTheTrailingNewlinesOfTheLastValue(t *testing.T) {
	p := testPaths(t)
	mkChartAddon(t, p, "testcni")
	writeValueFile(t, p, "vf/base.yaml", "base: 1\n")
	for _, tc := range []struct{ name, entry, inline, text string }{
		{"a literal block", `{"testcni":{"values":{"a":1,"text":"alpha\n\n\n"}}}`,
			"a: 1\ntext: |+\n  alpha\n\n", "alpha\n\n\n"},
		// yaml.v3 writes a string with a space before a line break in
		// double quotes; yq writes a literal block (the same value).
		{"a space before the line breaks", `{"testcni":{"values":{"a":1,"text":"alpha \n\n\n"}}}`,
			"a: 1\ntext: \"alpha \\n\\n\\n\"", "alpha \n\n\n"},
		{"the legacy form", `{"testcni":{"a":1,"text":"alpha\n\n\n"}}`,
			"a: 1\ntext: |+\n  alpha\n\n", "alpha\n\n\n"},
		{"the pre-merge of the valueFiles", `{"testcni":{"valueFiles":["./vf/base.yaml"],"values":{"text":"alpha\n\n\n"}}}`,
			"base: 1\ntext: |+\n  alpha\n\n", "alpha\n\n\n"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			e := mustParse(t, p, tc.entry)
			if e.Inline != tc.inline {
				t.Errorf("inline = %q, want %q", e.Inline, tc.inline)
			}
			// The render writes the inline values with one line end.
			if got := yamlPath(t, e.Inline+"\n", "text"); got != tc.text {
				t.Errorf("text = %q, want %q", got, tc.text)
			}
		})
	}
}

// A string of the inline values that YAML 1.1 reads as a bool keeps double
// quotes, also as a key: Helm reads values with YAML 1.1, where a plain
// `on` is true. Other strings lose their quotes where YAML 1.2 lets them.
// The bats twin is "_parse_entry quotes a string that YAML 1.1 reads as a
// bool" in tests/unit/bootstrap_test.bats.
func TestParseEntryInlineValuesQuoteTheStringsThatYAML11ReadsAsBools(t *testing.T) {
	p := testPaths(t)
	mkChartAddon(t, p, "testcni")
	const want = "\"on\": \"on\"\nmode: \"off\"\nlist:\n  - \"yes\"\n  - \"N\"\n  - 2\nplain: onion\nb: true\nt: \"true\""
	for _, entry := range []string{
		`{"testcni":{"values":{"on":"on","mode":"off","list":["yes","N",2],"plain":"onion","b":true,"t":"true"}}}`,
		`{"testcni":{"on":"on","mode":"off","list":["yes","N",2],"plain":"onion","b":true,"t":"true"}}`,
	} {
		if e := mustParse(t, p, entry); e.Inline != want {
			t.Errorf("%s: inline = %q, want %q", entry, e.Inline, want)
		}
	}
}

func TestParseEntryValuesOnNonChartTargetRejected(t *testing.T) {
	p := testPaths(t)
	testutil.WriteFile(t, filepath.Join(p.Clusters, "test.lok8s.dev/targets/raw/kustomization.yaml"),
		"apiVersion: kustomize.config.k8s.io/v1beta1\nkind: Kustomization\n")
	mustFail(t, p, `{"./targets/raw":{"values":{"x":1}}}`, "not a chart addon")
}

// Values need a chart addon in each form: values:, valueFiles: and the
// legacy form (the whole map is the chart values). lo stacks values into
// chart.yaml only, so a target that exists and has no chart.yaml (a
// kustomize target, or an addon whose renderer file has another name) would
// drop them without a word. Each error ends with the fix. An empty map gives
// no values and passes. The bats twin: "_parse_entry: values on a non-chart
// target are an error, in each form" in tests/unit/bootstrap_test.bats.
func TestParseEntryChartValuesOnNonChartTargetRejected(t *testing.T) {
	p := testPaths(t)
	testutil.WriteFile(t, filepath.Join(p.Clusters, "test.lok8s.dev/targets/raw/kustomization.yaml"),
		"apiVersion: kustomize.config.k8s.io/v1beta1\nkind: Kustomization\n")
	testutil.WriteFile(t, filepath.Join(p.Clusters, "test.lok8s.dev/vf/x.yaml"), "x: 1\n")
	testutil.WriteFile(t, filepath.Join(p.Lok8s, "addons/plain/webhook.yaml"),
		"apiVersion: khelm.mgoltzsche.github.com/v2\nkind: ChartRenderer\nmetadata:\n  name: plain\n")
	const fix = "lo stacks values only into chart.yaml, so the render would drop them. First check why the folder has no chart.yaml (for example, a git checkout that is not complete). If the addon has no chart.yaml, remove the values from the entry. To apply those settings, configure the renderer of the addon or patch its manifests"
	for _, tc := range []struct{ entry, want string }{
		{`{"./targets/raw":{"x":1}}`, "bootstrap: './targets/raw' sets chart values (the map of the entry) but is not a chart addon (no chart.yaml under "},
		{`{"./targets/raw":{"x":1}}`, "/targets/raw); chart values are helm-only: " + fix},
		{`{"plain":{"image":{"tag":"v1"}}}`, "bootstrap: 'plain' sets chart values (the map of the entry) but is not a chart addon (no chart.yaml under "},
		{`{"plain":{"image":{"tag":"v1"}}}`, "/addons/plain); chart values are helm-only: " + fix},
		{`{"./targets/raw":{"values":{"x":1}}}`, "'values:' is helm-only: " + fix},
		{`{"./targets/raw":{"valueFiles":["./vf/x.yaml"]}}`, "'valueFiles:' is helm-only: " + fix},
	} {
		mustFail(t, p, tc.entry, tc.want)
	}
	if e := mustParse(t, p, `{"./targets/raw":{}}`); !strings.HasSuffix(e.Dir, "/targets/raw") {
		t.Errorf("an empty map: dir %q", e.Dir)
	}
}

// A legacy map on an addon or a target that does not exist parses without
// a line: the plan reports "addon not found" (the rows of
// TestAPlanningErrorStopsThePreflightBeforeTheDriver). The bats twin: the
// same rows in "_parse_entry: values on a non-chart target are an error, in
// each form".
func TestParseEntryLegacyMapOnAMissingFolderIsSilent(t *testing.T) {
	p := testPaths(t)
	for _, entry := range []string{`{"nope":{"x":1}}`, `{"./targets/absent":{"x":1}}`} {
		var errBuf bytes.Buffer
		if _, err := ParseEntry(p, &errBuf, "test.lok8s.dev", entry); err != nil || errBuf.Len() != 0 {
			t.Errorf("ParseEntry(%q) = %v, stderr %q; want no error and no line", entry, err, errBuf.String())
		}
	}
}

// A built-in addon that lo serves from its temporary copy of the files of
// the binary (Embedded): cilium has a chart.yaml and takes a legacy map.
// cert-manager-webhook-hetzner has none: each of the three errors names the
// built-in addon (never the temporary folder) and ends the fix with its
// eject. A folder of the project with the name cilium and no chart.yaml
// replaces the built-in cilium, and the error names that folder (the bats
// twin has no built-in addon and runs only this row).
func TestParseEntryChartValuesOnABuiltinAddon(t *testing.T) {
	p := testPaths(t)
	if e := mustParse(t, p, `{"cilium":{"x":1}}`); !e.Embedded || e.Inline != "x: 1" {
		t.Errorf("the built-in cilium: embedded %v, inline %q", e.Embedded, e.Inline)
	}
	const name = "cert-manager-webhook-hetzner"
	testutil.WriteFile(t, filepath.Join(p.Clusters, "test.lok8s.dev/vf/x.yaml"), "x: 1\n")
	place := "(no chart.yaml in the built-in addon " + name + "); "
	fix := "lo stacks values only into chart.yaml, so the render would drop them. This addon has no chart.yaml. Remove the values from the entry. To apply those settings, configure the renderer of the addon or patch its manifests. Eject the built-in addon first (lo assets eject addons/" + name + "), then edit its files"
	for _, tc := range []struct{ entry, want string }{
		{`{"` + name + `":{"image":{"tag":"v2"}}}`, "bootstrap: '" + name + "' sets chart values (the map of the entry) but is not a chart addon " + place + "chart values are helm-only: " + fix},
		{`{"` + name + `":{"values":{"x":1}}}`, "bootstrap: '" + name + "' sets 'values:' but is not a chart addon " + place + "'values:' is helm-only: " + fix},
		{`{"` + name + `":{"valueFiles":["./vf/x.yaml"]}}`, "bootstrap: '" + name + "' sets 'valueFiles:' but is not a chart addon " + place + "'valueFiles:' is helm-only: " + fix},
	} {
		var errBuf bytes.Buffer
		if _, err := ParseEntry(p, &errBuf, "test.lok8s.dev", tc.entry); err == nil || errBuf.String() != "[error] "+tc.want+"\n" {
			t.Errorf("ParseEntry(%q) = %v\nstderr %q\nwant   %q", tc.entry, err, errBuf.String(), "[error] "+tc.want+"\n")
		}
	}
	testutil.WriteFile(t, filepath.Join(p.Lok8s, "addons/cilium/kustomization.yaml"), "resources: []\n")
	mustFail(t, p, `{"cilium":{"x":1}}`, "(no chart.yaml under "+filepath.Join(p.Lok8s, "addons", "cilium")+"); chart values are helm-only: lo stacks values only into chart.yaml, so the render would drop them. First check why the folder has no chart.yaml (for example, a git checkout that is not complete). If the addon has no chart.yaml, remove the values from the entry. To apply those settings, configure the renderer of the addon or patch its manifests")
}

func TestParseEntryEnvMapValueRejected(t *testing.T) {
	// the ccm-break case: the chart's own env: block left at reserved-key level
	p := testPaths(t)
	mkChartAddon(t, p, "testcni")
	mustFail(t, p, `{"testcni":{"env":{"ROBOT_ENABLED":{"value":"true"}}}}`, "env: values must be scalars")
}

func TestParseEntryEnvListContainerRejected(t *testing.T) {
	p := testPaths(t)
	mkChartAddon(t, p, "testcni")
	mustFail(t, p, `{"testcni":{"env":["LOK8S_USER_FOO=bar"]}}`, "env: must be a map")
}

func TestParseEntryEnvScalarContainerRejected(t *testing.T) {
	p := testPaths(t)
	mkChartAddon(t, p, "testcni")
	mustFail(t, p, `{"testcni":{"env":"LOK8S_USER_FOO=bar"}}`, "env: must be a map")
}

func TestParseEntryMultiKeyMapRejected(t *testing.T) {
	p := testPaths(t)
	mustFail(t, p, `{"testcni":{"wait":true},"other":{"wait":false}}`, "single-key map")
}

func TestParseEntryNonBooleanWaitRejected(t *testing.T) {
	p := testPaths(t)
	mkChartAddon(t, p, "testcni")
	mustFail(t, p, `{"testcni":{"wait":"yes"}}`, "non-boolean wait")
}

func TestParseEntryNonMapValueRejected(t *testing.T) {
	p := testPaths(t)
	mustFail(t, p, `{"testcni":true}`, "entry value must be a map")
	mustFail(t, p, `{"testcni":[]}`, "entry value must be a map")
}

func TestParseEntryIllegalEnvKeyRejected(t *testing.T) {
	p := testPaths(t)
	mkChartAddon(t, p, "testcni")
	mustFail(t, p, `{"testcni":{"env":{"MY-VAR":"x"}}}`, "not a valid shell variable name")
	mustFail(t, p, `{"testcni":{"env":{"1X":"y"}}}`, "not a valid shell variable name")
}

// --- dependsOn parse ---------------------------------------------------------

func TestParseEntryDependsOnList(t *testing.T) {
	p := testPaths(t)
	mkChartAddon(t, p, "testcni")
	e := mustParse(t, p, `{"testcni":{"dependsOn":["cert-manager","ccm"]}}`)
	if len(e.Deps) != 2 || e.Deps[0] != "cert-manager" || e.Deps[1] != "ccm" {
		t.Errorf("deps = %v", e.Deps)
	}
	// dependsOn alone is the NEW schema — no inline helm values leak.
	if e.Inline != "" || e.Wait {
		t.Errorf("unexpected fields: %+v", e)
	}
}

func TestParseEntryDependsOnScalarRejected(t *testing.T) {
	p := testPaths(t)
	mustFail(t, p, `{"testcni":{"dependsOn":"cert-manager"}}`, "dependsOn: must be a list")
}

func TestParseEntryDependsOnNonScalarElementRejected(t *testing.T) {
	p := testPaths(t)
	mustFail(t, p, `{"testcni":{"dependsOn":[{"name":"x"}]}}`, "must be a scalar entry name")
}

func TestParseEntryDependsOnNullElementRejected(t *testing.T) {
	p := testPaths(t)
	mustFail(t, p, `{"testcni":{"dependsOn":[null]}}`, "null element")
}

// --- name: override ----------------------------------------------------------

func TestParseEntryNameOverridesIdentityNotDir(t *testing.T) {
	p := testPaths(t)
	e := mustParse(t, p, `{"./x":{"name":"bar"}}`)
	if e.Name != "bar" {
		t.Errorf("name = %q", e.Name)
	}
	if e.Dir != p.Clusters+"/test.lok8s.dev/./x" {
		t.Errorf("dir = %q", e.Dir)
	}
	if !e.Explicit {
		t.Error("explicit flag not set")
	}
}

func TestParseEntryNameAloneIsNewSchema(t *testing.T) {
	p := testPaths(t)
	mkChartAddon(t, p, "testcni")
	e := mustParse(t, p, `{"testcni":{"name":"renamed"}}`)
	if e.Name != "renamed" || e.Inline != "" || !e.Explicit {
		t.Errorf("fields: %+v", e)
	}
}

func TestParseEntryNameCombinesWithDependsOn(t *testing.T) {
	p := testPaths(t)
	e := mustParse(t, p, `{"./targets/rook-ceph":{"name":"rook-ceph-cluster","dependsOn":["rook-ceph"]}}`)
	if e.Name != "rook-ceph-cluster" || e.Dir != p.Clusters+"/test.lok8s.dev/./targets/rook-ceph" {
		t.Errorf("name/dir = %q/%q", e.Name, e.Dir)
	}
	if len(e.Deps) != 1 || e.Deps[0] != "rook-ceph" || !e.Explicit {
		t.Errorf("deps/explicit: %+v", e)
	}
}

func TestParseEntryBareReportsExplicitFalse(t *testing.T) {
	p := testPaths(t)
	if e := mustParse(t, p, `"cilium"`); e.Explicit {
		t.Error("bare entry reports explicit")
	}
}

func TestParseEntryNameValidation(t *testing.T) {
	p := testPaths(t)
	mkChartAddon(t, p, "testcni")
	mustFail(t, p, `{"testcni":{"name":""}}`, "non-empty string")
	mustFail(t, p, `{"testcni":{"name":"bad/name"}}`, "not a valid entry name")
	mustFail(t, p, `{"testcni":{"name":{"k":"v"}}}`, "non-empty scalar")
	mustFail(t, p, `{"testcni":{"name":null}}`, "non-empty scalar")
	mustFail(t, p, `{"testcni":{"name":["a","b"]}}`, "non-empty scalar")
	// An unquoted YAML bool/int coerces and would slip past the charset
	// check — require a string scalar.
	mustFail(t, p, `{"testcni":{"name":true}}`, "non-empty scalar")
	mustFail(t, p, `{"testcni":{"name":123}}`, "non-empty scalar")
}

func TestParseEntryQuotedBoolLikeNameAccepted(t *testing.T) {
	// name: "true" is !!str — a deliberate string identity, NOT the
	// unquoted-bool mistake.
	p := testPaths(t)
	mkChartAddon(t, p, "testcni")
	e := mustParse(t, p, `{"testcni":{"name":"true"}}`)
	if e.Name != "true" || !e.Explicit {
		t.Errorf("fields: %+v", e)
	}
}

// --- valueFiles --------------------------------------------------------------

func writeValueFile(t *testing.T, p *config.Paths, rel, content string) string {
	t.Helper()
	f := filepath.Join(p.Clusters, "test.lok8s.dev", rel)
	testutil.WriteFile(t, f, content)
	return f
}

func inlineGet(t *testing.T, inline, path string) string {
	t.Helper()
	return yamlPath(t, inline, path)
}

func TestParseEntryValueFilesAlone(t *testing.T) {
	p := testPaths(t)
	mkChartAddon(t, p, "testcni")
	writeValueFile(t, p, "values/extra.yaml", "marker: \"filevalue\"\nnested:\n  from_file: true\n")
	e := mustParse(t, p, `{"testcni":{"valueFiles":["./values/extra.yaml"]}}`)
	if got := inlineGet(t, e.Inline, "marker"); got != "filevalue" {
		t.Errorf("marker = %q (inline %q)", got, e.Inline)
	}
	if got := inlineGet(t, e.Inline, "nested.from_file"); got != "true" {
		t.Errorf("nested.from_file = %q", got)
	}
	// valueFiles is a RESERVED key, not a legacy whole-map helm value.
	if strings.Contains(e.Inline, "valueFiles") {
		t.Errorf("reserved key leaked: %q", e.Inline)
	}
	if e.EnvLines != "" || e.Wait {
		t.Errorf("unexpected fields: %+v", e)
	}
}

func TestParseEntryValueFilesMergeOrder(t *testing.T) {
	p := testPaths(t)
	mkChartAddon(t, p, "testcni")
	writeValueFile(t, p, "vf/a.yaml", "shared: \"first\"\nnested:\n  overridden: \"first\"\n  from_first: true\n")
	writeValueFile(t, p, "vf/b.yaml", "shared: \"second\"\nnested:\n  overridden: \"second\"\n  from_second: true\n")
	e := mustParse(t, p, `{"testcni":{"valueFiles":["./vf/a.yaml","./vf/b.yaml"]}}`)
	for path, want := range map[string]string{
		"shared": "second", "nested.overridden": "second",
		"nested.from_first": "true", "nested.from_second": "true",
	} {
		if got := inlineGet(t, e.Inline, path); got != want {
			t.Errorf("%s = %q, want %q", path, got, want)
		}
	}
}

func TestParseEntryInlineValuesWinOverValueFiles(t *testing.T) {
	p := testPaths(t)
	mkChartAddon(t, p, "testcni")
	writeValueFile(t, p, "vf/base.yaml", "shared: \"file\"\nnested:\n  overridden: \"file\"\n  from_file: true\n")
	e := mustParse(t, p, `{"testcni":{"valueFiles":["./vf/base.yaml"],"values":{"shared":"inline","nested":{"overridden":"inline"}}}}`)
	for path, want := range map[string]string{
		"shared": "inline", "nested.overridden": "inline", "nested.from_file": "true",
	} {
		if got := inlineGet(t, e.Inline, path); got != want {
			t.Errorf("%s = %q, want %q", path, got, want)
		}
	}
}

func TestParseEntryAbsoluteValueFilePassesThrough(t *testing.T) {
	p := testPaths(t)
	mkChartAddon(t, p, "testcni")
	abs := filepath.Join(t.TempDir(), "abs-values.yaml")
	testutil.WriteFile(t, abs, "marker: \"absolute\"\n")
	e := mustParse(t, p, `{"testcni":{"valueFiles":["`+abs+`"]}}`)
	if got := inlineGet(t, e.Inline, "marker"); got != "absolute" {
		t.Errorf("marker = %q", got)
	}
}

func TestParseEntryValueFilesMissingFileHardError(t *testing.T) {
	p := testPaths(t)
	mkChartAddon(t, p, "testcni")
	var errBuf bytes.Buffer
	_, err := ParseEntry(p, &errBuf, "test.lok8s.dev", `{"testcni":{"valueFiles":["./vf/does-not-exist.yaml"]}}`)
	if err == nil {
		t.Fatal("missing file must be a hard error")
	}
	if !strings.Contains(errBuf.String(), "valueFiles: file not found") {
		t.Errorf("stderr = %q", errBuf.String())
	}
	// The error names the RESOLVED path (cluster-dir base), not the raw ref.
	if !strings.Contains(errBuf.String(), p.Clusters+"/test.lok8s.dev/./vf/does-not-exist.yaml") {
		t.Errorf("resolved path not named: %q", errBuf.String())
	}
}

func TestParseEntryValueFilesContainerTypeRejected(t *testing.T) {
	p := testPaths(t)
	mkChartAddon(t, p, "testcni")
	mustFail(t, p, `{"testcni":{"valueFiles":"./x.yaml"}}`, "valueFiles: must be a list of file paths (got str)")
	mustFail(t, p, `{"testcni":{"valueFiles":{"f":"./x.yaml"}}}`, "valueFiles: must be a list of file paths (got map)")
}

func TestParseEntryValueFilesElementTypeRejected(t *testing.T) {
	p := testPaths(t)
	mkChartAddon(t, p, "testcni")
	mustFail(t, p, `{"testcni":{"valueFiles":[null]}}`, "each element must be a file path string (got null)")
	mustFail(t, p, `{"testcni":{"valueFiles":[{"f":"./x.yaml"}]}}`, "each element must be a file path string (got map)")
}

func TestParseEntryEmptyValueFilesListIsNoop(t *testing.T) {
	// `valueFiles: []` is vacuous config, not an error — inline values pass
	// through untouched. Pinned so the behavior is a decision, not an
	// accident.
	p := testPaths(t)
	mkChartAddon(t, p, "testcni")
	e := mustParse(t, p, `{"testcni":{"valueFiles":[],"values":{"kept":"yes"}}}`)
	if got := inlineGet(t, e.Inline, "kept"); got != "yes" {
		t.Errorf("kept = %q", got)
	}
}

func TestParseEntryEmptyStringValueFileElementHardError(t *testing.T) {
	// "" is !!str so it survives the tag check — but it is not a path. The
	// fail-fast contract is "never render with half the values".
	p := testPaths(t)
	mkChartAddon(t, p, "testcni")
	mustFail(t, p, `{"testcni":{"valueFiles":[""]}}`, "valueFiles: empty element")
}

func TestParseEntryValueFilesControlCharRejected(t *testing.T) {
	// The bash twin reads the list one line per path, so a line break would
	// read as two paths. An element with a control character is refused by
	// name before the paths resolve (./ok.yaml does not exist), as in the
	// valueFiles of a chart (addons). Bash twin: the test "_parse_entry: a
	// valueFiles element with a line break or another control character is
	// refused by name". U+0080 is the C1 row.
	p := testPaths(t)
	mkChartAddon(t, p, "testcni")
	for _, el := range []string{`a\nb.yaml`, `a\tb.yaml`, `a\u007fb.yaml`, `a\u0080b.yaml`} {
		mustFail(t, p, `{"testcni":{"valueFiles":["./ok.yaml","`+el+`"]}}`,
			"bootstrap: 'testcni' valueFiles: an element holds a line break or another control character (lo stacks a file path without them)")
	}
}

func TestParseEntryValueFilesOnNonChartTargetRejected(t *testing.T) {
	p := testPaths(t)
	testutil.WriteFile(t, filepath.Join(p.Clusters, "test.lok8s.dev/targets/rawvf/kustomization.yaml"),
		"apiVersion: kustomize.config.k8s.io/v1beta1\nkind: Kustomization\n")
	writeValueFile(t, p, "vf/x.yaml", "marker: x\n")
	mustFail(t, p, `{"./targets/rawvf":{"valueFiles":["./vf/x.yaml"]}}`, "not a chart addon")
}

// --- bootstrap::inline_values -----------------------------------------------

func TestInlineValuesMatchesFrameworkEntryNotTarget(t *testing.T) {
	p := testPaths(t)
	mkChartAddon(t, p, "cilium")
	spec := filepath.Join(p.Clusters, "test.lok8s.dev", "cluster.lok8s.yaml")
	testutil.WriteFile(t, spec, `kind: KubeOne
spec:
  bootstrap:
    - ./targets/cilium
    - cilium:
        values: {kubeProxyReplacement: true}
`)
	var errBuf bytes.Buffer
	got, err := InlineValues(p, &errBuf, "test.lok8s.dev", spec, "cilium")
	if err != nil {
		t.Fatalf("InlineValues: %v", err)
	}
	// A same-basename target must not shadow the framework entry's values.
	if !strings.Contains(got, "kubeProxyReplacement: true") {
		t.Errorf("inline = %q", got)
	}
}

func TestInlineValuesMissingSpecIsHardError(t *testing.T) {
	p := testPaths(t)
	var errBuf bytes.Buffer
	if _, err := InlineValues(p, &errBuf, "test.lok8s.dev", "/nope/cluster.yaml", "cilium"); err == nil {
		t.Fatal("missing cluster yaml must error")
	}
	if !strings.Contains(errBuf.String(), "inline_values: cluster yaml not found") {
		t.Errorf("stderr = %q", errBuf.String())
	}
}

// A form in spec.bootstrap that is not on the allow-list stops
// InlineValues and the apply (SpecFormError), with the spec file named
// (bash: bootstrap::_spec_form_error). The two implementations give the
// inline values to the render as compact JSON, which keeps no anchor and no
// tag, so lo checks the entries as the spec file writes them. A spec file
// that lo cannot read, and a key twice or an explicit key in the whole file
// (also an explicit key in the values of an entry, and in the entry
// itself), stop them too: such a form can change the entries that each
// implementation reads (yqsem.BootstrapProblem). An anchor, an alias or a
// merge key stops them on the path to spec.bootstrap (spec: *x, a merge key
// in spec) and under it (an alias there to an anchor outside). One
// elsewhere, as under spec.kubeone, passes. The bats twin is
// "bootstrap::_spec_form_error refuses a form in spec.bootstrap" in
// tests/unit/bootstrap_test.bats.
func TestSpecFormErrorRefusesAFormInSpecBootstrap(t *testing.T) {
	p := testPaths(t)
	mkChartAddon(t, p, "cilium")
	spec := filepath.Join(p.Clusters, "test.lok8s.dev", "cluster.lok8s.yaml")
	const (
		body = "spec:\n  bootstrap:\n"
		head = "kind: KubeOne\n" + body
	)
	for _, tc := range []struct{ src, form string }{
		{head + "    - cilium:\n        values: &v {kubeProxyReplacement: true}\n", yqsem.FormAnchor},
		{head + "    - cilium:\n        values: {<<: {kubeProxyReplacement: true}}\n", yqsem.FormMergeKey},
		{head + "    - cilium:\n        values: {hubble: {on: true}}\n", yqsem.FormPlainKey},
		{head + "    - x: {values: {a: !!str 1}}\n    - cilium\n", yqsem.FormTag},
		{"kind: KubeOne\nb: &b [cilium]\nspec:\n  bootstrap: *b\n", yqsem.FormAnchor},
		{"kind: KubeOne\nx: &v {a: 1}\n" + body + "    - cilium: {values: *v}\n", yqsem.FormAnchor},
		{head + "    - &c cilium\n", yqsem.FormAnchor},
		{"kind: KubeOne\nx: &x {bootstrap: [cilium]}\nspec: *x\n", yqsem.FormAnchor},
		{"kind: KubeOne\nspec:\n  <<: {kubeone: {a: 1}}\n  bootstrap:\n    - cilium\n", yqsem.FormMergeKey},
		{"kind: KubeOne\nx: 1\nx: 2\n" + body + "    - cilium\n", yqsem.FormUnreadable},
		{head + "    - cilium:\n        values: {a: 1, a: 2}\n", yqsem.FormUnreadable},
		{"kind: KubeOne\n? spec\n: {bootstrap: [cilium]}\n", yqsem.FormUnreadable},
		{"kind: KubeOne\nspec: [\n", yqsem.FormUnreadable},
		{head + "    - cilium:\n        values: {?policyAuditMode: true}\n", yqsem.FormUnreadable},
		{head + "    - cilium: {?valueFiles: [./vf.yaml]}\n", yqsem.FormUnreadable},
	} {
		testutil.WriteFile(t, spec, tc.src)
		want := "bootstrap: " + spec + " holds " + tc.form + ", which lo does not stack"
		var errBuf bytes.Buffer
		if _, err := InlineValues(p, &errBuf, "test.lok8s.dev", spec, "cilium"); err == nil || !strings.Contains(errBuf.String(), want) {
			t.Errorf("InlineValues(%q): err %v, stderr %q, want %q", tc.src, err, errBuf.String(), want)
		}
		errBuf.Reset()
		if err := SpecFormError(&errBuf, spec); err == nil || !strings.Contains(errBuf.String(), want) {
			t.Errorf("SpecFormError(%q): err %v, stderr %q, want %q", tc.src, err, errBuf.String(), want)
		}
	}
	// A tag and a plain bool key outside spec.bootstrap, a quoted key, and an
	// anchor and its aliases outside spec.bootstrap and off the path to it,
	// pass.
	testutil.WriteFile(t, spec, "kind: KubeOne\nx: !!str y\non: 1\nk: &k 1\nspec:\n  kubeone: {a: &v 1, b: *v, c: *k}\n  bootstrap:\n    - cilium:\n        values: {kubeProxyReplacement: true, \"on\": 1}\n")
	var errBuf bytes.Buffer
	got, err := InlineValues(p, &errBuf, "test.lok8s.dev", spec, "cilium")
	if err != nil || !strings.Contains(got, "kubeProxyReplacement: true") {
		t.Errorf("InlineValues: %q, %v\n%s", got, err, errBuf.String())
	}
}

// yamlPath resolves a dotted path in a YAML doc, stringifying the scalar.
func yamlPath(t *testing.T, doc, path string) string {
	t.Helper()
	return yqLike(t, doc, path)
}
