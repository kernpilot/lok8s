package env

import (
	"bytes"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// aliasFixture is the text of _alias_fixture in tests/unit/env_test.bats,
// and of cacheAliasFixture in internal/image/alias_test.go. Each value at
// the end of a read path is an alias (*name), except the list of the tag
// of maps.
const aliasFixture = `metadata:
  pre: &pre px.local
  end: &end r.example
  br: &br b1
  tag: &tag t1
  par: &par 3
  pin: &pin pin.example/web:2
  none: &none ""
  own: &own o.example
  map: &map {a: 1}
  nul: &nul ~
registry: {prefix: *pre, endpoint: *end, branch: *br, tag: *tag, parallel: *par}
defaults: {build: false}
services:
  web: {image: *pin}
  api: {image: *none}
  own: {registry: {endpoint: *own, tag: *br}}
  maps: {registry: {endpoint: *map, branch: *nul, tag: [x]}}
`

// An alias at the end of a read path reads as the value that it names, as
// Tilt reads it with yaml.v2 (yqsem.Deref): the prefix, the global
// registry, the pin of web, the empty pin of api (no pin) and the registry
// of own. A map or a list in a text field, also an alias of one, and an
// alias of a null give the default: maps takes the global registry. yq -r
// prints an alias as *name, so the bash reads each text through
// env::read_text. Bats twin: "env::kustomization reads an alias as the
// value that it names".
func TestKustomizationReadsAnAliasAsItsValue(t *testing.T) {
	c, domainDir := kustomizationCtx(t, aliasFixture)
	var errOut bytes.Buffer
	c.ErrOut = &errOut
	if err := c.Kustomization(t.Context(), true, false); err != nil {
		t.Fatalf("%v: %s", err, errOut.String())
	}
	raw, err := os.ReadFile(filepath.Join(domainDir, "artifacts", "kustomization.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	got := string(raw)
	for _, row := range [][3]string{
		{"web", "pin.example/web", "2"},
		{"api", "lok8s.cache/b1/api", "t1"},
		{"own", "lok8s.cache/b1/own", "b1"},
		{"maps", "lok8s.cache/b1/maps", "t1"},
	} {
		want := fmt.Sprintf("  - name: px.local/%s\n    newName: %s\n    newTag: \"%s\"\n", row[0], row[1], row[2])
		if !strings.Contains(got, want) {
			t.Errorf("no swap of %s (%q) in the overlay:\n%s", row[0], want, got)
		}
	}
	queue, err := os.ReadFile(filepath.Join(domainDir, "artifacts", ".cache-queue"))
	if err != nil {
		t.Fatal(err)
	}
	const want = "api\tr.example/b1/api:t1\tb1\tt1\nown\to.example/b1/own:b1\tb1\tb1\nmaps\tr.example/b1/maps:t1\tb1\tt1\n"
	if string(queue) != want {
		t.Errorf("cache queue = %q, want %q", queue, want)
	}
}
