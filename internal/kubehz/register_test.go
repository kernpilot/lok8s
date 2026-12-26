package kubehz

// register_test.go ports tests/unit/kubehz_register_test.bats: register,
// the direct claim, the claim key, deregister and the cluster-id lookup.
// The api is an httptest TLS server; hcloud calls go to the same server.

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"
)

// registryListFixture holds one cluster of test.kubehz.dev. Two clusters
// of one domain stop deregister and destroy (severalClustersFixture).
const registryListFixture = `{"ok":true,"data":[
  {"id":"cl-other","domain":"other.example.com","status":"Running","createdAt":"2026-03-01T00:00:00Z"},
  {"id":"cl-old","domain":"test.kubehz.dev","status":"Running","createdAt":"2026-01-01T00:00:00Z"}
],"meta":{"pagination":{"page":1,"perPage":500,"total":2}}}`

// severalClustersFixture holds two clusters of test.kubehz.dev, the
// newest first (the order of the api).
const severalClustersFixture = `{"ok":true,"data":[
  {"id":"cl-other","domain":"other.example.com","status":"Running","createdAt":"2026-03-01T00:00:00Z"},
  {"id":"cl-new","domain":"test.kubehz.dev","status":"Creating","createdAt":"2026-02-01T00:00:00Z"},
  {"id":"cl-old","domain":"test.kubehz.dev","status":"Running","createdAt":"2026-01-01T00:00:00Z"}
],"meta":{"pagination":{"page":1,"perPage":500,"total":3}}}`

// ── register_cluster ─────────────────────────────────────

func TestRegisterClusterPostsAndPrintsFingerprint(t *testing.T) {
	h := newHarness(t)
	delete(h.env, "KUBEHZ_TOKEN")
	h.handle("POST /api/clusters/register", 200, `{"id": "cl-001", "domain": "test.kubehz.dev", "registered": true}`)
	cfg := &Config{APIURL: h.apiURL(), Access: "registered"}
	mustOK(t, h.ctx.RegisterCluster(t.Context(), cfg, "test.kubehz.dev", loSpec(h)), h.output())
	mustContain(t, h.output(), "Claim it in the dashboard")
	mustContain(t, h.output(), "fingerprint: lo:test.kubehz.dev")
	r := h.lastReq("POST", "/api/clusters/register")
	if r == nil || r.Auth != "" || r.Body != `{"domain":"test.kubehz.dev","fingerprint":"lo:test.kubehz.dev"}` {
		t.Fatalf("register request: %+v", r)
	}
}

func TestRegisterClusterManagedNotesGate(t *testing.T) {
	h := newHarness(t)
	delete(h.env, "KUBEHZ_TOKEN")
	h.handle("POST /api/clusters/register", 200, `{"id": "cl-001"}`)
	cfg := &Config{APIURL: h.apiURL(), Access: "managed"}
	mustOK(t, h.ctx.RegisterCluster(t.Context(), cfg, "test.kubehz.dev", loSpec(h)), h.output())
	mustContain(t, h.output(), "Supporter+")
	mustContain(t, h.output(), "Claim it in the dashboard")
}

func TestRegisterClusterRefusesPlainHTTP(t *testing.T) {
	h := newHarness(t)
	cfg := &Config{APIURL: "http://api.kubehz.dev"}
	mustOK(t, h.ctx.RegisterCluster(t.Context(), cfg, "test.kubehz.dev", loSpec(h)), h.output())
	mustContain(t, h.output(), "must use HTTPS")
	if len(h.reqs()) != 0 {
		t.Fatal("no request may run over plain HTTP")
	}
}

func TestRegisterClusterSoftFailures(t *testing.T) {
	t.Run("empty id", func(t *testing.T) {
		h := newHarness(t)
		delete(h.env, "KUBEHZ_TOKEN")
		h.handle("POST /api/clusters/register", 200, `{"message": "something went wrong"}`)
		mustOK(t, h.ctx.RegisterCluster(t.Context(), &Config{APIURL: h.apiURL()}, "test.kubehz.dev", loSpec(h)), h.output())
		mustContain(t, h.output(), "returned no cluster id")
	})
	t.Run("api unreachable", func(t *testing.T) {
		h := newHarness(t)
		delete(h.env, "KUBEHZ_TOKEN")
		h.handle("POST /api/clusters/register", 502, `bad gateway`)
		mustOK(t, h.ctx.RegisterCluster(t.Context(), &Config{APIURL: h.apiURL()}, "test.kubehz.dev", loSpec(h)), h.output())
		mustContain(t, h.output(), "kubehz API request failed")
	})
	t.Run("fingerprint failure", func(t *testing.T) {
		h := newHarness(t)
		delete(h.env, "KUBEHZ_TOKEN")
		spec := h.writeSpec("test.kubehz.dev", "kind: UnknownKind\n")
		mustOK(t, h.ctx.RegisterCluster(t.Context(), &Config{APIURL: h.apiURL()}, "test.kubehz.dev", spec), h.output())
		mustContain(t, h.output(), "Could not extract SSH fingerprint")
		if len(h.reqs()) != 0 {
			t.Fatal("no request without a fingerprint")
		}
	})
}

// ── direct_claim ─────────────────────────────────────────

func TestDirectClaimRegistersWithBearer(t *testing.T) {
	h := newHarness(t)
	h.env["KUBEHZ_TOKEN"] = "khzt_test"
	h.handleFunc("POST /api/clusters/register", func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer khzt_test" {
			t.Fatalf("missing bearer")
		}
		io.WriteString(w, `{"id":"cl-777","claimed":true}`)
	})
	mustOK(t, h.ctx.directClaim(t.Context(), &Config{}, "test.kubehz.dev", loSpec(h), h.apiURL()), h.output())
	mustContain(t, h.output(), "registered and claimed to your account")
	// TOKEN CONTAINMENT: the bearer never lands on a stream.
	mustNotContain(t, h.output(), "khzt_test")
}

func TestDirectClaimNonClaimedFails(t *testing.T) {
	h := newHarness(t)
	h.handle("POST /api/clusters/register", 200, `{"id":"cl-1","claimed":false}`)
	mustErr(t, h.ctx.directClaim(t.Context(), &Config{}, "test.kubehz.dev", loSpec(h), h.apiURL()))
}

// ── bind secret ──────────────────────────────────────────

const bindSecretFixture = "9f1c2b3a4d5e6f70819a2b3c4d5e6f70819a2b3c4d5e6f70819a2b3c4d5e6f70"

// prefixedBindSecretFixture is a bind secret in the khzb_ form: khzb_ and
// 64 lowercase hex characters, 69 bytes. The hex holds digits and letters, so
// a check that takes only one of the two classes after the prefix fails.
var prefixedBindSecretFixture = "khzb_" + strings.Repeat("0123456789abcdef", 4)

// jsonStr is s as a JSON string literal, for a response body.
func jsonStr(s string) string {
	raw, err := json.Marshal(s)
	if err != nil {
		panic(err)
	}
	return string(raw)
}

func bindSecretFile(h *harness, domain string) string {
	return filepath.Join(h.ctx.Paths.Clusters, domain, ".kubehz-bind")
}

