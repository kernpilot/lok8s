package image

import (
	"errors"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/env"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/testutil"
)

// cacheMergeFixture is the text of _cache_merge_fixture in
// tests/unit/image_cache_test.bats, the bats twins of the tests in this
// file, which run the real yq. In each merge list, yaml.v2 reads the first
// map that has the key, and yq reads the last one: hidden has no pin for
// Tilt, pinned has one, own takes its registry from r1, and registry takes
// g1 (parallel 1, where g2 has the text many).
const cacheMergeFixture = `metadata:
  e: &e {image: ""}
  p: &p {image: pin.example/app:1}
  r1: &r1 {registry: {endpoint: one.example, branch: b1, tag: t1}}
  r2: &r2 {registry: {endpoint: two.example, branch: b2, tag: t2}}
  g1: &g1 {endpoint: g1.example, branch: gb1, tag: gt1, parallel: 1}
  g2: &g2 {endpoint: g2.example, branch: gb2, tag: gt2, parallel: many}
registry: {<<: [*g1, *g2]}
defaults: {build: false}
services:
  hidden: {<<: [*e, *p]}
  pinned: {<<: [*p, *e]}
  own: {<<: [*r1, *r2]}
`

// pullHandler answers the merge stage of env.Services and makes each
// image look not cached yet, so that the cache pulls it.
func pullHandler(cmd execx.Cmd) error {
	if cmd.Name == "yq" {
		return yqPassthrough(cmd)
	}
	if cmd.Name == "docker" && len(cmd.Args) > 0 && cmd.Args[0] == "manifest" {
		return &fakeExit{1}
	}
	return nil
}

// lo env queues a ref for hidden and own, and writes the pin of pinned.
// The cache pulls the same ref for a service as lo env queues for it,
// refuses the pin of pinned, and reads registry.parallel as 1 for --all.
// Bats twin: "image::cache reads a service entry through its merge keys
// as lo env does".
func TestCacheReadsAServiceEntryAsLoEnv(t *testing.T) {
	c, runner, _, errOut := testCtx(t)
	writeSpec(t, c, loSpec)
	writeServices(t, c, cacheMergeFixture)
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
	const queue = "hidden\tg1.example/gb1/hidden:gt1\tgb1\tgt1\nown\tone.example/b1/own:t1\tb1\tt1\n"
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
	if err := c.Cache(t.Context(), "pinned", false, false); !errors.Is(err, ErrHandled) {
		t.Fatalf("cache pinned: err = %v, want ErrHandled", err)
	}
	if want := "service 'pinned' has an explicit 'image:' pin"; !strings.Contains(errOut.String(), want) {
		t.Errorf("stderr = %q, want %q", errOut.String(), want)
	}
	if got := runner.matching("docker"); len(got) != 0 {
		t.Errorf("docker must not run for a pin: %v", got)
	}

	runner.calls = nil
	if err := c.Cache(t.Context(), "", false, true); err != nil {
		t.Fatalf("cache --all: %v: %s", err, errOut.String())
	}
	if got := runner.matching("docker pull"); strings.Join(got, "|") != strings.Join(pulls, "|") {
		t.Errorf("cache --all pulls %v, want %v", got, pulls)
	}
}

// registry.parallel comes through its merge keys too. The first map of
// the merge list wins, so the cache stops on the text many, as Tilt does,
// for a service and for --all. yq alone reads 2, and a read that skips
// the merge keys reads the default 1. Bats twin: "image::cache reads
// registry.parallel through its merge keys".
func TestCacheReadsRegistryParallelThroughItsMergeKeys(t *testing.T) {
	for _, service := range []string{"app", ""} {
		all := service == ""
		t.Run("all="+strconv.FormatBool(all), func(t *testing.T) {
			c, runner, _, errOut := testCtx(t)
			writeSpec(t, c, loSpec)
			writeServices(t, c, "registry: {<<: [{parallel: many}, {parallel: 2}]}\nservices:\n  app: {}\n")
			seedQueue(t, c, "app\tq.example/b/app:t\tb\tt\n")
			runner.handler = pullHandler
			if err := c.Cache(t.Context(), service, false, all); !errors.Is(err, ErrHandled) {
				t.Fatalf("err = %v, want ErrHandled", err)
			}
			if want := "registry.parallel must be a non-negative integer, got: many"; !strings.Contains(errOut.String(), want) {
				t.Errorf("stderr = %q, want %q", errOut.String(), want)
			}
			if got := runner.matching("docker"); len(got) != 0 {
				t.Errorf("docker must not run: %v", got)
			}
		})
	}
}

// stopQueue is the cache queue that the stop tests seed. A stop leaves
// the queue as it is: the cache pulls none of it, and --all does not
// drain it. Bats twins: the stop tests of tests/unit/image_cache_test.bats.
const stopQueue = "app\tq.example/b/app:t\tb\tt\n"

// readQueue is the text of the cache queue of the domain.
func readQueue(t *testing.T, c *Context) string {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join(c.Paths.Clusters, c.Domain, "artifacts", ".cache-queue"))
	if err != nil {
		t.Fatal(err)
	}
	return string(raw)
}

