package bootstrapspec

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"gopkg.in/yaml.v3"

	"github.com/kernpilot/lok8s/internal/config"
	"github.com/kernpilot/lok8s/internal/testutil"
)

func parseDoc(t *testing.T, src string) *yaml.Node {
	t.Helper()
	var root yaml.Node
	if err := yaml.Unmarshal([]byte(src), &root); err != nil {
		t.Fatal(err)
	}
	return root.Content[0]
}

func testPaths(t *testing.T) *config.Paths {
	t.Helper()
	base := t.TempDir()
	return &config.Paths{Base: base, Lok8s: filepath.Join(base, ".lok8s"), Clusters: filepath.Join(base, "clusters")}
}

// CompactJSON is the yq -o=json -I=0 shape, and every string it writes is
// valid JSON: control characters go out as \u00xx (strconv.Quote wrote
// \x01, which no JSON reader accepts), <,>,& stay raw.
func TestCompactJSONWritesValidJSON(t *testing.T) {
	t.Parallel()
	doc := parseDoc(t, "- {\"k\": \"ab\\tc<&>\", n: 1.5, b: true, z: ~}\n")
	// YAML source cannot carry a raw control character; the value node can
	// (a JSON-quoted "\\u0001" arrives that way).
	doc.Content[0].Content[1].Value = "a\x01b\tc<&>"
	got := CompactJSON(doc.Content[0])
	want := `{"k":"a\u0001b\tc<&>","n":1.5,"b":true,"z":null}`
	if got != want {
		t.Errorf("CompactJSON = %s, want %s", got, want)
	}
	var back map[string]any
	if err := json.Unmarshal([]byte(got), &back); err != nil {
		t.Fatalf("not valid JSON: %v", err)
	}
	if back["k"] != "a\x01b\tc<&>" {
		t.Errorf("round trip lost the control character: %q", back["k"])
	}
}

func TestResolveCases(t *testing.T) {
	t.Parallel()
	for name, tc := range map[string]struct {
		spec string
		kind string
		want []string
	}{
		"explicit list":         {"spec:\n  bootstrap:\n    - cilium\n    - ccm: {wait: true}\n", "kubeone", []string{`"cilium"`, `{"ccm":{"wait":true}}`}},
		"map values (yq []?)":   {"spec:\n  bootstrap:\n    a: cilium\n    b: {ccm: {}}\n", "lo", []string{`"cilium"`, `{"ccm":{}}`}},
		"explicit empty":        {"spec:\n  bootstrap: []\n", "lo", nil},
		"absent, lo default":    {"spec: {}\n", "lo", []string{"cilium"}},
		"absent, other driver":  {"spec: {}\n", "kubeone", nil},
		"no spec at all":        {"kind: Lo\n", "lo", []string{"cilium"}},
		"present but null (lo)": {"spec:\n  bootstrap:\n", "lo", nil},
	} {
		t.Run(name, func(t *testing.T) {
			var got []string
			for _, it := range Resolve(parseDoc(t, tc.spec), tc.kind) {
				got = append(got, it.Raw)
			}
			if fmt.Sprint(got) != fmt.Sprint(tc.want) {
				t.Errorf("Resolve = %v, want %v", got, tc.want)
			}
		})
	}
}

// A wait that yq's `//` takes as false is false. The bash reads the entry
// as JSON from `yq -o=json`, which prints a tagged `!!bool no` as false,
// then `.wait // false`. So the entry waits for nothing, and no line names
// a non-boolean wait.
func TestParseReadsATaggedBooleanNoWaitAsFalse(t *testing.T) {
	p := testPaths(t)
	chart := filepath.Join(p.Clusters, "d.dev", "targets", "app")
	testutil.WriteFile(t, filepath.Join(chart, "chart.yaml"), "name: app\n")
	doc := parseDoc(t, "\n- ./targets/app: {wait: !!bool no}\n")
	items := Resolve(&yaml.Node{Kind: yaml.MappingNode, Content: []*yaml.Node{
		{Kind: yaml.ScalarNode, Value: "spec"},
		{Kind: yaml.MappingNode, Content: []*yaml.Node{{Kind: yaml.ScalarNode, Value: "bootstrap"}, doc}},
	}}, "lo")
	if len(items) != 1 {
		t.Fatalf("Resolve = %d items", len(items))
	}
	var reported []string
	parser := &Parser{
		Paths:           p,
		Report:          func(format string, a ...any) { reported = append(reported, fmt.Sprintf(format, a...)) },
		MergeValueFiles: func([]string, *yaml.Node) error { return nil },
	}
	e, ok := parser.Parse("d.dev", items[0])
	if !ok || e.Wait || len(reported) != 0 {
		t.Errorf("entry = %+v, ok = %v, reported = %v; want no wait and no line", e, ok, reported)
	}
}