// persistBindSecret writes the announce's one-time secret at 0600 with no
// trailing newline (the deploy reads it into a Secret whose value must be the
// exact value: 64 hex, or khzb_ and 64 hex), writes nothing for an empty
// secret, and rotates on a re-run.
func TestPersistBindSecret(t *testing.T) {
	t.Run("writes the exact secret at 0600, no trailing newline", func(t *testing.T) {
		h := newHarness(t)
		// After the harness (t.TempDir reads TMPDIR): a write that leaves the
		// directory, such as a temporary file in TMPDIR, fails.
		t.Setenv("TMPDIR", "/nonexistent")
		h.ctx.persistBindSecret("test.kubehz.dev", bindSecretFixture)
		p := bindSecretFile(h, "test.kubehz.dev")
		if got := readFile(t, p); got != bindSecretFixture {
			t.Fatalf("bind secret file = %q, want %q with no trailing newline", got, bindSecretFixture)
		}
		fi, err := os.Stat(p)
		if err != nil {
			t.Fatal(err)
		}
		if fi.Mode().Perm() != 0o600 {
			t.Fatalf("bind secret file mode = %v, want 0600", fi.Mode().Perm())
		}
	})
	t.Run("a khzb_ secret is stored and read back byte for byte", func(t *testing.T) {
		h := newHarness(t)
		h.ctx.persistBindSecret("test.kubehz.dev", prefixedBindSecretFixture)
		if got := readFile(t, bindSecretFile(h, "test.kubehz.dev")); got != prefixedBindSecretFixture {
			t.Fatalf("bind secret file = %q, want %q with no trailing newline", got, prefixedBindSecretFixture)
		}
		if got := h.ctx.storedBindSecret("test.kubehz.dev"); got != prefixedBindSecretFixture {
			t.Fatalf("storedBindSecret = %q, want %q", got, prefixedBindSecretFixture)
		}
	})
	t.Run("an empty secret writes nothing", func(t *testing.T) {
		h := newHarness(t)
		h.ctx.persistBindSecret("test.kubehz.dev", "")
		if _, err := os.Stat(bindSecretFile(h, "test.kubehz.dev")); !os.IsNotExist(err) {
			t.Fatalf("an empty secret must leave no file (stat err = %v)", err)
		}
	})
	t.Run("a new secret replaces an unreadable file", func(t *testing.T) {
		if os.Geteuid() == 0 {
			t.Skip("root reads a 0000 file")
		}
		h := newHarness(t)
		t.Setenv("TMPDIR", "/nonexistent")
		p := bindSecretFile(h, "test.kubehz.dev")
		mustMkdir(t, filepath.Dir(p))
		mustWrite(t, p, "00"+bindSecretFixture[2:], 0o000)
		h.ctx.persistBindSecret("test.kubehz.dev", bindSecretFixture)
		if got := readFile(t, p); got != bindSecretFixture {
			t.Fatalf("bind secret file = %q, want %q", got, bindSecretFixture)
		}
		if fi, err := os.Stat(p); err != nil || fi.Mode().Perm() != 0o600 {
			t.Fatalf("bind secret file mode = %v (%v), want 0600", fi.Mode().Perm(), err)
		}
		entries, _ := os.ReadDir(filepath.Dir(p))
		if len(entries) != 1 {
			t.Fatalf("the temporary file stayed behind: %v", entries)
		}
		mustNotContain(t, h.output(), "could not store")
	})
	// B-2: a directory in the slot stays as it is; nothing is written into it
	// and no other file is left next to it.
	t.Run("a directory in the slot is kept", func(t *testing.T) {
		h := newHarness(t)
		p := bindSecretFile(h, "test.kubehz.dev")
		mustMkdir(t, p)
		h.ctx.persistBindSecret("test.kubehz.dev", bindSecretFixture)
		mustContain(t, h.output(), "[warn] kubehz: could not store the bind secret: clusters/test.kubehz.dev/.kubehz-bind is a directory")
		if fi, err := os.Lstat(p); err != nil || !fi.IsDir() {
			t.Fatalf("the directory in the slot was replaced (%v)", err)
		}
		assertDirEntries(t, p)
		assertDirEntries(t, filepath.Dir(p), ".kubehz-bind")
	})
	// B-4: a link to a directory is kept too, the same as in bash.
	t.Run("a link to a directory in the slot is kept", func(t *testing.T) {
		h := newHarness(t)
		p := bindSecretFile(h, "test.kubehz.dev")
		target := filepath.Join(h.base, "elsewhere")
		mustMkdir(t, target)
		mustMkdir(t, filepath.Dir(p))
		if err := os.Symlink(target, p); err != nil {
			t.Fatal(err)
		}
		h.ctx.persistBindSecret("test.kubehz.dev", bindSecretFixture)
		mustContain(t, h.output(), "[warn] kubehz: could not store the bind secret: clusters/test.kubehz.dev/.kubehz-bind is a directory")
		if fi, err := os.Lstat(p); err != nil || fi.Mode()&os.ModeSymlink == 0 {
			t.Fatalf("the link in the slot was replaced (%v)", err)
		}
		assertDirEntries(t, target)
	})
	// N4: a filesystem without fsync (EINVAL, ENOTSUP) keeps the written
	// file; any other sync error removes it and warns.
	t.Run("a sync the filesystem does not support keeps the file", func(t *testing.T) {
		t.Cleanup(func() { syncFile = (*os.File).Sync })
		for _, tc := range []struct {
			err  error
			kept bool
		}{{syscall.EINVAL, true}, {syscall.ENOTSUP, true}, {syscall.EIO, false}} {
			h := newHarness(t)
			syncFile = func(*os.File) error { return tc.err }
			h.ctx.persistBindSecret("test.kubehz.dev", bindSecretFixture)
			p := bindSecretFile(h, "test.kubehz.dev")
			if tc.kept {
				if got := readFile(t, p); got != bindSecretFixture {
					t.Fatalf("%v: bind secret file = %q", tc.err, got)
				}
				mustNotContain(t, h.output(), "could not store")
			} else {
				assertDirEntries(t, filepath.Dir(p))
				mustContain(t, h.output(), "[warn] kubehz: could not store the bind secret")
			}
		}
	})
	t.Run("a re-announce rotates the stored secret", func(t *testing.T) {
		h := newHarness(t)
		h.ctx.persistBindSecret("test.kubehz.dev", bindSecretFixture)
		next := "00" + bindSecretFixture[2:]
		h.ctx.persistBindSecret("test.kubehz.dev", next)
		if got := readFile(t, bindSecretFile(h, "test.kubehz.dev")); got != next {
			t.Fatalf("rotated secret = %q, want %q", got, next)
		}
	})
}

// Every register mode stores the bind secret the announce returned; a response
// without one leaves no file (an older api mints none, and the deploy falls back).
func TestRegisterModesPersistBindSecret(t *testing.T) {
	t.Run("the legacy fingerprint announce", func(t *testing.T) {
		h := newHarness(t)
		delete(h.env, "KUBEHZ_TOKEN")
		h.handle("POST /api/clusters/register", 200, `{"id":"cl-001","registered":true,"bindSecret":"`+bindSecretFixture+`"}`)
		cfg := &Config{APIURL: h.apiURL(), Access: "registered"}
		mustOK(t, h.ctx.RegisterCluster(t.Context(), cfg, "test.kubehz.dev", loSpec(h)), h.output())
		if got := readFile(t, bindSecretFile(h, "test.kubehz.dev")); got != bindSecretFixture {
			t.Fatalf("legacy announce did not store the bind secret: %q", got)
		}
	})
	t.Run("the direct claim", func(t *testing.T) {
		h := newHarness(t)
		h.handle("POST /api/clusters/register", 200, `{"id":"cl-001","claimed":true,"bindSecret":"`+bindSecretFixture+`"}`)
		mustOK(t, h.ctx.directClaim(t.Context(), &Config{}, "test.kubehz.dev", loSpec(h), h.apiURL()), h.output())
		if got := readFile(t, bindSecretFile(h, "test.kubehz.dev")); got != bindSecretFixture {
			t.Fatalf("direct claim did not store the bind secret: %q", got)
		}
	})
	t.Run("the claim-key registration", func(t *testing.T) {
		h := newHarness(t)
		h.env["HCLOUD_TOKEN"] = "hc_test"
		h.env["HCLOUD_API_BASE"] = h.apiURL()
		h.handle("POST /api/clusters/register", 200, `{"id":"cl-5","bindSecret":"`+bindSecretFixture+`","claimKey":{"publicKey":"ssh-ed25519 AAAA k","fingerprint":"aa:bb","name":"kubehz-claim-test.kubehz.dev"}}`)
		h.handle("GET /v1/ssh_keys", 200, `{"ssh_keys":[]}`)
		h.handle("POST /v1/ssh_keys", 201, `{"ssh_key":{"id":43}}`)
		mustOK(t, h.ctx.ensureClaimKey(t.Context(), "test.kubehz.dev", h.apiURL()), h.output())
		if got := readFile(t, bindSecretFile(h, "test.kubehz.dev")); got != bindSecretFixture {
			t.Fatalf("claim-key register did not store the bind secret: %q", got)
		}
	})
	t.Run("a response with no bind secret leaves no file", func(t *testing.T) {
		h := newHarness(t)
		delete(h.env, "KUBEHZ_TOKEN")
		h.handle("POST /api/clusters/register", 200, `{"id":"cl-001","registered":true}`)
		cfg := &Config{APIURL: h.apiURL(), Access: "registered"}
		mustOK(t, h.ctx.RegisterCluster(t.Context(), cfg, "test.kubehz.dev", loSpec(h)), h.output())
		if _, err := os.Stat(bindSecretFile(h, "test.kubehz.dev")); !os.IsNotExist(err) {
			t.Fatalf("a response without a bindSecret must leave no file (stat err = %v)", err)
		}
	})
}

