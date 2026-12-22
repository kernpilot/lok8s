package kubeone

// hostkeys_test.go pins the pin file of the KubeOne host keys: the strict
// form of a pin, the bytes of the file (testdata/host-keys.golden.yaml, the
// same golden as the bash writer in tests/unit/kubeone_host_keys_test.bats),
// the read checks, and the KubeOne contract of sshHostPublicKey.

import (
	"bufio"
	"bytes"
	"encoding/base64"
	"encoding/json"
	"maps"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"

	"golang.org/x/crypto/ssh"
	"gopkg.in/yaml.v3"

	"github.com/kernpilot/lok8s/internal/testutil"
)

// fixtureKeys reads testdata/host-key-fixtures.env (NAME=value lines).
func fixtureKeys(t *testing.T) map[string]string {
	t.Helper()
	f, err := os.Open(filepath.Join("testdata", "host-key-fixtures.env"))
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = f.Close() }()
	keys := map[string]string{}
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		line := sc.Text()
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		k, v, ok := strings.Cut(line, "=")
		if !ok {
			t.Fatalf("fixture line %q", line)
		}
		keys[k] = v
	}
	for _, k := range []string{"EC1", "EC1_FP", "EC2", "EC2_FP", "EC3", "EC3_FP", "ED25519", "P384", "BAD"} {
		if keys[k] == "" {
			t.Fatalf("fixture %s missing", k)
		}
	}
	return keys
}

func TestParseHostKeyAcceptsOnlyTheECDSAPin(t *testing.T) {
	k := fixtureKeys(t)
	got, err := ParseHostKey("ecdsa-sha2-nistp256 " + k["EC1"])
	if err != nil {
		t.Fatal(err)
	}
	if got.Blob != k["EC1"] || got.Value != "ecdsa-sha2-nistp256 "+k["EC1"] || got.Fingerprint != k["EC1_FP"] {
		t.Errorf("ParseHostKey = %+v", got)
	}
	for name, value := range map[string]string{
		"a whole line with a comment": "ecdsa-sha2-nistp256 " + k["EC1"] + " root@host",
		"the blob alone":              k["EC1"],
		"an ed25519 key":              "ssh-ed25519 " + k["ED25519"],
		"a P-384 key":                 "ecdsa-sha2-nistp384 " + k["P384"],
		"an ed25519 blob as ECDSA":    "ecdsa-sha2-nistp256 " + k["ED25519"],
		"a point off the curve":       "ecdsa-sha2-nistp256 " + k["BAD"],
		"a cut blob":                  "ecdsa-sha2-nistp256 " + k["EC1"][:100],
		"two spaces":                  "ecdsa-sha2-nistp256  " + k["EC1"],
		"a tab":                       "ecdsa-sha2-nistp256\t" + k["EC1"],
		"a line end":                  "ecdsa-sha2-nistp256 " + k["EC1"] + "\n",
		"empty":                       "",
	} {
		if _, err := ParseHostKey(value); err == nil {
			t.Errorf("%s: ParseHostKey accepted %q", name, value)
		}
	}
}

func TestParseHostKeyLineDropsTheComment(t *testing.T) {
	k := fixtureKeys(t)
	got, err := ParseHostKeyLine("ecdsa-sha2-nistp256 " + k["EC2"] + " root@worker-0\n")
	if err != nil {
		t.Fatal(err)
	}
	if got.Value != "ecdsa-sha2-nistp256 "+k["EC2"] || got.Fingerprint != k["EC2_FP"] {
		t.Errorf("ParseHostKeyLine = %+v", got)
	}
	for name, line := range map[string]string{
		"two lines":     "ecdsa-sha2-nistp256 " + k["EC2"] + "\necdsa-sha2-nistp256 " + k["EC1"] + "\n",
		"a CR":          "ecdsa-sha2-nistp256 " + k["EC2"] + "\r\n",
		"an ed25519":    "ssh-ed25519 " + k["ED25519"] + " root@x\n",
		"no key":        "ecdsa-sha2-nistp256\n",
		"empty":         "",
		"garbage":       "cat: can't open '/k/key.pub': No such file or directory\n",
		"off the curve": "ecdsa-sha2-nistp256 " + k["BAD"] + "\n",
	} {
		if _, err := ParseHostKeyLine(line); err == nil {
			t.Errorf("%s: ParseHostKeyLine accepted %q", name, line)
		}
	}
}

