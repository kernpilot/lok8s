package domain

import (
	"bytes"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/testutil"
)

func TestResolvePrecedence(t *testing.T) {
	clusters := t.TempDir()
	var warn bytes.Buffer

	// Terminal default with nothing set.
	os.Unsetenv("DOMAIN_NAME")
	if got := Resolve("", clusters, &warn); got != "lok8s.dev" {
		t.Errorf("default: got %q", got)
	}

	// .active wins over the default.
	testutil.WriteFile(t, filepath.Join(clusters, ".active"), "alpha.dev\n")
	if got := Resolve("", clusters, &warn); got != "alpha.dev" {
		t.Errorf(".active: got %q", got)
	}

	// Env outranks .active, with a notice when they disagree.
	t.Setenv("DOMAIN_NAME", "beta.cloud")
	warn.Reset()
	if got := Resolve("", clusters, &warn); got != "beta.cloud" {
		t.Errorf("env: got %q", got)
	}
	if !strings.Contains(warn.String(), "notice: using DOMAIN_NAME=beta.cloud") {
		t.Errorf("expected disagreement notice, got %q", warn.String())
	}

	// Explicit flag outranks everything, silently.
	warn.Reset()
	if got := Resolve("gamma.app", clusters, &warn); got != "gamma.app" {
		t.Errorf("explicit: got %q", got)
	}
	if warn.Len() != 0 {
		t.Errorf("explicit resolution must not warn: %q", warn.String())
	}
}

func TestResolveInvalidActiveWarnsAndFallsBack(t *testing.T) {
	clusters := t.TempDir()
	os.Unsetenv("DOMAIN_NAME")
	testutil.WriteFile(t, filepath.Join(clusters, ".active"), "../evil\n")
	var warn bytes.Buffer
	if got := Resolve("", clusters, &warn); got != "lok8s.dev" {
		t.Errorf("got %q, want fallback", got)
	}
	if !strings.Contains(warn.String(), "invalid domain in clusters/.active") {
		t.Errorf("expected invalid warning, got %q", warn.String())
	}
}

func TestSpecDriver(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()

	// Lowercased happy path.
	spec := filepath.Join(dir, "cluster.lok8s.yaml")
	testutil.WriteFile(t, spec, "kind: KubeOne\n")
	if got, err := SpecDriver(spec, ""); err != nil || got != "kubeone" {
		t.Errorf("got %q, %v", got, err)
	}

	// Missing key: error without fallback, fallback otherwise.
	testutil.WriteFile(t, spec, "metadata: {name: x}\n")
	if _, err := SpecDriver(spec, ""); !errors.Is(err, ErrNoDriver) {
		t.Errorf("missing kind: err = %v, want ErrNoDriver", err)
	}
	if got, err := SpecDriver(spec, "?"); err != nil || got != "?" {
		t.Errorf("fallback: got %q, %v", got, err)
	}

	// Missing file behaves like a missing key.
	if _, err := SpecDriver(filepath.Join(dir, "nope.yaml"), ""); !errors.Is(err, ErrNoDriver) {
		t.Errorf("missing file: err = %v, want ErrNoDriver", err)
	}

	// Malformed values are NEVER defaulted — even with a fallback.
	testutil.WriteFile(t, spec, "kind: ../lo\n")
	if _, err := SpecDriver(spec, "?"); !errors.Is(err, ErrMalformedDriver) {
		t.Errorf("malformed kind: err = %v, want ErrMalformedDriver", err)
	}

	// More than one YAML document (SpecLayout): never defaulted either, for
	// every reader of the driver (kubehz, addons, inventory, status, use,
	// doctor, recover). Bash twin: domain::spec_driver rc 2.
	testutil.WriteFile(t, spec, "kind: KubeOne\n---\nkind: Lo\n")
	if got, err := SpecDriver(spec, "lo"); !errors.Is(err, ErrSpecLayout) || !errors.Is(err, ErrMalformedDriver) || got != "" {
		t.Errorf("second document: got %q, %v; want ErrSpecLayout (an ErrMalformedDriver)", got, err)
	}
}

