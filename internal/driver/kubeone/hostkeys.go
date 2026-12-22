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
// for the bash writer), and both readers take only that form, with the same
// rules and messages (testdata/host-keys-strict holds the cases of both).

import (
	"bytes"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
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
	// algorithms, and its ssh client (golang.org/x/crypto/ssh) asks for a
	// host certificate first, then for an ECDSA P-256 key before an
	// Ed25519 key. So a host with an ECDSA P-256 host key and no host
	// certificate shows KubeOne that key. A host with a host certificate
	// shows the certificate, which no pin matches, and a host with Ed25519
	// host keys only has no key of this type: lo supports neither.
	HostKeyType = "ecdsa-sha2-nistp256"
	// HostKeyPubFile is the file of that key on a host.
	HostKeyPubFile = "/etc/ssh/ssh_host_ecdsa_key.pub"

	hostKeysAPIVersion = "lok8s.dev/v1alpha1"
	hostKeysKind       = "HostKeys"
)

// hostKeysForm ends the message of a file that is not a pin file (bash:
// _KUBEONE_HOST_KEYS_FORM).
const hostKeysForm = `A pin file holds one YAML document: apiVersion: lok8s.dev/v1alpha1, kind: HostKeys, and hosts: a map from double-quoted server names to double-quoted "ecdsa-sha2-nistp256 <base64>" pins, as lo writes it.`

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

// The three problems of a pin, in the order of the checks of the bash
// twin (kubeone::_host_key_parse): a pin of another type (keyTypeError),
// a pin that is not "ecdsa-sha2-nistp256 <base64>" (errKeyForm), and key
// material that does not read as an ECDSA P-256 key (errKeyMaterial).
// HostKeyProblem gives the message of each one, the text of the bash twin.
var (
	errKeyForm     = errors.New(`not "` + HostKeyType + ` <base64>"`)
	errKeyMaterial = errors.New("not an ECDSA P-256 key that ssh-keygen can read")
	// keyFieldsRe is the form of a pin of any type: a type and base64,
	// one space between (bash: the same regex).
	keyFieldsRe = regexp.MustCompile(`^([a-z0-9@.-]+) ([A-Za-z0-9+/=]+)$`)
)

// keyTypeError is a pin of another type than HostKeyType.
type keyTypeError struct{ typ string }

func (e *keyTypeError) Error() string { return "the type is " + e.typ }

// HostKeyProblem is the message of a pin that ParseHostKey refused (err),
// of the host name in source (bash: the three messages of
// kubeone::_host_key_parse, after "kubeone inventory: ").
func HostKeyProblem(name, source string, err error) string {
	var te *keyTypeError
	switch {
	case errors.As(err, &te):
		return fmt.Sprintf("the key of %s in %s has the type %s. KubeOne reads the ECDSA P-256 key of a host first, so the key must be its %s key (%s).", name, source, te.typ, HostKeyType, HostKeyPubFile)
	case errors.Is(err, errKeyForm):
		return fmt.Sprintf("the key of %s in %s is not \"%s <base64>\": the first two fields of %s, without the comment.", name, source, HostKeyType, HostKeyPubFile)
	default:
		return fmt.Sprintf("the key of %s in %s is not an ECDSA P-256 key that ssh-keygen can read.", name, source)
	}
}

