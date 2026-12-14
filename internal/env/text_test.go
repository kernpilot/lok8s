package env

import (
	"bytes"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"gopkg.in/yaml.v3"

	"github.com/kernpilot/lok8s/internal/testutil"
	"github.com/kernpilot/lok8s/internal/yqsem"
)

// ReadText takes a text as the bash does in $(env::read_text ... |
// envsubst): the // of yq gives the default for a boolean false in each
// spelling, a null and a missing key; a plain no and a quoted "false" are
// text. subst runs on the value first, and then each line break at the
// end goes, also one that subst makes. Only the line breaks go, as $(...)
// removes only them: a space at either end and a carriage return stay.
func TestReadText(t *testing.T) {
	up := func(s string) string { return strings.ToUpper(s) + "\n" }
	for _, tc := range []struct {
		name, src string
		subst     func(string) string
		want      string
	}{
		{"false", "v: false", nil, "def"},
		{"False", "v: False", nil, "def"},
		{"FALSE", "v: FALSE", nil, "def"},
		{"a tagged no", "v: !!bool no", nil, "def"},
		{"a null", "v: ~", nil, "def"},
		{"no key", "w: x", nil, "def"},
		{"a plain no", "v: no", nil, "no"},
		{"a quoted false", `v: "false"`, nil, "false"},
		{"a block", "v: |\n  r.example\n", nil, "r.example"},
		{"a kept block", "v: |+\n  r.example\n\n\nw: x\n", nil, "r.example"},
		{"a line break inside", "v: |\n  a\n  b\n", nil, "a\nb"},
		{"a space at the end", `v: "r.example "`, nil, "r.example "},
		{"a space at the start", `v: " r.example"`, nil, " r.example"},
		{"a block with spaces at the end", "v: |\n  r.example  \n", nil, "r.example  "},
		{"a carriage return", `v: "r.example\r"`, nil, "r.example\r"},
		{"a carriage return before the line break", `v: "r.example\r\n"`, nil, "r.example\r"},
		{"subst first", "v: r.example", up, "R.EXAMPLE"},
		{"subst on the default", "v: False", up, "DEF"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var doc yaml.Node
			if err := yaml.Unmarshal([]byte(tc.src), &doc); err != nil {
				t.Fatal(err)
			}
			if got := ReadText(yqsem.LookupYAML11(&doc, "v"), "def", tc.subst); got != tc.want {
				t.Errorf("ReadText = %q, want %q", got, tc.want)
			}
		})
	}
}

// textFixture is the text of _text_fixture in tests/unit/env_test.bats
// and of cacheTextFixture in internal/image/text_test.go. Each text field
// of web and api holds a boolean false (False, FALSE, !!bool no) or a
// block that ends with line breaks. Tilt stops on an image that is not
// text, and lint refuses it, so the image of web is for the bash twin.
const textFixture = `registry:
  prefix: False
  endpoint: |
    r.example
  branch: b1
  tag: t1
defaults: {build: false}
services:
  web: {image: False}
  api:
    registry:
      endpoint: |+
        e.example

      branch: FALSE
      tag: !!bool no
`

// The text fixture has five copies: textFixture, cacheTextFixture
// (internal/image/text_test.go), _text_fixture
// (tests/unit/env_test.bats), _cache_text_fixture
// (tests/unit/image_cache_test.bats) and ENVT_SERVICES
// (hack/parity-loop.sh). This test compares the three copies outside Go
// with textFixture, and TestCacheTextFixtureIsTheBatsCopy compares
// cacheTextFixture with _cache_text_fixture. So all five stay the same.
// A heredoc and the printf of the harness each add the last line break.
func TestTheTextFixtureCopiesAreTheSame(t *testing.T) {
	for _, c := range []struct{ file, start, end string }{
		{"tests/unit/env_test.bats", "\n_text_fixture() {\n  cat <<'YAML'\n", "\nYAML\n"},
		{"tests/unit/image_cache_test.bats", "\n_cache_text_fixture() {\n  cat <<'YAML'\n", "\nYAML\n"},
		{"hack/parity-loop.sh", "\nENVT_SERVICES='", "'\n"},
	} {
		if got := testutil.Between(t, c.file, c.start, c.end) + "\n"; got != textFixture {
			t.Errorf("%s: the copy of the text fixture differs from textFixture: %s", c.file, testutil.FirstDiff(textFixture, got))
		}
	}
}

// lo env reads each text as the bash reads it (ReadText): a boolean false
// gives the default, and the line breaks at the end of a block go. So the
// prefix is lok8s.local, web has no pin, api takes the branch and the tag
// of the registry, and each queue line is one line. Before, the binary
// read False, FALSE and !!bool no as text (web was pinned to False), and
// kept the line breaks of a block, which split the queue lines. Bats
// twin: "env::kustomization reads a false text as missing and drops the
// line breaks at its end".
func TestKustomizationReadsATextAsTheBashDoes(t *testing.T) {
	c, domainDir := kustomizationCtx(t, textFixture)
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
	for _, svc := range []string{"web", "api"} {
		want := fmt.Sprintf("  - name: lok8s.local/%s\n    newName: lok8s.cache/b1/%s\n    newTag: \"t1\"\n", svc, svc)
		if !strings.Contains(got, want) {
			t.Errorf("no swap of %s (%q) in the overlay:\n%s", svc, want, got)
		}
	}
	if strings.Contains(strings.ToLower(got), "false") {
		t.Errorf("a false text reached the overlay:\n%s", got)
	}
	queue, err := os.ReadFile(filepath.Join(domainDir, "artifacts", ".cache-queue"))
	if err != nil {
		t.Fatal(err)
	}
	const want = "web\tr.example/b1/web:t1\tb1\tt1\napi\te.example/b1/api:t1\tb1\tt1\n"
	if string(queue) != want {
		t.Errorf("cache queue = %q, want %q", queue, want)
	}
}
