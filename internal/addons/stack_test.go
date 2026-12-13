package addons

// stack_test.go: the value stack of a chart addon (ValueStack; bash:
// addons::_value_stack). When lo stacks, the valueFiles and the values: map
// of chart.yaml go under lo's own files, an own file that chart.yaml lists
// is merged once, and the chart.yaml of the copy names the merged file
// only. The bats twins are in tests/unit/bootstrap_test.bats.

import (
	"errors"
	"math"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/kernpilot/lok8s/internal/render"
	"github.com/kernpilot/lok8s/internal/testutil"
	"github.com/kernpilot/lok8s/internal/yqsem"
	"github.com/kernpilot/lok8s/kustomize/plugins/secret"
)

const stackManifest = "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: x\n"

// stagedFiles renders the addon in dir (kind lo, no provider) with the
// inline values. It returns the staged chart.yaml and values.merged.yaml of
// the copy, and the folder that kustomize built.
func stagedFiles(t *testing.T, dir, inline string) (chart, merged, buildDir string) {
	t.Helper()
	t.Setenv(render.ModeEnv, string(render.ModeExec))
	probe := &probeRunner{t: t, manifest: stackManifest, check: func(d string) {
		buildDir = d
		c, _ := os.ReadFile(filepath.Join(d, "chart.yaml"))
		m, _ := os.ReadFile(filepath.Join(d, "values.merged.yaml"))
		chart, merged = string(c), string(m)
	}}
	var errBuf strings.Builder
	if _, err := Render(t.Context(), testPaths(t), probe, &errBuf, dir, "lo", "", inline, nil); err != nil {
		t.Fatalf("Render: %v\n%s", err, errBuf.String())
	}
	return chart, merged, buildDir
}

// wantMerged reports each key of want whose value in the merged values is
// not the wanted one.
func wantMerged(t *testing.T, merged string, want map[string]string) {
	t.Helper()
	for path, w := range want {
		if got := yqr(t, merged, path); got != w {
			t.Errorf("merged %s = %q, want %q\n%s", path, got, w, merged)
		}
	}
}

// The valueFiles of chart.yaml go under lo's own files, in their order. A
// relative path resolves against the addon folder, not against the copy, so
// a file in another folder stays readable.
func TestRenderStacksTheListedFilesOfTheChartUnderTheOwnFiles(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "addons", "app")
	testutil.WriteFile(t, filepath.Join(root, "addons", "shared", "base.yaml"),
		"only_listed_base: base\nlisted_order: base\nshared_all: listed\n")
	testutil.WriteFile(t, filepath.Join(dir, "extra.yaml"), "only_extra: extra\nlisted_order: extra\n")
	testutil.WriteFile(t, filepath.Join(dir, "chart.yaml"),
		"kind: ChartRenderer\nmetadata:\n  name: app\nvalueFiles:\n  - ../shared/base.yaml\n  - extra.yaml\n")
	testutil.WriteFile(t, filepath.Join(dir, "values.yaml"), "shared_all: own\n")
	testutil.WriteFile(t, filepath.Join(dir, "values.lo.yaml"), "only_driver: driver\n")

	chart, merged, buildDir := stagedFiles(t, dir, "inline_marker: inline")
	if buildDir == dir {
		t.Fatalf("the render ran in place: a render that stacks must stage a copy")
	}
	wantMerged(t, merged, map[string]string{
		"only_listed_base": "base", "only_extra": "extra", "listed_order": "extra",
		"shared_all": "own", "only_driver": "driver", "inline_marker": "inline",
	})
	if got := yqr(t, chart, "valueFiles"); got != "[values.merged.yaml]" {
		t.Errorf("the staged chart.yaml valueFiles = %s, want [values.merged.yaml]\n%s", got, chart)
	}
	if got := yqr(t, chart, "metadata.name"); got != "app" {
		t.Errorf("the staged chart.yaml metadata.name = %s, want app\n%s", got, chart)
	}
}

// An own file that chart.yaml lists is merged once, at its listed place, so
// a file listed after it still beats it. The check is for the same file:
// another spelling of the path and a link to the file count too.
func TestRenderMergesAListedOwnFileOnceAtItsListedPlace(t *testing.T) {
	const own = "key: own\nonly_own: own\n"
	for _, tc := range []struct {
		name   string
		listed string
		setup  func(t *testing.T, root, dir string)
	}{
		{name: "the plain name", listed: "values.yaml", setup: func(t *testing.T, root, dir string) {
			testutil.WriteFile(t, filepath.Join(dir, "values.yaml"), own)
		}},
		{name: "another spelling of the path", listed: "./values.yaml", setup: func(t *testing.T, root, dir string) {
			testutil.WriteFile(t, filepath.Join(dir, "values.yaml"), own)
		}},
		{name: "a link to the listed file", listed: "../shared/app.yaml", setup: func(t *testing.T, root, dir string) {
			target := filepath.Join(root, "addons", "shared", "app.yaml")
			testutil.WriteFile(t, target, own)
			if err := os.Symlink(target, filepath.Join(dir, "values.yaml")); err != nil {
				t.Fatal(err)
			}
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			root := t.TempDir()
			dir := filepath.Join(root, "addons", "app")
			testutil.WriteFile(t, filepath.Join(dir, "chart.yaml"),
				"kind: ChartRenderer\nvalueFiles:\n  - "+tc.listed+"\n  - override.yaml\n")
			testutil.WriteFile(t, filepath.Join(dir, "override.yaml"), "key: override\n")
			tc.setup(t, root, dir)
			_, merged, _ := stagedFiles(t, dir, "")
			wantMerged(t, merged, map[string]string{"key": "override", "only_own": "own"})
			// The layers themselves: the own file is not in the stack a
			// second time, also not where it would merge to the same result.
			layers, err := ValueStack(dir, OwnValueFiles(dir, "lo", ""))
			if err != nil {
				t.Fatalf("ValueStack: %v", err)
			}
			want := []string{dir + "/" + tc.listed, dir + "/override.yaml"}
			if len(layers) != len(want) {
				t.Fatalf("the stack = %+v, want the files %v, each once", layers, want)
			}
			for i, l := range layers {
				if l.File != want[i] || l.Values != nil {
					t.Errorf("layer %d = %+v, want the file %s", i, l, want[i])
				}
			}
		})
	}
}

// An absolute valueFiles path stays as it is. A path with a colon and no
// :// in it is a plain path, not a URL.
func TestRenderStacksAnAbsoluteAndAColonListedFile(t *testing.T) {
	abs := filepath.Join(t.TempDir(), "abs.yaml")
	testutil.WriteFile(t, abs, "only_abs: abs\n")
	dir := filepath.Join(t.TempDir(), "addons", "app")
	testutil.WriteFile(t, filepath.Join(dir, "a:b.yaml"), "only_colon: colon\n")
	testutil.WriteFile(t, filepath.Join(dir, "chart.yaml"),
		"kind: ChartRenderer\nvalueFiles:\n  - \""+abs+"\"\n  - a:b.yaml\n")
	testutil.WriteFile(t, filepath.Join(dir, "values.yaml"), "only_own: own\n")
	_, merged, _ := stagedFiles(t, dir, "")
	wantMerged(t, merged, map[string]string{"only_abs": "abs", "only_colon": "colon", "only_own": "own"})
}

