package yqsem

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"gopkg.in/yaml.v3"

	"github.com/kernpilot/lok8s/internal/testutil"
)

// descentCases are documents with the nodes that yq's `...` visits in them:
// line:column of each node, in the order of yq. Each want is the output of
// the pinned yq for the same document (TestDescentMatchesYq).
var descentCases = []struct{ name, src, want string }{
	{"a mapping and a list", "a: 1\nb: [2, {c: 3}]\n", "1:1 1:1 1:4 2:1 2:4 2:5 2:8 2:9 2:12"},
	// The last entry of a name, at the place of the first entry of the name.
	{"a key twice", "a: 1\nb: 2\na: {c: 3}\n", "1:1 3:1 3:4 3:5 3:8 2:1 2:4"},
	{"a key twice hides its earlier value", "m: {k: [1, 2], k: 3}\n", "1:1 1:1 1:4 1:16 1:19"},
	{"a key twice in a list item", "l: [{z: 1, z: [2]}]\n", "1:1 1:1 1:4 1:5 1:12 1:15 1:16"},
	{"an alias is not followed", "a: &a {x: 1}\nb: *a\n", "1:1 1:1 1:4 1:8 1:11 2:1 2:4"},
	// An alias as a key has the name of the alias: *m is the key m.
	{"an alias as a key has its own name", "m: &m x\n*m : y\nm: z\n", "1:1 3:1 3:4"},
	{"a merge key twice", "a: &a {x: 1}\nm: {<<: *a, <<: {y: 2}}\n", "1:1 1:1 1:4 1:8 1:11 2:1 2:4 2:13 2:17 2:18 2:21"},
	{"a merge key and a quoted key", "m: {<<: {x: 1}, \"<<\": 2}\n", "1:1 1:1 1:4 1:17 1:23"},
	// A mapping as a key has the empty name.
	{"mappings as keys", "? {a: 1}\n: x\n? {b: 2}\n: y\n", "1:1 3:3 3:4 3:7 4:3"},
	{"~ and null", "~: 1\nnull: 2\n", "1:1 1:1 1:4 2:1 2:7"},
	{"1 and 01", "1: a\n01: b\n", "1:1 1:1 1:4 2:1 2:5"},
	{"a start line and a comment", "# c\n---\na: [1]\n", "3:1 3:1 3:4 3:5"},
	{"a scalar document", "x\n", "1:1"},
}

// positions renders nodes as line:column, as the yq program of
// TestDescentMatchesYq prints them.
func positions(nodes []*yaml.Node) string {
	parts := make([]string, len(nodes))
	for i, n := range nodes {
		parts[i] = fmt.Sprintf("%d:%d", n.Line, n.Column)
	}
	return strings.Join(parts, " ")
}

func TestDescent(t *testing.T) {
	t.Parallel()
	for _, tc := range descentCases {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			if got := positions(Descent(parseYAML(t, tc.src))); got != tc.want {
				t.Errorf("Descent = %s\nwant      %s", got, tc.want)
			}
		})
	}
	if got := Descent(nil); len(got) != 0 {
		t.Errorf("Descent(nil) = %d nodes, want none", len(got))
	}
}

// TestDescentMatchesYq runs the pinned yq on every case of descentCases,
// with the flag of the version reader of the bash twin. It needs .bin/yq;
// it skips without it, and fails without it under CI=true.
func TestDescentMatchesYq(t *testing.T) {
	yq := filepath.Join(testutil.RepoRoot(t), ".bin", "yq")
	if _, err := os.Stat(yq); err != nil {
		if os.Getenv("CI") == "true" {
			t.Fatalf("the pinned yq is missing under CI: %v", err)
		}
		t.Skip("no .bin/yq (b install)")
	}
	dir := t.TempDir()
	const expr = `[... | (line | tostring) + ":" + (column | tostring)] | join(" ")`
	for i, tc := range descentCases {
		path := filepath.Join(dir, fmt.Sprintf("case%d.yaml", i))
		writeFile(t, path, tc.src)
		out, err := exec.CommandContext(t.Context(), yq, "--yaml-fix-merge-anchor-to-spec", "-r", expr, path).Output()
		if err != nil {
			t.Fatalf("%s: yq: %v", tc.name, err)
		}
		if got := strings.TrimSuffix(string(out), "\n"); got != tc.want {
			t.Errorf("%s: yq prints %q, the case says %q", tc.name, got, tc.want)
		}
	}
}