// The bash reads the entry as JSON from `yq -o=json`, then `.wait //
// false`. yq prints each !!bool scalar as true or false in that JSON by the
// rule of yqsem.IsFalse (yq v4.54.3), and the bash compares the text with
// true and false. So `wait: True` waits, and `wait: !!bool 1` does not.
// A quoted "true" is the text true in the JSON too, and an untagged yes is
// not a boolean.
func TestParseReadsABooleanWaitAsTheJSONOfYq(t *testing.T) {
	p := testPaths(t)
	chart := filepath.Join(p.Clusters, "d.dev", "targets", "app")
	testutil.WriteFile(t, filepath.Join(chart, "chart.yaml"), "name: app\n")
	for _, tc := range []struct {
		value string
		wait  bool
		line  string
	}{
		{"true", true, ""},
		{"True", true, ""},
		{"TRUE", true, ""},
		{"!!bool yes", true, ""},
		{"!!bool on", true, ""},
		{"!!bool y", true, ""},
		{"!!bool tRuE", true, ""},
		{"\"true\"", true, ""},
		{"False", false, ""},
		{"!!bool 1", false, ""},
		{"!!bool 0", false, ""},
		{"!!bool off", false, ""},
		{"yes", false, "bootstrap: './targets/app' has a non-boolean wait: 'yes' (use true or false)"},
	} {
		doc := parseDoc(t, "\n- ./targets/app: {wait: "+tc.value+"}\n")
		items := Resolve(&yaml.Node{Kind: yaml.MappingNode, Content: []*yaml.Node{
			{Kind: yaml.ScalarNode, Value: "spec"},
			{Kind: yaml.MappingNode, Content: []*yaml.Node{{Kind: yaml.ScalarNode, Value: "bootstrap"}, doc}},
		}}, "lo")
		if len(items) != 1 {
			t.Fatalf("wait: %s: Resolve = %d items", tc.value, len(items))
		}
		var reported []string
		parser := &Parser{
			Paths:           p,
			Report:          func(format string, a ...any) { reported = append(reported, fmt.Sprintf(format, a...)) },
			MergeValueFiles: func([]string, *yaml.Node) error { return nil },
		}
		e, ok := parser.Parse("d.dev", items[0])
		if tc.line != "" {
			if ok || len(reported) != 1 || reported[0] != tc.line {
				t.Errorf("wait: %s: ok = %v, reported = %v; want the line %q", tc.value, ok, reported, tc.line)
			}
			continue
		}
		if !ok || e.Wait != tc.wait || len(reported) != 0 {
			t.Errorf("wait: %s: entry = %+v, ok = %v, reported = %v; want the wait %v and no line", tc.value, e, ok, reported, tc.wait)
		}
	}
}

