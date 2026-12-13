package lo

// registrytls_test.go — the registry TLS certificate in the set's docker
// volume (registrytls.go): the mint through the Secret generator (exec
// stub and the real in-process generator), the volume as the only store,
// the legacy-directory import, the containers' volume mount, `lo registry
// tls status|renew` and the doctor line. Every docker call goes through
// the file-backed fake; no daemon, no project store, no /tmp.

import (
	"archive/tar"
	"bytes"
	"crypto"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/asn1"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"math/big"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/kernpilot/lok8s/internal/config"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/fsutil"
	"github.com/kernpilot/lok8s/internal/render"
	"github.com/kernpilot/lok8s/internal/testutil"
	"github.com/kernpilot/lok8s/kustomize/plugins/secret"
	"golang.org/x/sys/unix"
)

const (
	tlsVol    = "lok8s-registry-tls"
	tlsVolIO  = "lok8s-registry-tls-io"
	tlsDomain = "test.lok8s.dev"
)

// tlsDriver is testDriver + the fake docker + the TLS spec (project
// network `lok8s`, one shared mirror) + the registry config templates, so
// both the mint and the container reconcile can run.
func tlsDriver(t *testing.T, tlsOn string) (*Driver, *fakeRunner, *fakeDocker, *bytes.Buffer, *config.Paths, string) {
	t.Helper()
	d, runner, errBuf, p := testDriver(t)
	fd := newFakeDocker(t)
	runner.handler = fd.handle
	cy := writeTLSSpec(t, p.Clusters, tlsOn)
	regDir := filepath.Join(p.Lok8s, "drivers", "lo", "cluster", "registry")
	testutil.WriteFile(t, filepath.Join(regDir, "build.yaml"), "version: 0.1\n")
	testutil.WriteFile(t, filepath.Join(regDir, "cache.yaml"), "version: 0.1\n")
	testutil.WriteFile(t, filepath.Join(regDir, "mirror.yaml"), realMirrorTemplate(t))
	if err := readNetworkConfig(cy, errBuf); err != nil {
		t.Fatalf("readNetworkConfig: %v\n%s", err, errBuf.String())
	}
	return d, runner, fd, errBuf, p, cy
}

// pluginCall records what the exec'd Secret plugin stub saw and answers.
type pluginCall struct {
	Manifest string
	Env      []string
	// Crt/Key are what the stub emitted at its last mint (base64'd into
	// the Secret): a real leaf for the cert.hosts of the manifest
	// (realLeaf), as the volume check reads its names and its key. Each
	// mint makes a new key.
	Crt, Key string
}

// stubSecretPlugin creates the plugin binary path on disk (executable —
// the mint stats it) and wires the runner to answer its exec: capture the
// manifest and the child env, emit a k8s Secret with the configured pair.
// This is the LO_RENDER=exec pipeline; the default in-process mint (the
// generator imported as a package) is covered by
// TestRegistriesTLSCertMintsInProcess. The previous handler keeps
// answering everything else (the fake docker).
func stubSecretPlugin(t *testing.T, runner *fakeRunner, base string) (pluginBin string, rec *pluginCall) {
	t.Helper()
	t.Setenv(render.ModeEnv, string(render.ModeExec))
	pluginHome := filepath.Join(base, ".kustomize")
	pluginBin = filepath.Join(pluginHome, "secrets.lok8s.dev", "v1", "secret", "Secret")
	testutil.WriteFile(t, pluginBin, "#!/bin/sh\nexit 1\n") // never actually executed
	os.Chmod(pluginBin, 0o755)
	t.Setenv("KUSTOMIZE_PLUGIN_HOME", pluginHome)

	rec = &pluginCall{}
	inner := runner.handler
	runner.handler = func(c execx.Cmd) error {
		if c.Name != pluginBin {
			if inner != nil {
				return inner(c)
			}
			return nil
		}
		var buf bytes.Buffer
		if c.Stdin != nil {
			buf.ReadFrom(c.Stdin)
		}
		rec.Manifest = buf.String()
		rec.Env = append([]string(nil), c.Env...)
		rec.Crt, rec.Key = realLeaf(t, manifestHosts(t, rec.Manifest)...)
		writeOut(c, "apiVersion: v1\nkind: Secret\nmetadata:\n  name: registries-tls\n  namespace: lok8s-system\ntype: kubernetes.io/tls\ndata:\n  tls.crt: "+
			base64.StdEncoding.EncodeToString([]byte(rec.Crt))+"\n  tls.key: "+
			base64.StdEncoding.EncodeToString([]byte(rec.Key))+"\n")
		return nil
	}
	return pluginBin, rec
}

// scratchDirs lists the mint's scratch dirs left under the domain dir.
func scratchDirs(t *testing.T, p *config.Paths) []string {
	t.Helper()
	entries, _ := os.ReadDir(filepath.Join(p.Clusters, tlsDomain))
	var out []string
	for _, e := range entries {
		if strings.HasPrefix(e.Name(), registryTLSScratchPrefix) {
			out = append(out, e.Name())
		}
	}
	return out
}

// importedFrom reports whether the run imported the legacy pair of dir: the
// import prints one [warn] that names it.
func importedFrom(errOut, dir string) bool {
	return strings.Contains(errOut, "registry TLS cert imported from "+dir+" into volume ")
}

// manifestHosts returns the cert.hosts of a mint manifest: a JSON array on
// one line (registryTLSMint).
func manifestHosts(t *testing.T, manifest string) []string {
	t.Helper()
	for line := range strings.SplitSeq(manifest, "\n") {
		if v, ok := strings.CutPrefix(line, "  hosts: "); ok {
			var hosts []string
			if err := json.Unmarshal([]byte(v), &hosts); err != nil {
				t.Fatalf("cert.hosts %q: %v", v, err)
			}
			return hosts
		}
	}
	t.Fatalf("no cert.hosts in the manifest:\n%s", manifest)
	return nil
}

// realLeaf is a self-signed leaf with an ECDSA P-256 key for names, as PEM:
// "URI:x" is a URI, "email:x" an email address, "otherName:x" an otherName
// with the UTF8 value x, a name that parses as an IP an IP address, each
// other name a DNS name. The bash twin is leaf.sh of registry_tls_test.bats.
func realLeaf(t *testing.T, names ...string) (crt, key string) {
	t.Helper()
	return realLeafOf(t, "p256", names...)
}

// realLeafOf is realLeaf with a key of the type kind: p256, p384, p224 or
// ed25519. crypto/x509 signs with no P-224 key, so a P-224 leaf has an
// issuer with a P-256 key. The bash twin is LEAF_KEY of leaf.sh.
func realLeafOf(t *testing.T, kind string, names ...string) (crt, key string) {
	t.Helper()
	var priv crypto.Signer
	var err error
	switch kind {
	case "p256":
		priv, err = ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	case "p384":
		priv, err = ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
	case "p224":
		priv, err = ecdsa.GenerateKey(elliptic.P224(), rand.Reader)
	case "ed25519":
		_, priv, err = ed25519.GenerateKey(rand.Reader)
	default:
		t.Fatalf("realLeafOf: no key type %q", kind)
	}
	if err != nil {
		t.Fatal(err)
	}
	serial, err := rand.Int(rand.Reader, big.NewInt(1<<62))
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: serial,
		Subject:      pkix.Name{CommonName: "registry"},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(48 * time.Hour),
	}
	var others []string
	for _, n := range names {
		switch {
		case strings.HasPrefix(n, "URI:"):
			u, err := url.Parse(strings.TrimPrefix(n, "URI:"))
			if err != nil {
				t.Fatal(err)
			}
			tmpl.URIs = append(tmpl.URIs, u)
		case strings.HasPrefix(n, "email:"):
			tmpl.EmailAddresses = append(tmpl.EmailAddresses, strings.TrimPrefix(n, "email:"))
		case strings.HasPrefix(n, "otherName:"):
			others = append(others, strings.TrimPrefix(n, "otherName:"))
		case net.ParseIP(n) != nil:
			tmpl.IPAddresses = append(tmpl.IPAddresses, net.ParseIP(n))
		default:
			tmpl.DNSNames = append(tmpl.DNSNames, n)
		}
	}
	if len(others) > 0 {
		// crypto/x509 writes no otherName: the extension by hand, with
		// the DNS names, the IP addresses, then the otherNames.
		var raw []asn1.RawValue
		for _, n := range tmpl.DNSNames {
			raw = append(raw, asn1.RawValue{Class: asn1.ClassContextSpecific, Tag: 2, Bytes: []byte(n)})
		}
		for _, ip := range tmpl.IPAddresses {
			raw = append(raw, asn1.RawValue{Class: asn1.ClassContextSpecific, Tag: 7, Bytes: ip.To4()})
		}
		for _, o := range others {
			value, err := asn1.MarshalWithParams(o, "utf8")
			if err != nil {
				t.Fatal(err)
			}
			seq, err := asn1.Marshal(struct {
				ID    asn1.ObjectIdentifier
				Value asn1.RawValue
			}{asn1.ObjectIdentifier{1, 3, 6, 1, 4, 1, 99999, 1}, asn1.RawValue{Class: asn1.ClassContextSpecific, Tag: 0, IsCompound: true, Bytes: value}})
			if err != nil {
				t.Fatal(err)
			}
			seq[0] = 0xa0 // the SEQUENCE becomes the [0] IMPLICIT otherName
			raw = append(raw, asn1.RawValue{FullBytes: seq})
		}
		ext, err := asn1.Marshal(raw)
		if err != nil {
			t.Fatal(err)
		}
		tmpl.ExtraExtensions = []pkix.Extension{{Id: oidSubjectAltName, Value: ext}}
	}
	parent, signer := tmpl, priv
	if kind == "p224" {
		if signer, err = ecdsa.GenerateKey(elliptic.P256(), rand.Reader); err != nil {
			t.Fatal(err)
		}
		parent = &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "issuer"}}
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, parent, priv.Public(), signer)
	if err != nil {
		t.Fatal(err)
	}
	keyDER, err := x509.MarshalPKCS8PrivateKey(priv)
	if err != nil {
		t.Fatal(err)
	}
	return string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})),
		string(pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: keyDER}))
}

// fakePEM is a PEM block of the given kind around body: the read-out only
// accepts a PEM CERTIFICATE / PEM block pair, so the stubs emit these.
func fakePEM(kind, body string) string {
	return "-----BEGIN " + kind + "-----\n" + base64.StdEncoding.EncodeToString([]byte(body)) + "\n-----END " + kind + "-----\n"
}

func envValue(env []string, key string) (string, bool) {
	for _, kv := range env {
		if v, ok := strings.CutPrefix(kv, key+"="); ok {
			return v, true
		}
	}
	return "", false
}

// The leaf names only the local registry hosts: per entry the hostname of a
// framework registry, then the IP of each registry, in the order of the
// entries and without repeats. A mirror adds its IP only, not its upstream
// domain. Bash twin: "registries_tls_cert: mints into the volume through
// the io container, scratch store gone" pins the .sans of such a set.
func TestRegistryTLSSANsNameOnlyTheLocalHosts(t *testing.T) {
	t.Parallel()
	rf := &RegistryFile{Registries: []Registry{
		{Name: "build", IP: "10.125.50.101", Host: "lok8s.local", Type: "framework"},
		{Name: "cache", IP: "10.125.50.102", Host: "lok8s.cache", Type: "framework"},
		{Name: "io-docker", IP: "10.125.200.2", URL: "https://registry-1.docker.io", Domain: "docker.io", Type: "mirror"},
		{Name: "io-ghcr", IP: "10.125.200.3", URL: "https://ghcr.io", Domain: "ghcr.io", Type: "mirror"},
		{Name: "io-quay", URL: "https://quay.io", Domain: "quay.io", Type: "mirror"},
		{Name: "again", IP: "10.125.50.101", Host: "lok8s.local", Type: "framework"},
	}}
	want := []string{"lok8s.local", "10.125.50.101", "lok8s.cache", "10.125.50.102", "10.125.200.2", "10.125.200.3"}
	if got := registryTLSSANs(rf); !slices.Equal(got, want) {
		t.Errorf("registryTLSSANs = %v, want %v", got, want)
	}
}

func TestRegistriesTLSCertMintsIntoTheVolume(t *testing.T) {
	d, runner, fd, errBuf, p, _ := tlsDriver(t, "true")
	_, rec := stubSecretPlugin(t, runner, p.Base)

	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatalf("registriesTLSCert: %v\n%s", err, errBuf.String())
	}

	// The generator got a scratch PATH_SECRETS under the DOMAIN dir from
	// the mint (the process env carries none: testDriver scrubs it), and
	// the scratch is gone afterwards.
	got, ok := envValue(rec.Env, "PATH_SECRETS")
	if !ok {
		t.Fatalf("plugin child env %q carries no PATH_SECRETS", rec.Env)
	}
	wantPrefix := filepath.Join(p.Clusters, tlsDomain, registryTLSScratchPrefix)
	if !strings.HasPrefix(got, wantPrefix) {
		t.Fatalf("PATH_SECRETS = %q, want a scratch under %q", got, wantPrefix)
	}
	if left := scratchDirs(t, p); len(left) != 0 {
		t.Fatalf("scratch dirs left behind: %v", left)
	}

	// SANs handed to the plugin as cert.hosts: the local registry hosts
	// (framework hostnames, IPs), and not the upstream domain of the mirror.
	for _, want := range []string{"lok8s.local", "lok8s.cache", "10.125.50.101", "10.125.50.102"} {
		if !strings.Contains(rec.Manifest, want) {
			t.Errorf("SAN %q missing from plugin manifest:\n%s", want, rec.Manifest)
		}
	}
	if strings.Contains(rec.Manifest, "docker.io") {
		t.Errorf("the upstream domain of the mirror is in the plugin manifest:\n%s", rec.Manifest)
	}

	// The volume is the only store: the extracted pair and the SAN set
	// landed there, nothing under <Base>/.secrets.
	for file, want := range map[string]string{"tls.crt": rec.Crt, "tls.key": rec.Key} {
		if got, ok := fd.volumeFile(tlsVol, file); !ok || got != want {
			t.Fatalf("volume %s/%s = %q, %v; want %q", tlsVol, file, got, ok, want)
		}
	}
	if sans, ok := fd.volumeFile(tlsVol, ".sans"); !ok || !strings.Contains(sans, "lok8s.local\n") {
		t.Fatalf("volume .sans = %q, %v", sans, ok)
	}
	if fsutil.DirExists(filepath.Join(p.Base, ".secrets")) {
		t.Fatal("the mint wrote into <Base>/.secrets")
	}

	// The docker sequence: inspect (absent), create the volume, populate it
	// through the throwaway container, remove that container.
	wantSeq := []string{
		"docker volume inspect -f {{.Name}} " + tlsVol,
		"docker volume create " + tlsVol,
		"docker rm -f " + tlsVolIO, // a leftover io container never shadows the create
		"docker container create --name " + tlsVolIO + " --volume " + tlsVol + ":" + RegistryTLSMount + " " + RegistryImage,
		"docker cp - " + tlsVolIO + ":" + RegistryTLSMount,
		"docker rm -f " + tlsVolIO,
	}
	// One tar stream: the three files in this order, the owner 0:0, the
	// key 0600. No docker argv names the scratch dir of the generator.
	if want := []string{"tls.crt 0644 0:0", "tls.key 0600 0:0", ".sans 0644 0:0"}; !slices.Equal(fd.cpEntries, want) {
		t.Fatalf("docker cp - entries = %v, want %v", fd.cpEntries, want)
	}
	for _, l := range fd.log {
		if strings.Contains(l, got) {
			t.Fatalf("a docker argv names the scratch dir: %s", l)
		}
	}
	pos := 0
	for _, want := range wantSeq {
		i := slices.Index(fd.log[pos:], want)
		if i < 0 {
			t.Fatalf("docker log lacks %q after position %d:\n%s", want, pos, strings.Join(fd.log, "\n"))
		}
		pos += i + 1
	}
}

// The mint writes real material, never a keys-only run: a keys-only
// setting inherited from the caller's environment is pinned to 0 on the
// exec'd plugin child (the overlay is appended after the inherited env,
// so its value wins).
func TestRegistriesTLSMintPinsKeysOnlyOffExec(t *testing.T) {
	d, runner, _, errBuf, p, _ := tlsDriver(t, "true")
	_, rec := stubSecretPlugin(t, runner, p.Base)
	t.Setenv(secret.KeysOnlyEnv, "1")
	t.Setenv(secret.DisableEnv, "1")

	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatalf("registriesTLSCert: %v\n%s", err, errBuf.String())
	}
	var last string
	found := false
	for _, kv := range rec.Env {
		if v, ok := strings.CutPrefix(kv, secret.KeysOnlyEnv+"="); ok {
			last, found = v, true
		}
	}
	if !found || last != "0" {
		t.Fatalf("plugin child env %q: %s = %q (set %v), want 0", rec.Env, secret.KeysOnlyEnv, last, found)
	}
}

