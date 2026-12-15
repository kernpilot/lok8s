package lint

// services_test.go covers the services.yaml checks.

import (
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/testutil"
)

func TestServicesImageRegistryExclusive(t *testing.T) {
	t.Parallel()
	l, base, _, errOut := newLinter(t)
	testutil.WriteFile(t, filepath.Join(base, "services.yaml"),
		"services:\n  app:\n    image: pinned:1\n    registry:\n      endpoint: r\n")

	if l.services() {
		t.Fatal("services() = ok, want error")
	}
	want := "  services.yaml: services.app: 'image' and 'registry' are mutually exclusive"
	if !strings.Contains(errOut.String(), want) {
		t.Errorf("stderr missing %q; got:\n%s", want, errOut.String())
	}
}

// lok8s.yaml reads the fields of a component with `//` in the bash twin
// (lint::lok8s_yaml), so a boolean false is no value: a component with
// name: false and build: False misses both. A quoted "false" is text, so
// the second component passes. defaults.dockerfile and the path of a
// service are text fields that the Tiltfile reads (textField): a boolean
// false there is an error of its own, and the path still resolves to
// ./<name>. Bats twin: "lint::services and lint::lok8s_yaml read a boolean
// false as yq's // does" (tests/unit/lint_services_test.bats).
func TestServicesReadABooleanFalseAsYqDoes(t *testing.T) {
	t.Parallel()
	l, base, _, errOut := newLinter(t)
	testutil.WriteFile(t, filepath.Join(base, "services.yaml"),
		"defaults:\n  dockerfile: false\nservices:\n  app:\n    path: false\n")
	testutil.WriteFile(t, filepath.Join(base, "app", "lok8s.yaml"),
		"components:\n  - name: false\n    build: False\n  - name: \"false\"\n    build: \"false\"\n")

	if l.services() {
		t.Fatal("services() = ok, want the errors of the text fields and of the first component")
	}
	want := "[error]   services.yaml: defaults.dockerfile must be 'service' or 'production', got 'false'\n" +
		"[error]   services.yaml: services.app.path must be a non-empty string, got 'false'\n" +
		"[error]   lok8s.yaml (app): components[0] is missing required 'name'\n" +
		"[error]   lok8s.yaml (app): components[0] is missing required 'build'\n" +
		"[error]   4 services.yaml/lok8s.yaml validation error(s)\n"
	if got := errOut.String(); got != want {
		t.Errorf("stderr:\n%s\nwant:\n%s", got, want)
	}
}

// defaults.dockerfile and services.<name>.path, when the key is there,
// must be text that the Tiltfile can use: dockerfile service or
// production, a path that is not empty. Each other value is one error that
// names the value as yq -r prints it, or "a map" or "a list". Bats twin:
// "lint::services checks defaults.dockerfile and the path of a service as
// text" (tests/unit/lint_services_test.bats).
func TestServicesTextFields(t *testing.T) {
	t.Parallel()
	const count = "[error]   1 services.yaml/lok8s.yaml validation error(s)\n"
	df := func(got string) string {
		return "[error]   services.yaml: defaults.dockerfile must be 'service' or 'production', got " + got + "\n" + count
	}
	path := func(got string) string {
		return "[error]   services.yaml: services.app.path must be a non-empty string, got " + got + "\n" + count
	}
	for _, tc := range []struct {
		name, yaml, want string
	}{
		{"dockerfile service", "defaults:\n  dockerfile: service\n", ""},
		{"dockerfile quoted production", "defaults:\n  dockerfile: \"production\"\n", ""},
		{"dockerfile false", "defaults:\n  dockerfile: false\n", df("'false'")},
		{"dockerfile False", "defaults:\n  dockerfile: False\n", df("'False'")},
		{"dockerfile true", "defaults:\n  dockerfile: true\n", df("'true'")},
		{"dockerfile null", "defaults:\n  dockerfile: null\n", df("'null'")},
		{"dockerfile tilde", "defaults:\n  dockerfile: ~\n", df("'~'")},
		{"dockerfile empty value", "defaults:\n  dockerfile:\n", df("''")},
		{"dockerfile quoted false", "defaults:\n  dockerfile: \"false\"\n", df("'false'")},
		{"dockerfile number", "defaults:\n  dockerfile: 1\n", df("'1'")},
		{"dockerfile map", "defaults:\n  dockerfile: {a: 1}\n", df("a map")},
		{"dockerfile list", "defaults:\n  dockerfile: [service]\n", df("a list")},
		{"dockerfile list with a non-specific tag", "defaults:\n  dockerfile: ! [service]\n", df("a list")},
		{"dockerfile alias", "registry:\n  endpoint: &b service\ndefaults:\n  dockerfile: *b\n", df("'*b'")},
		{"dockerfile non-specific tag", "defaults:\n  dockerfile: ! service\n", ""},
		{"dockerfile non-specific tag on a number", "defaults:\n  dockerfile: ! 1\n", df("'1'")},
		{"dockerfile trailing newline", "defaults:\n  dockerfile: |\n    service\n", df("'service\n'")},
		{"no dockerfile", "defaults:\n  build: true\n", ""},
		{"path", "services:\n  app:\n    path: ./src/app\n", ""},
		{"path quoted false", "services:\n  app:\n    path: \"false\"\n", ""},
		{"path false", "services:\n  app:\n    path: false\n", path("'false'")},
		{"path null", "services:\n  app:\n    path: null\n", path("'null'")},
		{"path empty text", "services:\n  app:\n    path: \"\"\n", path("''")},
		{"path number", "services:\n  app:\n    path: 1\n", path("'1'")},
		{"path yes", "services:\n  app:\n    path: yes\n", path("'yes'")},
		{"path Off", "services:\n  app:\n    path: Off\n", path("'Off'")},
		{"path quoted yes", "services:\n  app:\n    path: \"yes\"\n", ""},
		{"path map", "services:\n  app:\n    path: {a: 1}\n", path("a map")},
		{"path list with a non-specific tag", "services:\n  app:\n    path: ! [./src]\n", path("a list")},
		{"path non-specific tag", "services:\n  app:\n    path: ! ./src\n", ""},
		{"path non-specific tag on a number", "services:\n  app:\n    path: ! 1\n", ""},
		{"path non-specific tag on a quoted number", "services:\n  app:\n    path: ! \"1\"\n", ""},
		{"path yes with a non-specific tag", "services:\n  app:\n    path: ! yes\n", ""},
		{"no path", "services:\n  app:\n    build: true\n", ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			l, base, _, errOut := newLinter(t)
			testutil.WriteFile(t, filepath.Join(base, "services.yaml"), tc.yaml)
			if ok := l.services(); ok != (tc.want == "") {
				t.Errorf("services() = %v, want %v", ok, tc.want == "")
			}
			if got := errOut.String(); got != tc.want {
				t.Errorf("stderr:\n%q\nwant:\n%q", got, tc.want)
			}
		})
	}
}

// services.<name>.dockerfile, when the key is there, must be the text
// service or production, as defaults.dockerfile: the Tiltfile refuses each
// other value. The error names the value as yq -r prints it, or "a map" or
// "a list". The error of defaults.dockerfile comes first, then the errors
// of each service in the order of the file. Bats twin: "lint::services
// checks the dockerfile of a service as text"
// (tests/unit/lint_services_test.bats).
func TestServicesDockerfileText(t *testing.T) {
	t.Parallel()
	const count = "[error]   1 services.yaml/lok8s.yaml validation error(s)\n"
	df := func(got string) string {
		return "[error]   services.yaml: services.app.dockerfile must be 'service' or 'production', got " + got + "\n" + count
	}
	for _, tc := range []struct {
		name, yaml, want string
	}{
		{"service", "services:\n  app:\n    dockerfile: service\n", ""},
		{"quoted production", "services:\n  app:\n    dockerfile: \"production\"\n", ""},
		{"another text", "services:\n  app:\n    dockerfile: prod\n", df("'prod'")},
		{"a file name", "services:\n  app:\n    dockerfile: Dockerfile\n", df("'Dockerfile'")},
		{"false", "services:\n  app:\n    dockerfile: false\n", df("'false'")},
		{"True", "services:\n  app:\n    dockerfile: True\n", df("'True'")},
		{"null", "services:\n  app:\n    dockerfile: null\n", df("'null'")},
		{"tilde", "services:\n  app:\n    dockerfile: ~\n", df("'~'")},
		{"empty value", "services:\n  app:\n    dockerfile:\n", df("''")},
		{"empty text", "services:\n  app:\n    dockerfile: \"\"\n", df("''")},
		{"number", "services:\n  app:\n    dockerfile: 1\n", df("'1'")},
		{"map", "services:\n  app:\n    dockerfile: {a: 1}\n", df("a map")},
		{"list", "services:\n  app:\n    dockerfile: [service]\n", df("a list")},
		{"alias", "services:\n  app:\n    path: &p service\n    dockerfile: *p\n", df("'*p'")},
		{"non-specific tag", "services:\n  app:\n    dockerfile: ! production\n", ""},
		{"trailing newline", "services:\n  app:\n    dockerfile: |\n      service\n", df("'service\n'")},
		{"no dockerfile", "services:\n  app:\n    build: true\n", ""},
		{
			"defaults and two services",
			"defaults:\n  dockerfile: dev\nservices:\n  b:\n    dockerfile: false\n  a:\n    dockerfile: production\n  c:\n    dockerfile: x\n",
			"[error]   services.yaml: defaults.dockerfile must be 'service' or 'production', got 'dev'\n" +
				"[error]   services.yaml: services.b.dockerfile must be 'service' or 'production', got 'false'\n" +
				"[error]   services.yaml: services.c.dockerfile must be 'service' or 'production', got 'x'\n" +
				"[error]   3 services.yaml/lok8s.yaml validation error(s)\n",
		},
		{
			"before the path",
			"services:\n  app:\n    path: \"\"\n    dockerfile: prod\n",
			"[error]   services.yaml: services.app.dockerfile must be 'service' or 'production', got 'prod'\n" +
				"[error]   services.yaml: services.app.path must be a non-empty string, got ''\n" +
				"[error]   2 services.yaml/lok8s.yaml validation error(s)\n",
		},
		{
			"an entry that is an alias",
			"services:\n  a: &e\n    dockerfile: prod\n    path: \"\"\n  b: *e\n",
			"[error]   services.yaml: services.a.dockerfile must be 'service' or 'production', got 'prod'\n" +
				"[error]   services.yaml: services.a.path must be a non-empty string, got ''\n" +
				"[error]   services.yaml: services.b.dockerfile must be 'service' or 'production', got 'prod'\n" +
				"[error]   services.yaml: services.b.path must be a non-empty string, got ''\n" +
				"[error]   4 services.yaml/lok8s.yaml validation error(s)\n",
		},
		{
			"defaults that are an alias",
			"services:\n  a: &d\n    dockerfile: prod\ndefaults: *d\n",
			"[error]   services.yaml: defaults.dockerfile must be 'service' or 'production', got 'prod'\n" +
				"[error]   services.yaml: services.a.dockerfile must be 'service' or 'production', got 'prod'\n" +
				"[error]   2 services.yaml/lok8s.yaml validation error(s)\n",
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			l, base, _, errOut := newLinter(t)
			testutil.WriteFile(t, filepath.Join(base, "services.yaml"), tc.yaml)
			if ok := l.services(); ok != (tc.want == "") {
				t.Errorf("services() = %v, want %v", ok, tc.want == "")
			}
			if got := errOut.String(); got != tc.want {
				t.Errorf("stderr:\n%q\nwant:\n%q", got, tc.want)
			}
		})
	}
}

