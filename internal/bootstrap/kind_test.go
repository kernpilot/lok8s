package bootstrap

// kind_test.go: one read of the kind for each run. The dispatch reads the
// kind, and Preflight and Apply use that kind (Engine.Kind; bash: the
// <kind> argument of bootstrap::preflight and bootstrap::apply). A direct
// caller that gives no kind gets the read of domain.SpecDriver. A spec file
// that lo cannot read stops the Apply with the line of the bash twin.

import (
	"bytes"
	"context"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/testutil"
)

// kindRewritingDriver is a driver whose export changes the kind of the spec
// file from Lo to KubeOne.
type kindRewritingDriver struct {
	fakeDriver
	spec string
}

func (d *kindRewritingDriver) Export(ctx context.Context, domain string) error {
	raw, err := os.ReadFile(d.spec)
	if err != nil {
		return err
	}
	return os.WriteFile(d.spec, []byte(strings.Replace(string(raw), "kind: Lo\n", "kind: KubeOne\n", 1)), 0o644)
}

// The export of the driver runs between the Preflight and the Apply. When
// it changes the kind of the spec file, the Apply keeps the kind that
// selected the driver. Bash twin: "bootstrap::dispatch reads the kind once
// and keeps it when driver::export changes the spec".
func TestDispatchKeepsTheKindWhenTheExportChangesTheSpec(t *testing.T) {
	t.Setenv("LOK8S_BOOTSTRAP_ONLY", "")
	drv := &kindRewritingDriver{}
	d, e, errBuf := dispatcherFixture(t, drv, "lo")
	drv.spec = filepath.Join(e.Paths.Clusters, "test.lok8s.dev", "cluster.lok8s.yaml")
	var kinds []string
	e.ApplyOne = func(ctx context.Context, job Job, stdout, stderr io.Writer) int {
		kinds = append(kinds, job.Kind)
		return 0
	}
	if err := d.Dispatch(t.Context(), "test.lok8s.dev"); err != nil {
		t.Fatalf("Dispatch: %v\n%s", err, errBuf.String())
	}
	if raw, err := os.ReadFile(drv.spec); err != nil || !strings.Contains(string(raw), "kind: KubeOne\n") {
		t.Fatalf("the export did not change the kind of the spec (%v):\n%s", err, raw)
	}
	if !slices.Equal(kinds, []string{"lo"}) {
		t.Errorf("the kinds of the applied entries = %q, want [lo] (the kind that selected the driver)", kinds)
	}
}

// The kind of the caller wins over the kind of the spec file in the
// Preflight and in the Apply, also through the seams of the provision
// dispatch. The spec says KubeOne and the submodules are off: with the kind
// lo, the check only warns (a kind cluster), and a read of the spec file
// would refuse the run.
func TestThePreflightAndTheApplyUseTheKindOfTheCaller(t *testing.T) {
	const warn = "[warn] bootstrap: lo renders these submodules as they are on disk (a kind cluster)\n"
	check := func(t *testing.T, err error, stderr string) {
		t.Helper()
		if err != nil {
			t.Fatalf("err = %v, want the warning only\n%s", err, stderr)
		}
		if !strings.Contains(stderr, warn) || strings.Contains(stderr, "[error]") {
			t.Errorf("stderr:\n%s\nwant:\n%s(and no [error])", stderr, warn)
		}
	}
	t.Run("Engine.Preflight", func(t *testing.T) {
		fx := submoduleEngine(t, "KubeOne")
		fx.e.Kind = "lo"
		check(t, fx.e.Preflight(t.Context(), "test.lok8s.dev", fx.spec), stderrOf(fx.e))
	})
	t.Run("Engine.Apply", func(t *testing.T) {
		fx := submoduleEngine(t, "KubeOne")
		fx.e.Kind = "lo"
		check(t, fx.e.Apply(t.Context(), "test.lok8s.dev", fx.spec, fx.kc), stderrOf(fx.e))
	})
	t.Run("the preflight seam", func(t *testing.T) {
		fx := submoduleEngine(t, "KubeOne")
		var errBuf bytes.Buffer
		preflight, _ := ProvisionHooks(fx.e.Paths, fx.g, &bytes.Buffer{}, &errBuf, Options{})
		check(t, preflight(t.Context(), "test.lok8s.dev", fx.spec, "lo"), errBuf.String())
	})
	t.Run("the apply seam", func(t *testing.T) {
		fx := submoduleEngine(t, "KubeOne")
		var errBuf bytes.Buffer
		_, apply := ProvisionHooks(fx.e.Paths, fx.g, &bytes.Buffer{}, &errBuf, Options{})
		check(t, apply(t.Context(), "test.lok8s.dev", fx.spec, fx.kc, "lo"), errBuf.String())
	})
}

