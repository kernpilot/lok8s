package lint

import (
	"bytes"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/config"
	"github.com/kernpilot/lok8s/internal/testutil"
	"github.com/kernpilot/lok8s/internal/yqsem"
)

// newLinter builds a Linter over a synthetic project root with capture
// buffers for both streams.
func newLinter(t *testing.T) (*Linter, string, *bytes.Buffer, *bytes.Buffer) {
	t.Helper()
	base := t.TempDir()
	if err := os.MkdirAll(filepath.Join(base, "clusters"), 0o755); err != nil {
		t.Fatal(err)
	}
	out := &bytes.Buffer{}
	errOut := &bytes.Buffer{}
	l := &Linter{
		Paths: &config.Paths{
			Base:     base,
			Bin:      filepath.Join(base, ".bin"),
			Lok8s:    filepath.Join(base, ".lok8s"),
			Clusters: filepath.Join(base, "clusters"),
		},
		Out:    out,
		ErrOut: errOut,
	}
	return l, base, out, errOut
}

func TestSchemaMissingFields(t *testing.T) {
	t.Parallel()
	l, base, _, errOut := newLinter(t)
	dir := filepath.Join(base, "clusters", "a.dev")
	testutil.WriteFile(t, filepath.Join(dir, "cluster.lok8s.yaml"), "spec: {}\n")

	if got := l.schema(dir, filepath.Join(dir, "cluster.lok8s.yaml")); got != 3 {
		t.Fatalf("schema errors = %d, want 3", got)
	}
	for _, want := range []string{
		"  Missing required field: kind",
		"  Missing required field: apiVersion",
		"  Missing required field: metadata.name",
		"  Missing spec.kind (cluster runtime type)",
	} {
		if !strings.Contains(errOut.String(), want) {
			t.Errorf("stderr missing %q; got:\n%s", want, errOut.String())
		}
	}
}

// An own spec.kind: null next to a merge key in spec gives the warning (the
// file has no kind, so there is no fallback): an own key wins over a merge
// key, in the schema (yqsem.LookupMerged) and in the bash twin, which reads
// with the merge rule of the YAML spec (--yaml-fix-merge-anchor-to-spec).
// Bash twin: "lint::schema reads an own spec.kind next to a merge key, and
// yq prints no warning".
func TestSchemaOwnSpecKindNextToAMergeKey(t *testing.T) {
	t.Parallel()
	l, base, _, errOut := newLinter(t)
	dir := filepath.Join(base, "clusters", "mergekind.dev")
	spec := filepath.Join(dir, "cluster.lok8s.yaml")
	testutil.WriteFile(t, spec, "apiVersion: lok8s.dev/v1\nmetadata:\n  name: mergekind\nspec:\n  kind: null\n  <<: {kind: kind}\n")
	if got := l.schema(dir, spec); got != 1 {
		t.Fatalf("schema errors = %d, want 1 (no kind)", got)
	}
	if want := "  Missing spec.kind (cluster runtime type)"; !strings.Contains(errOut.String(), want) {
		t.Errorf("stderr missing %q; got:\n%s", want, errOut.String())
	}
}

// lint::schema reads each field through merge keys as yq does with the merge
// rule of the YAML spec: a field that only a merge key holds (in spec or in
// the root mapping) is there, and gives no error or warning. Bats twin:
// "lint::schema reads its fields through a merge key"
// (tests/unit/lint_test.bats).
func TestSchemaReadsFieldsThroughAMergeKey(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct {
		src  string
		errs int
		warn bool
	}{
		{"apiVersion: lok8s.dev/v1\nmetadata:\n  name: m\nspec:\n  <<: {kind: kind}\n", 1, false},
		{"apiVersion: lok8s.dev/v1\nmetadata:\n  name: m\nspec:\n  <<: [{x: 1}, {kind: kind}]\n", 1, false},
		{"<<: {kind: Lo, apiVersion: lok8s.dev/v1, metadata: {name: m}}\nspec: {}\n", 0, false},
		{"<<: {kind: Lo, apiVersion: x}\napiVersion: lok8s.dev/v1\nmetadata:\n  <<: {name: m}\n", 0, false},
	} {
		l, base, _, errOut := newLinter(t)
		dir := filepath.Join(base, "clusters", "m.dev")
		spec := filepath.Join(dir, "cluster.lok8s.yaml")
		testutil.WriteFile(t, spec, tc.src)
		if got := l.schema(dir, spec); got != tc.errs {
			t.Fatalf("%q: schema errors = %d, want %d; stderr:\n%s", tc.src, got, tc.errs, errOut.String())
		}
		warned := strings.Contains(errOut.String(), "  Missing spec.kind (cluster runtime type)")
		if warned != tc.warn {
			t.Errorf("%q: the warning = %v, want %v; stderr:\n%s", tc.src, warned, tc.warn, errOut.String())
		}
	}
}

// mergeChain is a spec part with a doubling chain of merge keys: the map
// a<n> merges a<n-1> twice, so a path read of a key in a map that merges
// a<n> costs 2^(n+1) map reads. n = 13 is 16384 reads, more than
// lodriver.MaxMergeReads.
func mergeChain(n int) string {
	var b strings.Builder
	b.WriteString("a0: &a0 {x: 1}\n")
	for i := 1; i <= n; i++ {
		fmt.Fprintf(&b, "a%d: &a%d {<<: [*a%d, *a%d]}\n", i, i, i-1, i-1)
	}
	return b.String()
}