// The values: map of chart.yaml goes between the listed files and lo's own
// files, because khelm merges it after the value files. The chart.yaml of
// the copy has no values: key: the merged file holds the map, and a values:
// key left in the copy would beat the inline values.
func TestRenderStacksTheValuesMapOfTheChartAndRemovesItFromTheCopy(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "addons", "app")
	testutil.WriteFile(t, filepath.Join(dir, "listed.yaml"), "only_listed: listed\nmap_vs_listed: listed\n")
	testutil.WriteFile(t, filepath.Join(dir, "chart.yaml"),
		"kind: ChartRenderer\nmetadata:\n  name: app\nvalueFiles:\n  - listed.yaml\nvalues:\n"+
			"  only_map: map\n  map_vs_listed: map\n  map_vs_own: map\n  map_vs_inline: map\n")
	testutil.WriteFile(t, filepath.Join(dir, "values.yaml"), "map_vs_own: own\n")

	chart, merged, _ := stagedFiles(t, dir, "map_vs_inline: inline")
	wantMerged(t, merged, map[string]string{
		"only_listed": "listed", "only_map": "map", "map_vs_listed": "map",
		"map_vs_own": "own", "map_vs_inline": "inline",
	})
	if got := yqr(t, chart, "values"); got != "missing" {
		t.Errorf("the staged chart.yaml keeps its values: map (%s)\n%s", got, chart)
	}
	if got := yqr(t, chart, "valueFiles"); got != "[values.merged.yaml]" {
		t.Errorf("the staged chart.yaml valueFiles = %s, want [values.merged.yaml]\n%s", got, chart)
	}
	if got := yqr(t, chart, "metadata.name"); got != "app" {
		t.Errorf("the staged chart.yaml metadata.name = %s, want app\n%s", got, chart)
	}
}

// With no chart.yaml, and with a chart.yaml whose valueFiles and values:
// are null, the stack is the own files.
func TestValueStackWithNothingInTheChartIsTheOwnFiles(t *testing.T) {
	for _, chart := range []string{"", "kind: ChartRenderer\nvalueFiles: ~\nvalues: ~\n"} {
		dir := filepath.Join(t.TempDir(), "addons", "app")
		testutil.WriteFile(t, filepath.Join(dir, "values.yaml"), "a: 1\n")
		if chart != "" {
			testutil.WriteFile(t, filepath.Join(dir, "chart.yaml"), chart)
		}
		own := []string{filepath.Join(dir, "values.yaml")}
		layers, err := ValueStack(dir, own)
		if err != nil {
			t.Fatalf("chart %q: %v", chart, err)
		}
		if len(layers) != 1 || layers[0].File != own[0] || layers[0].Values != nil {
			t.Errorf("chart %q: the stack = %+v, want the own file only", chart, layers)
		}
	}
}