// The in-process mint answers the keys-only setting with 0 whatever the
// process environment holds: with an inherited 1 (and no disable) the
// real generator would refuse the run; pinned, it mints a real pair.
func TestRegistriesTLSMintPinsKeysOnlyOffInProcess(t *testing.T) {
	d, _, fd, errBuf, p, _ := tlsDriver(t, "true")
	t.Setenv(render.ModeEnv, "")
	t.Setenv("CAROOT", filepath.Join(p.Base, "caroot"))
	t.Setenv(secret.KeysOnlyEnv, "1")

	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatalf("registriesTLSCert: %v\n%s", err, errBuf.String())
	}
	crtPEM, _ := fd.volumeFile(tlsVol, "tls.crt")
	keyPEM, _ := fd.volumeFile(tlsVol, "tls.key")
	if _, err := tls.X509KeyPair([]byte(crtPEM), []byte(keyPEM)); err != nil {
		t.Fatalf("the volume holds no real pair: %v", err)
	}
	if v, ok := mintEnv("/scratch")(secret.KeysOnlyEnv); !ok || v != "0" {
		t.Fatalf("mintEnv(%s) = %q, %v; want 0, true", secret.KeysOnlyEnv, v, ok)
	}
}

// A failure of the in-process mint prints each line of the error of the
// generator with the prefix "secret plugin: " (plugin.WriteFailure), as
// the plugin binary does, then the line of lo. The error here has two
// lines: a value of LOK8S_SECRETS_OUTPUT with a newline in it, which the
// generator refuses before it reads the spec.
func TestRegistriesTLSMintPrefixesEachLineOfAFailureInProcess(t *testing.T) {
	d, _, _, errBuf, p, _ := tlsDriver(t, "true")
	t.Setenv(render.ModeEnv, "")
	t.Setenv("CAROOT", filepath.Join(p.Base, "caroot"))
	t.Setenv(secret.OutputEnv, "a\nb")

	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err == nil {
		t.Fatal("the mint passed with an unknown value of " + secret.OutputEnv)
	}
	want := "secret plugin: " + secret.OutputEnv + ": unknown value \"a\n" +
		"secret plugin: b\" (want \"none\" or unset)\n" +
		"error: the Secret plugin failed to mint the registry TLS cert\n"
	if !strings.Contains(errBuf.String(), want) {
		t.Fatalf("stderr:\n%s\nwant it to hold:\n%s", errBuf.String(), want)
	}
	if left := scratchDirs(t, p); len(left) != 0 {
		t.Fatalf("scratch dirs left behind: %v", left)
	}
}

func TestRegistriesTLSCertUpToDateSkipsTheMint(t *testing.T) {
	d, runner, fd, errBuf, p, _ := tlsDriver(t, "true")
	_, rec := stubSecretPlugin(t, runner, p.Base)
	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatal(err)
	}
	rec.Manifest = "" // detector: did the plugin run again?
	fd.log = nil
	d.tlsCrt = nil // a new process: the cert must come from the volume

	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatal(err)
	}
	if rec.Manifest != "" {
		t.Fatal("plugin re-invoked although the SAN set was unchanged")
	}
	if slices.Contains(fd.log, "docker volume create "+tlsVol) {
		t.Fatal("volume re-created on an up-to-date run")
	}
	// The read-out: tls.crt and .sans come out of the volume as tar
	// streams through the throwaway container; tls.key goes to the pair
	// check and is then discarded: nothing on the driver holds it.
	for _, want := range []string{
		"docker cp " + tlsVolIO + ":" + RegistryTLSMount + "/tls.crt -",
		"docker cp " + tlsVolIO + ":" + RegistryTLSMount + "/tls.key -",
		"docker cp " + tlsVolIO + ":" + RegistryTLSMount + "/.sans -",
	} {
		if !slices.Contains(fd.log, want) {
			t.Fatalf("%q not read from the volume:\n%s", want, strings.Join(fd.log, "\n"))
		}
	}
	if string(d.tlsCrt) != rec.Crt {
		t.Fatalf("cert read from the volume = %q", d.tlsCrt)
	}
}

// A volume with tls.crt but no tls.key is no certificate: the mint runs
// again into it, and the registries refuse to start on it.
func TestRegistriesTLSCertHalfPopulatedVolumeRemints(t *testing.T) {
	d, runner, fd, errBuf, p, cy := tlsDriver(t, "true")
	_, rec := stubSecretPlugin(t, runner, p.Base)
	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatal(err)
	}
	os.Remove(filepath.Join(fd.volumePath(tlsVol), "tls.key"))
	d.tlsCrt = nil

	var out, vErr bytes.Buffer
	if err := d.registries(t.Context(), &out, &vErr, tlsDomain, cy); err == nil {
		t.Fatal("registries started on a volume without tls.key")
	}
	if !strings.Contains(vErr.String(), "holds no complete tls.crt + tls.key pair") {
		t.Fatalf("wrong error:\n%s", vErr.String())
	}

	rec.Manifest = ""
	fd.log = nil
	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatal(err)
	}
	if rec.Manifest == "" {
		t.Fatal("a half-populated volume did not re-mint")
	}
	if slices.Contains(fd.log, "docker volume create "+tlsVol) {
		t.Fatal("the existing volume was re-created")
	}
	if _, ok := fd.volumeFile(tlsVol, "tls.key"); !ok {
		t.Fatal("the re-mint left the volume without tls.key")
	}
}

// A docker failure on the read-out is a docker failure, not "no cert":
// the mint, the registries and `tls status` all stop on it and name it.
func TestRegistriesTLSReadSurfacesTheContainerCreateError(t *testing.T) {
	d, runner, fd, errBuf, p, cy := tlsDriver(t, "true")
	stubSecretPlugin(t, runner, p.Base)
	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatal(err)
	}
	d.tlsCrt = nil
	fd.wrap = func(c execx.Cmd) (bool, error) {
		if len(c.Args) >= 2 && c.Args[0] == "container" && c.Args[1] == "create" {
			writeErr(c, "Error response from daemon: no such image: registry:2.8.3\n")
			return true, fmt.Errorf("exit 1")
		}
		return false, nil
	}

	var vErr bytes.Buffer
	if err := d.registriesTLSCert(t.Context(), tlsDomain, &vErr); err == nil {
		t.Fatal("the mint treated a docker failure as success")
	}
	if !strings.Contains(vErr.String(), "error: docker container create "+tlsVolIO+" (volume "+tlsVol+") failed: Error response from daemon: no such image") {
		t.Fatalf("mint error:\n%s", vErr.String())
	}
	vErr.Reset()
	var out bytes.Buffer
	if err := d.registries(t.Context(), &out, &vErr, tlsDomain, cy); err == nil {
		t.Fatal("registries started on a docker failure")
	}
	if strings.Contains(vErr.String(), "holds no complete") || !strings.Contains(vErr.String(), "docker container create") {
		t.Fatalf("registries error:\n%s", vErr.String())
	}
	vErr.Reset()
	out.Reset()
	if err := d.RegistryTLSStatus(t.Context(), tlsDomain, &out, &vErr); err == nil {
		t.Fatal("status reported success on a docker failure")
	}
	if strings.Contains(out.String(), "certificate   none") || !strings.Contains(vErr.String(), "docker container create") {
		t.Fatalf("status:\n%s\n%s", out.String(), vErr.String())
	}
}

// A mint killed mid-way leaves clusters/<domain>/.registry-tls-tmp.* behind
// (with the key in it); every mint sweeps the old ones first. A scratch dir
// younger than one hour can belong to a run that is still on: it stays. An
// old one whose lock another run holds stays too: age is not abandonment.
// Bash twin: "registries_tls_cert: old .registry-tls-tmp.* dirs are swept
// before the mint, and a young or a locked one stays".
func TestRegistriesTLSMintSweepsStaleScratchDirs(t *testing.T) {
	d, runner, _, errBuf, p, _ := tlsDriver(t, "true")
	stubSecretPlugin(t, runner, p.Base)
	stale := filepath.Join(p.Clusters, tlsDomain, registryTLSScratchPrefix+"abandoned")
	testutil.WriteFile(t, filepath.Join(stale, "tls.key"), "OLDKEY")
	old := time.Now().Add(-2 * time.Hour)
	if err := os.Chtimes(stale, old, old); err != nil {
		t.Fatal(err)
	}
	live := filepath.Join(p.Clusters, tlsDomain, registryTLSScratchPrefix+"live")
	testutil.WriteFile(t, filepath.Join(live, "tls.key"), "LIVEKEY")
	// An old scratch dir of a run that is still on: that run holds its lock.
	held := filepath.Join(p.Clusters, tlsDomain, registryTLSScratchPrefix+"held")
	testutil.WriteFile(t, filepath.Join(held, "tls.key"), "HELDKEY")
	if err := os.Chtimes(held, old, old); err != nil {
		t.Fatal(err)
	}
	hold, err := os.Open(held)
	if err != nil {
		t.Fatal(err)
	}
	defer hold.Close()
	if err := unix.Flock(int(hold.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
		t.Fatal(err)
	}
	// A FILE with the prefix is not a scratch dir: left alone (the bash sweep
	// removes directories only).
	note := filepath.Join(p.Clusters, tlsDomain, registryTLSScratchPrefix+"note")
	testutil.WriteFile(t, note, "keep")

	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatalf("registriesTLSCert: %v\n%s", err, errBuf.String())
	}
	if fsutil.DirExists(stale) {
		t.Fatal("the stale scratch dir survived the mint")
	}
	if !fsutil.FileExists(note) {
		t.Fatal("the sweep removed a file that only shares the prefix")
	}
	if !fsutil.FileExists(filepath.Join(live, "tls.key")) {
		t.Fatal("the sweep removed a scratch dir younger than one hour")
	}
	if !fsutil.FileExists(filepath.Join(held, "tls.key")) {
		t.Fatal("the sweep removed an old scratch dir whose lock another run holds")
	}
	os.Remove(note)
	if left := scratchDirs(t, p); !slices.Equal(left, []string{registryTLSScratchPrefix + "held", registryTLSScratchPrefix + "live"}) {
		t.Fatalf("scratch dirs left behind: %v", left)
	}
}

// The mint holds the lock of its scratch dir while the generator runs, so
// the sweep of another run does not remove it, also after one hour. Bash
// twin: "registries_tls_cert: the mint holds the lock of its scratch dir".
func TestRegistriesTLSMintLocksItsScratchDir(t *testing.T) {
	d, runner, _, errBuf, p, _ := tlsDriver(t, "true")
	pluginBin, _ := stubSecretPlugin(t, runner, p.Base)
	inner := runner.handler
	var lockErr error
	probed := false
	runner.handler = func(c execx.Cmd) error {
		if c.Name == pluginBin {
			dir, _ := envValue(c.Env, "PATH_SECRETS")
			f, err := os.Open(dir)
			if err != nil {
				t.Fatal(err)
			}
			lockErr = unix.Flock(int(f.Fd()), unix.LOCK_EX|unix.LOCK_NB)
			_ = f.Close()
			probed = true
		}
		return inner(c)
	}
	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatalf("registriesTLSCert: %v\n%s", err, errBuf.String())
	}
	if !probed || !errors.Is(lockErr, unix.EWOULDBLOCK) {
		t.Fatalf("the lock of the scratch dir at the generator run: %v (probed %v), want EWOULDBLOCK", lockErr, probed)
	}
}

// lo makes, locks and removes its scratch dir through the os.Root of the
// domain dir that it walked. A link that takes the place of the domain dir
// while the generator runs does not move the removal: lo removes its own
// scratch dir, and not a directory of the same name behind the link.
func TestRegistriesTLSMintRemovesItsScratchDirThroughTheDomainDirItWalked(t *testing.T) {
	d, runner, _, errBuf, p, _ := tlsDriver(t, "true")
	pluginBin, _ := stubSecretPlugin(t, runner, p.Base)
	domainDir := filepath.Join(p.Clusters, tlsDomain)
	moved := filepath.Join(t.TempDir(), "moved")
	other := filepath.Join(t.TempDir(), "other")
	name := ""
	inner := runner.handler
	runner.handler = func(c execx.Cmd) error {
		if c.Name == pluginBin && name == "" {
			dir, _ := envValue(c.Env, "PATH_SECRETS")
			name = filepath.Base(dir)
			testutil.WriteFile(t, filepath.Join(other, name, "keep"), "decoy")
			if err := os.Rename(domainDir, moved); err != nil {
				t.Fatal(err)
			}
			if err := os.Symlink(other, domainDir); err != nil {
				t.Fatal(err)
			}
		}
		return inner(c)
	}
	_ = d.registriesTLSCert(t.Context(), tlsDomain, errBuf)
	if name == "" {
		t.Fatalf("the generator did not run:\n%s", errBuf.String())
	}
	if !fsutil.FileExists(filepath.Join(other, name, "keep")) {
		t.Fatal("lo removed the directory of the same name behind the link")
	}
	if fsutil.DirExists(filepath.Join(moved, name)) {
		t.Fatalf("the scratch dir %s stays in the domain dir that lo walked", name)
	}
}

// lo opens each element of the path to the domain dir through the os.Root
// of the element before it, and checks that the open directory is the one
// that its Lstat found. A link to another directory of the project that
// takes the place of the domain dir between the check and the open stops
// the run before the generator runs. Bash walks the path by name and has no
// twin of this case.
func TestRegistriesTLSCertStopsWhenTheDomainDirChangesAfterTheWalk(t *testing.T) {
	d, runner, _, errBuf, p, _ := tlsDriver(t, "true")
	_, rec := stubSecretPlugin(t, runner, p.Base)
	domainDir := filepath.Join(p.Clusters, tlsDomain)
	other := filepath.Join(p.Clusters, "other")
	if err := os.MkdirAll(other, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(domainDir, 0o755); err != nil {
		t.Fatal(err)
	}
	moved := filepath.Join(t.TempDir(), "moved")
	t.Cleanup(func() { registryTLSBeforeDomainOpen = func(string) {} })
	registryTLSBeforeDomainOpen = func(cur string) {
		if cur != domainDir {
			return
		}
		registryTLSBeforeDomainOpen = func(string) {}
		if err := os.Rename(domainDir, moved); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink("other", domainDir); err != nil {
			t.Fatal(err)
		}
	}
	err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf)
	want := "error: registry TLS: lo cannot make its scratch directory in " + domainDir + ". Next: check " + domainDir
	if err == nil || !strings.Contains(errBuf.String(), want) {
		t.Fatalf("want the stop with %q, got %v:\n%s", want, err, errBuf.String())
	}
	if rec.Manifest != "" {
		t.Fatal("the generator ran with a scratch dir in the other directory")
	}
	if entries, _ := os.ReadDir(other); len(entries) != 0 {
		t.Fatalf("lo wrote into the other directory: %v", entries)
	}
}

// The sweep removes only the scratch dir that it aged. After it takes the
// lock, the locked directory must be that directory (os.SameFile) and still
// older than one hour. Bash twin: "registries_tls_cert: the sweep removes
// only the scratch dir that it aged and locked".
func TestRegistriesTLSMintSweepsOnlyTheScratchDirThatItAged(t *testing.T) {
	for name, change := range map[string]func(t *testing.T, stale string){
		// Another old directory of the same name: only the identity differs.
		"another old dir of the same name": func(t *testing.T, stale string) {
			if err := os.Rename(stale, filepath.Join(t.TempDir(), "aside")); err != nil {
				t.Fatal(err)
			}
			testutil.WriteFile(t, filepath.Join(stale, "keep"), "keep")
			old := time.Now().Add(-2 * time.Hour)
			if err := os.Chtimes(stale, old, old); err != nil {
				t.Fatal(err)
			}
		},
		// A new entry in the directory: only the age differs.
		"an entry made in it": func(t *testing.T, stale string) {
			testutil.WriteFile(t, filepath.Join(stale, "keep"), "keep")
		},
	} {
		t.Run(name, func(t *testing.T) {
			d, runner, _, errBuf, p, _ := tlsDriver(t, "true")
			stubSecretPlugin(t, runner, p.Base)
			stale := filepath.Join(p.Clusters, tlsDomain, registryTLSScratchPrefix+"aged")
			testutil.WriteFile(t, filepath.Join(stale, "tls.key"), "OLDKEY")
			old := time.Now().Add(-2 * time.Hour)
			if err := os.Chtimes(stale, old, old); err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { registryTLSBeforeSweepLock = func(string) {} })
			registryTLSBeforeSweepLock = func(dir string) {
				if dir == stale {
					change(t, stale)
				}
			}
			if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
				t.Fatalf("registriesTLSCert: %v\n%s", err, errBuf.String())
			}
			if !fsutil.FileExists(filepath.Join(stale, "keep")) {
				t.Fatal("the sweep removed a directory that is not the one that it aged")
			}
		})
	}
}