// The merge keys of a map that a read of schema goes through (the root,
// metadata, and spec of a cluster spec) are checked first (mergeProblem):
// a cycle, or more than lodriver.MaxMergeReads map reads, is one error
// line, and schema checks no field. A cycle that no read goes through
// (spec.kubernetes) is not an error of schema. A merge list counts as yq
// reads it: from its last item, up to the first item that is not a map, so
// `[*m, 5]` reads no map and `[5, *m]` reads m. An alias of metadata or
// spec counts as the map that it names. Bats twin: "lint::schema refuses
// the merge keys on its path that yq cannot read".
func TestSchemaRefusesTheMergeKeysOnItsPath(t *testing.T) {
	t.Parallel()
	const head = "kind: Lo\napiVersion: lok8s.dev/v1\n"
	cycle := "the merge keys (<<) in %s form a cycle, so lo lint does not check %s. Remove the cycle."
	reads := "the merge keys (<<) in %s need more than 10000 map reads, so lo lint does not check %s. Merge fewer maps."
	for _, tc := range []struct {
		name, file, src, want, fields string
	}{
		{"spec", "cluster", "apiVersion: lok8s.dev/v1\nmetadata:\n  name: m\nspec: &s\n  <<: *s\n", cycle, "kind, apiVersion, metadata.name and spec.kind"},
		{"metadata", "cluster", head + "metadata: &m\n  <<: *m\n  name: m\nspec: {}\n", cycle, "kind, apiVersion, metadata.name and spec.kind"},
		{"an alias of metadata to a map with a cycle", "cluster", head + "x: &x {<<: *x, name: m}\nmetadata: *x\nspec: {}\n", cycle, "kind, apiVersion, metadata.name and spec.kind"},
		{"a list that yq reads up to a scalar", "cluster", head + "metadata: &m\n  <<: [*m, 5]\n  name: m\nspec: {}\n", "", ""},
		{"a list that ends with the cycle", "cluster", head + "metadata: &m\n  <<: [5, *m]\n  name: m\nspec: {}\n", cycle, "kind, apiVersion, metadata.name and spec.kind"},
		{"metadata of a deploy spec", "deploy", head + "metadata: &m\n  <<: *m\n  name: m\n", cycle, "kind, apiVersion and metadata.name"},
		{"a chain in spec", "cluster", head + "metadata: {name: m}\n" + mergeChain(13) + "spec:\n  <<: *a13\n", reads, "kind, apiVersion, metadata.name and spec.kind"},
		{"a shorter chain", "cluster", head + "metadata: {name: m}\n" + mergeChain(12) + "spec:\n  <<: *a12\n", "", ""},
		{"a chain of 25 maps behind an alias of spec", "cluster", head + "metadata: {name: m}\n" + mergeChain(25) + "spec: *a25\n", reads, "kind, apiVersion, metadata.name and spec.kind"},
		{"a cycle in spec.kubernetes", "cluster", head + "metadata: {name: m}\nspec:\n  kubernetes: &k\n    <<: *k\n", "", ""},
		{"spec of a deploy spec", "deploy", head + "metadata: {name: m}\nspec: &s\n  <<: *s\n", "", ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			l, base, _, errOut := newLinter(t)
			dir := filepath.Join(base, "clusters", "m.dev")
			spec := filepath.Join(dir, tc.file+".lok8s.yaml")
			testutil.WriteFile(t, spec, tc.src)
			wantErrs, wantOut := 0, ""
			if tc.want != "" {
				wantErrs, wantOut = 1, "[error]   "+fmt.Sprintf(tc.want, spec, tc.fields)+"\n"
			}
			if got := l.schema(dir, spec); got != wantErrs || errOut.String() != wantOut {
				t.Errorf("schema = %d, stderr %q; want %d, %q", got, errOut.String(), wantErrs, wantOut)
			}
		})
	}
}

