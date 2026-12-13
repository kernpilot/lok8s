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

// services.yaml and lok8s.yaml read their fields with `//` in the bash twin
// (lint::services, lint::lok8s_yaml), so a boolean false is no value:
// defaults.dockerfile: false is no error, a service with path: false has the
// path ./<name>, and a component with name: false and build: False misses
// both. Bats twin: "lint::services and lint::lok8s_yaml read a boolean false
// as yq's // does" (tests/unit/lint_services_test.bats).
func TestServicesReadABooleanFalseAsYqDoes(t *testing.T) {
	t.Parallel()
	l, base, _, errOut := newLinter(t)
	testutil.WriteFile(t, filepath.Join(base, "services.yaml"),
		"defaults:\n  dockerfile: false\nservices:\n  app:\n    path: false\n")
	testutil.WriteFile(t, filepath.Join(base, "app", "lok8s.yaml"),
		"components:\n  - name: false\n    build: False\n")

	if l.services() {
		t.Fatal("services() = ok, want the errors of the component")
	}
	want := "[error]   lok8s.yaml (app): components[0] is missing required 'name'\n" +
		"[error]   lok8s.yaml (app): components[[0]] is missing required 'build'\n" +
		"[error]   2 services.yaml/lok8s.yaml validation error(s)\n"
	if got := errOut.String(); got != want {
		t.Errorf("stderr:\n%s\nwant:\n%s", got, want)
	}
}