// The Go writer and the bash writer (kubeone::_host_keys_text) make the
// same bytes: both compare with this golden.
func TestHostKeysTextMatchesTheGolden(t *testing.T) {
	k := fixtureKeys(t)
	want, err := os.ReadFile(filepath.Join("testdata", "host-keys.golden.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	pins := map[string]string{
		"worker-0": "ecdsa-sha2-nistp256 " + k["EC2"],
		"cp-0":     "ecdsa-sha2-nistp256 " + k["EC1"],
	}
	if got := HostKeysText(pins); !bytes.Equal(got, want) {
		t.Errorf("HostKeysText:\n%s\nwant:\n%s", got, want)
	}
	if got := string(HostKeysText(nil)); !strings.HasSuffix(got, "kind: HostKeys\nhosts: {}\n") {
		t.Errorf("an empty pin file = %q", got)
	}
}

func TestReadHostKeys(t *testing.T) {
	k := fixtureKeys(t)
	dir := t.TempDir()
	pins, err := ReadHostKeys(filepath.Join(dir, "none.yaml"))
	if err != nil || len(pins) != 0 {
		t.Fatalf("a missing file = %v, %v; want no pin", pins, err)
	}
	pins, err = ReadHostKeys(filepath.Join("testdata", "host-keys.golden.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	if len(pins) != 2 || pins["cp-0"] != "ecdsa-sha2-nistp256 "+k["EC1"] || pins["worker-0"] != "ecdsa-sha2-nistp256 "+k["EC2"] {
		t.Errorf("ReadHostKeys(golden) = %v", pins)
	}
	for name, content := range map[string]string{
		"another kind":       "apiVersion: lok8s.dev/v1alpha1\nkind: Hosts\nhosts: {}\n",
		"another version":    "apiVersion: lok8s.dev/v1\nkind: HostKeys\nhosts: {}\n",
		"a list of hosts":    "apiVersion: lok8s.dev/v1alpha1\nkind: HostKeys\nhosts: [a]\n",
		"a number as a pin":  "apiVersion: lok8s.dev/v1alpha1\nkind: HostKeys\nhosts:\n  a: 5\n",
		"a bad host name":    "apiVersion: lok8s.dev/v1alpha1\nkind: HostKeys\nhosts:\n  \"../a\": \"x\"\n",
		"not YAML":           "apiVersion: [\n",
		"an empty file":      "",
		"a list at the root": "- a\n",
	} {
		file := filepath.Join(dir, "bad.yaml")
		testutil.WriteFile(t, file, content)
		if _, err := ReadHostKeys(file); err == nil {
			t.Errorf("%s: ReadHostKeys accepted %q", name, content)
		}
	}
	file := filepath.Join(dir, "empty-hosts.yaml")
	testutil.WriteFile(t, file, "apiVersion: lok8s.dev/v1alpha1\nkind: HostKeys\nhosts:\n")
	if pins, err := ReadHostKeys(file); err != nil || len(pins) != 0 {
		t.Errorf("hosts with no entry = %v, %v; want no pin", pins, err)
	}
}

// The strict form of the pin file: each file of
// testdata/host-keys-strict/reject is refused with the rule and the line of
// its .reason file, and each file of accept reads as its .json file.
// tests/unit/kubeone_host_keys_test.bats runs the bash reader over the same
// files, so the two readers take the same files with the same messages.
func TestReadHostKeysStrictForm(t *testing.T) {
	dir := filepath.Join("testdata", "host-keys-strict")
	rejects, err := filepath.Glob(filepath.Join(dir, "reject", "*.yaml"))
	if err != nil || len(rejects) == 0 {
		t.Fatalf("no reject case: %v", err)
	}
	for _, f := range rejects {
		reason, err := os.ReadFile(strings.TrimSuffix(f, ".yaml") + ".reason")
		if err != nil {
			t.Fatal(err)
		}
		want := ": " + strings.TrimSuffix(string(reason), "\n") + ". " + hostKeysForm
		if _, err := ReadHostKeys(f); err == nil {
			t.Errorf("%s: read, want the end %q", filepath.Base(f), want)
		} else if !strings.HasSuffix(err.Error(), want) {
			t.Errorf("%s: %v\nwant the end %q", filepath.Base(f), err, want)
		}
	}
	accepts, err := filepath.Glob(filepath.Join(dir, "accept", "*.yaml"))
	if err != nil || len(accepts) == 0 {
		t.Fatalf("no accept case: %v", err)
	}
	for _, f := range accepts {
		raw, err := os.ReadFile(strings.TrimSuffix(f, ".yaml") + ".json")
		if err != nil {
			t.Fatal(err)
		}
		var want map[string]string
		if err := json.Unmarshal(raw, &want); err != nil {
			t.Fatal(err)
		}
		got, err := ReadHostKeys(f)
		if err != nil {
			t.Errorf("%s: %v", filepath.Base(f), err)
		} else if !maps.Equal(got, want) {
			t.Errorf("%s: %v, want %v", filepath.Base(f), got, want)
		}
	}
}

// Both writers quote each name, so a server name that YAML reads as a
// number, a boolean or null without the quotes stays a string, and the
// reader gets back what the writer wrote. A pin with a quote is never
// written, so a retired pin cannot carry a line of its own.
func TestHostKeysWriteThenReadKeepsEachNameAString(t *testing.T) {
	k := fixtureKeys(t)
	pins := map[string]string{}
	for _, n := range []string{"123", "1e3", "true", "yes", "on", "null", "cp-0"} {
		pins[n] = "ecdsa-sha2-nistp256 " + k["EC1"]
	}
	file := filepath.Join(t.TempDir(), HostKeysFile)
	if err := WriteHostKeys(file, pins); err != nil {
		t.Fatal(err)
	}
	got, err := ReadHostKeys(file)
	if err != nil {
		t.Fatal(err)
	}
	if !maps.Equal(got, pins) {
		t.Errorf("read back %v, want %v", got, pins)
	}
	raw, err := os.ReadFile(file)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(raw), "\n  \"123\": \"ecdsa-sha2-nistp256 ") {
		t.Errorf("the name 123 is not in double quotes:\n%s", raw)
	}
	for _, bad := range []string{"x\"\n  \"cp-0\": \"y", "x\\y", "x\ty"} {
		if err := writeHostKeysRaw(file, map[string]string{"retired-1": bad}, nil); err == nil {
			t.Errorf("writeHostKeysRaw wrote the pin %q", bad)
		}
	}
	if raw2, _ := os.ReadFile(file); !bytes.Equal(raw2, raw) {
		t.Error("a refused write changed the file")
	}
}

func TestWriteHostKeysRenamesAndRefusesABadPin(t *testing.T) {
	k := fixtureKeys(t)
	dir := t.TempDir()
	file := filepath.Join(dir, HostKeysFile)
	pins := map[string]string{"cp-0": "ecdsa-sha2-nistp256 " + k["EC1"], "worker-0": "ecdsa-sha2-nistp256 " + k["EC2"]}
	if err := WriteHostKeys(file, pins); err != nil {
		t.Fatal(err)
	}
	got, _ := os.ReadFile(file)
	want, _ := os.ReadFile(filepath.Join("testdata", "host-keys.golden.yaml"))
	if !bytes.Equal(got, want) {
		t.Errorf("written file:\n%s", got)
	}
	if fi, err := os.Stat(file); err != nil || fi.Mode().Perm() != 0o644 {
		t.Errorf("mode = %v, %v; want 0644", fi.Mode(), err)
	}
	for name, bad := range map[string]map[string]string{
		"a comment":       {"cp-0": "ecdsa-sha2-nistp256 " + k["EC1"] + " root@x"},
		"an ed25519 key":  {"cp-0": "ssh-ed25519 " + k["ED25519"]},
		"a bad host name": {"cp 0": "ecdsa-sha2-nistp256 " + k["EC1"]},
	} {
		if err := WriteHostKeys(file, bad); err == nil {
			t.Errorf("%s: WriteHostKeys accepted %v", name, bad)
		}
	}
	if got2, _ := os.ReadFile(file); !bytes.Equal(got2, want) {
		t.Error("a refused write changed the file")
	}
	entries, _ := os.ReadDir(dir)
	if len(entries) != 1 {
		t.Errorf("temp files left: %v", entries)
	}
}

// The KubeOne contract: v1beta2 HostConfig.SSHHostPublicKey is a []byte
// (json "sshHostPublicKey"), which a JSON string fills as standard base64,
// and KubeOne compares it with key.Marshal() of the host's key. The
// inventory renders field 2 of the pin as a JSON string (host_body:
// sshHostPublicKey: \($pins[.name] | @json)). Read such a line the way
// KubeOne reads its manifest (YAML to JSON, then encoding/json) and
// compare it with the parsed key; a whole .pub line must not decode.
func TestRenderedHostKeyIsTheKubeOneBlob(t *testing.T) {
	k := fixtureKeys(t)
	mirror, err := os.ReadFile(filepath.Join("..", "..", "assets", "lok8s", "drivers", "kubeone", "main"))
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Contains(mirror, []byte(`\n      sshHostPublicKey: \($pins[.name] | @json)\n`)) {
		t.Fatal("the host template of _append_inventory no longer renders sshHostPublicKey as a JSON string of the pin blob")
	}
	type hostConfig struct {
		SSHHostPublicKey []byte `json:"sshHostPublicKey,omitempty"`
	}
	decode := func(value string) ([]byte, error) {
		b, _ := json.Marshal(value)
		var doc map[string]any
		if err := yaml.Unmarshal([]byte("sshHostPublicKey: "+string(b)+"\n"), &doc); err != nil {
			return nil, err
		}
		js, err := json.Marshal(doc)
		if err != nil {
			return nil, err
		}
		var hc hostConfig
		err = json.Unmarshal(js, &hc)
		return hc.SSHHostPublicKey, err
	}
	got, err := decode(k["EC1"])
	if err != nil {
		t.Fatal(err)
	}
	blob, _ := base64.StdEncoding.DecodeString(k["EC1"])
	pk, err := ssh.ParsePublicKey(blob)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, pk.Marshal()) {
		t.Error("the rendered sshHostPublicKey is not key.Marshal() of the pinned key")
	}
	if _, err := decode("ecdsa-sha2-nistp256 " + k["EC1"] + " root@host"); err == nil {
		t.Error("a whole .pub line decoded as sshHostPublicKey; KubeOne would read garbage, so the inventory must write field 2 only")
	}
}