// lo removes its scratch dir only when the name still names the directory
// that it locked. A directory that takes the place of the scratch dir while
// the generator runs stays, and lo warns. Bash twin: "registries_tls_cert:
// a scratch dir that changes stops the store, and lo removes no other
// directory".
func TestRegistriesTLSMintDoesNotRemoveADirThatTookThePlaceOfItsScratchDir(t *testing.T) {
	d, runner, _, errBuf, p, _ := tlsDriver(t, "true")
	pluginBin, _ := stubSecretPlugin(t, runner, p.Base)
	scratch := ""
	inner := runner.handler
	runner.handler = func(c execx.Cmd) error {
		if c.Name == pluginBin && scratch == "" {
			scratch, _ = envValue(c.Env, "PATH_SECRETS")
			if err := os.Rename(scratch, filepath.Join(t.TempDir(), "own")); err != nil {
				t.Fatal(err)
			}
			testutil.WriteFile(t, filepath.Join(scratch, "keep"), "keep")
		}
		return inner(c)
	}
	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatalf("registriesTLSCert: %v\n%s", err, errBuf.String())
	}
	if scratch == "" {
		t.Fatalf("the generator did not run:\n%s", errBuf.String())
	}
	if !fsutil.FileExists(filepath.Join(scratch, "keep")) {
		t.Fatal("lo removed the directory that took the place of its scratch dir")
	}
	want := "registry TLS: the scratch directory " + scratch + " is not the directory that lo checked, so lo does not remove it. Next: check " + filepath.Dir(scratch)
	if !strings.Contains(errBuf.String(), want) {
		t.Fatalf("want the [warn] %q, got:\n%s", want, errBuf.String())
	}
}

// lo removes the entries of its scratch dir through the os.Root that it
// checked, and then the empty dir by name. A directory with an entry that
// takes the name after the check stays: the removal by name fails on it,
// and lo warns. The scratch dir of lo, now at another path, is empty. Bash
// twin (by path): "registries_tls_cert: a scratch dir that changes stops
// the store, and lo removes no other directory".
func TestRegistriesTLSMintRemovesNoDirThatTakesTheNameAfterTheCheck(t *testing.T) {
	d, runner, _, errBuf, p, _ := tlsDriver(t, "true")
	stubSecretPlugin(t, runner, p.Base)
	own := filepath.Join(t.TempDir(), "own")
	scratch := ""
	t.Cleanup(func() { registryTLSBeforeScratchRemove = func(string) {} })
	registryTLSBeforeScratchRemove = func(path string) {
		registryTLSBeforeScratchRemove = func(string) {}
		scratch = path
		if err := os.Rename(path, own); err != nil {
			t.Fatal(err)
		}
		testutil.WriteFile(t, filepath.Join(path, "keep"), "keep")
	}
	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatalf("registriesTLSCert: %v\n%s", err, errBuf.String())
	}
	if scratch == "" {
		t.Fatalf("the removal did not run:\n%s", errBuf.String())
	}
	if !fsutil.FileExists(filepath.Join(scratch, "keep")) {
		t.Fatal("lo removed the directory that took the name of its scratch dir")
	}
	if entries, err := os.ReadDir(own); err != nil || len(entries) != 0 {
		t.Fatalf("the scratch dir of lo = %v, %v; want no entry", entries, err)
	}
	want := "registry TLS: the scratch directory " + scratch + " is not the directory that lo checked, so lo does not remove it. Next: check " + filepath.Dir(scratch)
	if !strings.Contains(errBuf.String(), want) {
		t.Fatalf("want the [warn] %q, got:\n%s", want, errBuf.String())
	}
}

// lo removes the name of its scratch dir only while it is an empty
// directory (rmdir), so a regular file that takes the name stays: after the
// check of the removal, and when the open of the new dir fails. lo warns
// in both cases. In the second case, a file that the test cannot open (mode
// 0) makes the open fail, so it does not run as root.
func TestRegistriesTLSMintRemovesNoFileThatTakesTheNameOfItsScratchDir(t *testing.T) {
	for _, tc := range []struct {
		name string
		hook *func(string)
		mode os.FileMode
		fail bool
	}{
		{"after the check", &registryTLSBeforeScratchRemove, 0o600, false},
		{"when the open fails", &registryTLSBeforeScratchOpen, 0, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if tc.mode == 0 && os.Geteuid() == 0 {
				t.Skip("root opens a file of mode 0")
			}
			d, runner, _, errBuf, p, _ := tlsDriver(t, "true")
			pluginBin, _ := stubSecretPlugin(t, runner, p.Base)
			ran := false
			inner := runner.handler
			runner.handler = func(c execx.Cmd) error {
				if c.Name == pluginBin {
					ran = true
				}
				return inner(c)
			}
			own := filepath.Join(t.TempDir(), "own")
			scratch := ""
			t.Cleanup(func() { *tc.hook = func(string) {} })
			*tc.hook = func(path string) {
				*tc.hook = func(string) {}
				scratch = path
				if err := os.Rename(path, own); err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(path, []byte("keep"), tc.mode); err != nil {
					t.Fatal(err)
				}
			}
			err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf)
			if tc.fail != (err != nil) {
				t.Fatalf("registriesTLSCert: %v (want an error: %v)\n%s", err, tc.fail, errBuf.String())
			}
			if scratch == "" || ran == tc.fail {
				t.Fatalf("scratch %q, generator ran %v:\n%s", scratch, ran, errBuf.String())
			}
			fi, lerr := os.Lstat(scratch)
			if lerr != nil || !fi.Mode().IsRegular() || fi.Size() != int64(len("keep")) {
				t.Fatalf("the file at the name of the scratch dir = %v, %v; want the file of the test", fi, lerr)
			}
			if entries, err := os.ReadDir(own); err != nil || len(entries) != 0 {
				t.Fatalf("the scratch dir of lo = %v, %v; want no entry", entries, err)
			}
			want := "registry TLS: the scratch directory " + scratch + " is not the directory that lo checked, so lo does not remove it. Next: check " + filepath.Dir(scratch)
			if !strings.Contains(errBuf.String(), want) {
				t.Fatalf("want the [warn] %q, got:\n%s", want, errBuf.String())
			}
		})
	}
}

// When lo does not get the lock of its new scratch dir, it removes the dir
// only when the name still names the dir that it opened. Here a test holds
// the lock of the new dir, moves it away and puts another dir with an entry
// at its name: that dir stays, and lo warns.
func TestRegistriesTLSMintLockFailureRemovesNoDirThatItDidNotMake(t *testing.T) {
	d, runner, _, errBuf, p, _ := tlsDriver(t, "true")
	pluginBin, _ := stubSecretPlugin(t, runner, p.Base)
	ran := false
	inner := runner.handler
	runner.handler = func(c execx.Cmd) error {
		if c.Name == pluginBin {
			ran = true
		}
		return inner(c)
	}
	scratch := ""
	var hold *os.File
	t.Cleanup(func() {
		registryTLSBeforeScratchLock = func(string) {}
		if hold != nil {
			_ = hold.Close()
		}
	})
	registryTLSBeforeScratchLock = func(path string) {
		registryTLSBeforeScratchLock = func(string) {}
		scratch = path
		var err error
		if hold, err = os.Open(path); err != nil {
			t.Fatal(err)
		}
		if err := unix.Flock(int(hold.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
			t.Fatal(err)
		}
		if err := os.Rename(path, filepath.Join(t.TempDir(), "made")); err != nil {
			t.Fatal(err)
		}
		testutil.WriteFile(t, filepath.Join(path, "keep"), "keep")
	}
	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err == nil {
		t.Fatalf("want an error, got none:\n%s", errBuf.String())
	}
	if scratch == "" || ran {
		t.Fatalf("want a stop before the generator (scratch %q, generator ran %v):\n%s", scratch, ran, errBuf.String())
	}
	if !fsutil.FileExists(filepath.Join(scratch, "keep")) {
		t.Fatal("lo removed a directory that it did not make")
	}
	want := "registry TLS: the scratch directory " + scratch + " is not the directory that lo checked, so lo does not remove it. Next: check " + filepath.Dir(scratch)
	if !strings.Contains(errBuf.String(), want) {
		t.Fatalf("want the [warn] %q, got:\n%s", want, errBuf.String())
	}
}

// Half a legacy pair is no pair: one [warn] names it, nothing is imported,
// a fresh cert is minted.
func TestRegistriesTLSCertIncompleteLegacyPairWarnsAndMints(t *testing.T) {
	d, runner, fd, errBuf, p, _ := tlsDriver(t, "true")
	_, rec := stubSecretPlugin(t, runner, p.Base)
	legacy := filepath.Join(p.Base, ".secrets", "tls", "registries")
	testutil.WriteFile(t, filepath.Join(legacy, "tls.crt"), fakePEM("CERTIFICATE", "LEGACYCRT"))

	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatalf("registriesTLSCert: %v\n%s", err, errBuf.String())
	}
	want := "registry TLS: the legacy directory " + legacy + " holds an incomplete pair (tls.crt or tls.key is missing). Minting a fresh certificate."
	if strings.Count(errBuf.String(), "[warn]") != 1 || !strings.Contains(errBuf.String(), want) {
		t.Fatalf("want one [warn] %q, got:\n%s", want, errBuf.String())
	}
	if rec.Manifest == "" {
		t.Fatal("no fresh mint after the incomplete pair")
	}
	if got, _ := fd.volumeFile(tlsVol, "tls.crt"); got != rec.Crt {
		t.Fatalf("volume tls.crt = %q, want the fresh mint", got)
	}
	if importedFrom(errBuf.String(), legacy) {
		t.Fatalf("something was imported from the incomplete pair:\n%s", errBuf.String())
	}
	if _, err := os.Lstat(filepath.Join(legacy, "tls.crt")); err == nil {
		t.Fatal("the legacy tls.crt is still there after the mint")
	}
}

func TestRegistriesTLSCertSANChangeRemints(t *testing.T) {
	d, runner, fd, errBuf, p, _ := tlsDriver(t, "true")
	_, rec := stubSecretPlugin(t, runner, p.Base)
	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatal(err)
	}
	// The volume was minted for another SAN set (a mirror added since).
	os.WriteFile(filepath.Join(fd.volumePath(tlsVol), ".sans"), []byte("lok8s.local\n"), 0o644)
	before, _ := fd.volumeFile(tlsVol, "tls.crt")
	rec.Manifest = ""
	fd.log = nil

	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatal(err)
	}
	if rec.Manifest == "" {
		t.Fatal("changed SAN set did not re-mint")
	}
	if slices.Contains(fd.log, "docker volume create "+tlsVol) {
		t.Fatal("existing volume re-created on a re-mint")
	}
	if got, _ := fd.volumeFile(tlsVol, "tls.crt"); got != rec.Crt || got == before {
		t.Fatalf("volume tls.crt = %q after the re-mint", got)
	}
}

func TestRegistriesTLSCertNoopWhenTLSDisabled(t *testing.T) {
	d, _, fd, errBuf, _, _ := tlsDriver(t, "false")
	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatal(err)
	}
	if fd.volumeExists(tlsVol) || len(fd.log) != 0 {
		t.Fatalf("plain mode touched docker:\n%s", strings.Join(fd.log, "\n"))
	}
}

func TestRegistriesTLSCertFailsFastWhenPluginMissing(t *testing.T) {
	d, _, fd, _, p, _ := tlsDriver(t, "true")
	t.Setenv(render.ModeEnv, string(render.ModeExec)) // only the exec pipeline needs the binary
	t.Setenv("KUSTOMIZE_PLUGIN_HOME", filepath.Join(p.Base, ".kustomize-empty"))

	var vErr bytes.Buffer
	if err := d.registriesTLSCert(t.Context(), tlsDomain, &vErr); err == nil {
		t.Fatal("missing plugin reconciled as success")
	}
	if !strings.Contains(vErr.String(), "Secret plugin is not built") {
		t.Fatalf("wrong error:\n%s", vErr.String())
	}
	if fd.volumeExists(tlsVol) {
		t.Fatal("volume created although nothing could be minted")
	}
}

// TestRegistriesTLSCertImportsTheLegacyDirectory: a project that minted
// before v0.4.0 holds the pair under <Base>/.secrets/tls/registries. The
// first run creates the volume from those files byte for byte, warns once
// that the running containers still mount the directory, and leaves the
// files alone; the generator is not invoked when the SAN set still fits.
// A valid legacy pair (the key of its certificate, which names exactly the
// SAN set) goes into the volume. The volume then holds a valid leaf, so the
// same run removes the legacy files. Bash twin: "registries_tls_cert:
// imports a valid legacy .secrets/tls/registries pair once, then removes
// it, one [warn]".
func TestRegistriesTLSCertImportsTheLegacyDirectory(t *testing.T) {
	d, runner, fd, errBuf, p, _ := tlsDriver(t, "true")
	_, rec := stubSecretPlugin(t, runner, p.Base)
	rf, err := regFile()
	if err != nil {
		t.Fatal(err)
	}
	legacy := filepath.Join(p.Base, ".secrets", "tls", "registries")
	legacyCrt, legacyKey := realLeaf(t, registryTLSSANs(rf)...)
	testutil.WriteFile(t, filepath.Join(legacy, "tls.crt"), legacyCrt)
	testutil.WriteFile(t, filepath.Join(legacy, "tls.key"), legacyKey)
	testutil.WriteFile(t, filepath.Join(legacy, ".sans"), strings.Join(registryTLSSANs(rf), "\n")+"\n")
	// The import keeps the bytes in memory: no scratch dir at the store.
	var atStore []string
	fd.wrap = func(c execx.Cmd) (bool, error) {
		if len(c.Args) > 0 && c.Args[0] == "cp" {
			atStore = append(atStore, scratchDirs(t, p)...)
		}
		return false, nil
	}

	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatalf("registriesTLSCert: %v\n%s", err, errBuf.String())
	}
	if rec.Manifest != "" {
		t.Fatal("the generator ran although the legacy pair was imported")
	}
	if len(atStore) != 0 {
		t.Fatalf("the import made a scratch dir: %v", atStore)
	}
	// The tls.key of the volume has the mode 0600, as the mint writes it:
	// the tar stream holds the mode.
	if fi, err := os.Stat(filepath.Join(fd.volumePath(tlsVol), "tls.key")); err != nil || fi.Mode().Perm() != 0o600 {
		t.Fatalf("the volume tls.key: %v, %v; want the mode 0600", fi, err)
	}
	for file, want := range map[string]string{"tls.crt": legacyCrt, "tls.key": legacyKey} {
		if got, ok := fd.volumeFile(tlsVol, file); !ok || got != want {
			t.Fatalf("imported %s = %q, %v; want %q", file, got, ok, want)
		}
	}
	// The import gives the bytes that it checked to one docker cp as a tar
	// stream, and no docker argv names the legacy directory. It writes no
	// scratch dir.
	if want := []string{"tls.crt 0644 0:0", "tls.key 0600 0:0", ".sans 0644 0:0"}; !slices.Equal(fd.cpEntries, want) {
		t.Fatalf("docker cp - entries = %v, want %v", fd.cpEntries, want)
	}
	for _, l := range fd.log {
		if strings.HasPrefix(l, "docker cp ") && strings.Contains(l, legacy) {
			t.Fatalf("a copy from the legacy directory: %s", l)
		}
	}
	if left := scratchDirs(t, p); len(left) != 0 {
		t.Fatalf("scratch dirs left behind: %v", left)
	}
	warns := strings.Count(errBuf.String(), "[warn]")
	if warns != 1 || !strings.Contains(errBuf.String(), legacy) ||
		!strings.Contains(errBuf.String(), "lo registry down && lo registry up") {
		t.Fatalf("want exactly one [warn] naming %s and the recreate command, got %d:\n%s", legacy, warns, errBuf.String())
	}
	for _, name := range []string{"tls.key", "tls.crt"} {
		if _, err := os.Lstat(filepath.Join(legacy, name)); err == nil {
			t.Fatalf("the legacy %s is still there after the import", name)
		}
	}
	if !fsutil.DirExists(legacy) {
		t.Fatal("the import removed the legacy directory")
	}
	if string(d.tlsCrt) != legacyCrt {
		t.Fatalf("cert after import = %q", d.tlsCrt)
	}

	// A second run finds the volume and imports nothing again.
	errBuf.Reset()
	fd.log = nil
	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatal(err)
	}
	if strings.Contains(errBuf.String(), "[warn]") || slices.Contains(fd.log, "docker volume create "+tlsVol) {
		t.Fatalf("second run imported again:\n%s\n%s", errBuf.String(), strings.Join(fd.log, "\n"))
	}
}

