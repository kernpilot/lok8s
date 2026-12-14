package yqsem

import "testing"

// YAML11BoolValue takes each text of the table of yaml.v2 in plain form, and
// with the tag !!bool also quoted. A quoted or a block scalar, the tag
// !!str, another tag, a text that is not in the table, a null, a list and
// an alias are not a boolean. The plain `! yes` is one, as yaml.v3 reads
// it (Tilt reads it as a string; TestMarkNonSpecificTags reads it as Tilt
// does). Bash twin: the rows of
// _SPEC_YAML11_BOOL in "lint::services checks the types that the Tiltfile
// checks" (tests/unit/lint_services_test.bats).
func TestYAML11BoolValue(t *testing.T) {
	t.Parallel()
	for _, text := range []string{"y", "Y", "yes", "Yes", "YES", "true", "True", "TRUE", "on", "On", "ON"} {
		if v, ok := YAML11BoolValue(firstValue(t, "k: "+text+"\n")); !ok || !v {
			t.Errorf("%s = %v, %v; want true, true", text, v, ok)
		}
	}
	for _, text := range []string{"n", "N", "no", "No", "NO", "false", "False", "FALSE", "off", "Off", "OFF"} {
		if v, ok := YAML11BoolValue(firstValue(t, "k: "+text+"\n")); !ok || v {
			t.Errorf("%s = %v, %v; want false, true", text, v, ok)
		}
	}
	for _, tc := range []struct {
		src       string
		value, ok bool
	}{
		{"k: !!bool yes\n", true, true},
		{"k: !!bool \"Off\"\n", false, true},
		{"k: ! yes\n", true, true},
		{"k: ! true\n", true, true},
		{"k: !!bool maybe\n", false, false},
		{"k: \"yes\"\n", false, false},
		{"k: 'no'\n", false, false},
		{"k: !!str on\n", false, false},
		{"k: ! \"on\"\n", false, false},
		{"k: !custom yes\n", false, false},
		{"k: |\n  yes\n", false, false},
		{"k: maybe\n", false, false},
		{"k: TrUe\n", false, false},
		{"k: 1\n", false, false},
		{"k: ~\n", false, false},
		{"k:\n", false, false},
		{"k: [yes]\n", false, false},
	} {
		if v, ok := YAML11BoolValue(firstValue(t, tc.src)); v != tc.value || ok != tc.ok {
			t.Errorf("%q = %v, %v; want %v, %v", tc.src, v, ok, tc.value, tc.ok)
		}
	}
	docs, err := ParseDocs([]byte("a: &a yes\nk: *a\n"))
	if err != nil || len(docs) != 1 {
		t.Fatalf("ParseDocs = %d docs, %v", len(docs), err)
	}
	if v, ok := YAML11BoolValue(docs[0].Content[0].Content[3]); v || ok {
		t.Errorf("an alias of yes = %v, %v; want false, false", v, ok)
	}
	if v, ok := YAML11BoolValue(nil); v || ok {
		t.Errorf("nil = %v, %v; want false, false", v, ok)
	}
}

// The texts of YAML11BoolValue are the YAML 1.2 booleans and the texts of
// YAML11Bool, the list that addons and bootstrap read: a plain text is a
// boolean of YAML11BoolValue when it is one of the two.
func TestYAML11BoolValueHasTheTextsOfYAML11Bool(t *testing.T) {
	t.Parallel()
	core := map[string]bool{"true": true, "True": true, "TRUE": true, "false": true, "False": true, "FALSE": true}
	for _, text := range []string{
		"y", "Y", "yes", "Yes", "YES", "n", "N", "no", "No", "NO", "on", "On", "ON", "off", "Off", "OFF",
		"true", "True", "TRUE", "false", "False", "FALSE", "tRUE", "yES", "oN", "nO", "maybe", "1", "0", "",
	} {
		_, ok := YAML11BoolValue(firstValue(t, "k: \""+text+"\"\n"))
		if ok {
			t.Fatalf("%q quoted is a boolean", text)
		}
		_, ok = YAML11BoolValue(firstValue(t, "k: !!bool \""+text+"\"\n"))
		if want := core[text] || YAML11Bool(text); ok != want {
			t.Errorf("%q: YAML11BoolValue ok = %v, want %v (YAML11Bool %v)", text, ok, want, YAML11Bool(text))
		}
	}
}

