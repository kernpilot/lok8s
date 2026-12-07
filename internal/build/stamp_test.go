package build

// stamp_test.go: the build stamp of lo build and its check in lo deploy.
// Bash twin: tests/unit/stamp_test.bats; hack/parity-stamp.sh runs
// both implementations against each other.

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/kernpilot/lok8s/internal/config"
	"github.com/kernpilot/lok8s/internal/submodules"
)

var (
	hexA = strings.Repeat("a", 64)
	hexB = strings.Repeat("b", 64)
	hexC = strings.Repeat("c", 64)
	h40  = strings.Repeat("d", 40)
)

// sampleStamp is a stamp with each kind of line.
func sampleStamp() Stamp {
	return Stamp{
		Domain: "d.dev", Artifact: hexA, Docs: 2, Built: "2026-12-06T21:38:00Z", Lo: "0.15.1",
		Store: "clusters/d.dev/secrets", StoreSum: hexB, Project: ".",
		Sources: []submodules.Source{
			{Path: ".", Head: h40, Changes: "clean"},
			{Path: "kine", Head: h40, Changes: "uninitialized"},
			{Path: "lib dir", Head: "none", Changes: "sha256:" + hexC},
		},
	}
}

// sampleText is the text of sampleStamp.
const sampleText = stampComment + "\n" +
	"stamp 1\n" +
	"domain d.dev\n" +
	"artifact sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa 2\n" +
	"built 2026-12-06T21:38:00Z\n" +
	"lo 0.15.1\n" +
	"secrets clusters/d.dev/secrets hmac-sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\n" +
	"project .\n" +
	"source . dddddddddddddddddddddddddddddddddddddddd clean\n" +
	"source kine dddddddddddddddddddddddddddddddddddddddd uninitialized\n" +
	"source lib dir none sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc\n"

// The text of a stamp, and back.
func TestStampBytesAndParseStampAreEachOthersInverse(t *testing.T) {
	s := sampleStamp()
	if got := string(s.Bytes()); got != sampleText {
		t.Fatalf("Bytes:\n%s\nwant:\n%s", got, sampleText)
	}
	got, reason := ParseStamp([]byte(sampleText))
	if reason != "" || !bytes.Equal(got.Bytes(), s.Bytes()) {
		t.Errorf("ParseStamp: got %+v (%q), want %+v", got, reason, s)
	}
	s.Store, s.StoreSum = "", ""
	none := strings.Replace(sampleText, "secrets clusters/d.dev/secrets hmac-sha256:"+hexB, "secrets none", 1)
	if got := string(s.Bytes()); got != none {
		t.Errorf("secrets none:\n%s", got)
	}
	if got, reason := ParseStamp([]byte(none)); reason != "" || got.Store != "" || got.StoreSum != "" {
		t.Errorf("ParseStamp of secrets none: %+v (%q)", got, reason)
	}
}

// Each stamp that does not parse, and its reason (the text of the refusal
// of lo deploy). The bats twin has the same rows.
func TestParseStampGivesTheReasonOfEachRefusal(t *testing.T) {
	lines := strings.SplitAfter(sampleText, "\n")
	lines = lines[:len(lines)-1]
	with := func(i int, line string) string {
		l := slices.Clone(lines)
		l[i] = line
		return strings.Join(l, "")
	}
	without := func(i int) string { return strings.Join(slices.Delete(slices.Clone(lines), i, i+1), "") }
	for _, tc := range []struct{ name, text, want string }{
		{"empty", "", "it ends before the comment line"},
		{"no line end", strings.TrimSuffix(sampleText, "\n"), "the last line has no line end"},
		{"a NUL byte", with(5, "lo 0.15\x00.1\n"), "it holds a NUL byte"},
		{"another comment", with(0, "# a stamp\n"), "line 1 is not the comment of a build stamp"},
		{"a CR line end", with(0, stampComment+"\r\n"), "line 1 is not the comment of a build stamp"},
		{"another format", with(1, "stamp 2\n"), "line 2: the stamp value is not valid"},
		{"no domain line", without(2), "line 3: expected the domain line"},
		{"a domain with a space", with(2, "domain d dev\n"), "line 3: the domain value is not valid"},
		{"a short artifact hash", with(3, "artifact sha256:"+hexA[1:]+" 2\n"), "line 4: the artifact value is not valid"},
		{"no document count", with(3, "artifact sha256:"+hexA+"\n"), "line 4: the artifact value is not valid"},
		{"a local time", with(4, "built 2026-12-06 21:38:00\n"), "line 5: the built value is not valid"},
		{"no version", with(5, "lo \n"), "line 6: the lo value is not valid"},
		{"a store with no digest", with(6, "secrets clusters/d.dev/secrets\n"), "line 7: the secrets value is not valid"},
		{"a store with a control character", with(6, "secrets a\tb hmac-sha256:"+hexB+"\n"), "line 7: the secrets value is not valid"},
		{"a plain hash of the store", with(6, "secrets clusters/d.dev/secrets sha256:"+hexB+"\n"), "line 7: the secrets value is not valid"},
		{"no project line", without(7), "line 8: expected the project line"},
		{"an empty project", with(7, "project \n"), "line 8: the project value is not valid"},
		{"a project with a control character", with(7, "project a\tb\n"), "line 8: the project value is not valid"},
		{"no source line", strings.Join(lines[:8], ""), "it ends before the source line"},
		{"a short head", with(8, "source . abc clean\n"), "line 9: the source value is not valid"},
		{"other changes", with(8, "source . "+h40+" dirty\n"), "line 9: the source value is not valid"},
		{"another line", sampleText + "note x\n", "line 12: expected the source line"},
		{"an empty line", sampleText + "\n", "line 12: expected the source line"},
		{"the order of the paths", with(10, "source a "+h40+" clean\n"), "line 11: the source lines are not in the order of their paths"},
		{"a path twice", with(10, "source kine "+h40+" clean\n"), "line 11: the source lines are not in the order of their paths"},
	} {
		if _, got := ParseStamp([]byte(tc.text)); got != tc.want {
			t.Errorf("%s: got %q, want %q", tc.name, got, tc.want)
		}
	}
}

// The lo version of a stamp: no spaces around it, no leading v before a
// digit, "?" for each byte that is not visible ASCII, "dev" for none.
func TestStampVersionNormalisesTheVersion(t *testing.T) {
	for _, tc := range []struct{ in, want string }{
		{"0.15.1", "0.15.1"},
		{"v0.15.1", "0.15.1"},
		{" v0.15.1\n", "0.15.1"},
		{"", "dev"},
		{" \t\n", "dev"},
		{"dev", "dev"},
		{"vnext", "vnext"},
		{"v", "v"},
		{"0.15 rc", "0.15?rc"},
		{"0.15.1-\xc3\xa9", "0.15.1-??"},
	} {
		if got := StampVersion(tc.in); got != tc.want {
			t.Errorf("%q: got %q, want %q", tc.in, got, tc.want)
		}
	}
}

// The outputs of lo build below PATH_CLUSTERS, for each domain folder, do
// not count for the source identity: exact names only. A temp file of a
// build and a file with another name count (a tmp.values.yaml can be an
// input of the render), and so does each folder whose name is not a domain
// name (.targets/).
func TestExcludedInClustersLeavesOutTheOutputsOfLoBuild(t *testing.T) {
	for _, rel := range []string{
		".active", "d.dev/artifacts.yaml", "d.dev/artifacts.yaml.stamp", "d.dev/artifacts",
		"d.dev/artifacts/Secret.x.sops.yaml", "d.dev/secrets", "d.dev/secrets/a.yaml", "other.cloud/artifacts.yaml",
		"kubehz.in.net/artifacts/x/y.yaml", "D_1-x/secrets/a", "d.dev/.artifacts.stamp.key",
	} {
		if !excludedInClusters(rel) {
			t.Errorf("%s counts, want it left out", rel)
		}
	}
	for _, rel := range []string{
		"kustomization.yaml", ".active2", "d.dev", "d.dev/kustomization.yaml", "d.dev/targets/tmp.yaml",
		"d.dev/sub/artifacts.yaml", "d.dev/artifacts.yaml.bak", "d.dev/tmpx", ".shared/artifacts.yaml",
		".shared/secrets/a", "d.dev/artifacts.yaml.stamp.123", "d.dev/tmp.abc", "d.dev/tmp.values.yaml",
		"d.dev/.artifacts-tmp.1/x", "d.dev/.artifacts-stage.1/x", ".targets/artifacts.yaml",
		".targets/base/secrets/a.yaml", "_d/artifacts.yaml", "-d/secrets/a",
		"d.dev/.artifacts.stamp.key.123", ".targets/.artifacts.stamp.key",
	} {
		if excludedInClusters(rel) {
			t.Errorf("%s is left out, want it to count", rel)
		}
	}
}

