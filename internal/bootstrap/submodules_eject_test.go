package bootstrap

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/assets"
)

// On the first use of a framework addon, the Preflight reads it in the
// temporary copy of the binary (Embedded), and the apply ejects it into the
// tree of the project (Ejected). The files are the same, so the apply
// prints no [warn] line again: the bash twin reads the addon in the tree of
// the project in both steps, and prints each line once. The apply still
// reads the checkout of the ejected folder (here the checkout of the
// project: no git call more). A second Apply reads the ejected copy and,
// with no Preflight before it, prints its lines.
func TestTheApplyThatEjectsAnAddonPrintsNoLineTwice(t *testing.T) {
	fx := submoduleEngine(t, "KubeOne", "metrics-server")
	fx.e.Options.AllowUnpinnedSubmodules = true
	fx.e.Paths.Lok8s = filepath.Join(fx.base, "tree")
	if err := os.MkdirAll(fx.e.Paths.Lok8s, 0o755); err != nil {
		t.Fatal(err)
	}
	assets.Cleanup()
	t.Cleanup(assets.Cleanup)
	if _, origin, err := assets.Peek(fx.e.Paths, "addons/metrics-server"); err != nil || origin != assets.OriginEmbedded {
		t.Fatalf("before the run the addon is %s (%v), want the temporary copy", origin, err)
	}
	if err := fx.e.Preflight(t.Context(), "test.lok8s.dev", fx.spec); err != nil {
		t.Fatalf("Preflight: %v\n%s", err, stderrOf(fx.e))
	}
	if err := fx.e.Apply(t.Context(), "test.lok8s.dev", fx.spec, fx.kc); err != nil {
		t.Fatalf("Apply: %v\n%s", err, stderrOf(fx.e))
	}
	if _, origin, err := assets.Peek(fx.e.Paths, "addons/metrics-server"); err != nil || origin != assets.OriginLocal {
		t.Fatalf("after the Apply the addon is %s (%v), want the ejected copy in the project", origin, err)
	}
	if n := gitCalls(fx.g); n != 2*fullCheck {
		t.Errorf("%d git calls, want two checks (%d):\n%s", n, 2*fullCheck, fx.g.log())
	}
	for _, line := range []string{"bootstrap: submodule lib:", "bootstrap: lo renders these submodules as they are on disk (--allow-unpinned-submodules)"} {
		if n := strings.Count(stderrOf(fx.e), line); n != 1 {
			t.Errorf("%q is there %d times, want once:\n%s", line, n, stderrOf(fx.e))
		}
	}
	if err := fx.e.Apply(t.Context(), "test.lok8s.dev", fx.spec, fx.kc); err != nil {
		t.Fatalf("second Apply: %v\n%s", err, stderrOf(fx.e))
	}
	if n := strings.Count(stderrOf(fx.e), "bootstrap: submodule lib:"); n != 2 {
		t.Errorf("the second Apply did not print its line: %d lines of lib, want 2:\n%s", n, stderrOf(fx.e))
	}
}
