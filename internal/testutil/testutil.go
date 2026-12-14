// Package testutil holds the fixture helpers the package tests share: the
// repo root (for tests that read the checked-in tree), the mkdir-then-write
// fixture writer, the text between two markers of a repo file (Between),
// the drift gate (drift.go), the golden compare with its
// -update rewrite and a throwaway age identity (age.go). Test-only by
// convention: nothing outside *_test.go
// imports it.
package testutil

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// RepoRoot walks up from the test's working directory to the repository
// root — the directory that carries the frozen bash tree (`.lok8s/lo`).
func RepoRoot(t *testing.T) string {
	t.Helper()
	dir, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	for d := dir; ; {
		if _, err := os.Stat(filepath.Join(d, ".lok8s", "lo")); err == nil {
			return d
		}
		parent := filepath.Dir(d)
		if parent == d {
			t.Fatalf("repo root not found from %s", dir)
		}
		d = parent
	}
}

// WriteFile writes a fixture, creating its directory first; any failure
// fails the test.
func WriteFile(t *testing.T, path, content string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
}

// Between is the text of the repo file rel (under RepoRoot) between start
// and end. start occurs once in the file, and the text ends at the first
// end after it. A test reads the copy of a fixture in a bats file or a
// harness with it, and compares the copy with its Go twin.
func Between(t *testing.T, rel, start, end string) string {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join(RepoRoot(t), rel))
	if err != nil {
		t.Fatal(err)
	}
	s := string(raw)
	if n := strings.Count(s, start); n != 1 {
		t.Fatalf("%s: %d copies of %q, want 1", rel, n, start)
	}
	_, after, _ := strings.Cut(s, start)
	text, _, ok := strings.Cut(after, end)
	if !ok {
		t.Fatalf("%s: no %q after %q", rel, end, start)
	}
	return text
}