// The service directories: each key of each services map, and each path
// that is a string, from services.yaml and services.*.yaml, and from each
// document of a file. A file that does not parse adds nothing. The bats
// twin has one row for each case.
func TestServiceDirsReadsEachServicesFile(t *testing.T) {
	for _, tc := range []struct {
		name  string
		files map[string]string
		want  []string // relative to the project directory, or absolute
	}{
		{
			name: "each file",
			files: map[string]string{
				"services.yaml":        "services:\n  api:\n    path: ./svc/api\n  web: {}\n  num:\n    path: 5\n",
				"services.local.yaml":  "services:\n  api:\n    path: /abs/api\n",
				"services.broken.yaml": "services: [\n",
			},
			want: []string{"/abs/api", "api", "num", "svc/api", "web"},
		},
		{
			name: "each document",
			files: map[string]string{
				"services.yaml": "services:\n  a: {}\n---\nservices:\n  b:\n    path: ./svc/b\n",
			},
			want: []string{"a", "b", "svc/b"},
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			base := t.TempDir()
			for name, body := range tc.files {
				writeFileT(t, filepath.Join(base, name), body)
			}
			got := serviceDirs(base)
			slices.Sort(got)
			var want []string
			for _, d := range tc.want {
				if !filepath.IsAbs(d) {
					d = filepath.Join(base, d)
				}
				want = append(want, d)
			}
			slices.Sort(want)
			if !slices.Equal(got, want) {
				t.Errorf("got %q, want %q", got, want)
			}
		})
	}
}

// stampGit gives the test a git with no host configuration and no GIT_*
// variable of the host.
func stampGit(t *testing.T) {
	t.Helper()
	if _, err := exec.LookPath("git"); err != nil {
		if os.Getenv("CI") != "" {
			t.Fatal("git is not installed, and CI must run the tests with the real git")
		}
		t.Skip("git is not installed")
	}
	home := t.TempDir()
	global := filepath.Join(home, "gitconfig")
	writeFileT(t, global, "")
	for _, kv := range os.Environ() {
		if name, _, _ := strings.Cut(kv, "="); strings.HasPrefix(name, "GIT_") {
			t.Setenv(name, "")
			os.Unsetenv(name)
		}
	}
	for k, v := range map[string]string{
		"HOME": home, "XDG_CONFIG_HOME": home, "GIT_CONFIG_GLOBAL": global, "GIT_CONFIG_NOSYSTEM": "1",
		"GIT_AUTHOR_NAME": "lo test", "GIT_AUTHOR_EMAIL": "test@example.com",
		"GIT_COMMITTER_NAME": "lo test", "GIT_COMMITTER_EMAIL": "test@example.com",
	} {
		t.Setenv(k, v)
	}
}

// gitIn runs the real git in dir and returns its stdout.
func gitIn(t *testing.T, dir string, args ...string) string {
	t.Helper()
	cmd := exec.Command("git", args...)
	cmd.Dir = dir
	var stderr strings.Builder
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		t.Fatalf("git %s: %v\n%s", strings.Join(args, " "), err, stderr.String())
	}
	return string(out)
}

// notInCheckout skips the test when dir is in a git checkout (on CI, it
// fails it).
func notInCheckout(t *testing.T, dir string) {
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

// stampedProject is a project with the domain d.dev, built once by
// Artifacts, so that its artifact has a stamp. With inGit, the project is
// a committed git checkout with one submodule, lib, and a .gitignore that
// ignores the stamp and the stamp key. With noSecrets, the build reads no
// store.
func stampedProject(t *testing.T, inGit, noSecrets bool) (*config.Paths, string) {
	t.Helper()
	if inGit {
		stampGit(t)
	}
	p, domainDir := artifactsProject(t)
	stubRender(t, p, twoDocRender)
	if inGit {
		lib := filepath.Join(t.TempDir(), "lib")
		writeFileT(t, filepath.Join(lib, "lib.yaml"), "a: 1\n")
		gitIn(t, lib, "init", "-q", "-b", "main")
		gitIn(t, lib, "add", ".")
		gitIn(t, lib, "commit", "-q", "-m", "lib")
		writeFileT(t, filepath.Join(p.Base, ".gitignore"), stampGlobs+keyGlobs)
		gitIn(t, p.Base, "init", "-q", "-b", "main")
		gitIn(t, p.Base, "-c", "protocol.file.allow=always", "submodule", "add", "-q", lib, "lib")
		gitIn(t, p.Base, "add", ".gitignore", ".gitmodules", "lib", "clusters")
		gitIn(t, p.Base, "commit", "-q", "-m", "project")
	} else {
		notInCheckout(t, p.Base)
	}
	var errBuf bytes.Buffer
	if err := Artifacts(t.Context(), Options{Paths: p, Domain: "d.dev", SplitOverride: "0", NoSecrets: noSecrets, Stderr: &errBuf, LoVersion: testLoVersion}); err != nil {
		t.Fatalf("lo build: %v\n%s", err, errBuf.String())
	}
	if _, err := os.Stat(StampPath(filepath.Join(domainDir, "artifacts.yaml"))); err != nil {
		t.Fatalf("lo build wrote no stamp: %v\n%s", err, errBuf.String())
	}
	if strings.Contains(errBuf.String(), "stamp") {
		t.Fatalf("lo build warned about the stamp:\n%s", errBuf.String())
	}
	return p, domainDir
}

// stampGlobs and keyGlobs are the .gitignore lines of the stamp and of the
// stamp key (a project from lo init has them).
const (
	stampGlobs = "**/clusters/*/artifacts.yaml.stamp\n**/clusters/*/artifacts.yaml.stamp.*\n"
	keyGlobs   = "**/clusters/*/.artifacts.stamp.key\n**/clusters/*/.artifacts.stamp.key.*\n"
)

// testLoVersion is the lo version that the tests give to lo build and to
// the check of lo deploy. The stamp records it as 1.2.3-test.
const testLoVersion = "v1.2.3-test"

// readStamp reads the stamp of the domain directory.
func readStamp(t *testing.T, domainDir string) Stamp {
	t.Helper()
	raw, err := os.ReadFile(StampPath(filepath.Join(domainDir, "artifacts.yaml")))
	if err != nil {
		t.Fatal(err)
	}
	s, reason := ParseStamp(raw)
	if reason != "" {
		t.Fatalf("the stamp does not parse (%s):\n%s", reason, raw)
	}
	return s
}

// checkStampOf is the check of lo deploy of the artifact of d.dev.
func checkStampOf(t *testing.T, p *config.Paths, domainDir string) (string, error) {
	t.Helper()
	artifact := filepath.Join(domainDir, "artifacts.yaml")
	raw, err := os.ReadFile(artifact)
	if err != nil {
		t.Fatal(err)
	}
	var errBuf bytes.Buffer
	err = CheckStamp(t.Context(), StampCheck{Paths: p, Domain: "d.dev", Artifact: artifact, Content: raw, LoVersion: testLoVersion, Stderr: &errBuf})
	return errBuf.String(), err
}

// lo build writes the stamp: mode 0600, the hash and the documents of the
// artifact, the lo version, the digest of the store, and ". none none" for
// a project in no checkout. lo deploy accepts it with one [warn] line.
func TestArtifactsWritesABuildStamp(t *testing.T) {
	p, domainDir := stampedProject(t, false, false)
	artifact := filepath.Join(domainDir, "artifacts.yaml")
	info, err := os.Lstat(StampPath(artifact))
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Errorf("the stamp has the mode %v, want 0600", info.Mode().Perm())
	}
	s := readStamp(t, domainDir)
	built, err := time.Parse(stampTimeFormat, s.Built)
	if err != nil || time.Since(built) > time.Hour {
		t.Errorf("built %q: %v", s.Built, err)
	}
	// The first build that reads a store makes the stamp key: 64 hex
	// digits and a line end, mode 0600. The secrets line is the HMAC of
	// the records of the store (none: the store is not there).
	keyPath := StampKeyPath(p, "d.dev")
	key, err := os.ReadFile(keyPath)
	if err != nil || !regexp.MustCompile(`^[0-9a-f]{64}\n$`).Match(key) {
		t.Fatalf("the stamp key is not 64 hex digits and a line end (%v)", err)
	}
	if info, err := os.Stat(keyPath); err != nil || info.Mode().Perm() != 0o600 {
		t.Errorf("the stamp key: %v, want the mode 0600", err)
	}
	mac := hmac.New(sha256.New, key[:64])
	raw, _ := os.ReadFile(artifact)
	want := Stamp{
		Domain: "d.dev", Artifact: sha256Hex(raw), Docs: 2, Built: s.Built, Lo: "1.2.3-test",
		Store: ".secrets", StoreSum: hex.EncodeToString(mac.Sum(nil)), Project: "none",
		Sources: []submodules.Source{{Path: ".", Head: "none", Changes: "none"}},
	}
	if !bytes.Equal(s.Bytes(), want.Bytes()) {
		t.Errorf("the stamp:\n%s\nwant:\n%s", s.Bytes(), want.Bytes())
	}
	got, err := checkStampOf(t, p, domainDir)
	if want := "[warn] lo deploy: d.dev is not in a git checkout, so lo cannot tell which source built " + artifact + ".\n"; err != nil || got != want {
		t.Errorf("lo deploy: %v\n%s\nwant:\n%s", err, got, want)
	}
}