// TestSpecDriverKindShapes pins the shapes of the kind (specKind) that yq
// and yaml.v3 can read in two ways. Each is malformed, never defaulted, in
// both implementations; a null or empty kind is no kind. The bash twin has
// the same rows in tests/unit/domain_driver_single_source_test.bats.
//
// A pin row keeps the answer that SpecDriver gave before this rule (a
// decode into a struct with a string field, and the shape guard): it fails
// only when that answer changes. Every other row failed before this rule,
// for the reason that its comment names.
func TestSpecDriverKindShapes(t *testing.T) {
	t.Parallel()
	const malformed = specKindMalformed
	cases := []specKindCase{
		// A kind that is not a scalar: the decode failed, and SpecDriver
		// gave the fallback.
		{"a list", "kind: [lo]\n", malformed},
		{"a block list", "kind:\n  - lo\n", malformed},
		{"a mapping", "kind: {name: lo}\n", malformed},
		{"a block mapping", "kind:\n  name: lo\n", malformed},
		// More than one kind key: yq's path gives the last one, and the
		// decode failed (a field set twice).
		{"two kind keys", "kind: KubeOne\nkind: Lo\n", malformed},
		{"a plain and a quoted kind key", "kind: KubeOne\n\"kind\": Lo\n", malformed},
		// A scalar with another tag than !!str or !!null. The decode read
		// a bool and a custom tag as the text, it decoded a binary (bG9v is
		// loo), and it failed on !!int and !!float with a text that is not a
		// number. Pin rows: an int and a float (the shape guard refused the
		// text).
		{"a bool", "kind: false\n", malformed},
		{"a true bool", "kind: true\n", malformed},
		{"the tag !!int on a name", "kind: !!int lo\n", malformed},
		{"the tag !!float on a name", "kind: !!float lo\n", malformed},
		{"a custom tag", "kind: !x lo\n", malformed},
		{"the tag !", "kind: ! lo\n", malformed},
		{"a binary", "kind: !!binary bG9v\n", malformed},
		{"an int", "kind: 1\n", malformed},
		{"a float", "kind: 1.5\n", malformed},
		// A merge key in the top mapping: yq's path follows it, and the
		// decode followed the plain one and read the others as other keys.
		{"a merge key", "<<: {kind: Lo}\n", malformed},
		{"a merge key from an alias", "base: &b {kind: Lo}\n<<: *b\n", malformed},
		{"a quoted merge key", "\"<<\": x\nkind: Lo\n", malformed},
		{"the tag !!merge", "kind: Lo\n!!merge extra: {a: b}\n", malformed},
		{"an alias key that names <<", "a: &m \"<<\"\n*m : x\nkind: Lo\n", malformed},
		// The text << with the tag !!null: IsMergeKey reads the text, and
		// the bash twin compares the text with tostring.
		{"a quoted << with the tag !!null", "!!null \"<<\": {kind: X}\nkind: Lo\n", malformed},
		{"a plain << with the tag !!null", "!!null <<: {kind: X}\nkind: Lo\n", malformed},
		// An alias as a key that names kind: yq's path and yqsem match the
		// alias key by its own name, so neither reads it as kind.
		{"an alias key that names the key kind", "a: &k kind\n*k : Lo\n", malformed},
		{"an alias key with the name kind", "a: &kind x\n*kind : Lo\n", malformed},
		// An alias as a key counts as a merge key (IsMergeKey), whatever it
		// names, as in the cluster_name reads: the decode read such a key as
		// the text that it names, and the kind read gave Lo. An alias key
		// below the top mapping does not count. Bash twin: "reports each
		// alias key in the top mapping as rc 2".
		{"an alias key that names another text", "a: &m other\n*m : x\nkind: Lo\n", malformed},
		{"an alias key after the kind", "kind: Lo\na: &m b\n*m : c\n", malformed},
		{"an alias key below the top mapping", "kind: Lo\nx: {a: &m b, *m : c}\n", "lo"},
		// A text that is not a bare name before the lowercase: the Kelvin
		// sign lowercases to k (strings.ToLower), and the shape guard read
		// kubeone. Pin rows: a NUL and a text over two lines (the shape
		// guard refused them).
		{"the Kelvin sign", "kind: \"\\u212Aubeone\"\n", malformed},
		{"a NUL", "kind: \"lo\\0\"\n", malformed},
		{"a text over two lines", "kind: |\n  lo\n  x\n", malformed},
		// An alias as the kind counts with the node that it names: the last
		// anchor of that name before the alias. The decode read an alias to
		// a bool or a custom tag as the text, and failed on an alias to a
		// list. Pin rows: an alias to a name, to the last anchor and to a
		// null (the decode resolved the alias in the same way).
		{"an alias to a list", "base: &d [lo]\nkind: *d\n", malformed},
		{"an alias to a bool", "base: &d false\nkind: *d\n", malformed},
		{"an alias to a custom tag", "base: &d !x lo\nkind: *d\n", malformed},
		{"an alias to a name", "base: &d KubeOne\nkind: *d\n", "kubeone"},
		{"an alias to the last anchor", "a: &d Lo\nkind: *d\nb: &d KubeOne\n", "lo"},
		{"an alias to a null", "base: &d ~\nkind: *d\n", ""},
		// An alias as the kind in a file with a key name twice in one
		// mapping. The bash twin finds the anchor with yq's `...`, which
		// skips an earlier entry of a repeated name: in the first row it
		// read Lo, and yaml.v3 reads KubeOne (the anchor in the earlier
		// entry of o.m). Pin row: a key twice and no alias. Bash twin:
		// "reads an alias as the kind as the node that it names".
		{"an alias as the kind with its anchor in an earlier entry", "a: &k Lo\no: {m: &k KubeOne, m: 1}\nkind: *k\n", malformed},
		{"an alias as the kind and a key twice after it", "a: &k Lo\nkind: *k\nx: {k: 1, k: 2}\n", malformed},
		{"a key twice and a kind with no alias", "x: {k: 1, k: 2}\nkind: Lo\n", "lo"},
		// A null or empty kind is no kind. Pin rows.
		{"an empty kind", "kind:\nmetadata: {name: x}\n", ""},
		{"a ~", "kind: ~\n", ""},
		{"an empty text", "kind: \"\"\n", ""},
		{"the tag !!null", "kind: !!null lo\n", ""},
		{"an empty !!str", "kind: !!str\nmetadata: {name: x}\n", ""},
		{"an empty kind before a key with the tag !", "kind:\n! x: y\n", ""},
		// A list or a mapping with the tag !!null is no kind: yq reads it as
		// a null. specKind refused it as a kind that is not a scalar. Bash
		// twin: "reads a list or a mapping with the tag !!null as no kind".
		{"a list with the tag !!null", "kind: !!null [a]\n", ""},
		{"a mapping with the tag !!null", "kind: !!null {a: b}\n", ""},
		{"a block list with the tag !!null", "kind: !!null\n  - a\n", ""},
		{"a block mapping with the tag !!null", "kind: !!null\n  a: b\n", ""},
		{"an alias to a list with the tag !!null", "x: &a !!null [a]\nkind: *a\n", ""},
		// Shapes that read as the kind. Pin rows.
		{"a quoted key", "\"kind\": KubeOne\n", "kubeone"},
		{"a single-quoted key", "'kind': KubeOne\n", "kubeone"},
		{"a key with the tag !!str", "!!str kind: KubeOne\n", "kubeone"},
		{"a value with the tag !!str", "kind: !!str KubeOne\n", "kubeone"},
		{"a quoted value", "kind: \"KubeOne\"\n", "kubeone"},
		{"an anchor on the value", "kind: &k KubeOne\n", "kubeone"},
		// A key kind with the tag !!null is not the kind key (yq's ==
		// gives false for a null). Pin rows: the decode read such a key as
		// a null, not as the field kind. The bash twin's path read it as
		// the kind key.
		{"a key kind with the tag !!null", "!!null kind: KubeOne\nkind: Lo\n", "lo"},
		{"only a key kind with the tag !!null", "!!null kind: KubeOne\n", ""},
		// A byte order mark (BOM) at the start of a later line: both readers
		// read the file, and the key after the BOM is not the key kind. Pin
		// rows.
		{"a BOM before a key after the kind", "kind: KubeOne\n\xef\xbb\xbfa: 1\n", "kubeone"},
		{"a BOM before the key kind after another key", "a: 1\n\xef\xbb\xbfkind: KubeOne\n", ""},
	}
	checkSpecKinds(t, cases)
	// A file that does not parse gives no kind too (ErrNoDriver or the
	// fallback), so a row with no kind passes also when it does not parse.
	// Each such row must parse: the rows that one reader refuses are in
	// TestSpecDriverParserDifferences.
	for _, c := range cases {
		if c.want != "" {
			continue
		}
		spec := filepath.Join(t.TempDir(), "cluster.lok8s.yaml")
		testutil.WriteFile(t, spec, c.src)
		if _, err := ParseSpec(spec); err != nil {
			t.Errorf("%s: ParseSpec: %v; a row with no kind must parse", c.name, err)
		}
	}
}

