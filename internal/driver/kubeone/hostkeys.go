package kubeone

// hostkeys.go — the pin file of the ssh host keys of a KubeOne cluster
// (clusters/<domain>/host-keys.yaml). KubeOne checks the host key of a node
// only when the manifest gives the key (hosts[].sshHostPublicKey, the base64
// of the key blob); without it KubeOne accepts any key. The KubeOne
// inventory of the bash tree (drivers/kubeone/config,
// kubeone::_host_keys_resolve) writes the pin of each host into the
// manifest and stops on a host with no pin. `lo kubeone host-keys` (Go
// only) writes the file. Both writers make the same bytes
// (testdata/host-keys.golden.yaml, and tests/unit/kubeone_host_keys_test.bats
// for the bash writer).

import (
	"bytes"
	"encoding/base64"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"

	"golang.org/x/crypto/ssh"
	"gopkg.in/yaml.v3"
)

const (
	// HostKeysFile is the pin file in the domain dir.
	HostKeysFile = "host-keys.yaml"
	// HostKeyType is the one key type of a pin. KubeOne sets no host key
	// algorithms, and its ssh client asks for an ECDSA key before an
	// ed25519 key, so a host shows KubeOne its ECDSA P-256 key.
	HostKeyType = "ecdsa-sha2-nistp256"
	// HostKeyPubFile is the file of that key on a host.
	HostKeyPubFile = "/etc/ssh/ssh_host_ecdsa_key.pub"

	hostKeysAPIVersion = "lok8s.dev/v1alpha1"
	hostKeysKind       = "HostKeys"
)

// hostKeysHeader is the comment at the top of the pin file (bash:
// kubeone::_host_keys_text).
const hostKeysHeader = `# host-keys.yaml: the ssh host keys of the hosts of this cluster, by the
# server name of the descriptor. Each key is the ECDSA P-256 host key of
# the host (/etc/ssh/ssh_host_ecdsa_key.pub). lo provision writes each key
# into the KubeOne manifest, and KubeOne then refuses a host that shows
# another key. Check the fingerprints, then commit this file.
`