// A merge key (<<) in a service entry gives the entry the keys of its map,
// as the Tiltfile reads them: lint checks the dockerfile that the merge key
// gives, and names no key <<. Bats twin: "lint::services checks the
// dockerfile that a merge key gives" (tests/unit/lint_services_test.bats).
func TestServicesChecksTheDockerfileOfAMergeKey(t *testing.T) {
	t.Parallel()
	l, base, _, errOut := newLinter(t)
	testutil.WriteFile(t, filepath.Join(base, "services.yaml"),
		"services:\n  a:\n    watch:\n      - &x {dockerfile: prod}\n  b:\n    <<: *x\n")
	if l.services() {
		t.Fatal("services() = ok, want the error of the dockerfile of services.b")
	}
	got := errOut.String()
	if !strings.Contains(got, "services.yaml: services.b.dockerfile must be 'service' or 'production', got 'prod'") ||
		strings.Contains(got, "services.b.<<") ||
		!strings.HasSuffix(got, "[error]   1 services.yaml/lok8s.yaml validation error(s)\n") {
		t.Errorf("stderr:\n%s\nwant the error of the dockerfile of services.b only", got)
	}
}

// lint reads services.yaml through its merge keys (<<) as the Tiltfile reads
// it with yaml.v2: a key after << wins, a merged key wins over a key before
// <<, and in a merge list the first map wins. A key that only a merge key
// gives is checked under the entry that merges it, once for each such
// entry. A merge key in the services block adds the services of its map,
// also for drift. Bats twin: "lint::services and lint::drift read the merge
// keys as Tilt does" (tests/unit/lint_services_test.bats).
func TestServicesReadsTheMergeKeysAsTilt(t *testing.T) {
	t.Parallel()
	l, base, _, errOut := newLinter(t)
	testutil.WriteFile(t, filepath.Join(base, "services.yaml"), strings.Join([]string{
		"registry:",
		"  endpoint: &a {dockerfile: prod, nope: 1, path: ./pa}",
		"  tag: &c {dockerfile: production, image: x:1, odd: 2, path: ./pc}",
		"services:",
		"  <<: {s1: {<<: *c}}",
		"  m:",
		"    <<: [*a, *c]",
		"    build: yes",
		"  n:",
		"    dockerfile: service",
		"    <<: *a",
	}, "\n")+"\n")
	testutil.WriteFile(t, filepath.Join(base, "pa", "Tiltfile"), "# redundant\n")
	testutil.WriteFile(t, filepath.Join(base, "pc", "Tiltfile"), "# redundant\n")
	testutil.WriteFile(t, filepath.Join(base, "Tiltfile"), "docker_build('x', '.')\n")

	if l.services() {
		t.Fatal("services() = ok, want the errors of the merged keys")
	}
	allowed := "' \u2014 allowed: enabled, build, path, namespace, dockerfile, watch, registry, image, patches\n"
	want := "[error]   services.yaml: unknown key 'services.s1.odd" + allowed +
		"[error]   services.yaml: unknown key 'services.m.odd" + allowed +
		"[error]   services.yaml: unknown key 'services.m.nope" + allowed +
		"[error]   services.yaml: services.m.dockerfile must be 'service' or 'production', got 'prod'\n" +
		"[error]   services.yaml: unknown key 'services.n.nope" + allowed +
		"[error]   services.yaml: services.n.dockerfile must be 'service' or 'production', got 'prod'\n" +
		"[error]   6 services.yaml/lok8s.yaml validation error(s)\n"
	if got := errOut.String(); got != want {
		t.Errorf("stderr:\n%s\nwant:\n%s", got, want)
	}

	errOut.Reset()
	l.drift()
	redundant := "/Tiltfile is redundant \u2014 lok8s() reads ./"
	wantDrift := "[warn]   Tiltfile: contains docker_build()/k8s_yaml() while services.yaml declares 3 service(s) \u2014 prefer the 2-line form: load('./.lok8s/tilt/Tiltfile','lok8s'); lok8s()\n" +
		"[warn]   s1: ./pc" + redundant + "pc/lok8s.yaml directly (remove the per-service Tiltfile)\n" +
		"[warn]   m: ./pa" + redundant + "pa/lok8s.yaml directly (remove the per-service Tiltfile)\n" +
		"[warn]   n: ./pa" + redundant + "pa/lok8s.yaml directly (remove the per-service Tiltfile)\n"
	if got := errOut.String(); got != wantDrift {
		t.Errorf("drift stderr:\n%s\nwant:\n%s", got, wantDrift)
	}
}

// A merge key at the top level and in a block gives keys as Tilt reads
// them: lint checks the defaults that the top-level merge key gives, the
// dockerfile that a merge key in defaults gives, and the key that a merge
// key in registry gives. Bats twin: "lint::services reads the merge keys of
// the top level and of the blocks" (tests/unit/lint_services_test.bats).
func TestServicesReadsTheMergeKeysOfTheBlocks(t *testing.T) {
	t.Parallel()
	l, base, _, errOut := newLinter(t)
	testutil.WriteFile(t, filepath.Join(base, "services.yaml"), `<<: {defaults: {build: "yes", <<: {dockerfile: prod}}}
registry:
  <<: {odd: 1}
services: {}
`)
	if l.services() {
		t.Fatal("services() = ok, want the errors of the merged blocks")
	}
	got := errOut.String()
	rest := got
	for _, want := range []string{
		"[error]   services.yaml: unknown key 'registry.odd' ",
		"[error]   services.yaml: defaults.dockerfile must be 'service' or 'production', got 'prod'\n",
		"[error]   services.yaml: defaults.build must be a bool, got 'yes'\n",
		"[error]   3 services.yaml/lok8s.yaml validation error(s)\n",
	} {
		_, after, found := strings.Cut(rest, want)
		if !found {
			t.Fatalf("stderr:\n%s\nwant %q in the order", got, want)
		}
		rest = after
	}
	if n := strings.Count(got, "[error]"); n != 4 {
		t.Errorf("stderr:\n%s\nwant 4 lines", got)
	}
}

// An alias path reads as the value that it names, as Tilt reads it: lint
// checks the lok8s.yaml there, and drift reads its Tiltfile. lint names the
// alias path itself an error, as yq -r prints it (*p: no text), in both
// trees. Bats twin: "lint::services and lint::drift read an alias path as
// Tilt does" (tests/unit/lint_services_test.bats).
func TestServicesReadsAnAliasPathAsTilt(t *testing.T) {
	t.Parallel()
	l, base, _, errOut := newLinter(t)
	testutil.WriteFile(t, filepath.Join(base, "services.yaml"),
		"registry:\n  endpoint: &p ./src\nservices:\n  a:\n    path: *p\n")
	testutil.WriteFile(t, filepath.Join(base, "src", "lok8s.yaml"), "kind: App\nbuild:\n  context: .\n")
	testutil.WriteFile(t, filepath.Join(base, "src", "Tiltfile"), "# redundant\n")

	if l.services() {
		t.Fatal("services() = ok, want the errors of the alias path and of src/lok8s.yaml")
	}
	got := errOut.String()
	for _, want := range []string{
		"[error]   services.yaml: services.a.path must be a non-empty string, got '*p'\n",
		"[error]   lok8s.yaml (a): unknown key 'kind' ",
	} {
		if !strings.Contains(got, want) {
			t.Errorf("stderr:\n%s\nwant %q", got, want)
		}
	}
	if !strings.HasSuffix(got, "[error]   2 services.yaml/lok8s.yaml validation error(s)\n") {
		t.Errorf("stderr:\n%s\nwant 2 errors", got)
	}

	errOut.Reset()
	l.drift()
	if got := errOut.String(); !strings.Contains(got, "[warn]   a: ./src/Tiltfile is redundant ") || strings.Contains(got, "*p") {
		t.Errorf("drift stderr:\n%s\nwant the Tiltfile of ./src", got)
	}
}

