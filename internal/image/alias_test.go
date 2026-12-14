package image

import (
	"errors"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/env"
	"github.com/kernpilot/lok8s/internal/testutil"
)

// cacheAliasFixture is the text of aliasFixture in internal/env/alias_test.go
// and of _cache_alias_fixture in tests/unit/image_cache_test.bats.
const cacheAliasFixture = `metadata:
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

// The cache reads an alias at the end of a read path as lo env does, as
// the value that it names: it pulls the ref that lo env queued for each
// service, refuses the pin of web, and reads registry.parallel: *par as 3
// for --all, so it pulls the queue in three goroutines. yq -r alone prints an alias as *name. Bats twin:
// "image::cache reads an alias as the value that it names, as lo env does".
func TestCacheReadsAnAliasAsItsValue(t *testing.T) {
	c, runner, _, errOut := testCtx(t)
	writeSpec(t, c, loSpec)
	writeServices(t, c, cacheAliasFixture)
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
	const queue = "api\tr.example/b1/api:t1\tb1\tt1\nown\to.example/b1/own:b1\tb1\tb1\nmaps\tr.example/b1/maps:t1\tb1\tt1\n"
	if string(raw) != queue {
		t.Fatalf("lo env queued %q, want %q", raw, queue)
	}

	var pulls []string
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
		pulls = append(pulls, "docker pull "+f[1])
	}

	runner.calls = nil
	if err := c.Cache(t.Context(), "web", false, false); !errors.Is(err, ErrHandled) {
		t.Fatalf("cache web: err = %v, want ErrHandled", err)
	}
	if want := "service 'web' has an explicit 'image:' pin"; !strings.Contains(errOut.String(), want) {
		t.Errorf("stderr = %q, want %q", errOut.String(), want)
	}
	if got := runner.matching("docker"); len(got) != 0 {
		t.Errorf("docker must not run for a pin: %v", got)
	}

	// The goroutines of --all write to c.Out and c.ErrOut, so these take a
	// lock, and the pulls come in any order. The debug line names the
	// parallel that the cache read.
	t.Setenv("DEBUG", "1")
	var allOut, allErr syncBuffer
	c.Out, c.ErrOut = &allOut, &allErr
	runner.calls = nil
	if err := c.Cache(t.Context(), "", false, true); err != nil {
		t.Fatalf("cache --all: %v: %s", err, allErr.String())
	}
	got := runner.matching("docker pull")
	slices.Sort(got)
	slices.Sort(pulls)
	if !slices.Equal(got, pulls) {
		t.Errorf("cache --all pulls %v, want %v", got, pulls)
	}
	if want := "image cache: processing 3 entries (parallel=3)"; !strings.Contains(allErr.String(), want) {
		t.Errorf("stderr of --all = %q, want the line %q", allErr.String(), want)
	}
}

// An alias that gives no endpoint stops the cache before any pull, as lo
// env skips the swap. The global endpoint is an alias of the map that
// holds it, and a map gives the default ${DOCKER_REGISTRY}, which is empty
// here. An empty pin through an alias is no pin, and the registry has no
// endpoint. Before, the bash pulled *r/<branch>/app:<tag> in the first
// case and refused the pin *e in the second. Bats twin: "image::cache
// stops when an alias gives no endpoint".
func TestCacheStopsWhenAnAliasGivesNoEndpoint(t *testing.T) {
	for _, tc := range []struct{ name, src string }{
		{"an alias of a map", "metadata: {r: &r {a: 1}}\nregistry: {endpoint: *r}\nservices:\n  app: {build: false}\n"},
		{"an empty pin", "metadata: {e: &e \"\"}\nservices:\n  app: {image: *e}\n"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			c, runner, _, errOut := testCtx(t)
			writeSpec(t, c, loSpec)
			writeServices(t, c, tc.src)
			runner.handler = pullHandler
			if err := c.Cache(t.Context(), "app", false, false); !errors.Is(err, ErrHandled) {
				t.Fatalf("err = %v, want ErrHandled", err)
			}
			if want := "service 'app' has no registry.endpoint configured (set spec.registries.endpoint or services.app.registry.endpoint)"; !strings.Contains(errOut.String(), want) {
				t.Errorf("stderr = %q, want %q", errOut.String(), want)
			}
			if got := runner.matching("docker"); len(got) != 0 {
				t.Errorf("docker must not run: %v", got)
			}
		})
	}
}