// clusterref checks the merge keys of the maps that its reads go through
// (the root, spec, spec.clusterRef) first, as schema does, also of a map
// that an alias names. Bats twin:
// "lint::clusterref refuses the merge keys on its path that yq cannot
// read".
func TestClusterRefRefusesTheMergeKeysOnItsPath(t *testing.T) {
	t.Parallel()
	cycle := "the merge keys (<<) in %s form a cycle, so lo lint does not check spec.clusterRef. Remove the cycle."
	reads := "the merge keys (<<) in %s need more than 10000 map reads, so lo lint does not check spec.clusterRef. Merge fewer maps."
	for _, tc := range []struct{ name, src, want string }{
		{"spec", "spec: &s\n  <<: *s\n  clusterRef: {domain: r.dev}\n", cycle},
		{"clusterRef", "spec:\n  clusterRef: &c\n    <<: *c\n    domain: r.dev\n", cycle},
		{"an alias of spec to a map with a cycle", "s: &s {<<: *s, clusterRef: {domain: r.dev}}\nspec: *s\n", cycle},
		{"an alias of clusterRef to a map with a cycle", "c: &c {<<: *c, domain: r.dev}\nspec: {clusterRef: *c}\n", cycle},
		{"a chain in clusterRef", mergeChain(13) + "spec:\n  clusterRef:\n    <<: *a13\n    domain: r.dev\n", reads},
		{"a cycle off the path", "x: &x\n  <<: *x\nspec:\n  clusterRef: {domain: r.dev}\n", ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			l, base, _, errOut := newLinter(t)
			testutil.WriteFile(t, filepath.Join(base, "clusters", "r.dev", "cluster.lok8s.yaml"), "kind: Lo\n")
			dir := filepath.Join(base, "clusters", "a.dev")
			spec := filepath.Join(dir, "deploy.lok8s.yaml")
			testutil.WriteFile(t, spec, "apiVersion: cluster.lok8s.dev/v1beta1\nkind: Deploy\nmetadata:\n  name: a\n"+tc.src)
			wantErrs, wantOut := 0, ""
			if text := tc.want; text != "" {
				if strings.Contains(text, "%s") {
					text = fmt.Sprintf(text, spec)
				}
				wantErrs, wantOut = 1, "[error]   "+text+"\n"
			}
			if got := l.clusterref(dir, spec); got != wantErrs || errOut.String() != wantOut {
				t.Errorf("clusterref = %d, stderr %q; want %d, %q", got, errOut.String(), wantErrs, wantOut)
			}
		})
	}
}

// A map on the path of schema (the document, metadata, and spec of a
// cluster spec) that is a list or a scalar, not null, is one error line
// (mergeProblem), and schema checks no field: yq cannot index a list, and
// a scalar holds no field. An alias counts as the node that it names. A
// null map is a missing one, and schema does not read spec of a deploy
// spec. Bats twin: "lint::schema and lint::clusterref refuse a map on
// their path that is a list or a scalar".
func TestSchemaRefusesAHopThatIsNotAMap(t *testing.T) {
	t.Parallel()
	const head = "kind: Lo\napiVersion: lok8s.dev/v1\n"
	const all = "not a map, so lo lint does not check kind, apiVersion, metadata.name and spec.kind."
	const off = "y: &y {k: 1}\nz: {<<: *y}\n"
	for _, tc := range []struct{ name, file, src, want string }{
		{"a list document", "cluster", "- kind: Lo\n", "the document in %s is a list, " + all + " Write the document as a YAML map."},
		{"a scalar document", "cluster", "x\n", "the document in %s is a scalar, " + all + " Write the document as a YAML map."},
		{"a list metadata", "cluster", head + "metadata: [a]\nspec: {}\n", "metadata in %s is a list, " + all + " Write metadata as a YAML map."},
		{"a list spec", "cluster", head + "metadata: {name: s}\nspec: [a]\n", "spec in %s is a list, " + all + " Write spec as a YAML map."},
		{"a text spec", "cluster", head + "metadata: {name: s}\nspec: x\n", "spec in %s is a scalar, " + all + " Write spec as a YAML map."},
		{"a number spec", "cluster", head + "metadata: {name: s}\nspec: 5\n", "spec in %s is a scalar, " + all + " Write spec as a YAML map."},
		{"an alias of a list", "cluster", head + "l: &l [a]\nmetadata: {name: s}\nspec: *l\n", "spec in %s is a list, " + all + " Write spec as a YAML map."},
		{"a null spec", "cluster", head + "metadata: {name: s}\nspec: ~\n", ""},
		{"spec of a deploy spec", "deploy", head + "metadata: {name: s}\nspec: [a]\n", ""},
		{"a list document of a deploy spec", "deploy", "- kind: Deploy\n", "the document in %s is a list, not a map, so lo lint does not check kind, apiVersion and metadata.name. Write the document as a YAML map."},
		{"a list metadata in an earlier entry of a key written twice", "cluster", head + "a: &m [x]\na: 1\nmetadata: *m\nspec: {}\n", "metadata in %s is a list, " + all + " Write metadata as a YAML map."},
		{"a text spec in an earlier entry of a key written twice", "cluster", head + "a: &s x\na: 1\nmetadata: {name: s}\nspec: *s\n", "spec in %s is a scalar, " + all + " Write spec as a YAML map."},
		{"a map spec in an earlier entry of a key written twice", "cluster", head + "a: &s {kind: Lo}\na: 1\nmetadata: {name: s}\nspec: *s\n", ""},
		{"a null spec in an earlier entry of a key written twice", "cluster", head + "a: &s ~\na: 1\nmetadata: {name: s}\nspec: *s\n", ""},
		{"a list metadata in an earlier entry, a merge key off the path", "cluster", head + off + "a: &m [x]\na: 1\nmetadata: *m\nspec: {}\n", "metadata in %s is a list, " + all + " Write metadata as a YAML map."},
		{"a text spec in an earlier entry, a merge key off the path", "cluster", head + off + "a: &s x\na: 1\nmetadata: {name: s}\nspec: *s\n", "spec in %s is a scalar, " + all + " Write spec as a YAML map."},
		{"a map spec in an earlier entry, a merge key off the path", "cluster", head + off + "a: &s {kind: Lo}\na: 1\nmetadata: {name: s}\nspec: *s\n", ""},
		{"a map metadata in an earlier entry under a reused anchor name", "cluster", head + "x: &m [x]\na: &m {name: s}\na: 1\nmetadata: *m\nspec: {kind: Lo}\n", ""},
		{"a list metadata in an earlier entry under a reused anchor name", "cluster", head + "x: &m {name: s}\na: &m [x]\na: 1\nmetadata: *m\nspec: {}\n", "metadata in %s is a list, " + all + " Write metadata as a YAML map."},
		{"a map metadata under a reused anchor name, a merge key off the path", "cluster", head + off + "x: &m [x]\na: &m {name: s}\na: 1\nmetadata: *m\nspec: {kind: Lo}\n", ""},
		{"a list metadata under a reused anchor name, a merge key off the path", "cluster", head + off + "x: &m {name: s}\na: &m [x]\na: 1\nmetadata: *m\nspec: {}\n", "metadata in %s is a list, " + all + " Write metadata as a YAML map."},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			l, base, _, errOut := newLinter(t)
			dir := filepath.Join(base, "clusters", "s.dev")
			spec := filepath.Join(dir, tc.file+".lok8s.yaml")
			testutil.WriteFile(t, spec, tc.src)
			wantErrs, wantOut := 0, ""
			if tc.want != "" {
				wantErrs, wantOut = 1, "[error]   "+fmt.Sprintf(tc.want, spec)+"\n"
			}
			if got := l.schema(dir, spec); got != wantErrs || errOut.String() != wantOut {
				t.Errorf("schema = %d, stderr %q; want %d, %q", got, errOut.String(), wantErrs, wantOut)
			}
		})
	}
}

