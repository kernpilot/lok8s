package cli

// cmd_assets_test.go — the Go-only eject-model surface: `lo assets
// {list,eject,diff,update}` (no `show`: `diff <rel>` is the per-file
// view), the --no-eject flag, `lo init project`,
// the origin columns of `lo addons`/`lo drivers --list` and the doctor
// line. No twin in the frozen tree, so the tests here ARE the gate (see
// internal/assets for the resolver's own tests).

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/assets"
	"github.com/kernpilot/lok8s/internal/config"
	"github.com/kernpilot/lok8s/internal/domain"
	"github.com/kernpilot/lok8s/internal/testutil"
)

func quietAssets(t *testing.T) {
	t.Helper()
	prev := assets.Stderr
	assets.Stderr = io.Discard
	t.Cleanup(func() {
		assets.Stderr = prev
		assets.SetPolicy(assets.PolicyEject)
		assets.Cleanup()
	})
}

func TestAssetsEjectDiffUpdateRoundTrip(t *testing.T) {
	quietAssets(t)
	t.Setenv("SOURCE_DATE_EPOCH", "0")
	p := synthProject(t)
	testutil.WriteFile(t, filepath.Join(p.Clusters, "a.dev", "cluster.lok8s.yaml"), "kind: Lo\nspec:\n  bootstrap:\n    - cilium\n    - metallb\n    - ./targets/glue\n")

	// --check on a fresh project: exit 1, nothing written.
	stdout, stderr, err := runLo(t, NewRoot(p), "assets", "eject", "--check")
	if !errors.Is(err, ErrHandled) || !strings.Contains(stdout, "would eject addons/cilium\n") || !strings.Contains(stdout, "would eject drivers/lo/cluster\n") || !strings.Contains(stderr, "4 asset(s) would be ejected") {
		t.Fatalf("eject --check: err=%v\nstdout=%s\nstderr=%s", err, stdout, stderr)
	}
	if _, err := os.Stat(filepath.Join(p.Lok8s, "addons")); err == nil {
		t.Fatal("--check wrote into the project")
	}

	// eject (referenced set): cilium, metallb, the lo templates, the CRD.
	stdout, _, err = runLo(t, NewRoot(p), "assets", "eject")
	if err != nil || !strings.Contains(stdout, "ejected 4 asset(s) into .lok8s") {
		t.Fatalf("eject: err=%v stdout=%s", err, stdout)
	}
	for _, rel := range []string{"addons/cilium", "addons/metallb", "drivers/lo/cluster", "libs/inventory/manifests"} {
		if _, err := os.Stat(filepath.Join(p.Lok8s, filepath.FromSlash(rel), assets.MarkerFile)); err != nil {
			t.Errorf("%s: not ejected with a marker", rel)
		}
	}
	if _, err := os.Stat(filepath.Join(p.Lok8s, "addons", "ccm")); err == nil {
		t.Error("an unreferenced addon was ejected")
	}
	// Idempotent + --check now clean (rc 0).
	if stdout, _, err := runLo(t, NewRoot(p), "assets", "eject", "--check"); err != nil || !strings.Contains(stdout, "nothing to eject") {
		t.Errorf("eject --check after eject: err=%v stdout=%s", err, stdout)
	}

	// diff: clean.
	stdout, _, err = runLo(t, NewRoot(p), "assets", "diff", "--check")
	if err != nil || !strings.Contains(stdout, "\naddons/cilium ") || !strings.Contains(stdout, "  addon      local ") || !strings.Contains(stdout, "  addon      builtin ") {
		t.Fatalf("diff clean: err=%v\n%s", err, stdout)
	}

	// Edit a file → local modified; diff --check exits 1; update refuses.
	chart := filepath.Join(p.Lok8s, "addons", "cilium", "chart.yaml")
	testutil.WriteFile(t, chart, "kind: ChartRenderer\nversion: 0.0.0-mine\n")
	stdout, stderr, err = runLo(t, NewRoot(p), "assets", "diff", "--check")
	if !errors.Is(err, ErrHandled) || !strings.Contains(stderr, "1 asset(s) drifted") || !strings.Contains(stdout, "local (modified)  0.0.0-mine") {
		t.Fatalf("diff --check drift: err=%v\nstdout=%s\nstderr=%s", err, stdout, stderr)
	}
	stdout, _, err = runLo(t, NewRoot(p), "assets", "diff", "addons/cilium")
	if err != nil || !strings.Contains(stdout, "chart.yaml                                local modified") {
		t.Fatalf("diff rel: err=%v\n%s", err, stdout)
	}
	stdout, stderr, err = runLo(t, NewRoot(p), "assets", "update", "addons/cilium")
	if !errors.Is(err, ErrHandled) || !strings.Contains(stderr, "1 locally modified file(s)") {
		t.Fatalf("update on conflict: err=%v stderr=%s", err, stderr)
	}
	if raw, _ := os.ReadFile(chart); !strings.Contains(string(raw), "0.0.0-mine") {
		t.Fatal("update overwrote a locally modified file without --force")
	}
	if !strings.Contains(stdout, "local modified") {
		t.Errorf("update did not show the diff first:\n%s", stdout)
	}
	// --force applies and the diff is clean again.
	if _, _, err := runLo(t, NewRoot(p), "assets", "update", "addons/cilium", "--force"); err != nil {
		t.Fatalf("update --force: %v", err)
	}
	if _, _, err := runLo(t, NewRoot(p), "assets", "diff", "--check"); err != nil {
		t.Fatal("still drifted after update --force")
	}

	// --json: stable shape.
	stdout, _, err = runLo(t, NewRoot(p), "assets", "diff", "--json", "addons/cilium")
	if err != nil {
		t.Fatal(err)
	}
	var doc struct {
		Lo     string `json:"lo"`
		Assets []struct {
			Rel     string `json:"rel"`
			Origin  string `json:"origin"`
			Drifted bool   `json:"drifted"`
			Version struct{ Local, Embedded string }
			Marker  *struct{ Lo, EjectedAt string }
			Files   []struct{ Path, State string }
		} `json:"assets"`
	}
	if err := json.Unmarshal([]byte(stdout), &doc); err != nil {
		t.Fatalf("json: %v\n%s", err, stdout)
	}
	if doc.Lo != assets.Version() || len(doc.Assets) != 1 || doc.Assets[0].Rel != "addons/cilium" || doc.Assets[0].Origin != "local" ||
		doc.Assets[0].Marker == nil || doc.Assets[0].Marker.EjectedAt != "1970-01-01T00:00:00Z" || len(doc.Assets[0].Files) == 0 || doc.Assets[0].Files[0].State != "unchanged" {
		t.Errorf("json shape: %+v", doc)
	}

	// diff <rel> is the per-file view (show is gone); unknown rel.
	stdout, _, err = runLo(t, NewRoot(p), "assets", "diff", "addons/cilium")
	if err != nil || !strings.Contains(stdout, "addons/cilium") || !strings.Contains(stdout, "  FILE") || !strings.Contains(stdout, "unchanged") {
		t.Errorf("diff <rel> without the per-file state: err=%v\n%s", err, stdout)
	}
	if _, stderr, err := runLo(t, NewRoot(p), "assets", "diff", "addons/nope"); !errors.Is(err, ErrHandled) || !strings.Contains(stderr, "not an embedded asset: addons/nope") {
		t.Errorf("diff unknown: err=%v stderr=%s", err, stderr)
	}
	if _, stderr, err := runLo(t, NewRoot(p), "assets", "show", "addons/cilium"); err == nil || !strings.Contains(err.Error()+stderr, `unknown command "show"`) {
		t.Errorf("assets show still exists: err=%v stderr=%s", err, stderr)
	}
	stdout, _, err = runLo(t, NewRoot(p), "assets", "list")
	if err != nil || !strings.HasPrefix(stdout, "ASSET ") || !strings.Contains(stdout, "\nchat ") || !strings.Contains(stdout, "  chat       builtin") {
		t.Errorf("list: err=%v\n%s", err, stdout)
	}

	// The Tilt extension is referenced by the project-root Tiltfile, not by
	// a spec: with the loader in place the referenced set grows by one.
	testutil.WriteFile(t, filepath.Join(p.Base, "Tiltfile"), "load('./.lok8s/tilt/Tiltfile', 'lok8s')\nlok8s()\n")
	stdout, _, err = runLo(t, NewRoot(p), "assets", "eject", "--check")
	if !errors.Is(err, ErrHandled) || !strings.Contains(stdout, "would eject tilt\n") {
		t.Errorf("eject --check with a Tiltfile loader: err=%v\n%s", err, stdout)
	}
	stdout, _, err = runLo(t, NewRoot(p), "assets", "list")
	if err != nil || !strings.Contains(stdout, "\ntilt ") || !strings.Contains(stdout, "  tilt       builtin") {
		t.Errorf("list: err=%v\n%s", err, stdout)
	}
	// A double-quoted load() is valid Starlark and `lo tilt up` ejects the
	// extension all the same, so --check must count it as referenced too.
	testutil.WriteFile(t, filepath.Join(p.Base, "Tiltfile"), "load(\"./.lok8s/tilt/Tiltfile\", \"lok8s\")\nlok8s()\n")
	stdout, _, err = runLo(t, NewRoot(p), "assets", "eject", "--check")
	if !errors.Is(err, ErrHandled) || !strings.Contains(stdout, "would eject tilt\n") {
		t.Errorf("eject --check with a double-quoted Tiltfile loader: err=%v\n%s", err, stdout)
	}

	// --all ejects the rest.
	if _, _, err := runLo(t, NewRoot(p), "assets", "eject", "--all"); err != nil {
		t.Fatal(err)
	}
	for _, rel := range []string{"chat", "tilt"} {
		if _, err := os.Stat(filepath.Join(p.Lok8s, rel, assets.MarkerFile)); err != nil {
			t.Errorf("--all did not eject %s", rel)
		}
	}
}