// The merge keys (<<) that Tilt refuses (a merge value that is not a map,
// an alias of a map or a list of maps, and a merge cycle), a map whose
// merge keys cost more than 10000 map reads, and an anchor that a merge
// list defines: services prints one error and checks nothing else in
// services.yaml, and drift warns about nothing. The line names the first
// anchor in file order. A merge key that reads itself is a merge cycle:
// its alias names the map that holds it, or a map with an alias of an
// anchor around the merge key, also through an alias of an earlier map,
// and also for a key "<<" in quotes. Bats twin: "lint::services refuses
// the merge keys that Tilt refuses, and lint::drift skips them"
// (tests/unit/lint_services_test.bats).
func TestServicesRefusesTheMergeKeys(t *testing.T) {
	t.Parallel()
	var chain strings.Builder
	chain.WriteString("a0: &a0 {x: 1}")
	for i := 1; i <= 13; i++ {
		prev := "*a" + strconv.Itoa(i-1)
		chain.WriteString("\na" + strconv.Itoa(i) + ": &a" + strconv.Itoa(i) + " {<<: [" + prev + ", " + prev + "]}")
	}
	for _, tc := range []struct{ name, file, want string }{
		{"a merge value that is not a map", "services:\n  app: {<<: [1]}\n",
			"a merge key (<<) in services.yaml has a value that is not a map, an alias of a map or a list of maps, so lo lint does not check services.yaml. Correct the merge key."},
		{"a merge value that is not a map, and a second document", "services:\n  app: {<<: [1]}\n---\nx: 1\n",
			"a merge key (<<) in services.yaml has a value that is not a map, an alias of a map or a list of maps, so lo lint does not check services.yaml. Correct the merge key."},
		{"a cycle", "k: &k\n  <<: *k\nservices:\n  app: {}\n",
			"the merge keys (<<) in services.yaml form a cycle, so lo lint does not check services.yaml. Remove the cycle."},
		{"13 doublings", chain.String() + "\nservices:\n  app: {<<: *a13}\n",
			"the merge keys (<<) in services.yaml need more than 10000 map reads, so lo lint does not check services.yaml. Merge fewer maps."},
		{"an anchor before its alias in a merge list", "services:\n  web: {<<: [&a {image: a.example/x:1}, {<<: *a, build: false}]}\n  api: {image: api.example/y:2}\n", "a merge list (<<: [...]) in services.yaml defines the anchor &a, so lo lint does not check services.yaml. Define the anchor outside the merge list."},
		{"two anchors of one name in a merge list", "services:\n  web: {<<: [&a {image: one.example/x:1}, &a {image: two.example/x:2}]}\n  api: {<<: *a}\n", "a merge list (<<: [...]) in services.yaml defines the anchor &a, so lo lint does not check services.yaml. Define the anchor outside the merge list."},
		{"two anchors of other names in a merge list", "services:\n  web: {<<: [{image: &i one.example/x:1}, &b {build: false}]}\n", "a merge list (<<: [...]) in services.yaml defines the anchor &i, so lo lint does not check services.yaml. Define the anchor outside the merge list."},
		{"a merge key in its own anchor", "services: &s\n  app: {<<: *s}\n", "the merge keys (<<) in services.yaml form a cycle, so lo lint does not check services.yaml. Remove the cycle."},
		{"a list item in its own anchor", "services: &s\n  app: {<<: [*s]}\n", "the merge keys (<<) in services.yaml form a cycle, so lo lint does not check services.yaml. Remove the cycle."},
		{"a merged map with an alias of an anchor around it", "services: &s\n  app: &a {x: *s}\n  web: {<<: *a}\n", "the merge keys (<<) in services.yaml form a cycle, so lo lint does not check services.yaml. Remove the cycle."},
		{"through an alias of an earlier map", "services: &s\n  v: &v {y: *s}\n  app: &a {z: *v}\n  web: {<<: *a}\n", "the merge keys (<<) in services.yaml form a cycle, so lo lint does not check services.yaml. Remove the cycle."},
		{"a key << in quotes", "services: &s\n  app: {\"<<\": *s}\n", "the merge keys (<<) in services.yaml form a cycle, so lo lint does not check services.yaml. Remove the cycle."},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			l, base, _, errOut := newLinter(t)
			testutil.WriteFile(t, filepath.Join(base, "services.yaml"), tc.file)
			testutil.WriteFile(t, filepath.Join(base, "Tiltfile"), "docker_build('x', '.')\n")
			if l.services() {
				t.Fatal("services() = ok, want the error of the merge keys")
			}
			want := "[error]   " + tc.want + "\n[error]   1 services.yaml/lok8s.yaml validation error(s)\n"
			if got := errOut.String(); got != want {
				t.Errorf("stderr:\n%s\nwant:\n%s", got, want)
			}
			errOut.Reset()
			l.drift()
			if got := errOut.String(); got != "" {
				t.Errorf("drift stderr:\n%s\nwant none", got)
			}
		})
	}
}

// An anchor whose value holds an alias of itself: yaml.v2, which Tilt
// reads services.yaml with, stops on the file ("anchor 'x' value contains
// itself"). Each such anchor is one error, in the order of the document,
// also for an alias in a key and for an anchor on the whole document, and
// lint goes on with the other checks. An alias after an inner anchor of
// the same name, and an alias of an earlier anchor, are no error, also
// when the alias is the next node after the anchored node. A merge
// key that does not read itself does not stop lint: a merge key outside
// the anchor, a merge key of an earlier map, and an inline merge map.
// Bats twin: "lint::services refuses an anchor whose value holds an alias
// of itself" (tests/unit/lint_services_test.bats).
func TestServicesRefusesAnAliasThatContainsItself(t *testing.T) {
	t.Parallel()
	self := func(a string) string {
		return "the value of the anchor &" + a + " holds the alias *" + a + ", and Tilt stops on such a file (anchor '" + a + "' value contains itself). Remove the alias."
	}
	for _, tc := range []struct {
		name, yaml string
		errs       []string
	}{
		{"a watch list", "services:\n  app:\n    watch: &w [*w]\n", []string{self("w")}},
		{"a registry", "registry: &r {endpoint: *r}\n", []string{self("r")}},
		{"two anchors, one in the other", "metadata: {a: &a [&b [*b], *a]}\n", []string{self("a"), self("b")}},
		{"a key", "metadata: {d: &d {*d: 1}}\n", []string{self("d")}},
		{"two aliases of one anchor", "metadata: {w: &w [*w, {x: *w}]}\n", []string{self("w")}},
		{"two anchors in the order of the document", "metadata: {z: &z [*z], a: &a [*a]}\n", []string{self("z"), self("a")}},
		{"two nodes with one anchor name", "metadata: {a: &x [*x], b: &x [*x]}\n", []string{self("x")}},
		{"the whole document", "&r\nmetadata: {self: *r}\n", []string{self("r")}},
		{"with another error", "registry:\n  parallel: &p [*p]\n", []string{self("p"), "registry.parallel must be a non-negative integer in digits, got a list"}},
		{"an inner anchor of the same name", "metadata: {c: &c {k: &c [1], j: *c}}\n", nil},
		{"an alias of an earlier anchor", "metadata: {x: &x [1], y: [*x, *x]}\n", nil},
		{"an alias right after the anchored node", "metadata: {l: [&a [1], *a]}\n", nil},
		{"a merge key outside the anchor", "metadata: {s: &s {a: &a {x: *s}}, m: {<<: *a}}\n", []string{self("s")}},
		{"a merge key of an earlier map", "metadata: {m: &m {k: 1}, s: &s {x: *s, w: {<<: *m}}}\n", []string{self("s")}},
		{"an inline merge map", "metadata: {s: &s {w: {<<: {y: *s}}}}\n", []string{self("s")}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			var wantB strings.Builder
			for _, e := range tc.errs {
				wantB.WriteString("[error]   services.yaml: " + e + "\n")
			}
			if len(tc.errs) > 0 {
				wantB.WriteString("[error]   " + strconv.Itoa(len(tc.errs)) + " services.yaml/lok8s.yaml validation error(s)\n")
			}
			want := wantB.String()
			l, base, _, errOut := newLinter(t)
			testutil.WriteFile(t, filepath.Join(base, "services.yaml"), tc.yaml)
			if ok := l.services(); ok != (want == "") {
				t.Errorf("services() = %v, want %v", ok, want == "")
			}
			if got := errOut.String(); got != want {
				t.Errorf("stderr:\n%q\nwant:\n%q", got, want)
			}
		})
	}
}

// A per-service lok8s.yaml with an anchor whose value holds an alias of
// itself: Tilt stops on it as on such a services.yaml. Each such anchor is
// one error, in the order of the document, and lint checks nothing else in
// that file (an unknown key here). The same file without the alias gets
// the error of the key, and an alias of an earlier anchor is no error. A
// map with a key twice stops the file before this check, also when an
// anchor of itself comes first: yq keeps one entry of the key, so the
// bash twin would not see the others (the merge key of the eighth row
// sends its reads into a recursion). Bats twin: "lint::lok8s_yaml refuses
// an anchor whose value holds an alias of itself, and checks nothing else
// in the file"
// (tests/unit/lint_services_test.bats).
func TestLok8sYAMLRefusesAnAliasThatContainsItself(t *testing.T) {
	t.Parallel()
	self := func(a string) string {
		return "lok8s.yaml (app): the value of the anchor &" + a + " holds the alias *" + a + ", and Tilt stops on such a file (anchor '" + a + "' value contains itself). Remove the alias."
	}
	for _, tc := range []struct {
		name, yaml string
		errs       []string
	}{
		{"a watch list", "build: &b {context: ., watch: [*b]}\n", []string{self("b")}},
		{"a merge key that reads its own map", "components:\n  - &c\n    <<: *c\n    name: x\n    build: {context: .}\n", []string{self("c")}},
		{"two anchors", "build: &b {context: ., watch: [*b]}\nports: &p [*p]\n", []string{self("b"), self("p")}},
		{"no other check of the file", "kind: App\nbuild: &b {watch: [*b]}\n", []string{self("b")}},
		{"the other checks without the alias", "kind: App\nbuild: {context: .}\n", []string{"lok8s.yaml (app): unknown key 'kind' \u2014 allowed: build, ports, links, workloads, tilt, components"}},
		{"an alias of an earlier anchor", "build: &b {context: .}\nlinks: [*b]\n", nil},
		{"a key twice before an anchor of itself", "build: &b {watch: [*b]}\nbuild: {context: .}\n", []string{"the top-level map in lok8s.yaml (app) has the key 'build' twice (the second one at line 2), so lo lint does not check lok8s.yaml (app). Write each key once."}},
		{"two merge keys in a map that reads itself", "components:\n  - &c {<<: *c, <<: {}, name: x}\n", []string{"the map components.0 in lok8s.yaml (app) has the key '<<' twice (the second one at line 2), so lo lint does not check lok8s.yaml (app). Write one merge key with a list that puts the later map first: '<<: *a' and '<<: *b' become '<<: [*b, *a]'."}},
		{"a key twice after an anchor of itself", "build: &b {watch: [*b]}\nports: [1]\nports: [2]\n", []string{"the top-level map in lok8s.yaml (app) has the key 'ports' twice (the second one at line 3), so lo lint does not check lok8s.yaml (app). Write each key once."}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			var wantB strings.Builder
			for _, e := range tc.errs {
				wantB.WriteString("[error]   " + e + "\n")
			}
			if len(tc.errs) > 0 {
				wantB.WriteString("[error]   " + strconv.Itoa(len(tc.errs)) + " services.yaml/lok8s.yaml validation error(s)\n")
			}
			want := wantB.String()
			l, base, _, errOut := newLinter(t)
			testutil.WriteFile(t, filepath.Join(base, "services.yaml"), "services:\n  app: {}\n")
			testutil.WriteFile(t, filepath.Join(base, "app", "lok8s.yaml"), tc.yaml)
			if ok := l.services(); ok != (want == "") {
				t.Errorf("services() = %v, want %v", ok, want == "")
			}
			if got := errOut.String(); got != want {
				t.Errorf("stderr:\n%q\nwant:\n%q", got, want)
			}
		})
	}
}

