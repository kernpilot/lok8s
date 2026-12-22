package yqsem

import (
	"reflect"
	"testing"

	"gopkg.in/yaml.v3"
)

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