// A cluster spec that lo cannot read stops `assets eject` and `--check`
// before any write, with one line that names the file. On main each of
// these specs was skipped with no message, or read as kind lo (the spec
// that does not parse: its lo cluster templates went into the set, and
// its addons did not), and eject wrote the set without an error.
func TestAssetsEjectRefusesSpecsThatLoCannotRead(t *testing.T) {
	good := "kind: Lo\nspec:\n  bootstrap:\n    - cilium\n"
	for _, tc := range []struct {
		name, spec, want string
	}{
		{"does not parse", "kind: KubeOne\nmetadata: { name: bad\nspec: {}\n",
			"[error] assets: cluster spec holds YAML that lo cannot read: %s\n"},
		{"malformed kind", "kind: ../../evil\n",
			"[error] assets: cluster spec declares a malformed kind: %s\n"},
		{"second document", "kind: Lo\n---\nkind: KubeOne\n",
			"[error] %s holds more than one YAML document. Remove lines 2 to 3 (the '---' at line 2 and everything after it).\n"},
		{"spec.bootstrap that lo cannot read", "kind: KubeOne\nspec:\n  bootstrap:\n    - cilium: { x: .nan }\n",
			"[error] bootstrap: %s holds a plain .nan or .inf value, which lo does not stack\n"},
		{"entry that does not parse", "kind: Lo\nspec:\n  bootstrap:\n    - cilium: { wait: maybe }\n",
			"[error] assets: cannot parse the bootstrap entry 'cilium' of %s\n"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			quietAssets(t)
			p := synthProject(t)
			testutil.WriteFile(t, filepath.Join(p.Clusters, "a.dev", "cluster.lok8s.yaml"), good)
			bad := filepath.Join(p.Clusters, "b.dev", "cluster.lok8s.yaml")
			testutil.WriteFile(t, bad, tc.spec)
			want := fmt.Sprintf(tc.want, bad)
			for _, args := range [][]string{{"assets", "eject", "--check"}, {"assets", "eject"}} {
				stdout, stderr, err := runLo(t, NewRoot(p), args...)
				if !errors.Is(err, ErrHandled) || strings.Contains(stdout, "eject") ||
					!strings.Contains(stderr, want) || strings.Count(stderr, "[error]") != 1 {
					t.Errorf("%v: err=%v\nstdout=%q\nstderr=%q\nwant one error line %q", args, err, stdout, stderr, want)
				}
			}
			for _, d := range []string{"addons", "drivers", "libs"} {
				if _, err := os.Stat(filepath.Join(p.Lok8s, d)); err == nil {
					t.Errorf("a refused eject wrote %s into the project", d)
				}
			}
		})
	}
}