// ValueStack refuses what lo cannot stack. The error names chart.yaml, the
// key and the cause; the render prints it after "addons::render: ". A form
// that is not on the allow-list (yqsem.Check) is refused in each place of
// chart.yaml, also in the values: map.
func TestValueStackRefusesWhatLoCannotStack(t *testing.T) {
	for _, tc := range []struct{ name, chart, want string }{
		{"valueFiles is a string", "valueFiles: listed.yaml\n",
			"CHART valueFiles: must be a list of file paths (got str)"},
		{"valueFiles is a map", "valueFiles:\n  a: b\n",
			"CHART valueFiles: must be a list of file paths (got map)"},
		{"an element is a number", "valueFiles:\n  - 1\n",
			"CHART valueFiles: each element must be a file path string (got int)"},
		{"an element is a list", "valueFiles:\n  - [a]\n",
			"CHART valueFiles: each element must be a file path string (got seq)"},
		{"an element is null", "valueFiles:\n  - ~\n",
			"CHART valueFiles: each element must be a file path string (got null)"},
		{"an element is empty", "valueFiles:\n  - \"\"\n",
			"CHART valueFiles: empty element, each element must be a file path"},
		{"an https URL", "valueFiles:\n  - https://example.com/values.yaml\n",
			"CHART valueFiles: not a local file: https://example.com/values.yaml (lo stacks local files only)"},
		{"an oci URL", "valueFiles:\n  - oci://example.com/charts/values\n",
			"CHART valueFiles: not a local file: oci://example.com/charts/values (lo stacks local files only)"},
		{"a missing file", "valueFiles:\n  - missing.yaml\n",
			"CHART valueFiles: file not found: DIR/missing.yaml"},
		{"a folder", "valueFiles:\n  - sub\n",
			"CHART valueFiles: not a regular file: DIR/sub"},
		{"a dangling link", "valueFiles:\n  - dangling.yaml\n",
			"CHART valueFiles: file not found: DIR/dangling.yaml"},
		{"values is a list", "values:\n  - a\n",
			"CHART values: must be a map (got seq)"},
		{"values is a string", "values: text\n",
			"CHART values: must be a map (got str)"},
		{"chart.yaml does not parse", "valueFiles: [broken\n",
			"CHART holds YAML that lo cannot read, which lo does not stack"},
		{"two documents", "kind: ChartRenderer\n---\nkind: Other\n",
			"CHART holds more than one YAML document, which lo does not stack"},
		{"a document start at the end", "valueFiles:\n  - listed.yaml\n---\n",
			"CHART holds more than one YAML document, which lo does not stack"},
		{"a merge key", "<<: {valueFiles: [listed.yaml]}\n",
			"CHART holds a merge key (<<), which lo does not stack"},
		{"a merge key in the values map", "values:\n  <<: {a: 1}\n",
			"CHART holds a merge key (<<), which lo does not stack"},
		{"a quoted merge key", "kind: ChartRenderer\n\"<<\": a string key\n",
			"CHART holds a merge key (<<), which lo does not stack"},
		{"an anchor and an alias", "valueFiles: &v [listed.yaml]\nother: *v\n",
			"CHART holds a YAML anchor or alias, which lo does not stack"},
		{"an anchor alone", "metadata: &m {name: app}\n",
			"CHART holds a YAML anchor or alias, which lo does not stack"},
		// An anchor name that only yq reads is YAML that lo cannot read:
		// yaml.v3 cannot parse it, and that form comes before an anchor.
		{"an anchor name with a dot, which only yq reads", "metadata: &m.x {name: app}\n",
			"CHART holds YAML that lo cannot read, which lo does not stack"},
		{"a line break in a path", "valueFiles:\n  - \"a\\nb\"\n",
			"CHART valueFiles: an element holds a line break or another control character (lo stacks a file path without them)"},
		{"a control character after an empty element", "valueFiles:\n  - \"\"\n  - \"a\\tb\"\n",
			"CHART valueFiles: an element holds a line break or another control character (lo stacks a file path without them)"},
		// A C1 control character can come only as an escape that lo does
		// not stack (a raw one is not YAML, and a raw NEL is a line break),
		// so the form check refuses chart.yaml before the check of the
		// element.
		{"a C1 control character in a path, as an escape", "valueFiles:\n  - \"a\\u0085b\"\n",
			"CHART holds YAML that lo cannot read, which lo does not stack"},
		// Each explicit tag, on a key or a value: khelm decodes !!binary
		// dmFsdWVz to values, which the copy would keep, and Helm reads
		// ! 12 as a string. The core tags and the non-specific tag ! are
		// refused too.
		{"a !!binary key that names values", "!!binary dmFsdWVz: {policyAuditMode: true}\n",
			"CHART holds a YAML tag, which lo does not stack"},
		{"a core tag on a key", "!!str values: {a: 1}\n",
			"CHART holds a YAML tag, which lo does not stack"},
		{"the non-specific tag on a key", "! values: {a: 1}\n",
			"CHART holds a YAML tag, which lo does not stack"},
		{"a local tag on values", "values: !custom {x: 1}\n",
			"CHART holds a YAML tag, which lo does not stack"},
		{"the non-specific tag on values", "values: ! {x: 1}\n",
			"CHART holds a YAML tag, which lo does not stack"},
		{"a !!binary value", "metadata:\n  name: !!binary YXBw\n",
			"CHART holds a YAML tag, which lo does not stack"},
		{"a verbatim core tag", "values: {a: !<tag:yaml.org,2002:str> x}\n",
			"CHART holds a YAML tag, which lo does not stack"},
		{"a core tag on values", "values: !!str {x: 1}\n",
			"CHART holds a YAML tag, which lo does not stack"},
		{"a core tag on valueFiles", "valueFiles: !!map [listed.yaml]\n",
			"CHART holds a YAML tag, which lo does not stack"},
		{"a tag in a list key", "[! a]: 1\n",
			"CHART holds a YAML tag, which lo does not stack"},
		// A key that is not a scalar.
		{"a list key", "[values]: {a: 1}\n",
			"CHART holds a mapping key that is not a scalar, which lo does not stack"},
		{"a map key", "values: {{a: 1}: 1}\n",
			"CHART holds a mapping key that is not a scalar, which lo does not stack"},
		// An alias as a key is an alias.
		{"an alias key", "a: &k values\n*k : {a: 1}\n",
			"CHART holds a YAML anchor or alias, which lo does not stack"},
		// An explicit key (? at the start of a line), also of a key in a
		// block style or of a key that is not a scalar, is YAML that lo
		// cannot read.
		{"an explicit key", "? values\n: {a: 1}\n",
			"CHART holds YAML that lo cannot read, which lo does not stack"},
		{"a literal key", "? |\n  values\n: {a: 1}\n",
			"CHART holds YAML that lo cannot read, which lo does not stack"},
		{"an explicit list key", "? [values]\n: {a: 1}\n",
			"CHART holds YAML that lo cannot read, which lo does not stack"},
		// A plain key that YAML 1.1 reads as a bool, a document that is not a
		// mapping.
		{"a plain bool key in the values map", "values:\n  on: 1\n",
			"CHART holds a plain mapping key that YAML can read as a number, a bool, a null or a date, which lo does not stack"},
		{"a list as the document", "- values\n",
			"CHART holds a document that is not a mapping, which lo does not stack"},
		// A key twice is YAML that lo cannot read: the two implementations
		// and khelm can each read another values: map. It comes before each
		// other form, also before a form in the first entry only, which yq
		// does not walk.
		{"values twice", "values: {a: 1}\nvalues: {a: 2}\n",
			"CHART holds YAML that lo cannot read, which lo does not stack"},
		{"a key twice in a nested map", "metadata:\n  name: a\n  name: b\n",
			"CHART holds YAML that lo cannot read, which lo does not stack"},
		{"a key twice with a tag in the first entry", "values: {a: ! 1}\nvalues: {a: 2}\n",
			"CHART holds YAML that lo cannot read, which lo does not stack"},
		{"a key twice with a tag in the last entry", "values: {a: 1}\nvalues: {a: ! 2}\n",
			"CHART holds YAML that lo cannot read, which lo does not stack"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := filepath.Join(t.TempDir(), "addons", "app")
			chart := dir + "/chart.yaml"
			testutil.WriteFile(t, chart, tc.chart)
			if err := os.MkdirAll(filepath.Join(dir, "sub"), 0o755); err != nil {
				t.Fatal(err)
			}
			if err := os.Symlink(filepath.Join(dir, "gone.yaml"), filepath.Join(dir, "dangling.yaml")); err != nil {
				t.Fatal(err)
			}
			want := strings.NewReplacer("CHART", chart, "DIR", dir).Replace(tc.want)
			layers, err := ValueStack(dir, nil)
			if err == nil || err.Error() != want {
				t.Errorf("ValueStack error = %v (stack %+v), want %q", err, layers, want)
			}
		})
	}
}

// A path with a character above the control characters (an accented
// letter, a no-break space) is a plain path. chart.yaml writes each
// character as it is: lo stacks no \u escape (yqsem.DoubleQuotedEscapes).
func TestValueStackTakesAPlainNonASCIIPath(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "addons", "app")
	testutil.WriteFile(t, filepath.Join(dir, "chart.yaml"),
		"kind: ChartRenderer\nvalueFiles:\n  - \"caf\xc3\xa9\xc2\xa0listed.yaml\"\n")
	listed := filepath.Join(dir, "caf\u00e9\u00a0listed.yaml")
	testutil.WriteFile(t, listed, "only_listed: listed\n")
	layers, err := ValueStack(dir, nil)
	if err != nil {
		t.Fatalf("ValueStack: %v", err)
	}
	if len(layers) != 1 || layers[0].File != listed {
		t.Errorf("the stack = %+v, want the listed file %s", layers, listed)
	}
}

// A refusal stops the render before kustomize, with the error after
// "addons::render: " on stderr.
func TestRenderRefusesAChartValueFileItCannotStack(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "addons", "app")
	testutil.WriteFile(t, filepath.Join(dir, "chart.yaml"), "kind: ChartRenderer\nvalueFiles:\n  - missing.yaml\n")
	testutil.WriteFile(t, filepath.Join(dir, "values.yaml"), "a: 1\n")
	f := newFakeKustomize(t, stackManifest)
	var errBuf strings.Builder
	if _, err := Render(t.Context(), testPaths(t), f, &errBuf, dir, "lo", "", "", nil); err == nil {
		t.Fatalf("Render: no error for a listed file that is not there")
	}
	want := "addons::render: " + dir + "/chart.yaml valueFiles: file not found: " + dir + "/missing.yaml"
	if !strings.Contains(errBuf.String(), want) {
		t.Errorf("stderr = %q, want it to hold %q", errBuf.String(), want)
	}
	if len(f.calls) != 0 {
		t.Errorf("kustomize ran %d time(s) after the refusal", len(f.calls))
	}
}