var (
	// HostNameRe is a server name of the descriptor, as a key of the pin
	// file (bash: _KUBEONE_HOST_NAME_RE).
	HostNameRe = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9._-]*$`)
	// hostKeyB64Re is the base64 of an ECDSA P-256 key blob: the type, the
	// curve name and a 65-byte point that starts with 0x04 (bash:
	// _KUBEONE_HOST_KEY_B64_RE).
	hostKeyB64Re = regexp.MustCompile(`^AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBB[A-Za-z0-9+/]{86}=$`)
)

// HostKey is one parsed pin.
type HostKey struct {
	// Value is the pin as the file holds it: "ecdsa-sha2-nistp256 <base64>".
	Value string
	// Blob is the base64 of the key blob, the value of sshHostPublicKey.
	Blob string
	// Fingerprint is the SHA256 fingerprint as ssh-keygen -l prints it.
	Fingerprint string
}

// ParseHostKey checks one pin: exactly "ecdsa-sha2-nistp256 <base64>" (no
// comment), a key that parses, a blob whose own type is that type, and the
// canonical encoding of the key (the bytes that KubeOne compares with the
// key of the host).
func ParseHostKey(value string) (HostKey, error) {
	typ, b64, ok := strings.Cut(value, " ")
	if !ok || strings.ContainsAny(b64, " \t\r\n") {
		return HostKey{}, fmt.Errorf("not %q: the first two fields of %s, without the comment", HostKeyType+" <base64>", HostKeyPubFile)
	}
	if typ != HostKeyType {
		return HostKey{}, fmt.Errorf("the type is %q: the key must be the %s key of the host (%s)", typ, HostKeyType, HostKeyPubFile)
	}
	if !hostKeyB64Re.MatchString(b64) {
		return HostKey{}, fmt.Errorf("not the base64 of an ECDSA P-256 key")
	}
	blob, err := base64.StdEncoding.Strict().DecodeString(b64)
	if err != nil {
		return HostKey{}, fmt.Errorf("not the base64 of an ECDSA P-256 key: %w", err)
	}
	pk, err := ssh.ParsePublicKey(blob)
	if err != nil {
		return HostKey{}, fmt.Errorf("not a key that parses: %w", err)
	}
	if pk.Type() != HostKeyType || !bytes.Equal(pk.Marshal(), blob) {
		return HostKey{}, fmt.Errorf("not an ECDSA P-256 key in its canonical encoding")
	}
	return HostKey{Value: HostKeyType + " " + b64, Blob: b64, Fingerprint: ssh.FingerprintSHA256(pk)}, nil
}

// ParseHostKeyLine checks the content of a host's .pub file as one line
// ("<type> <base64> [comment]", a line end at the end at most) and returns
// the pin without the comment.
func ParseHostKeyLine(line string) (HostKey, error) {
	line = strings.TrimSuffix(line, "\n")
	if line == "" {
		return HostKey{}, errors.New("empty")
	}
	if strings.ContainsAny(line, "\r\n") {
		return HostKey{}, errors.New("more than one line")
	}
	fields := strings.Fields(line)
	if len(fields) < 2 {
		return HostKey{}, fmt.Errorf("not %q", "<type> <base64> [comment]")
	}
	return ParseHostKey(fields[0] + " " + fields[1])
}

// HostKeysPath is the pin file of a domain: clusters/<domain>/host-keys.yaml.
func HostKeysPath(clustersDir, domain string) string {
	return filepath.Join(clustersDir, domain, HostKeysFile)
}

// ReadHostKeys reads the pins of file (name → value). A missing file is no
// pin. A file that is not a HostKeys document is an error; each value is
// checked by the caller (ParseHostKey), as the bash inventory checks only
// the hosts that it renders.
func ReadHostKeys(file string) (map[string]string, error) {
	raw, err := os.ReadFile(file)
	if errors.Is(err, os.ErrNotExist) {
		return map[string]string{}, nil
	}
	if err != nil {
		return nil, err
	}
	notHostKeys := fmt.Errorf("%s is not a HostKeys file (apiVersion: %s, kind: %s, hosts: a map from server names to %q)", file, hostKeysAPIVersion, hostKeysKind, HostKeyType+" <base64>")
	var doc map[string]any
	if err := yaml.Unmarshal(raw, &doc); err != nil || doc == nil {
		return nil, notHostKeys
	}
	if doc["apiVersion"] != hostKeysAPIVersion || doc["kind"] != hostKeysKind {
		return nil, notHostKeys
	}
	pins := map[string]string{}
	hosts, ok := doc["hosts"]
	if !ok || hosts == nil {
		return pins, nil
	}
	m, ok := hosts.(map[string]any)
	if !ok {
		return nil, notHostKeys
	}
	for name, v := range m {
		s, ok := v.(string)
		if !ok || !HostNameRe.MatchString(name) {
			return nil, notHostKeys
		}
		pins[name] = s
	}
	return pins, nil
}

// HostKeysText is the content of a pin file: the header, then one line per
// host, sorted by name (bash: kubeone::_host_keys_text, the same bytes).
// Each name and value must be checked before (HostNameRe, ParseHostKey).
func HostKeysText(pins map[string]string) []byte {
	var b strings.Builder
	b.WriteString(hostKeysHeader)
	b.WriteString("apiVersion: " + hostKeysAPIVersion + "\nkind: " + hostKeysKind + "\n")
	if len(pins) == 0 {
		b.WriteString("hosts: {}\n")
		return []byte(b.String())
	}
	b.WriteString("hosts:\n")
	names := make([]string, 0, len(pins))
	for n := range pins {
		names = append(names, n)
	}
	sort.Strings(names)
	for _, n := range names {
		fmt.Fprintf(&b, "  %s: \"%s\"\n", n, pins[n])
	}
	return []byte(b.String())
}

// WriteHostKeys writes the pin file through a temp file beside it and a
// rename, so a reader sees the old file or the new one (mode 0644: the
// keys are public). Each pin must parse (ParseHostKey).
func WriteHostKeys(file string, pins map[string]string) error {
	for n, v := range pins {
		if _, err := ParseHostKey(v); err != nil {
			return fmt.Errorf("the key of %s: %w", n, err)
		}
	}
	return writeHostKeysRaw(file, pins)
}

// writeHostKeysRaw is WriteHostKeys without the key check: forget keeps a
// pin that does not parse as it is, for the inventory to name. A value
// must still fit in a double-quoted YAML string as it is.
func writeHostKeysRaw(file string, pins map[string]string) error {
	for n, v := range pins {
		if !HostNameRe.MatchString(n) {
			return fmt.Errorf("host name %q is not a server name", n)
		}
		if strings.ContainsFunc(v, func(r rune) bool { return r == '"' || r == '\\' || r < 0x20 || r == 0x7f }) {
			return fmt.Errorf("the pin of %s holds a quote, a backslash or a control character", n)
		}
	}
	tmp, err := os.CreateTemp(filepath.Dir(file), ".host-keys.yaml.*")
	if err != nil {
		return err
	}
	name := tmp.Name()
	_, werr := tmp.Write(HostKeysText(pins))
	cerr := tmp.Close()
	if err := errors.Join(werr, cerr); err != nil {
		_ = os.Remove(name)
		return err
	}
	if err := os.Chmod(name, 0o644); err != nil { // #nosec G302 -- a committed file of public host keys, not a secret
		_ = os.Remove(name)
		return err
	}
	if err := os.Rename(name, file); err != nil {
		_ = os.Remove(name)
		return err
	}
	return nil
}