// A spec that lo cannot open is a failed read, not YAML that does not
// parse (inventory: the same message).
func TestAssetsEjectRefusesSpecThatLoCannotOpen(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root reads a file of mode 000")
	}
	quietAssets(t)
	p := synthProject(t)
	bad := filepath.Join(p.Clusters, "b.dev", "cluster.lok8s.yaml")
	testutil.WriteFile(t, bad, "kind: Lo\n")
	if err := os.Chmod(bad, 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(bad, 0o600) })
	want := "[error] assets: cannot read cluster spec: " + bad + "\n"
	for _, args := range [][]string{{"assets", "eject", "--check"}, {"assets", "eject"}} {
		stdout, stderr, err := runLo(t, NewRoot(p), args...)
		if !errors.Is(err, ErrHandled) || strings.Contains(stdout, "eject") ||
			!strings.Contains(stderr, want) || strings.Count(stderr, "[error]") != 1 {
			t.Errorf("%v: err=%v\nstdout=%q\nstderr=%q\nwant one error line %q", args, err, stdout, stderr, want)
		}
	}
	for _, d := range []string{"addons", "drivers", "libs"} {
		if _, err := os.Stat(filepath.Join(p.Lok8s, d)); err == nil {
			t.Errorf("a refused eject wrote %s into the project", d)
		}
	}
}

