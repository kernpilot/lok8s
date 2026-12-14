package lint

// services_test.go covers the services.yaml checks.

import (
	"path/filepath"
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
		"[error]   lok8s.yaml (app): components[[0]] is missing required 'build'\n" +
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
		{"dockerfile alias", "defaults:\n  build: &b service\n  dockerfile: *b\n", df("'*b'")},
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
		{"path map", "services:\n  app:\n    path: {a: 1}\n", path("a map")},
		{"path non-specific tag", "services:\n  app:\n    path: ! ./src\n", ""},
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

// A merge key (<<) in a service entry gives the entry no dockerfile to
// check: lint reads the keys of the entry itself, in both trees (the bash
// follows an alias, not a merge key). The Tiltfile reads through the merge
// key. Bats twin: "lint::services checks no dockerfile through a merge key"
// (tests/unit/lint_services_test.bats).
func TestServicesChecksNoDockerfileThroughAMergeKey(t *testing.T) {
	t.Parallel()
	l, base, _, errOut := newLinter(t)
	testutil.WriteFile(t, filepath.Join(base, "services.yaml"),
		"services:\n  a:\n    watch:\n      - &x {dockerfile: prod}\n  b:\n    <<: *x\n")
	if l.services() {
		t.Fatal("services() = ok, want the error of the key <<")
	}
	got := errOut.String()
	if !strings.Contains(got, "unknown key 'services.b.<<'") || strings.Contains(got, "services.b.dockerfile") ||
		!strings.HasSuffix(got, "[error]   1 services.yaml/lok8s.yaml validation error(s)\n") {
		t.Errorf("stderr:\n%s\nwant the error of the key << of services.b only", got)
	}
}