func TestRegistriesTLSCertImportWithStaleSANsRemints(t *testing.T) {
	d, runner, fd, errBuf, p, _ := tlsDriver(t, "true")
	_, rec := stubSecretPlugin(t, runner, p.Base)
	rf, err := regFile()
	if err != nil {
		t.Fatal(err)
	}
	legacy := filepath.Join(p.Base, ".secrets", "tls", "registries")
	legacyCrt, legacyKey := realLeaf(t, registryTLSSANs(rf)...)
	testutil.WriteFile(t, filepath.Join(legacy, "tls.crt"), legacyCrt)
	testutil.WriteFile(t, filepath.Join(legacy, "tls.key"), legacyKey)
	// No .sans: the SAN set the legacy pair was minted for is unknown.

	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatalf("registriesTLSCert: %v\n%s", err, errBuf.String())
	}
	if !importedFrom(errBuf.String(), legacy) {
		t.Fatalf("the valid legacy pair was not imported:\n%s", errBuf.String())
	}
	if rec.Manifest == "" {
		t.Fatal("an import without a SAN record must re-mint")
	}
	if got, _ := fd.volumeFile(tlsVol, "tls.crt"); got != rec.Crt {
		t.Fatalf("volume tls.crt = %q, want the fresh mint", got)
	}
	if n := strings.Count(strings.Join(fd.log, "\n"), "docker volume create "+tlsVol); n != 1 {
		t.Fatalf("volume created %d times", n)
	}
	// The mint removed the legacy pair; the directory stays.
	for _, name := range []string{"tls.key", "tls.crt"} {
		if _, err := os.Lstat(filepath.Join(legacy, name)); err == nil {
			t.Fatalf("the legacy %s is still there after the mint", name)
		}
	}
	if !fsutil.DirExists(legacy) {
		t.Fatal("the mint removed the legacy directory")
	}
}

// The removal takes tls.key, then tls.crt. A linked file loses its link,
// and its target stays. Bash twin: "registries_tls_cert: the import
// removes the legacy pair in the same run, a link and not its target".
func TestRegistriesTLSCertImportRetiresTheLegacyPairALinkNotItsTarget(t *testing.T) {
	d, runner, fd, errBuf, p, _ := tlsDriver(t, "true")
	_, rec := stubSecretPlugin(t, runner, p.Base)
	rf, err := regFile()
	if err != nil {
		t.Fatal(err)
	}
	legacy := filepath.Join(p.Base, ".secrets", "tls", "registries")
	target := filepath.Join(p.Base, "elsewhere", "key.pem")
	legacyCrt, legacyKey := realLeaf(t, registryTLSSANs(rf)...)
	testutil.WriteFile(t, target, legacyKey)
	testutil.WriteFile(t, filepath.Join(legacy, "tls.crt"), legacyCrt)
	if err := os.Symlink(target, filepath.Join(legacy, "tls.key")); err != nil {
		t.Fatal(err)
	}
	testutil.WriteFile(t, filepath.Join(legacy, ".sans"), strings.Join(registryTLSSANs(rf), "\n")+"\n")
	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatalf("import: %v\n%s", err, errBuf.String())
	}
	if rec.Manifest != "" {
		t.Fatal("the import minted")
	}
	if got, _ := fd.volumeFile(tlsVol, "tls.key"); got != legacyKey {
		t.Fatalf("volume tls.key = %q, want the bytes of the target of the link", got)
	}
	for _, name := range []string{"tls.key", "tls.crt"} {
		if _, err := os.Lstat(filepath.Join(legacy, name)); err == nil {
			t.Fatalf("the legacy %s is still there after the import", name)
		}
	}
	if !fsutil.FileExists(target) {
		t.Fatal("the removal took the target of the linked legacy key")
	}
}

// The import reads no legacy file through a link on the legacy path: the
// run stops before it writes anything, and the files stay. Bash twin:
// "registries_tls_cert: the import reads no legacy file through a linked
// directory on the path".
func TestRegistriesTLSCertImportReadsNoFileThroughALinkOnThePath(t *testing.T) {
	d, runner, fd, errBuf, p, _ := tlsDriver(t, "true")
	_, rec := stubSecretPlugin(t, runner, p.Base)
	rf, err := regFile()
	if err != nil {
		t.Fatal(err)
	}
	outside := filepath.Join(t.TempDir(), "secrets")
	pair := filepath.Join(outside, "tls", "registries")
	crt, key := realLeaf(t, registryTLSSANs(rf)...)
	testutil.WriteFile(t, filepath.Join(pair, "tls.crt"), crt)
	testutil.WriteFile(t, filepath.Join(pair, "tls.key"), key)
	secrets := filepath.Join(p.Base, ".secrets")
	if err := os.Symlink(outside, secrets); err != nil {
		t.Fatal(err)
	}

	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err == nil {
		t.Fatalf("the run passed:\n%s", errBuf.String())
	}
	legacy := filepath.Join(secrets, "tls", "registries")
	want := "error: registry TLS: lo does not read the legacy pair in " + legacy + " through the symbolic link " + secrets + ". Next: remove the legacy files by hand\n"
	if !strings.Contains(errBuf.String(), want) {
		t.Fatalf("want %q, got:\n%s", want, errBuf.String())
	}
	if rec.Manifest != "" || slices.Contains(fd.log, "docker volume create "+tlsVol) {
		t.Fatalf("the run wrote a certificate:\n%s", strings.Join(fd.log, "\n"))
	}
	if !fsutil.FileExists(filepath.Join(pair, "tls.crt")) || !fsutil.FileExists(filepath.Join(pair, "tls.key")) {
		t.Fatal("a file of the pair out of the project went")
	}
}

// A legacy file that links out of the project is not read: one [warn], a
// fresh mint, and the removal takes the link, not its target. Bash twin:
// "registries_tls_cert: a legacy file that links out of the project is
// not imported".
func TestRegistriesTLSCertDoesNotImportAFileLinkOutOfTheProject(t *testing.T) {
	d, runner, fd, errBuf, p, _ := tlsDriver(t, "true")
	_, rec := stubSecretPlugin(t, runner, p.Base)
	rf, err := regFile()
	if err != nil {
		t.Fatal(err)
	}
	legacy := filepath.Join(p.Base, ".secrets", "tls", "registries")
	target := filepath.Join(t.TempDir(), "key.pem")
	crt, key := realLeaf(t, registryTLSSANs(rf)...)
	testutil.WriteFile(t, target, key)
	testutil.WriteFile(t, filepath.Join(legacy, "tls.crt"), crt)
	if err := os.Symlink(target, filepath.Join(legacy, "tls.key")); err != nil {
		t.Fatal(err)
	}

	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatalf("registriesTLSCert: %v\n%s", err, errBuf.String())
	}
	want := "registry TLS: the legacy file " + filepath.Join(legacy, "tls.key") + " is a symbolic link out of the project, which lo does not read. Minting a fresh certificate."
	if strings.Count(errBuf.String(), "[warn]") != 1 || !strings.Contains(errBuf.String(), want) {
		t.Fatalf("want one [warn] %q, got:\n%s", want, errBuf.String())
	}
	if rec.Manifest == "" || importedFrom(errBuf.String(), legacy) {
		t.Fatalf("no mint, or an import:\n%s", errBuf.String())
	}
	if got, _ := fd.volumeFile(tlsVol, "tls.key"); got != rec.Key {
		t.Fatalf("volume tls.key = %q, want the fresh key", got)
	}
	if _, err := os.Lstat(filepath.Join(legacy, "tls.key")); err == nil {
		t.Fatal("the legacy link is still there after the mint")
	}
	if !fsutil.FileExists(target) {
		t.Fatal("the removal took the target out of the project")
	}
}

// The import stores the bytes that it checked: a legacy file that changes
// after the check does not reach the volume. The fake docker changes
// tls.crt and tls.key at the volume create of the store. Bash twin:
// "registries_tls_cert: the import stores the bytes that it checked".
func TestRegistriesTLSCertImportStoresTheBytesThatItChecked(t *testing.T) {
	d, runner, fd, errBuf, p, _ := tlsDriver(t, "true")
	_, rec := stubSecretPlugin(t, runner, p.Base)
	rf, err := regFile()
	if err != nil {
		t.Fatal(err)
	}
	legacy := filepath.Join(p.Base, ".secrets", "tls", "registries")
	crt, key := realLeaf(t, registryTLSSANs(rf)...)
	testutil.WriteFile(t, filepath.Join(legacy, "tls.crt"), crt)
	testutil.WriteFile(t, filepath.Join(legacy, "tls.key"), key)
	testutil.WriteFile(t, filepath.Join(legacy, ".sans"), strings.Join(registryTLSSANs(rf), "\n")+"\n")
	changed := false
	fd.wrap = func(c execx.Cmd) (bool, error) {
		if strings.Join(c.Args, " ") == "volume create "+tlsVol {
			testutil.WriteFile(t, filepath.Join(legacy, "tls.crt"), fakePEM("CERTIFICATE", "CHANGEDCRT"))
			testutil.WriteFile(t, filepath.Join(legacy, "tls.key"), fakePEM("PRIVATE KEY", "CHANGEDKEY"))
			changed = true
		}
		return false, nil
	}

	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatalf("registriesTLSCert: %v\n%s", err, errBuf.String())
	}
	if !changed || !importedFrom(errBuf.String(), legacy) || rec.Manifest != "" {
		t.Fatalf("want an import that the fake changed under, got changed=%v:\n%s", changed, errBuf.String())
	}
	for file, want := range map[string]string{"tls.crt": crt, "tls.key": key} {
		if got, _ := fd.volumeFile(tlsVol, file); got != want {
			t.Fatalf("volume %s = %q, want the checked bytes %q", file, got, want)
		}
	}
}

// A legacy file whose link changes after the open is not imported: the
// open file and the file at the path are not the same file. tls.key links
// to the key of the certificate, and the hook points the link at another
// file after the open. Bash twin: "registries_tls_cert: a legacy file that
// changes between the open and the check is not imported".
func TestRegistriesTLSCertImportStopsWhenALegacyFileChangesAfterTheOpen(t *testing.T) {
	d, runner, fd, errBuf, p, _ := tlsDriver(t, "true")
	_, rec := stubSecretPlugin(t, runner, p.Base)
	rf, err := regFile()
	if err != nil {
		t.Fatal(err)
	}
	legacy := filepath.Join(p.Base, ".secrets", "tls", "registries")
	first := filepath.Join(p.Base, "keys", "key.pem")
	decoy := filepath.Join(p.Base, "decoy.pem")
	crt, key := realLeaf(t, registryTLSSANs(rf)...)
	testutil.WriteFile(t, first, key)
	testutil.WriteFile(t, decoy, fakePEM("PRIVATE KEY", "DECOY"))
	testutil.WriteFile(t, filepath.Join(legacy, "tls.crt"), crt)
	link := filepath.Join(legacy, "tls.key")
	if err := os.Symlink(first, link); err != nil {
		t.Fatal(err)
	}
	swapped := false
	t.Cleanup(func() { registryTLSBeforeLegacyCheck = func(string) {} })
	registryTLSBeforeLegacyCheck = func(path string) {
		if path != link || swapped {
			return
		}
		if err := os.Remove(link); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(decoy, link); err != nil {
			t.Fatal(err)
		}
		swapped = true
	}

	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatalf("registriesTLSCert: %v\n%s", err, errBuf.String())
	}
	if !swapped {
		t.Fatalf("the hook did not run:\n%s", errBuf.String())
	}
	want := "registry TLS: the legacy directory " + legacy + " holds no valid pair for the registry hosts. Minting a fresh certificate."
	if !strings.Contains(errBuf.String(), want) || importedFrom(errBuf.String(), legacy) || rec.Manifest == "" {
		t.Fatalf("want no import and a mint, got:\n%s", errBuf.String())
	}
	if got, _ := fd.volumeFile(tlsVol, "tls.key"); got != rec.Key {
		t.Fatalf("volume tls.key = %q, want the fresh key", got)
	}
}

// The import reads through the directory that the walk checked: another
// directory at the legacy path, after the walk, stops the run before it
// writes anything. The hook moves the legacy directory away and puts a
// valid pair at its path. Bash twin: "registries_tls_cert: another
// directory in the place of the legacy directory during the import stops
// it".
func TestRegistriesTLSCertImportStopsWhenTheLegacyDirectoryChanges(t *testing.T) {
	d, runner, fd, errBuf, p, _ := tlsDriver(t, "true")
	_, rec := stubSecretPlugin(t, runner, p.Base)
	rf, err := regFile()
	if err != nil {
		t.Fatal(err)
	}
	legacy := filepath.Join(p.Base, ".secrets", "tls", "registries")
	crt, key := realLeaf(t, registryTLSSANs(rf)...)
	testutil.WriteFile(t, filepath.Join(legacy, "tls.crt"), crt)
	testutil.WriteFile(t, filepath.Join(legacy, "tls.key"), key)
	swapped := false
	t.Cleanup(func() { registryTLSBeforeOpenLegacy = func() {} })
	registryTLSBeforeOpenLegacy = func() {
		if err := os.Rename(legacy, legacy+".moved"); err != nil {
			t.Fatal(err)
		}
		other, otherKey := realLeaf(t, registryTLSSANs(rf)...)
		testutil.WriteFile(t, filepath.Join(legacy, "tls.crt"), other)
		testutil.WriteFile(t, filepath.Join(legacy, "tls.key"), otherKey)
		swapped = true
	}

	err = d.registriesTLSCert(t.Context(), tlsDomain, errBuf)
	registryTLSBeforeOpenLegacy = func() {}
	if !swapped {
		t.Fatalf("the hook did not run:\n%s", errBuf.String())
	}
	if err == nil {
		t.Fatalf("the run passed:\n%s", errBuf.String())
	}
	want := "error: registry TLS: lo cannot read the legacy directory " + legacy + ". Next: fix its permissions, or remove it by hand\n"
	if !strings.Contains(errBuf.String(), want) {
		t.Fatalf("want %q, got:\n%s", want, errBuf.String())
	}
	if rec.Manifest != "" || slices.Contains(fd.log, "docker volume create "+tlsVol) {
		t.Fatalf("the run wrote a certificate:\n%s", strings.Join(fd.log, "\n"))
	}
	for _, dir := range []string{legacy, legacy + ".moved"} {
		if !fsutil.FileExists(filepath.Join(dir, "tls.crt")) || !fsutil.FileExists(filepath.Join(dir, "tls.key")) {
			t.Fatalf("a file of %s went", dir)
		}
	}
}

// lo reads no legacy file through a link that leads out of the project,
// also when the link is a directory in the project: tls.key links to
// .secrets/real/tls.key, and .secrets/real links to a directory out of the
// project. os.Root refuses the path at the open. One [warn], and a mint.
// Bash twin: "registries_tls_cert: a legacy file is not read through a
// linked directory that leads out of the project".
func TestRegistriesTLSCertDoesNotReadThroughALinkedDirectoryOutOfTheProject(t *testing.T) {
	d, runner, fd, errBuf, p, _ := tlsDriver(t, "true")
	_, rec := stubSecretPlugin(t, runner, p.Base)
	rf, err := regFile()
	if err != nil {
		t.Fatal(err)
	}
	legacy := filepath.Join(p.Base, ".secrets", "tls", "registries")
	outside := t.TempDir()
	crt, key := realLeaf(t, registryTLSSANs(rf)...)
	testutil.WriteFile(t, filepath.Join(outside, "tls.key"), key)
	testutil.WriteFile(t, filepath.Join(legacy, "tls.crt"), crt)
	if err := os.Symlink(outside, filepath.Join(p.Base, ".secrets", "real")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join("..", "..", "real", "tls.key"), filepath.Join(legacy, "tls.key")); err != nil {
		t.Fatal(err)
	}

	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatalf("registriesTLSCert: %v\n%s", err, errBuf.String())
	}
	want := "registry TLS: the legacy file " + filepath.Join(legacy, "tls.key") + " is a symbolic link out of the project, which lo does not read. Minting a fresh certificate."
	if strings.Count(errBuf.String(), "[warn]") != 1 || !strings.Contains(errBuf.String(), want) {
		t.Fatalf("want one [warn] %q, got:\n%s", want, errBuf.String())
	}
	if rec.Manifest == "" || importedFrom(errBuf.String(), legacy) {
		t.Fatalf("no mint, or an import:\n%s", errBuf.String())
	}
	if got, _ := fd.volumeFile(tlsVol, "tls.key"); got != rec.Key {
		t.Fatalf("volume tls.key = %q, want the fresh key", got)
	}
	if !fsutil.FileExists(filepath.Join(outside, "tls.key")) {
		t.Fatal("the removal took the file out of the project")
	}
}