// A map on the path of clusterref (the document, spec, spec.clusterRef)
// that is a list or a scalar, not null, is one error line, as in schema,
// also with a merge key off the path. A null clusterRef is a missing one.
// Bats twin: "lint::schema and lint::clusterref refuse a map on their path
// that is a list or a scalar".
func TestClusterRefRefusesAHopThatIsNotAMap(t *testing.T) {
	t.Parallel()
	const ref = "not a map, so lo lint does not check spec.clusterRef."
	const off = "y: &y {k: 1}\nz: {<<: *y}\n"
	for _, tc := range []struct{ name, src, want string }{
		{"a text clusterRef", "spec: {clusterRef: x}\n", "spec.clusterRef in %s is a scalar, " + ref + " Write spec.clusterRef as a YAML map."},
		{"a list clusterRef", "spec: {clusterRef: [a]}\n", "spec.clusterRef in %s is a list, " + ref + " Write spec.clusterRef as a YAML map."},
		{"a list spec", "x: &x {a: 1}\ny: {<<: *x}\nspec: [a]\n", "spec in %s is a list, " + ref + " Write spec as a YAML map."},
		{"a text spec", "spec: x\n", "spec in %s is a scalar, " + ref + " Write spec as a YAML map."},
		{"a null clusterRef", "spec: {clusterRef: ~}\n", "Missing required field: spec.clusterRef"},
		{"a list clusterRef in an earlier entry of a key written twice", "a: &r [x]\na: 1\nspec: {clusterRef: *r}\n", "spec.clusterRef in %s is a list, " + ref + " Write spec.clusterRef as a YAML map."},
		{"a list clusterRef in an earlier entry, a merge key off the path", off + "a: &r [x]\na: 1\nspec: {clusterRef: *r}\n", "spec.clusterRef in %s is a list, " + ref + " Write spec.clusterRef as a YAML map."},
		{"a list clusterRef in a spec in an earlier entry, a merge key off the path", off + "a: &s {clusterRef: [x]}\na: 1\nspec: *s\n", "spec.clusterRef in %s is a list, " + ref + " Write spec.clusterRef as a YAML map."},
		{"a map clusterRef in an earlier entry under a reused anchor name", "x: &r [x]\na: &r {domain: nope.dev}\na: 1\nspec: {clusterRef: *r}\n", "clusterRef.domain 'nope.dev' not found in .lok8s/"},
		{"a list clusterRef in an earlier entry under a reused anchor name", "x: &r {domain: nope.dev}\na: &r [x]\na: 1\nspec: {clusterRef: *r}\n", "spec.clusterRef in %s is a list, " + ref + " Write spec.clusterRef as a YAML map."},
		{"a map clusterRef under a reused anchor name, a merge key off the path", off + "x: &r [x]\na: &r {domain: nope.dev}\na: 1\nspec: {clusterRef: *r}\n", "clusterRef.domain 'nope.dev' not found in .lok8s/"},
		{"a list clusterRef under a reused anchor name, a merge key off the path", off + "x: &r {domain: nope.dev}\na: &r [x]\na: 1\nspec: {clusterRef: *r}\n", "spec.clusterRef in %s is a list, " + ref + " Write spec.clusterRef as a YAML map."},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			l, base, _, errOut := newLinter(t)
			dir := filepath.Join(base, "clusters", "a.dev")
			spec := filepath.Join(dir, "deploy.lok8s.yaml")
			testutil.WriteFile(t, spec, "apiVersion: cluster.lok8s.dev/v1beta1\nkind: Deploy\nmetadata:\n  name: a\n"+tc.src)
			text := tc.want
			if strings.Contains(text, "%s") {
				text = fmt.Sprintf(text, spec)
			}
			if got := l.clusterref(dir, spec); got != 1 || errOut.String() != "[error]   "+text+"\n" {
				t.Errorf("clusterref = %d, stderr %q; want 1, %q", got, errOut.String(), "[error]   "+text+"\n")
			}
		})
	}
}