// A spec that lo cannot reach is a spec that lo cannot read: a domain
// directory that lo cannot search, and a link to a missing file. A domain
// directory with no spec stays a directory without a cluster.
func TestAssetsEjectRefusesSpecThatLoCannotReach(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root searches a directory of mode 000")
	}
	quietAssets(t)
	p := synthProject(t)
	locked := filepath.Join(p.Clusters, "b.dev")
	testutil.WriteFile(t, filepath.Join(locked, "cluster.lok8s.yaml"), "kind: Lo\n")
	if err := os.Chmod(locked, 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(locked, 0o700) })
	link := filepath.Join(p.Clusters, "c.dev", "cluster.lok8s.yaml")
	if err := os.MkdirAll(filepath.Dir(link), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(p.Clusters, "c.dev", "missing.yaml"), link); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(p.Clusters, "d.dev"), 0o700); err != nil {
		t.Fatal(err)
	}
	want := "[error] assets: cannot read cluster spec: " + filepath.Join(locked, "cluster.lok8s.yaml") + "\n" +
		"[error] assets: cannot read cluster spec: " + link + "\n"
	for _, args := range [][]string{{"assets", "eject", "--check"}, {"assets", "eject"}} {
		stdout, stderr, err := runLo(t, NewRoot(p), args...)
		if !errors.Is(err, ErrHandled) || strings.Contains(stdout, "eject") ||
			!strings.Contains(stderr, want) || strings.Count(stderr, "[error]") != 2 {
			t.Errorf("%v: err=%v\nstdout=%q\nstderr=%q\nwant the two error lines %q", args, err, stdout, stderr, want)
		}
	}
	for _, d := range []string{"addons", "drivers", "libs"} {
		if _, err := os.Stat(filepath.Join(p.Lok8s, d)); err == nil {
			t.Errorf("a refused eject wrote %s into the project", d)
		}
	}
}