// registerMode runs one register mode against the harness api. The response
// hands out next, a JSON value (jsonStr for a string), as its bindSecret.
type registerMode struct {
	name string
	run  func(t *testing.T, h *harness, next string)
	base string // the body without bindSecret and without the closing brace
}

var registerModes = []registerMode{
	{
		name: "the legacy fingerprint announce",
		run: func(t *testing.T, h *harness, next string) {
			delete(h.env, "KUBEHZ_TOKEN")
			h.handle("POST /api/clusters/register", 200, `{"id":"cl-001","registered":true,"bindSecret":`+next+`}`)
			cfg := &Config{APIURL: h.apiURL(), Access: "registered"}
			mustOK(t, h.ctx.RegisterCluster(t.Context(), cfg, "test.kubehz.dev", loSpec(h)), h.output())
		},
		base: `{"domain":"test.kubehz.dev","fingerprint":"lo:test.kubehz.dev"`,
	},
	{
		name: "the direct claim",
		run: func(t *testing.T, h *harness, next string) {
			h.handle("POST /api/clusters/register", 200, `{"id":"cl-001","claimed":true,"bindSecret":`+next+`}`)
			mustOK(t, h.ctx.directClaim(t.Context(), &Config{}, "test.kubehz.dev", loSpec(h), h.apiURL()), h.output())
		},
		base: `{"domain":"test.kubehz.dev","fingerprint":"lo:test.kubehz.dev"`,
	},
	{
		name: "the claim-key registration",
		run: func(t *testing.T, h *harness, next string) {
			h.env["HCLOUD_TOKEN"] = "hc_test"
			h.env["HCLOUD_API_BASE"] = h.apiURL()
			h.handle("POST /api/clusters/register", 200, `{"id":"cl-5","bindSecret":`+next+`,"claimKey":{"publicKey":"ssh-ed25519 AAAA k","fingerprint":"aa:bb","name":"kubehz-claim-test.kubehz.dev"}}`)
			h.handle("GET /v1/ssh_keys", 200, `{"ssh_keys":[]}`)
			h.handle("POST /v1/ssh_keys", 201, `{"ssh_key":{"id":43}}`)
			mustOK(t, h.ctx.ensureClaimKey(t.Context(), "test.kubehz.dev", h.apiURL()), h.output())
		},
		base: `{"domain":"test.kubehz.dev","claimKey":true`,
	},
}

// N3: a FIFO in the slot is no bind secret, and reading it does not block (a
// plain open of a FIFO waits for a writer).
func TestStoredBindSecretIgnoresAFIFO(t *testing.T) {
	h := newHarness(t)
	p := bindSecretFile(h, "test.kubehz.dev")
	mustMkdir(t, filepath.Dir(p))
	if err := syscall.Mkfifo(p, 0o600); err != nil {
		t.Fatal(err)
	}
	done := make(chan string, 1)
	go func() { done <- h.ctx.storedBindSecret("test.kubehz.dev") }()
	select {
	case got := <-done:
		if got != "" {
			t.Fatalf("a FIFO gave a bind secret: %q", got)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("reading a FIFO in the bind-secret slot blocked")
	}
}

// Every register mode sends the stored bind secret, in either form and byte
// for byte, so a re-run keeps the same cluster record, and stores the one the
// response hands out.
func TestRegisterModesSendTheStoredBindSecret(t *testing.T) {
	for _, form := range []struct{ name, stored, next string }{
		{"64 hex", bindSecretFixture, "00" + bindSecretFixture[2:]},
		{"khzb_ and 64 hex", prefixedBindSecretFixture, "khzb_" + strings.Repeat("fedcba9876543210", 4)},
	} {
		for _, m := range registerModes {
			t.Run(form.name+"/"+m.name, func(t *testing.T) {
				h := newHarness(t)
				h.ctx.persistBindSecret("test.kubehz.dev", form.stored)
				m.run(t, h, jsonStr(form.next))
				r := h.lastReq("POST", "/api/clusters/register")
				if want := m.base + `,"bindSecret":"` + form.stored + `"}`; r == nil || r.Body != want {
					t.Fatalf("register body = %+v, want %s", r, want)
				}
				if got := readFile(t, bindSecretFile(h, "test.kubehz.dev")); got != form.next {
					t.Fatalf("the new bind secret was not stored: %q", got)
				}
				mustNotContain(t, h.output(), form.stored)
				mustNotContain(t, h.output(), form.next)
			})
		}
	}
}

// unusableBindSecrets are file contents that are no bind secret, in both
// forms: line ends, a newline inside (64 hex, a newline and 4 bytes is 69
// bytes with a line that matches), a NUL inside (69 bytes with no newline),
// upper case, the wrong prefix, a prefix at the end, 69 hex, and the lengths
// next to 64 and 69.
func unusableBindSecrets() map[string]string {
	hex, prefixed := bindSecretFixture, prefixedBindSecretFixture
	return map[string]string{
		"64 hex, a NUL and 4 bytes":      hex + "\x00abcd",
		"4 bytes, a NUL and 64 hex":      "abcd\x00" + hex,
		"64 hex and khzb_ (a suffix)":    hex + "khzb_",
		"69 hex and no prefix":           hex + hex[:5],
		"upper-case hex":                 strings.ToUpper(hex),
		"63 hex":                         hex[1:],
		"63 hex and a newline":           hex[1:] + "\n",
		"64 hex and a newline":           hex + "\n",
		"64 hex and a CR":                hex + "\r",
		"64 hex and a CRLF":              hex + "\r\n",
		"khzb_ and 64 hex and a newline": prefixed + "\n",
		"khzb_ and 64 hex and a CR":      prefixed + "\r",
		"khzb_ and 64 hex and a CRLF":    prefixed + "\r\n",
		"a newline inside 64 bytes":      hex[:32] + "\n" + hex[33:],
		"64 hex, a newline and 4 bytes":  hex + "\nabcd",
		"4 bytes, a newline and 64 hex":  "abcd\n" + hex,
		"upper-case KHZB_ prefix":        "KHZB_" + hex,
		"khzb_ and upper-case hex":       "khzb_" + strings.ToUpper(hex),
		"khza_ and 64 hex":               "khza_" + hex,
		"65 hex":                         hex + "a",
		"khzb_ and 63 hex (68 bytes)":    "khzb_" + hex[1:],
		"khzb_ and 65 hex (70 bytes)":    "khzb_" + hex + "a",
		"not hex":                        "g" + hex[1:],
		"khzb_ and not hex":              "khzb_g" + hex[1:],
		"oversized":                      hex + strings.Repeat("a", 200000),
	}
}

// A missing, irregular or malformed stored value adds no bindSecret
// (the api refuses a malformed one).
func TestRegisterModesOmitAnUnusableBindSecret(t *testing.T) {
	stored := unusableBindSecrets()
	names := append([]string{"missing", "a directory", "unreadable"}, slices.Sorted(maps.Keys(stored))...)
	for _, m := range registerModes {
		for _, name := range names {
			t.Run(m.name+"/"+name, func(t *testing.T) {
				h := newHarness(t)
				path := bindSecretFile(h, "test.kubehz.dev")
				if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
					t.Fatal(err)
				}
				switch name {
				case "missing":
				case "a directory":
					if err := os.Mkdir(path, 0o700); err != nil {
						t.Fatal(err)
					}
				case "unreadable":
					if os.Geteuid() == 0 {
						t.Skip("root reads a 0000 file")
					}
					mustWrite(t, path, bindSecretFixture, 0o000)
				default:
					if err := os.WriteFile(path, []byte(stored[name]), 0o600); err != nil {
						t.Fatal(err)
					}
				}
				// The response hands out no new secret: nothing to store.
				m.run(t, h, `""`)
				r := h.lastReq("POST", "/api/clusters/register")
				if want := m.base + `}`; r == nil || r.Body != want {
					t.Fatalf("register body = %+v, want %s", r, want)
				}
			})
		}
	}
}