// The open of a legacy file goes through os.Root on the project root: a
// directory on the path that becomes a link out of the project after lo
// followed the links of the file is not followed at the open. The hook
// moves .secrets away and puts a link to a directory out of the project at
// its path, with the same pair in it. One [warn], and a mint. No bash twin:
// bash opens the file in the directory that it entered (cd -P), so the
// change of .secrets does not reach its open.
func TestRegistriesTLSCertImportOpensNoFileThroughALaterLinkOutOfTheProject(t *testing.T) {
	d, runner, _, errBuf, p, _ := tlsDriver(t, "true")
	_, rec := stubSecretPlugin(t, runner, p.Base)
	rf, err := regFile()
	if err != nil {
		t.Fatal(err)
	}
	secrets := filepath.Join(p.Base, ".secrets")
	legacy := filepath.Join(secrets, "tls", "registries")
	outside := t.TempDir()
	crt, key := realLeaf(t, registryTLSSANs(rf)...)
	for _, dir := range []string{legacy, filepath.Join(outside, "tls", "registries")} {
		testutil.WriteFile(t, filepath.Join(dir, "tls.crt"), crt)
		testutil.WriteFile(t, filepath.Join(dir, "tls.key"), key)
	}
	swapped := false
	t.Cleanup(func() { registryTLSBeforeLegacyOpen = func(string) {} })
	registryTLSBeforeLegacyOpen = func(path string) {
		if path != filepath.Join(legacy, "tls.crt") || swapped {
			return
		}
		if err := os.Rename(secrets, secrets+".moved"); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(outside, secrets); err != nil {
			t.Fatal(err)
		}
		swapped = true
	}

	_ = d.registriesTLSCert(t.Context(), tlsDomain, errBuf)
	registryTLSBeforeLegacyOpen = func(string) {}
	if !swapped {
		t.Fatalf("the hook did not run:\n%s", errBuf.String())
	}
	want := "registry TLS: the legacy file " + filepath.Join(legacy, "tls.crt") + " is a symbolic link out of the project, which lo does not read. Minting a fresh certificate."
	if !strings.Contains(errBuf.String(), want) || importedFrom(errBuf.String(), legacy) || rec.Manifest == "" {
		t.Fatalf("want %q, no import and a mint, got:\n%s", want, errBuf.String())
	}
	for _, f := range []string{"tls.crt", "tls.key"} {
		if !fsutil.FileExists(filepath.Join(outside, "tls", "registries", f)) {
			t.Fatalf("the file %s out of the project went", f)
		}
	}
}

// lo writes no scratch dir through a symbolic link: a linked domain dir,
// or a linked clusters dir, stops the run with the error line before it
// writes anything. Bash twin: "registries_tls_cert: a link on the path to
// the domain dir stops the run".
func TestRegistriesTLSCertRefusesALinkOnTheScratchPath(t *testing.T) {
	for _, linked := range []string{"domain", "clusters"} {
		t.Run(linked, func(t *testing.T) {
			d, runner, fd, errBuf, p, _ := tlsDriver(t, "true")
			_, rec := stubSecretPlugin(t, runner, p.Base)
			link := filepath.Join(p.Clusters, tlsDomain)
			if linked == "clusters" {
				link = p.Clusters
			}
			moved := filepath.Join(t.TempDir(), "moved")
			if err := os.Rename(link, moved); err != nil {
				t.Fatal(err)
			}
			if err := os.Symlink(moved, link); err != nil {
				t.Fatal(err)
			}

			err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf)
			if err == nil {
				t.Fatalf("the run passed:\n%s", errBuf.String())
			}
			want := "error: registry TLS: lo does not make its scratch directory in " + filepath.Join(p.Clusters, tlsDomain) +
				" through the symbolic link " + link + ". Next: replace the link with a directory\n"
			if !strings.Contains(errBuf.String(), want) {
				t.Fatalf("want %q, got:\n%s", want, errBuf.String())
			}
			if rec.Manifest != "" || slices.Contains(fd.log, "docker volume create "+tlsVol) {
				t.Fatalf("the run wrote a certificate:\n%s", strings.Join(fd.log, "\n"))
			}
			if matches, _ := filepath.Glob(filepath.Join(moved, "*", registryTLSScratchPrefix+"*")); len(matches) > 0 {
				t.Fatalf("a scratch dir behind the link: %v", matches)
			}
			if matches, _ := filepath.Glob(filepath.Join(moved, registryTLSScratchPrefix+"*")); len(matches) > 0 {
				t.Fatalf("a scratch dir behind the link: %v", matches)
			}
		})
	}
}

// A scratch dir that lo cannot remove is a [warn] that names it: it can
// hold a private key. The fake docker takes the write permission of the
// domain dir at the volume create of the mint. Bash twin:
// "registries_tls_cert: a scratch dir that lo cannot remove is a warning".
func TestRegistriesTLSCertWarnsAboutAScratchDirThatStays(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root removes the scratch dir without the write permission")
	}
	d, runner, fd, errBuf, p, _ := tlsDriver(t, "true")
	stubSecretPlugin(t, runner, p.Base)
	domainDir := filepath.Join(p.Clusters, tlsDomain)
	t.Cleanup(func() { _ = os.Chmod(domainDir, 0o755) })
	fd.wrap = func(c execx.Cmd) (bool, error) {
		if strings.Join(c.Args, " ") == "volume create "+tlsVol {
			if err := os.Chmod(domainDir, 0o555); err != nil {
				t.Fatal(err)
			}
		}
		return false, nil
	}

	_ = d.registriesTLSCert(t.Context(), tlsDomain, errBuf)
	left := scratchDirs(t, p)
	if len(left) != 1 {
		t.Fatalf("want the one scratch dir that stays, got %v:\n%s", left, errBuf.String())
	}
	want := "registry TLS: lo cannot remove the scratch directory " + filepath.Join(domainDir, left[0]) + ", which can hold a private key. Next: remove it by hand"
	if !strings.Contains(errBuf.String(), want) {
		t.Fatalf("want %q, got:\n%s", want, errBuf.String())
	}
}

// A .. in a link text that comes after a link goes up from the target of
// that link, as the kernel resolves the path: lo does not clean a path
// across a link. Here tls.key -> sub/../key.pem, and sub is a link to a
// directory elsewhere in the project. The kernel reads the key next to the
// target of sub; a lexical clean would read the decoy in the legacy
// directory, which is not the key of the certificate. Bash twin:
// "registries_tls_cert: a .. after a link in a legacy link text resolves
// as the kernel does".
func TestRegistriesTLSCertResolvesADotDotAfterALinkAsTheKernelDoes(t *testing.T) {
	d, runner, fd, errBuf, p, _ := tlsDriver(t, "true")
	_, rec := stubSecretPlugin(t, runner, p.Base)
	rf, err := regFile()
	if err != nil {
		t.Fatal(err)
	}
	legacy := filepath.Join(p.Base, ".secrets", "tls", "registries")
	other := filepath.Join(p.Base, ".secrets", "other")
	crt, key := realLeaf(t, registryTLSSANs(rf)...)
	_, decoy := realLeaf(t, registryTLSSANs(rf)...)
	testutil.WriteFile(t, filepath.Join(legacy, "tls.crt"), crt)
	testutil.WriteFile(t, filepath.Join(legacy, ".sans"), strings.Join(registryTLSSANs(rf), "\n")+"\n")
	testutil.WriteFile(t, filepath.Join(legacy, "key.pem"), decoy)
	testutil.WriteFile(t, filepath.Join(other, "key.pem"), key)
	if err := os.MkdirAll(filepath.Join(other, "deep"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("../../other/deep", filepath.Join(legacy, "sub")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("sub/../key.pem", filepath.Join(legacy, "tls.key")); err != nil {
		t.Fatal(err)
	}

	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatalf("registriesTLSCert: %v\n%s", err, errBuf.String())
	}
	if rec.Manifest != "" || !importedFrom(errBuf.String(), legacy) {
		t.Fatalf("the pair was not imported (lo read another file than the kernel):\n%s", errBuf.String())
	}
	if got, _ := fd.volumeFile(tlsVol, "tls.key"); got != key {
		t.Fatalf("volume tls.key = %q, want the key next to the target of sub", got)
	}
}

// registryTLSInRoot resolves one element at a time: a .. after a link goes
// up from the target of the link, an absolute link text in the project
// maps to the project root, and a path out of the project or a loop is an
// error.
func TestRegistryTLSInRootResolvesOneElementAtATime(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	for _, f := range []string{"f", "x/f", "x/y/f", "z/f"} {
		testutil.WriteFile(t, filepath.Join(dir, f), f)
	}
	for link, target := range map[string]string{
		"x/y/l":   "../../z",
		"x/up":    "y/l/../f",
		"abs":     filepath.Join(dir, "z", "f"),
		"x/abs":   filepath.Join(dir, "z", "f"),
		"x/root":  dir,
		"x/root2": dir + "/",
		"xslash":  "x/",
		"fslash":  "f/",
		"fdot":    "f/.",
		"fup":     "f/../x/f",
		"near":    dir + "-evil/f",
		"out":     "/",
		"loop":    "loop",
	} {
		if err := os.Symlink(target, filepath.Join(dir, link)); err != nil {
			t.Fatal(err)
		}
	}
	base, err := os.OpenRoot(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer base.Close()
	for rel, want := range map[string]string{
		"x/./f":      "x/f",
		"x/y/../f":   "x/f",
		"x/y/l/../f": "f", // a lexical clean gives x/y/f
		"x/up":       "f", // the same, in a link text
		"x/y/l/f":    "z/f",
		"abs":        "z/f",
		"x/abs":      "z/f", // the text starts at the project root, not at x
		"x/root/z/f": "z/f", // a text that is the project root itself
		"x/root2/f":  "f",
		"xslash/f":   "x/f", // a slash after a directory
		"x/y/":       "x/y",
	} {
		if got, err := registryTLSInRoot(base, []string{dir}, rel); err != nil || got != filepath.FromSlash(want) {
			t.Errorf("registryTLSInRoot(%s) = %q, %v; want %q", rel, got, err, want)
		}
	}
	for _, rel := range []string{"near", "out", "x/../../f"} {
		if got, err := registryTLSInRoot(base, []string{dir}, rel); !errors.Is(err, errRegistryTLSEscapes) {
			t.Errorf("registryTLSInRoot(%s) = %q, %v; want the escape error", rel, got, err)
		}
	}
	if got, err := registryTLSInRoot(base, []string{dir}, "loop"); !errors.Is(err, unix.ELOOP) {
		t.Errorf("registryTLSInRoot(loop) = %q, %v; want ELOOP", got, err)
	}
	// A slash, a . or a .. after a file: the file must be a directory, as in
	// the kernel.
	for _, rel := range []string{"f/", "x/f/.", "x/f/../f", "fslash", "fdot", "fup"} {
		if got, err := registryTLSInRoot(base, []string{dir}, rel); !errors.Is(err, unix.ENOTDIR) {
			t.Errorf("registryTLSInRoot(%s) = %q, %v; want ENOTDIR", rel, got, err)
		}
	}
}

// A legacy file whose link text goes through a link to the project root
// itself (an absolute text that is the project root) is in the project:
// lo imports it, as bash does (realpath -e).
func TestRegistriesTLSCertImportsThroughALinkToTheProjectRoot(t *testing.T) {
	d, runner, fd, errBuf, p, _ := tlsDriver(t, "true")
	_, rec := stubSecretPlugin(t, runner, p.Base)
	rf, err := regFile()
	if err != nil {
		t.Fatal(err)
	}
	legacy := filepath.Join(p.Base, ".secrets", "tls", "registries")
	crt, key := realLeaf(t, registryTLSSANs(rf)...)
	testutil.WriteFile(t, filepath.Join(p.Base, "certs", "tls.crt"), crt)
	testutil.WriteFile(t, filepath.Join(p.Base, "certs", "tls.key"), key)
	if err := os.MkdirAll(legacy, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Clean(p.Base), filepath.Join(legacy, "proj")); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"tls.crt", "tls.key"} {
		if err := os.Symlink("proj/certs/"+name, filepath.Join(legacy, name)); err != nil {
			t.Fatal(err)
		}
	}
	testutil.WriteFile(t, filepath.Join(legacy, ".sans"), strings.Join(registryTLSSANs(rf), "\n")+"\n")
	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatalf("registriesTLSCert: %v\n%s", err, errBuf.String())
	}
	if !importedFrom(errBuf.String(), legacy) || rec.Manifest != "" {
		t.Fatalf("want the import and no mint, got:\n%s", errBuf.String())
	}
	if got, _ := fd.volumeFile(tlsVol, "tls.key"); got != key {
		t.Fatalf("volume tls.key = %q, want the legacy key", got)
	}
}

// A legacy file with a byte that PEM text does not hold is not imported:
// the key check drops 0x01 bytes for the read of the volume, and the
// import stores the bytes that it checks. One [warn], and a mint. Bash
// twin: "registries_tls_cert: a legacy file with a byte outside PEM text is
// not imported".
func TestRegistriesTLSCertDoesNotImportAByteOutsidePEMText(t *testing.T) {
	for name, change := range map[string]func(crt, key string) (string, string){
		"0x01 in a key line":   func(crt, key string) (string, string) { return crt, strings.Replace(key, "\n", "\x01\n", 2) },
		"0x01 after key END":   func(crt, key string) (string, string) { return crt, key + "\x01" },
		"0x01 in the cert end": func(crt, key string) (string, string) { return crt + "\x01", key },
	} {
		t.Run(name, func(t *testing.T) {
			d, runner, fd, errBuf, p, _ := tlsDriver(t, "true")
			_, rec := stubSecretPlugin(t, runner, p.Base)
			rf, err := regFile()
			if err != nil {
				t.Fatal(err)
			}
			legacy := filepath.Join(p.Base, ".secrets", "tls", "registries")
			crt, key := change(realLeaf(t, registryTLSSANs(rf)...))
			testutil.WriteFile(t, filepath.Join(legacy, "tls.crt"), crt)
			testutil.WriteFile(t, filepath.Join(legacy, "tls.key"), key)

			if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
				t.Fatalf("registriesTLSCert: %v\n%s", err, errBuf.String())
			}
			want := "registry TLS: the legacy directory " + legacy + " holds no valid pair for the registry hosts. Minting a fresh certificate."
			if !strings.Contains(errBuf.String(), want) || importedFrom(errBuf.String(), legacy) || rec.Manifest == "" {
				t.Fatalf("want no import and a mint, got:\n%s", errBuf.String())
			}
			if got, _ := fd.volumeFile(tlsVol, "tls.key"); got != rec.Key {
				t.Fatalf("volume tls.key = %q, want the fresh key", got)
			}
		})
	}
}

// registryTLSPEMText takes the bytes of PEM text only.
func TestRegistryTLSPEMText(t *testing.T) {
	crt, key := realLeaf(t, "lok8s.local")
	for _, ok := range []string{crt, key, "", "-----BEGIN X-----\nAB+/=\n"} {
		if !registryTLSPEMText([]byte(ok)) {
			t.Errorf("refused %q", ok)
		}
	}
	for _, bad := range []string{key + "\x01", "AB\r\n", "A\x00B", "A\tB", "A_B", "A.B", "A\u00e9B"} {
		if registryTLSPEMText([]byte(bad)) {
			t.Errorf("took %q", bad)
		}
	}
}

