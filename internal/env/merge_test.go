package env

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// mergeFixture is the text of _merge_fixture in tests/unit/env_test.bats,
// the bats twins of the tests in this file, which run the real yq.
const mergeFixture = `metadata:
  reg: &reg {endpoint: r.example, branch: main, tag: t1}
  def: &def {build: false}
  off: &off {enabled: false, image: off.example/app:0}
  p1: &p1 {image: one.example/app:1}
  p2: &p2 {image: two.example/app:2}
  n: &n {<<: *p2, enabled: true}
registry: {<<: *reg}
defaults: {<<: *def}
services:
  after: {<<: *off, enabled: true}
  before: {enabled: true, <<: *off}
  list: {<<: [*p1, *p2]}
  nested: {<<: *n}
  inline: {<<: {image: in.example/app:3}}
  inlist: {<<: [{image: il.example/app:4}, *p2]}
  quoted: {"<<": *p1}
  bang: {<<: *off, enabled: ! 0}
`

// Tilt reads services.yaml with yaml.v2: a key after << wins (after), a
// key before << loses (before: the merged enabled: false skips it), the
// first map of a merge list wins (list, inlist), a merge in a merged map
// counts (nested), an inline merge map counts (inline), a quoted "<<" is a
// plain key (quoted: no image, so a swap to the cache with the merged
// registry), and `! 0` after << is the text 0 (bang runs). The merged
// defaults.build: false makes every service without an image a swap. Bats
// twin: "env::kustomization reads merge keys as Tilt does".
func TestKustomizationReadsMergeKeysAsTilt(t *testing.T) {
	c, domainDir := kustomizationCtx(t, mergeFixture)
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
		{"after", "off.example/app", "0"},
		{"list", "one.example/app", "1"},
		{"nested", "two.example/app", "2"},
		{"inline", "in.example/app", "3"},
		{"inlist", "il.example/app", "4"},
		{"quoted", "lok8s.cache/main/quoted", "t1"},
		{"bang", "off.example/app", "0"},
	} {
		want := fmt.Sprintf("  - name: lok8s.local/%s\n    newName: %s\n    newTag: \"%s\"\n", row[0], row[1], row[2])
		if !strings.Contains(got, want) {
			t.Errorf("no swap of %s (%q) in the overlay:\n%s", row[0], want, got)
		}
	}
	if strings.Contains(got, "lok8s.local/before") {
		t.Errorf("a swap of before, which the merged enabled: false skips:\n%s", got)
	}
	queue, err := os.ReadFile(filepath.Join(domainDir, "artifacts", ".cache-queue"))
	if err != nil {
		t.Fatal(err)
	}
	if want := "quoted\tr.example/main/quoted:t1\tmain\tt1\n"; string(queue) != want {
		t.Errorf("cache queue = %q, want %q", queue, want)
	}
}

// envDoublingChain is a<n> merging a<n-1> twice, down to a0, and a service
// that merges a<n>: 2^(n+1)-1 map reads for yq. The text of _doubling_chain
// in tests/unit/env_test.bats.
func envDoublingChain(n int) string {
	var b strings.Builder
	b.WriteString("a0: &a0 {x: 1}\n")
	for i := 1; i <= n; i++ {
		fmt.Fprintf(&b, "a%d: &a%d {<<: [*a%d, *a%d]}\n", i, i, i-1, i-1)
	}
	fmt.Fprintf(&b, "services:\n  app: {<<: *a%d}\n", n)
	return b.String()
}

