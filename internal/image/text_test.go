package image

import (
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/env"
	"github.com/kernpilot/lok8s/internal/testutil"
)

// cacheTextFixture is the text of textFixture in internal/env/text_test.go
// and of _cache_text_fixture in tests/unit/image_cache_test.bats.
const cacheTextFixture = `registry:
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

// cacheTextFixture is the same as _cache_text_fixture, the bats copy of
// the cache. TestTheTextFixtureCopiesAreTheSame (internal/env) compares
// that copy and the other three with textFixture. The heredoc adds the
// last line break.
func TestCacheTextFixtureIsTheBatsCopy(t *testing.T) {
	got := testutil.Between(t, "tests/unit/image_cache_test.bats", "\n_cache_text_fixture() {\n  cat <<'YAML'\n", "\nYAML\n") + "\n"
	if got != cacheTextFixture {
		t.Errorf("_cache_text_fixture differs from cacheTextFixture: %s", testutil.FirstDiff(cacheTextFixture, got))
	}
}

// The cache reads each text as lo env does (env.ReadText): a boolean
// false gives the default, and the line breaks at the end of a block go.
// So it pulls the ref that lo env queued for web and api. Before, the
// binary refused web (its pin was the text False) and pulled a ref of api
// with the branch FALSE, the tag no and the line breaks of the endpoint.
// Bats twin: "image::cache reads a false text as missing and drops the
// line breaks at its end, as lo env does".
func TestCacheReadsATextAsLoEnvDoes(t *testing.T) {
	c, runner, _, errOut := testCtx(t)
	writeSpec(t, c, loSpec)
	writeServices(t, c, cacheTextFixture)
	runner.handler = pullHandler
	domainDir := filepath.Join(c.Paths.Clusters, c.Domain)
	testutil.WriteFile(t, filepath.Join(domainDir, "artifacts.yaml"), "# placeholder\n")

	e := &env.Context{Paths: c.Paths, Runner: runner, Out: io.Discard, ErrOut: io.Discard, Domain: c.Domain,
		BuildArtifacts: func() error { return nil }}
	if err := e.Kustomization(t.Context(), true, false); err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile(filepath.Join(domainDir, "artifacts", ".cache-queue"))
	if err != nil {
		t.Fatal(err)
	}
	const queue = "web\tr.example/b1/web:t1\tb1\tt1\napi\te.example/b1/api:t1\tb1\tt1\n"
	if string(raw) != queue {
		t.Fatalf("lo env queued %q, want %q", raw, queue)
	}

	for line := range strings.Lines(queue) {
		f := strings.Split(strings.TrimSuffix(line, "\n"), "\t")
		runner.calls = nil
		if err := c.Cache(t.Context(), f[0], false, false); err != nil {
			t.Fatalf("cache %s: %v: %s", f[0], err, errOut.String())
		}
		got := runner.matching("docker pull")
		if len(got) != 1 || got[0] != "docker pull "+f[1] {
			t.Errorf("cache %s pulls %v, want the ref that lo env queued: %s", f[0], got, f[1])
		}
	}
}