// A register answer whose bindSecret is not a bind secret (a final LF, a
// NUL inside or at the end, upper case, a prefix with a final LF, or no
// string at all) changes nothing on disk in every mode: the stored file
// keeps its bytes. lo warns once, names the file and never prints the value.
func TestRegisterModesRefuseAnUnusableResponseBindSecret(t *testing.T) {
	next := "00" + bindSecretFixture[2:]
	answers := map[string]string{
		"64 hex and a LF":           jsonStr(next + "\n"),
		"a NUL inside 64 hex":       jsonStr(next[:32] + "\x00" + next[32:]),
		"64 hex and a NUL":          jsonStr(next + "\x00"),
		"upper-case hex":            jsonStr(strings.ToUpper(next)),
		"khzb_ and 64 hex and a LF": jsonStr("khzb_" + next + "\n"),
		"a number of 64 digits":     strings.Repeat("1", 64),
		"true":                      "true",
		"a list with 64 hex":        "[" + jsonStr(next) + "]",
	}
	for _, m := range registerModes {
		for _, name := range slices.Sorted(maps.Keys(answers)) {
			t.Run(m.name+"/"+name, func(t *testing.T) {
				h := newHarness(t)
				h.ctx.persistBindSecret("test.kubehz.dev", bindSecretFixture)
				m.run(t, h, answers[name])
				if got := readFile(t, bindSecretFile(h, "test.kubehz.dev")); got != bindSecretFixture {
					t.Fatalf("an unusable answer changed the stored bind secret: %q", got)
				}
				out := h.output()
				want := "[warn] kubehz: the platform answer holds a bind secret that lo cannot use (lo accepts 64 lowercase hex characters, or khzb_ and 64 lowercase hex characters). lo did not change clusters/test.kubehz.dev/.kubehz-bind."
				if n := strings.Count(out, want); n != 1 {
					t.Fatalf("want the warning once, got %d times:\n%s", n, out)
				}
				// The answer can have rotated the secret: the warning says so,
				// and names the recovery.
				mustContain(t, out, "The platform can have rotated the bind secret with this answer: then the value in the file no longer counts, and lo cannot get the new value again.")
				mustContain(t, out, "An agent that has no binding yet can then register a separate pending row: claim that row with the code from 'lo kubehz claim-code'.")
				mustNotContain(t, out, next)
				mustNotContain(t, out, strings.ToUpper(next))
				mustNotContain(t, out, bindSecretFixture)
			})
		}
	}
}

// A register answer with no bind secret (null, false or "") keeps today's
// path in every mode: no write, no change of the stored file, no warning.
func TestRegisterModesKeepTheFileWhenTheAnswerHasNoBindSecret(t *testing.T) {
	for _, m := range registerModes {
		for _, answer := range []string{"null", "false", `""`} {
			t.Run(m.name+"/"+answer, func(t *testing.T) {
				h := newHarness(t)
				h.ctx.persistBindSecret("test.kubehz.dev", prefixedBindSecretFixture)
				m.run(t, h, answer)
				if got := readFile(t, bindSecretFile(h, "test.kubehz.dev")); got != prefixedBindSecretFixture {
					t.Fatalf("an answer with no bind secret changed the stored file: %q", got)
				}
				mustNotContain(t, h.output(), "cannot use")
			})
		}
	}
}

// A read that fails after the open (an I/O error, not the end of the file)
// gives no bind secret, even when the bytes read so far are a valid one.
func TestStoredBindSecretRefusesAFailedRead(t *testing.T) {
	h := newHarness(t)
	h.ctx.persistBindSecret("test.kubehz.dev", bindSecretFixture)
	if got := h.ctx.storedBindSecret("test.kubehz.dev"); got != bindSecretFixture {
		t.Fatalf("the valid file gave %q", got)
	}
	readFull = func(r io.Reader, buf []byte) (int, error) {
		n, _ := io.ReadFull(r, buf)
		return n, errors.New("input/output error")
	}
	t.Cleanup(func() { readFull = io.ReadFull })
	if got := h.ctx.storedBindSecret("test.kubehz.dev"); got != "" {
		t.Fatalf("a failed read gave a bind secret: %q", got)
	}
}

// assertDirEntries fails unless dir holds exactly the names want.
func assertDirEntries(t *testing.T, dir string, want ...string) {
	t.Helper()
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	var got []string
	for _, e := range entries {
		got = append(got, e.Name())
	}
	if strings.Join(got, ",") != strings.Join(want, ",") {
		t.Fatalf("%s holds %v, want %v", dir, got, want)
	}
}

func TestDirectClaimConnectsHcloudToken(t *testing.T) {
	t.Run("writable", func(t *testing.T) {
		h := newHarness(t)
		h.env["KUBEHZ_TOKEN"], h.env["HCLOUD_TOKEN"] = "khzt_test", "hc_test"
		h.handle("POST /api/clusters/register", 200, `{"id":"cl-9","claimed":true}`)
		h.handleFunc("POST /api/credentials", func(w http.ResponseWriter, r *http.Request) {
			if r.Header.Get("Authorization") != "Bearer khzt_test" {
				t.Fatal("cred missing bearer")
			}
			io.WriteString(w, `{"data":{"stored":true,"validation":{"checked":true,"authenticated":true,"writable":true}}}`)
		})
		mustOK(t, h.ctx.directClaim(t.Context(), &Config{ConnectToken: "true"}, "test.kubehz.dev", loSpec(h), h.apiURL()), h.output())
		mustContain(t, h.output(), "provisioning is enabled")
		r := h.lastReq("POST", "/api/credentials")
		if r.Body != `{"type":"hcloud_token","value":"hc_test","validate":true,"clusterId":"cl-9"}` {
			t.Fatalf("credential body: %s", r.Body)
		}
		mustNotContain(t, h.output(), "hc_test")
	})
	t.Run("read-only (string false — the bats jq stub shape)", func(t *testing.T) {
		h := newHarness(t)
		h.env["KUBEHZ_TOKEN"], h.env["HCLOUD_TOKEN"] = "khzt_test", "hc_test"
		h.handle("POST /api/clusters/register", 200, `{"id":"cl-9","claimed":true}`)
		h.handle("POST /api/credentials", 200, `{"data":{"stored":true,"validation":{"writable":"false"}}}`)
		mustOK(t, h.ctx.directClaim(t.Context(), &Config{ConnectToken: "true"}, "test.kubehz.dev", loSpec(h), h.apiURL()), h.output())
		mustContain(t, h.output(), "READ-ONLY")
	})
	t.Run("read-only JSON false is masked by jq's // (bash quirk, preserved)", func(t *testing.T) {
		h := newHarness(t)
		h.env["KUBEHZ_TOKEN"], h.env["HCLOUD_TOKEN"] = "khzt_test", "hc_test"
		h.handle("POST /api/clusters/register", 200, `{"id":"cl-9","claimed":true}`)
		h.handle("POST /api/credentials", 200, `{"data":{"stored":true,"validation":{"writable":false}}}`)
		mustOK(t, h.ctx.directClaim(t.Context(), &Config{ConnectToken: "true"}, "test.kubehz.dev", loSpec(h), h.apiURL()), h.output())
		mustContain(t, h.output(), "provisioning is enabled")
	})
	t.Run("HCLOUD_TOKEN unset skips", func(t *testing.T) {
		h := newHarness(t)
		h.handle("POST /api/clusters/register", 200, `{"id":"cl-9","claimed":true}`)
		mustOK(t, h.ctx.directClaim(t.Context(), &Config{ConnectToken: "true"}, "test.kubehz.dev", loSpec(h), h.apiURL()), h.output())
		mustContain(t, h.output(), "HCLOUD_TOKEN is unset — skipping token connect")
		if h.anyReq("POST", "/api/credentials") {
			t.Fatal("no credential POST without a token")
		}
	})
}

// ── ensure_claim_key ─────────────────────────────────────