// A directory with the name of the spec is no cluster spec (domain.Driver
// reads the domain as a deploy domain), so eject skips that domain and
// takes the units of the other specs only. eject --check ends with the
// handled error and its one summary line, because the units of a.dev
// are not ejected yet. No other error line comes, and none names b.dev:
// a check that reads the directory as a spec prints the line of
// addReferenced for a spec that lo cannot read, and refuses.
func TestAssetsEjectSkipsASpecThatIsADirectory(t *testing.T) {
	quietAssets(t)
	p := synthProject(t)
	testutil.WriteFile(t, filepath.Join(p.Clusters, "a.dev", "cluster.lok8s.yaml"), "kind: Lo\nspec:\n  bootstrap:\n    - cilium\n")
	bSpec := filepath.Join(p.Clusters, "b.dev", "cluster.lok8s.yaml")
	testutil.WriteFile(t, filepath.Join(bSpec, "x.yaml"), "kind: KubeOne\n")
	testutil.WriteFile(t, filepath.Join(p.Clusters, "b.dev", "deploy.lok8s.yaml"), "kind: Deploy\n")
	if drv, err := domain.Driver(p.Clusters, "b.dev"); err != nil || drv != "deploy" {
		t.Fatalf("domain.Driver(b.dev) = %q, %v; want deploy", drv, err)
	}
	const summary = "[error] assets: 3 asset(s) would be ejected (run: lo assets eject)\n"
	const units = "would eject addons/cilium\nwould eject drivers/lo/cluster\nwould eject libs/inventory/manifests\n"
	unread := "assets: cannot read cluster spec: " + bSpec
	stdout, stderr, err := runLo(t, NewRoot(p), "assets", "eject", "--check")
	if !errors.Is(err, ErrHandled) || stdout != units || !strings.Contains(stderr, summary) ||
		strings.Count(stderr, "[error]") != 1 || strings.Contains(stderr, "b.dev") || strings.Contains(stderr, unread) {
		t.Errorf("eject --check: err=%v\nstdout=%q\nstderr=%q\nwant the 3 units of a.dev on stdout and only the error line %q", err, stdout, stderr, summary)
	}
	stdout, stderr, err = runLo(t, NewRoot(p), "assets", "eject")
	if err != nil || strings.Contains(stderr, "[error]") || !strings.Contains(stdout, "ejected 3 asset(s) into .lok8s") {
		t.Errorf("eject: err=%v\nstdout=%q\nstderr=%q", err, stdout, stderr)
	}
	for _, rel := range []string{"addons/cilium", "drivers/lo/cluster", "libs/inventory/manifests"} {
		if _, err := os.Stat(filepath.Join(p.Lok8s, filepath.FromSlash(rel), assets.MarkerFile)); err != nil {
			t.Errorf("%s: not ejected with a marker", rel)
		}
	}
	if _, err := os.Stat(filepath.Join(p.Lok8s, "drivers", "kubeone")); err == nil {
		t.Error("eject took the units of the directory in place of the spec")
	}
}

// A clusters directory that lo cannot list hides every spec, so the check
// stops instead of passing on an empty set.
func TestAssetsEjectRefusesClustersThatLoCannotList(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root lists a directory of mode 000")
	}
	quietAssets(t)
	p := synthProject(t)
	testutil.WriteFile(t, filepath.Join(p.Clusters, "b.dev", "cluster.lok8s.yaml"), "kind: Lo\n")
	if err := os.Chmod(p.Clusters, 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(p.Clusters, 0o700) })
	want := "[error] assets: cannot read " + p.Clusters + ": "
	stdout, stderr, err := runLo(t, NewRoot(p), "assets", "eject", "--check")
	if !errors.Is(err, ErrHandled) || strings.Contains(stdout, "eject") ||
		!strings.Contains(stderr, want) || strings.Count(stderr, "[error]") != 1 {
		t.Errorf("err=%v\nstdout=%q\nstderr=%q\nwant one error line that starts %q", err, stdout, stderr, want)
	}
}

// Every spec is checked before the refusal, so the error names each bad
// spec, not only the first one.
func TestAssetsEjectNamesEveryBadSpec(t *testing.T) {
	quietAssets(t)
	p := synthProject(t)
	b := filepath.Join(p.Clusters, "b.dev", "cluster.lok8s.yaml")
	c := filepath.Join(p.Clusters, "c.dev", "cluster.lok8s.yaml")
	testutil.WriteFile(t, b, "kind: KubeOne\nmetadata: { name: bad\n")
	testutil.WriteFile(t, c, "kind: ../../evil\n")
	_, stderr, err := runLo(t, NewRoot(p), "assets", "eject", "--check")
	want := "[error] assets: cluster spec holds YAML that lo cannot read: " + b + "\n" +
		"[error] assets: cluster spec declares a malformed kind: " + c + "\n"
	if !errors.Is(err, ErrHandled) || !strings.Contains(stderr, want) || strings.Count(stderr, "[error]") != 2 {
		t.Errorf("err=%v\nstderr=%q\nwant the two error lines %q", err, stderr, want)
	}
}