// A dry run stacks the same values as a real run, in a copy under the
// temporary folder of its boundary.
func TestStageBuildDirOfADryRunStacksTheListedFilesInTheBoundary(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "addons", "app")
	testutil.WriteFile(t, filepath.Join(root, "addons", "shared", "base.yaml"), "only_listed: listed\nkey: listed\n")
	testutil.WriteFile(t, filepath.Join(dir, "chart.yaml"),
		"kind: ChartRenderer\nvalueFiles:\n  - ../shared/base.yaml\nvalues:\n  only_map: map\n")
	testutil.WriteFile(t, filepath.Join(dir, "values.yaml"), "key: own\n")
	b := &DryRunBoundary{Tmp: t.TempDir()}
	var errBuf strings.Builder
	buildDir, cleanup, err := stageBuildDir(testPaths(t), &errBuf, dir, "lo", "", "only_inline: inline", b)
	defer cleanup()
	if err != nil {
		t.Fatalf("stageBuildDir: %v\n%s", err, errBuf.String())
	}
	if !strings.HasPrefix(buildDir, b.Tmp+string(filepath.Separator)) {
		t.Errorf("the dry run staged %s, want a copy under %s", buildDir, b.Tmp)
	}
	merged, err := os.ReadFile(filepath.Join(buildDir, "values.merged.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	wantMerged(t, string(merged), map[string]string{
		"only_listed": "listed", "only_map": "map", "key": "own", "only_inline": "inline",
	})
	chart, err := os.ReadFile(filepath.Join(buildDir, "chart.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	if got := yqr(t, string(chart), "values"); got != "missing" {
		t.Errorf("the staged chart.yaml keeps its values: map (%s)\n%s", got, chart)
	}
}

// The copy is the folder addon (mode 700) in one temp folder lok8s-addon-*,
// as in bash: kustomize builds the same path on both sides, and its errors
// quote the same path. The cleanup removes the temp folder, at the end and
// after an error (here the write of values.merged.yaml fails), so the
// staging folder is empty again. The bats twin is "addons::render keeps its
// copy and the file of the values: map in one temp folder" in
// tests/unit/bootstrap_test.bats.
func TestStageBuildDirCopiesIntoTheFolderAddonOfOneTempFolder(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "addons", "app")
	testutil.WriteFile(t, filepath.Join(dir, "chart.yaml"), "kind: ChartRenderer\nvalues:\n  only_map: map\n")
	testutil.WriteFile(t, filepath.Join(dir, "values.yaml"), "key: own\n")
	entryNames := func(folder string) []string {
		t.Helper()
		entries, err := os.ReadDir(folder)
		if err != nil {
			t.Fatal(err)
		}
		var names []string
		for _, e := range entries {
			names = append(names, e.Name())
		}
		return names
	}

	b := &DryRunBoundary{Tmp: t.TempDir()}
	var errBuf strings.Builder
	buildDir, cleanup, err := stageBuildDir(testPaths(t), &errBuf, dir, "lo", "", "", b)
	if err != nil {
		cleanup()
		t.Fatalf("stageBuildDir: %v\n%s", err, errBuf.String())
	}
	left := entryNames(b.Tmp)
	if len(left) != 1 || !strings.HasPrefix(left[0], "lok8s-addon-") {
		cleanup()
		t.Fatalf("the staging folder holds %v, want one lok8s-addon-* folder", left)
	}
	work := filepath.Join(b.Tmp, left[0])
	if want := filepath.Join(work, "addon"); buildDir != want {
		t.Errorf("the build folder is %s, want %s", buildDir, want)
	}
	if got := entryNames(work); len(got) != 1 || got[0] != "addon" {
		t.Errorf("the temp folder holds %v, want the folder addon only", got)
	}
	if fi, err := os.Stat(filepath.Join(work, "addon")); err != nil || !fi.IsDir() || fi.Mode().Perm() != 0o700 {
		t.Errorf("the folder addon: %v, want a folder with mode 700 (%v)", fi, err)
	}
	if _, err := os.Stat(filepath.Join(work, "addon", "values.merged.yaml")); err != nil {
		t.Errorf("the copy has no values.merged.yaml: %v", err)
	}
	cleanup()
	if got := entryNames(b.Tmp); len(got) != 0 {
		t.Errorf("the staging folder holds %v after the cleanup, want nothing", got)
	}

	orig := stageWrite
	t.Cleanup(func() { stageWrite = orig })
	stageWrite = func(path string, data []byte) error {
		if filepath.Base(path) == "values.merged.yaml" {
			return errors.New("the test refuses the write")
		}
		return writeStagedFile(path, data)
	}
	b = &DryRunBoundary{Tmp: t.TempDir()}
	errBuf.Reset()
	if _, cleanup, err = stageBuildDir(testPaths(t), &errBuf, dir, "lo", "", "", b); err == nil {
		cleanup()
		t.Fatal("stageBuildDir: no error for a failed write of values.merged.yaml")
	}
	if got := entryNames(b.Tmp); len(got) != 1 {
		t.Errorf("the staging folder holds %v before the cleanup, want one lok8s-addon-* folder", got)
	}
	cleanup()
	if got := entryNames(b.Tmp); len(got) != 0 {
		t.Errorf("the staging folder holds %v after the cleanup of the error, want nothing", got)
	}
}

// lo writes values.merged.yaml into its copy, and values.inline.yaml when
// there are inline values. When lo stacks and the addon folder holds a file
// (or a link) of such a name, the render stops before kustomize. A name that
// lo does not write in that render, and a render that does not stack, pass.
func TestRenderRefusesAnAddonFolderThatHoldsANameOfTheCopy(t *testing.T) {
	for _, tc := range []struct {
		name, file, inline, refused string
		own, link                   bool
	}{
		{name: "values.merged.yaml", file: "values.merged.yaml", own: true, refused: "values.merged.yaml"},
		{name: "a link to nothing", file: "values.merged.yaml", own: true, link: true, refused: "values.merged.yaml"},
		{name: "values.inline.yaml with inline values", file: "values.inline.yaml", inline: "a: 2", refused: "values.inline.yaml"},
		{name: "values.inline.yaml without inline values", file: "values.inline.yaml", own: true},
		{name: "values.merged.yaml when nothing stacks", file: "values.merged.yaml"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := filepath.Join(t.TempDir(), "addons", "app")
			testutil.WriteFile(t, filepath.Join(dir, "chart.yaml"), "kind: ChartRenderer\n")
			if tc.own {
				testutil.WriteFile(t, filepath.Join(dir, "values.yaml"), "a: 1\n")
			}
			if tc.link {
				if err := os.Symlink(filepath.Join(dir, "gone.yaml"), filepath.Join(dir, tc.file)); err != nil {
					t.Fatal(err)
				}
			} else {
				testutil.WriteFile(t, filepath.Join(dir, tc.file), "from_the_folder: true\n")
			}
			f := newFakeKustomize(t, stackManifest)
			var errBuf strings.Builder
			_, err := Render(t.Context(), testPaths(t), f, &errBuf, dir, "lo", "", tc.inline, nil)
			if tc.refused == "" {
				if err != nil {
					t.Fatalf("Render: %v\n%s", err, errBuf.String())
				}
				return
			}
			if err == nil {
				t.Fatalf("Render: no error for a folder that holds %s", tc.refused)
			}
			want := "addons::render: " + dir + " holds " + tc.refused +
				", and lo writes a file with this name in its copy of the folder. Rename the file"
			if !strings.Contains(errBuf.String(), want) {
				t.Errorf("stderr = %q, want it to hold %q", errBuf.String(), want)
			}
			if len(f.calls) != 0 {
				t.Errorf("kustomize ran %d time(s) after the refusal", len(f.calls))
			}
		})
	}
}