// A deploy spec whose document is a list is one error of clusterref too, so
// lint prints two lines for it (the other one is of schema). Bats twin: the
// row "- kind: Deploy" of "lint::schema and lint::clusterref refuse a map on
// their path that is a list or a scalar".
func TestClusterRefRefusesAListDocument(t *testing.T) {
	t.Parallel()
	l, base, _, errOut := newLinter(t)
	dir := filepath.Join(base, "clusters", "a.dev")
	spec := filepath.Join(dir, "deploy.lok8s.yaml")
	testutil.WriteFile(t, spec, "- kind: Deploy\n")
	want := "[error]   the document in " + spec + " is a list, not a map, so lo lint does not check spec.clusterRef. Write the document as a YAML map.\n"
	if got := l.clusterref(dir, spec); got != 1 || errOut.String() != want {
		t.Errorf("clusterref = %d, stderr %q; want 1, %q", got, errOut.String(), want)
	}
}

func TestApexSubdomainViolation(t *testing.T) {
	t.Parallel()
	l, base, _, errOut := newLinter(t)
	testutil.WriteFile(t, filepath.Join(base, "clusters", "apex.dev", "cluster.lok8s.yaml"), "kind: Lo\n")
	testutil.WriteFile(t, filepath.Join(base, "clusters", "sub.apex.dev", "cluster.lok8s.yaml"), "kind: Lo\n")

	if l.apex() {
		t.Fatal("apex() = ok, want violation")
	}
	want := "cluster 'sub.apex.dev' is a subdomain of cluster 'apex.dev'"
	if !strings.Contains(errOut.String(), want) {
		t.Errorf("stderr missing %q; got:\n%s", want, errOut.String())
	}
}

func TestLabelsQueryMultiDocQuirk(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()

	// Single unlabelled doc → "0" → warns.
	single := filepath.Join(dir, "single.yaml")
	testutil.WriteFile(t, single, "metadata:\n  name: x\n")
	if got := labelsQuery(single); got != "0" {
		t.Fatalf("labelsQuery(single) = %q, want \"0\"", got)
	}

	// Multi-doc whose FIRST doc carries the label: bash captures "1\n0"
	// (yq prints 1, then errors on doc2, then `|| echo 0`) — NOT "0", so no
	// warning. The quirk is the contract.
	multi := filepath.Join(dir, "multi.yaml")
	testutil.WriteFile(t, multi, "metadata:\n  labels:\n    lok8s.dev/name: x\n---\nkind: Foo\n")
	if got := labelsQuery(multi); got != "1\n0" {
		t.Fatalf("labelsQuery(multi) = %q, want \"1\\n0\"", got)
	}

	// Labelled single doc → "1".
	labelled := filepath.Join(dir, "labelled.yaml")
	testutil.WriteFile(t, labelled, "metadata:\n  labels:\n    lok8s.dev/name: x\n")
	if got := labelsQuery(labelled); got != "1" {
		t.Fatalf("labelsQuery(labelled) = %q, want \"1\"", got)
	}
}

// TestKubernetesVersion: `lo lint` reports the spec.kubernetes.version that
// `lo provision` refuses (lodriver.NodeVersion), on a Lo cluster spec only.
// An unset version is clean: kind uses its default node image.
func TestKubernetesVersion(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct {
		name, spec, wantErr string
	}{
		{name: "lo, no version", spec: "kind: Lo\nspec: {}\n"},
		{name: "lo, literal null", spec: "kind: Lo\nspec:\n  kubernetes:\n    version: \"null\"\n"},
		{name: "lo, valid", spec: "kind: Lo\nspec:\n  kubernetes:\n    version: v1.35.0\n"},
		// The version is only the tag of kindest/node: a custom tag is valid.
		{name: "lo, custom tag", spec: "kind: Lo\nspec:\n  kubernetes:\n    version: latest\n"},
		{name: "lo, not an image tag", spec: "kind: Lo\nspec:\n  kubernetes:\n    version: kindest/node:v1.31.4\n",
			wantErr: "  spec.kubernetes.version 'kindest/node:v1.31.4' is not a valid image tag. Set a kindest/node image tag, for example v1.31.4. To use the default node image of kind, remove the key."},
		{name: "lo, map", spec: "kind: Lo\nspec:\n  kubernetes:\n    version: {minor: 31}\n",
			wantErr: "  spec.kubernetes.version cannot be read: the value is a map, not a single value. Write spec.kubernetes.version as a single value."},
		// A merge key is resolved: lint reports the merged value.
		{name: "lo, merged value", spec: "x: &v {version: kindest/node:v1.31.4}\nkind: Lo\nspec:\n  kubernetes:\n    <<: *v\n",
			wantErr: "  spec.kubernetes.version 'kindest/node:v1.31.4' is not a valid image tag. "},
		{name: "lo, kubernetes is a list", spec: "kind: Lo\nspec:\n  kubernetes: []\n",
			wantErr: "  spec.kubernetes.version cannot be read: spec.kubernetes is a list, not a map. Write spec.kubernetes as a YAML map."},
		// Other drivers name the version in their own way (KubeOne: 1.31.0).
		{name: "kubeone, a map", spec: "kind: KubeOne\nspec:\n  kubernetes:\n    version: {minor: 31}\n"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			l, base, _, errOut := newLinter(t)
			dir := filepath.Join(base, "clusters", "a.dev")
			spec := filepath.Join(dir, "cluster.lok8s.yaml")
			testutil.WriteFile(t, spec, tc.spec)

			got := l.kubernetesVersion(dir, spec)
			if tc.wantErr == "" {
				if got != 0 || errOut.Len() != 0 {
					t.Fatalf("kubernetesVersion = %d, want 0 and no output; stderr:\n%s", got, errOut.String())
				}
				return
			}
			if got != 1 || !strings.Contains(errOut.String(), tc.wantErr) {
				t.Fatalf("kubernetesVersion = %d, want 1 and %q; stderr:\n%s", got, tc.wantErr, errOut.String())
			}
		})
	}
}