// lo takes the key types that Go's tls.X509KeyPair loads, without P-224:
// RSA, ECDSA on P-256, P-384 or P-521, and Ed25519. A legacy pair with a
// P-224 key is no pair: one [warn], and a mint. Ed25519 and P-384 pairs are
// imported. Bash twin: "registries_tls_cert: the import takes the key types
// that Go loads".
func TestRegistriesTLSCertImportsTheKeyTypesThatGoLoads(t *testing.T) {
	for kind, imported := range map[string]bool{"ed25519": true, "p384": true, "p224": false} {
		t.Run(kind, func(t *testing.T) {
			d, runner, fd, errBuf, p, _ := tlsDriver(t, "true")
			_, rec := stubSecretPlugin(t, runner, p.Base)
			rf, err := regFile()
			if err != nil {
				t.Fatal(err)
			}
			legacy := filepath.Join(p.Base, ".secrets", "tls", "registries")
			crt, key := realLeafOf(t, kind, registryTLSSANs(rf)...)
			testutil.WriteFile(t, filepath.Join(legacy, "tls.crt"), crt)
			testutil.WriteFile(t, filepath.Join(legacy, "tls.key"), key)
			testutil.WriteFile(t, filepath.Join(legacy, ".sans"), strings.Join(registryTLSSANs(rf), "\n")+"\n")

			if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
				t.Fatalf("registriesTLSCert: %v\n%s", err, errBuf.String())
			}
			if importedFrom(errBuf.String(), legacy) != imported || (rec.Manifest == "") != imported {
				t.Fatalf("want imported=%v, got:\n%s", imported, errBuf.String())
			}
			want := key
			if !imported {
				want = rec.Key
			}
			if got, _ := fd.volumeFile(tlsVol, "tls.key"); got != want {
				t.Fatalf("volume tls.key = %q, want %q", got, want)
			}
		})
	}
}

// A legacy key in another form than the one that lo reads is no pair, in
// both trees: one [warn], and a mint. Bash twin: "registries_tls_cert: a
// legacy key in another form than the one that lo reads is not imported".
func TestRegistriesTLSCertDoesNotImportAKeyInAnotherForm(t *testing.T) {
	for name, form := range map[string]func(key string) string{
		"CRLF line ends":           func(key string) string { return strings.ReplaceAll(key, "\n", "\r\n") },
		"a blank line after END":   func(key string) string { return key + "\n" },
		"text after END":           func(key string) string { return key + "# the dev key\n" },
		"EC PARAMETERS before key": func(key string) string { return ecParameters + key },
	} {
		t.Run(name, func(t *testing.T) {
			d, runner, _, errBuf, p, _ := tlsDriver(t, "true")
			_, rec := stubSecretPlugin(t, runner, p.Base)
			rf, err := regFile()
			if err != nil {
				t.Fatal(err)
			}
			legacy := filepath.Join(p.Base, ".secrets", "tls", "registries")
			crt, key := realLeaf(t, registryTLSSANs(rf)...)
			if !registryTLSPair([]byte(crt), []byte(key)) {
				t.Fatal("the pair of realLeaf is no pair")
			}
			testutil.WriteFile(t, filepath.Join(legacy, "tls.crt"), crt)
			testutil.WriteFile(t, filepath.Join(legacy, "tls.key"), form(key))

			if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
				t.Fatalf("registriesTLSCert: %v\n%s", err, errBuf.String())
			}
			want := "registry TLS: the legacy directory " + legacy + " holds no valid pair for the registry hosts. Minting a fresh certificate."
			if !strings.Contains(errBuf.String(), want) || importedFrom(errBuf.String(), legacy) || rec.Manifest == "" {
				t.Fatalf("want no import and a mint, got:\n%s", errBuf.String())
			}
		})
	}
}

// ecParameters is the EC PARAMETERS block of P-256, as openssl ecparam
// writes it before a key.
const ecParameters = "-----BEGIN EC PARAMETERS-----\nBggqhkjOPQMBBw==\n-----END EC PARAMETERS-----\n"

// TestRegistryTLSKeyForm: the one key form that both trees read
// (registryTLSKeyForm; bash: the awk of lo::registry_tls_pair).
func TestRegistryTLSKeyForm(t *testing.T) {
	block := func(label, body string) string {
		return "-----BEGIN " + label + "-----\n" + body + "\n-----END " + label + "-----\n"
	}
	key := block("PRIVATE KEY", "QUJD\nREVG")
	for _, c := range []struct {
		name, key string
		ok        bool
	}{
		{"PRIVATE KEY", key, true},
		{"EC PRIVATE KEY", block("EC PRIVATE KEY", "QUJD"), true},
		{"RSA PRIVATE KEY", block("RSA PRIVATE KEY", "QUJD"), true},
		{"no line break after END", strings.TrimSuffix(key, "\n"), true},
		{"0x01 bytes", "\x01" + key + "\x01", true},
		{"DSA PRIVATE KEY", block("DSA PRIVATE KEY", "QUJD"), false},
		{"ENCRYPTED PRIVATE KEY", block("ENCRYPTED PRIVATE KEY", "QUJD"), false},
		{"no body", "-----BEGIN PRIVATE KEY-----\n-----END PRIVATE KEY-----\n", false},
		{"another END label", "-----BEGIN PRIVATE KEY-----\nQUJD\n-----END EC PRIVATE KEY-----\n", false},
		{"Proc-Type header", block("EC PRIVATE KEY", "Proc-Type: 4,ENCRYPTED\nDEK-Info: AES-256-CBC,00\n\nQUJD"), false},
		{"Proc-Type with two spaces", block("EC PRIVATE KEY", "Proc-Type:  4,ENCRYPTED\nQUJD"), false},
		{"CRLF", strings.ReplaceAll(key, "\n", "\r\n"), false},
		{"a blank line in the body", block("PRIVATE KEY", "QUJD\n\nREVG"), false},
		{"a blank line after END", key + "\n", false},
		{"text after END", key + "x\n", false},
		{"a block before the key", ecParameters + key, false},
		{"a space in a body line", block("PRIVATE KEY", "QU JD"), false},
		{"empty", "", false},
	} {
		got := registryTLSKeyForm([]byte(c.key))
		if (got != nil) != c.ok {
			t.Errorf("%s: form ok = %v, want %v", c.name, got != nil, c.ok)
		}
		if got != nil && bytes.Contains(got, []byte{1}) {
			t.Errorf("%s: the copy keeps a 0x01 byte", c.name)
		}
	}
}

// A legacy file that lo cannot remove fails the mint loudly. tls.key goes
// first, so a tls.key that is a directory keeps tls.crt in place. The
// directory is empty: os.Remove would remove it, rm -f in bash does not.
// The next run finds a valid leaf in the volume and removes the rest
// without a mint.
func TestRegistriesTLSCertFailsWhenALegacyFileStays(t *testing.T) {
	d, runner, _, errBuf, p, _ := tlsDriver(t, "true")
	_, rec := stubSecretPlugin(t, runner, p.Base)
	legacy := filepath.Join(p.Base, ".secrets", "tls", "registries")
	testutil.WriteFile(t, filepath.Join(legacy, "tls.crt"), fakePEM("CERTIFICATE", "LEGACYCRT"))
	if err := os.MkdirAll(filepath.Join(legacy, "tls.key"), 0o755); err != nil {
		t.Fatal(err)
	}

	err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf)
	if err == nil {
		t.Fatalf("the mint passed with a legacy tls.key that stays:\n%s", errBuf.String())
	}
	if rec.Manifest == "" {
		t.Fatal("no mint before the removal")
	}
	want := "error: registry TLS: lo cannot remove the legacy file " + filepath.Join(legacy, "tls.key") + ". Next: remove it by hand\n"
	if !strings.Contains(errBuf.String(), want) {
		t.Fatalf("want %q, got:\n%s", want, errBuf.String())
	}
	if !fsutil.FileExists(filepath.Join(legacy, "tls.crt")) {
		t.Fatal("tls.crt went before tls.key")
	}

	if err := os.Remove(filepath.Join(legacy, "tls.key")); err != nil {
		t.Fatal(err)
	}
	rec.Manifest = ""
	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatalf("the next run: %v\n%s", err, errBuf.String())
	}
	if rec.Manifest != "" {
		t.Fatal("the next run minted, although the volume holds a valid leaf")
	}
	if _, err := os.Lstat(filepath.Join(legacy, "tls.crt")); err == nil {
		t.Fatal("the next run left the legacy tls.crt")
	}
}

// The volume check reads the names of the certificate itself, not only the
// .sans file: a certificate that names another host, a name of another
// kind, or not every host is minted again, although its .sans matches.
// Bash twin: "registries_tls_cert: a certificate in the volume that does
// not name exactly the SAN set is minted again, although its .sans
// matches".
func TestRegistriesTLSCertRemintsACertificateThatNamesOtherHosts(t *testing.T) {
	for name, names := range map[string]func(sans []string) []string{
		"upstream domain": func(sans []string) []string { return append(sans, "docker.io") },
		"URI":             func(sans []string) []string { return append(sans, "URI:spiffe://registry.lok8s.local") },
		"otherName":       func(sans []string) []string { return append(sans, "otherName:registry") },
		"fewer":           func(sans []string) []string { return sans[1:] },
	} {
		t.Run(name, func(t *testing.T) {
			d, runner, fd, errBuf, p, _ := tlsDriver(t, "true")
			_, rec := stubSecretPlugin(t, runner, p.Base)
			rf, err := regFile() // the registry config of tlsDriver
			if err != nil {
				t.Fatal(err)
			}
			if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
				t.Fatal(err)
			}
			crt, key := realLeaf(t, names(registryTLSSANs(rf))...)
			os.WriteFile(filepath.Join(fd.volumePath(tlsVol), "tls.crt"), []byte(crt), 0o644)
			os.WriteFile(filepath.Join(fd.volumePath(tlsVol), "tls.key"), []byte(key), 0o644)
			rec.Manifest = ""
			errBuf.Reset()

			if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
				t.Fatalf("registriesTLSCert: %v\n%s", err, errBuf.String())
			}
			want := "registry TLS: the certificate in volume " + tlsVol + " does not name exactly the registry hosts. Minting a fresh certificate."
			if !strings.Contains(errBuf.String(), want) {
				t.Fatalf("want %q, got:\n%s", want, errBuf.String())
			}
			if rec.Manifest == "" {
				t.Fatal("no mint")
			}
			if got, _ := fd.volumeFile(tlsVol, "tls.crt"); got != rec.Crt {
				t.Fatalf("volume tls.crt = %q, want the fresh mint", got)
			}
		})
	}
}

// The import checks the legacy pair as the volume check does. A pair whose
// certificate also names the upstream domain of a mirror (an earlier
// release), or whose key is another, is not imported: the run mints, and
// the legacy files go. Bash twin: "registries_tls_cert: a legacy pair that
// names an upstream domain, or whose key is another, is not imported and
// goes".
func TestRegistriesTLSCertDoesNotImportAnInvalidLegacyPair(t *testing.T) {
	for name, pair := range map[string]func(t *testing.T, sans []string) (string, string){
		"upstream domain": func(t *testing.T, sans []string) (string, string) {
			return realLeaf(t, append(slices.Clone(sans), "docker.io")...)
		},
		"another key": func(t *testing.T, sans []string) (string, string) {
			crt, _ := realLeaf(t, sans...)
			_, key := realLeaf(t, sans...)
			return crt, key
		},
	} {
		t.Run(name, func(t *testing.T) {
			d, runner, _, errBuf, p, _ := tlsDriver(t, "true")
			_, rec := stubSecretPlugin(t, runner, p.Base)
			rf, err := regFile() // the registry config of tlsDriver
			if err != nil {
				t.Fatal(err)
			}
			sans := registryTLSSANs(rf)
			legacy := filepath.Join(p.Base, ".secrets", "tls", "registries")
			crt, key := pair(t, sans)
			testutil.WriteFile(t, filepath.Join(legacy, "tls.crt"), crt)
			testutil.WriteFile(t, filepath.Join(legacy, "tls.key"), key)
			testutil.WriteFile(t, filepath.Join(legacy, ".sans"), strings.Join(sans, "\n")+"\n")

			if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
				t.Fatalf("registriesTLSCert: %v\n%s", err, errBuf.String())
			}
			want := "registry TLS: the legacy directory " + legacy + " holds no valid pair for the registry hosts. Minting a fresh certificate."
			if !strings.Contains(errBuf.String(), want) {
				t.Fatalf("want %q, got:\n%s", want, errBuf.String())
			}
			if rec.Manifest == "" {
				t.Fatal("no mint")
			}
			if importedFrom(errBuf.String(), legacy) {
				t.Fatalf("the invalid legacy pair was imported:\n%s", errBuf.String())
			}
			for _, name := range []string{"tls.key", "tls.crt"} {
				if _, err := os.Lstat(filepath.Join(legacy, name)); err == nil {
					t.Fatalf("the legacy %s is still there after the mint", name)
				}
			}
		})
	}
}

// A store that stops after tls.crt leaves the old key next to the new
// certificate. The volume check requires the key of the certificate, so the
// next run mints again, also when the names and the .sans match. Bash
// twin: "registries_tls_cert: a store that stopped after tls.crt is minted
// again on the next run".
func TestRegistriesTLSCertRemintsAfterAStoreThatStoppedHalfway(t *testing.T) {
	d, runner, fd, errBuf, p, _ := tlsDriver(t, "true")
	_, rec := stubSecretPlugin(t, runner, p.Base)
	rf, err := regFile()
	if err != nil {
		t.Fatal(err)
	}
	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatal(err)
	}
	_, oldKey := realLeaf(t, append(registryTLSSANs(rf), "docker.io")...)
	oddCrt, _ := realLeaf(t, append(registryTLSSANs(rf), "docker.io")...)
	os.WriteFile(filepath.Join(fd.volumePath(tlsVol), "tls.crt"), []byte(oddCrt), 0o644) // the names do not match: the next run mints
	os.WriteFile(filepath.Join(fd.volumePath(tlsVol), "tls.key"), []byte(oldKey), 0o644)
	fd.failCpEntry = "tls.key"
	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err == nil {
		t.Fatalf("the run passed with a store that stopped halfway:\n%s", errBuf.String())
	}
	if !strings.Contains(errBuf.String(), "error: docker cp into volume "+tlsVol+" failed: Error response from daemon: no space left on device") {
		t.Fatalf("no store error:\n%s", errBuf.String())
	}
	if got, _ := fd.volumeFile(tlsVol, "tls.crt"); got != rec.Crt {
		t.Fatalf("volume tls.crt = %q, want the new certificate", got)
	}
	if got, _ := fd.volumeFile(tlsVol, "tls.key"); got != oldKey {
		t.Fatalf("volume tls.key = %q, want the old key", got)
	}
	if got, _ := fd.volumeFile(tlsVol, ".sans"); strings.TrimRight(got, "\n") != strings.Join(registryTLSSANs(rf), "\n") {
		t.Fatalf("volume .sans = %q", got)
	}

	fd.failCpEntry = ""
	rec.Manifest = ""
	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatalf("the next run: %v\n%s", err, errBuf.String())
	}
	if rec.Manifest == "" {
		t.Fatal("the next run kept a certificate without its key")
	}
	if got, _ := fd.volumeFile(tlsVol, "tls.key"); got != rec.Key {
		t.Fatalf("volume tls.key = %q, want the fresh key", got)
	}
}

// Only a missing entry counts as "not there". A directory on the legacy
// path that lo cannot search fails the run, and the files stay. Bash twin:
// "registries_tls_cert: a legacy directory that lo cannot search fails,
// and its files stay".
func TestRegistriesTLSCertFailsOnALegacyDirectoryThatLoCannotSearch(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root searches a dir without the search permission")
	}
	d, runner, _, errBuf, p, _ := tlsDriver(t, "true")
	stubSecretPlugin(t, runner, p.Base)
	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil { // a valid leaf in the volume
		t.Fatal(err)
	}
	legacy := filepath.Join(p.Base, ".secrets", "tls", "registries")
	testutil.WriteFile(t, filepath.Join(legacy, "tls.crt"), fakePEM("CERTIFICATE", "LEGACYCRT"))
	testutil.WriteFile(t, filepath.Join(legacy, "tls.key"), fakePEM("PRIVATE KEY", "LEGACYKEY"))
	for _, dir := range []string{legacy, filepath.Dir(legacy)} {
		if err := os.Chmod(dir, 0o600); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { os.Chmod(dir, 0o700) })
		errBuf.Reset()
		err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf)
		if err := os.Chmod(dir, 0o700); err != nil {
			t.Fatal(err)
		}
		if err == nil {
			t.Fatalf("%s: the run passed:\n%s", dir, errBuf.String())
		}
		want := "error: registry TLS: lo cannot read the legacy directory " + dir + ". Next: fix its permissions, or remove it by hand\n"
		if !strings.Contains(errBuf.String(), want) {
			t.Fatalf("want %q, got:\n%s", want, errBuf.String())
		}
		for _, name := range []string{"tls.key", "tls.crt"} {
			if !fsutil.FileExists(filepath.Join(legacy, name)) {
				t.Fatalf("%s: the legacy %s went", dir, name)
			}
		}
	}
}