// A per-service lok8s.yaml as Tilt reads it with read_yaml (lok8sRead):
// through the merge keys in the order of yaml.v2 (a merge list from its
// first map, a later entry over an earlier one, a key << with a tag as a
// key), through an alias, and the one document that is not null. A merge
// key that Tilt refuses, a merge list that defines an anchor, a map with a
// key twice, more than one document that is not null, and a merge chain
// that doubles 13 times (more map reads than the bound, as in
// services.yaml) are each one error, and lint checks nothing else in that
// file. A key twice comes first, in each document of the file (the first
// one in the order of the file, also before a NUL character in a key of a
// later document): before an alias of an anchor in another document and
// before the count of the documents. Then each alias name of an anchor in
// another document is one error, before the count of the documents. An
// alias of an anchor in its own document after a null document is no
// problem. A map with the tag !!null is a null document, and its own keys
// are not checked, but the maps in it are: yq reads such a root as a list
// of the keys and the values in it. A component without a name is named by
// its index. The last row: Tilt stops on a document that does not parse,
// but lint has no check of the YAML syntax, and both twins read the
// documents before it. Bats twin:
// "lint::lok8s_yaml reads the file as Tilt reads it"
// (tests/unit/lint_services_test.bats).
//
// A key that is a map or a list is one error after a key twice, in each
// document of the file, also in a document that is a map with the tag
// !!null (complexKeyProblem), and before the count of the documents. When
// no document is left that is not null, lint reads the first document that
// is not empty, as the bash twin reads the document 0 of yq: the keys of a
// map with the tag !!null, each key once, and no key of a null, of a
// document !!null or of a list.
// An empty document with an anchor is not empty there: yq gives it as the
// document 0. The key checks do not read a document that is an alias: its
// anchor is in another document, and lint names that alias. A key that is
// a map or a list comes before such an alias.
func TestLok8sYAMLReadsTheFileAsTilt(t *testing.T) {
	t.Parallel()
	const (
		docs   = "lok8s.yaml (app): the file has more than one YAML document that is not null, and Tilt stops on such a file (expected a yaml document but found a yaml stream). Keep one document."
		noName = "lok8s.yaml (app): components[0] is missing required 'name'"
		foo    = "lok8s.yaml (app): unknown key 'foo' \u2014 allowed: build, ports, links, workloads, tilt, components"
		// noBuild: the problem of a file with no build and no components.
		noBuild = "lok8s.yaml (app): 'build' is required (or use 'components')"
	)
	twice := func(line int) string {
		return "the top-level map in lok8s.yaml (app) has the key 'build' twice (the second one at line " + strconv.Itoa(line) + "), so lo lint does not check lok8s.yaml (app). Write each key once."
	}
	complexKey := func(line int) string {
		return "a key in lok8s.yaml (app) at line " + strconv.Itoa(line) + " is a map or a list, and Tilt stops on such a key (invalid map key), so lo lint does not check lok8s.yaml (app). Write the key as text."
	}
	foreign := func(a string) string {
		return "lok8s.yaml (app): the alias *" + a + " names an anchor of another YAML document, and Tilt stops on such a file (unknown anchor '" + a + "' referenced). Put the anchor in the document of the alias."
	}
	for _, tc := range []struct {
		name, yaml string
		errs       []string
	}{
		{"a merge key gives the top-level keys", "<<: {components: [{name: x}]}\nlinks: []\n", []string{"lok8s.yaml (app): components[x] is missing required 'build'"}},
		{"a merge chain that doubles 13 times", mergeChain(13) + "build: {<<: *a13}\n", []string{"the merge keys (<<) in lok8s.yaml (app) need more than 10000 map reads, so lo lint does not check lok8s.yaml (app). Merge fewer maps."}},
		{"a component from a merge key", "components:\n  - <<: {name: x, build: {context: .}}\n", nil},
		{"a merge list: the first map wins", "components:\n  - <<: [{name: x}, {name: \"\"}]\n    build: {context: .}\n", nil},
		{"a merge list: the first map wins, also with no name", "components:\n  - <<: [{name: \"\"}, {name: x}]\n",
			[]string{noName, "lok8s.yaml (app): components[0] is missing required 'build'"}},
		{"a merge key after a key wins", "components:\n  - name: \"\"\n    <<: {name: x}\n    build: {context: .}\n", nil},
		{"a key after a merge key wins", "components:\n  - <<: {name: x}\n    name: \"\"\n    build: {context: .}\n", []string{noName}},
		{"a key << with a tag is a key", "build: {context: .}\n! <<: {links: []}\n",
			[]string{"lok8s.yaml (app): unknown key '<<' \u2014 allowed: build, ports, links, workloads, tilt, components"}},
		{"components through an alias", "workloads: &c [{name: x}]\ncomponents: *c\n", []string{"lok8s.yaml (app): components[x] is missing required 'build'"}},
		{"a component without a name: its index", "components:\n  - kind: x\n    build: {context: .}\n",
			[]string{noName, "lok8s.yaml (app): components[0].kind unknown \u2014 allowed: name, build, ports, workloads, links"}},
		{"a merge value that is not a map", "<<: 1\nbuild: {context: .}\n",
			[]string{"a merge key (<<) in lok8s.yaml (app) has a value that is not a map, an alias of a map or a list of maps, so lo lint does not check lok8s.yaml (app). Correct the merge key."}},
		{"a merge list that defines an anchor", "<<: [&a {build: {context: .}}]\n",
			[]string{"a merge list (<<: [...]) in lok8s.yaml (app) defines the anchor &a, so lo lint does not check lok8s.yaml (app). Define the anchor outside the merge list."}},
		{"a key twice", "build: {context: .}\nbuild: {context: x}\n",
			[]string{"the top-level map in lok8s.yaml (app) has the key 'build' twice (the second one at line 2), so lo lint does not check lok8s.yaml (app). Write each key once."}},
		{"two documents", "build: {context: .}\n---\nkind: App\n", []string{docs}},
		{"two documents before an anchor of itself", "build: &b {watch: [*b]}\n---\nkind: App\n", []string{docs}},
		{"a key twice in the first of two documents", "build: {context: .}\nbuild: {context: x}\n---\nkind: App\n", []string{twice(2)}},
		{"a key twice in the second of two documents", "build: {context: .}\n---\nkind: App\nkind: x\n",
			[]string{"the top-level map in lok8s.yaml (app) has the key 'kind' twice (the second one at line 4), so lo lint does not check lok8s.yaml (app). Write each key once."}},
		{"a key twice over the entry of an anchor", "build: &a {context: .}\nbuild: {context: x}\nworkloads: [*a]\n", []string{twice(2)}},
		{"a key twice over the entry of an anchor in a map", "components:\n  - build: &a {context: .}\n    build: {context: x}\n    name: x\nworkloads: [*a]\n",
			[]string{"the map components.0 in lok8s.yaml (app) has the key 'build' twice (the second one at line 3), so lo lint does not check lok8s.yaml (app). Write each key once."}},
		{"a key twice over the entry of an anchor after a null document", "~\n---\nbuild: &a {context: .}\nbuild: {context: x}\nworkloads: [*a]\n", []string{twice(4)}},
		{"a key twice over the entry of an alias of another document", "&a ~\n---\nbuild: *a\nbuild: {context: .}\n", []string{twice(4)}},
		{"an alias of an anchor in a null document", "&a ~\n---\nbuild: *a\n", []string{foreign("a")}},
		{"a document that is an alias of a null document", "&n ~\n---\nbuild: {context: .}\n---\n*n\n", []string{foreign("n")}},
		{"aliases of anchors in two other documents", "&a ~\n---\n&b ~\n---\nbuild: *a\nlinks: *b\nports: *a\n", []string{foreign("a"), foreign("b")}},
		{"an alias of the document before it", "build: &a {context: .}\n---\n*a\n", []string{foreign("a")}},
		{"an alias of an anchor in its own document after a null document", "~\n---\nbuild: &a {context: .}\nworkloads: [*a]\n", nil},
		{"null documents around the document", "~\n---\nbuild: {context: .}\n---\n# a comment\n", nil},
		{"two separators before the document", "---\n---\nbuild: {context: .}\n", nil},
		{"a key twice after a null document", "~\n---\nbuild: {context: .}\nbuild: {context: .}\n",
			[]string{"the top-level map in lok8s.yaml (app) has the key 'build' twice (the second one at line 4), so lo lint does not check lok8s.yaml (app). Write each key once."}},
		{"an anchor of itself after a null document", "~\n---\nbuild: &b {context: ., watch: [*b]}\n",
			[]string{"lok8s.yaml (app): the value of the anchor &b holds the alias *b, and Tilt stops on such a file (anchor 'b' value contains itself). Remove the alias."}},
		{"an anchor of itself after two ---", "---\n---\nbuild: &b {context: ., watch: [*b]}\n",
			[]string{"lok8s.yaml (app): the value of the anchor &b holds the alias *b, and Tilt stops on such a file (anchor 'b' value contains itself). Remove the alias."}},
		{"a key twice after an anchor of itself after a null document", "~\n---\nbuild: &b {watch: [*b]}\nports: [1]\nports: [2]\n",
			[]string{"the top-level map in lok8s.yaml (app) has the key 'ports' twice (the second one at line 5), so lo lint does not check lok8s.yaml (app). Write each key once."}},
		{"a merge value that is not a map after a null document", "~\n---\n<<: 1\nbuild: {context: .}\n",
			[]string{"a merge key (<<) in lok8s.yaml (app) has a value that is not a map, an alias of a map or a list of maps, so lo lint does not check lok8s.yaml (app). Correct the merge key."}},
		{"a key twice in each of two documents", "build: {context: .}\nbuild: {context: x}\n---\nkind: App\nkind: x\n", []string{twice(2)}},
		{"a key twice before a NUL character in a key of the next document", "build: {context: .}\nbuild: {context: x}\n---\nm: {\"a\\0b\": 1, \"a\\0b\": 2}\n", []string{twice(2)}},
		{"a NUL character in a key of the second document", "build: {context: .}\n---\nm: {\"a\\0b\": 1, \"a\\0b\": 2}\n",
			[]string{"a map in lok8s.yaml (app) has a key twice (the second one at line 3). The key or the path of the map holds a NUL character, so lo lint does not check lok8s.yaml (app). Write each key once."}},
		{"a key twice in a document that is a map with the tag !!null", "!!null {links: 1, links: 2}\n---\nbuild: {context: .}\n", nil},
		{"a key twice in a map in a document that is a map with the tag !!null", "!!null {m: {a: 1, a: 2}}\n---\nbuild: {context: .}\n",
			[]string{"the map m in lok8s.yaml (app) has the key 'a' twice (the second one at line 1), so lo lint does not check lok8s.yaml (app). Write each key once."}},
		{"a key twice in a map in a document that is a list with the tag !!null", "!!null [{a: 1, a: 2}]\n---\nbuild: {context: .}\n",
			[]string{"the map 0 in lok8s.yaml (app) has the key 'a' twice (the second one at line 1), so lo lint does not check lok8s.yaml (app). Write each key once."}},
		{"a key twice in a key of a document that is a map with the tag !!null", "!!null {{a: 1, a: 2}: x}\n---\nbuild: {context: .}\n",
			[]string{"the map in a key of the top-level map in lok8s.yaml (app) has the key 'a' twice (the second one at line 1), so lo lint does not check lok8s.yaml (app). Write each key once."}},
		{"a key that is a map", "build: {context: .}\n{a: 1}: x\n", []string{complexKey(2)}},
		{"a key that is a list after a null document", "~\n---\nbuild: {context: .}\n[a]: x\n", []string{complexKey(4)}},
		{"a key that is a list before the count of the documents", "build: {context: .}\n---\n[a]: x\n", []string{complexKey(3)}},
		{"a key that is a list in a document that is a map with the tag !!null", "!!null {[a]: x}\n---\nbuild: {context: .}\n", []string{complexKey(1)}},
		{"a key twice before a key that is a map", "build: {context: .}\nbuild: {context: x}\n{a: 1}: x\n", []string{twice(2)}},
		{"a key that is a map before an alias of another document", "build: {context: .}\nx: &q 1\n---\n{a: 1}: *q\n", []string{complexKey(4)}},
		{"a document that is an alias of a map with a key that is a list", "x: &a !!null {[k]: 1}\nbuild: {context: .}\n---\n*a\n", []string{foreign("a")}},
		{"a document that is an alias of a map with a key twice", "x: !!null {y: &a {k: 1, k: 2}}\nbuild: {context: .}\n---\n*a\n", []string{foreign("a")}},
		{"the only document is a map with the tag !!null", "!!null {build: {context: .}, foo: 1}\n", []string{foo}},
		{"the only document is a map with the tag !!null after an empty document", "---\n---\n!!null {build: {context: .}, foo: 1}\n", []string{foo}},
		{"a key twice in the only document, a map with the tag !!null", "!!null {build: {context: .}, foo: 1, foo: 2}\n", []string{foo}},
		{"a key twice in the only document, a map with the tag !!null, with components", "!!null {components: [{name: x, build: {context: .}}], foo: 1, foo: 2}\n", []string{foo}},
		{"a null document before a map with the tag !!null", "~\n---\n!!null {build: {context: .}, foo: 1}\n", []string{noBuild}},
		{"a document !!null before a map with the tag !!null", "!!null\n---\n!!null {build: {context: .}, foo: 1}\n", []string{noBuild}},
		{"an empty document with an anchor before a map with the tag !!null", "--- &a\n---\n!!null {build: {context: .}}\n", []string{noBuild}},
		{"an empty document with an anchor before the document", "--- &a\n---\nbuild: {context: .}\n", nil},
		{"the only document is a list with the tag !!null", "!!null [{build: {context: .}}]\n", []string{noBuild}},
		{"the documents before one that does not parse", "build: {context: .}\n---\n{bad: [\n", nil},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			var wantB strings.Builder
			for _, e := range tc.errs {
				wantB.WriteString("[error]   " + e + "\n")
			}
			if len(tc.errs) > 0 {
				wantB.WriteString("[error]   " + strconv.Itoa(len(tc.errs)) + " services.yaml/lok8s.yaml validation error(s)\n")
			}
			want := wantB.String()
			l, base, _, errOut := newLinter(t)
			testutil.WriteFile(t, filepath.Join(base, "services.yaml"), "services:\n  app: {}\n")
			testutil.WriteFile(t, filepath.Join(base, "app", "lok8s.yaml"), tc.yaml)
			if ok := l.services(); ok != (want == "") {
				t.Errorf("services() = %v, want %v", ok, want == "")
			}
			if got := errOut.String(); got != want {
				t.Errorf("stderr:\n%q\nwant:\n%q", got, want)
			}
		})
	}
}