// TestRunReportsMalformedKubernetesVersion: the check is wired into the
// per-domain run and decides its verdict.
func TestRunReportsMalformedKubernetesVersion(t *testing.T) {
	t.Parallel()
	l, base, out, errOut := newLinter(t)
	testutil.WriteFile(t, filepath.Join(base, "clusters", "a.dev", "cluster.lok8s.yaml"),
		"apiVersion: cluster.lok8s.dev/v1beta1\nkind: Lo\nmetadata:\n  name: a\nspec:\n  kubernetes:\n    version: kindest/node:v1.31.4\n  bootstrap: []\n")
	if err := l.Run("a.dev"); err == nil {
		t.Fatalf("lint passed a malformed version; stdout:\n%s", out.String())
	}
	if !strings.Contains(errOut.String(), "spec.kubernetes.version 'kindest/node:v1.31.4' is not a valid image tag.") {
		t.Fatalf("the version problem is not reported; stderr:\n%s", errOut.String())
	}
	if strings.Contains(out.String(), "  OK") {
		t.Fatalf("a failing domain printed OK:\n%s", out.String())
	}
}

// TestRunReportsAMalformedKind: a kind that is not a bare driver name is one
// validation error with the line of the bash twin (lint::all), and the rules
// of the driver do not run on it: the bad spec.kubernetes.version gives no
// line. Before, lint passed such a spec, and lo provision refused it.
func TestRunReportsAMalformedKind(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct{ name, before string }{
		{"a text that is not a bare name", "kind: Lo-x\n"},
		{"a list", "kind: [Lo]\n"},
		{"a merge key at the top", "base: &b {x: 1}\n<<: *b\nkind: Lo\n"},
		{"an alias key at the top", "base: &b x\n*b : 1\nkind: Lo\n"},
		{"a custom tag", "kind: !x Lo\n"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			l, base, out, errOut := newLinter(t)
			spec := filepath.Join(base, "clusters", "a.dev", "cluster.lok8s.yaml")
			testutil.WriteFile(t, spec, tc.before+"apiVersion: cluster.lok8s.dev/v1beta1\nmetadata:\n  name: a\nspec:\n  kubernetes:\n    version: kindest/node:v1.31.4\n  bootstrap: []\n")
			if err := l.Run("a.dev"); err == nil {
				t.Fatalf("lint passed a malformed kind; stdout:\n%s", out.String())
			}
			want := "[error]   the kind of " + spec + " is not a bare driver name, so lo lint does not check spec.kubernetes.version, spec.network.dnsSearch and spec.bootstrap. Write kind once, not as an alias, and give it a driver name with no tag, for example kind: Lo. If the top mapping has a merge key (<<) or a key that is an alias (*name), remove it. Then run lo lint again.\n"
			if got := errOut.String(); !strings.Contains(got, want) || strings.Count(got, "is not a bare driver name") != 1 {
				t.Errorf("stderr:\n%s\nwant the line once:\n%s", got, want)
			}
			if got := errOut.String(); strings.Contains(got, "spec.kubernetes.version 'kindest") || !strings.Contains(got, "[error] 1 validation error(s)\n") {
				t.Errorf("stderr:\n%s\nwant one error and no line of the version rule", got)
			}
			if strings.Contains(out.String(), "  OK") {
				t.Errorf("a failing domain printed OK:\n%s", out.String())
			}
		})
	}
}