// StackFormError names the first values file of the stack with a form that
// is not on the allow-list, and the form. The table holds the answers of
// the bash twin, addons::_form_problem, with the pinned yq (v4.54.3): each
// explicit tag, the core tags and ! included (a tag that YAML resolves is
// not one), each anchor and alias, each merge key, a second document, a
// file that does not parse, a walk into a key but not into an alias, a key
// that a mapping holds twice and an explicit key (both YAML that lo cannot
// read, before each other form). The bats twin is "addons::_form_problem
// finds each form as yq's ... walks a values file" in
// tests/unit/bootstrap_test.bats.
func TestStackFormErrorNamesTheFormOfAValuesFile(t *testing.T) {
	const (
		anchor    = yqsem.FormAnchor
		tag       = yqsem.FormTag
		unread    = yqsem.FormUnreadable
		merge     = yqsem.FormMergeKey
		nonScalar = yqsem.FormComplexKey
	)
	for _, tc := range []struct{ name, yaml, want string }{
		{"plain values", "a: 1\nb: [x, {c: d}]\n", ""},
		// An empty file has no node, and no form (bash: yq gives the line 0
		// and the column 0 to its null document, which is no place).
		{"an empty file", "", ""},
		{"the core tags", "a: !!str 1\nb: !!int \"2\"\n", tag},
		// Each core tag alone, on the value that it would resolve to. A
		// check that lets a core tag pass fails each of these rows.
		{"an explicit !!str", "a: !!str x\n", tag},
		{"an explicit !!int", "a: !!int 1\n", tag},
		{"an explicit !!bool", "a: !!bool true\n", tag},
		{"an explicit !!float", "a: !!float 1.5\n", tag},
		{"an explicit !!null", "a: !!null ~\n", tag},
		{"an explicit !!map", "a: !!map {b: 1}\n", tag},
		{"an explicit !!seq", "a: !!seq [1]\n", tag},
		{"an explicit !!map on a block mapping", "a: !!map\n  b: 1\n", tag},
		{"an explicit !!seq on a block sequence", "a: !!seq\n  - 1\n", tag},
		{"an explicit !!map on the root", "!!map\na: 1\n", tag},
		{"a verbatim core tag", "a: !<tag:yaml.org,2002:int> 1\n", tag},
		{"a core tag after an anchor", "a: &x !!str y\n", anchor},
		{"a resolved timestamp", "a: 2001-12-14\n", ""},
		{"the non-specific tag !", "a: ! z\n", tag},
		{"a !!binary value", "a: !!binary eA==\n", tag},
		{"an explicit !!timestamp", "a: !!timestamp 2001-12-14\n", tag},
		{"a local tag on a map", "values: !custom {x: 1}\n", tag},
		{"a URI tag", "a: !<tag:example.com,2000:x> y\n", tag},
		{"a tag on the root", "!custom\na: 1\n", tag},
		{"a tag in a list", "- !!binary eA==\n", tag},
		{"a tag deep in a list", "a:\n  - b: !x c\n", tag},
		{"a !!binary key", "!!binary dmFsdWVz: {policyAuditMode: true}\n", tag},
		{"an explicit merge key", "!!merge <<: {a: 1}\n", tag},
		{"a core tag on a quoted key", "!!str \"a\": 1\n", tag},
		{"a tagged key that a later key repeats", "!!str a: 1\na: 2\n", unread},
		{"a tag in an entry that a later key repeats", "a: !!binary eA==\na: 1\n", unread},
		{"a quoted key that a later key repeats", "\"a\": !!binary eA==\na: 1\n", unread},
		{"a tag under an entry that a later key repeats", "a: {b: !!binary eA==}\na: 1\n", unread},
		{"a tag in the last entry of a repeated key", "a: 1\na: !!binary eA==\n", unread},
		{"a tag in a list key", "[!!binary eA==]: x\n", tag},
		{"a tag in an explicit list key", "? [!!binary eA==]\n: x\n", unread},
		{"a key twice", "a: 1\na: 2\n", unread},
		{"a key twice, once quoted", "\"a\": 1\na: 2\n", unread},
		{"a key twice, once with an escape that lo does not stack", "\"\\x41\": 1\nA: 2\n", unread},
		// Each anchor and alias. An anchor name that only the pinned yq
		// reads and an alias with no anchor do not parse.
		{"an anchor, an alias and a plain merge key", "x-l: &l {k: v}\np:\n  <<: *l\n  o: 1\n", anchor},
		{"an anchor alone", "a: &x 1\n", anchor},
		{"an anchor deep in a list", "a:\n  - b: &x 1\n", anchor},
		{"an anchor on the root", "&r\na: 1\n", anchor},
		{"an anchor name with a dot", "a: &a.b 1\n", yqsem.FormUnreadable},
		{"an alias with no anchor", "a: *b\n", yqsem.FormUnreadable},
		{"a tag at the anchor of an alias", "a: &x !!binary eA==\nb: *x\n", anchor},
		{"a merge key and a key that it sets", "x: &x {a: 1}\nz: {<<: *x, a: 2}\n", anchor},
		{"an alias as a key", "a: &k b\n*k : 1\n", anchor},
		{"an anchor on a key", "&a k: 1\n", anchor},
		// Each merge key: plain, quoted, twice (a key twice).
		{"a plain merge key", "<<: {a: 1}\n", merge},
		{"a double-quoted merge key", "\"<<\": {a: 1}\n", merge},
		{"a single-quoted merge key", "'<<': {a: 1}\n", merge},
		{"a merge key twice", "<<: {a: 1}\n<<: {b: 2}\n", unread},
		// A second document, also an empty one; it comes before a tag.
		{"a second document", "a: 1\n---\nb: 2\n", yqsem.FormDocuments},
		{"an empty second document", "a: 1\n---\n", yqsem.FormDocuments},
		{"a list as the second document", "a: 1\n--- []\n", yqsem.FormDocuments},
		{"a tag in the second document", "a: 1\n---\nb: !!str c\n", yqsem.FormDocuments},
		// A file that does not parse.
		{"a list that does not end", "a: [\n", yqsem.FormUnreadable},
		// A key that is not a scalar. An explicit key, also of a key in a
		// block style, is YAML that lo cannot read.
		{"a list key", "[a]: 1\n", nonScalar},
		{"a map key", "{a: 1}: 1\n", nonScalar},
		{"an explicit list key", "? [a]\n: 1\n", unread},
		{"an explicit map key", "? {a: 1}\n: 1\n", unread},
		{"a folded key", "? >\n  k\n: v\n", unread},
		// A plain key that YAML 1.1 or 1.2 reads as another type.
		{"an int key", "replicas:\n  1: a\n", yqsem.FormPlainKey},
		{"a bool key of YAML 1.1", "on: a\n", yqsem.FormPlainKey},
		{"a null key", "~: a\n", yqsem.FormPlainKey},
		{"a date key", "2001-12-14: a\n", yqsem.FormPlainKey},
		{"quoted keys that look like other types", "\"1\": a\n'on': b\n\"~\": c\n", ""},
		// A document that is not a mapping.
		{"a list", "- a\n", yqsem.FormRoot},
		{"a scalar", "text\n", yqsem.FormRoot},
		{"null", "~\n", ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			path := filepath.Join(t.TempDir(), "values.yaml")
			testutil.WriteFile(t, path, tc.yaml)
			want := ""
			if tc.want != "" {
				want = path + " holds " + tc.want + ", which lo does not stack"
			}
			err := StackFormError([]ValueLayer{{Values: nil}, {File: path}})
			if got := errText(err); got != want {
				t.Errorf("StackFormError(%q) = %q, want %q", tc.yaml, got, want)
			}
		})
	}
}

