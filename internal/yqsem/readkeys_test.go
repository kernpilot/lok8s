package yqsem

import (
	"reflect"
	"testing"

	"gopkg.in/yaml.v3"
)

func TestLookupOnce(t *testing.T) {
	for _, tc := range []struct {
		name, doc string
		want      string
		fails     bool
	}{
		{name: "once", doc: "spec: {workers: {a: 1}}", want: "map"},
		{name: "missing", doc: "spec: {}", want: ""},
		{name: "spec not a mapping", doc: "spec: abc", want: ""},
		{name: "workers twice", doc: "spec:\n  workers: {a: 1}\n  workers: {}\n", fails: true},
		{name: "spec twice", doc: "spec: {workers: {a: 1}}\nspec: {}\n", fails: true},
		{name: "an alias stays an alias", doc: "w: &w {a: 1}\nspec: {workers: *w}", want: "alias"},
		{name: "workers twice behind an aliased spec", doc: "base: &s\n  workers: {a: 1}\n  workers: {}\nspec: *s\n", fails: true},
		{name: "a text document", doc: "abc", fails: true},
		{name: "a null document", doc: "null", fails: true},
		{name: "an empty document", doc: "", fails: true},
		{name: "workers twice beside a merge key", doc: "base: &s {other: t}\nspec:\n  <<: *s\n  workers: {a: 1}\n  workers: {}\n", fails: true},
		{name: "a mapping with no spec", doc: "kind: Lo", want: ""},
		{name: "an empty mapping", doc: "{}", want: ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var root yaml.Node
			if err := yaml.Unmarshal([]byte(tc.doc), &root); err != nil {
				t.Fatal(err)
			}
			got, err := LookupOnce(&root, "spec", "workers")
			if tc.fails {
				if err == nil {
					t.Fatalf("want an error, got %v", got)
				}
				return
			}
			kind := ""
			switch {
			case got == nil:
			case got.Kind == yaml.AliasNode:
				kind = "alias"
			case got.Kind == yaml.MappingNode:
				kind = "map"
			}
			if err != nil || kind != tc.want {
				t.Fatalf("got %q, %v; want %q", kind, err, tc.want)
			}
		})
	}
}

func TestReadMapKeys(t *testing.T) {
	var root yaml.Node
	doc := "a: &a {x: 1}\nn: &n ~\nnull: ~\nfalse: false\nmap: {b: 1, c: 2}\nlist: [b]\ntext: abc\nalias: *a\nalias-to-null: *n\n"
	if err := yaml.Unmarshal([]byte(doc), &root); err != nil {
		t.Fatal(err)
	}
	top := Deref(&root)
	for _, tc := range []struct {
		key   string
		want  []string
		fails bool
	}{
		{key: "missing"},
		{key: "null"},
		{key: "false"},
		{key: "map", want: []string{"b", "c"}},
		{key: "list", fails: true},
		{key: "text", fails: true},
		{key: "alias", fails: true},
		{key: "alias-to-null", fails: true},
	} {
		t.Run(tc.key, func(t *testing.T) {
			keys, m, err := ReadMapKeys(MapValue(top, tc.key))
			if tc.fails {
				if err == nil {
					t.Fatalf("keys %q: want an error", keys)
				}
				return
			}
			if err != nil || !reflect.DeepEqual(keys, tc.want) {
				t.Fatalf("got %q, %v; want %q", keys, err, tc.want)
			}
			if (m == nil) != (tc.want == nil) {
				t.Fatalf("mapping %v for keys %q", m, keys)
			}
		})
	}
}

func TestReadKeys(t *testing.T) {
	for _, tc := range []struct {
		name, doc string
		want      []string
		fails     bool
	}{
		{name: "order and the text as written", doc: "{b: 1, a: 2, 1: 3, 0x1F: 4, true: 5, ~: 6, \"\": 7}", want: []string{"b", "a", "1", "0x1F", "true", "~", ""}},
		{name: "empty", doc: "{}", want: []string{}},
		{name: "an alias key", doc: "{k: &k x, m: {*k : 1}}", fails: true},
		{name: "a list key", doc: "{? [a] : 1}", fails: true},
		{name: "a line end", doc: "{\"a\\nb\": 1}", fails: true},
		{name: "a NUL", doc: "{\"a\\0\": 1}", fails: true},
		{name: "one text twice", doc: "{1: a, \"1\": b}", fails: true},
		{name: "a bool text twice", doc: "{true: a, \"true\": b}", fails: true},
		{name: "not a mapping", doc: "[a]", fails: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var root yaml.Node
			if err := yaml.Unmarshal([]byte(tc.doc), &root); err != nil {
				t.Fatal(err)
			}
			n := Deref(&root)
			if tc.name == "an alias key" {
				n = MapGet(n, "m")
			}
			got, err := ReadKeys(n)
			if tc.fails {
				if err == nil {
					t.Fatalf("keys %q: want an error", got)
				}
				return
			}
			if err != nil || !reflect.DeepEqual(got, tc.want) {
				t.Fatalf("got %q, %v; want %q", got, err, tc.want)
			}
		})
	}
}