// The Go and bash checks of a pin read the same shape: the regex of the
// blob and of a server name are the same text in both trees. (The bytes of
// the file are the golden of both writers.)
func TestHostKeyRegexesMatchTheBashTree(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", "assets", "lok8s", "drivers", "kubeone", "config"))
	if err != nil {
		t.Fatal(err)
	}
	for name, want := range map[string]string{
		"_KUBEONE_HOST_KEY_B64_RE": hostKeyB64Re.String(),
		"_KUBEONE_HOST_NAME_RE":    HostNameRe.String(),
		"_KUBEONE_HOST_KEY_TYPE":   HostKeyType,
	} {
		m := regexp.MustCompile(`(?m)^` + name + `=['"]([^'"]+)['"]$`).FindSubmatch(raw)
		if m == nil {
			t.Errorf("%s not found in drivers/kubeone/config", name)
			continue
		}
		if string(m[1]) != want {
			t.Errorf("%s = %q in bash, %q in Go", name, m[1], want)
		}
	}
	// The form text holds double quotes, so it is in single quotes.
	m := regexp.MustCompile(`(?m)^_KUBEONE_HOST_KEYS_FORM='([^']+)'$`).FindSubmatch(raw)
	if m == nil || string(m[1]) != hostKeysForm {
		t.Errorf("_KUBEONE_HOST_KEYS_FORM in bash is not hostKeysForm in Go: %q", m)
	}
}