// errText is the text of err, or "" for nil.
func errText(err error) string {
	if err == nil {
		return ""
	}
	return err.Error()
}

// When lo stacks, a values file of the stack (a listed file or an own file)
// or the inline values with a form that is not on the allow-list stop the
// render, and so do the chart.yaml forms that lo refuses. Each refusal comes
// before the first temp folder and the first write. The test watches the
// whole staging parent folder (TMPDIR of a real run, the TMPDIR of the
// boundary of a dry run) with its stamp (folderStamp): the modification
// time and the ctime in nanoseconds, and the inode of each entry. A file
// that lo writes and removes again before it returns changes the stamp,
// also for root. The stagingTemp spy is a second check. The bats twin is
// "addons::render refuses a form that lo does not stack, before any mktemp
// or write" in tests/unit/bootstrap_test.bats.
func TestRenderRefusesAFormThatLoDoesNotStackBeforeAnyWrite(t *testing.T) {
	orig := stagingTemp
	t.Cleanup(func() { stagingTemp = orig })
	var made []string
	stagingTemp = func(dir, pattern string) (string, error) {
		made = append(made, pattern)
		return "", errors.New("the test makes no copy")
	}
	const which = ", which lo does not stack"
	tag := yqsem.FormTag
	for _, tc := range []struct {
		name, chart, inline, want string
		files                     map[string]string
		dry                       bool
	}{
		{name: "a !!binary value in values.yaml",
			files: map[string]string{"values.yaml": "a: !!binary eA==\n"},
			want:  "DIR/values.yaml holds " + tag + which},
		{name: "a !!binary value in values.yaml, dry run", dry: true,
			files: map[string]string{"values.yaml": "a: !!binary eA==\n"},
			want:  "DIR/values.yaml holds " + tag + which},
		{name: "the non-specific tag in values.yaml",
			files: map[string]string{"values.yaml": "a: ! 12\n"},
			want:  "DIR/values.yaml holds " + tag + which},
		{name: "a core tag in values.yaml",
			files: map[string]string{"values.yaml": "a: !!str 12\n"},
			want:  "DIR/values.yaml holds " + tag + which},
		{name: "a tagged key in a listed file", chart: "valueFiles:\n  - listed.yaml\n",
			files: map[string]string{"listed.yaml": "!!int 1: a\n", "values.yaml": "b: 1\n"},
			want:  "DIR/listed.yaml holds " + tag + which},
		{name: "a tag in the driver file", files: map[string]string{"values.yaml": "a: 1\n", "values.lo.yaml": "a: !x 1\n"},
			want: "DIR/values.lo.yaml holds " + tag + which},
		{name: "a !!binary key and the same text in a later layer",
			files: map[string]string{"values.yaml": "!!binary eA==: base\n", "values.lo.yaml": "eA==: layer\n"},
			want:  "DIR/values.yaml holds " + tag + which},
		// Each anchor and alias, and a merge that removes an anchor that an
		// alias needs. An anchor name that only yq reads and an alias with
		// no anchor are YAML that lo cannot read.
		{name: "an anchor, an alias and a merge key in a listed file", chart: "valueFiles:\n  - listed.yaml\n",
			files: map[string]string{"listed.yaml": "x-labels: &labels\n  tier: base\npool:\n  <<: *labels\n", "values.yaml": "b: 1\n"},
			want:  "DIR/listed.yaml holds " + yqsem.FormAnchor + which},
		{name: "an anchor name with a dot in values.yaml", files: map[string]string{"values.yaml": "a: &a.b 1\n"},
			want: "DIR/values.yaml holds " + yqsem.FormUnreadable + which},
		{name: "an alias that a later layer removes the anchor of",
			files: map[string]string{"values.yaml": "a: &x {k: 1}\n", "values.lo.yaml": "a: 2\nb: *x\n"},
			want:  "DIR/values.yaml holds " + yqsem.FormAnchor + which},
		{name: "an alias with no anchor in values.yaml", files: map[string]string{"values.yaml": "a: *b\n"},
			want: "DIR/values.yaml holds " + yqsem.FormUnreadable + which},
		// Each merge key, plain or quoted.
		{name: "a merge key in values.yaml", files: map[string]string{"values.yaml": "<<: {a: 1}\n"},
			want: "DIR/values.yaml holds " + yqsem.FormMergeKey + which},
		{name: "a quoted merge key in values.yaml", files: map[string]string{"values.yaml": "\"<<\": {a: 1}\n"},
			want: "DIR/values.yaml holds " + yqsem.FormMergeKey + which},
		// A plain key that YAML 1.1 or 1.2 reads as another type.
		{name: "an int key in values.yaml", files: map[string]string{"values.yaml": "a:\n  1: x\n"},
			want: "DIR/values.yaml holds " + yqsem.FormPlainKey + which},
		{name: "a bool key of YAML 1.1 in a listed file", chart: "valueFiles:\n  - listed.yaml\n",
			files: map[string]string{"listed.yaml": "yes: 1\n", "values.yaml": "b: 1\n"},
			want:  "DIR/listed.yaml holds " + yqsem.FormPlainKey + which},
		// A key twice is YAML that lo cannot read: Go's merge and yq's merge
		// can keep another entry.
		{name: "a key twice in values.yaml", files: map[string]string{"values.yaml": "a: {x: 1}\na: {z: 2}\n"},
			want: "DIR/values.yaml holds " + yqsem.FormUnreadable + which},
		{name: "a key twice, once quoted, in a listed file", chart: "valueFiles:\n  - listed.yaml\n",
			files: map[string]string{"listed.yaml": "\"a\": 1\na: 2\n", "values.yaml": "b: 1\n"},
			want:  "DIR/listed.yaml holds " + yqsem.FormUnreadable + which},
		{name: "a list key in values.yaml", files: map[string]string{"values.yaml": "[a]: 1\n"},
			want: "DIR/values.yaml holds " + yqsem.FormComplexKey + which},
		{name: "an explicit key in values.yaml", files: map[string]string{"values.yaml": "? a\n: 1\n"},
			want: "DIR/values.yaml holds " + yqsem.FormUnreadable + which},
		// A second document, also an empty one, and a file that does not
		// parse.
		{name: "two documents in a listed file", chart: "valueFiles:\n  - listed.yaml\n",
			files: map[string]string{"listed.yaml": "first: 1\n---\nsecond: 2\n", "values.yaml": "b: 1\n"},
			want:  "DIR/listed.yaml holds " + yqsem.FormDocuments + which},
		{name: "an empty second document in values.yaml", files: map[string]string{"values.yaml": "a: 1\n---\n"},
			want: "DIR/values.yaml holds " + yqsem.FormDocuments + which},
		{name: "a list as the second document in values.yaml", files: map[string]string{"values.yaml": "a: 1\n--- []\n"},
			want: "DIR/values.yaml holds " + yqsem.FormDocuments + which},
		{name: "values.yaml that does not parse", files: map[string]string{"values.yaml": "a: [\n"},
			want: "DIR/values.yaml holds " + yqsem.FormUnreadable + which},
		{name: "a list as values.yaml", files: map[string]string{"values.yaml": "- a\n"},
			want: "DIR/values.yaml holds " + yqsem.FormRoot + which},
		// The inline values.
		{name: "a tag in the inline values", inline: "a: !!binary eA==",
			want: "the inline values for DIR hold " + tag + which},
		{name: "a key twice in the inline values", inline: "a: 1\na: 2",
			want: "the inline values for DIR hold " + yqsem.FormUnreadable + which},
		{name: "an anchor in the inline values", inline: "a: &x 1\nb: *x",
			want: "the inline values for DIR hold " + yqsem.FormAnchor + which},
		{name: "inline values that do not parse", inline: "a: [",
			want: "the inline values for DIR hold " + yqsem.FormUnreadable + which},
		{name: "a plain bool key in the inline values", inline: "off: 1",
			want: "the inline values for DIR hold " + yqsem.FormPlainKey + which},
		// chart.yaml.
		{name: "a !!binary key in chart.yaml", chart: "!!binary dmFsdWVz: {a: 1}\n",
			files: map[string]string{"values.yaml": "a: 1\n"},
			want:  "CHART holds " + tag + which},
		{name: "a key twice in chart.yaml", chart: "values: {a: 1}\nvalues: {a: 2}\n",
			files: map[string]string{"values.yaml": "a: 1\n"},
			want:  "CHART holds YAML that lo cannot read" + which},
		{name: "an anchor in chart.yaml", chart: "metadata: &m {name: app}\n",
			files: map[string]string{"values.yaml": "a: 1\n"},
			want:  "CHART holds a YAML anchor or alias" + which},
		{name: "a merge key in the values map of chart.yaml", chart: "values:\n  <<: {a: 1}\n",
			files: map[string]string{"values.yaml": "a: 1\n"},
			want:  "CHART holds a merge key (<<)" + which},
		{name: "a listed file that is not there", chart: "valueFiles:\n  - missing.yaml\n",
			files: map[string]string{"values.yaml": "a: 1\n"},
			want:  "CHART valueFiles: file not found: DIR/missing.yaml"},
		{name: "a name of the copy", files: map[string]string{"values.yaml": "a: 1\n", "values.merged.yaml": "b: 1\n"},
			want: "DIR holds values.merged.yaml, and lo writes a file with this name in its copy of the folder. Rename the file"},
		// Forms that the readers do not agree on: a colon before a value in a
		// flow collection, a tab in the indent, a tab after a block indicator,
		// and an explicit key in a flow sequence.
		{name: "a colon before a value in a flow sequence", files: map[string]string{"values.yaml": "a: [:x]\n"},
			want: "DIR/values.yaml holds " + yqsem.FormUnreadable + which},
		{name: "a colon before a value in a flow mapping", files: map[string]string{"values.yaml": "k: {a: :x}\n"},
			want: "DIR/values.yaml holds " + yqsem.FormUnreadable + which},
		{name: "a tab in the indent", files: map[string]string{"values.yaml": "a:\n\tb: 1\n"},
			want: "DIR/values.yaml holds " + yqsem.FormUnreadable + which},
		{name: "a tab after a block indicator", files: map[string]string{"values.yaml": "k:\n  - \tx\n"},
			want: "DIR/values.yaml holds " + yqsem.FormUnreadable + which},
		{name: "an explicit key in a flow sequence", files: map[string]string{"values.yaml": "a: [?a]\n"},
			want: "DIR/values.yaml holds " + yqsem.FormUnreadable + which},
	} {
		t.Run(tc.name, func(t *testing.T) {
			made = nil
			dir := filepath.Join(t.TempDir(), "addons", "app")
			chart := dir + "/chart.yaml"
			testutil.WriteFile(t, chart, "kind: ChartRenderer\n"+tc.chart)
			for name, content := range tc.files {
				testutil.WriteFile(t, filepath.Join(dir, name), content)
			}
			paths := testPaths(t)
			staging := agedFolder(t)
			var b *DryRunBoundary
			if tc.dry {
				b = &DryRunBoundary{Tmp: staging}
			} else {
				t.Setenv("TMPDIR", staging)
			}
			before := folderStamp(t, staging)
			var errBuf strings.Builder
			_, cleanup, err := stageBuildDir(paths, &errBuf, dir, "lo", "", tc.inline, b)
			after := folderStamp(t, staging)
			cleanup()
			if err == nil {
				t.Fatalf("stageBuildDir: no error, want %q", tc.want)
			}
			want := "addons::render: " + strings.NewReplacer("CHART", chart, "DIR", dir).Replace(tc.want)
			if !strings.Contains(errBuf.String(), want) {
				t.Errorf("stderr = %q, want it to hold %q", errBuf.String(), want)
			}
			if before != after {
				t.Errorf("the render wrote in the staging parent folder before the refusal:\nbefore %s\nafter  %s", before, after)
			}
			if len(made) != 0 {
				t.Errorf("the render made the folder of the copy (%v) before the refusal", made)
			}
		})
	}
	// The same through Render: kustomize does not run. The no-mint check of
	// Render makes its own temp folder in TMPDIR when the switch is on, so
	// the test turns it off.
	t.Setenv(secret.NoMintEnv, "")
	made = nil
	dir := filepath.Join(t.TempDir(), "addons", "app")
	testutil.WriteFile(t, filepath.Join(dir, "chart.yaml"), "kind: ChartRenderer\n")
	testutil.WriteFile(t, filepath.Join(dir, "values.yaml"), "a: !!binary eA==\n")
	f := newFakeKustomize(t, stackManifest)
	paths := testPaths(t)
	staging := agedFolder(t)
	t.Setenv("TMPDIR", staging)
	before := folderStamp(t, staging)
	var errBuf strings.Builder
	if _, err := Render(t.Context(), paths, f, &errBuf, dir, "lo", "", "", nil); err == nil {
		t.Fatalf("Render: no error for a !!binary value in values.yaml")
	}
	if after := folderStamp(t, staging); before != after {
		t.Errorf("Render wrote in the staging parent folder before the refusal:\nbefore %s\nafter  %s", before, after)
	}
	if len(f.calls) != 0 || len(made) != 0 {
		t.Errorf("kustomize ran %d time(s), the copy was made %d time(s), after the refusal", len(f.calls), len(made))
	}
}