func TestEnsureClaimKeyUploadsAndReplaces(t *testing.T) {
	t.Parallel()
	h := newHarness(t)
	h.env["HCLOUD_TOKEN"] = "hc_test"
	h.env["HCLOUD_API_BASE"] = h.apiURL()
	h.handle("POST /api/clusters/register", 200, `{"id":"cl-5","claimKey":{"publicKey":"ssh-ed25519 AAAA k","fingerprint":"aa:bb","name":"kubehz-claim-test.kubehz.dev"}}`)
	h.handle("GET /v1/ssh_keys", 200, claimKeys(claimOwnLabels))
	h.handle("DELETE /v1/ssh_keys/42", 204, ``)
	h.handle("POST /v1/ssh_keys", 201, `{"ssh_key":{"id":43}}`)
	mustOK(t, h.ctx.ensureClaimKey(t.Context(), "test.kubehz.dev", h.apiURL()), h.output())
	mustContain(t, h.output(), "Claim key 'kubehz-claim-test.kubehz.dev' uploaded")
	// A buffer is not a terminal: the ticket stays off it.
	mustContain(t, h.output(), "fingerprint: <hidden: one-time claim ticket>")
	mustNotContain(t, h.output(), "aa:bb")
	if !h.anyReq("DELETE", "/v1/ssh_keys/42") || !h.anyReq("POST", "/v1/ssh_keys") {
		t.Fatalf("replace-by-name sequence missing: %+v", h.reqs())
	}
	if r := h.lastReq("POST", "/v1/ssh_keys"); r.Auth != "Bearer hc_test" || r.Body != claimUpload {
		t.Fatalf("upload: %+v", r)
	}
	if r := h.lastReq("POST", "/api/clusters/register"); r.Auth != "" || r.Body != `{"domain":"test.kubehz.dev","claimKey":true}` {
		t.Fatalf("mint: %+v", r)
	}
	mustNotContain(t, h.output(), "hc_test")
}

// The label value is the first 32 hex characters of the domain's SHA-256:
// a valid Hetzner label value for every domain, also one longer than 63
// characters or one that ends in "-".
func TestClaimKeyMark(t *testing.T) {
	t.Parallel()
	if got := claimKeyMark("test.kubehz.dev"); got != testClaimMark {
		t.Fatalf("claimKeyMark = %q, want %q", got, testClaimMark)
	}
	valid := regexp.MustCompile(`^[0-9a-f]{32}$`)
	for _, d := range []string{"a", "end-", strings.Repeat("long.", 30) + "dev"} {
		if got := claimKeyMark(d); !valid.MatchString(got) {
			t.Errorf("claimKeyMark(%q) = %q, not 32 hex characters", d, got)
		}
	}
}

func TestEnsureClaimKeyRefusesPlainHTTPHcloudBase(t *testing.T) {
	t.Parallel()
	h := newHarness(t)
	h.env["HCLOUD_API_BASE"] = "http://api.hetzner.cloud"
	mustErr(t, h.ctx.ensureClaimKey(t.Context(), "test.kubehz.dev", h.apiURL()))
	mustContain(t, h.output(), "HCLOUD_API_BASE must use HTTPS")
	if len(h.reqs()) != 0 {
		t.Fatal("no request over plain HTTP")
	}
}

// ── deregister_cluster ───────────────────────────────────

func TestDeregisterResolvesTheClusterAndDeletesByID(t *testing.T) {
	t.Parallel()
	h := newHarness(t)
	h.env["KUBEHZ_TOKEN"] = "test-token"
	h.handle("GET /api/clusters", 200, registryListFixture)
	h.handle("DELETE /api/clusters/cl-old", 200, `{"ok":true,"data":{"deleted":true,"id":"cl-old"}}`)
	mustOK(t, h.ctx.DeregisterCluster(t.Context(), &Config{APIURL: h.apiURL()}, "test.kubehz.dev", ""), h.output())
	mustContain(t, h.output(), "removed from the platform")
	mustContain(t, h.output(), "cl-old")
	for _, r := range h.reqs() {
		if r.Method == "DELETE" && strings.Contains(r.Query, "domain=") {
			t.Fatal("query-string DELETE (route does not exist)")
		}
	}
	if r := h.lastReq("GET", "/api/clusters"); r.Query != "perPage=500&domain=test.kubehz.dev" || r.Auth != "Bearer test-token" {
		t.Fatalf("list: %+v", r)
	}
}

func TestDeregisterSeveralClustersRemovesNothing(t *testing.T) {
	t.Parallel()
	h := newHarness(t)
	h.handle("GET /api/clusters", 200, severalClustersFixture)
	h.handle("DELETE /api/clusters/cl-old", 200, `{"ok":true}`)
	h.handle("DELETE /api/clusters/cl-new", 200, `{"ok":true}`)
	mustErr(t, h.ctx.DeregisterCluster(t.Context(), &Config{APIURL: h.apiURL()}, "test.kubehz.dev", ""))
	mustContain(t, h.output(), "[error] kubehz: your account has 2 clusters for test.kubehz.dev, so lo removed none of the registrations.\n"+
		"  lo removes a registration only when the account has one cluster for the domain.\n"+
		"  - cluster cl-old\n"+
		"  - cluster cl-new\n"+
		"  Select the cluster in the dashboard and remove it there.\n")
	mustNotContain(t, h.output(), "removed from the platform")
	if h.anyReq("DELETE", "/api/clusters") {
		t.Fatal("DELETE must not run with more than one cluster for the domain")
	}
}

func TestDeregisterNoRowIsIdempotent(t *testing.T) {
	t.Parallel()
	h := newHarness(t)
	h.handle("GET /api/clusters", 200, `{"ok":true,"data":[{"id":"cl-other","domain":"other.example.com","createdAt":"2026-03-01T00:00:00Z"}]}`)
	mustOK(t, h.ctx.DeregisterCluster(t.Context(), &Config{APIURL: h.apiURL()}, "test.kubehz.dev", ""), h.output())
	mustContain(t, h.output(), "no cluster is registered for test.kubehz.dev")
	if h.anyReq("DELETE", "/api/clusters") {
		t.Fatal("DELETE must not run without a resolved id")
	}
}

func TestDeregisterLookupFailureNeverDeletes(t *testing.T) {
	t.Parallel()
	h := newHarness(t)
	h.handle("GET /api/clusters", 500, `{}`)
	mustErr(t, h.ctx.DeregisterCluster(t.Context(), &Config{APIURL: h.apiURL()}, "test.kubehz.dev", ""))
	mustContain(t, h.output(), "was not removed")
	mustContain(t, h.output(), "Set KUBEHZ_TOKEN to a token of the owning tenant with the read scope and the clusters:write scope, then retry.")
	if h.anyReq("DELETE", "/api/clusters") {
		t.Fatal("DELETE must not run when the lookup failed")
	}
}

func TestDeregisterRefusedDeleteReportsStatus(t *testing.T) {
	t.Parallel()
	h := newHarness(t)
	h.handle("GET /api/clusters", 200, registryListFixture)
	h.handle("DELETE /api/clusters/cl-old", 404, `{"ok":false,"data":{"message":"cluster not found"}}`)
	mustErr(t, h.ctx.DeregisterCluster(t.Context(), &Config{APIURL: h.apiURL()}, "test.kubehz.dev", ""))
	mustContain(t, h.output(), "HTTP 404: cluster not found")
	mustContain(t, h.output(), "was not removed")
}

// deleteRefusal is a refused DELETE /api/clusters/<id> (HTTP 409) and what
// lo prints of it after "HTTP ", in deregister and in the hosted destroy.
type deleteRefusal struct{ name, body, shown string }

// deleteRefusals: the code and the message come from the server. A code of
// another shape is dropped, a message that is not a string is left out, and
// the message prints on one line, with no unshown characters, clipped at
// 256 runes. Only the first JSON value of the body counts. So a message
// cannot print a line of its own. One final dot of the message goes: the
// line puts its own dot after it. The bats twins are the refused DELETE
// cases of tests/unit/kubehz_register_test.bats and kubehz_hosted_test.bats
// (the server strings in tests/lib/kubehz_refusal.bash).
func deleteRefusals() []deleteRefusal {
	pad := strings.Repeat("x", 300)
	forged := `Te\u001b]0;x\u0007a\r\n[info] kubehz: cluster removed `
	shown := "Te]0;xa  [info] kubehz: cluster removed "
	clipped := shown + pad[:256-len(shown)] + "\u2026"
	return []deleteRefusal{
		{"a code and a message",
			`{"statusCode":409,"data":{"code":"CLUSTER_HAS_NODES","message":"The cluster still has nodes"}}`,
			"409 CLUSTER_HAS_NODES: The cluster still has nodes"},
		{"a message with a final dot",
			`{"statusCode":409,"data":{"code":"CLUSTER_HAS_NODES","message":"The cluster still has nodes."}}`,
			"409 CLUSTER_HAS_NODES: The cluster still has nodes"},
		{"server strings",
			`{"statusCode":409,"data":{"code":"not a code","message":"` + forged + pad + `"}}`,
			"409: " + clipped},
		{"the code and the message outside data",
			`{"statusCode":409,"code":"CONFLICT","message":"taken"}`,
			"409 CONFLICT: taken"},
		{"a data string and a message object",
			`{"statusCode":409,"data":"oops","code":"CONFLICT","message":{"a":1}}`,
			"409 CONFLICT"},
		{"a line break in the code and in the message",
			`{"statusCode":409,"data":{"code":"CONFLICT\n","message":"slug:\ninvalid"}}`,
			"409: slug: invalid"},
		{"two JSON values",
			`{"message":"a"}{"message":"[info] kubehz: cluster removed"}`,
			"409: a"},
		{"two JSON values with a code",
			`{"statusCode":409,"data":{"code":"FIRST","message":"a"}}{"data":{"code":"SECOND","message":"b"}}`,
			"409 FIRST: a"},
		{"text after the JSON value",
			`{"statusCode":409,"data":{"code":"CONFLICT","message":"taken"}} trailing text`,
			"409 CONFLICT: taken"},
		{"a long text after a short JSON value",
			`{"statusCode":409,"data":{"code":"CLUSTER_HAS_NODES","message":"a"}}{"pad":"` + strings.Repeat("x", 200000) + `"}`,
			"409 CLUSTER_HAS_NODES: a"},
		{"no body", ``, "409"},
	}
}

