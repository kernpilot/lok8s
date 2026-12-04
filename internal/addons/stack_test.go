package addons

// stack_test.go: the value stack of a chart addon (ValueStack; bash:
// addons::_value_stack). When lo stacks, the valueFiles and the values: map
// of chart.yaml go under lo's own files, an own file that chart.yaml lists
// is merged once, and the chart.yaml of the copy names the merged file
// only. The bats twins are in tests/unit/bootstrap_test.bats.

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/render"
	"github.com/kernpilot/lok8s/internal/testutil"
	"github.com/kernpilot/lok8s/internal/yqsem"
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

// lo merges a values file with the yq idiom of MergeValueFiles: each
// document of a listed file takes part, and a later document wins. The docs
// say that helm can read such a file in a different way; this test pins
// what lo does.
func TestRenderMergesEachDocumentOfAListedFile(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "addons", "app")
	testutil.WriteFile(t, filepath.Join(dir, "listed.yaml"), "first: 1\nboth: first\n---\nsecond: 2\nboth: second\n")
	testutil.WriteFile(t, filepath.Join(dir, "chart.yaml"), "kind: ChartRenderer\nvalueFiles:\n  - listed.yaml\n")
	testutil.WriteFile(t, filepath.Join(dir, "values.yaml"), "only_own: own\n")
	_, merged, _ := stagedFiles(t, dir, "")
	wantMerged(t, merged, map[string]string{"first": "1", "second": "2", "both": "second", "only_own": "own"})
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
// key and the cause; the render prints it after "addons::render: ".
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
			"failed to read CHART"},
		{"two documents", "kind: ChartRenderer\n---\nkind: Other\n",
			"CHART holds more than one YAML document (lo stacks a chart.yaml with one document only)"},
		{"a document start at the end", "valueFiles:\n  - listed.yaml\n---\n",
			"CHART holds more than one YAML document (lo stacks a chart.yaml with one document only)"},
		{"a merge key", "<<: {valueFiles: [listed.yaml]}\n",
			"CHART holds a YAML anchor, alias or merge key (lo stacks a chart.yaml without them)"},
		{"a merge key in the values map", "values:\n  <<: {a: 1}\n",
			"CHART holds a YAML anchor, alias or merge key (lo stacks a chart.yaml without them)"},
		{"an anchor and an alias", "valueFiles: &v [listed.yaml]\nother: *v\n",
			"CHART holds a YAML anchor, alias or merge key (lo stacks a chart.yaml without them)"},
		{"an anchor alone", "metadata: &m {name: app}\n",
			"CHART holds a YAML anchor, alias or merge key (lo stacks a chart.yaml without them)"},
		{"a line break in a path", "valueFiles:\n  - \"a\\nb\"\n",
			"CHART valueFiles: an element holds a line break or another control character (lo stacks a file path without them)"},
		{"a control character after an empty element", "valueFiles:\n  - \"\"\n  - \"a\\tb\"\n",
			"CHART valueFiles: an element holds a line break or another control character (lo stacks a file path without them)"},
		{"a C1 control character in a path", "valueFiles:\n  - \"a\\u0085b\"\n",
			"CHART valueFiles: an element holds a line break or another control character (lo stacks a file path without them)"},
		// Each explicit tag, on a key or a value: khelm decodes !!binary
		// dmFsdWVz to values, which the copy would keep, and Helm reads
		// ! 12 as a string. The core tags and the non-specific tag ! are
		// refused too.
		{"a !!binary key that names values", "!!binary dmFsdWVz: {policyAuditMode: true}\n",
			"CHART holds a YAML tag (lo stacks a chart.yaml without them)"},
		{"a core tag on a key", "!!str values: {a: 1}\n",
			"CHART holds a YAML tag (lo stacks a chart.yaml without them)"},
		{"the non-specific tag on a key", "! values: {a: 1}\n",
			"CHART holds a YAML tag (lo stacks a chart.yaml without them)"},
		{"a local tag on values", "values: !custom {x: 1}\n",
			"CHART holds a YAML tag (lo stacks a chart.yaml without them)"},
		{"the non-specific tag on values", "values: ! {x: 1}\n",
			"CHART holds a YAML tag (lo stacks a chart.yaml without them)"},
		{"a !!binary value", "metadata:\n  name: !!binary YXBw\n",
			"CHART holds a YAML tag (lo stacks a chart.yaml without them)"},
		{"a verbatim core tag", "values: {a: !<tag:yaml.org,2002:str> x}\n",
			"CHART holds a YAML tag (lo stacks a chart.yaml without them)"},
		{"a core tag on values", "values: !!str {x: 1}\n",
			"CHART holds a YAML tag (lo stacks a chart.yaml without them)"},
		{"a core tag on valueFiles", "valueFiles: !!map [listed.yaml]\n",
			"CHART holds a YAML tag (lo stacks a chart.yaml without them)"},
		{"a tag in a list key", "? [! a]\n: 1\n",
			"CHART holds a YAML tag (lo stacks a chart.yaml without them)"},
		// A key that is not a scalar.
		{"a list key", "? [values]\n: {a: 1}\n",
			"CHART holds a mapping key that is not a scalar (lo stacks a chart.yaml without them)"},
		{"a map key", "values:\n  ? {a: 1}\n  : 1\n",
			"CHART holds a mapping key that is not a scalar (lo stacks a chart.yaml without them)"},
		// An alias as a key is an alias: chart.yaml has none.
		{"an alias key", "a: &k values\n*k : {a: 1}\n",
			"CHART holds a YAML anchor, alias or merge key (lo stacks a chart.yaml without them)"},
		// A key twice: the two implementations and khelm can each read
		// another values: map. Of the two entries, the walk reads the
		// last one only, so a tag in the first one is not found.
		{"values twice", "values: {a: 1}\nvalues: {a: 2}\n",
			"CHART holds a key twice in one mapping (lo stacks a chart.yaml without them)"},
		{"a key twice in a nested map", "metadata:\n  name: a\n  name: b\n",
			"CHART holds a key twice in one mapping (lo stacks a chart.yaml without them)"},
		{"a key twice with a tag in the first entry", "values: {a: ! 1}\nvalues: {a: 2}\n",
			"CHART holds a key twice in one mapping (lo stacks a chart.yaml without them)"},
		{"a key twice with a tag in the last entry", "values: {a: 1}\nvalues: {a: ! 2}\n",
			"CHART holds a YAML tag (lo stacks a chart.yaml without them)"},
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