// lo removes no legacy file through a link on the path below the project:
// the link could lead out of it. A link that leads to nothing fails too,
// and a link to a directory without the pair passes. Bash twin:
// "registries_tls_cert: lo removes no legacy file through a linked
// directory on the path".
func TestRegistriesTLSCertRefusesALinkOnTheLegacyPath(t *testing.T) {
	d, runner, _, errBuf, p, _ := tlsDriver(t, "true")
	stubSecretPlugin(t, runner, p.Base)
	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil { // a valid leaf in the volume
		t.Fatal(err)
	}
	outside := filepath.Join(t.TempDir(), "outside")
	secrets := filepath.Join(p.Base, ".secrets")
	testutil.WriteFile(t, filepath.Join(outside, "tls", "registries", "tls.crt"), fakePEM("CERTIFICATE", "LEGACYCRT"))
	testutil.WriteFile(t, filepath.Join(outside, "tls", "registries", "tls.key"), fakePEM("PRIVATE KEY", "LEGACYKEY"))
	if err := os.MkdirAll(filepath.Join(outside, "empty"), 0o755); err != nil {
		t.Fatal(err)
	}
	run := func(link, target string) error {
		t.Helper()
		if err := os.RemoveAll(secrets); err != nil {
			t.Fatal(err)
		}
		if link != secrets {
			if err := os.MkdirAll(secrets, 0o755); err != nil {
				t.Fatal(err)
			}
		}
		if err := os.Symlink(target, link); err != nil {
			t.Fatal(err)
		}
		errBuf.Reset()
		return d.registriesTLSCert(t.Context(), tlsDomain, errBuf)
	}

	for link, target := range map[string]string{secrets: outside, filepath.Join(secrets, "tls"): filepath.Join(outside, "tls")} {
		if err := run(link, target); err == nil {
			t.Fatalf("%s: the run passed:\n%s", link, errBuf.String())
		}
		want := "error: registry TLS: lo does not remove the legacy file " + filepath.Join(secrets, "tls", "registries", "tls.key") +
			" through the symbolic link " + link + ". Next: remove the file by hand\n"
		if !strings.Contains(errBuf.String(), want) {
			t.Fatalf("want %q, got:\n%s", want, errBuf.String())
		}
		for _, name := range []string{"tls.key", "tls.crt"} {
			if !fsutil.FileExists(filepath.Join(outside, "tls", "registries", name)) {
				t.Fatalf("%s: the file %s outside the project went", link, name)
			}
		}
	}

	link := filepath.Join(secrets, "tls")
	if err := run(link, filepath.Join(p.Base, "missing")); err == nil {
		t.Fatalf("a link that leads to nothing passed:\n%s", errBuf.String())
	}
	want := "error: registry TLS: the symbolic link " + link + " leads to no directory that lo can read. Next: fix the link, or remove it\n"
	if !strings.Contains(errBuf.String(), want) {
		t.Fatalf("want %q, got:\n%s", want, errBuf.String())
	}
	if err := run(link, filepath.Join(outside, "empty")); err != nil {
		t.Fatalf("a link to a directory without the pair: %v\n%s", err, errBuf.String())
	}
}

// spliceECKey returns an EC key (PEM, SEC1) with the private half of the
// PKCS#8 key priv and the public half of the PKCS#8 key pub: the last 65
// bytes of the SEC1 form are the public point of a P-256 key. The bash twin
// is _spliced_key of registry_tls_test.bats.
func spliceECKey(t *testing.T, priv, pub string) string {
	t.Helper()
	sec1 := func(p string) []byte {
		block, _ := pem.Decode([]byte(p))
		if block == nil {
			t.Fatal("no PEM block")
		}
		k, err := x509.ParsePKCS8PrivateKey(block.Bytes)
		if err != nil {
			t.Fatal(err)
		}
		der, err := x509.MarshalECPrivateKey(k.(*ecdsa.PrivateKey))
		if err != nil {
			t.Fatal(err)
		}
		return der
	}
	a, b := sec1(priv), sec1(pub)
	der := append(slices.Clone(a[:len(a)-65]), b[len(b)-65:]...)
	return string(pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: der}))
}

// A key whose public half is the one of the certificate but whose private
// half is another key is no pair: crypto/x509 makes the public half from
// the private half. In the legacy directory (no import) and in the volume
// (a fresh mint). Bash twin: "registries_tls_cert: an encrypted key, or a
// key with the public half of the certificate only, is no pair" (bash also
// refuses an encrypted key there; crypto/x509 reads none).
func TestRegistriesTLSCertRefusesAKeyWithThePublicHalfOfTheCertificate(t *testing.T) {
	d, runner, fd, errBuf, p, _ := tlsDriver(t, "true")
	_, rec := stubSecretPlugin(t, runner, p.Base)
	rf, err := regFile() // the registry config of tlsDriver
	if err != nil {
		t.Fatal(err)
	}
	sans := registryTLSSANs(rf)
	_, keyA := realLeaf(t, sans...)
	crtB, keyB := realLeaf(t, sans...)
	halves := spliceECKey(t, keyA, keyB)
	legacy := filepath.Join(p.Base, ".secrets", "tls", "registries")
	testutil.WriteFile(t, filepath.Join(legacy, "tls.crt"), crtB)
	testutil.WriteFile(t, filepath.Join(legacy, "tls.key"), halves)
	testutil.WriteFile(t, filepath.Join(legacy, ".sans"), strings.Join(sans, "\n")+"\n")

	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatalf("registriesTLSCert: %v\n%s", err, errBuf.String())
	}
	want := "registry TLS: the legacy directory " + legacy + " holds no valid pair for the registry hosts. Minting a fresh certificate."
	if !strings.Contains(errBuf.String(), want) || rec.Manifest == "" {
		t.Fatalf("the legacy pair was not refused, or no mint:\n%s", errBuf.String())
	}
	if _, err := os.Lstat(filepath.Join(legacy, "tls.key")); err == nil {
		t.Fatal("the legacy tls.key is still there after the mint")
	}

	os.WriteFile(filepath.Join(fd.volumePath(tlsVol), "tls.crt"), []byte(crtB), 0o644)
	os.WriteFile(filepath.Join(fd.volumePath(tlsVol), "tls.key"), []byte(halves), 0o644)
	rec.Manifest = ""
	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatalf("registriesTLSCert: %v\n%s", err, errBuf.String())
	}
	if rec.Manifest == "" {
		t.Fatal("the pair in the volume was kept")
	}
	if got, _ := fd.volumeFile(tlsVol, "tls.key"); got != rec.Key {
		t.Fatalf("volume tls.key = %q, want the fresh key", got)
	}
}

// The removal opens the directory that the walk checked through os.Root on
// the project, and removes nothing when the path leads elsewhere since the
// walk. The hook changes the path after the walk, in four ways:
//   - .secrets/tls becomes a link to a directory out of the project
//     (os.Root refuses the path);
//   - .secrets/tls becomes a link with a relative path to a directory inside
//     the project (os.Root follows it, and os.SameFile refuses it; os.Root
//     takes an absolute link as one that leaves the root);
//   - .secrets/tls moves out of the project, and a link to it takes its
//     place (the same directory: os.Root refuses the path);
//   - another directory takes the place of the legacy directory, at the
//     same path (os.SameFile refuses it).
//
// Bash twins: "registries_tls_cert: a link that takes the place of a
// directory on the legacy path during the removal stops it" (the three
// cases with a link) and "registries_tls_cert: another directory in the
// place of the legacy directory during the removal stops it".
func TestRegistriesTLSCertStopsWhenTheLegacyPathChangesDuringTheRemoval(t *testing.T) {
	d, runner, _, errBuf, p, _ := tlsDriver(t, "true")
	stubSecretPlugin(t, runner, p.Base)
	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil { // a valid leaf in the volume
		t.Fatal(err)
	}
	tlsDir := filepath.Join(p.Base, ".secrets", "tls")
	legacy := filepath.Join(tlsDir, "registries")
	outside := filepath.Join(t.TempDir(), "tls")
	inside := filepath.Join(p.Base, "inside", "tls")
	away := filepath.Join(t.TempDir(), "tls")
	writePair := func(dir string) {
		testutil.WriteFile(t, filepath.Join(dir, "tls.crt"), fakePEM("CERTIFICATE", "LEGACYCRT"))
		testutil.WriteFile(t, filepath.Join(dir, "tls.key"), fakePEM("PRIVATE KEY", "LEGACYKEY"))
	}
	hasPair := func(dir string) bool {
		return fsutil.FileExists(filepath.Join(dir, "tls.key")) && fsutil.FileExists(filepath.Join(dir, "tls.crt"))
	}
	for _, dir := range []string{legacy, filepath.Join(outside, "registries"), filepath.Join(inside, "registries")} {
		writePair(dir)
	}
	// moveAndLink moves .secrets/tls to dest and puts a link to target in
	// its place; unlink undoes it.
	moveAndLink := func(dest, target string) func() error {
		return func() error {
			if err := os.Rename(tlsDir, dest); err != nil {
				return err
			}
			return os.Symlink(target, tlsDir)
		}
	}
	unlink := func(dest string) func() error {
		return func() error {
			if err := os.Remove(tlsDir); err != nil {
				return err
			}
			return os.Rename(dest, tlsDir)
		}
	}
	cases := []struct {
		name          string
		swap, restore func() error
		kept          string // a directory whose pair stays, read before the restore
	}{
		{"a link out of the project", moveAndLink(tlsDir+".moved", outside), unlink(tlsDir + ".moved"), filepath.Join(outside, "registries")},
		{"a relative link inside the project", moveAndLink(tlsDir+".moved", filepath.Join("..", "inside", "tls")), unlink(tlsDir + ".moved"), filepath.Join(inside, "registries")},
		{"the same directory, moved out of the project", moveAndLink(away, away), unlink(away), filepath.Join(away, "registries")},
		{"another directory at the same path", func() error {
			if err := os.Rename(legacy, legacy+".moved"); err != nil {
				return err
			}
			writePair(legacy)
			return nil
		}, func() error {
			if err := os.RemoveAll(legacy); err != nil {
				return err
			}
			return os.Rename(legacy+".moved", legacy)
		}, legacy},
	}
	t.Cleanup(func() { registryTLSBeforeOpenLegacy = func() {} })

	for _, c := range cases {
		swapped := false
		registryTLSBeforeOpenLegacy = func() {
			if err := c.swap(); err != nil {
				t.Fatalf("%s: %v", c.name, err)
			}
			swapped = true
		}
		errBuf.Reset()
		err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf)
		registryTLSBeforeOpenLegacy = func() {}
		if !swapped {
			t.Fatalf("%s: the hook did not run:\n%s", c.name, errBuf.String())
		}
		kept := hasPair(c.kept)
		if rerr := c.restore(); rerr != nil {
			t.Fatal(rerr)
		}
		if err == nil {
			t.Fatalf("%s: the run passed:\n%s", c.name, errBuf.String())
		}
		want := "error: registry TLS: lo cannot remove the legacy file " + filepath.Join(legacy, "tls.key") + ". Next: remove it by hand\n"
		if !strings.Contains(errBuf.String(), want) {
			t.Fatalf("%s: want %q, got:\n%s", c.name, want, errBuf.String())
		}
		if !kept {
			t.Fatalf("%s: a file of %s went", c.name, c.kept)
		}
		if !hasPair(legacy) {
			t.Fatalf("%s: a file of %s went", c.name, legacy)
		}
	}

	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatalf("no change during the run: %v\n%s", err, errBuf.String())
	}
	for _, name := range []string{"tls.key", "tls.crt"} {
		if _, err := os.Lstat(filepath.Join(legacy, name)); err == nil {
			t.Fatalf("the legacy %s is still there", name)
		}
	}
}

// TestRegistriesMountTheVolume: every registry container of the set (the
// project's build/cache and the shared mirror) mounts the volume read-only
// at the cert path; no host directory appears in the run argv. The cert
// content is in the config hash, so a re-minted cert recreates them.
func TestRegistriesMountTheVolume(t *testing.T) {
	d, runner, fd, errBuf, p, cy := tlsDriver(t, "true")
	stubSecretPlugin(t, runner, p.Base)
	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatal(err)
	}
	var out bytes.Buffer
	if err := d.registries(t.Context(), &out, errBuf, tlsDomain, cy); err != nil {
		t.Fatalf("registries: %v\n%s", err, errBuf.String())
	}
	runs := 0
	for _, l := range fd.log {
		if !strings.HasPrefix(l, "docker run ") {
			continue
		}
		runs++
		if !strings.Contains(l, " --volume "+tlsVol+":"+RegistryTLSMount+":ro ") {
			t.Errorf("registry run without the volume mount: %s", l)
		}
		if strings.Contains(l, ".secrets") {
			t.Errorf("registry run mounts a project directory: %s", l)
		}
	}
	if runs != 3 {
		t.Fatalf("%d registry runs, want 3:\n%s", runs, strings.Join(fd.log, "\n"))
	}
	for _, name := range []string{"lok8s-registry-build", "lok8s-registry-cache", "lok8s-registry-io-docker"} {
		if got := fd.containerMount(name); got != "volume|"+tlsVol {
			t.Errorf("%s mounts %q", name, got)
		}
	}

	// A new cert (renewed, or re-minted for a new SAN set) changes the
	// hash: the containers are recreated with it. Each mint of the stub
	// makes a new leaf.
	os.WriteFile(filepath.Join(fd.volumePath(tlsVol), ".sans"), []byte("stale\n"), 0o644)
	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatal(err)
	}
	out.Reset()
	if err := d.registries(t.Context(), &out, errBuf, tlsDomain, cy); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(out.String(), "registry/lok8s-registry-build configured") {
		t.Fatalf("re-minted cert did not recreate the containers:\n%s", out.String())
	}
}

func TestRegistriesFailWithoutACertInTheVolume(t *testing.T) {
	d, _, fd, _, _, cy := tlsDriver(t, "true")
	var out, vErr bytes.Buffer
	if err := d.registries(t.Context(), &out, &vErr, tlsDomain, cy); err == nil {
		t.Fatal("TLS registries started without a cert")
	}
	if !strings.Contains(vErr.String(), "volume "+tlsVol+" holds no complete tls.crt + tls.key pair") {
		t.Fatalf("wrong error:\n%s", vErr.String())
	}
	for _, l := range fd.log {
		if strings.HasPrefix(l, "docker run ") {
			t.Fatalf("a registry was started anyway: %s", l)
		}
	}
}