// The stamp of a folder sees a file that lo makes and removes again: the
// check of the test above does not pass such a write.
func TestFolderStampSeesAWriteThatIsRemovedAgain(t *testing.T) {
	dir := agedFolder(t)
	before := folderStamp(t, dir)
	f := filepath.Join(dir, "lok8s-addon-x")
	if err := os.WriteFile(f, []byte("a: 1\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(f); err != nil {
		t.Fatal(err)
	}
	if after := folderStamp(t, dir); before == after {
		t.Errorf("the stamp did not change after a write and a remove: %s", after)
	}
}

// agedFolder returns a new empty folder with a modification time in 2000.
// A write in it moves the modification time to now, also when the clock of
// the kernel has not ticked since the test read the stamp. Call it after
// each t.TempDir of the test that comes before a TMPDIR change, because
// t.TempDir makes its folder in TMPDIR.
func agedFolder(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	old := time.Unix(946684800, 0)
	if err := os.Chtimes(dir, old, old); err != nil {
		t.Fatal(err)
	}
	return dir
}

// After the write of values.merged.yaml, lo reads the file again and
// compares it with the merged tree (readsBack). Values that YAML can write
// in more than one way (a date, a quoted "on", a quoted number, a block
// scalar that keeps its line ends, a null in a flow list) read back, so the
// render goes on. A staged file that is not the same stops the render,
// names the addon folder, and the copy is removed: kustomize does not run.
// The cases: the quotes of the string "1" are gone (the value is the number
// 1), the quotes of the string "on" are gone (YAML 1.2 reads the same
// string, Helm with YAML 1.1 reads true), another value of another key, and
// one more key. A plain `on` of a values file stays plain and reads back.
// The bats twin is "addons::render reads the staged values.merged.yaml
// back" in tests/unit/bootstrap_test.bats.
func TestRenderReadsBackTheStagedValues(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "addons", "app")
	testutil.WriteFile(t, filepath.Join(dir, "chart.yaml"), "kind: ChartRenderer\n")
	testutil.WriteFile(t, filepath.Join(dir, "values.yaml"),
		"d: 2001-12-14\ns: \"on\"\np: on\nq: \"1\"\nb: |+\n  x\n\nl: [1, \"2\", ~, {c: d}]\n")
	_, merged, _ := stagedFiles(t, dir, "i: 3")
	wantMerged(t, merged, map[string]string{"s": "on", "p": "on", "q": "1", "i": "3", "b": "x\n\n"})
	if !strings.Contains(merged, "\np: on\n") || !strings.Contains(merged, "\ns: \"on\"\n") {
		t.Errorf("the staged file does not keep the style of p and s:\n%s", merged)
	}

	for _, tc := range []struct{ name, old, new string }{
		{"a quoted string that becomes a number", "q: \"1\"", "q: 1"},
		{"a quoted string that YAML 1.1 reads as a bool", "s: \"on\"", "s: on"},
		{"another value of another key", "i: 3", "i: 4"},
		{"one more key", "i: 3", "i: 3\nz: 1"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			orig := stageWrite
			t.Cleanup(func() { stageWrite = orig })
			var staged string
			stageWrite = func(path string, data []byte) error {
				if filepath.Base(path) == "values.merged.yaml" {
					staged = filepath.Dir(path)
					if !strings.Contains(string(data), tc.old) {
						t.Errorf("the staged file holds no %q:\n%s", tc.old, data)
					}
					data = []byte(strings.Replace(string(data), tc.old, tc.new, 1))
				}
				return writeStagedFile(path, data)
			}
			f := newFakeKustomize(t, stackManifest)
			var errBuf strings.Builder
			if _, err := Render(t.Context(), testPaths(t), f, &errBuf, dir, "lo", "", "i: 3", nil); err == nil {
				t.Fatalf("Render: no error for a staged file that does not read back")
			}
			want := "addons::render: the staged values.merged.yaml for " + dir +
				" is not the same as the merged values (lo read it again after the write)"
			if !strings.Contains(errBuf.String(), want) {
				t.Errorf("stderr = %q, want it to hold %q", errBuf.String(), want)
			}
			if staged == "" {
				t.Fatal("the render wrote no values.merged.yaml")
			}
			if _, err := os.Stat(staged); !errors.Is(err, os.ErrNotExist) {
				t.Errorf("the copy %s is still there after the refusal (%v)", staged, err)
			}
			if len(f.calls) != 0 {
				t.Errorf("kustomize ran %d time(s) after the refusal", len(f.calls))
			}
		})
	}
}