// TestRunGivesNoKindLineForADeploySpec: the kind of a deploy spec selects
// no driver, so kindMalformed does not read it, as bootstrap does not. A
// deploy spec with a kind that is not a bare driver name passes with no
// kind line. The bash twin is the lint::all row for a deploy spec in
// tests/unit/lint_test.bats.
func TestRunGivesNoKindLineForADeploySpec(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct{ name, before string }{
		{"a text that is not a bare name", "kind: Lo-x\n"},
		{"a custom tag", "kind: !x Deploy\n"},
		{"a merge key at the top", "base: &b {x: 1}\n<<: *b\nkind: Deploy\n"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			l, base, out, errOut := newLinter(t)
			testutil.WriteFile(t, filepath.Join(base, "clusters", "r.dev", "cluster.lok8s.yaml"),
				"apiVersion: cluster.lok8s.dev/v1beta1\nkind: Lo\nmetadata:\n  name: r\nspec:\n  bootstrap: []\n")
			testutil.WriteFile(t, filepath.Join(base, "clusters", "a.dev", "deploy.lok8s.yaml"),
				tc.before+"apiVersion: cluster.lok8s.dev/v1beta1\nmetadata:\n  name: a\nspec:\n  clusterRef:\n    domain: r.dev\n")
			if err := l.Run("a.dev"); err != nil {
				t.Fatalf("lint failed a deploy spec: %v\nstderr:\n%s", err, errOut.String())
			}
			if strings.Contains(errOut.String(), "is not a bare driver name") {
				t.Errorf("a kind line for a deploy spec; stderr:\n%s", errOut.String())
			}
			if !strings.Contains(out.String(), "  OK") {
				t.Errorf("no OK for a deploy spec that passes:\n%s", out.String())
			}
		})
	}
}

// clusterref reads spec.clusterRef and its domain through merge keys, as
// schema does: a clusterRef that only a merge key holds is there, and its
// domain is checked. Bats twin: "lint::clusterref reads spec.clusterRef
// through a merge key" (tests/unit/lint_test.bats).
func TestClusterRefThroughAMergeKey(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct{ spec, want string }{
		{"spec:\n  <<: {clusterRef: {domain: r.dev}}\n", ""},
		{"spec:\n  clusterRef:\n    <<: {domain: r.dev}\n", ""},
		{"spec:\n  <<: {clusterRef: {domain: nope.dev}}\n", "[error]   clusterRef.domain 'nope.dev' not found in .lok8s/\n"},
		{"spec:\n  clusterRef:\n    <<: {domain: nope.dev}\n", "[error]   clusterRef.domain 'nope.dev' not found in .lok8s/\n"},
	} {
		l, base, _, errOut := newLinter(t)
		testutil.WriteFile(t, filepath.Join(base, "clusters", "r.dev", "cluster.lok8s.yaml"), "kind: Lo\n")
		dir := filepath.Join(base, "clusters", "a.dev")
		spec := filepath.Join(dir, "deploy.lok8s.yaml")
		testutil.WriteFile(t, spec, "apiVersion: cluster.lok8s.dev/v1beta1\nkind: Deploy\nmetadata:\n  name: a\n"+tc.spec)
		wantErrs := 0
		if tc.want != "" {
			wantErrs = 1
		}
		if got := l.clusterref(dir, spec); got != wantErrs || errOut.String() != tc.want {
			t.Errorf("%q: clusterref = %d, stderr %q; want %d, %q", tc.spec, got, errOut.String(), wantErrs, tc.want)
		}
	}
}

// valueOr reads a value as yq's `//` does (bash: `yq -r '<path> // ""'`):
// a missing key, a null and a boolean false in each spelling give the
// default. A quoted "false", an empty string and any other scalar give
// their text. yaml.v3 and yq read `no` as a string.
func TestValueOrReadsABooleanFalseAsYqDoes(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct{ src, want string }{
		{"b: 1\n", "DEF"},
		{"a: ~\n", "DEF"},
		{"a: false\n", "DEF"},
		{"a: False\n", "DEF"},
		{"a: FALSE\n", "DEF"},
		{"a: !!bool false\n", "DEF"},
		{"a: \"false\"\n", "false"},
		{"a: \"\"\n", ""},
		{"a: no\n", "no"},
		{"a: true\n", "true"},
		{"a: 0\n", "0"},
		{"a: [false]\n", "<non-scalar>"},
	} {
		docs := parseDocs([]byte(tc.src))
		if len(docs) != 1 {
			t.Fatalf("%q: %d documents", tc.src, len(docs))
		}
		if got := valueOr(yqsem.Lookup(docs[0], "a"), "DEF"); got != tc.want {
			t.Errorf("%q: valueOr = %q, want %q", tc.src, got, tc.want)
		}
	}
}

// schema reads a boolean false as a missing field, as the bash twin does:
// it reads each field with `yq -r '<path> // ""'`. A quoted "false" is a
// value. spec.kind: false falls back to kind, as `.spec.kind // .kind //
// ""` does. Bats twin: "lint::schema and lint::clusterref read a boolean
// false as a missing field" (tests/unit/lint_test.bats).
func TestSchemaReadsABooleanFalseAsAMissingField(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct {
		src, want string
		errs      int
	}{
		{"kind: Lo\napiVersion: false\nmetadata: {name: false}\nspec: {}\n",
			"[error]   Missing required field: apiVersion\n[error]   Missing required field: metadata.name\n", 2},
		{"kind: FALSE\napiVersion: lok8s.dev/v1\nmetadata: {name: m}\nspec: {}\n",
			"[error]   Missing required field: kind\n[warn]   Missing spec.kind (cluster runtime type)\n", 1},
		{"apiVersion: lok8s.dev/v1\nmetadata: {name: m}\nspec: {kind: false}\n",
			"[error]   Missing required field: kind\n[warn]   Missing spec.kind (cluster runtime type)\n", 1},
		{"kind: Lo\napiVersion: lok8s.dev/v1\nmetadata: {name: m}\nspec: {kind: False}\n", "", 0},
		{"kind: Lo\napiVersion: \"false\"\nmetadata: {name: \"false\"}\nspec: {}\n", "", 0},
	} {
		l, base, _, errOut := newLinter(t)
		dir := filepath.Join(base, "clusters", "f.dev")
		spec := filepath.Join(dir, "cluster.lok8s.yaml")
		testutil.WriteFile(t, spec, tc.src)
		if got := l.schema(dir, spec); got != tc.errs || errOut.String() != tc.want {
			t.Errorf("%q: schema = %d, stderr %q; want %d, %q", tc.src, got, errOut.String(), tc.errs, tc.want)
		}
	}
}