// Before any read, Kustomization stops on a merge value that yaml.v2
// refuses, on a merge cycle (Tilt stops on both), and on a map whose merge
// keys cost the bash twin more than 10000 map reads. It prints one [error]
// line and writes no overlay. Bats twin: "env::kustomization stops on
// merge keys that Tilt refuses or that cost too many reads".
func TestKustomizationStopsOnARefusedMerge(t *testing.T) {
	const value = "[error] cannot read the merged services config: a merge key (<<) has a value that is not a map, an alias of a map or a list of maps. Correct the merge key."
	for _, tc := range []struct{ name, src, want string }{
		{"a scalar", "services:\n  app: {<<: 1}\n", value},
		{"an alias of a list", "l: &l [{x: 1}]\nservices:\n  app: {<<: *l}\n", value},
		{"a cycle", "k: &k\n  <<: *k\nservices:\n  app: {}\n",
			"[error] cannot read the merged services config: the merge keys (<<) form a cycle. Remove the cycle."},
		{"13 doublings", envDoublingChain(13),
			"[error] cannot read the merged services config: the merge keys (<<) of a map need more than 10000 map reads. Merge fewer maps."},
	} {
		t.Run(tc.name, func(t *testing.T) {
			c, domainDir := kustomizationCtx(t, tc.src)
			var errOut bytes.Buffer
			c.ErrOut = &errOut
			if err := c.Kustomization(t.Context(), true, false); !errors.Is(err, ErrHandled) {
				t.Fatalf("err = %v, want ErrHandled", err)
			}
			if !strings.Contains(errOut.String(), tc.want+"\n") {
				t.Errorf("stderr = %q, want %q", errOut.String(), tc.want)
			}
			if _, err := os.Stat(filepath.Join(domainDir, "artifacts", "kustomization.yaml")); !errors.Is(err, os.ErrNotExist) {
				t.Errorf("an overlay was written (stat: %v)", err)
			}
		})
	}
}

// Tilt reads the services block as a map: it stops on a list with entries,
// also through an alias or a merge key. Kustomization stops there too, with
// one [error] line, and writes no overlay. An empty list reads as no
// services, as in Tilt. Bats twin: "env::kustomization stops on a services
// block that is a list".
func TestKustomizationStopsOnAServicesList(t *testing.T) {
	const want = "[error] cannot read the merged services config: the services block is a list, and Tilt reads it as a map. Write each service as a key of the services map.\n"
	for _, tc := range []struct{ name, src string }{
		{"a list", "services:\n  - app\n"},
		{"an alias of a list", "metadata: {l: &l [{app: {}}]}\nservices: *l\n"},
		{"a merge key", "metadata: {b: &b {services: [app]}}\n<<: *b\n"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			c, domainDir := kustomizationCtx(t, tc.src)
			var errOut bytes.Buffer
			c.ErrOut = &errOut
			if err := c.Kustomization(t.Context(), true, false); !errors.Is(err, ErrHandled) {
				t.Fatalf("err = %v, want ErrHandled", err)
			}
			if !strings.Contains(errOut.String(), want) {
				t.Errorf("stderr = %q, want %q", errOut.String(), want)
			}
			if _, err := os.Stat(filepath.Join(domainDir, "artifacts", "kustomization.yaml")); !errors.Is(err, os.ErrNotExist) {
				t.Errorf("an overlay was written (stat: %v)", err)
			}
		})
	}
	t.Run("an empty list", func(t *testing.T) {
		c, domainDir := kustomizationCtx(t, "services: []\n")
		if err := c.Kustomization(t.Context(), true, false); err != nil {
			t.Fatal(err)
		}
		if _, err := os.Stat(filepath.Join(domainDir, "artifacts", "kustomization.yaml")); err != nil {
			t.Errorf("no overlay: %v", err)
		}
	})
}