// A build whose render did not change the artifact writes the stamp all
// the same, and leaves the artifact untouched (Tilt watches its mtime).
func TestArtifactsWritesTheStampOfAnUnchangedArtifact(t *testing.T) {
	p, domainDir := stampedProject(t, false, false)
	artifact := filepath.Join(domainDir, "artifacts.yaml")
	old := time.Date(2026, 1, 2, 3, 4, 5, 0, time.UTC)
	if err := os.Chtimes(artifact, old, old); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(StampPath(artifact)); err != nil {
		t.Fatal(err)
	}
	if _, err := runArtifacts(t, p); err != nil {
		t.Fatal(err)
	}
	if info, err := os.Stat(artifact); err != nil || !info.ModTime().Equal(old) {
		t.Errorf("lo build wrote the artifact again: %v", err)
	}
	if _, err := os.Stat(StampPath(artifact)); err != nil {
		t.Errorf("no stamp: %v", err)
	}
}

// A failed build changes neither the artifact nor its stamp.
func TestArtifactsKeepsTheStampOfAFailedBuild(t *testing.T) {
	p, domainDir := stampedProject(t, false, false)
	artifact := filepath.Join(domainDir, "artifacts.yaml")
	path := StampPath(artifact)
	before, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	artifactBefore, err := os.ReadFile(artifact)
	if err != nil {
		t.Fatal(err)
	}
	t.Setenv("KUSTOMIZE_STUB_RC", "1")
	if _, err := runArtifacts(t, p); err == nil {
		t.Fatal("the build passed")
	}
	if after, _ := os.ReadFile(path); !bytes.Equal(after, before) {
		t.Errorf("the stamp changed:\n%s", after)
	}
	if after, _ := os.ReadFile(artifact); !bytes.Equal(after, artifactBefore) {
		t.Errorf("the artifact changed:\n%s", after)
	}
}

// A file that changes while the build runs: lo build writes the artifact,
// removes the old stamp, writes no new one, and warns.
func TestArtifactsWritesNoStampWhenTheCheckoutChangesWhileItRuns(t *testing.T) {
	p, domainDir := stampedProject(t, true, false)
	t.Setenv("KUSTOMIZE_STUB_TOUCH", filepath.Join(domainDir, "new.yaml"))
	stderr, err := runArtifacts(t, p)
	if err != nil {
		t.Fatal(err)
	}
	if want := "[warn] lo build: the checkout changed while lo build ran, so it wrote no build stamp. lo deploy refuses this artifact until the next lo build.\n"; !strings.Contains(stderr, want) {
		t.Errorf("stderr:\n%s\nwant the line:\n%s", stderr, want)
	}
	if _, err := os.Lstat(StampPath(filepath.Join(domainDir, "artifacts.yaml"))); err == nil {
		t.Error("the old stamp is still there")
	}
}

// The stamp records the hash of the bytes of the render that finish gets,
// not the bytes at the path of the artifact when it writes the stamp (bash:
// build::artifacts hashes the temp file before the mv).
func TestStampFinishRecordsTheHashOfTheRender(t *testing.T) {
	p, domainDir := stampedProject(t, true, false)
	var errBuf bytes.Buffer
	o := Options{Paths: p, Domain: "d.dev", Stderr: &errBuf, LoVersion: testLoVersion}
	render := []byte("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: c\n")
	if err := beginStamp(t.Context(), &o).finish(t.Context(), filepath.Join(domainDir, "artifacts.yaml"), render); err != nil {
		t.Fatal(err)
	}
	if errBuf.Len() != 0 {
		t.Fatalf("finish warned:\n%s", errBuf.String())
	}
	if got, want := readStamp(t, domainDir).Artifact, sha256Hex(render); got != want {
		t.Errorf("the stamp records the hash %s, want %s (the hash of the render)", got, want)
	}
}

// storeMAC is the HMAC-SHA256 of the sorted records of the store, with the
// text of the stamp key as the key. The values are fixed: the bats twin
// pins the same values, so both implementations give the same keyed
// digest for the same key and store.
func TestStoreMACIsTheKeyedDigestOfTheStore(t *testing.T) {
	store := t.TempDir()
	writeFileT(t, filepath.Join(store, "a.yaml"), "k: v\n")
	key := strings.Repeat("0123456789abcdef", 4)
	const want = "c9331e12096c4a839ed47795412b28ae181f2b4b467fdba9cccfefd6c75201f3"
	if got := storeMAC(store, key); got != want {
		t.Errorf("a store with one file: got %s, want %s", got, want)
	}
	if got := storeMAC(store, strings.Repeat("f", 64)); got == want {
		t.Error("another key gives the same digest")
	}
	if got, want := storeMAC(filepath.Join(store, "none"), key), "081247dc68bb7fafbf13220013a0ab71db8b628d679161f87b5e5bd9e19b1494"; got != want {
		t.Errorf("a store that is not there: got %s, want %s", got, want)
	}
}

// A stamp key that is not valid stays as it is: lo build writes no stamp
// and warns, and lo deploy then refuses the artifact (it has no stamp).
func TestArtifactsWritesNoStampWithAStampKeyThatIsNotValid(t *testing.T) {
	p, domainDir := stampedProject(t, true, false)
	keyPath := StampKeyPath(p, "d.dev")
	writeFileT(t, keyPath, "not a key\n")
	stderr, err := runArtifacts(t, p)
	if err != nil {
		t.Fatal(err)
	}
	if want := "[warn] lo build: lo cannot read or make the stamp key clusters/d.dev/.artifacts.stamp.key, so it wrote no build stamp. lo deploy refuses this artifact until the next lo build.\n"; !strings.Contains(stderr, want) {
		t.Errorf("stderr:\n%s\nwant the line:\n%s", stderr, want)
	}
	if _, err := os.Lstat(StampPath(filepath.Join(domainDir, "artifacts.yaml"))); err == nil {
		t.Error("the old stamp is still there")
	}
	if raw, _ := os.ReadFile(keyPath); string(raw) != "not a key\n" {
		t.Errorf("lo build changed the file at the path of the key: %q", raw)
	}
}

// A file of the store that changes while the build runs (after the
// render, before the stamp): lo build writes the artifact, removes the old
// stamp, writes no new one, and warns. The identity leaves the store out,
// so only the two digests of the store see the change.
func TestArtifactsWritesNoStampWhenTheStoreChangesWhileItRuns(t *testing.T) {
	p, domainDir := stampedProject(t, true, false)
	store := filepath.Join(p.Base, ".secrets")
	if err := os.MkdirAll(store, 0o700); err != nil {
		t.Fatal(err)
	}
	t.Setenv("KUSTOMIZE_STUB_TOUCH", filepath.Join(store, "new.yaml"))
	stderr, err := runArtifacts(t, p)
	if err != nil {
		t.Fatal(err)
	}
	if want := "[warn] lo build: the secret store .secrets changed while lo build ran, so it wrote no build stamp. lo deploy refuses this artifact until the next lo build.\n"; !strings.Contains(stderr, want) {
		t.Errorf("stderr:\n%s\nwant the line:\n%s", stderr, want)
	}
	if strings.Contains(stderr, "the checkout changed") {
		t.Errorf("the identity saw the store:\n%s", stderr)
	}
	if _, err := os.Lstat(StampPath(filepath.Join(domainDir, "artifacts.yaml"))); err == nil {
		t.Error("the old stamp is still there")
	}
}