// A quoted "<<" is a plain string key, not a merge key: lo stacks such a
// chart.yaml. A path with a character above the control characters (an
// accented letter, a no-break space) is a plain path too.
func TestValueStackTakesAQuotedMergeKeyNameAndAPlainNonASCIIPath(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "addons", "app")
	testutil.WriteFile(t, filepath.Join(dir, "chart.yaml"),
		"kind: ChartRenderer\n\"<<\": a string key\nvalueFiles:\n  - \"caf\\u00e9\\u00a0listed.yaml\"\n")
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
// lo does not stack, and the form. The table holds the answers of the bash
// twin, addons::_form_problem, with the pinned yq (v4.54.3): each explicit
// tag, the core tags and ! included (a tag that YAML resolves is not one),
// each document, a walk into a key but not into an alias, and of a key that
// a mapping holds twice, the last entry only. An anchor, an alias and a
// plain merge key on a value stack as before. The bats twin is
// "addons::_form_problem finds each form as yq's ... walks a values file" in
// tests/unit/bootstrap_test.bats.
func TestStackFormErrorNamesTheFormOfAValuesFile(t *testing.T) {
	const (
		tag       = yqsem.FormTag
		twice     = yqsem.FormRepeatedKey
		keyA      = yqsem.FormKeyAlias
		nonScalar = yqsem.FormComplexKey
	)
	for _, tc := range []struct{ name, yaml, want string }{
		{"plain values", "a: 1\nb: [x, {c: d}]\n", ""},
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
		{"a core tag after an anchor", "a: &x !!str y\n", tag},
		{"a resolved timestamp", "a: 2001-12-14\n", ""},
		{"the non-specific tag !", "a: ! z\n", tag},
		{"an anchor, an alias and a plain merge key", "x-l: &l {k: v}\np:\n  <<: *l\n  o: 1\n", ""},
		{"a !!binary value", "a: !!binary eA==\n", tag},
		{"an explicit !!timestamp", "a: !!timestamp 2001-12-14\n", tag},
		{"a local tag on a map", "values: !custom {x: 1}\n", tag},
		{"a URI tag", "a: !<tag:example.com,2000:x> y\n", tag},
		{"a tag on the root", "!custom\na: 1\n", tag},
		{"a tag in a list", "- !!binary eA==\n", tag},
		{"a tag deep in a list", "a:\n  - b: !x c\n", tag},
		{"a tag in the second document", "a: 1\n---\nb: !!set {c}\n", tag},
		{"a tag at the anchor of an alias", "a: &x !!binary eA==\nb: *x\n", tag},
		{"a !!binary key", "!!binary dmFsdWVz: {policyAuditMode: true}\n", tag},
		{"an explicit merge key", "!!merge <<: {a: 1}\n", tag},
		{"a core tag on a quoted key", "!!str \"a\": 1\n", tag},
		{"a tagged key that a later key repeats", "!!str a: 1\na: 2\n", twice},
		{"a tag in an entry that a later key repeats", "a: !!binary eA==\na: 1\n", twice},
		{"a quoted key that a later key repeats", "\"a\": !!binary eA==\na: 1\n", twice},
		{"a tag under an entry that a later key repeats", "a: {b: !!binary eA==}\na: 1\n", twice},
		{"a tag in the last entry of a repeated key", "a: 1\na: !!binary eA==\n", tag},
		{"a tag in a list key", "? [!!binary eA==]\n: x\n", tag},
		{"a key twice", "a: 1\na: 2\n", twice},
		{"a merge key twice", "<<: {a: 1}\n<<: {b: 2}\n", twice},
		{"a merge key and a key that it sets", "x: &x {a: 1}\ny: {<<: *x, a: 2}\n", ""},
		{"an alias as a key", "a: &k b\n*k : 1\n", keyA},
		{"an anchor on a key", "&a k: 1\n", keyA},
		{"a list key", "? [a]\n: 1\n", nonScalar},
		{"a map key", "? {a: 1}\n: 1\n", nonScalar},
	} {
		t.Run(tc.name, func(t *testing.T) {
			path := filepath.Join(t.TempDir(), "values.yaml")
			testutil.WriteFile(t, path, tc.yaml)
			want := ""
			if tc.want != "" {
				want = path + " holds " + tc.want + " (lo stacks a values file without them)"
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
// or the inline values with a form that lo does not stack stop the render,
// and so do the chart.yaml forms that lo refuses. Each refusal comes before
// the first temp folder and the first write. The test watches the whole
// staging parent folder (TMPDIR of a real run, the TMPDIR of the boundary
// of a dry run), not only stagingTemp: the folder is read-only during the
// render, so a write in it, also a write that lo removes before it
// returns, fails the render with another error than the refusal. The
// folder is empty after the refusal (this holds also for root, which can
// write into a read-only folder). The bats twin is "addons::render refuses
// a form that lo does not stack, before any mktemp or write" in
// tests/unit/bootstrap_test.bats.
func TestRenderRefusesAFormThatLoDoesNotStackBeforeAnyWrite(t *testing.T) {
	orig := stagingTemp
	t.Cleanup(func() { stagingTemp = orig })
	var made []string
	stagingTemp = func(dir, pattern string) (string, error) {
		made = append(made, pattern)
		return "", errors.New("the test makes no copy")
	}
	tag := yqsem.FormTag
	for _, tc := range []struct {
		name, chart, inline, want string
		files                     map[string]string
		dry                       bool
	}{
		{name: "a !!binary value in values.yaml",
			files: map[string]string{"values.yaml": "a: !!binary eA==\n"},
			want:  "DIR/values.yaml holds " + tag + " (lo stacks a values file without them)"},
		{name: "a !!binary value in values.yaml, dry run", dry: true,
			files: map[string]string{"values.yaml": "a: !!binary eA==\n"},
			want:  "DIR/values.yaml holds " + tag + " (lo stacks a values file without them)"},
		{name: "the non-specific tag in values.yaml",
			files: map[string]string{"values.yaml": "a: ! 12\n"},
			want:  "DIR/values.yaml holds " + tag + " (lo stacks a values file without them)"},
		{name: "a core tag in values.yaml",
			files: map[string]string{"values.yaml": "a: !!str 12\n"},
			want:  "DIR/values.yaml holds " + tag + " (lo stacks a values file without them)"},
		{name: "a tagged key in a listed file", chart: "valueFiles:\n  - listed.yaml\n",
			files: map[string]string{"listed.yaml": "!!str a: 1\n", "values.yaml": "b: 1\n"},
			want:  "DIR/listed.yaml holds " + tag + " (lo stacks a values file without them)"},
		{name: "a tag in the driver file", files: map[string]string{"values.yaml": "a: 1\n", "values.lo.yaml": "a: !x 1\n"},
			want: "DIR/values.lo.yaml holds " + tag + " (lo stacks a values file without them)"},
		// A tagged key and the same key without the tag in a later layer:
		// Go matched them by their text and kept the tagged key, bash kept
		// the later one. lo refuses the tagged key.
		{name: "a !!binary key and the same text in a later layer",
			files: map[string]string{"values.yaml": "!!binary eA==: base\n", "values.lo.yaml": "eA==: layer\n"},
			want:  "DIR/values.yaml holds " + tag + " (lo stacks a values file without them)"},
		// A key twice: Go's merge and yq's merge can keep another entry.
		{name: "a key twice in values.yaml", files: map[string]string{"values.yaml": "a: {x: 1}\na: {y: 2}\n"},
			want: "DIR/values.yaml holds " + yqsem.FormRepeatedKey + " (lo stacks a values file without them)"},
		{name: "a merge key twice in a listed file", chart: "valueFiles:\n  - listed.yaml\n",
			files: map[string]string{"listed.yaml": "<<: {a: 1}\n<<: {b: 2}\n", "values.yaml": "b: 1\n"},
			want:  "DIR/listed.yaml holds " + yqsem.FormRepeatedKey + " (lo stacks a values file without them)"},
		{name: "a list key in values.yaml", files: map[string]string{"values.yaml": "? [a]\n: 1\n"},
			want: "DIR/values.yaml holds " + yqsem.FormComplexKey + " (lo stacks a values file without them)"},
		{name: "an alias as a key in values.yaml", files: map[string]string{"values.yaml": "a: &k b\n*k : 1\n"},
			want: "DIR/values.yaml holds " + yqsem.FormKeyAlias + " (lo stacks a values file without them)"},
		{name: "a tag in the inline values", inline: "a: !!binary eA==",
			want: "the inline values for DIR hold " + tag + " (lo stacks values without them)"},
		{name: "a key twice in the inline values", inline: "a: 1\na: 2",
			want: "the inline values for DIR hold " + yqsem.FormRepeatedKey + " (lo stacks values without them)"},
		{name: "a !!binary key in chart.yaml", chart: "!!binary dmFsdWVz: {a: 1}\n",
			files: map[string]string{"values.yaml": "a: 1\n"},
			want:  "CHART holds " + tag + " (lo stacks a chart.yaml without them)"},
		{name: "a key twice in chart.yaml", chart: "values: {a: 1}\nvalues: {a: 2}\n",
			files: map[string]string{"values.yaml": "a: 1\n"},
			want:  "CHART holds a key twice in one mapping (lo stacks a chart.yaml without them)"},
		{name: "an anchor in chart.yaml", chart: "metadata: &m {name: app}\n",
			files: map[string]string{"values.yaml": "a: 1\n"},
			want:  "CHART holds a YAML anchor, alias or merge key (lo stacks a chart.yaml without them)"},
		{name: "a listed file that is not there", chart: "valueFiles:\n  - missing.yaml\n",
			files: map[string]string{"values.yaml": "a: 1\n"},
			want:  "CHART valueFiles: file not found: DIR/missing.yaml"},
		{name: "a name of the copy", files: map[string]string{"values.yaml": "a: 1\n", "values.merged.yaml": "b: 1\n"},
			want: "DIR holds values.merged.yaml, and lo writes a file with this name in its copy of the folder. Rename the file"},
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
			staging := readOnlyStaging(t)
			var b *DryRunBoundary
			if tc.dry {
				b = &DryRunBoundary{Tmp: staging}
			} else {
				t.Setenv("TMPDIR", staging)
			}
			var errBuf strings.Builder
			_, _, err := stageBuildDir(paths, &errBuf, dir, "lo", "", tc.inline, b)
			if err == nil {
				t.Fatalf("stageBuildDir: no error, want %q", tc.want)
			}
			want := "addons::render: " + strings.NewReplacer("CHART", chart, "DIR", dir).Replace(tc.want)
			if !strings.Contains(errBuf.String(), want) {
				t.Errorf("stderr = %q, want it to hold %q", errBuf.String(), want)
			}
			if len(made) != 0 {
				t.Errorf("the render made the folder of the copy (%v) before the refusal", made)
			}
			if entries, err := os.ReadDir(staging); err != nil || len(entries) != 0 {
				t.Errorf("the staging parent folder holds %d entries after the refusal (%v)", len(entries), err)
			}
		})
	}
	// The same through Render: kustomize does not run.
	made = nil
	dir := filepath.Join(t.TempDir(), "addons", "app")
	testutil.WriteFile(t, filepath.Join(dir, "chart.yaml"), "kind: ChartRenderer\n")
	testutil.WriteFile(t, filepath.Join(dir, "values.yaml"), "a: !!binary eA==\n")
	f := newFakeKustomize(t, stackManifest)
	paths := testPaths(t)
	staging := readOnlyStaging(t)
	t.Setenv("TMPDIR", staging)
	var errBuf strings.Builder
	if _, err := Render(t.Context(), paths, f, &errBuf, dir, "lo", "", "", nil); err == nil {
		t.Fatalf("Render: no error for a !!binary value in values.yaml")
	}
	if len(f.calls) != 0 || len(made) != 0 {
		t.Errorf("kustomize ran %d time(s), the copy was made %d time(s), after the refusal", len(f.calls), len(made))
	}
	if entries, err := os.ReadDir(staging); err != nil || len(entries) != 0 {
		t.Errorf("the staging parent folder holds %d entries after the refusal (%v)", len(entries), err)
	}
}

// readOnlyStaging returns a new empty folder that is read-only until the
// test ends: a staging parent folder in which a write fails. Call it after
// each t.TempDir of the test that comes before a TMPDIR change, because
// t.TempDir makes its folder in TMPDIR.
func readOnlyStaging(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	if err := os.Chmod(dir, 0o500); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(dir, 0o700) })
	return dir
}

// An anchor, an alias and a plain merge key (<<) in a values file stack as
// before: the platform repo has such a values file. The merged file keeps
// them, and Helm resolves the merge key there. The bats twin is
// "addons::render stacks an anchor, an alias and a plain merge key of a
// values file" in tests/unit/bootstrap_test.bats.
func TestRenderStacksAnAnchorAnAliasAndAPlainMergeKeyOfAValuesFile(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "addons", "app")
	testutil.WriteFile(t, filepath.Join(dir, "chart.yaml"), "kind: ChartRenderer\nvalueFiles:\n  - listed.yaml\n")
	testutil.WriteFile(t, filepath.Join(dir, "listed.yaml"),
		"x-labels: &labels\n  tier: base\npool:\n  name: p\n  <<: *labels\ns: \"1\"\n")
	testutil.WriteFile(t, filepath.Join(dir, "values.yaml"), "pool:\n  replicas: 1\n")
	_, merged, _ := stagedFiles(t, dir, "inline: \"3\"")
	wantMerged(t, merged, map[string]string{
		"pool.name": "p", "pool.tier": "base", "pool.replicas": "1", "s": "1", "inline": "3",
	})
	for _, kept := range []string{"&labels", "<<: *labels"} {
		if !strings.Contains(merged, kept) {
			t.Errorf("the merged values lost %q\n%s", kept, merged)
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