// TestSpecDriverParserDifferences pins the answers of SpecDriver for files
// that yq and yaml.v3 do not parse in the same way: one reader refuses the
// file and the other reads it. Then one implementation gives no kind (the
// fallback, when given) and the other the kind, never another kind. The
// parsers are not made equal: the rows show a change of either parser. The
// bash twin pins its own answers in
// tests/unit/domain_driver_single_source_test.bats.
func TestSpecDriverParserDifferences(t *testing.T) {
	t.Parallel()
	checkSpecKinds(t, []specKindCase{
		// yq refuses a comment with no blank after a quoted value, and
		// yaml.v3 reads the kind.
		{"a comment with no blank after a quoted kind", "kind: \"KubeOne\"#comment\n", "kubeone"},
		// yaml.v3 refuses a dot in an anchor name, and yq reads the kind.
		{"a dot in the anchor name of the kind", "kind: &a.b KubeOne\n", ""},
		// Both readers refuse a flow mapping with no blank after the colon:
		// both implementations give no kind.
		{"a flow mapping with no blank after the colon", "{kind:[lo]}\n", ""},
	})
}

// specKindCase is a row of TestSpecDriverKindShapes and
// TestSpecDriverParserDifferences: want is a kind, "" (no kind) or
// specKindMalformed.
type specKindCase struct{ name, src, want string }