// The --no-eject flag on a flag-parsing command: the addon is served from
// the binary, the project stays untouched.
func TestNoEjectFlag(t *testing.T) {
	quietAssets(t)
	p := synthProject(t)
	stdout, _, err := runLo(t, NewRoot(p), "--no-eject", "addons", "cilium")
	if err != nil || !strings.Contains(stdout, "name:    cilium\n") {
		t.Fatalf("addons cilium: err=%v\n%s", err, stdout)
	}
	if strings.Contains(stdout, "path:    "+p.Lok8s) {
		t.Errorf("--no-eject served from the project path:\n%s", stdout)
	}
	if _, err := os.Stat(filepath.Join(p.Lok8s, "addons")); err == nil {
		t.Fatal("--no-eject wrote into the project")
	}
	// Without the flag: ejected.
	if _, _, err := runLo(t, NewRoot(p), "addons", "cilium"); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(p.Lok8s, "addons", "cilium", assets.MarkerFile)); err != nil {
		t.Fatal("addons <name> did not eject on first use")
	}
}

func TestAddonsAndDriversOriginColumns(t *testing.T) {
	quietAssets(t)
	p := synthProject(t)
	testutil.WriteFile(t, filepath.Join(p.Lok8s, "addons", "mine", "kustomization.yaml"), "resources: []\n")
	testutil.WriteFile(t, filepath.Join(p.Clusters, "a.dev", "cluster.lok8s.yaml"), "kind: Lo\nspec:\n  bootstrap:\n    - cilium\n    - mine\n    - ./targets/glue\n")
	if _, _, err := runLo(t, NewRoot(p), "assets", "eject", "addons/metallb"); err != nil {
		t.Fatal(err)
	}
	testutil.WriteFile(t, filepath.Join(p.Lok8s, "addons", "metallb", "values.yaml"), "edited: true\n")

	stdout, _, err := runLo(t, NewRoot(p), "addons", "--origin")
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{
		"NAME                  TYPE      VERSION       ORIGIN              CHART/REPO\n",
		"mine                  raw       -             local-only          -\n",
	} {
		if !strings.Contains(stdout, want) {
			t.Errorf("addons --origin missing %q:\n%s", want, stdout)
		}
	}
	if !strings.Contains(stdout, "   builtin             cilium (") || !strings.Contains(stdout, "   local (modified)    metallb (") {
		t.Errorf("addons --origin verdicts:\n%s", stdout)
	}
	// Default output: no column (byte-parity with the frozen tree).
	stdout, _, _ = runLo(t, NewRoot(p), "addons")
	if strings.Contains(stdout, "ORIGIN") {
		t.Error("origin column shown without --origin")
	}

	stdout, _, err = runLo(t, NewRoot(p), "addons", "--detail", "--origin", "--domain", "a.dev")
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(stdout, "NAME                      CATEGORY        TYPE      VERSION     ORIGIN              CONFIGURE\n") ||
		!strings.Contains(stdout, "  builtin             ") || !strings.Contains(stdout, "  target              per-cluster glue in") {
		t.Errorf("addons --detail --origin:\n%s", stdout)
	}

	stdout, _, err = runLo(t, NewRoot(p), "drivers", "--list", "--origin")
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(stdout, "- lo           builtin\n") || !strings.Contains(stdout, "- kubehz       builtin\n") {
		t.Errorf("drivers --list --origin:\n%s", stdout)
	}
	if _, _, err := runLo(t, NewRoot(p), "assets", "eject", "drivers/kubeone/cluster"); err != nil {
		t.Fatal(err)
	}
	stdout, _, _ = runLo(t, NewRoot(p), "drivers", "--list", "--origin")
	if !strings.Contains(stdout, "- kubeone      local\n") {
		t.Errorf("drivers --list --origin after eject:\n%s", stdout)
	}
	stdout, _, _ = runLo(t, NewRoot(p), "drivers", "--list")
	if strings.Contains(stdout, "builtin") {
		t.Error("origin shown without --origin")
	}
}