// TestRegistriesTLSCertMintsInProcess drives the DEFAULT pipeline: no
// plugin binary, no KUSTOMIZE_PLUGIN_HOME, no exec besides docker — the
// imported secrets.lok8s.dev generator mints the leaf against a throwaway
// CAROOT (created on demand, like the dev CA) into the volume. The pair in
// the volume must be real: a leaf signed by that CA whose SANs are exactly
// the registry hostnames + IPs, with the key matching the cert; the
// scratch store is gone and no project store was written.
func TestRegistriesTLSCertMintsInProcess(t *testing.T) {
	d, runner, fd, errBuf, p, _ := tlsDriver(t, "true")
	t.Setenv(render.ModeEnv, "")
	t.Setenv("CAROOT", filepath.Join(p.Base, "caroot"))
	inner := runner.handler
	runner.handler = func(c execx.Cmd) error {
		if c.Name != "docker" {
			t.Fatalf("in-process mint must exec nothing but docker, ran %s %v", c.Name, c.Args)
		}
		return inner(c)
	}

	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatalf("registriesTLSCert: %v\n%s", err, errBuf.String())
	}
	crtPEM, ok := fd.volumeFile(tlsVol, "tls.crt")
	if !ok {
		t.Fatal("no tls.crt in the volume")
	}
	keyPEM, ok := fd.volumeFile(tlsVol, "tls.key")
	if !ok {
		t.Fatal("no tls.key in the volume")
	}
	pair, err := tls.X509KeyPair([]byte(crtPEM), []byte(keyPEM))
	if err != nil {
		t.Fatalf("tls.crt/tls.key are not a matching pair: %v", err)
	}
	leaf, err := x509.ParseCertificate(pair.Certificate[0])
	if err != nil {
		t.Fatal(err)
	}
	if leaf.IsCA {
		t.Fatal("minted a CA, not a leaf")
	}
	// The DNS names of the leaf are the framework hostnames only, not the
	// upstream domain of the mirror.
	if got, want := slices.Sorted(slices.Values(leaf.DNSNames)), []string{"lok8s.cache", "lok8s.local"}; !slices.Equal(got, want) {
		t.Errorf("DNS SANs = %v, want %v", got, want)
	}
	for _, want := range []string{"10.125.50.101", "10.125.50.102"} {
		found := false
		for _, ip := range leaf.IPAddresses {
			found = found || ip.String() == want
		}
		if !found {
			t.Errorf("IP SAN %q missing (have %v)", want, leaf.IPAddresses)
		}
	}
	caPEM, err := os.ReadFile(filepath.Join(p.Base, "caroot", "rootCA.pem"))
	if err != nil {
		t.Fatalf("CAROOT CA not created: %v", err)
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(caPEM) {
		t.Fatal("rootCA.pem unparsable")
	}
	if _, err := leaf.Verify(x509.VerifyOptions{Roots: pool, DNSName: "lok8s.local",
		KeyUsages: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}}); err != nil {
		t.Fatalf("leaf does not verify against the CAROOT CA: %v", err)
	}
	if left := scratchDirs(t, p); len(left) != 0 {
		t.Fatalf("scratch dirs left behind: %v", left)
	}
	if fsutil.DirExists(filepath.Join(p.Base, ".secrets")) {
		t.Fatal("the in-process mint wrote into <Base>/.secrets")
	}
	if !bytes.Equal(d.tlsCrt, []byte(crtPEM)) {
		t.Fatal("the driver's cached cert is not the one in the volume")
	}

	// Idempotent: the same SAN set does not re-mint.
	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatal(err)
	}
	if again, _ := fd.volumeFile(tlsVol, "tls.crt"); again != crtPEM {
		t.Fatal("unchanged SAN set re-minted the cert")
	}
}

func TestRegistryTLSStatusShowsTheCertAndTheMounts(t *testing.T) {
	d, _, fd, errBuf, p, cy := tlsDriver(t, "true")
	t.Setenv(render.ModeEnv, "")
	t.Setenv("CAROOT", filepath.Join(p.Base, "caroot"))
	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatal(err)
	}
	var sink bytes.Buffer
	if err := d.registries(t.Context(), &sink, errBuf, tlsDomain, cy); err != nil {
		t.Fatal(err)
	}
	// One container of the set still runs with the pre-v0.4.0 bind mount.
	fd.setContainerMount("lok8s-registry-cache", "bind|/home/me/proj/.secrets/tls/registries")

	var out bytes.Buffer
	if err := d.RegistryTLSStatus(t.Context(), tlsDomain, &out, errBuf); err != nil {
		t.Fatalf("status: %v\n%s", err, errBuf.String())
	}
	for _, want := range []string{
		"registry TLS  on",
		"volume        " + tlsVol,
		"not before    20",
		"not after     20",
		"sans          lok8s.local lok8s.cache 10.125.50.101 10.125.50.102 10.125.200.2\n",
		"lok8s-registry-build         volume " + tlsVol,
		"lok8s-registry-cache         bind /home/me/proj/.secrets/tls/registries (legacy). Next: lo registry down && lo registry up",
		"lok8s-registry-io-docker     volume " + tlsVol,
	} {
		if !strings.Contains(out.String(), want) {
			t.Errorf("status lacks %q:\n%s", want, out.String())
		}
	}
	if strings.Contains(out.String(), "san set       stale") {
		t.Fatalf("fresh mint reported stale:\n%s", out.String())
	}

	// A stale SAN record and an absent container are named as such.
	os.WriteFile(filepath.Join(fd.volumePath(tlsVol), ".sans"), []byte("lok8s.local\n"), 0o644)
	os.Remove(fd.containerPath("lok8s-registry-io-docker"))
	out.Reset()
	if err := d.RegistryTLSStatus(t.Context(), tlsDomain, &out, errBuf); err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{
		"san set       stale. The registries changed since the mint. Next: lo registry tls renew",
		"lok8s-registry-io-docker     absent",
	} {
		if !strings.Contains(out.String(), want) {
			t.Errorf("status lacks %q:\n%s", want, out.String())
		}
	}
}

func TestRegistryTLSStatusWithoutAVolume(t *testing.T) {
	d, _, fd, errBuf, _, _ := tlsDriver(t, "true")
	var out bytes.Buffer
	if err := d.RegistryTLSStatus(t.Context(), tlsDomain, &out, errBuf); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(out.String(), "certificate   none. The volume does not exist. Next: lo up") {
		t.Fatalf("status:\n%s", out.String())
	}
	// An existing volume without the pair.
	fd.createVolume(execx.Cmd{}, []string{tlsVol})
	out.Reset()
	if err := d.RegistryTLSStatus(t.Context(), tlsDomain, &out, errBuf); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(out.String(), "certificate   none. The volume holds no complete tls.crt + tls.key pair. Next: lo registry tls renew") {
		t.Fatalf("status:\n%s", out.String())
	}
}

func TestRegistryTLSStatusPlainMode(t *testing.T) {
	d, _, _, errBuf, _, _ := tlsDriver(t, "false")
	var out bytes.Buffer
	if err := d.RegistryTLSStatus(t.Context(), tlsDomain, &out, errBuf); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(out.String(), "registry TLS  off (spec.registries.tls: false in test.lok8s.dev)") {
		t.Fatalf("status:\n%s", out.String())
	}
}

func TestRegistryTLSRenewRemintsAndRestartsTheSet(t *testing.T) {
	d, runner, fd, errBuf, p, cy := tlsDriver(t, "true")
	_, rec := stubSecretPlugin(t, runner, p.Base)
	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatal(err)
	}
	var sink bytes.Buffer
	if err := d.registries(t.Context(), &sink, errBuf, tlsDomain, cy); err != nil {
		t.Fatal(err)
	}
	os.Remove(fd.containerPath("lok8s-registry-io-docker")) // one container of the set is absent
	before, _ := fd.volumeFile(tlsVol, "tls.crt")
	rec.Manifest = ""
	fd.log = nil

	var out bytes.Buffer
	if err := d.RegistryTLSRenew(t.Context(), tlsDomain, &out, errBuf); err != nil {
		t.Fatalf("renew: %v\n%s", err, errBuf.String())
	}
	if rec.Manifest == "" {
		t.Fatal("renew did not mint")
	}
	if got, _ := fd.volumeFile(tlsVol, "tls.crt"); got != rec.Crt || got == before {
		t.Fatalf("volume tls.crt = %q after renew", got)
	}
	if slices.Contains(fd.log, "docker volume create "+tlsVol) {
		t.Fatal("renew re-created the existing volume")
	}
	for _, want := range []string{
		"registry TLS renewed: volume " + tlsVol + ", 5 SANs",
		"restarted lok8s-registry-build",
		"restarted lok8s-registry-cache",
		"Next: run 'lo up' in each cluster that uses the set.",
	} {
		if !strings.Contains(out.String(), want) {
			t.Errorf("renew output lacks %q:\n%s", want, out.String())
		}
	}
	if strings.Contains(out.String(), "restarted lok8s-registry-io-docker") ||
		slices.Contains(fd.log, "docker restart lok8s-registry-io-docker") {
		t.Fatal("renew restarted an absent container")
	}
	for _, name := range []string{"lok8s-registry-build", "lok8s-registry-cache"} {
		if !slices.Contains(fd.log, "docker restart "+name) {
			t.Fatalf("%s not restarted:\n%s", name, strings.Join(fd.log, "\n"))
		}
	}
}

// Renew removes a legacy pair, as each mint does, and does not restart a
// container that bind-mounts the legacy directory: a restart would not find
// the pair. A [warn] names the recreate command.
func TestRegistryTLSRenewKeepsALegacyMountAndRetiresThePair(t *testing.T) {
	d, runner, fd, errBuf, p, cy := tlsDriver(t, "true")
	stubSecretPlugin(t, runner, p.Base)
	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatal(err)
	}
	var sink bytes.Buffer
	if err := d.registries(t.Context(), &sink, errBuf, tlsDomain, cy); err != nil {
		t.Fatal(err)
	}
	legacy := filepath.Join(p.Base, ".secrets", "tls", "registries")
	testutil.WriteFile(t, filepath.Join(legacy, "tls.crt"), fakePEM("CERTIFICATE", "LEGACYCRT"))
	testutil.WriteFile(t, filepath.Join(legacy, "tls.key"), fakePEM("PRIVATE KEY", "LEGACYKEY"))
	fd.setContainerMount("lok8s-registry-cache", "bind|"+legacy)
	fd.log = nil
	errBuf.Reset()

	var out bytes.Buffer
	if err := d.RegistryTLSRenew(t.Context(), tlsDomain, &out, errBuf); err != nil {
		t.Fatalf("renew: %v\n%s", err, errBuf.String())
	}
	if slices.Contains(fd.log, "docker restart lok8s-registry-cache") || strings.Contains(out.String(), "restarted lok8s-registry-cache") {
		t.Fatalf("renew restarted the container with the legacy mount:\n%s", out.String())
	}
	if !slices.Contains(fd.log, "docker restart lok8s-registry-build") {
		t.Fatalf("lok8s-registry-build not restarted:\n%s", strings.Join(fd.log, "\n"))
	}
	want := "registry TLS: lok8s-registry-cache mounts the legacy directory " + legacy + " and keeps the old certificate. Next: lo registry down && lo registry up"
	if strings.Count(errBuf.String(), "[warn]") != 1 || !strings.Contains(errBuf.String(), want) {
		t.Fatalf("want one [warn] %q, got:\n%s", want, errBuf.String())
	}
	for _, name := range []string{"tls.key", "tls.crt"} {
		if _, err := os.Lstat(filepath.Join(legacy, name)); err == nil {
			t.Fatalf("the legacy %s is still there after renew", name)
		}
	}
}

func TestRegistryTLSRenewRefusesInPlainMode(t *testing.T) {
	d, _, fd, _, _, _ := tlsDriver(t, "false")
	var out, vErr bytes.Buffer
	if err := d.RegistryTLSRenew(t.Context(), tlsDomain, &out, &vErr); err == nil {
		t.Fatal("renew succeeded with TLS off")
	}
	if !strings.Contains(vErr.String(), "error: spec.registries.tls is false in test.lok8s.dev. There is no certificate to renew.") {
		t.Fatalf("wrong error:\n%s", vErr.String())
	}
	if len(fd.log) != 0 {
		t.Fatalf("renew touched docker with TLS off:\n%s", strings.Join(fd.log, "\n"))
	}
}

func TestRegistryTLSDoctorLine(t *testing.T) {
	d, runner, fd, errBuf, p, cy := tlsDriver(t, "true")
	stubSecretPlugin(t, runner, p.Base)

	// No containers yet: nothing to say (doctor stays byte-identical).
	if line, _ := d.RegistryTLSDoctor(t.Context(), tlsDomain); line != "" {
		t.Fatalf("line without containers: %q", line)
	}
	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatal(err)
	}
	var sink bytes.Buffer
	if err := d.registries(t.Context(), &sink, errBuf, tlsDomain, cy); err != nil {
		t.Fatal(err)
	}
	line, warn := d.RegistryTLSDoctor(t.Context(), tlsDomain)
	if warn || line != "registry TLS: 3 containers mount volume "+tlsVol {
		t.Fatalf("line = %q, warn = %v", line, warn)
	}

	fd.setContainerMount("lok8s-registry-build", "bind|/home/me/proj/.secrets/tls/registries")
	line, warn = d.RegistryTLSDoctor(t.Context(), tlsDomain)
	if !warn || line != "registry TLS: 1 of 3 containers mount the legacy directory /home/me/proj/.secrets/tls/registries. Next: lo registry down && lo registry up" {
		t.Fatalf("line = %q, warn = %v", line, warn)
	}
}

func TestCleanupRemovesTheTLSVolume(t *testing.T) {
	d, runner, fd, errBuf, p, _ := tlsDriver(t, "true")
	stubSecretPlugin(t, runner, p.Base)
	if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
		t.Fatal(err)
	}
	d.cleanupRegistries(t.Context(), "test-tls")
	if fd.volumeExists(tlsVol) {
		t.Fatal("clean left the cert volume")
	}
	if d.tlsCrt != nil {
		t.Fatal("clean kept the cached cert")
	}
}

// An empty, truncated or non-PEM entry in the volume (a crash mid
// `docker cp`) is no certificate: the read-out reports no pair and the
// mint runs again.
func TestRegistriesTLSReadRejectsDamagedEntries(t *testing.T) {
	for name, damage := range map[string]map[string]string{
		"empty crt":    {"tls.crt": ""},
		"non-PEM crt":  {"tls.crt": "garbage, not a certificate"},
		"key type crt": {"tls.crt": fakePEM("PRIVATE KEY", "X")},
		"empty key":    {"tls.key": ""},
		"non-PEM key":  {"tls.key": "garbage"},
	} {
		t.Run(name, func(t *testing.T) {
			d, runner, fd, errBuf, p, cy := tlsDriver(t, "true")
			_, rec := stubSecretPlugin(t, runner, p.Base)
			if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
				t.Fatal(err)
			}
			for f, content := range damage {
				os.WriteFile(filepath.Join(fd.volumePath(tlsVol), f), []byte(content), 0o644)
			}
			d.tlsCrt = nil
			if _, _, ok, err := d.registryTLSRead(t.Context(), tlsVol, errBuf); err != nil || ok {
				t.Fatalf("read-out accepted the damaged pair: ok=%v err=%v", ok, err)
			}
			var out, vErr bytes.Buffer
			if err := d.registries(t.Context(), &out, &vErr, tlsDomain, cy); err == nil || !strings.Contains(vErr.String(), "holds no complete tls.crt + tls.key pair") {
				t.Fatalf("registries on a damaged pair: err=%v\n%s", err, vErr.String())
			}
			rec.Manifest = ""
			if err := d.registriesTLSCert(t.Context(), tlsDomain, errBuf); err != nil {
				t.Fatal(err)
			}
			if rec.Manifest == "" {
				t.Fatal("the damaged pair did not re-mint")
			}
			if got, _ := fd.volumeFile(tlsVol, "tls.crt"); got != rec.Crt {
				t.Fatalf("volume tls.crt after the re-mint = %q", got)
			}
		})
	}
}

func TestTarFirstFile(t *testing.T) {
	t.Parallel()
	var buf bytes.Buffer
	tw := tar.NewWriter(&buf)
	tw.WriteHeader(&tar.Header{Name: "certs", Mode: 0o755, Typeflag: tar.TypeDir})
	tw.WriteHeader(&tar.Header{Name: "certs/tls.crt", Mode: 0o644, Size: 3, Typeflag: tar.TypeReg})
	tw.Write([]byte("PEM"))
	tw.Close()
	if got, ok := tarFirstFile(buf.Bytes()); !ok || string(got) != "PEM" {
		t.Fatalf("tarFirstFile = %q, %v", got, ok)
	}
	if _, ok := tarFirstFile(nil); ok {
		t.Fatal("empty stream reported a file")
	}
	if _, ok := tarFirstFile([]byte("not a tar")); ok {
		t.Fatal("garbage reported a file")
	}
	// An empty entry is not a file.
	buf.Reset()
	tw = tar.NewWriter(&buf)
	tw.WriteHeader(&tar.Header{Name: "tls.crt", Mode: 0o644, Size: 0, Typeflag: tar.TypeReg})
	tw.Close()
	if _, ok := tarFirstFile(buf.Bytes()); ok {
		t.Fatal("an empty entry reported a file")
	}
	// A body shorter than its header (a stream cut mid-copy) is not a file.
	buf.Reset()
	tw = tar.NewWriter(&buf)
	tw.WriteHeader(&tar.Header{Name: "tls.crt", Mode: 0o644, Size: 10, Typeflag: tar.TypeReg})
	tw.Write([]byte("short"))
	if _, ok := tarFirstFile(buf.Bytes()); ok {
		t.Fatal("a truncated entry reported a file")
	}
	// An entry above the limit is refused, never truncated.
	buf.Reset()
	tw = tar.NewWriter(&buf)
	big := make([]byte, tarFileLimit+1)
	tw.WriteHeader(&tar.Header{Name: "tls.crt", Mode: 0o644, Size: int64(len(big)), Typeflag: tar.TypeReg})
	tw.Write(big)
	tw.Close()
	if _, ok := tarFirstFile(buf.Bytes()); ok {
		t.Fatal("an oversized entry reported a file")
	}
}