// A services block that is a list with entries stops the cache with the
// line of lo env, for a service and for --all, before any pull, as Tilt
// stops on it. Before, the cache pulled a ref of the global registry for
// the service. Bats twin: "image::cache stops on a services block that is
// a list, in both modes".
func TestCacheStopsOnAServicesList(t *testing.T) {
	for _, all := range []bool{false, true} {
		t.Run("all="+strconv.FormatBool(all), func(t *testing.T) {
			c, runner, _, errOut := testCtx(t)
			writeSpec(t, c, loSpec)
			writeServices(t, c, "registry: {endpoint: r.example}\nservices:\n  - app\n")
			seedQueue(t, c, stopQueue)
			runner.handler = pullHandler
			service := "app"
			if all {
				service = ""
			}
			if err := c.Cache(t.Context(), service, false, all); !errors.Is(err, ErrHandled) {
				t.Fatalf("err = %v, want ErrHandled", err)
			}
			if want := "[error] cannot read the merged services config: the services block is a list, and Tilt reads it as a map. Write each service as a key of the services map.\n"; strings.Count(errOut.String(), want) != 1 {
				t.Errorf("stderr = %q, want %q once", errOut.String(), want)
			}
			if got := runner.matching("docker"); len(got) != 0 {
				t.Errorf("docker must not run: %v", got)
			}
			if got := readQueue(t, c); got != stopQueue {
				t.Errorf(".cache-queue = %q, want %q: the stop leaves the queue", got, stopQueue)
			}
		})
	}
}

// A services block that is a null or a single value stops the cache with
// the line of lo env, for a service and for --all, before any pull, as
// Tilt stops on it. Before, the cache read no service from the block: it
// pulled the queue (--all) or the ref of the global registry. Bats twin:
// "image::cache stops on a services block that is null or a single value,
// in both modes".
func TestCacheStopsOnANullOrSingleValueServicesBlock(t *testing.T) {
	for _, tc := range []struct{ name, src string }{
		{"a null", "registry: {endpoint: r.example}\nservices:\n"},
		{"a text", "registry: {endpoint: r.example}\nservices: web\n"},
		{"an alias of a text", "metadata: {s: &s web}\nregistry: {endpoint: r.example}\nservices: *s\n"},
	} {
		for _, all := range []bool{false, true} {
			t.Run(tc.name+" all="+strconv.FormatBool(all), func(t *testing.T) {
				c, runner, _, errOut := testCtx(t)
				writeSpec(t, c, loSpec)
				writeServices(t, c, tc.src)
				seedQueue(t, c, stopQueue)
				runner.handler = pullHandler
				service := "app"
				if all {
					service = ""
				}
				if err := c.Cache(t.Context(), service, false, all); !errors.Is(err, ErrHandled) {
					t.Fatalf("err = %v, want ErrHandled", err)
				}
				if want := "[error] cannot read the merged services config: the services block is null or a single value, and Tilt reads it as a map. Write each service as a key of the services map.\n"; strings.Count(errOut.String(), want) != 1 {
					t.Errorf("stderr = %q, want %q once", errOut.String(), want)
				}
				if got := runner.matching("docker"); len(got) != 0 {
					t.Errorf("docker must not run: %v", got)
				}
				if got := readQueue(t, c); got != stopQueue {
					t.Errorf(".cache-queue = %q, want %q: the stop leaves the queue", got, stopQueue)
				}
			})
		}
	}
}

// The merge keys that lo env refuses stop the cache with the same line,
// for a service and for --all, before any pull. So does a merged text that
// does not parse. envsubst makes one after the yq merge: `tag: $X` with
// X='a: b' gives `tag: a: b`. The bash stops there too, at its first yq
// read, with the parse error of yq (a Go-only row of the deviations
// catalogue in docs/reference/go-migration.md). Bats twins:
// "image::cache stops on the merge keys that lo env refuses, in both
// modes" and "image::cache stops at its first read of a merged text that
// yq cannot parse".
func TestCacheStopsOnTheMergeKeysThatLoEnvRefuses(t *testing.T) {
	t.Setenv("LOK8S_TEST_TAG", "a: b")
	const parse = "[error] cannot read the merged services config ("
	for _, tc := range []struct{ name, src, want string }{
		{"a scalar", "services:\n  app: {<<: 1}\n",
			"[error] cannot read the merged services config: a merge key (<<) has a value that is not a map, an alias of a map or a list of maps. Correct the merge key.\n"},
		{"a cycle", "k: &k\n  <<: *k\nservices:\n  app: {}\n",
			"[error] cannot read the merged services config: the merge keys (<<) form a cycle. Remove the cycle.\n"},
		{"an anchor in a merge list", "services:\n  app: {<<: [&a {image: a.example/x:1}, {build: false}]}\n",
			"[error] cannot read the merged services config: a merge list (<<: [...]) defines the anchor &a, and lo does not read an anchor in a merge list. Define the anchor outside the merge list.\n"},
		{"a text that does not parse", "registry:\n  tag: $LOK8S_TEST_TAG\nservices:\n  app: {}\n", parse},
	} {
		for _, all := range []bool{false, true} {
			name := tc.name + "/app"
			if all {
				name = tc.name + "/all"
			}
			t.Run(name, func(t *testing.T) {
				c, runner, _, errOut := testCtx(t)
				writeSpec(t, c, loSpec)
				writeServices(t, c, tc.src)
				seedQueue(t, c, "app\tq.example/b/app:t\tb\tt\n")
				runner.handler = pullHandler
				service := "app"
				if all {
					service = ""
				}
				if err := c.Cache(t.Context(), service, false, all); !errors.Is(err, ErrHandled) {
					t.Fatalf("err = %v, want ErrHandled", err)
				}
				if !strings.Contains(errOut.String(), tc.want) {
					t.Errorf("stderr = %q, want %q", errOut.String(), tc.want)
				}
				if got := runner.matching("docker"); len(got) != 0 {
					t.Errorf("docker must not run: %v", got)
				}
			})
		}
	}
}