// A document end marker (`...`) before more text: yq starts a new
// document there, and yaml.v3 stops with a parse error and keeps the
// documents before it, so the twins read other documents (a row of the
// deviations catalogue in docs/reference/go-migration.md). Each twin holds
// its own reads: here the document before the marker. Bats twin:
// "lint::lok8s_yaml and a document end marker"
// (tests/unit/lint_services_test.bats).
func TestLok8sYAMLDocumentEndMarker(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct{ name, yaml, want string }{
		{"a document after the marker", "build: {context: .}\n...\nkind: App\n", ""},
		{"a null document before the marker", "~\n...\nbuild: {context: .}\n",
			"[error]   lok8s.yaml (app): 'build' is required (or use 'components')\n[error]   1 services.yaml/lok8s.yaml validation error(s)\n"},
		{"the marker at the end", "build: {context: .}\n...\n", ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			l, base, _, errOut := newLinter(t)
			testutil.WriteFile(t, filepath.Join(base, "services.yaml"), "services:\n  app: {}\n")
			testutil.WriteFile(t, filepath.Join(base, "app", "lok8s.yaml"), tc.yaml)
			if ok := l.services(); ok != (tc.want == "") {
				t.Errorf("services() = %v, want %v", ok, tc.want == "")
			}
			if got := errOut.String(); got != tc.want {
				t.Errorf("stderr:\n%q\nwant:\n%q", got, tc.want)
			}
		})
	}
}

// drift reads the components of a per-service lok8s.yaml as lint does
// (lok8sRead): a name from a merge key, a name from the first map of a
// merge list (yq reads the last one), components from a merge key and
// through an alias, and the document after a null document. A file with
// two documents that are not null counts as no components, so drift checks
// the label of the service name, and so does a file with a merge chain that
// doubles 13 times. The route names are the lines of yq -r
// '.components[].name' (componentRouteNames): "null" for a component
// without a name and for a null component, ~ for a name ~, no line for a
// scalar component, and no line after a component that is a list. Each
// row gives the names of all the label warnings of drift, in their order.
// Bats twin:
// "lint::drift reads the components of a lok8s.yaml as Tilt reads them"
// (tests/unit/lint_services_test.bats).
func TestDriftReadsTheComponentsAsTilt(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct {
		name, lok8s string
		labels      []string
	}{
		{"a name from a merge key", "components:\n  - <<: {name: api, build: {context: .}}\n", nil},
		{"a name from the first map of a merge list", "components:\n  - <<: [{name: api, build: {context: .}}, {name: web}]\n", nil},
		{"components from a merge key", "<<: {components: [{name: api, build: {context: .}}]}\n", nil},
		{"the document after a null document", "~\n---\ncomponents:\n  - {name: api, build: {context: .}}\n", nil},
		{"components through an alias", "workloads: &c [{name: api, build: {context: .}}]\ncomponents: *c\n", nil},
		{"two documents", "components:\n  - {name: api, build: {context: .}}\n---\nx: 1\n", []string{"app"}},
		{"a merge chain that doubles 13 times", mergeChain(13) + "components: [{<<: *a13, name: api, build: {context: .}}]\n", []string{"app"}},
		{"a component without a name", "components:\n  - {build: {context: .}}\n", []string{"null"}},
		{"a name ~", "components:\n  - {name: ~, build: {context: .}}\n", []string{"~"}},
		{"a null component", "components:\n  - ~\n  - {name: api, build: {context: .}}\n", []string{"null"}},
		{"a scalar component", "components:\n  - x\n  - {name: web, build: {context: .}}\n", []string{"web"}},
		{"a component that is a list", "components:\n  - [a]\n  - {name: web, build: {context: .}}\n", nil},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			l, base, _, errOut := newLinter(t)
			testutil.WriteFile(t, filepath.Join(base, "services.yaml"), "services:\n  app: {}\n")
			testutil.WriteFile(t, filepath.Join(base, "app", "lok8s.yaml"), tc.lok8s)
			testutil.WriteFile(t, filepath.Join(base, "app", "deploy", "d.yaml"), "metadata:\n  labels:\n    lok8s.dev/name: api\n")
			l.drift()
			var got []string
			for line := range strings.Lines(errOut.String()) {
				if !strings.Contains(line, "will silently drop these manifests") {
					continue
				}
				_, rest, _ := strings.Cut(line, "no 'lok8s.dev/name: ")
				name, _, _ := strings.Cut(rest, "' label found in ")
				got = append(got, name)
			}
			if !slices.Equal(got, tc.labels) {
				t.Errorf("stderr:\n%s\nlabel warnings %q, want %q", errOut.String(), got, tc.labels)
			}
		})
	}
}