// Tilt also stops on a services block that is a null or a single value (a
// text, a number, a boolean), also through an alias or a merge key: it
// iterates the block. Kustomization stops there too, with one [error]
// line, writes no overlay, and leaves the cache queue of an earlier run as
// it is. Before, it read no service from the block.
// A file without the key services and an empty map hold no service, as in
// Tilt. Bats twin: "env::kustomization stops on a services block that is
// null or a single value".
func TestKustomizationStopsOnANullOrSingleValueServicesBlock(t *testing.T) {
	const want = "[error] cannot read the merged services config: the services block is null or a single value, and Tilt reads it as a map. Write each service as a key of the services map.\n"
	for _, tc := range []struct{ name, src string }{
		{"a null", "registry: {endpoint: r.example}\nservices:\n"},
		{"a tilde", "services: ~\n"},
		{"a text", "services: web\n"},
		{"an empty text", "services: \"\"\n"},
		{"a number", "services: 1\n"},
		{"a boolean", "services: false\n"},
		{"an alias of a text", "metadata: {s: &s web}\nservices: *s\n"},
		{"an alias of a null", "metadata: {n: &n ~}\nservices: *n\n"},
		{"a merge key", "metadata: {b: &b {services: web}}\n<<: *b\n"},
		{"an inline merge key", "<<: {services: ~}\n"},
		{"a merge list", "metadata: {b: &b {services: ~}}\n<<: [*b]\n"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			c, domainDir := kustomizationCtx(t, tc.src)
			// A queue of an earlier run: the stop leaves it as it is.
			queue := filepath.Join(domainDir, "artifacts", ".cache-queue")
			const seeded = "app\tq.example/b/app:t\tb\tt\n"
			if err := os.MkdirAll(filepath.Dir(queue), 0o755); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(queue, []byte(seeded), 0o644); err != nil {
				t.Fatal(err)
			}
			var errOut bytes.Buffer
			c.ErrOut = &errOut
			if err := c.Kustomization(t.Context(), true, false); !errors.Is(err, ErrHandled) {
				t.Fatalf("err = %v, want ErrHandled", err)
			}
			if errOut.String() != want {
				t.Errorf("stderr = %q, want %q", errOut.String(), want)
			}
			if _, err := os.Stat(filepath.Join(domainDir, "artifacts", "kustomization.yaml")); !errors.Is(err, os.ErrNotExist) {
				t.Errorf("an overlay was written (stat: %v)", err)
			}
			if got, err := os.ReadFile(queue); err != nil || string(got) != seeded {
				t.Errorf(".cache-queue = %q (%v), want %q: the stop leaves the queue", got, err, seeded)
			}
		})
	}
	for _, tc := range []struct{ name, src string }{
		{"no services key", "registry: {endpoint: r.example}\n"},
		{"an empty map", "services: {}\n"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			c, domainDir := kustomizationCtx(t, tc.src)
			if err := c.Kustomization(t.Context(), true, false); err != nil {
				t.Fatal(err)
			}
			if _, err := os.Stat(filepath.Join(domainDir, "artifacts", "kustomization.yaml")); err != nil {
				t.Errorf("no overlay: %v", err)
			}
		})
	}
}

// An anchor that a merge list defines stops Kustomization, with the anchor
// in the line, although yaml.v2 reads the file: the bash twin reverses each
// merge list in the text and would move the anchor. In the first file the
// text does not parse after the reverse, and in the second api reads the
// other &a. The third file names the first of its two anchors. Bats twin:
// "env::kustomization stops on an anchor that a merge list defines".
func TestKustomizationStopsOnAnAnchorInAMergeList(t *testing.T) {
	for _, tc := range []struct{ name, src, anchor string }{
		{"an anchor before its alias", "services:\n  web: {<<: [&a {image: a.example/x:1}, {<<: *a, build: false}]}\n  api: {image: api.example/y:2}\n", "a"},
		{"two anchors of one name", "services:\n  web: {<<: [&a {image: one.example/x:1}, &a {image: two.example/x:2}]}\n  api: {<<: *a}\n", "a"},
		{"two anchors of other names", "services:\n  web: {<<: [{image: &i one.example/x:1}, &b {build: false}]}\n", "i"},
	} {
		want := "[error] cannot read the merged services config: a merge list (<<: [...]) defines the anchor &" + tc.anchor + ", and lo does not read an anchor in a merge list. Define the anchor outside the merge list.\n"
		t.Run(tc.name, func(t *testing.T) {
			c, domainDir := kustomizationCtx(t, tc.src)
			var errOut bytes.Buffer
			c.ErrOut = &errOut
			if err := c.Kustomization(t.Context(), true, false); !errors.Is(err, ErrHandled) {
				t.Fatalf("err = %v, want ErrHandled", err)
			}
			if !strings.Contains(errOut.String(), want) {
				t.Errorf("stderr = %q, want %q", errOut.String(), want)
			}
			if _, err := os.Stat(filepath.Join(domainDir, "artifacts", "kustomization.yaml")); !errors.Is(err, os.ErrNotExist) {
				t.Errorf("an overlay was written (stat: %v)", err)
			}
		})
	}
}