// One parse, three callers: the report channel carries the bash message,
// a silent parser (the audit) still fails the entry, and the merge hook
// runs at the bash merge point with the resolved files and the values
// node.
func TestParseReportsThroughTheCaller(t *testing.T) {
	p := testPaths(t)
	chart := filepath.Join(p.Clusters, "d.dev", "targets", "app")
	testutil.WriteFile(t, filepath.Join(chart, "chart.yaml"), "name: app\n")
	testutil.WriteFile(t, filepath.Join(p.Clusters, "d.dev", "one.yaml"), "a: 1\n")
	doc := parseDoc(t, `
- ./targets/app: {name: web, wait: False, valueFiles: [./one.yaml], values: {b: 2}, env: {K: v, M: 1}, dependsOn: [x, 2]}
- ./targets/app: {wait: maybe}
- ./targets/app: {valueFiles: [./missing.yaml]}
- {a: 1, b: 2}
`)
	items := Resolve(&yaml.Node{Kind: yaml.MappingNode, Content: []*yaml.Node{
		{Kind: yaml.ScalarNode, Value: "spec"},
		{Kind: yaml.MappingNode, Content: []*yaml.Node{{Kind: yaml.ScalarNode, Value: "bootstrap"}, doc}},
	}}, "lo")
	if len(items) != 4 {
		t.Fatalf("Resolve = %d items", len(items))
	}

	var reported []string
	var mergedFiles []string
	var mergedValues *yaml.Node
	parser := &Parser{
		Paths:  p,
		Report: func(format string, a ...any) { reported = append(reported, fmt.Sprintf(format, a...)) },
		MergeValueFiles: func(files []string, values *yaml.Node) error {
			mergedFiles, mergedValues = files, values
			return nil
		},
	}

	e, ok := parser.Parse("d.dev", items[0])
	if !ok {
		t.Fatalf("entry 0 failed: %v", reported)
	}
	wantDir := p.Clusters + "/d.dev/./targets/app"
	if e.Name != "web" || !e.Explicit || e.Dir != wantDir || e.Builtin || e.Legacy || e.Wait {
		t.Errorf("entry 0 = %+v", e)
	}
	if len(mergedFiles) != 1 || mergedFiles[0] != p.Clusters+"/d.dev/./one.yaml" || mergedValues == nil {
		t.Errorf("merge hook saw files=%v values=%v", mergedFiles, mergedValues)
	}
	if fmt.Sprint(e.Env) != "[{K v} {M 1}]" || fmt.Sprint(e.Deps) != "[x 2]" {
		t.Errorf("env=%v deps=%v", e.Env, e.Deps)
	}

	if _, ok := parser.Parse("d.dev", items[1]); ok || len(reported) != 1 ||
		reported[0] != "bootstrap: './targets/app' has a non-boolean wait: 'maybe' (use true or false)" {
		t.Errorf("entry 1: ok=%v reported=%v", ok, reported)
	}
	if _, ok := parser.Parse("d.dev", items[2]); ok || !strings.HasSuffix(reported[len(reported)-1], "valueFiles: file not found: "+p.Clusters+"/d.dev/./missing.yaml") {
		t.Errorf("entry 2: ok=%v reported=%v", ok, reported)
	}
	if _, ok := parser.Parse("d.dev", items[3]); ok || reported[len(reported)-1] != `bootstrap: entry must be a single-key map, got 2 keys: {"a":1,"b":2}` {
		t.Errorf("entry 3: ok=%v reported=%v", ok, reported)
	}

	// A silent parser (the audit) fails the same entries without a report.
	silent := &Parser{Paths: p}
	if _, ok := silent.Parse("d.dev", items[1]); ok {
		t.Error("silent parser accepted a non-boolean wait")
	}
	if e, ok := silent.Parse("d.dev", items[0]); !ok || e.Name != "web" {
		t.Errorf("silent parser: ok=%v e=%+v", ok, e)
	}
}

// A merge failure is reported with the bash message and the resolved
// file list. The file is on the allow-list, so the check before the merge
// passes and the merge hook fails (a file that does not parse is refused
// before the merge: TestParseRefusesAFormInAValueFilesFileBeforeTheMerge).
// The bats twin is the last part of "bootstrap::_parse_entry refuses a
// valueFiles file with a form that lo does not stack".
func TestParseMergeFailureMessage(t *testing.T) {
	p := testPaths(t)
	chart := filepath.Join(p.Clusters, "d.dev", "targets", "app")
	testutil.WriteFile(t, filepath.Join(chart, "chart.yaml"), "name: app\n")
	testutil.WriteFile(t, filepath.Join(p.Clusters, "d.dev", "bad.yaml"), "a: 1\n")
	item := Item{Raw: `{"./targets/app":{"valueFiles":["./bad.yaml"]}}`, Node: parseDoc(t, "./targets/app: {valueFiles: [./bad.yaml]}\n")}
	var got string
	parser := &Parser{
		Paths:           p,
		Report:          func(format string, a ...any) { got = fmt.Sprintf(format, a...) },
		MergeValueFiles: func([]string, *yaml.Node) error { return os.ErrInvalid },
	}
	if _, ok := parser.Parse("d.dev", item); ok {
		t.Fatal("merge failure must fail the entry")
	}
	want := "bootstrap: './targets/app' valueFiles: failed to merge (" + p.Clusters + "/d.dev/./bad.yaml)"
	if got != want {
		t.Errorf("report = %q, want %q", got, want)
	}
}