const specKindMalformed = "malformed"

// checkSpecKinds runs SpecDriver on the spec text of each row, with no
// fallback and with the fallback lo. A malformed row wants a refusal of the
// kind, not of the layout: ErrSpecLayout wraps ErrMalformedDriver, so a row
// that the layout check refuses would pass without the second check.
func checkSpecKinds(t *testing.T, cases []specKindCase) {
	t.Helper()
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			t.Parallel()
			spec := filepath.Join(t.TempDir(), "cluster.lok8s.yaml")
			testutil.WriteFile(t, spec, c.src)
			for _, fallback := range []string{"", "lo"} {
				got, err := SpecDriver(spec, fallback)
				switch c.want {
				case specKindMalformed:
					if !errors.Is(err, ErrMalformedDriver) || errors.Is(err, ErrSpecLayout) || got != "" {
						t.Errorf("fallback %q: got %q, %v; want ErrMalformedDriver, not ErrSpecLayout", fallback, got, err)
					}
				case "":
					want, wantErr := fallback, error(nil)
					if fallback == "" {
						wantErr = ErrNoDriver
					}
					if got != want || !errors.Is(err, wantErr) {
						t.Errorf("fallback %q: got %q, %v; want %q, %v", fallback, got, err, want, wantErr)
					}
				default:
					if err != nil || got != c.want {
						t.Errorf("fallback %q: got %q, %v; want %q", fallback, got, err, c.want)
					}
				}
			}
		})
	}
}

func TestDriver(t *testing.T) {
	t.Parallel()
	clusters := t.TempDir()
	testutil.WriteFile(t, filepath.Join(clusters, "a.dev", "cluster.lok8s.yaml"), "kind: Lo\n")
	testutil.WriteFile(t, filepath.Join(clusters, "d.app", "deploy.lok8s.yaml"), "kind: Deploy\n")

	if got, err := Driver(clusters, "a.dev"); err != nil || got != "lo" {
		t.Errorf("cluster domain: got %q, %v", got, err)
	}
	if got, err := Driver(clusters, "d.app"); err != nil || got != "deploy" {
		t.Errorf("deploy domain: got %q, %v", got, err)
	}
	if _, err := Driver(clusters, "missing.io"); err == nil {
		t.Error("missing domain: expected error")
	}
}

func TestRequireDriverMismatchMessage(t *testing.T) {
	t.Parallel()
	clusters := t.TempDir()
	testutil.WriteFile(t, filepath.Join(clusters, "b.cloud", "cluster.lok8s.yaml"), "kind: KubeOne\n")

	var buf bytes.Buffer
	err := RequireDriver("lo", clusters, "b.cloud", "registry management", &buf)
	if err == nil {
		t.Fatal("expected error")
	}
	want := "error: domain 'b.cloud' uses the 'kubeone' driver — registry management is a 'lo'-driver (local cluster) feature."
	if !strings.Contains(buf.String(), want) {
		t.Errorf("message = %q, want to contain %q", buf.String(), want)
	}
}