// clusterref reads the domain of spec.clusterRef with `//` in the bash
// twin: a domain that is a boolean false is no domain, so lint does not
// look for it. A quoted "false" is a domain. spec.clusterRef: false is a
// scalar on the path of clusterref, so it is the error of mergeProblem, as
// for each scalar there. Bats twin: "lint::schema and lint::clusterref
// read a boolean false as a missing field" (tests/unit/lint_test.bats).
func TestClusterRefReadsABooleanFalseAsYqDoes(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct{ spec, want string }{
		{"spec:\n  clusterRef: false\n", "[error]   spec.clusterRef in %s is a scalar, not a map, so lo lint does not check spec.clusterRef. Write spec.clusterRef as a YAML map.\n"},
		{"spec:\n  clusterRef: {domain: False}\n", ""},
		{"spec:\n  clusterRef: {domain: \"false\"}\n", "[error]   clusterRef.domain 'false' not found in .lok8s/\n"},
	} {
		l, base, _, errOut := newLinter(t)
		dir := filepath.Join(base, "clusters", "a.dev")
		spec := filepath.Join(dir, "deploy.lok8s.yaml")
		testutil.WriteFile(t, spec, "apiVersion: cluster.lok8s.dev/v1beta1\nkind: Deploy\nmetadata:\n  name: a\n"+tc.spec)
		want := tc.want
		if strings.Contains(want, "%s") {
			want = fmt.Sprintf(want, spec)
		}
		wantErrs := 0
		if want != "" {
			wantErrs = 1
		}
		if got := l.clusterref(dir, spec); got != wantErrs || errOut.String() != want {
			t.Errorf("%q: clusterref = %d, stderr %q; want %d, %q", tc.spec, got, errOut.String(), wantErrs, want)
		}
	}
}

// TestRunRefusesASecondDocument: a spec file with more than one YAML
// document is one validation error, and no other check runs on it (they
// would read two different specs in the two implementations).
func TestRunRefusesASecondDocument(t *testing.T) {
	t.Parallel()
	l, base, out, errOut := newLinter(t)
	spec := filepath.Join(base, "clusters", "a.dev", "cluster.lok8s.yaml")
	testutil.WriteFile(t, spec, "apiVersion: cluster.lok8s.dev/v1beta1\nkind: Lo\nmetadata:\n  name: a\nspec:\n  bootstrap: []\n---\n")
	if err := l.Run("a.dev"); err == nil {
		t.Fatalf("lint passed a spec with two documents; stdout:\n%s", out.String())
	}
	want := "[error]   " + spec + " holds more than one YAML document. Remove line 7 (a '---' line after the spec).\n[error] 1 validation error(s)\n"
	if !strings.Contains(errOut.String(), want) {
		t.Fatalf("stderr:\n%s\nwant:\n%s", errOut.String(), want)
	}
	if strings.Contains(out.String(), "  OK") {
		t.Fatalf("a failing domain printed OK:\n%s", out.String())
	}
}

// A domain without its own store, in a project that keeps a store per
// domain, reports the refusal instead of checking the flat store (bash:
// check_unencrypted stops at secrets::path; its stderr is piped through
// `warn "  <line>"`). A plaintext in the flat store is not reported for it.
func TestSecretsReportsADomainWithoutAStore(t *testing.T) {
	l, base, _, errOut := newLinter(t)
	cl := filepath.Join(base, "clusters")
	testutil.WriteFile(t, filepath.Join(cl, "a.dev", "secrets", "Secret.app.default.K.enc"), "enc\n")
	testutil.WriteFile(t, filepath.Join(cl, "new.dev", "cluster.lok8s.yaml"), "kind: Lo\n")
	testutil.WriteFile(t, filepath.Join(base, ".secrets", "Secret.flat.default.K"), "flat\n")
	l.secrets(filepath.Join(cl, "new.dev"), "new.dev")
	want := "[warn]   [error] domain new.dev has no secrets store: " + cl + "/new.dev/secrets does not exist, and this project keeps a store per domain (" + cl + "/a.dev/secrets). lo does not fall back to " + base + "/.secrets.\n" +
		"[warn]   [error]   Create the empty directory " + cl + "/new.dev/secrets to generate new values for new.dev.\n"
	if errOut.String() != want {
		t.Errorf("stderr:\n got %q\nwant %q", errOut.String(), want)
	}
}