// breakGit makes the checkout of the project one that git cannot read: its
// .git file names a git directory that does not exist.
func breakGit(t *testing.T, p *config.Paths) {
	t.Helper()
	if err := os.Rename(filepath.Join(p.Base, ".git"), filepath.Join(p.Base, ".git-away")); err != nil {
		t.Fatal(err)
	}
	writeFileT(t, filepath.Join(p.Base, ".git"), "gitdir: "+filepath.Join(p.Base, "no-such-dir")+"\n")
}

// A checkout that git cannot read: lo build removes the old stamp, writes
// no new one and warns, and the build passes.
func TestArtifactsWritesNoStampWhenGitFails(t *testing.T) {
	p, domainDir := stampedProject(t, true, false)
	breakGit(t, p)
	stderr, err := runArtifacts(t, p)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(stderr, "[warn] lo build: lo cannot read the state of the checkout (git exited 128 in '") ||
		!strings.Contains(stderr, "), so it wrote no build stamp. lo deploy refuses this artifact until the next lo build.\n") {
		t.Errorf("stderr:\n%s", stderr)
	}
	if _, err := os.Lstat(StampPath(filepath.Join(domainDir, "artifacts.yaml"))); err == nil {
		t.Error("the old stamp is still there")
	}
}

// lo build warns when git does not ignore the stamp or the stamp key, and
// not when it ignores both. The one [warn] line names each of the two that
// git does not ignore, and its .gitignore line.
func TestArtifactsWarnsWhenGitDoesNotIgnoreTheStamp(t *testing.T) {
	const (
		stamp     = "clusters/d.dev/artifacts.yaml.stamp"
		key       = "clusters/d.dev/.artifacts.stamp.key"
		stampGlob = `"**/clusters/*/artifacts.yaml.stamp"`
		keyGlob   = `"**/clusters/*/.artifacts.stamp.key"`
	)
	p, _ := stampedProject(t, true, false)
	if stderr, _ := runArtifacts(t, p); strings.Contains(stderr, "git does not ignore") {
		t.Errorf("an ignored stamp and key gave a warning:\n%s", stderr)
	}
	for _, tc := range []struct{ name, gitignore, want string }{
		{"neither", "", "[warn] lo build: git does not ignore " + stamp + " and " + key + ". Add " + stampGlob + " and " + keyGlob + " to .gitignore.\n"},
		{"the stamp", keyGlobs, "[warn] lo build: git does not ignore " + stamp + ". Add " + stampGlob + " to .gitignore.\n"},
		{"the key", stampGlobs, "[warn] lo build: git does not ignore " + key + ". Add " + keyGlob + " to .gitignore.\n"},
	} {
		writeFileT(t, filepath.Join(p.Base, ".gitignore"), tc.gitignore)
		stderr, err := runArtifacts(t, p)
		if err != nil {
			t.Fatalf("%s: %v\n%s", tc.name, err, stderr)
		}
		if strings.Count(stderr, "git does not ignore") != 1 || !strings.Contains(stderr, tc.want) {
			t.Errorf("%s: stderr:\n%s\nwant the one line:\n%s", tc.name, stderr, tc.want)
		}
	}
}

// A --no-secrets build makes no stamp key, so lo build checks only the
// stamp: the warning does not name a key that is not there.
func TestArtifactsChecksTheStampKeyOnlyWhenItIsThere(t *testing.T) {
	p, _ := stampedProject(t, true, true)
	if _, err := os.Lstat(StampKeyPath(p, "d.dev")); !os.IsNotExist(err) {
		t.Fatalf("a --no-secrets build made the stamp key (%v)", err)
	}
	writeFileT(t, filepath.Join(p.Base, ".gitignore"), "")
	var errBuf bytes.Buffer
	if err := Artifacts(t.Context(), Options{Paths: p, Domain: "d.dev", SplitOverride: "0", NoSecrets: true, Stderr: &errBuf, LoVersion: testLoVersion}); err != nil {
		t.Fatalf("lo build: %v\n%s", err, errBuf.String())
	}
	want := "[warn] lo build: git does not ignore clusters/d.dev/artifacts.yaml.stamp. Add \"**/clusters/*/artifacts.yaml.stamp\" to .gitignore.\n"
	if got := errBuf.String(); !strings.Contains(got, want) || strings.Contains(got, ".artifacts.stamp.key") {
		t.Errorf("stderr:\n%s\nwant the line:\n%s", got, want)
	}
}

// refusal gives the start and the end of the one [error] line of lo
// deploy, for the artifact a and its stamp s.
type refusal func(t *testing.T, p *config.Paths, a string, s Stamp) (start, end string)

// whole is a refusal whose text the test knows in full.
func whole(f func(t *testing.T, p *config.Paths, a string, s Stamp) string) refusal {
	return func(t *testing.T, p *config.Paths, a string, s Stamp) (string, string) {
		return "[error] refusing to apply d.dev: " + f(t, p, a, s) + "\n", ""
	}
}