// A cluster spec with two YAML documents: the gate names the layout (the
// line `lo provision` prints), not "no readable spec" (issue #272). The
// other refusals keep the old message. Bash twin: the require_driver
// cases in tests/unit/domain_resolve_test.bats.
func TestRequireDriverNamesTheSpecLayout(t *testing.T) {
	t.Parallel()
	clusters := t.TempDir()
	two := filepath.Join(clusters, "two.dev", "cluster.lok8s.yaml")
	testutil.WriteFile(t, two, "kind: Lo\n---\nkind: KubeOne\n")
	testutil.WriteFile(t, filepath.Join(clusters, "bad.dev", "cluster.lok8s.yaml"), "kind: ../lo\n")

	var buf bytes.Buffer
	err := RequireDriver("lo", clusters, "two.dev", "registry management", &buf)
	if !IsSpecLayout(err) {
		t.Fatalf("two documents: err = %v, want ErrSpecLayout", err)
	}
	want := "[error] " + two + " holds more than one YAML document. Remove lines 2 to 3 (the '---' at line 2 and everything after it).\n"
	if buf.String() != want {
		t.Errorf("two documents: message = %q, want %q", buf.String(), want)
	}

	for d, want := range map[string]string{
		"missing.dev": "error: domain 'missing.dev' has no readable cluster/deploy spec under clusters/ — cannot run registry management\n",
		"bad.dev":     "error: domain 'bad.dev' has no readable cluster/deploy spec under clusters/ — cannot run registry management\n",
	} {
		buf.Reset()
		if err := RequireDriver("lo", clusters, d, "registry management", &buf); err == nil || IsSpecLayout(err) {
			t.Errorf("%s: err = %v, want the no-readable-spec refusal", d, err)
		}
		if buf.String() != want {
			t.Errorf("%s: message = %q, want %q", d, buf.String(), want)
		}
	}
}

// A directory in place of cluster.lok8s.yaml is no cluster spec (bash
// `[[ -f ]]`). Without a deploy.lok8s.yaml the gate gives the
// no-readable-spec refusal. With one beside it, the domain is a deploy
// domain. Bash twin: the require_driver directory case in
// tests/unit/domain_resolve_test.bats.
func TestRequireDriverSpecIsADirectory(t *testing.T) {
	t.Parallel()
	clusters := t.TempDir()
	for _, d := range []string{"dir.dev", "dirdeploy.dev"} {
		if err := os.MkdirAll(filepath.Join(clusters, d, "cluster.lok8s.yaml"), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	testutil.WriteFile(t, filepath.Join(clusters, "dirdeploy.dev", "deploy.lok8s.yaml"), "kind: Deploy\n")

	if got, err := Driver(clusters, "dirdeploy.dev"); err != nil || got != "deploy" {
		t.Errorf("Driver(dirdeploy.dev) = %q, %v; want deploy", got, err)
	}
	for d, want := range map[string]string{
		"dir.dev":       "error: domain 'dir.dev' has no readable cluster/deploy spec under clusters/ — cannot run registry management\n",
		"dirdeploy.dev": "error: domain 'dirdeploy.dev' uses the 'deploy' driver — registry management is a 'lo'-driver (local cluster) feature.\n       Pass --domain <a-lo-domain> or switch with 'lo use <domain>'.\n",
	} {
		var buf bytes.Buffer
		if err := RequireDriver("lo", clusters, d, "registry management", &buf); err == nil || IsSpecLayout(err) {
			t.Errorf("%s: err = %v, want the driver refusal", d, err)
		}
		if buf.String() != want {
			t.Errorf("%s: message = %q, want %q", d, buf.String(), want)
		}
	}
}

// ParseSpec tells a spec that does not parse from a spec without a kind:
// SpecDriver gives the fallback for both (bash twin: the domain::spec_parses
// test in tests/unit/domain_driver_single_source_test.bats).
func TestParseSpec(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	spec := filepath.Join(dir, "cluster.lok8s.yaml")

	testutil.WriteFile(t, spec, "kind: KubeOne\nmetadata: { name: good }\n")
	root, err := ParseSpec(spec)
	if err != nil || root == nil {
		t.Fatalf("good spec: root %v, err %v", root, err)
	}

	// No kind parses: SpecDriver gives the fallback, and that is correct.
	testutil.WriteFile(t, spec, "metadata: { name: nokind }\n")
	if _, err := ParseSpec(spec); err != nil {
		t.Errorf("spec without a kind: err = %v, want nil", err)
	}

	// An unclosed flow mapping does not parse in yaml.v3 nor in yq.
	testutil.WriteFile(t, spec, "kind: KubeOne\nmetadata: { name: bad\nspec: {}\n")
	if _, err := ParseSpec(spec); !errors.Is(err, ErrSpecUnreadable) {
		t.Errorf("spec that does not parse: err = %v, want ErrSpecUnreadable", err)
	}
	if got, err := SpecDriver(spec, "lo"); err != nil || got != "lo" {
		t.Errorf("SpecDriver on a spec that does not parse: %q, %v (the fallback is why ParseSpec exists)", got, err)
	}

	// A file that cannot be read is the read error, not ErrSpecUnreadable.
	_, err = ParseSpec(filepath.Join(dir, "nope.yaml"))
	if err == nil || errors.Is(err, ErrSpecUnreadable) || !errors.Is(err, os.ErrNotExist) {
		t.Errorf("missing file: err = %v, want the read error", err)
	}
}