func TestInitProject(t *testing.T) {
	quietAssets(t)
	base := t.TempDir()
	p := synthProject(t)
	dir := filepath.Join(base, "myproj")
	stdout, _, err := runLo(t, NewRoot(p), "init", "project", "--path", dir)
	if err != nil {
		t.Fatal(err)
	}
	for _, f := range []string{"clusters/.gitkeep", "lok8s.yaml", ".gitignore", "mise.toml"} {
		if _, err := os.Stat(filepath.Join(dir, f)); err != nil {
			t.Errorf("%s not scaffolded", f)
		}
	}
	// Files only: no .lok8s tree, no .bin (the toolchain is `lo toolchain
	// install`, the one step that touches the network).
	for _, absent := range []string{".lok8s", ".bin"} {
		if _, err := os.Stat(filepath.Join(dir, absent)); err == nil {
			t.Errorf("init project wrote %s", absent)
		}
	}
	for _, gone := range []string{"--no-toolchain", "--groups=core"} {
		if _, _, err := runLo(t, NewRoot(p), "init", "project", "--path", dir, gone); err == nil {
			t.Errorf("%s accepted; init project takes no toolchain flags", gone)
		}
	}
	raw, _ := os.ReadFile(filepath.Join(dir, "lok8s.yaml"))
	if !strings.Contains(string(raw), "kind: Project\nmetadata:\n  name: myproj\n") {
		t.Errorf("lok8s.yaml:\n%s", raw)
	}
	ign, _ := os.ReadFile(filepath.Join(dir, ".gitignore"))
	for _, want := range []string{".bin/*\n", "!.bin/b.yaml\n", ".kubeconfig/\n", ".secrets/\n"} {
		if !strings.Contains(string(ign), want) {
			t.Errorf(".gitignore missing %q", want)
		}
	}
	if !strings.Contains(stdout, "Scaffolded "+dir+"/lok8s.yaml\n") || !strings.Contains(stdout, "Done. Next:\n  cd "+dir+" && lo toolchain install") {
		t.Errorf("stdout:\n%s", stdout)
	}

	// Re-run: existing files kept, .gitignore not duplicated.
	testutil.WriteFile(t, filepath.Join(dir, "lok8s.yaml"), "keep: me\n")
	stdout, _, err = runLo(t, NewRoot(p), "init", "project", "--path", dir)
	if err != nil || !strings.Contains(stdout, "Kept "+dir+"/lok8s.yaml (exists; --force overwrites)\n") {
		t.Fatalf("re-run: err=%v\n%s", err, stdout)
	}
	if raw, _ := os.ReadFile(filepath.Join(dir, "lok8s.yaml")); string(raw) != "keep: me\n" {
		t.Error("re-run overwrote lok8s.yaml")
	}
	if ign2, _ := os.ReadFile(filepath.Join(dir, ".gitignore")); string(ign2) != string(ign) {
		t.Error("re-run changed .gitignore")
	}
	// --force overwrites; a bad name is refused.
	if _, _, err := runLo(t, NewRoot(p), "init", "project", "--path", dir, "-f"); err != nil {
		t.Fatal(err)
	}
	if raw, _ := os.ReadFile(filepath.Join(dir, "lok8s.yaml")); string(raw) == "keep: me\n" {
		t.Error("-f did not overwrite")
	}
	if _, stderr, err := runLo(t, NewRoot(p), "init", "project", "../evil", "--path", dir); !errors.Is(err, ErrHandled) || stderr == "" {
		t.Errorf("bad name accepted: err=%v", err)
	}
	// --env: direnv writes .envrc; both is gone with an error that names
	// the two files it used to write.
	envDir := filepath.Join(base, "envproj")
	if _, _, err := runLo(t, NewRoot(p), "init", "project", "--path", envDir, "--env", "direnv"); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(envDir, ".envrc")); err != nil {
		t.Error("--env direnv wrote no .envrc")
	}
	if _, err := os.Stat(filepath.Join(envDir, "mise.toml")); err == nil {
		t.Error("--env direnv also wrote mise.toml")
	}
	_, stderr, err := runLo(t, NewRoot(p), "init", "project", "--path", filepath.Join(base, "bothproj"), "--env", "both")
	if err == nil || !strings.Contains(err.Error()+stderr, "--env both was removed: one file per project. Use --env mise (the default) or --env direnv") {
		t.Errorf("--env both: err=%v stderr=%q", err, stderr)
	}
	if _, statErr := os.Stat(filepath.Join(base, "bothproj")); statErr == nil {
		t.Error("--env both still scaffolded the project")
	}
}