// The rows of the check of lo deploy (the design, section 8): each change
// after the build, and the one [error] line that refuses it. An untracked
// file at the top of the checkout refuses the artifact; a file that a git
// exclude hides does not.
func TestCheckStampRefusesAnArtifactThatTheCheckoutDidNotBuild(t *testing.T) {
	const again = " Run 'lo build --domain d.dev' again."
	uncommitted := whole(func(_ *testing.T, _ *config.Paths, a string, s Stamp) string {
		return "the uncommitted changes of the checkout are not the ones lo build saw when it made " + a + " (at commit " + s.Sources[0].Head[:12] + ")." + again
	})
	for _, tc := range []struct {
		name      string
		noSecrets bool
		change    func(t *testing.T, p *config.Paths, domainDir string)
		want      refusal // nil: lo deploy accepts the artifact and prints nothing
	}{
		{"a fresh build", false, nil, nil},
		{"an untracked file at the top of the checkout", false, func(t *testing.T, p *config.Paths, _ string) {
			writeFileT(t, filepath.Join(p.Base, "stray.txt"), "x\n")
		}, uncommitted},
		{"a work folder that .git/info/exclude hides", false, func(t *testing.T, p *config.Paths, _ string) {
			writeFileT(t, filepath.Join(p.Base, ".git", "info", "exclude"), ".work/\n")
			writeFileT(t, filepath.Join(p.Base, ".work", "wt", "clusters", "d.dev", "secrets", "s.yaml"), "x\n")
		}, nil},
		{"no stamp", false, func(t *testing.T, _ *config.Paths, domainDir string) {
			a := filepath.Join(domainDir, "artifacts.yaml")
			if err := os.Remove(StampPath(a)); err != nil {
				t.Fatal(err)
			}
			when := time.Date(2026, 10, 3, 4, 5, 6, 0, time.UTC)
			if err := os.Chtimes(a, when, when); err != nil {
				t.Fatal(err)
			}
		}, whole(func(_ *testing.T, _ *config.Paths, a string, _ Stamp) string {
			return a + " has no build stamp (" + a + ".stamp), so lo cannot tell which checkout built it (the file is from 2026-10-03T04:05:06Z). Run 'lo build --domain d.dev', then 'lo deploy --domain d.dev' again."
		})},
		{"a stamp that does not parse", false, func(t *testing.T, _ *config.Paths, domainDir string) {
			writeFileT(t, StampPath(filepath.Join(domainDir, "artifacts.yaml")), "garbage\n")
		}, whole(func(_ *testing.T, _ *config.Paths, a string, _ Stamp) string {
			return "the build stamp " + a + ".stamp does not parse (line 1 is not the comment of a build stamp)." + again
		})},
		{"another domain", false, func(t *testing.T, _ *config.Paths, domainDir string) {
			editStamp(t, domainDir, "domain d.dev\n", "domain other.dev\n")
		}, whole(func(_ *testing.T, _ *config.Paths, a string, _ Stamp) string {
			return "the build stamp of " + a + " is for the domain other.dev." + again
		})},
		{"an artifact that changed after the build", false, func(t *testing.T, _ *config.Paths, domainDir string) {
			a := filepath.Join(domainDir, "artifacts.yaml")
			raw, err := os.ReadFile(a)
			if err != nil {
				t.Fatal(err)
			}
			writeFileT(t, a, string(raw)+"# edited\n")
		}, whole(func(t *testing.T, _ *config.Paths, a string, s Stamp) string {
			raw, err := os.ReadFile(a)
			if err != nil {
				t.Fatal(err)
			}
			return a + " changed after lo build wrote it (sha256 " + sha256Hex(raw)[:12] + " now, " + s.Artifact[:12] + " in the stamp)." + again
		})},
		{"another lo", false, func(t *testing.T, _ *config.Paths, domainDir string) {
			editStamp(t, domainDir, "\nlo 1.2.3-test\n", "\nlo 0.0.0-other\n")
		}, whole(func(_ *testing.T, _ *config.Paths, a string, _ Stamp) string {
			return "lo 0.0.0-other built " + a + ", and this is lo 1.2.3-test." + again
		})},
		{"a store that changed", false, func(t *testing.T, p *config.Paths, _ string) {
			writeFileT(t, filepath.Join(p.Base, ".secrets", "new.yaml"), "k: v\n")
		}, whole(func(_ *testing.T, _ *config.Paths, a string, _ Stamp) string {
			return "the secret store .secrets changed after lo build made " + a + "." + again
		})},
		{"a store that changed after a build that read none", true, func(t *testing.T, p *config.Paths, _ string) {
			writeFileT(t, filepath.Join(p.Base, ".secrets", "new.yaml"), "k: v\n")
		}, nil},
		{"a stamp key that is gone", false, func(t *testing.T, p *config.Paths, _ string) {
			if err := os.Remove(StampKeyPath(p, "d.dev")); err != nil {
				t.Fatal(err)
			}
		}, whole(func(_ *testing.T, _ *config.Paths, a string, _ Stamp) string {
			return "lo cannot read the stamp key clusters/d.dev/.artifacts.stamp.key, so it cannot compare the secret store .secrets with the build stamp of " + a + "." + again
		})},
		{"another stamp key", false, func(t *testing.T, p *config.Paths, _ string) {
			writeFileT(t, StampKeyPath(p, "d.dev"), strings.Repeat("f", 64)+"\n")
		}, whole(func(_ *testing.T, _ *config.Paths, a string, _ Stamp) string {
			return "the secret store .secrets changed after lo build made " + a + "." + again
		})},
		{"no stamp key after a build that read no store", true, func(t *testing.T, p *config.Paths, _ string) {
			if _, err := os.Lstat(StampKeyPath(p, "d.dev")); err == nil {
				t.Error("a --no-secrets build made a stamp key")
			}
		}, nil},
		{"git fails", false, func(t *testing.T, p *config.Paths, _ string) {
			breakGit(t, p)
		}, func(_ *testing.T, _ *config.Paths, a string, _ Stamp) (string, string) {
			return "[error] refusing to apply d.dev: lo cannot read the state of the checkout (git exited 128 in '",
				"), so it cannot compare it with the build stamp of " + a + ".\n"
		}},
		{"another commit", false, func(t *testing.T, p *config.Paths, _ string) {
			writeFileT(t, filepath.Join(p.Base, "README.md"), "r\n")
			gitIn(t, p.Base, "add", "README.md")
			gitIn(t, p.Base, "commit", "-q", "-m", "readme")
		}, whole(func(t *testing.T, p *config.Paths, a string, s Stamp) string {
			now := strings.TrimSpace(gitIn(t, p.Base, "rev-parse", "HEAD"))
			return "lo build made " + a + " at commit " + s.Sources[0].Head[:12] + " (" + s.Built + "), and the checkout is at " + now[:12] + " now." + again
		})},
		{"a tracked change", false, func(t *testing.T, _ *config.Paths, domainDir string) {
			writeFileT(t, filepath.Join(domainDir, "kustomization.yaml"), "resources: [x]\n")
		}, uncommitted},
		{"an untracked file in the scope", false, func(t *testing.T, _ *config.Paths, domainDir string) {
			writeFileT(t, filepath.Join(domainDir, "targets", "new.yaml"), "kind: X\n")
		}, uncommitted},
		{"a submodule at another commit", false, func(t *testing.T, p *config.Paths, _ string) {
			lib := filepath.Join(p.Base, "lib")
			writeFileT(t, filepath.Join(lib, "more.yaml"), "m\n")
			gitIn(t, lib, "add", "more.yaml")
			gitIn(t, lib, "commit", "-q", "-m", "more")
		}, whole(func(t *testing.T, p *config.Paths, a string, s Stamp) string {
			now := strings.TrimSpace(gitIn(t, filepath.Join(p.Base, "lib"), "rev-parse", "HEAD"))
			return "the repository lib changed after lo build made " + a + " (" + s.Sources[1].Head[:12] + " then, " + now[:12] + " now)." + again
		})},
		{"a submodule with an untracked file", false, func(t *testing.T, p *config.Paths, _ string) {
			writeFileT(t, filepath.Join(p.Base, "lib", "x.yaml"), "x\n")
		}, whole(func(_ *testing.T, _ *config.Paths, a string, _ Stamp) string {
			return "the repository lib changed after lo build made " + a + " (other uncommitted changes)." + again
		})},
	} {
		t.Run(tc.name, func(t *testing.T) {
			p, domainDir := stampedProject(t, true, tc.noSecrets)
			a := filepath.Join(domainDir, "artifacts.yaml")
			s := readStamp(t, domainDir)
			if s.Project != "." || len(s.Sources) != 2 || s.Sources[0].Path != "." || s.Sources[1].Path != "lib" {
				t.Fatalf("the project and the sources of the stamp: %q %+v", s.Project, s.Sources)
			}
			if tc.change != nil {
				tc.change(t, p, domainDir)
			}
			got, err := checkStampOf(t, p, domainDir)
			if tc.want == nil {
				if err != nil || got != "" {
					t.Fatalf("lo deploy refused the artifact: %v\n%s", err, got)
				}
				return
			}
			start, end := tc.want(t, p, a, s)
			if err == nil || !strings.HasPrefix(got, start) || !strings.HasSuffix(got, end) || strings.Count(got, "\n") != 1 {
				t.Errorf("got %v:\n%s\nwant:\n%s...%s", err, got, start, end)
			}
		})
	}
}

// editStamp replaces from with to in the stamp of the domain directory.
func editStamp(t *testing.T, domainDir, from, to string) {
	t.Helper()
	path := StampPath(filepath.Join(domainDir, "artifacts.yaml"))
	raw, err := os.ReadFile(path)
	if err != nil || !bytes.Contains(raw, []byte(from)) {
		t.Fatalf("the stamp has no %q: %v\n%s", from, err, raw)
	}
	writeFileT(t, path, strings.Replace(string(raw), from, to, 1))
}

// siblingProject is the project name in the checkout root, with the
// domain d.dev and the stub of kustomize.
func siblingProject(t *testing.T, root, name string) (*config.Paths, string) {
	t.Helper()
	base := filepath.Join(root, name)
	p := &config.Paths{Base: base, Bin: filepath.Join(base, ".bin"), Lok8s: filepath.Join(base, ".lok8s"), Clusters: filepath.Join(base, "clusters")}
	stubKustomize(t, p)
	domainDir := filepath.Join(p.Clusters, "d.dev")
	writeFileT(t, filepath.Join(domainDir, "kustomization.yaml"), "resources: []\n")
	return p, domainDir
}

// Two projects in one checkout have the same source lines. The project
// line tells them apart: the artifact and the stamp of project a, copied
// into project b, are refused there.
func TestCheckStampRefusesTheStampOfAnotherProjectOfTheCheckout(t *testing.T) {
	stampGit(t)
	root, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	pa, domainA := siblingProject(t, root, "a")
	pb, domainB := siblingProject(t, root, "b")
	t.Setenv("KUBECONFIG", filepath.Join(root, "no-such-kubeconfig.yaml"))
	stubRender(t, pa, twoDocRender)
	writeFileT(t, filepath.Join(root, ".gitignore"), "**/clusters/*/artifacts.yaml\n**/clusters/*/artifacts.yaml.stamp\n**/clusters/*/artifacts.yaml.stamp.*\n")
	gitIn(t, root, "init", "-q", "-b", "main")
	gitIn(t, root, "add", ".")
	gitIn(t, root, "commit", "-q", "-m", "two projects")
	var errBuf bytes.Buffer
	if err := Artifacts(t.Context(), Options{Paths: pa, Domain: "d.dev", SplitOverride: "0", NoSecrets: true, Stderr: &errBuf, LoVersion: testLoVersion}); err != nil {
		t.Fatalf("lo build: %v\n%s", err, errBuf.String())
	}
	s := readStamp(t, domainA)
	if s.Project != "a" || len(s.Sources) != 1 || s.Sources[0].Path != ".." || s.Sources[0].Changes != "clean" {
		t.Fatalf("the stamp of project a: %q %+v", s.Project, s.Sources)
	}
	if got, err := checkStampOf(t, pa, domainA); err != nil || got != "" {
		t.Fatalf("lo deploy of project a: %v\n%s", err, got)
	}
	for _, name := range []string{"artifacts.yaml", "artifacts.yaml.stamp"} {
		raw, err := os.ReadFile(filepath.Join(domainA, name))
		if err != nil {
			t.Fatal(err)
		}
		writeFileT(t, filepath.Join(domainB, name), string(raw))
	}
	got, err := checkStampOf(t, pb, domainB)
	a := filepath.Join(domainB, "artifacts.yaml")
	want := "[error] refusing to apply d.dev: lo build made " + a + " for the project in the folder a of its checkout, and this project is in the folder b. Run 'lo build --domain d.dev' again.\n"
	if err == nil || got != want {
		t.Errorf("lo deploy of project b: %v\n%s\nwant:\n%s", err, got, want)
	}
}