// The rows of DescentMergeProblem. tests/unit/lo_node_version_test.bats has
// the same rows for the bash twin (_SPEC_KVER_SHARED, _SPEC_KVER_ALIASES).
func TestDescentMergeProblem(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct {
		name, src string
		want      error
	}{
		{"an alias as a merge value, no key twice", "b: &b {a: 1}\nm: {<<: *b}\n", nil},
		{"a key twice, no merge key", "x: {k: 1, k: 2}\n", nil},
		{"a key twice and a merge of a mapping", "x: {k: 1, k: 2}\nm: {<<: {a: 1}}\n", nil},
		{"a key twice and an alias as a merge value", "b: &b {a: 1}\nx: {k: 1, k: 2}\nm: {<<: *b}\n", ErrMergeAlias},
		{"a key twice and an alias in a merge list", "b: &b {a: 1}\nx: {k: 1, k: 2}\nm: {<<: [{c: 1}, *b]}\n", ErrMergeAlias},
		{"a key twice and an alias that is not a merge value", "b: &b {a: 1}\nx: {k: 1, k: 2}\nm: {c: *b}\n", nil},
		// `...` does not visit an earlier entry of a name, and a yq path read
		// does not read it.
		{"an alias as a merge value in an earlier entry", "b: &b {a: 1}\nm: {<<: *b}\nm: 1\n", nil},
		{"a merge key twice", "m: {<<: {a: 1}, <<: {b: 2}}\n", ErrMergeKeyShared},
		{"a merge key and a quoted key of its name", "m: {<<: {a: 1}, \"<<\": 2}\n", ErrMergeKeyShared},
		{"a quoted key and a merge key of its name", "m: {\"<<\": 2, <<: {a: 1}}\n", ErrMergeKeyShared},
		{"a key with the tag !!merge and a key of its name", "m: {!!merge x: {a: 1}, x: 2}\n", ErrMergeKeyShared},
		{"two merge keys with two names and a key twice", "m: {<<: {a: 1}, !!merge x: {b: 2}}\nn: {k: 1, k: 2}\n", nil},
		{"a merge key twice in an earlier entry", "o: {m: {<<: {a: 1}, <<: {b: 2}}, m: 1}\n", nil},
		// A merge key and a key of its name come first, also after an alias.
		{"an alias as a merge value and a merge key twice", "b: &b {a: 1}\nm: {<<: *b}\nn: {<<: {c: 1}, <<: {d: 2}}\n", ErrMergeKeyShared},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			if got := DescentMergeProblem(parseYAML(t, tc.src)); !errors.Is(got, tc.want) {
				t.Errorf("DescentMergeProblem = %v, want %v", got, tc.want)
			}
		})
	}
}

// CheckDescentMerges checks the mappings that `...` visits: a merge key in
// an earlier entry of a name is not an error, as in the bash twin
// (_SPEC_KVER_MERGES), while CheckMerges walks every node.
func TestCheckDescentMerges(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct {
		name, src     string
		want, wantAll error
	}{
		{"a merge of a mapping", "m: {<<: {a: 1}}\n", nil, nil},
		{"a merge of a scalar", "m: {<<: 1}\n", ErrMergeValue, ErrMergeValue},
		{"a merge of a scalar through an alias", "s: &s 1\nm: {<<: *s}\n", ErrMergeValue, ErrMergeValue},
		{"a merge list with a scalar", "m: {<<: [{a: 1}, 2]}\n", ErrMergeValue, ErrMergeValue},
		{"a merge of a scalar in an earlier entry", "a: {<<: 1}\na: {x: 1}\n", nil, ErrMergeValue},
		{"a merge of a scalar in the last entry", "a: {x: 1}\na: {<<: 1}\n", ErrMergeValue, ErrMergeValue},
		{"a merge of a scalar in an earlier entry in a list item", "l: [{a: {<<: 1}, a: 2}]\n", nil, ErrMergeValue},
		// Each merge key of a mapping that `...` visits, also an earlier one
		// of its name (to_entries lists it), but not the mappings in its value.
		{"a merge of a scalar under an earlier merge key", "m: {<<: {<<: 1}, <<: {x: 1}}\n", nil, ErrMergeValue},
		{"an earlier merge key of a scalar", "m: {<<: 1, <<: {x: 1}}\n", ErrMergeValue, ErrMergeValue},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			doc := parseYAML(t, tc.src)
			if got := CheckDescentMerges(doc); !errors.Is(got, tc.want) {
				t.Errorf("CheckDescentMerges = %v, want %v", got, tc.want)
			}
			if got := CheckMerges(doc); !errors.Is(got, tc.wantAll) {
				t.Errorf("CheckMerges = %v, want %v", got, tc.wantAll)
			}
		})
	}
}

// MapGetMergedNode gives an alias as the value as an alias, as a yq path
// read does, also through a merge key; MapGetMerged gives the node that it
// names.
func TestMapGetMergedNodeKeepsTheAlias(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct {
		name, src string
		alias     bool
	}{
		{"an alias as the value", "v: &v x\nm: {k: *v}\n", true},
		{"an alias through a merge key", "v: &v x\nb: &b {k: *v}\nm: {<<: *b}\n", true},
		{"a value", "m: {k: x}\n", false},
		{"a value through a merge key", "b: &b {k: x}\nm: {<<: *b}\n", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			m, _, err := MapGetMerged(parseYAML(t, tc.src), "m")
			if err != nil || m == nil {
				t.Fatalf("MapGetMerged(m) = %v, %v", m, err)
			}
			raw, found, err := MapGetMergedNode(m, "k")
			if err != nil || !found || raw == nil {
				t.Fatalf("MapGetMergedNode(k) = %v, %v, %v", raw, found, err)
			}
			if got := raw.Kind == yaml.AliasNode; got != tc.alias {
				t.Errorf("MapGetMergedNode gives an alias: %v, want %v", got, tc.alias)
			}
			v, _, err := MapGetMerged(m, "k")
			if err != nil || v == nil || v.Kind != yaml.ScalarNode || v.Value != "x" {
				t.Errorf("MapGetMerged(k) = %v, %v; want the scalar x", v, err)
			}
		})
	}
	if v, found, err := MapGetMergedNode(parseYAML(t, "m: {}\n"), "k"); v != nil || found || err != nil {
		t.Errorf("MapGetMergedNode of a missing key = %v, %v, %v", v, found, err)
	}
}