func TestDoctorAssetsLine(t *testing.T) {
	quietAssets(t)
	p := synthProject(t)
	// Fresh project: "none ejected".
	line := doctorAssetsLine(t, p)
	if !strings.Contains(line, "assets: none ejected") {
		t.Errorf("fresh: %q", line)
	}
	if _, _, err := runLo(t, NewRoot(p), "assets", "eject", "addons/cilium"); err != nil {
		t.Fatal(err)
	}
	if line = doctorAssetsLine(t, p); !strings.Contains(line, "  ✓ assets: 1 local, all in sync with the binary") {
		t.Errorf("in sync: %q", line)
	}
	testutil.WriteFile(t, filepath.Join(p.Lok8s, "addons", "cilium", "chart.yaml"), "edited\n")
	if line = doctorAssetsLine(t, p); !strings.Contains(line, "  ! assets: 1 of 1 local assets drifted (lo assets diff)") {
		t.Errorf("drift: %q", line)
	}
	// A complete vendored tree, no markers, in sync: the line is omitted so
	// doctor stays byte-identical to the frozen implementation.
	root := repoRootDir(t)
	p2 := synthProject(t)
	os.RemoveAll(p2.Lok8s)
	if err := os.Symlink(filepath.Join(root, ".lok8s"), p2.Lok8s); err != nil {
		t.Skip(err)
	}
	if line = doctorAssetsLine(t, p2); line != "" {
		t.Errorf("vendored tree printed %q", line)
	}
}

// doctorAssetsLine runs the doctor's assets section alone.
func doctorAssetsLine(t *testing.T, p *config.Paths) string {
	t.Helper()
	var buf bytes.Buffer
	doctorAssets(&buf, p)
	return buf.String()
}

// `lo assets eject bash` writes the frozen bash implementation into
// .lok8s beside the data units and ejects every data unit the project
// lacks, so the tree is complete; list/diff/update see it like any unit
// and the shim serves the project tree from then on.
func TestAssetsEjectBash(t *testing.T) {
	quietAssets(t)
	t.Setenv(assets.EnvCacheHome, t.TempDir())
	p := synthProject(t)
	testutil.WriteFile(t, filepath.Join(p.Lok8s, "addons", "cilium", "chart.yaml"), "version: 0.0.1-local\n")

	stdout, stderr, err := runLo(t, NewRoot(p), "assets", "eject", "bash")
	if err != nil {
		t.Fatalf("eject bash: %v\n%s", err, stderr)
	}
	// 1 (bash) + every data unit but the pre-existing cilium.
	if want := fmt.Sprintf("ejected %d asset(s) into .lok8s", len(assets.Units())-1); !strings.Contains(stdout, want) {
		t.Fatalf("stdout = %q, want %q", stdout, want)
	}
	for _, f := range []string{"lo", "libs/build", assets.MarkerFile, "addons/metallb/" + assets.MarkerFile, "drivers/lo/cluster/" + assets.MarkerFile, "chat/" + assets.MarkerFile, "tilt/" + assets.MarkerFile} {
		if _, err := os.Stat(filepath.Join(p.Lok8s, filepath.FromSlash(f))); err != nil {
			t.Errorf("%s missing after eject bash", f)
		}
	}
	if raw, _ := os.ReadFile(filepath.Join(p.Lok8s, "addons", "cilium", "chart.yaml")); string(raw) != "version: 0.0.1-local\n" {
		t.Error("the local cilium copy was touched")
	}
	if tree, err := assets.BashTree(p); err != nil || tree.Source != assets.TreeProject || tree.Dir != p.Lok8s {
		t.Errorf("BashTree after eject bash: %+v %v", tree, err)
	}

	stdout, _, err = runLo(t, NewRoot(p), "assets", "list")
	if err != nil || !strings.Contains(stdout, "\nbash ") || !strings.Contains(stdout, "  bash       local ") {
		t.Errorf("list: %v\n%s", err, stdout)
	}
	// A second eject finds the local tree and writes nothing.
	if stdout, stderr, err = runLo(t, NewRoot(p), "assets", "eject", "bash"); err != nil || !strings.Contains(stdout, "nothing to eject") {
		t.Errorf("second eject: %v\n%s%s", err, stdout, stderr)
	}
	// --all never takes bash: a fresh project with --all gets the data
	// units only.
	q := synthProject(t)
	if _, stderr, err := runLo(t, NewRoot(q), "assets", "eject", "--all"); err != nil {
		t.Fatalf("eject --all: %v %s", err, stderr)
	}
	if _, err := os.Stat(filepath.Join(q.Lok8s, "lo")); err == nil {
		t.Error("--all ejected the bash tree")
	}
	if _, err := os.Stat(filepath.Join(q.Lok8s, "tilt", assets.MarkerFile)); err != nil {
		t.Error("--all skipped a data unit")
	}
}