// ParseHostKey checks one pin: exactly "ecdsa-sha2-nistp256 <base64>" (no
// comment), a key that parses, a blob whose own type is that type, and the
// canonical encoding of the key (the bytes that KubeOne compares with the
// key of the host). The error is one of the three problems of a pin
// (HostKeyProblem gives its message): a type and base64 of another type is
// keyTypeError; any other value that is not the form, and base64 that is
// not the one of an ECDSA P-256 key blob, is errKeyForm; a blob that does
// not read as that key is errKeyMaterial.
func ParseHostKey(value string) (HostKey, error) {
	b64 := ""
	if m := keyFieldsRe.FindStringSubmatch(value); m != nil {
		if m[1] != HostKeyType {
			return HostKey{}, &keyTypeError{typ: m[1]}
		}
		b64 = m[2]
	}
	if !hostKeyB64Re.MatchString(b64) {
		return HostKey{}, errKeyForm
	}
	blob, err := base64.StdEncoding.Strict().DecodeString(b64)
	if err != nil {
		return HostKey{}, fmt.Errorf("%w: %w", errKeyMaterial, err)
	}
	pk, err := ssh.ParsePublicKey(blob)
	if err != nil {
		return HostKey{}, fmt.Errorf("%w: %w", errKeyMaterial, err)
	}
	if pk.Type() != HostKeyType || !bytes.Equal(pk.Marshal(), blob) {
		return HostKey{}, fmt.Errorf("%w: not its canonical encoding", errKeyMaterial)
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
// pin. The file must have the form that the writers write (HostKeysText;
// bash: kubeone::_host_keys_text):
//   - one YAML document, a mapping;
//   - no anchor, alias or merge key;
//   - the keys apiVersion, kind and hosts, each once, and no other key;
//   - apiVersion: lok8s.dev/v1alpha1 and kind: HostKeys;
//   - hosts a mapping, or null, or no hosts;
//   - each host once, its name a double-quoted server name, its pin a
//     double-quoted string with no quote, backslash or control character.
//
// The quotes keep a name like 123, true or yes a string in every YAML
// reader, and the pin rule makes each file that reads a file that writes,
// so a pin cannot carry a line of its own. A file that breaks a rule is an
// error that names the rule and its line (parseHostKeys). Each pin is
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
	pins, reason := parseHostKeys(raw)
	if reason != "" {
		return nil, fmt.Errorf("%s is not a HostKeys file: %s. %s", file, reason, hostKeysForm)
	}
	return pins, nil
}

// parseHostKeys checks raw against the rules of ReadHostKeys, in the order
// of the bash reader (_KUBEONE_HOST_KEYS_RULES), and returns the pins, or
// the first rule that raw breaks, with its line where it has one. The
// messages are the bash messages (testdata/host-keys-strict).
func parseHostKeys(raw []byte) (map[string]string, string) {
	dec := yaml.NewDecoder(bytes.NewReader(raw))
	var doc yaml.Node
	if err := dec.Decode(&doc); err != nil {
		if errors.Is(err, io.EOF) {
			return nil, "the document is not a mapping"
		}
		return nil, "it does not parse as YAML"
	}
	var next yaml.Node
	if err := dec.Decode(&next); !errors.Is(err, io.EOF) {
		if err != nil {
			return nil, "it does not parse as YAML"
		}
		line := next.Line
		if len(next.Content) > 0 {
			line = next.Content[0].Line
		}
		return nil, fmt.Sprintf("line %d: a second YAML document (the file holds one document)", line)
	}
	if len(doc.Content) != 1 || doc.Content[0].Kind != yaml.MappingNode || doc.Content[0].Tag != "!!map" {
		return nil, "the document is not a mapping"
	}
	root := doc.Content[0]
	if line := anchorLine(root, 0); line > 0 {
		return nil, fmt.Sprintf("line %d: an anchor, an alias or a merge key", line)
	}
	if k := duplicateKey(root); k != nil {
		return nil, fmt.Sprintf("line %d: the key %s appears twice", k.Line, k.Value)
	}
	values := map[string]*yaml.Node{}
	for i := 0; i+1 < len(root.Content); i += 2 {
		k := root.Content[i]
		if k.Kind != yaml.ScalarNode || k.Tag != "!!str" || (k.Value != "apiVersion" && k.Value != "kind" && k.Value != "hosts") {
			return nil, fmt.Sprintf("line %d: the key %s is not apiVersion, kind or hosts", k.Line, k.Value)
		}
		values[k.Value] = root.Content[i+1]
	}
	if !strScalar(values["apiVersion"], hostKeysAPIVersion) || !strScalar(values["kind"], hostKeysKind) {
		return nil, "the file is not apiVersion: " + hostKeysAPIVersion + " and kind: " + hostKeysKind
	}
	pins := map[string]string{}
	hosts := values["hosts"]
	if hosts == nil || (hosts.Kind == yaml.ScalarNode && hosts.Tag == "!!null") {
		return pins, ""
	}
	if hosts.Kind != yaml.MappingNode || hosts.Tag != "!!map" {
		return nil, fmt.Sprintf("line %d: hosts is not a mapping", hosts.Line)
	}
	if k := duplicateKey(hosts); k != nil {
		return nil, fmt.Sprintf("line %d: the host %s appears twice", k.Line, k.Value)
	}
	for i := 0; i+1 < len(hosts.Content); i += 2 {
		if k := hosts.Content[i]; !doubleQuoted(k) || !HostNameRe.MatchString(k.Value) {
			return nil, fmt.Sprintf("line %d: the host name %s is not a double-quoted server name (letters, digits, '.', '_' and '-')", k.Line, k.Value)
		}
	}
	for i := 0; i+1 < len(hosts.Content); i += 2 {
		if k, v := hosts.Content[i], hosts.Content[i+1]; !doubleQuoted(v) {
			return nil, fmt.Sprintf("line %d: the pin of %s is not a double-quoted string", v.Line, k.Value)
		}
	}
	for i := 0; i+1 < len(hosts.Content); i += 2 {
		k, v := hosts.Content[i], hosts.Content[i+1]
		if strings.ContainsFunc(v.Value, badPinRune) {
			return nil, fmt.Sprintf("line %d: the pin of %s holds a quote, a backslash or a control character", v.Line, k.Value)
		}
		pins[k.Value] = v.Value
	}
	return pins, ""
}

// anchorLine is the first line, in n and its children, of an anchor, an
// alias or a merge key (a key of the tag !!merge), or line when line is
// not 0 and comes first. 0: none (bash: the smallest line of the anch
// fact).
func anchorLine(n *yaml.Node, line int) int {
	if n.Kind == yaml.AliasNode || n.Anchor != "" || n.Tag == "!!merge" {
		if line == 0 || n.Line < line {
			line = n.Line
		}
	}
	for _, c := range n.Content {
		line = anchorLine(c, line)
	}
	return line
}

// duplicateKey is the first key of the mapping m whose value an earlier key
// of m has, or nil (bash: dup).
func duplicateKey(m *yaml.Node) *yaml.Node {
	seen := map[string]bool{}
	for i := 0; i+1 < len(m.Content); i += 2 {
		k := m.Content[i]
		if seen[k.Value] {
			return k
		}
		seen[k.Value] = true
	}
	return nil
}

// strScalar reports whether n is the string want, of the tag !!str.
func strScalar(n *yaml.Node, want string) bool {
	return n != nil && n.Kind == yaml.ScalarNode && n.Tag == "!!str" && n.Value == want
}

// doubleQuoted reports whether n is a string in double quotes, with no tag
// of its own (yq: style "double").
func doubleQuoted(n *yaml.Node) bool {
	return n.Kind == yaml.ScalarNode && n.Tag == "!!str" && n.Style == yaml.DoubleQuotedStyle
}

// badPinRune is a rune that a pin must not hold: a quote, a backslash or a
// control character (bash: bad_char).
func badPinRune(r rune) bool {
	return r == '"' || r == '\\' || r < 0x20 || r == 0x7f
}

// HostKeysText is the content of a pin file: the header, then one line per
// host, sorted by name, the name and the pin each in double quotes (bash:
// kubeone::_host_keys_text, the same bytes). Each name and value must be
// checked before (HostNameRe, ParseHostKey, or writeHostKeysRaw).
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
		fmt.Fprintf(&b, "  \"%s\": \"%s\"\n", n, pins[n])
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
	return writeHostKeysRaw(file, pins, nil)
}

// renameFile is the rename of the pin file (a seam: a test makes the write
// fail).
var renameFile = os.Rename

// hostKeysWriteHook runs in writeHostKeysRaw after the temp file is
// complete, before the commit check (a test seam: nil in lo).
var hostKeysWriteHook func()

// writeHostKeysRaw is WriteHostKeys without the key check: forget keeps a
// pin that does not parse as it is, for the inventory to name. A value
// must still fit in a double-quoted YAML string as it is. commit (nil: no
// check) runs right before the rename: an error of commit removes the temp
// file and is the error of the write, so a run whose deadline ended or that
// got a signal while it wrote the temp file never replaces the file.
func writeHostKeysRaw(file string, pins map[string]string, commit func() error) error {
	for n, v := range pins {
		if !HostNameRe.MatchString(n) {
			return fmt.Errorf("host name %q is not a server name", n)
		}
		if strings.ContainsFunc(v, badPinRune) {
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
	if hostKeysWriteHook != nil {
		hostKeysWriteHook()
	}
	if commit != nil {
		if err := commit(); err != nil {
			_ = os.Remove(name)
			return err
		}
	}
	if err := renameFile(name, file); err != nil {
		_ = os.Remove(name)
		return err
	}
	return nil
}
