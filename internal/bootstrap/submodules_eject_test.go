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

// When the tree of the project is in a checkout of its own, the Preflight
// does not read that checkout (it reads the temporary copy, which is in no
// checkout), and the apply that ejects the addon into the tree reads it.
// The apply still prints each line once: the state compares the files that
// both steps read.
func TestTheApplyReadsTheCheckoutOfTheEjectedFolder(t *testing.T) {
	fx := submoduleEngine(t, "KubeOne", "metrics-server")
	fx.e.Options.AllowUnpinnedSubmodules = true
	top, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(top, ".git"), 0o755); err != nil {
		t.Fatal(err)
	}
	fx.e.Paths.Lok8s = filepath.Join(top, "tree")
	if err := os.MkdirAll(fx.e.Paths.Lok8s, 0o755); err != nil {
		t.Fatal(err)
	}
	fx.g.repos[top] = stubRepo{}
	assets.Cleanup()
	t.Cleanup(assets.Cleanup)
	inTop := func() int {
		n := 0
		for l := range strings.Lines(fx.g.log()) {
			if strings.HasPrefix(l, "git ") && strings.Contains(l, top) {
				n++
			}
		}
		return n
	}
	if err := fx.e.Preflight(t.Context(), "test.lok8s.dev", fx.spec); err != nil {
		t.Fatalf("Preflight: %v\n%s", err, stderrOf(fx.e))
	}
	if n := inTop(); n != 0 {
		t.Errorf("the Preflight made %d git calls in the checkout of the tree, want none:\n%s", n, fx.g.log())
	}
	if err := fx.e.Apply(t.Context(), "test.lok8s.dev", fx.spec, fx.kc); err != nil {
		t.Fatalf("Apply: %v\n%s", err, stderrOf(fx.e))
	}
	if _, origin, err := assets.Peek(fx.e.Paths, "addons/metrics-server"); err != nil || origin != assets.OriginLocal {
		t.Fatalf("after the Apply the addon is %s (%v), want the ejected copy in the tree", origin, err)
	}
	if inTop() == 0 {
		t.Errorf("the Apply made no git call in the checkout of the ejected folder:\n%s", fx.g.log())
	}
	for _, line := range []string{"bootstrap: submodule lib:", "bootstrap: lo renders these submodules as they are on disk (--allow-unpinned-submodules)"} {
		if n := strings.Count(stderrOf(fx.e), line); n != 1 {
			t.Errorf("%q is there %d times, want once:\n%s", line, n, stderrOf(fx.e))
		}
	}
}