// sameValue is reflect.DeepEqual over each map, list and value: a NaN is
// not the same as a NaN (no merged tree holds one: the form check refuses
// a plain .nan), and values of another type or another length are
// different.
func TestSameValue(t *testing.T) {
	nan := math.NaN()
	for _, tc := range []struct {
		a, b any
		want bool
	}{
		{map[string]any{"n": nan}, map[string]any{"n": nan}, false},
		{[]any{1, "2", nil}, []any{1, "2", nil}, true},
		{map[string]any{"a": 1}, map[string]any{"a": "1"}, false},
		{map[string]any{"a": 1}, map[string]any{"a": 1, "b": 2}, false},
		{[]any{nan}, []any{1.0}, false},
		{map[any]any{1: "a"}, map[any]any{1: "a"}, true},
		{"on", true, false},
	} {
		if got := sameValue(tc.a, tc.b); got != tc.want {
			t.Errorf("sameValue(%v, %v) = %v, want %v", tc.a, tc.b, got, tc.want)
		}
	}
}

// OwnValueFiles keeps the addon folder as it is given: a ./ in it stays, as
// in bash, so an error names the file in the same way in both.
func TestOwnValueFilesKeepTheFolderAsGiven(t *testing.T) {
	root := t.TempDir()
	dir := root + "/clusters/d.dev/./targets/app"
	testutil.WriteFile(t, filepath.Join(dir, "values.yaml"), "a: 1\n")
	testutil.WriteFile(t, filepath.Join(dir, "values.lo.yaml"), "a: 2\n")
	got := OwnValueFiles(dir, "lo", "")
	want := []string{dir + "/values.yaml", dir + "/values.lo.yaml"}
	if strings.Join(got, "\n") != strings.Join(want, "\n") {
		t.Errorf("OwnValueFiles = %q, want %q", got, want)
	}
}
