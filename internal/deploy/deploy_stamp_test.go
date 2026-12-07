package deploy

// deploy_stamp_test.go: with RequireStamp, Apply and ApplyFiltered check
// the build stamp of the artifact before kubectl runs (B747). The rows of
// the check itself are in internal/build/stamp_test.go.

import (
	"crypto/sha256"
	"encoding/hex"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/kernpilot/lok8s/internal/build"
	"github.com/kernpilot/lok8s/internal/submodules"
)

// applyRoutes are the two routes of lo deploy: the full apply and the
// label subset.
var applyRoutes = map[string]func(d *Deployer, t *testing.T) error{
	"Apply": func(d *Deployer, t *testing.T) error { return d.Apply(t.Context(), "test.lok8s.dev") },
	"ApplyFiltered": func(d *Deployer, t *testing.T) error {
		return d.ApplyFiltered(t.Context(), "test.lok8s.dev", "lok8s.dev/type", "platform")
	},
}

// inNoCheckout skips the test when dir is in a git checkout (on CI, it
// fails it): the stamp of the test is the stamp of a project in no
// checkout.
func inNoCheckout(t *testing.T, dir string) {
	t.Helper()
	for d := dir; ; d = filepath.Dir(d) {
		if _, err := os.Lstat(filepath.Join(d, ".git")); err == nil {
			if os.Getenv("CI") != "" {
				t.Fatalf("the temp directory is inside a git checkout (%s), and CI must run this test", d)
			}
			t.Skipf("the temp directory is inside a git checkout (%s)", d)
		}
		if filepath.Dir(d) == d {
			return
		}
	}
}

// An artifact without a build stamp: one [error] line, and no kubectl call.
func TestApplyRefusesAnArtifactWithoutABuildStamp(t *testing.T) {
	for name, apply := range applyRoutes {
		t.Run(name, func(t *testing.T) {
			f := &fakeRunner{}
			d, _, errBuf, domainDir := newDeployer(t, f, artifactYAML)
			d.RequireStamp, d.Runner = true, f
			artifact := filepath.Join(domainDir, "artifacts.yaml")
			when := time.Date(2026, 10, 3, 4, 5, 6, 0, time.UTC)
			if err := os.Chtimes(artifact, when, when); err != nil {
				t.Fatal(err)
			}
			if err := apply(d, t); err == nil {
				t.Fatal("the apply passed")
			}
			want := "[error] refusing to apply test.lok8s.dev: " + artifact + " has no build stamp (" + artifact + ".stamp), so lo cannot tell which checkout built it (the file is from 2026-10-03T04:05:06Z). Run 'lo build --domain test.lok8s.dev', then 'lo deploy --domain test.lok8s.dev' again.\n"
			if errBuf.String() != want {
				t.Errorf("stderr = %q\nwant     %q", errBuf.String(), want)
			}
			if len(f.calls) != 0 {
				t.Errorf("calls: %q", f.calls)
			}
		})
	}
}

// sha256Text is the SHA-256 of text, as hex.
func sha256Text(text string) string {
	sum := sha256.Sum256([]byte(text))
	return hex.EncodeToString(sum[:])
}

// writeStampOf writes the build stamp of the artifact at the path artifact
// for the bytes content: a project in no checkout, no store, lo
// 1.2.3-test.
func writeStampOf(t *testing.T, artifact, content string) {
	t.Helper()
	s := build.Stamp{
		Domain: "test.lok8s.dev", Artifact: sha256Text(content), Docs: 3,
		Built: "2026-12-06T21:38:00Z", Lo: "1.2.3-test", Project: "none",
		Sources: []submodules.Source{{Path: ".", Head: "none", Changes: "none"}},
	}
	if err := os.WriteFile(build.StampPath(artifact), s.Bytes(), 0o600); err != nil {
		t.Fatal(err)
	}
}

// An artifact with a valid stamp of a project in no checkout: one [warn]
// line, and the apply runs. Without RequireStamp (the operator hook), the
// apply runs with no stamp at all.
func TestApplyAcceptsAnArtifactWithAValidBuildStamp(t *testing.T) {
	for name, apply := range applyRoutes {
		t.Run(name, func(t *testing.T) {
			f := &fakeRunner{}
			d, _, errBuf, domainDir := newDeployer(t, f, artifactYAML)
			inNoCheckout(t, d.Paths.Base)
			if err := apply(d, t); err != nil {
				t.Fatalf("without RequireStamp: %v\n%s", err, errBuf.String())
			}
			f.calls, f.applied = nil, nil
			errBuf.Reset()

			d.RequireStamp, d.Runner, d.LoVersion = true, f, "v1.2.3-test"
			artifact := filepath.Join(domainDir, "artifacts.yaml")
			writeStampOf(t, artifact, artifactYAML)
			if err := apply(d, t); err != nil {
				t.Fatalf("with a valid stamp: %v\n%s", err, errBuf.String())
			}
			want := "[warn] lo deploy: test.lok8s.dev is not in a git checkout, so lo cannot tell which source built " + artifact + ".\n"
			if !strings.HasPrefix(errBuf.String(), want) || strings.Contains(errBuf.String(), "[error]") {
				t.Errorf("stderr = %q\nwant     %q", errBuf.String(), want)
			}
			if len(f.applied) == 0 {
				t.Error("kubectl apply did not run")
			}
			for _, c := range f.calls {
				if !strings.HasPrefix(c, "kubectl ") {
					t.Errorf("a call that is not kubectl: %q", c)
				}
			}
		})
	}
}

// The pair of the row above: the stamp of the artifact of that row, and
// an artifact with one byte changed. One [error] line, and no kubectl
// call: the row above passes also with no hash check, this row does not.
func TestApplyRefusesAnArtifactThatDiffersFromItsStampByOneByte(t *testing.T) {
	edited := strings.Replace(artifactYAML, "name: networking", "name: networkinG", 1)
	if len(edited) != len(artifactYAML) || edited == artifactYAML {
		t.Fatal("the edit is not one byte")
	}
	for name, apply := range applyRoutes {
		t.Run(name, func(t *testing.T) {
			f := &fakeRunner{}
			d, _, errBuf, domainDir := newDeployer(t, f, edited)
			d.RequireStamp, d.Runner, d.LoVersion = true, f, "v1.2.3-test"
			artifact := filepath.Join(domainDir, "artifacts.yaml")
			writeStampOf(t, artifact, artifactYAML)
			if err := apply(d, t); err == nil {
				t.Fatal("the apply passed")
			}
			want := "[error] refusing to apply test.lok8s.dev: " + artifact + " changed after lo build wrote it (sha256 " + sha256Text(edited)[:12] + " now, " + sha256Text(artifactYAML)[:12] + " in the stamp). Run 'lo build --domain test.lok8s.dev' again.\n"
			if errBuf.String() != want {
				t.Errorf("stderr = %q\nwant     %q", errBuf.String(), want)
			}
			if len(f.calls) != 0 {
				t.Errorf("calls: %q", f.calls)
			}
		})
	}
}
