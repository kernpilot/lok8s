package assets

// version_test.go covers the version fallback to the embedded VERSION, the
// BuildVersion stamp of every build, and the Go version of the operator image.

import (
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/testutil"
	"gopkg.in/yaml.v3"
)

// The operator image builds lo from this tree with GOTOOLCHAIN=local, so its
// golang tag must equal the root go.mod `go` line. An older tag cannot build
// the module. A newer one tests another Go than CI and the release, which
// read go.mod. Dependabot does not follow this tag.
func TestOperatorImageGoMatchesGoMod(t *testing.T) {
	t.Parallel()
	root := testutil.RepoRoot(t)
	// CRLF endings and backslash line continuations are folded first, so a
	// FROM instruction is always one line.
	read := func(rel string) string {
		raw, err := os.ReadFile(filepath.Join(root, rel))
		if err != nil {
			t.Fatal(err)
		}
		s := strings.ReplaceAll(string(raw), "\r\n", "\n")
		return regexp.MustCompile(`\\\n[ \t]*`).ReplaceAllString(s, " ")
	}
	mod := regexp.MustCompile(`(?m)^go (\S+)$`).FindStringSubmatch(read("go.mod"))
	if mod == nil {
		t.Fatal("go.mod has no `go` line")
	}
	// Each FROM instruction whose image is golang: in any case, indented, with
	// --platform or a registry prefix, with a tag, a digest or neither. The
	// version is the tag up to the first character that is not a digit or a
	// dot; an image without a readable version fails.
	from := regexp.MustCompile(`(?mi)^[ \t]*FROM[ \t]+(?:--platform=\S+[ \t]+)?(?:\S+/)?golang((?:[:@]\S*)?)(?:[ \t]|$)`)
	img := from.FindAllStringSubmatch(read("operator/Dockerfile"), -1)
	if len(img) == 0 {
		t.Fatal("operator/Dockerfile has no `FROM golang` line")
	}
	ver := regexp.MustCompile(`^:([0-9][0-9.]*)`)
	for _, m := range img {
		v := ver.FindStringSubmatch(m[1])
		switch {
		case v == nil:
			t.Errorf("operator/Dockerfile uses golang%s, which has no Go version tag this test can read (an ARG, latest, a digest or no tag); go.mod says go %s", m[1], mod[1])
		case v[1] != mod[1]:
			t.Errorf("operator/Dockerfile uses golang:%s, go.mod says go %s", v[1], mod[1])
		}
	}
}

func TestVersionFallsBackToEmbedded(t *testing.T) {
	prev := BuildVersion
	t.Cleanup(func() { BuildVersion = prev })
	BuildVersion = ""
	emb, _ := readEmbedded("VERSION")
	if Version() != strings.TrimSpace(string(emb)) {
		t.Errorf("Version() = %q, embedded VERSION = %q", Version(), emb)
	}
	BuildVersion = "9.9.9"
	if Version() != "9.9.9" {
		t.Errorf("stamped version ignored: %s", Version())
	}
}

// stampVersionLimit is the limit that stamp::version in utils/stamp.sh puts
// on LOK8S_BINARY_VERSION: 1 to 64 visible ASCII characters. The test below
// builds the line of stamp::version from it and compiles it, so the two
// cannot drift apart.
const stampVersionLimit = `^[!-~]{1,64}$`

// The binary sets LOK8S_BINARY_VERSION to Version() each time it runs the
// bash tree (shimEnv in internal/cli/shim.go). stamp::version in
// utils/stamp.sh uses that value only when it matches stampVersionLimit,
// else it reads the VERSION file of the tree. A version out of the limit
// thus gives a routed command another lo version in its stamp than the
// binary, and nothing fails. The test finds the line of the limit as a
// whole line of the body of stamp::version in the embedded stamp.sh, so a
// change of the limit there fails here first.
//
// Rows: the embedded VERSION (BuildVersion empty: the Makefile stamps that
// text, and goreleaser stamps it for a release tag, without the leading v),
// the release tag as written (v<VERSION>), the snapshot version that
// snapshot.version_template of .goreleaser.yaml makes (snapshotVersion),
// and the stamp of this test binary when its build set one.
func TestVersionFitsTheLimitOfTheBashStamp(t *testing.T) {
	raw, err := readEmbedded("utils/stamp.sh")
	if err != nil {
		t.Fatal(err)
	}
	// The body of stamp::version: from its first line to the first line
	// that is only "}".
	text := string(raw)
	start := strings.Index(text, "\nstamp::version() {\n")
	if start < 0 {
		t.Fatal("utils/stamp.sh has no function stamp::version")
	}
	body, _, ok := strings.Cut(text[start+1:], "\n}\n")
	if !ok {
		t.Fatal("utils/stamp.sh: the function stamp::version has no end line")
	}
	// A whole line of the body, without its leading and trailing blanks. A
	// comment line never equals it, so a commented-out copy of the line
	// does not count.
	line := `if [[ "${_b}" =~ ` + stampVersionLimit + ` ]]; then`
	found := false
	for l := range strings.SplitSeq(body, "\n") {
		if strings.TrimSpace(l) == line {
			found = true
			break
		}
	}
	if !found {
		t.Fatalf("stamp::version in utils/stamp.sh has no line %q: make stampVersionLimit the same as the limit of stamp::version", line)
	}
	limit := regexp.MustCompile(stampVersionLimit)

	prev := BuildVersion
	t.Cleanup(func() { BuildVersion = prev })
	BuildVersion = ""
	embedded := Version()
	type row struct{ name, build string }
	rows := []row{
		{"the embedded VERSION", ""},
		{"a release tag as written", "v" + embedded},
		{"a goreleaser snapshot", snapshotVersion(t, embedded)},
	}
	if prev != "" {
		rows = append(rows, row{"the stamp of this test binary", prev})
	}
	for _, r := range rows {
		BuildVersion = r.build
		if v := Version(); !limit.MatchString(v) {
			t.Errorf("%s: BuildVersion %q gives Version() = %q, which stamp::version refuses (it takes 1 to 64 visible ASCII characters)", r.name, r.build, v)
		}
	}
}