// YAML11Falsy reads a value as Tilt reads `enabled`: false in Starlark after
// the decode of YAML 1.1. The rows are the values of the probe of the bash
// twin _SPEC_YAML11_FALSY, which reads them the same way on yq v4.54.3 and
// v4.53.3. The value is the key k; an alias names an anchor of an earlier
// key.
func TestYAML11Falsy(t *testing.T) {
	t.Parallel()
	for _, text := range []string{"n", "N", "no", "No", "NO", "false", "False", "FALSE", "off", "Off", "OFF"} {
		if !YAML11Falsy(firstValue(t, "k: "+text+"\n")) {
			t.Errorf("%s is not false", text)
		}
	}
	for _, text := range []string{"y", "Y", "yes", "Yes", "YES", "true", "True", "TRUE", "on", "On", "ON"} {
		if YAML11Falsy(firstValue(t, "k: "+text+"\n")) {
			t.Errorf("%s is false", text)
		}
	}
	for _, tc := range []struct {
		src  string
		want bool
	}{
		// A null of yaml.v2.
		{"k: ~\n", true},
		{"k:\n", true},
		{"k: null\n", true},
		{"k: NULL\n", true},
		{"k: !!null \"\"\n", true},
		// The number 0, plain or with the tag !!int or !!float.
		{"k: 0\n", true},
		{"k: 00\n", true},
		{"k: 0.0\n", true},
		{"k: 0.\n", true},
		{"k: 0x0\n", true},
		{"k: 0o0\n", true},
		{"k: 0B0\n", true},
		{"k: 0_0\n", true},
		{"k: .0_0\n", true},
		{"k: -0.0e5\n", true},
		{"k: +.0\n", true},
		{"k: !!int \"0\"\n", true},
		{"k: !!float 0\n", true},
		{"k: !!bool \"no\"\n", true},
		// The empty text, an empty map or list.
		{"k: \"\"\n", true},
		{"k: ''\n", true},
		{"k: !!str \"\"\n", true},
		{"k: []\n", true},
		{"k: {}\n", true},
		// An alias of a false value.
		{"a: &a false\nk: *a\n", true},
		{"a: &a {}\nk: *a\n", true},
		{"a: &a \"\"\nk: *a\n", true},
		// True: text that is not empty, a number that is not 0, an entry.
		{"k: \"false\"\n", false},
		{"k: \"no\"\n", false},
		{"k: \"0\"\n", false},
		{"k: !!str 0\n", false},
		{"k: !custom 0\n", false},
		{"k: |\n  x\n", false},
		{"k: x\n", false},
		{"k: 1\n", false},
		{"k: 0.1\n", false},
		{"k: 0x1\n", false},
		{"k: 08\n", false},
		{"k: .nan\n", false},
		{"k: _0\n", false},
		{"k: .0_\n", false},
		{"k: 0x\n", false},
		{"k: 0e\n", false},
		{"k: [x]\n", false},
		{"k: {a: 1}\n", false},
		{"a: &a {b: 1}\nk: *a\n", false},
		{"a: &a yes\nk: *a\n", false},
		// The tag ! (MarkNonSpecificTags): text, as yaml.v2 reads it.
		{"k: ! 0\n", false},
		{"k: ! false\n", false},
		{"k: ! \"\"\n", true},
		{"k: !\n", true},
		// The gap of the doc comment, as this reader reads it: Tilt reads
		// the map of a merge key of an empty map as an empty map (false).
		{"e: &e {}\nk: {<<: *e}\n", false},
	} {
		docs, err := ParseDocs([]byte(tc.src))
		if err != nil || len(docs) != 1 {
			t.Fatalf("ParseDocs(%q) = %d docs, %v", tc.src, len(docs), err)
		}
		MarkNonSpecificTags([]byte(tc.src), docs[0])
		if got := YAML11Falsy(MapValue(docs[0], "k")); got != tc.want {
			t.Errorf("%q: YAML11Falsy = %v, want %v", tc.src, got, tc.want)
		}
	}
	if YAML11Falsy(nil) {
		t.Error("a missing key (nil) is false")
	}
}