// rebuild builds d.dev of the project p again (the lo version of the
// check), and fails the test when lo build writes no stamp or warns.
func rebuild(t *testing.T, p *config.Paths, domainDir string) Stamp {
	t.Helper()
	stderr, err := runArtifacts(t, p)
	if err != nil || strings.Contains(stderr, "stamp") {
		t.Fatalf("lo build: %v\n%s", err, stderr)
	}
	if got, err := checkStampOf(t, p, domainDir); err != nil || got != "" {
		t.Fatalf("lo deploy after the build: %v\n%s", err, got)
	}
	return readStamp(t, domainDir)
}

// Each input of a render counts, wherever it is in the checkout: an
// untracked shared base outside clusters/, a tracked tmp.values.yaml in a
// domain folder, and the file that a link leads to, also outside the
// checkout. An edit after the build refuses the artifact.
func TestCheckStampRefusesAnEditOfEachInputOfTheCheckout(t *testing.T) {
	for _, tc := range []struct {
		name    string
		prepare func(t *testing.T, p *config.Paths, domainDir string) (edit string)
	}{
		{"an untracked shared base", func(t *testing.T, p *config.Paths, _ string) string {
			path := filepath.Join(p.Base, ".targets", "base", "kustomization.yaml")
			writeFileT(t, path, "resources: []\n")
			return path
		}},
		{"a tracked tmp.values.yaml", func(t *testing.T, p *config.Paths, domainDir string) string {
			path := filepath.Join(domainDir, "tmp.values.yaml")
			writeFileT(t, path, "a: 1\n")
			gitIn(t, p.Base, "add", path)
			gitIn(t, p.Base, "commit", "-q", "-m", "values")
			return path
		}},
		{"the target of a tracked link", func(t *testing.T, p *config.Paths, domainDir string) string {
			target := filepath.Join(t.TempDir(), "values.yaml")
			writeFileT(t, target, "a: 1\n")
			if err := os.Symlink(target, filepath.Join(domainDir, "values.yaml")); err != nil {
				t.Fatal(err)
			}
			gitIn(t, p.Base, "add", filepath.Join(domainDir, "values.yaml"))
			gitIn(t, p.Base, "commit", "-q", "-m", "link")
			return target
		}},
		{"the target of an untracked link", func(t *testing.T, _ *config.Paths, domainDir string) string {
			target := filepath.Join(t.TempDir(), "values.yaml")
			writeFileT(t, target, "a: 1\n")
			if err := os.Symlink(target, filepath.Join(domainDir, "values.yaml")); err != nil {
				t.Fatal(err)
			}
			return target
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			p, domainDir := stampedProject(t, true, false)
			edit := tc.prepare(t, p, domainDir)
			s := rebuild(t, p, domainDir)
			writeFileT(t, edit, "a: 2\n")
			got, err := checkStampOf(t, p, domainDir)
			a := filepath.Join(domainDir, "artifacts.yaml")
			want := "[error] refusing to apply d.dev: the uncommitted changes of the checkout are not the ones lo build saw when it made " + a + " (at commit " + s.Sources[0].Head[:12] + "). Run 'lo build --domain d.dev' again.\n"
			if err == nil || got != want {
				t.Errorf("got %v:\n%s\nwant:\n%s", err, got, want)
			}
		})
	}
}

// A link that leads to a directory outside the checkout: lo cannot
// fingerprint that directory, so lo build removes the old stamp, writes
// no new one and warns with the path of the link, and lo deploy refuses
// the artifact. A link to a directory in the checkout is fine.
func TestArtifactsWritesNoStampForALinkToADirectoryOutsideTheCheckout(t *testing.T) {
	p, domainDir := stampedProject(t, true, false)
	if err := os.Symlink("../../lib", filepath.Join(domainDir, "lib")); err != nil {
		t.Fatal(err)
	}
	rebuild(t, p, domainDir)
	outside, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outside, filepath.Join(domainDir, "base")); err != nil {
		t.Fatal(err)
	}
	stderr, err := runArtifacts(t, p)
	if err != nil {
		t.Fatal(err)
	}
	why := "the link clusters/d.dev/base leads to the directory " + outside + " outside the checkout"
	if want := "[warn] lo build: lo cannot read the state of the checkout (" + why + "), so it wrote no build stamp. lo deploy refuses this artifact until the next lo build.\n"; !strings.Contains(stderr, want) {
		t.Errorf("stderr:\n%s\nwant the line:\n%s", stderr, want)
	}
	a := filepath.Join(domainDir, "artifacts.yaml")
	if _, err := os.Lstat(StampPath(a)); err == nil {
		t.Fatal("the old stamp is still there")
	}
	got, err := checkStampOf(t, p, domainDir)
	if want := "[error] refusing to apply d.dev: " + a + " has no build stamp (" + a + ".stamp)"; err == nil || !strings.HasPrefix(got, want) {
		t.Errorf("lo deploy: %v\n%s", err, got)
	}
}

// notRegular is each entry at the path of a stamp that is not a regular
// file: a named pipe (a read of it blocks), a link to a folder (bash mv
// puts a file into the folder), and a link to a stamp that parses.
var notRegular = []struct {
	name string
	put  func(t *testing.T, path string)
	// kind is the type of the entry, which lo build must not change;
	// folder: the entry is a link to a folder, which must stay empty.
	kind   fs.FileMode
	folder bool
}{
	{"a named pipe", func(t *testing.T, path string) {
		if err := syscall.Mkfifo(path, 0o600); err != nil {
			t.Fatal(err)
		}
	}, fs.ModeNamedPipe, false},
	{"a link to a folder", func(t *testing.T, path string) {
		if err := os.Symlink(t.TempDir(), path); err != nil {
			t.Fatal(err)
		}
	}, fs.ModeSymlink, true},
	{"a link to a stamp", func(t *testing.T, path string) {
		other := filepath.Join(t.TempDir(), "artifacts.yaml.stamp")
		if err := os.Rename(path+".keep", other); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(other, path); err != nil {
			t.Fatal(err)
		}
	}, fs.ModeSymlink, false},
}

// putNotRegular replaces the stamp of the domain directory with the entry
// of put. The stamp of the build stays at <stamp>.keep until put moves it
// (a link to a stamp).
func putNotRegular(t *testing.T, domainDir string, put func(t *testing.T, path string)) string {
	t.Helper()
	path := StampPath(filepath.Join(domainDir, "artifacts.yaml"))
	if err := os.Rename(path, path+".keep"); err != nil {
		t.Fatal(err)
	}
	put(t, path)
	_ = os.Remove(path + ".keep")
	return path
}

// lo deploy refuses a stamp that is not a regular file at once: it does
// not read a named pipe (that read blocks until a writer comes), and it
// does not follow a link, also to a stamp that parses.
func TestCheckStampRefusesAStampThatIsNotARegularFile(t *testing.T) {
	for _, tc := range notRegular {
		t.Run(tc.name, func(t *testing.T) {
			p, domainDir := stampedProject(t, true, false)
			path := putNotRegular(t, domainDir, tc.put)
			a := filepath.Join(domainDir, "artifacts.yaml")
			raw, err := os.ReadFile(a)
			if err != nil {
				t.Fatal(err)
			}
			ctx := t.Context()
			var errBuf bytes.Buffer
			done := make(chan error, 1)
			go func() {
				done <- CheckStamp(ctx, StampCheck{Paths: p, Domain: "d.dev", Artifact: a, Content: raw, LoVersion: testLoVersion, Stderr: &errBuf})
			}()
			select {
			case err = <-done:
			case <-time.After(10 * time.Second):
				// A writer that comes and goes ends the blocked read.
				if f, ferr := os.OpenFile(path, os.O_WRONLY|syscall.O_NONBLOCK, 0); ferr == nil {
					_ = f.Close()
				}
				<-done
				t.Fatal("lo deploy blocked on the stamp")
			}
			want := "[error] refusing to apply d.dev: the build stamp " + path + " is not a regular file. Remove it, then run 'lo build --domain d.dev' again.\n"
			if err == nil || errBuf.String() != want {
				t.Errorf("got %v:\n%s\nwant:\n%s", err, errBuf.String(), want)
			}
		})
	}
}