// The problems of a pin give the messages of the bash twin
// (kubeone::_host_key_parse): both tests read testdata/host-key-problems.tsv.
func TestHostKeyProblemsMatchTheTable(t *testing.T) {
	k := fixtureKeys(t)
	raw, err := os.ReadFile(filepath.Join("testdata", "host-key-problems.tsv"))
	if err != nil {
		t.Fatal(err)
	}
	fill := strings.NewReplacer("@EC1_CUT@", k["EC1"][:100], "@EC1@", k["EC1"], "@ED25519@", k["ED25519"], "@P384@", k["P384"], "@BAD@", k["BAD"],
		"@NAME@", "cp-0", "@SOURCE@", "/p/host-keys.yaml")
	n := 0
	for line := range strings.SplitSeq(strings.TrimSuffix(string(raw), "\n"), "\n") {
		if strings.HasPrefix(line, "#") {
			continue
		}
		cols := strings.Split(line, "\t")
		if len(cols) != 3 {
			t.Fatalf("line %q: %d columns, want 3", line, len(cols))
		}
		n++
		_, err := ParseHostKey(fill.Replace(cols[1]))
		if err == nil {
			t.Errorf("%s: ParseHostKey accepted the pin", cols[0])
			continue
		}
		if got, want := HostKeyProblem("cp-0", "/p/host-keys.yaml", err), fill.Replace(cols[2]); got != want {
			t.Errorf("%s:\n got %s\nwant %s", cols[0], got, want)
		}
	}
	if n < 9 {
		t.Errorf("the table holds %d cases, want 9 or more", n)
	}
}