// snapshotShortCommit is the length of the short commit in the snapshot
// row: 12 hex characters, a representative length. goreleaser renders
// .ShortCommit with `git show --format=%h`, the default abbreviation of
// git: the bit length of the approximate number of objects divided by 2
// (a remainder adds 1), at least 7. That is 12 for a repository of fewer
// than 2^24 objects, and 8 for this repository today. A longer
// abbreviation is out of the model: a prefix that is not unique, a
// core.abbrev setting, a repository of 2^24 objects or more, or the full
// commit (40 characters, or 64 in a SHA-256 repository, which no VERSION
// fits). With the full commit of 40, the row would be red for a VERSION
// of more than 14 characters, which a real snapshot still fits.
const snapshotShortCommit = 12

// snapshotVersion is the version that snapshot.version_template of
// .goreleaser.yaml gives for a snapshot of version, with a short commit of
// snapshotShortCommit characters. It reads the key under snapshot: with a
// YAML parse. The test knows the two actions of the template by their exact
// text (between {{ and }}, trimmed): the version and the short commit. Any
// other action fails the test, also one that holds both, such as
// printf "%s-%s" .Version .ShortCommit.
func snapshotVersion(t *testing.T, version string) string {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join(testutil.RepoRoot(t), ".goreleaser.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	var cfg struct {
		Snapshot struct {
			VersionTemplate string `yaml:"version_template"`
		} `yaml:"snapshot"`
	}
	if err = yaml.Unmarshal(raw, &cfg); err != nil {
		t.Fatalf(".goreleaser.yaml: %v", err)
	}
	tmpl := cfg.Snapshot.VersionTemplate
	if tmpl == "" {
		t.Fatal(".goreleaser.yaml has no snapshot.version_template")
	}
	actions := regexp.MustCompile(`\{\{[^}]*\}\}`)
	var unknown []string
	out := actions.ReplaceAllStringFunc(tmpl, func(action string) string {
		switch strings.TrimSpace(action[2 : len(action)-2]) {
		case `envOrDefault "LOK8S_VERSION" .Version`:
			return version
		case `.ShortCommit`:
			return strings.Repeat("f", snapshotShortCommit)
		}
		unknown = append(unknown, action)
		return ""
	})
	if len(unknown) > 0 {
		t.Fatalf("the snapshot.version_template of .goreleaser.yaml has actions that this test does not know: %q", unknown)
	}
	// An action with a } in it escapes the pattern, so the template without
	// the matched actions must hold no {{ and no }}. The check reads the
	// template, not the output: a VERSION with braces does not fail it.
	if rest := actions.ReplaceAllString(tmpl, ""); strings.Contains(rest, "{{") || strings.Contains(rest, "}}") {
		t.Fatalf("the snapshot.version_template of .goreleaser.yaml has an action that this test cannot read: %q", tmpl)
	}
	return out
}

// Every build stamps BuildVersion through the same -X flag: the Makefile,
// goreleaser and the operator image. A build that stamps another symbol
// (the retired internal/cli.version) ships `lo version` as the embedded
// VERSION with no release stamp and nothing fails.
func TestBuildVersionFlagIsStampedByEveryBuild(t *testing.T) {
	t.Parallel()
	root := testutil.RepoRoot(t)
	const flag = "-X github.com/kernpilot/lok8s/internal/assets.BuildVersion="
	for _, rel := range []string{"Makefile", ".goreleaser.yaml", "operator/Dockerfile"} {
		raw, err := os.ReadFile(filepath.Join(root, rel))
		if err != nil {
			t.Fatal(err)
		}
		if !strings.Contains(string(raw), flag) {
			t.Errorf("%s does not stamp BuildVersion (want %q)", rel, flag)
		}
		if strings.Contains(string(raw), "internal/cli.version=") {
			t.Errorf("%s stamps the retired internal/cli.version symbol", rel)
		}
	}
}