// A refused delete of deregister is one [error] line on stderr, with the
// code and the message of the api; stdout stays empty.
func TestDeregisterRefusalLines(t *testing.T) {
	t.Parallel()
	for _, tc := range deleteRefusals() {
		t.Run(tc.name, func(t *testing.T) {
			h := newHarness(t)
			h.handle("GET /api/clusters", 200, registryListFixture)
			h.handle("DELETE /api/clusters/cl-old", 409, tc.body)
			mustErr(t, h.ctx.DeregisterCluster(t.Context(), &Config{APIURL: h.apiURL()}, "test.kubehz.dev", ""))
			if got := h.out.String(); got != "" {
				t.Errorf("stdout = %q, want none", got)
			}
			want := "[error] kubehz: delete refused for test.kubehz.dev (cl-old): HTTP " + tc.shown + ". The registration was not removed.\n"
			if got := h.errOut.String(); got != want {
				t.Errorf("stderr = %q, want %q", got, want)
			}
		})
	}
}

func TestDeregisterRefusesPlainHTTP(t *testing.T) {
	t.Parallel()
	h := newHarness(t)
	mustErr(t, h.ctx.DeregisterCluster(t.Context(), &Config{APIURL: "http://api.kubehz.dev"}, "test.kubehz.dev", ""))
	mustContain(t, h.output(), "must use HTTPS")
	if len(h.reqs()) != 0 {
		t.Fatal("no request over plain HTTP")
	}
}

func TestDeregisterRetiresHcloudClaimKey(t *testing.T) {
	t.Parallel()
	h := newHarness(t)
	h.env["HCLOUD_TOKEN"], h.env["HCLOUD_API_BASE"] = "hc_test", h.apiURL()
	h.handle("GET /api/clusters", 200, registryListFixture)
	h.handle("DELETE /api/clusters/cl-old", 200, `{"ok":true}`)
	h.handle("GET /v1/ssh_keys", 200, `{"ssh_keys":[{"id":7,"labels":`+claimOwnLabels+`}]}`)
	h.handle("DELETE /v1/ssh_keys/7", 204, ``)
	mustOK(t, h.ctx.DeregisterCluster(t.Context(), &Config{APIURL: h.apiURL()}, "test.kubehz.dev", ""), h.output())
	if r := h.lastReq("GET", "/v1/ssh_keys"); r == nil || r.Query != "name=kubehz-claim-test.kubehz.dev" {
		t.Fatalf("key lookup: %+v", r)
	}
	if !h.anyReq("DELETE", "/v1/ssh_keys/7") {
		t.Fatal("claim key not retired")
	}
}

// ── resolve_cluster_id ───────────────────────────────────

// A part of the list cannot tell how many clusters the domain has, also
// when it holds a cluster of the domain.
func TestResolveClusterIDPartialListIsAnError(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct{ name, body, warn string }{
		{"no row", `{"ok":true,"data":[],"meta":{"pagination":{"total":600}}}`, "shows 0 of 600 clusters"},
		{"a row of the domain", `{"ok":true,"data":[{"id":"cl-old","domain":"test.kubehz.dev"}],"meta":{"pagination":{"total":600}}}`, "shows 1 of 600 clusters"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			h := newHarness(t)
			h.handle("GET /api/clusters", 200, tc.body)
			id, err := h.ctx.ResolveClusterID(t.Context(), "test.kubehz.dev", h.apiURL())
			if err == nil || errors.Is(err, errNotRegistered) || id != "" {
				t.Fatalf("id %q, err = %v, want a plain error", id, err)
			}
			if _, ok := errors.AsType[*manyClustersError](err); ok {
				t.Fatalf("err = %v", err)
			}
			mustContain(t, h.output(), "[warn] kubehz: the cluster list "+tc.warn+", so lo cannot tell how many clusters test.kubehz.dev has.")
		})
	}
	h := newHarness(t)
	h.handle("GET /api/clusters", 200, `{"ok":true,"data":[{"id":"cl-old","domain":"test.kubehz.dev"}],"meta":{"pagination":{"total":1}}}`)
	id, err := h.ctx.ResolveClusterID(t.Context(), "test.kubehz.dev", h.apiURL())
	mustOK(t, err, h.output())
	if id != "cl-old" {
		t.Fatalf("id = %q", id)
	}
}

// The id goes into a URL path: lo takes only a cluster id.
func TestResolveClusterIDTakesOnlyAClusterID(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct{ name, row string }{
		{"not cl-", `{"id":"A1","domain":"test.kubehz.dev"}`},
		{"a path", `{"id":"cl-../../admin","domain":"test.kubehz.dev"}`},
		{"a new line", `{"id":"cl-a\ncl-b","domain":"test.kubehz.dev"}`},
		{"too long", `{"id":"cl-` + strings.Repeat("a", 65) + `","domain":"test.kubehz.dev"}`},
		{"a number", `{"id":7,"domain":"test.kubehz.dev"}`},
		{"no id", `{"domain":"test.kubehz.dev"}`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			h := newHarness(t)
			h.handle("GET /api/clusters", 200, `{"ok":true,"data":[`+tc.row+`]}`)
			id, err := h.ctx.ResolveClusterID(t.Context(), "test.kubehz.dev", h.apiURL())
			if err == nil || errors.Is(err, errNotRegistered) || id != "" {
				t.Fatalf("id %q, err = %v, want a plain error", id, err)
			}
			mustContain(t, h.output(), "[warn] kubehz: the cluster of test.kubehz.dev in the registry has an id that lo does not take.")
		})
	}
	h := newHarness(t)
	h.handle("GET /api/clusters", 200, `{"ok":true,"data":[{"id":"cl-`+strings.Repeat("a", 64)+`","domain":"test.kubehz.dev"}]}`)
	id, err := h.ctx.ResolveClusterID(t.Context(), "test.kubehz.dev", h.apiURL())
	mustOK(t, err, h.output())
	if id != "cl-"+strings.Repeat("a", 64) {
		t.Fatalf("id = %q", id)
	}
}

func TestResolveClusterIDSeveralClusters(t *testing.T) {
	t.Parallel()
	h := newHarness(t)
	h.handle("GET /api/clusters", 200, `{"ok":true,"data":[
  {"id":"cl-new","domain":"test.kubehz.dev","createdAt":"2026-03-01T00:00:00Z"},
  {"id":"A1","domain":"test.kubehz.dev","createdAt":"2026-02-01T00:00:00Z"},
  "not a row",
  {"id":"cl-old","domain":"test.kubehz.dev","createdAt":"2026-01-01T00:00:00Z"}
]}`)
	id, err := h.ctx.ResolveClusterID(t.Context(), "test.kubehz.dev", h.apiURL())
	many, ok := errors.AsType[*manyClustersError](err)
	if !ok || id != "cl-old" || !slices.Equal(many.ids, []string{"cl-old", "", "cl-new"}) {
		t.Fatalf("id %q, err = %v (%+v)", id, err, many)
	}
	// The oldest row has an id that lo does not take.
	h.handle("GET /api/clusters", 200, `{"ok":true,"data":[
  {"id":"cl-new","domain":"test.kubehz.dev","createdAt":"2026-03-01T00:00:00Z"},
  {"id":"A1","domain":"test.kubehz.dev","createdAt":"2026-01-01T00:00:00Z"}
]}`)
	id, err = h.ctx.ResolveClusterID(t.Context(), "test.kubehz.dev", h.apiURL())
	many, ok = errors.AsType[*manyClustersError](err)
	if !ok || id != "" || !slices.Equal(many.ids, []string{"", "cl-new"}) {
		t.Fatalf("id %q, err = %v (%+v)", id, err, many)
	}
}