// A merge key in the services block adds the services of its map, as Tilt
// reads the block (yqsem.MapKeysYAML11): web comes from the merge key,
// before api, and no service is named <<. Bats twin: "env::kustomization
// reads the services of a merge key in the services block".
func TestKustomizationReadsTheServicesOfAMergeKey(t *testing.T) {
	c, domainDir := kustomizationCtx(t, `metadata:
  s: &s {web: {image: w.example/web:1}}
services:
  <<: *s
  api: {image: a.example/api:2}
`)
	var errOut bytes.Buffer
	c.ErrOut = &errOut
	if err := c.Kustomization(t.Context(), true, false); err != nil {
		t.Fatalf("%v: %s", err, errOut.String())
	}
	raw, err := os.ReadFile(filepath.Join(domainDir, "artifacts", "kustomization.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	want := "  - name: lok8s.local/web\n    newName: w.example/web\n    newTag: \"1\"\n" +
		"  - name: lok8s.local/api\n    newName: a.example/api\n    newTag: \"2\"\n"
	if !strings.Contains(string(raw), want) {
		t.Errorf("no swaps of web and api (%q) in the overlay:\n%s", want, raw)
	}
	if strings.Contains(string(raw), "lok8s.local/<<") {
		t.Errorf("a service named <<:\n%s", raw)
	}
}

// `lo env services` prints the merged text as the merge wrote it: the
// order of yaml.v2 is only for the reads of Kustomization, and Tilt merges
// that text itself. The fake yq passes the merge through, so this pins
// that the binary changes nothing after the merge. Bats twin (the real
// yq): "env::services keeps the order of a merge list".
func TestServicesKeepsTheOrderOfAMergeList(t *testing.T) {
	const src = "metadata:\n  p1: &p1 {image: one.example/app:1}\n  p2: &p2 {image: two.example/app:2}\nservices:\n  list: {<<: [*p1, *p2]}\n"
	c, _, out, _ := testCtx(t)
	if err := os.WriteFile(filepath.Join(c.Paths.Base, "services.yaml"), []byte(src), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := c.Services(t.Context(), false, false); err != nil {
		t.Fatal(err)
	}
	if out.String() != src {
		t.Errorf("lo env services = %q, want the merged text %q", out.String(), src)
	}
}

// A service that a merge key in the services block adds gets its patches,
// as Tilt reads the block (yqsem.MapKeysYAML11 in generatePatches). Bats
// twin: "env::kustomization reads the patches of a service of a merge key in
// the services block".
func TestKustomizationReadsThePatchesOfAServiceOfAMergeKey(t *testing.T) {
	c, domainDir, errOut := patchesCtx(t, `metadata:
  s: &s
    web:
      patches:
        - target: {name: web.app, kind: Deployment, group: apps}
          patch: |
            - op: add
              path: /metadata/annotations
              value: {patched: "yes"}
services:
  <<: *s
`)
	if err := c.Kustomization(t.Context(), true, false); err != nil {
		t.Fatalf("%v: %s", err, errOut)
	}
	raw, _ := os.ReadFile(filepath.Join(domainDir, "artifacts", "kustomization.yaml"))
	if !strings.Contains(string(raw), "      labelSelector: 'lok8s.dev/name=web'\n") || strings.Contains(string(raw), "<<") {
		t.Errorf("no patch of web, or a service named <<:\n%s", raw)
	}
}

// The patches of an entry can come from a merge key. Bats twin:
// "env::kustomization reads the patches of a merge key".
func TestKustomizationReadsThePatchesOfAMergeKey(t *testing.T) {
	c, domainDir, errOut := patchesCtx(t, `metadata:
  pw: &pw
    patches:
      - target: {name: web.app, kind: Deployment, group: apps}
        patch: |
          - op: add
            path: /metadata/annotations
            value: {patched: "yes"}
services:
  web: {<<: *pw}
`)
	if err := c.Kustomization(t.Context(), true, false); err != nil {
		t.Fatalf("%v: %s", err, errOut)
	}
	raw, _ := os.ReadFile(filepath.Join(domainDir, "artifacts", "kustomization.yaml"))
	if !strings.Contains(string(raw), "      labelSelector: 'lok8s.dev/name=web'\n") {
		t.Errorf("no patch of web:\n%s", raw)
	}
}