// With no kind from the caller, no kind in the spec file and a kind that is
// not a bare driver name give the empty kind, and the run goes on (bash:
// domain::spec_driver rc 1 and rc 2 keep the empty kind).
func TestNoKindOrAMalformedKindGivesTheEmptyKind(t *testing.T) {
	for _, tc := range []struct{ name, kind string }{
		{"no kind", ""},
		{"a kind that is not a bare driver name", "kind: Lo-x\n"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			e, _, _, errBuf, p := testEngine(t)
			mkChartAddon(t, p, "testcni")
			kc := writeKubeconfig(t, p)
			spec := filepath.Join(p.Clusters, "test.lok8s.dev", "cluster.lok8s.yaml")
			testutil.WriteFile(t, spec, "apiVersion: cluster.lok8s.dev/v1beta1\n"+tc.kind+
				"metadata:\n  name: e2e-test\nspec:\n  provider:\n    name: hetzner\n  bootstrap:\n  - testcni\n")
			kinds := []string{}
			e.ApplyOne = func(ctx context.Context, job Job, stdout, stderr io.Writer) int {
				kinds = append(kinds, job.Kind)
				return 0
			}
			if err := e.Preflight(t.Context(), "test.lok8s.dev", spec); err != nil {
				t.Fatalf("Preflight: %v\n%s", err, errBuf.String())
			}
			if err := e.Apply(t.Context(), "test.lok8s.dev", spec, kc); err != nil {
				t.Fatalf("Apply: %v\n%s", err, errBuf.String())
			}
			if !slices.Equal(kinds, []string{""}) {
				t.Errorf("the kinds of the applied entries = %q, want one empty kind", kinds)
			}
		})
	}
}

// bashApplyReadError gives the text of the error line of bootstrap::apply
// for a spec file that it cannot read, without the path, from the bash
// twin. The Go line must have the same text.
func bashApplyReadError(t *testing.T) string {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join(testutil.RepoRoot(t), "internal", "assets", "lok8s", "libs", "bootstrap"))
	if err != nil {
		t.Fatal(err)
	}
	_, body, ok := strings.Cut(string(raw), "\nbootstrap::apply() {\n")
	if !ok {
		t.Fatal("no bootstrap::apply in the bash twin")
	}
	body, _, _ = strings.Cut(body, "\n}\n")
	m := regexp.MustCompile(`(?m)^\s*error "([^"$]*)\$\{cluster_yaml\}"$`).FindAllStringSubmatch(body, -1)
	if len(m) != 1 {
		t.Fatalf("bootstrap::apply has %d error lines that end with the spec path, want 1", len(m))
	}
	return m[0][1]
}

// A spec file that lo cannot read stops the Apply before any entry runs,
// with the line of bootstrap::apply, also with the kind of the caller.
// Before, the Go apply read no provider and the hosting self, and went on.
func TestApplyStopsWhenItCannotReadTheSpec(t *testing.T) {
	text := bashApplyReadError(t)
	if text != "bootstrap: failed to read " {
		t.Fatalf("the bash line is %q, want the text of the Go line", text)
	}
	for _, tc := range []struct {
		name, body, kind string
	}{
		{"a spec that does not parse", "kind: Lo\nmetadata: [\n", ""},
		{"a spec that does not parse, with the kind of the caller", "kind: Lo\nmetadata: [\n", "lo"},
		{"no spec file", "", ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			e, _, _, errBuf, p := testEngine(t)
			kc := writeKubeconfig(t, p)
			spec := filepath.Join(p.Clusters, "test.lok8s.dev", "cluster.lok8s.yaml")
			if err := os.MkdirAll(filepath.Dir(spec), 0o755); err != nil {
				t.Fatal(err)
			}
			if tc.body != "" {
				testutil.WriteFile(t, spec, tc.body)
			}
			e.Kind = tc.kind
			ran := false
			e.ApplyOne = func(ctx context.Context, job Job, stdout, stderr io.Writer) int {
				ran = true
				return 0
			}
			err := e.Apply(t.Context(), "test.lok8s.dev", spec, kc)
			if err == nil || err.Error() != text+spec {
				t.Errorf("err = %v, want %q", err, text+spec)
			}
			if want := "[error] " + text + spec + "\n"; errBuf.String() != want {
				t.Errorf("stderr = %q, want %q", errBuf.String(), want)
			}
			if ran {
				t.Error("an entry ran")
			}
		})
	}
}