// A valueFiles file with a form that is not on the allow-list
// (yqsem.CheckFile), also a file that does not parse, fails the entry
// before the merge, with the text of the render. The failed entry keeps
// its dir and its valueFiles: lo audit reads them. The bats twin is
// "bootstrap::_parse_entry refuses a valueFiles file with a form that lo
// does not stack" in tests/unit/bootstrap_test.bats.
func TestParseRefusesAFormInAValueFilesFileBeforeTheMerge(t *testing.T) {
	p := testPaths(t)
	chart := filepath.Join(p.Clusters, "d.dev", "targets", "app")
	testutil.WriteFile(t, filepath.Join(chart, "chart.yaml"), "name: app\n")
	for _, tc := range []struct{ name, file, want string }{
		{"a tag", "a: ! 12\n", "a YAML tag"},
		{"a core tag", "a: !!str 12\n", "a YAML tag"},
		{"a tag on a key", "!!int 1: a\n", "a YAML tag"},
		{"a key twice", "a: 1\na: 2\n", "YAML that lo cannot read"},
		{"an alias as a key", "a: &k b\n*k : 1\n", "a YAML anchor or alias"},
		{"an anchor and a merge key", "x: &x {a: 1}\nz:\n  <<: *x\n", "a YAML anchor or alias"},
		{"an anchor name with a dot", "a: &a.b 1\n", "YAML that lo cannot read"},
		{"a quoted merge key", "\"<<\": {a: 1}\n", "a merge key (<<)"},
		{"a list key", "[a]: 1\n", "a mapping key that is not a scalar"},
		{"an explicit key", "? a\n: 1\n", "YAML that lo cannot read"},
		{"a tab in the indentation", "a:\n\tb: 1\n", "YAML that lo cannot read"},
		{"a line separator", "a: 1\xe2\x80\xa8b: 2\n", "YAML that lo cannot read"},
		{"a plain int key", "1: a\n", "a plain mapping key that YAML can read as a number, a bool, a null or a date"},
		{"a second document", "a: 1\n---\n", "more than one YAML document"},
		{"a file that does not parse", "a: [\n", "YAML that lo cannot read"},
		{"a list", "- a\n", "a document that is not a mapping"},
		{"a byte order mark in a flow mapping", "{\n\xef\xbb\xbfa: 1}\n", "a byte order mark (U+FEFF)"},
		{"a directive", "%YAML 1.1\n---\na: 1\n", "a YAML directive (a line that starts with %)"},
		{"a flow key that ends with a colon", "k: {a:}\n", "YAML that lo cannot read"},
		{"an escape that lo does not stack", "k: \"\\/\"\n", "YAML that lo cannot read"},
		{"a plain .inf", "a: .inf\n", "a plain .nan or .inf value"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			testutil.WriteFile(t, filepath.Join(p.Clusters, "d.dev", "vf.yaml"), "x: 1\n")
			testutil.WriteFile(t, filepath.Join(p.Clusters, "d.dev", "bad.yaml"), tc.file)
			item := Item{Raw: `{"./targets/app":{"valueFiles":["./vf.yaml","./bad.yaml"]}}`,
				Node: parseDoc(t, "./targets/app: {valueFiles: [./vf.yaml, ./bad.yaml]}\n")}
			var got string
			merged := false
			parser := &Parser{
				Paths:           p,
				Report:          func(format string, a ...any) { got = fmt.Sprintf(format, a...) },
				MergeValueFiles: func([]string, *yaml.Node) error { merged = true; return nil },
			}
			e, ok := parser.Parse("d.dev", item)
			if ok || merged {
				t.Fatalf("ok=%v merged=%v, want a refusal before the merge", ok, merged)
			}
			bad := p.Clusters + "/d.dev/./bad.yaml"
			want := "bootstrap: './targets/app' valueFiles: " + bad + " holds " + tc.want + ", which lo does not stack"
			if got != want {
				t.Errorf("report = %q, want %q", got, want)
			}
			if e == nil || e.Dir != p.Clusters+"/d.dev/./targets/app" || len(e.ValueFiles) != 2 || e.ValueFiles[1] != bad {
				t.Errorf("the failed entry = %+v, want its dir and its two valueFiles", e)
			}
		})
	}
	// Files on the allow-list go to the merge.
	testutil.WriteFile(t, filepath.Join(p.Clusters, "d.dev", "ok.yaml"), "x: {a: 1}\n\"1\": one\n")
	testutil.WriteFile(t, filepath.Join(p.Clusters, "d.dev", "ok2.yaml"), "z: [1, {b: c}]\n")
	item := Item{Raw: `{"./targets/app":{"valueFiles":["./ok.yaml","./ok2.yaml"]}}`,
		Node: parseDoc(t, "./targets/app: {valueFiles: [./ok.yaml, ./ok2.yaml]}\n")}
	var files []string
	parser := &Parser{Paths: p, MergeValueFiles: func(f []string, _ *yaml.Node) error { files = f; return nil }}
	if _, ok := parser.Parse("d.dev", item); !ok || len(files) != 2 {
		t.Errorf("ok=%v, merged files %v: want the merge of both files", ok, files)
	}
}