// A map with two keys of the same text stops lint before the merge keys:
// yq keeps one entry of the text, so the bash twin would not see the
// others. The text of a key is its Value (also `1` and "1", `x` and
// ! x, two merge keys, and no text for two keys that are lists). The
// problem names the first such map in the order of the file, its path,
// the key and the line of its second entry. The depth of the path and the
// side of the walk (a key or a value) select the name of a map with no
// path text, two plain merge keys get one merge list, a key "<<" in quotes
// or with a tag gets "Write each key once.", and a NUL character in the
// key or the path gives the line only. drift
// prints nothing then. A
// null `~` and a `null` have other texts, an alias key has the name of
// the alias, and lint reads the first document only. Bats twin:
// "lint::services refuses a map with a key twice, and lint::drift skips
// it" (tests/unit/lint_services_test.bats).
func TestServicesRefusesAMapWithAKeyTwice(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct{ name, file, want string }{
		{"a merge key that reads itself before an equal key", "services: &s {app: {<<: *s}, app: {}}\n", "the map services in services.yaml has the key 'app' twice (the second one at line 1), so lo lint does not check services.yaml. Write each key once."},
		{"an alias of its own anchor before an equal key", "metadata: &a {x: *a, x: 1}\n", "the map metadata in services.yaml has the key 'x' twice (the second one at line 1), so lo lint does not check services.yaml. Write each key once."},
		{"a service twice", "services:\n  app:\n    build: true\n  web: {}\n  app:\n    build: 5\n", "the map services in services.yaml has the key 'app' twice (the second one at line 5), so lo lint does not check services.yaml. Write each key once."},
		{"two merge keys", "a: &a {k: 1}\nb: &b {j: 2}\nservices:\n  app: {<<: *a, <<: *b}\n", "the map services.app in services.yaml has the key '<<' twice (the second one at line 4), so lo lint does not check services.yaml. Write one merge key with a list that puts the later map first: '<<: *a' and '<<: *b' become '<<: [*b, *a]'."},
		{"a merge key and a key \"<<\" in quotes", "a: &a {k: 1}\nservices:\n  app: {<<: *a, \"<<\": {j: 2}}\n", "the map services.app in services.yaml has the key '<<' twice (the second one at line 3), so lo lint does not check services.yaml. Write each key once."},
		{"a key \"<<\" in quotes and a merge key", "a: &a {k: 1}\nservices:\n  app: {\"<<\": {j: 2}, <<: *a}\n", "the map services.app in services.yaml has the key '<<' twice (the second one at line 3), so lo lint does not check services.yaml. Write each key once."},
		{"a merge key and a key << with the tag !", "a: &a {k: 1}\nb: &b {j: 2}\nservices:\n  app: {<<: *a, ! <<: *b}\n", "the map services.app in services.yaml has the key '<<' twice (the second one at line 4), so lo lint does not check services.yaml. Write each key once."},
		{"a plain key and a quoted key", "metadata: {x: 1, 'x': 2}\n", "the map metadata in services.yaml has the key 'x' twice (the second one at line 1), so lo lint does not check services.yaml. Write each key once."},
		{"a number and a text", "metadata: {1: a, \"1\": b}\n", "the map metadata in services.yaml has the key '1' twice (the second one at line 1), so lo lint does not check services.yaml. Write each key once."},
		{"the tag ! and no tag", "metadata: {x: 1, ! x: 2}\n", "the map metadata in services.yaml has the key 'x' twice (the second one at line 1), so lo lint does not check services.yaml. Write each key once."},
		{"two keys that are lists", "metadata: {? [1] : a, ? [2] : b}\n", "the map metadata in services.yaml has the key '' twice (the second one at line 1), so lo lint does not check services.yaml. Write each key once."},
		{"a map in a key", "metadata: {? {a: 1, a: 2} : v}\n", "the map metadata. in services.yaml has the key 'a' twice (the second one at line 1), so lo lint does not check services.yaml. Write each key once."},
		{"a map in a key of the top level", "? {a: 1, a: 2}\n: v\nservices:\n  app: {}\n", "the map in a key of the top-level map in services.yaml has the key 'a' twice (the second one at line 1), so lo lint does not check services.yaml. Write each key once."},
		{"the value of the empty key of the top level", "\"\": {a: 1, a: 2}\nservices:\n  app: {}\n", "the map under the empty key of the top-level map in services.yaml has the key 'a' twice (the second one at line 1), so lo lint does not check services.yaml. Write each key once."},
		{"a NUL character in the key", "metadata: {\"a\\0b\": 1, \"a\\0b\": 2}\nservices:\n  app: {}\n", "a map in services.yaml has a key twice (the second one at line 1). The key or the path of the map holds a NUL character, so lo lint does not check services.yaml. Write each key once."},
		{"a NUL character in the path", "metadata:\n  \"a\\0b\":\n    x: 1\n    x: 2\nservices:\n  app: {}\n", "a map in services.yaml has a key twice (the second one at line 4). The key or the path of the map holds a NUL character, so lo lint does not check services.yaml. Write each key once."},
		{"a NUL character in another key", "metadata: {\"a\\0b\": 1, c: 1, c: 2}\nservices:\n  app: {}\n", "the map metadata in services.yaml has the key 'c' twice (the second one at line 1), so lo lint does not check services.yaml. Write each key once."},
		{"the top level", "services: {}\nservices: {}\n", "the top-level map in services.yaml has the key 'services' twice (the second one at line 2), so lo lint does not check services.yaml. Write each key once."},
		{"a map in a list", "services:\n  app:\n    patches: [{a: 1, a: 2}]\n", "the map services.app.patches.0 in services.yaml has the key 'a' twice (the second one at line 3), so lo lint does not check services.yaml. Write each key once."},
		{"a map before the maps in it", "metadata:\n  a:\n    b: {q: 1, q: 2}\n    p: 1\n    p: 2\n", "the map metadata.a in services.yaml has the key 'p' twice (the second one at line 5), so lo lint does not check services.yaml. Write each key once."},
		{"the first map in the file", "metadata:\n  m: {k: 1, k: 2}\n  n: {j: 1, j: 2}\n", "the map metadata.m in services.yaml has the key 'k' twice (the second one at line 2), so lo lint does not check services.yaml. Write each key once."},
		{"the first second entry", "metadata:\n  m:\n    k: 1\n    j: 2\n    j: 3\n    k: 4\n", "the map metadata.m in services.yaml has the key 'j' twice (the second one at line 5), so lo lint does not check services.yaml. Write each key once."},
		{"a key three times", "metadata:\n  m:\n    k: 1\n    k: 2\n    k: 3\n", "the map metadata.m in services.yaml has the key 'k' twice (the second one at line 4), so lo lint does not check services.yaml. Write each key once."},
		{"an alias key and a key of its name", "metadata: {n: &k 1, m: {k: 1, *k : 2}}\n", "the map metadata.m in services.yaml has the key 'k' twice (the second one at line 1), so lo lint does not check services.yaml. Write each key once."},
		{"a null and a null", "metadata: {~: 1, null: 2}\n", ""},
		{"an alias key", "metadata: {&k x: 1, *k : 2}\n", ""},
		{"the second document", "services: {}\n---\nmetadata: {k: 1, k: 2}\n", ""},
		{"a map and a list with the tag !!null", "metadata: {x: !!null {a: 1, a: 2}, y: !!null [{b: 1, b: 2}]}\nservices:\n  app: {}\n", ""},
		{"a map with the tag !!str", "metadata: !!str {a: 1, a: 2}\n", "the map metadata in services.yaml has the key 'a' twice (the second one at line 1), so lo lint does not check services.yaml. Write each key once."},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			l, base, _, errOut := newLinter(t)
			testutil.WriteFile(t, filepath.Join(base, "services.yaml"), tc.file)
			testutil.WriteFile(t, filepath.Join(base, "Tiltfile"), "docker_build('x', '.')\n")
			ok := l.services()
			if tc.want == "" {
				if !ok || errOut.String() != "" {
					t.Fatalf("services() = %v, stderr:\n%s\nwant ok and no error", ok, errOut.String())
				}
				return
			}
			if ok {
				t.Fatal("services() = ok, want the error of the key")
			}
			want := "[error]   " + tc.want + "\n[error]   1 services.yaml/lok8s.yaml validation error(s)\n"
			if got := errOut.String(); got != want {
				t.Errorf("stderr:\n%s\nwant:\n%s", got, want)
			}
			errOut.Reset()
			l.drift()
			if got := errOut.String(); got != "" {
				t.Errorf("drift stderr:\n%s\nwant none", got)
			}
		})
	}
}

// A key that is a map or a list stops lint after the check of the keys
// twice and before the merge keys: Tilt reads services.yaml with yaml.v2,
// which stops on such a key (invalid map key). The problem names the line
// of the first such key in the order of the file, also of a key in a key or
// in a list, and drift prints nothing then. A key with the tag !!str is
// such a key, and so is a key in the root map of a document with the tag
// !!null. Two such keys in one map are a key twice first. The rows that
// pass: a key with the tag !!null and an alias key (yq gives no map or list
// for them), a key in a map with the tag !!null (yq does not walk into it),
// and a key in the second document. Tilt stops on the first three of these
// too, a residual that both twins share. Bats twin: "lint::services
// refuses a key that is a map or a list, and lint::drift skips it"
// (tests/unit/lint_services_test.bats).
// The check comes before the merge keys: a merge list that Tilt refuses
// after such a key is not named.
func TestServicesRefusesAKeyThatIsAMapOrAList(t *testing.T) {
	t.Parallel()
	key := func(line int) string {
		return "a key in services.yaml at line " + strconv.Itoa(line) + " is a map or a list, and Tilt stops on such a key (invalid map key), so lo lint does not check services.yaml. Write the key as text."
	}
	for _, tc := range []struct{ name, file, want string }{
		{"a map at the top level", "{a: 1}: x\nservices:\n  app: {}\n", key(1)},
		{"a block map", "services:\n  app: {}\n? a: 1\n  b: 2\n: v\n", key(3)},
		{"a list", "metadata:\n  [a, b]: v\n", key(2)},
		{"a map in a list", "services:\n  app:\n    patches: [{{a: 1}: v}]\n", key(3)},
		{"a key before the keys in it", "metadata:\n  ? {x: [1],\n     ? [2] : 3}\n  : v\n", key(2)},
		{"the first such key in the file", "metadata:\n  m: {[a]: 1}\n  n: {{b: 2}: 1}\n", key(2)},
		{"a map with the tag !!str", "metadata: {!!str {a: 1}: v}\n", key(1)},
		{"an empty map", "metadata: {{}: v}\n", key(1)},
		{"a key of a root with the tag !!null", "--- !!null\nmetadata: {[a]: 1}\nservices:\n  app: {}\n", key(2)},
		{"two lists in one map", "metadata: {? [1] : a, ? [2] : b}\n", "the map metadata in services.yaml has the key '' twice (the second one at line 1), so lo lint does not check services.yaml. Write each key once."},
		{"a map with the tag !!null", "metadata: {!!null {a: 1}: v}\nservices:\n  app: {}\n", ""},
		{"an alias of a map", "metadata: {n: &m {k: 1}, *m : x}\nservices:\n  app: {}\n", ""},
		{"a map in a map with the tag !!null", "metadata: !!null {x: {[a]: 1}}\nservices:\n  app: {}\n", ""},
		{"a list in the second document", "services: {}\n---\nmetadata: {[a]: 1}\n", ""},
		{"a map before a merge list that Tilt refuses", "a: &a {k: 1}\n{x: 1}: y\nservices:\n  app: {<<: [*a, 5]}\n", key(2)},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			l, base, _, errOut := newLinter(t)
			testutil.WriteFile(t, filepath.Join(base, "services.yaml"), tc.file)
			testutil.WriteFile(t, filepath.Join(base, "Tiltfile"), "docker_build('x', '.')\n")
			ok := l.services()
			if tc.want == "" {
				if !ok || errOut.String() != "" {
					t.Fatalf("services() = %v, stderr:\n%s\nwant ok and no error", ok, errOut.String())
				}
				return
			}
			if ok {
				t.Fatal("services() = ok, want the error of the key")
			}
			want := "[error]   " + tc.want + "\n[error]   1 services.yaml/lok8s.yaml validation error(s)\n"
			if got := errOut.String(); got != want {
				t.Errorf("stderr:\n%s\nwant:\n%s", got, want)
			}
			errOut.Reset()
			l.drift()
			if got := errOut.String(); got != "" {
				t.Errorf("drift stderr:\n%s\nwant none", got)
			}
		})
	}
}

// A key twice in the root map of a document with the tag !!null: the check
// of the keys twice does not read the keys of such a root (yq reads it as a
// list of the keys and the values in it), and lint names each key of it
// once, as Tilt reads one entry. Bats twin: "lint::services names each key
// of a root with the tag !!null once" (tests/unit/lint_services_test.bats).
func TestServicesNamesEachKeyOfANullRootOnce(t *testing.T) {
	t.Parallel()
	l, base, _, errOut := newLinter(t)
	testutil.WriteFile(t, filepath.Join(base, "services.yaml"), "!!null {foo: 1, foo: 2, services: {app: {}}}\n")
	testutil.WriteFile(t, filepath.Join(base, "Tiltfile"), "docker_build('x', '.')\n")
	if l.services() {
		t.Fatal("services() = ok, want the error of the key foo")
	}
	want := "[error]   services.yaml: unknown top-level key 'foo' \u2014 allowed: apiVersion, kind, metadata, registry, defaults, services\n[error]   1 services.yaml/lok8s.yaml validation error(s)\n"
	if got := errOut.String(); got != want {
		t.Errorf("stderr:\n%s\nwant:\n%s", got, want)
	}
}

