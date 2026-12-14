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