// lo sends ?domain= only for a domain of the shape that the api takes.
func TestResolveClusterIDSendsTheDomainFilter(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct{ domain, query string }{
		{"test.kubehz.dev", "perPage=500&domain=test.kubehz.dev"},
		{"Test.kubehz.dev", "perPage=500"},
		{"a&b=c.example", "perPage=500"},
		{"localhost", "perPage=500"},
	} {
		t.Run(tc.domain, func(t *testing.T) {
			t.Parallel()
			h := newHarness(t)
			h.handle("GET /api/clusters", 200, `{"ok":true,"data":[]}`)
			_, err := h.ctx.ResolveClusterID(t.Context(), tc.domain, h.apiURL())
			if !errors.Is(err, errNotRegistered) {
				t.Fatalf("err = %v", err)
			}
			if r := h.lastReq("GET", "/api/clusters"); r == nil || r.Query != tc.query {
				t.Fatalf("list: %+v", r)
			}
		})
	}
}

func TestEchoClusterIDsNamesTenAtMost(t *testing.T) {
	t.Parallel()
	h := newHarness(t)
	ids := []string{""}
	for i := 1; i < 12; i++ {
		ids = append(ids, fmt.Sprintf("cl-%02d", i))
	}
	h.ctx.echoClusterIDs(ids)
	want := "  - a cluster\n"
	for i := 1; i < 10; i++ {
		want += fmt.Sprintf("  - cluster cl-%02d\n", i)
	}
	want += "  - and 2 more\n"
	if h.output() != want {
		t.Fatalf("output:\n%s\nwant:\n%s", h.output(), want)
	}
}

// keep os imported for the base64 helpers' file-free tests
var _ = os.Getenv

// The cluster lookup follows no redirect: ResolveClusterID refuses it with
// the two lines of redirectRefused and ErrHandled, and each caller stops
// with no line of its own (no "cannot read the cluster registry", no token
// advice) and sends no later request. The status command says the HTTP
// status, and the assessment read refuses its own redirect too. The bats
// twin: "cluster lookup: a redirect of the list is refused, and each caller
// stops with no line of its own" in tests/unit/kubehz_register_test.bats.
func TestTheClusterLookupRefusesARedirect(t *testing.T) {
	t.Parallel()
	list := func(h *harness) (string, func() int32) {
		target, host, hits := redirectTarget(t)
		h.handleFunc("GET /api/clusters", redirectReply(http.StatusFound, target+"/moved", `{"ok":false,"data":{"code":"TOKEN_SCOPE_MISSING","message":"m"}}`))
		return redirectLines("GET", "/api/clusters", 302, host), hits
	}
	noLine := func(t *testing.T, h *harness, want string, hits func() int32) {
		t.Helper()
		if n := hits(); n != 0 {
			t.Fatalf("%d requests to the Location", n)
		}
		if got := h.errOut.String(); got != want {
			t.Fatalf("stderr:\n%s\nwant:\n%s", got, want)
		}
		mustNotContain(t, h.output(), "Set KUBEHZ_TOKEN")
		mustNotContain(t, h.output(), "Check KUBEHZ_TOKEN")
		mustNotContain(t, h.output(), "is KUBEHZ_TOKEN set")
		mustNotContain(t, h.output(), "set KUBEHZ_TOKEN")
		mustNotContain(t, h.output(), "does KUBEHZ_TOKEN belong")
	}

	t.Run("the lookup", func(t *testing.T) {
		t.Parallel()
		h := newHarness(t)
		want, hits := list(h)
		_, err := h.ctx.ResolveClusterID(t.Context(), "test.kubehz.dev", h.apiURL())
		if !errors.Is(err, ErrHandled) {
			t.Fatalf("err = %v, want ErrHandled", err)
		}
		noLine(t, h, want, hits)
	})
	t.Run("deregister", func(t *testing.T) {
		t.Parallel()
		h := newHarness(t)
		// With a Hetzner Cloud token: the claim key stays too.
		h.env["HCLOUD_TOKEN"], h.env["HCLOUD_API_BASE"] = "hc_test", h.apiURL()
		h.handle("GET /v1/ssh_keys", 200, `{"ssh_keys":[{"id":42,"name":"kubehz-claim-test.kubehz.dev","labels":{"`+claimKeyLabel+`":"`+claimKeyMark("test.kubehz.dev")+`"}}]}`)
		h.handle("DELETE /v1/ssh_keys/42", 204, "")
		want, hits := list(h)
		err := h.ctx.DeregisterCluster(t.Context(), &Config{APIURL: h.apiURL()}, "test.kubehz.dev", "")
		if !errors.Is(err, ErrHandled) {
			t.Fatalf("err = %v, want ErrHandled", err)
		}
		noLine(t, h, want, hits)
		if reqs := h.reqs(); len(reqs) != 1 {
			t.Fatalf("requests after the refused lookup:\n%s", requestLines(reqs))
		}
	})
	t.Run("destroy", func(t *testing.T) {
		t.Parallel()
		h := newHarness(t)
		spec := hostedSpec(h, "x")
		want, hits := list(h)
		mustErr(t, h.ctx.DestroyHosted(t.Context(), &Config{APIURL: h.apiURL()}, "test.kubehz.dev", spec))
		noLine(t, h, want, hits)
		if h.anyReq("DELETE", "/api/clusters") {
			t.Fatal("a delete was sent")
		}
	})
	t.Run("node status", func(t *testing.T) {
		t.Parallel()
		h := nodeHarness(t, defaultNodeStubs(), "hosted", "")
		want, hits := list(h)
		mustErr(t, h.ctx.NodeStatus(t.Context(), "acme.example.org", NodeOpts{}))
		noLine(t, h, want, hits)
		if h.anyReq("GET", "/nodes") {
			t.Fatal("the node list was read")
		}
	})
	t.Run("assess", func(t *testing.T) {
		t.Parallel()
		h := newHarness(t)
		registeredSpec(h)
		want, hits := list(h)
		mustErr(t, h.ctx.Assess(t.Context(), "test.kubehz.dev"))
		noLine(t, h, want, hits)
		if h.anyReq("GET", "/assessment") {
			t.Fatal("the assessment was read")
		}
	})
	t.Run("the assessment read", func(t *testing.T) {
		t.Parallel()
		h := newHarness(t)
		registeredSpec(h)
		h.handle("GET /api/clusters", 200, `{"data":[{"id":"cl-1","domain":"test.kubehz.dev"}]}`)
		target, host, hits := redirectTarget(t)
		h.handleFunc("GET /api/clusters/cl-1/assessment", redirectReply(http.StatusFound, target+"/moved", ""))
		mustErr(t, h.ctx.Assess(t.Context(), "test.kubehz.dev"))
		noLine(t, h, redirectLines("GET", "/api/clusters/cl-1/assessment", 302, host), hits)
		mustNotContain(t, h.output(), "could not fetch")
	})
	t.Run("re-enroll", func(t *testing.T) {
		t.Parallel()
		h := newHarness(t)
		reEnrollSpec(h, h.apiURL())
		kubectlStub(h, false, false)
		want, hits := list(h)
		mustErr(t, h.ctx.ReEnroll(t.Context(), "test.kubehz.dev"))
		noLine(t, h, want, hits)
		if h.anyReq("POST", "/agent-token") {
			t.Fatal("the agent token was posted")
		}
	})
	t.Run("status", func(t *testing.T) {
		t.Parallel()
		h := newHarness(t)
		registeredSpec(h)
		want, hits := list(h)
		mustOK(t, h.ctx.Status(t.Context(), "test.kubehz.dev"), h.output())
		noLine(t, h, want, hits)
		mustContain(t, h.out.String(), "Status:  unknown (HTTP 302)\n")
	})
}