// lint reads the first document of services.yaml (servicesDoc): the
// second document here holds a service whose fields Tilt refuses, a
// registry that is a list, a key "<<" in quotes that reads itself, a merge
// cycle and a merge value that is not a map. The first document has a
// merge key, so the merge checks run.
// Bats twin: "lint::services and lint::drift read the first document of
// services.yaml" (tests/unit/lint_services_test.bats).
func TestServicesReadsTheFirstDocument(t *testing.T) {
	t.Parallel()
	l, base, _, errOut := newLinter(t)
	testutil.WriteFile(t, filepath.Join(base, "services.yaml"), "defaults: &d {build: true}\nservices:\n  app:\n    <<: *d\n    watch: [a]\n    image: a.example/x:1\n---\nservices: &s {app: {\"<<\": *s}, web: {watch: x, build: 5, image: \"\"}}\nregistry: [x]\nc: &c {<<: *c}\nv: {<<: 5}\n")
	testutil.WriteFile(t, filepath.Join(base, "Tiltfile"), "docker_build('x', '.')\n")
	if !l.services() || errOut.String() != "" {
		t.Fatalf("services() stderr:\n%s\nwant ok and no error", errOut.String())
	}
	l.drift()
	if got := errOut.String(); !strings.Contains(got, "services.yaml declares 1 service(s)") {
		t.Errorf("drift stderr:\n%s\nwant %q", got, "services.yaml declares 1 service(s)")
	}
}

// lint reads each field of services.yaml in the first document: the
// second document here gives each field a value that flips its check (a
// boolean, a text that Tilt reads as a boolean, a text in place of a list,
// a second scalar, a second path). lint prints the same lines with and
// without it. Bats twin: "lint::services and lint::drift read the fields
// of the first document only" (tests/unit/lint_services_test.bats).
func TestServicesReadsTheFieldsOfTheFirstDocument(t *testing.T) {
	t.Parallel()
	run := func(text string) (string, string) {
		l, base, out, errOut := newLinter(t)
		testutil.WriteFile(t, filepath.Join(base, "services.yaml"), text)
		testutil.WriteFile(t, filepath.Join(base, "src", "lok8s.yaml"), "kind: App\nbuild:\n  context: .\n")
		testutil.WriteFile(t, filepath.Join(base, "src", "Tiltfile"), "# redundant\n")
		l.services()
		l.drift()
		return out.String(), errOut.String()
	}
	wantOut, wantErr := run("services:\n  app:\n    build: maybe\n    path: ./src\n    dockerfile: [x]\n    watch: x\n")
	for _, line := range []string{"lok8s.yaml (app): unknown key 'kind'", "4 services.yaml/lok8s.yaml validation error(s)", "app: ./src/Tiltfile is redundant"} {
		if !strings.Contains(wantErr, line) {
			t.Fatalf("stderr of the first document alone:\n%s\nwant %q", wantErr, line)
		}
	}
	gotOut, gotErr := run("services:\n  app:\n    build: maybe\n    path: ./src\n    dockerfile: [x]\n    watch: x\n---\nservices:\n  app:\n    build: true\n    path: yes\n    dockerfile: prod\n    watch: y\n")
	if gotOut != wantOut || gotErr != wantErr {
		t.Errorf("with a second document:\nstdout %q\nstderr %q\nwant the lines of the first document alone:\nstdout %q\nstderr %q", gotOut, gotErr, wantOut, wantErr)
	}
}

// selfContainingAnchors and mergeReadsItself read the first document
// only, as lint reads the first document of services.yaml (servicesDoc).
// The first document of merge.yaml holds an alias of its own anchor, so
// mergeReadsItself walks it.
// Bats twin: "lint::_alias_walk reads the first document of the file"
// (tests/unit/lint_services_test.bats).
func TestTheAliasChecksReadTheFirstDocument(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	two := filepath.Join(dir, "two.yaml")
	testutil.WriteFile(t, two, "metadata: {z: &z [*z]}\n---\nx: &x [*x]\n")
	if got := selfContainingAnchors(servicesDoc(two)); !slices.Equal(got, []string{"z"}) {
		t.Errorf("selfContainingAnchors = %q, want [z]", got)
	}
	merge := filepath.Join(dir, "merge.yaml")
	testutil.WriteFile(t, merge, "metadata: {z: &z [*z]}\n---\ns: &s {app: {<<: *s}}\n")
	if mergeReadsItself(servicesDoc(merge)) {
		t.Error("mergeReadsItself = true for a merge key in the second document, want false")
	}
}

// The types of services.yaml that the Tiltfile checks. registry, defaults,
// services and each entry are maps, registry.parallel is an integer in
// digits, build is a bool as Tilt reads it (YAML 1.1: also a plain yes,
// on, n or Off), watch is a list, the registry of an entry is a
// map, and image is text that is not empty. Each other value is one error
// that names the value as yq -r prints it, or "a map" or "a list". A map or
// a list can be an alias of one, but an alias of a scalar is an error. lint
// checks no key of a block or an entry that is not a map. Bats twin:
// "lint::services checks the types that the Tiltfile checks"
// (tests/unit/lint_services_test.bats).
func TestServicesKinds(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct {
		name, yaml string
		errs       []string
	}{
		{"parallel 4", "registry:\n  parallel: 4\n", nil},
		{"parallel 0", "registry:\n  parallel: 0\n", nil},
		{"parallel with the tag of an integer", "registry:\n  parallel: !!int \"7\"\n", nil},
		{"parallel with a non-specific tag", "registry:\n  parallel: ! 5\n", []string{"registry.parallel must be a non-negative integer in digits, got '5'"}},
		{"parallel below 0", "registry:\n  parallel: -1\n", []string{"registry.parallel must be a non-negative integer in digits, got '-1'"}},
		{"parallel in hex", "registry:\n  parallel: 0x10\n", []string{"registry.parallel must be a non-negative integer in digits, got '0x10'"}},
		{"parallel with a plus", "registry:\n  parallel: +3\n", []string{"registry.parallel must be a non-negative integer in digits, got '+3'"}},
		{"parallel text", "registry:\n  parallel: \"2\"\n", []string{"registry.parallel must be a non-negative integer in digits, got '2'"}},
		{"parallel float", "registry:\n  parallel: 1.0\n", []string{"registry.parallel must be a non-negative integer in digits, got '1.0'"}},
		{"parallel null", "registry:\n  parallel:\n", []string{"registry.parallel must be a non-negative integer in digits, got ''"}},
		{"parallel list", "registry:\n  parallel: [1]\n", []string{"registry.parallel must be a non-negative integer in digits, got a list"}},
		{"parallel alias", "registry:\n  endpoint: &n 2\n  parallel: *n\n", []string{"registry.parallel must be a non-negative integer in digits, got '*n'"}},
		{"defaults build true", "defaults:\n  build: true\n", nil},
		{"defaults build False", "defaults:\n  build: False\n", nil},
		{"defaults build yes", "defaults:\n  build: yes\n", nil},
		{"defaults build maybe", "defaults:\n  build: maybe\n", []string{"defaults.build must be a bool, got 'maybe'"}},
		{"defaults build text", "defaults:\n  build: \"true\"\n", []string{"defaults.build must be a bool, got 'true'"}},
		{"defaults build tilde", "defaults:\n  build: ~\n", []string{"defaults.build must be a bool, got '~'"}},
		{"defaults build non-specific tag", "defaults:\n  build: ! true\n", []string{"defaults.build must be a bool, got 'true'"}},
		{"defaults build quoted with a non-specific tag", "defaults:\n  build: ! \"true\"\n", []string{"defaults.build must be a bool, got 'true'"}},
		{"defaults build yes with a non-specific tag", "defaults:\n  build: ! yes\n", []string{"defaults.build must be a bool, got 'yes'"}},
		{"defaults build alias", "registry:\n  endpoint: &b true\ndefaults:\n  build: *b\n", []string{"defaults.build must be a bool, got '*b'"}},
		{"registry list", "registry: [a]\n", []string{"registry must be a mapping, got a list"}},
		{"defaults null", "defaults:\n", []string{"defaults must be a mapping, got ''"}},
		{"services text", "services: app\n", []string{"services must be a mapping, got 'app'"}},
		{"services list", "services:\n  - build: maybe\n", []string{"services must be a mapping, got a list"}},
		{"services empty map", "services: {}\n", nil},
		{"services alias of a map", "defaults: &d {}\nservices: *d\n", nil},
		{
			"services alias of a map with entries",
			"registry:\n  endpoint: &s\n    app:\n      build: maybe\n      watch: src\nservices: *s\n",
			[]string{"services.app.watch must be a list, got 'src'", "services.app.build must be a bool, got 'maybe'"},
		},
		{"entry text", "services:\n  app: x\n", []string{"services.app must be a mapping, got 'x'"}},
		{"entry null", "services:\n  app:\n", []string{"services.app must be a mapping, got ''"}},
		{"entry list", "services:\n  app: [image, registry]\n", []string{"services.app must be a mapping, got a list"}},
		{"entry empty map", "services:\n  app: {}\n", nil},
		{"entry with a non-specific tag", "services:\n  app: ! {path: ./app}\n", nil},
		{"watch list", "services:\n  app:\n    watch: [a, b]\n", nil},
		{"watch empty list", "services:\n  app:\n    watch: []\n", nil},
		{"watch with a non-specific tag", "services:\n  app:\n    watch: ! [a]\n", nil},
		{"watch alias of a list", "services:\n  base:\n    watch: &w [a]\n  app:\n    watch: *w\n", nil},
		{"watch text", "services:\n  app:\n    watch: src\n", []string{"services.app.watch must be a list, got 'src'"}},
		{"watch null", "services:\n  app:\n    watch:\n", []string{"services.app.watch must be a list, got ''"}},
		{"watch map", "services:\n  app:\n    watch: {a: 1}\n", []string{"services.app.watch must be a list, got a map"}},
		{"watch alias of a map", "services:\n  base:\n    registry: &m {tag: v1}\n  app:\n    watch: *m\n", []string{"services.app.watch must be a list, got '*m'"}},
		{"build false", "services:\n  app:\n    build: false\n", nil},
		{"build TRUE", "services:\n  app:\n    build: TRUE\n", nil},
		{"build text", "services:\n  app:\n    build: \"false\"\n", []string{"services.app.build must be a bool, got 'false'"}},
		{"build no", "services:\n  app:\n    build: no\n", nil},
		{"build on", "services:\n  app:\n    build: on\n", nil},
		{"build Off", "services:\n  app:\n    build: Off\n", nil},
		{"build Y", "services:\n  app:\n    build: Y\n", nil},
		{"build n", "services:\n  app:\n    build: n\n", nil},
		{"build true with a non-specific tag", "services:\n  app:\n    build: ! true\n", []string{"services.app.build must be a bool, got 'true'"}},
		{"build yes with the tag of a boolean", "services:\n  app:\n    build: !!bool yes\n", nil},
		{"build maybe with the tag of a boolean", "services:\n  app:\n    build: !!bool maybe\n", []string{"services.app.build must be a bool, got 'maybe'"}},
		{"build on with the tag of a string", "services:\n  app:\n    build: !!str on\n", []string{"services.app.build must be a bool, got 'on'"}},
		{"build number", "services:\n  app:\n    build: 1\n", []string{"services.app.build must be a bool, got '1'"}},
		{"entry registry map", "services:\n  app:\n    registry:\n      tag: v1\n", nil},
		{"entry registry text", "services:\n  app:\n    registry: ghcr.io\n", []string{"services.app.registry must be a mapping, got 'ghcr.io'"}},
		{"entry registry list", "services:\n  app:\n    registry: [endpoint]\n", []string{"services.app.registry must be a mapping, got a list"}},
		{"image ref", "services:\n  app:\n    image: nginx:1.27\n", nil},
		{"image with a non-specific tag", "services:\n  app:\n    image: ! nginx\n", nil},
		{"image empty text", "services:\n  app:\n    image: \"\"\n", []string{"services.app.image must be a non-empty string, got ''"}},
		{"image null", "services:\n  app:\n    image:\n", []string{"services.app.image must be a non-empty string, got ''"}},
		{"image number", "services:\n  app:\n    image: 1\n", []string{"services.app.image must be a non-empty string, got '1'"}},
		{"image number with a non-specific tag", "services:\n  app:\n    image: ! 1\n", nil},
		{"image yes", "services:\n  app:\n    image: yes\n", []string{"services.app.image must be a non-empty string, got 'yes'"}},
		{"image y", "services:\n  app:\n    image: y\n", []string{"services.app.image must be a non-empty string, got 'y'"}},
		{"image Off", "services:\n  app:\n    image: Off\n", []string{"services.app.image must be a non-empty string, got 'Off'"}},
		{"image quoted yes", "services:\n  app:\n    image: \"yes\"\n", nil},
		{"image yes with a non-specific tag", "services:\n  app:\n    image: ! yes\n", nil},
		{"image true with a non-specific tag", "services:\n  app:\n    image: ! true\n", nil},
		{"image map", "services:\n  app:\n    image: {a: 1}\n", []string{"services.app.image must be a non-empty string, got a map"}},
		{"image alias", "services:\n  app:\n    path: &i nginx\n    image: *i\n", []string{"services.app.image must be a non-empty string, got '*i'"}},
		{
			"entry alias with a watch, a build and an image of the wrong type",
			"services:\n  a: &e\n    watch: src\n    build: maybe\n    image: \"\"\n  b: *e\n",
			[]string{
				"services.a.watch must be a list, got 'src'",
				"services.a.build must be a bool, got 'maybe'",
				"services.a.image must be a non-empty string, got ''",
				"services.b.watch must be a list, got 'src'",
				"services.b.build must be a bool, got 'maybe'",
				"services.b.image must be a non-empty string, got ''",
			},
		},
		{
			"entry alias with a registry list",
			"services:\n  a: &e\n    registry: [x]\n  b: *e\n",
			[]string{
				"services.a.registry must be a mapping, got a list",
				"services.b.registry must be a mapping, got a list",
			},
		},
		{
			"defaults alias with a text build",
			"services:\n  a: &d\n    build: \"yes\"\ndefaults: *d\n",
			[]string{
				"defaults.build must be a bool, got 'yes'",
				"services.a.build must be a bool, got 'yes'",
			},
		},
		{"registry alias with a parallel below 0", "services:\n  a:\n    watch:\n      - &r {parallel: -1}\nregistry: *r\n", []string{"registry.parallel must be a non-negative integer in digits, got '-1'"}},
		{
			"the order of the errors",
			"registry: [x]\ndefaults:\n  build: \"yes\"\nservices:\n  b: x\n  a:\n    image: \"\"\n    build: 1\n    watch: w\n    dockerfile: prod\n    path: \"\"\n",
			[]string{
				"registry must be a mapping, got a list",
				"defaults.build must be a bool, got 'yes'",
				"services.b must be a mapping, got 'x'",
				"services.a.dockerfile must be 'service' or 'production', got 'prod'",
				"services.a.watch must be a list, got 'w'",
				"services.a.build must be a bool, got '1'",
				"services.a.image must be a non-empty string, got ''",
				"services.a.path must be a non-empty string, got ''",
			},
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			var wantB strings.Builder
			for _, e := range tc.errs {
				wantB.WriteString("[error]   services.yaml: " + e + "\n")
			}
			if len(tc.errs) > 0 {
				wantB.WriteString("[error]   " + strconv.Itoa(len(tc.errs)) + " services.yaml/lok8s.yaml validation error(s)\n")
			}
			want := wantB.String()
			l, base, _, errOut := newLinter(t)
			testutil.WriteFile(t, filepath.Join(base, "services.yaml"), tc.yaml)
			if ok := l.services(); ok != (want == "") {
				t.Errorf("services() = %v, want %v", ok, want == "")
			}
			if got := errOut.String(); got != want {
				t.Errorf("stderr:\n%q\nwant:\n%q", got, want)
			}
		})
	}
}