// lo build does not write over an entry at the path of the stamp that is
// not a regular file: the entry stays, lo build writes no stamp, puts no
// file into a folder that a link leads to, and warns.
func TestArtifactsDoesNotWriteOverAStampThatIsNotARegularFile(t *testing.T) {
	for _, tc := range notRegular {
		t.Run(tc.name, func(t *testing.T) {
			p, domainDir := stampedProject(t, true, false)
			path := putNotRegular(t, domainDir, tc.put)
			target, _ := os.Readlink(path)
			stderr, err := runArtifacts(t, p)
			if err != nil {
				t.Fatal(err)
			}
			if want := "[warn] lo build: the build stamp " + path + " is not a regular file, so lo build did not write over it. Remove it, then run lo build again. Until then, lo deploy refuses this artifact.\n"; !strings.Contains(stderr, want) {
				t.Errorf("stderr:\n%s\nwant the line:\n%s", stderr, want)
			}
			info, err := os.Lstat(path)
			if err != nil || info.Mode().Type() != tc.kind {
				t.Fatalf("the entry at the path of the stamp: %v %v, want the type %v", info, err, tc.kind)
			}
			if now, _ := os.Readlink(path); now != target {
				t.Errorf("the link leads to %q, want %q", now, target)
			}
			if tc.folder {
				if entries, err := os.ReadDir(target); err != nil || len(entries) != 0 {
					t.Errorf("the folder of the link: %d file(s), %v; want none", len(entries), err)
				}
			}
			if left, _ := filepath.Glob(path + ".*"); len(left) != 0 {
				t.Errorf("temp files of the stamp: %q", left)
			}
		})
	}
}

// A project that lo build made in a checkout and that is in no checkout
// now (a copy without .git, as an export gives, or a copy of the artifact
// and its stamp): lo deploy cannot compare the sources, so it refuses the
// stamp of the git build. The checks before it keep their order: a store
// that changed, an artifact that changed and a missing stamp refuse with
// their own lines. A new lo build in the copy writes the stamp of a build
// in no checkout, and lo deploy accepts it with one [warn] line.
func TestCheckStampRefusesTheStampOfAGitBuildWithoutGit(t *testing.T) {
	p, domainDir := stampedProject(t, true, false)
	head := strings.TrimSpace(gitIn(t, p.Base, "rev-parse", "HEAD"))
	for _, dir := range []string{filepath.Join(p.Base, ".git"), filepath.Join(p.Base, "lib", ".git")} {
		if err := os.RemoveAll(dir); err != nil {
			t.Fatal(err)
		}
	}
	notInCheckout(t, p.Base)
	a := filepath.Join(domainDir, "artifacts.yaml")
	if s := readStamp(t, domainDir); s.Project != "." || len(s.Sources) != 2 || s.Sources[0].Head == "none" {
		t.Fatalf("the stamp is not the stamp of a checkout: %q %+v", s.Project, s.Sources)
	}
	got, err := checkStampOf(t, p, domainDir)
	want := "[error] refusing to apply d.dev: lo build made " + a + " in a git checkout (at commit " + head[:12] + "), and the project is in no git checkout now, so lo cannot compare the sources. Deploy from the checkout that built it, or run 'lo build --domain d.dev' again.\n"
	if !errors.Is(err, ErrHandled) || got != want {
		t.Fatalf("got %v:\n%s\nwant:\n%s", err, got, want)
	}
	for _, tc := range []struct {
		name, want   string
		change, undo func(t *testing.T)
	}{
		{"a store that changed", "the secret store .secrets changed after lo build made ", func(t *testing.T) {
			writeFileT(t, filepath.Join(p.Base, ".secrets", "new.yaml"), "k: v\n")
		}, func(t *testing.T) {
			if err := os.Remove(filepath.Join(p.Base, ".secrets", "new.yaml")); err != nil {
				t.Fatal(err)
			}
		}},
		{"an artifact that changed", " changed after lo build wrote it (sha256 ", func(t *testing.T) {
			raw, err := os.ReadFile(a)
			if err != nil {
				t.Fatal(err)
			}
			writeFileT(t, a, string(raw)+"# edited\n")
		}, func(*testing.T) {}},
		{"no stamp", " has no build stamp (", func(t *testing.T) {
			if err := os.Remove(StampPath(a)); err != nil {
				t.Fatal(err)
			}
		}, func(*testing.T) {}},
	} {
		tc.change(t)
		got, err := checkStampOf(t, p, domainDir)
		if err == nil || !strings.HasPrefix(got, "[error] refusing to apply d.dev: ") || !strings.Contains(got, tc.want) || strings.Count(got, "\n") != 1 {
			t.Errorf("%s: got %v:\n%s\nwant one [error] line with: %s", tc.name, err, got, tc.want)
		}
		tc.undo(t)
	}
	var errBuf bytes.Buffer
	if err := Artifacts(t.Context(), Options{Paths: p, Domain: "d.dev", SplitOverride: "0", Stderr: &errBuf, LoVersion: testLoVersion}); err != nil {
		t.Fatalf("lo build in the copy: %v\n%s", err, errBuf.String())
	}
	if s := readStamp(t, domainDir); s.gitBuild() {
		t.Fatalf("the stamp of the build in the copy is the stamp of a git build: %q %+v", s.Project, s.Sources)
	}
	got, err = checkStampOf(t, p, domainDir)
	if want := "[warn] lo deploy: d.dev is not in a git checkout, so lo cannot tell which source built " + a + ".\n"; err != nil || got != want {
		t.Errorf("after the build in the copy: %v\n%s\nwant:\n%s", err, got, want)
	}
}

// The stamp of a project in a folder named "none" of its checkout also has
// the line "project none". Its first source line tells it from the stamp
// of a build in no checkout, so lo deploy in no checkout refuses it.
func TestCheckStampRefusesTheStampOfAFolderNamedNoneWithoutGit(t *testing.T) {
	p, domainDir := stampedProject(t, false, false)
	a := filepath.Join(domainDir, "artifacts.yaml")
	editStamp(t, domainDir, "\nproject none\nsource . none none\n", "\nproject none\nsource .. "+strings.Repeat("c", 40)+" clean\n")
	got, err := checkStampOf(t, p, domainDir)
	want := "[error] refusing to apply d.dev: lo build made " + a + " in a git checkout (at commit cccccccccccc), and the project is in no git checkout now, so lo cannot compare the sources. Deploy from the checkout that built it, or run 'lo build --domain d.dev' again.\n"
	if !errors.Is(err, ErrHandled) || got != want {
		t.Errorf("got %v:\n%s\nwant:\n%s", err, got, want)
	}
}

// Only a stamp with the line "project none" and the one source line
// ". none none" is the stamp of a build in no checkout.
func TestStampGitBuild(t *testing.T) {
	commit := strings.Repeat("a", 40)
	for _, tc := range []struct {
		name, project string
		src           submodules.Source
		want          bool
	}{
		{"a build in no checkout", "none", submodules.Source{Path: ".", Head: "none", Changes: "none"}, false},
		{"the top of a checkout", ".", submodules.Source{Path: ".", Head: commit, Changes: "clean"}, true},
		{"a folder named none of a checkout", "none", submodules.Source{Path: "..", Head: commit, Changes: "clean"}, true},
		{"a checkout with no commit", ".", submodules.Source{Path: ".", Head: "none", Changes: "sha256:" + strings.Repeat("b", 64)}, true},
		// The project folder "." and the folder "sub", each with the source
		// line of no checkout, are git builds. The "." row catches a
		// gitBuild that treats "." like "none". The "sub" row catches a
		// gitBuild that compares the folder with "." only.
		{"the top of a checkout with the source line of no checkout", ".", submodules.Source{Path: ".", Head: "none", Changes: "none"}, true},
		{"a project folder with the source line of no checkout", "sub", submodules.Source{Path: ".", Head: "none", Changes: "none"}, true},
		{"project none with other changes", "none", submodules.Source{Path: ".", Head: "none", Changes: "clean"}, true},
		{"project none at another path", "none", submodules.Source{Path: "..", Head: "none", Changes: "none"}, true},
	} {
		s := Stamp{Project: tc.project, Sources: []submodules.Source{tc.src}}
		if got := s.gitBuild(); got != tc.want {
			t.Errorf("%s: gitBuild() = %v, want %v", tc.name, got, tc.want)
		}
	}
}