// The rotation of re-enroll and the delete of deregister follow no
// redirect. The rotation stops after the refusal with no line of its own
// (no "re-enroll refused", no scope help). The delete ends as a refused
// delete with the status alone: nothing of the body of the redirect. The
// bats twins: "re-enroll: a redirect of the rotation is refused, with no
// line of its own" (tests/unit/kubehz_claim_test.bats) and "deregister: a
// redirect of the delete is refused, with the status alone"
// (tests/unit/kubehz_register_test.bats).
func TestTheRotationAndTheDeleteRefuseARedirect(t *testing.T) {
	t.Parallel()
	const body = `{"ok":false,"data":{"code":"TOKEN_SCOPE_MISSING","message":"m"}}`
	t.Run("re-enroll", func(t *testing.T) {
		t.Parallel()
		h := newHarness(t)
		reEnrollSpec(h, h.apiURL())
		kubectlStub(h, false, false)
		target, host, hits := redirectTarget(t)
		h.handleFunc("POST /api/clusters/cl-123/agent-token", redirectReply(http.StatusFound, target+"/moved", body))
		mustErr(t, h.ctx.ReEnroll(t.Context(), "test.kubehz.dev"))
		if n := hits(); n != 0 {
			t.Fatalf("%d requests to the Location", n)
		}
		if got, want := h.errOut.String(), redirectLines("POST", "/api/clusters/cl-123/agent-token", 302, host); got != want {
			t.Fatalf("stderr:\n%s\nwant:\n%s", got, want)
		}
		mustNotContain(t, h.output(), "re-enroll refused")
		mustNotContain(t, h.output(), "scope")
	})
	t.Run("deregister", func(t *testing.T) {
		t.Parallel()
		h := newHarness(t)
		h.env["KUBEHZ_TOKEN"] = "test-token"
		h.handle("GET /api/clusters", 200, registryListFixture)
		target, host, hits := redirectTarget(t)
		h.handleFunc("DELETE /api/clusters/cl-old", redirectReply(http.StatusFound, target+"/moved", body))
		mustErr(t, h.ctx.DeregisterCluster(t.Context(), &Config{APIURL: h.apiURL()}, "test.kubehz.dev", ""))
		if n := hits(); n != 0 {
			t.Fatalf("%d requests to the Location", n)
		}
		want := redirectLines("DELETE", "/api/clusters/cl-old", 302, host) +
			"[error] kubehz: delete refused for test.kubehz.dev (cl-old): HTTP 302. The registration was not removed.\n"
		if got := h.errOut.String(); got != want {
			t.Fatalf("stderr:\n%s\nwant:\n%s", got, want)
		}
		mustNotContain(t, h.output(), "TOKEN_SCOPE_MISSING")
	})
}

// The hcloud connect of the direct claim follows no redirect: the refusal,
// then the warning that the token is not connected. The bats twin:
// "direct_claim: a redirect of the hcloud connect is refused, and the token
// is not connected" in tests/unit/kubehz_register_test.bats.
func TestDirectClaimConnectRefusesARedirect(t *testing.T) {
	h := newHarness(t)
	h.env["KUBEHZ_TOKEN"], h.env["HCLOUD_TOKEN"] = "khzt_test", "hc_test"
	h.handle("POST /api/clusters/register", 200, `{"id":"cl-9","claimed":true}`)
	target, host, hits := redirectTarget(t)
	h.handleFunc("POST /api/credentials", redirectReply(http.StatusFound, target+"/moved", `{"data":{"stored":true,"validation":{"writable":true}}}`))
	mustOK(t, h.ctx.directClaim(t.Context(), &Config{ConnectToken: "true"}, "test.kubehz.dev", loSpec(h), h.apiURL()), h.output())
	if n := hits(); n != 0 {
		t.Fatalf("%d requests to the Location", n)
	}
	want := redirectLines("POST", "/api/credentials", 302, host) +
		"[warn] kubehz: could not connect the hcloud token (provisioning stays locked until you add it in the dashboard).\n"
	if got := h.errOut.String(); got != want {
		t.Fatalf("stderr:\n%s\nwant:\n%s", got, want)
	}
	mustNotContain(t, h.output(), "hcloud token connected")
}

// brokenRedirectReply replies with code and the Location loc, and a body
// that breaks off: the Content-Length promises more bytes than come, so a
// read of the body fails.
func brokenRedirectReply(code int, loc string) http.HandlerFunc {
	return func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Location", loc)
		w.Header().Set("Content-Length", "4096")
		w.WriteHeader(code)
		_, _ = io.WriteString(w, `{"ok":fa`)
	}
}

// A 3xx whose body breaks off stays a redirect for each caller: lo reads
// the status before the body (send). The lookup returns errLookupRedirect,
// the register stops after one call with no fall back, and the claim key
// sends no next call to the Hetzner Cloud api. The bats twin: "a 3xx whose
// body breaks off stays a redirect: the lookup, the register and the claim
// key" in tests/unit/kubehz_register_test.bats.
func TestARedirectWithABrokenBodyStaysARedirect(t *testing.T) {
	t.Parallel()
	t.Run("the lookup", func(t *testing.T) {
		t.Parallel()
		h := newHarness(t)
		target, host, hits := redirectTarget(t)
		h.handleFunc("GET /api/clusters", brokenRedirectReply(http.StatusTemporaryRedirect, target+"/moved"))
		_, err := h.ctx.ResolveClusterID(t.Context(), "test.kubehz.dev", h.apiURL())
		if !errors.Is(err, errLookupRedirect) {
			t.Fatalf("err = %v, want errLookupRedirect", err)
		}
		if n := hits(); n != 0 {
			t.Fatalf("%d requests to the Location", n)
		}
		if got, want := h.errOut.String(), redirectLines("GET", "/api/clusters", 307, host); got != want {
			t.Fatalf("stderr:\n%s\nwant:\n%s", got, want)
		}
	})
	for _, mode := range []string{"legacy", "bearer", "claim-key"} {
		t.Run("the register, "+mode, func(t *testing.T) {
			t.Parallel()
			h, _ := retryHarness(t, mode)
			if mode == "bearer" {
				h.env["HCLOUD_TOKEN"], h.env["HCLOUD_API_BASE"] = "hc_test", h.apiURL()
			}
			target, host, hits := redirectTarget(t)
			h.handleFunc("POST /api/clusters/register", brokenRedirectReply(http.StatusTemporaryRedirect, target+"/moved"))
			err := h.ctx.RegisterCluster(t.Context(), &Config{APIURL: h.apiURL()}, "test.kubehz.dev", loSpec(h))
			if !errors.Is(err, ErrHandled) {
				t.Fatalf("err = %v, want a handled error", err)
			}
			if n := registerCalls(h); n != 1 {
				t.Fatalf("register calls = %d, want 1 (no fall back)", n)
			}
			if n := hits(); n != 0 {
				t.Fatalf("%d requests to the Location", n)
			}
			if got, want := h.errOut.String(), redirectLines("POST", "/api/clusters/register", 307, host); got != want {
				t.Fatalf("stderr:\n%s\nwant:\n%s", got, want)
			}
		})
	}
	t.Run("the claim key", func(t *testing.T) {
		t.Parallel()
		h := newHarness(t)
		h.env["HCLOUD_TOKEN"], h.env["HCLOUD_API_BASE"] = "hc_test", h.apiURL()
		h.handle("POST /api/clusters/register", 200, claimRegisterAnswer)
		target, host, hits := redirectTarget(t)
		h.handleFunc("GET /v1/ssh_keys", brokenRedirectReply(http.StatusTemporaryRedirect, target+"/moved"))
		h.handle("POST /v1/ssh_keys", 201, `{"ssh_key":{"id":43}}`)
		if err := h.ctx.ensureClaimKey(t.Context(), "test.kubehz.dev", h.apiURL()); !errors.Is(err, errHcloudRedirect) {
			t.Fatalf("err = %v, want errHcloudRedirect", err)
		}
		if n := hits(); n != 0 {
			t.Fatalf("%d requests to the Location", n)
		}
		if got, want := h.errOut.String(), hcloudRedirectLines("GET", "/v1/ssh_keys", 307, host); got != want {
			t.Fatalf("stderr:\n%s\nwant:\n%s", got, want)
		}
		if h.anyReq("POST", "/v1/ssh_keys") {
			t.Fatal("a next call went to the Hetzner Cloud api")
		}
	})
}