// lint reads the keys of a block, an entry and the registry of an entry
// that is an alias as the keys of the map that it names, in both trees. A
// merge key (<<) gives the keys of its map, also to an entry that is an
// alias of the entry with the merge key. Bats
// twin: "lint::services reads the keys of an alias"
// (tests/unit/lint_services_test.bats).
func TestServicesReadsTheKeysOfAnAlias(t *testing.T) {
	t.Parallel()
	l, base, _, errOut := newLinter(t)
	testutil.WriteFile(t, filepath.Join(base, "services.yaml"),
		"services:\n  a: &e\n    watch:\n      - &r {endpoint: x, bad: 1}\n    nope: 1\n    registry: &sr {tag: v1, odd: 2}\n"+
			"  b: *e\n  c:\n    registry: *sr\n  m: &m\n    <<: *e\n  n: *m\nregistry: *r\n")
	if l.services() {
		t.Fatal("services() = ok, want the errors of the unknown keys")
	}
	got := errOut.String()
	keys := []string{
		"registry.bad", "services.a.nope", "services.a.registry.odd", "services.b.nope",
		"services.b.registry.odd", "services.c.registry.odd", "services.m.nope", "services.m.registry.odd",
		"services.n.nope", "services.n.registry.odd",
	}
	rest := got
	for _, k := range keys {
		_, after, found := strings.Cut(rest, "[error]   services.yaml: unknown key '"+k+"' ")
		if !found {
			t.Fatalf("stderr:\n%s\nwant the unknown key %s, in the order %v", got, k, keys)
		}
		rest = after
	}
	if n := strings.Count(got, "[error]"); n != len(keys)+1 {
		t.Errorf("stderr:\n%s\nwant %d lines", got, len(keys)+1)
	}
	if !strings.HasSuffix(got, "[error]   10 services.yaml/lok8s.yaml validation error(s)\n") {
		t.Errorf("stderr:\n%s\nwant 10 errors", got)
	}
}

// Tilt reads services.yaml with yaml.v2, so `path: ! false` is the path
// false. drift reads the file through servicesDoc, so it warns of
// false/Tiltfile and not of the default ./app/Tiltfile. Bats twin:
// "drift (b): reads a path with the tag ! as Tilt does"
// (tests/unit/lint_services_test.bats).
func TestDriftReadsATaggedPathAsTilt(t *testing.T) {
	t.Parallel()
	l, base, _, errOut := newLinter(t)
	testutil.WriteFile(t, filepath.Join(base, "services.yaml"), "services:\n  app:\n    path: ! false\n")
	testutil.WriteFile(t, filepath.Join(base, "false", "Tiltfile"), "# redundant\n")
	testutil.WriteFile(t, filepath.Join(base, "app", "Tiltfile"), "# redundant\n")
	l.drift()
	got := errOut.String()
	if !strings.Contains(got, "app: false/Tiltfile is redundant") {
		t.Errorf("stderr:\n%s\nwant the warning of false/Tiltfile", got)
	}
	if strings.Contains(got, "./app/Tiltfile") {
		t.Errorf("stderr:\n%s\nwant no warning of the default path ./app", got)
	}
}

// drift reads the services block as Tilt does: a block that is an alias
// reads as the map that it names, and a list holds no service. Bats
// twins: "drift reads a services block that is an alias" and "drift reads
// no service of a services list" (tests/unit/lint_services_test.bats).
func TestDriftReadsTheServicesBlockAsTilt(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct {
		name, src, dir string
		want, not      []string
	}{
		{"alias", "x: &s\n  web: {}\nservices: *s\n", "web",
			[]string{"services.yaml declares 1 service(s)", "web: ./web/Tiltfile is redundant"}, nil},
		{"list", "services:\n  - build: yes\n", "0",
			nil, []string{"declares", "./0/Tiltfile"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			l, base, _, errOut := newLinter(t)
			testutil.WriteFile(t, filepath.Join(base, "services.yaml"), tc.src)
			testutil.WriteFile(t, filepath.Join(base, "Tiltfile"), "docker_build('x', '.')\n")
			testutil.WriteFile(t, filepath.Join(base, tc.dir, "Tiltfile"), "# redundant\n")
			l.drift()
			got := errOut.String()
			for _, w := range tc.want {
				if !strings.Contains(got, w) {
					t.Errorf("stderr:\n%s\nwant %q", got, w)
				}
			}
			for _, w := range tc.not {
				if strings.Contains(got, w) {
					t.Errorf("stderr:\n%s\nwant no %q", got, w)
				}
			}
		})
	}
}

// An entry that is not a map is one error, and lint checks no lok8s.yaml at
// the path of the entry (./<name>). Bats twin: "lint::services checks no
// lok8s.yaml of an entry that is not a map"
// (tests/unit/lint_services_test.bats).
func TestServicesChecksNoLok8sYAMLOfAnEntryThatIsNotAMap(t *testing.T) {
	t.Parallel()
	l, base, _, errOut := newLinter(t)
	testutil.WriteFile(t, filepath.Join(base, "services.yaml"), "services:\n  app: x\n")
	testutil.WriteFile(t, filepath.Join(base, "app", "lok8s.yaml"), "components:\n  - build: .\n")
	if l.services() {
		t.Error("services() = true, want false")
	}
	want := "[error]   services.yaml: services.app must be a mapping, got 'x'\n" +
		"[error]   1 services.yaml/lok8s.yaml validation error(s)\n"
	if got := errOut.String(); got != want {
		t.Errorf("stderr:\n%q\nwant:\n%q", got, want)
	}
}