// isCancel reports whether err is the error of a cancel as it is (not
// wrapped, and no other error with the cancel in its chain).
func isCancel(err error) bool {
	return errors.Is(err, context.Canceled) && err.Error() == context.Canceled.Error()
}

// A cancel (Ctrl-C) makes the git calls of the identity fail. lo deploy
// returns the error of the cancel as it is: no refusal line.
func TestCheckStampReturnsACancelAsItIs(t *testing.T) {
	p, domainDir := stampedProject(t, true, false)
	a := filepath.Join(domainDir, "artifacts.yaml")
	raw, err := os.ReadFile(a)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	var errBuf bytes.Buffer
	err = CheckStamp(ctx, StampCheck{Paths: p, Domain: "d.dev", Artifact: a, Content: raw, LoVersion: testLoVersion, Stderr: &errBuf})
	if !isCancel(err) || errBuf.Len() != 0 {
		t.Errorf("got %v:\n%s\nwant the error of the cancel and no line", err, errBuf.String())
	}
}

// A cancel after the render, before the second read of the identity: the
// finish of the stamp returns the error of the cancel as it is, prints no
// warning and keeps the old stamp.
func TestStampFinishReturnsACancelAsItIs(t *testing.T) {
	p, domainDir := stampedProject(t, true, false)
	path := StampPath(filepath.Join(domainDir, "artifacts.yaml"))
	before, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var errBuf bytes.Buffer
	o := Options{Paths: p, Domain: "d.dev", Stderr: &errBuf, LoVersion: testLoVersion}
	ctx, cancel := context.WithCancel(t.Context())
	sb := beginStamp(ctx, &o)
	cancel()
	err = sb.finish(ctx, filepath.Join(domainDir, "artifacts.yaml"), []byte("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: c\n"))
	if !isCancel(err) || errBuf.Len() != 0 {
		t.Errorf("got %v:\n%s\nwant the error of the cancel and no line", err, errBuf.String())
	}
	if after, _ := os.ReadFile(path); !bytes.Equal(after, before) {
		t.Errorf("the stamp changed:\n%s", after)
	}
}

// lo build after a cancel: it stops after the first read of the identity
// with the error of the cancel as it is, prints no stamp warning, and
// keeps the old artifact and the old stamp.
func TestArtifactsReturnsACancelAsItIs(t *testing.T) {
	p, domainDir := stampedProject(t, true, false)
	a := filepath.Join(domainDir, "artifacts.yaml")
	artifact, _ := os.ReadFile(a)
	stamp, _ := os.ReadFile(StampPath(a))
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	var errBuf bytes.Buffer
	err := Artifacts(ctx, Options{Paths: p, Domain: "d.dev", SplitOverride: "0", Stderr: &errBuf, LoVersion: testLoVersion})
	if !isCancel(err) || strings.Contains(errBuf.String(), "stamp") {
		t.Errorf("got %v:\n%s\nwant the error of the cancel and no stamp warning", err, errBuf.String())
	}
	if now, _ := os.ReadFile(a); !bytes.Equal(now, artifact) {
		t.Error("the artifact changed")
	}
	if now, _ := os.ReadFile(StampPath(a)); !bytes.Equal(now, stamp) {
		t.Errorf("the stamp changed:\n%s", now)
	}
}

// lo deploy checks the bytes that it applies (StampCheck.Content), not the
// file on disk: the bytes of the build pass after the file on disk
// changed, and other bytes are refused while the file on disk is the one
// of the build.
func TestCheckStampJudgesTheBytesThatItIsGiven(t *testing.T) {
	p, domainDir := stampedProject(t, true, false)
	a := filepath.Join(domainDir, "artifacts.yaml")
	built, err := os.ReadFile(a)
	if err != nil {
		t.Fatal(err)
	}
	check := func(content []byte) (string, error) {
		var errBuf bytes.Buffer
		err := CheckStamp(t.Context(), StampCheck{Paths: p, Domain: "d.dev", Artifact: a, Content: content, LoVersion: testLoVersion, Stderr: &errBuf})
		return errBuf.String(), err
	}
	edited := append(slices.Clone(built), "# edited\n"...)
	writeFileT(t, a, string(edited))
	if got, err := check(built); err != nil || got != "" {
		t.Errorf("the bytes of the build, with other bytes on disk: %v\n%s", err, got)
	}
	writeFileT(t, a, string(built))
	got, err := check(edited)
	if want := "[error] refusing to apply d.dev: " + a + " changed after lo build wrote it (sha256 " + sha256Hex(edited)[:12] + " now, "; err == nil || !strings.HasPrefix(got, want) {
		t.Errorf("other bytes, with the bytes of the build on disk: %v\n%s\nwant the line that starts with:\n%s", err, got, want)
	}
}

// A file that git assumes unchanged or skips in the work tree: git status
// does not show an edit of it, the identity does. The flag is set before
// the build, so only the edit differs.
func TestCheckStampRefusesAnEditOfAFileThatGitDoesNotCompare(t *testing.T) {
	for _, flag := range []string{"assume-unchanged", "skip-worktree"} {
		t.Run(flag, func(t *testing.T) {
			p, domainDir := stampedProject(t, true, false)
			const rel = "clusters/d.dev/kustomization.yaml"
			gitIn(t, p.Base, "update-index", "--"+flag, "--", rel)
			s := rebuild(t, p, domainDir)
			writeFileT(t, filepath.Join(p.Base, rel), "resources: [x]\n")
			if st := gitIn(t, p.Base, "status", "--porcelain", "--", rel); st != "" {
				t.Fatalf("git status shows the edit: %q", st)
			}
			a := filepath.Join(domainDir, "artifacts.yaml")
			got, err := checkStampOf(t, p, domainDir)
			if want := "[error] refusing to apply d.dev: the uncommitted changes of the checkout are not the ones lo build saw when it made " + a + " (at commit " + s.Sources[0].Head[:12] + "). Run 'lo build --domain d.dev' again.\n"; err == nil || got != want {
				t.Errorf("got %v:\n%s\nwant:\n%s", err, got, want)
			}
		})
	}
}

// The identity leaves out the store of the build also where no other rule
// hides it: PATH_SECRETS names vault/ at the top of the checkout, which git
// does not ignore and which is not a domain folder or the flat .secrets.
// A file that comes into that store after a --no-secrets build (which
// records no store) does not refuse the artifact.
func TestStampExcludeLeavesOutAStoreThatNoOtherRuleHides(t *testing.T) {
	p, domainDir := stampedProject(t, true, true)
	vault := filepath.Join(p.Base, "vault")
	writeFileT(t, filepath.Join(vault, "a.yaml"), "k: v\n")
	p.SecretsEnv, p.SecretsEnvSet = vault, true
	store, text := stampStore(p, "d.dev")
	if store != vault || text != "vault" {
		t.Fatalf("the store: %q %q, want %q vault", store, text, vault)
	}
	phys, err := filepath.EvalSymlinks(vault)
	if err != nil {
		t.Fatal(err)
	}
	file := filepath.Join(phys, "a.yaml")
	if !stampExclude(p, store)(file) {
		t.Error("the identity counts a file of the store")
	}
	if stampExclude(p, filepath.Join(p.Base, "other"))(file) {
		t.Fatal("another rule hides vault/: the test does not test the exclusion of the store")
	}
	var errBuf bytes.Buffer
	if err := Artifacts(t.Context(), Options{Paths: p, Domain: "d.dev", SplitOverride: "0", NoSecrets: true, Stderr: &errBuf, LoVersion: testLoVersion}); err != nil || strings.Contains(errBuf.String(), "stamp") {
		t.Fatalf("lo build --no-secrets: %v\n%s", err, errBuf.String())
	}
	writeFileT(t, filepath.Join(vault, "new.yaml"), "k: v\n")
	if got, err := checkStampOf(t, p, domainDir); err != nil || got != "" {
		t.Errorf("a new file of the store: %v\n%s", err, got)
	}
}
