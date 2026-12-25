package kubehz

// redirect_test.go covers redirectHost, the host that the refusal of a
// redirect shows, and the calls of the package that can follow a
// redirect.

import (
	"go/ast"
	"go/parser"
	"go/token"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/testutil"
)

// TestRedirectHost runs the cases of
// tests/fixtures/kubehz-redirect-host/cases.tsv: a Location, a tab, and the
// host that the message shows ("-": "an unknown address"), for a request
// to https://api.example.test/api/x. Also an authority of 260 and of 261
// bytes, and no Location. The bats twin reads the same file: "redirect_host:
// the host that a Location names, or none, as in the Go twin" in
// tests/unit/kubehz_shared_test.bats.
func TestRedirectHost(t *testing.T) {
	t.Parallel()
	raw, err := os.ReadFile(filepath.Join(testutil.RepoRoot(t), "tests", "fixtures", "kubehz-redirect-host", "cases.tsv"))
	if err != nil {
		t.Fatal(err)
	}
	n := 0
	for line := range strings.Lines(string(raw)) {
		loc, want, ok := strings.Cut(strings.TrimSuffix(line, "\n"), "\t")
		if !ok {
			t.Fatalf("a line with no tab: %q", line)
		}
		if want == "-" {
			want = ""
		}
		n++
		if got := redirectHost("https://api.example.test/api/x", loc); got != want {
			t.Errorf("redirectHost(%q) = %q, want %q", loc, got, want)
		}
	}
	if n < 20 {
		t.Fatalf("%d cases, want 20 or more", n)
	}
	long := strings.Repeat("a", 260)
	if got := redirectHost("https://api.example.test/x", "https://"+long+"/x"); got != long {
		t.Errorf("260 bytes: %q", got)
	}
	if got := redirectHost("https://api.example.test/x", "https://"+long+"a/x"); got != "" {
		t.Errorf("261 bytes: %q", got)
	}
	if got := redirectHost("https://api.example.test/x", ""); got != "" {
		t.Errorf("no Location: %q", got)
	}
}

// movesHosted is the reason of each call of a hosted cluster: the next
// commit moves it to requestNoRedirect or requestSentNoRedirect.
const movesHosted = "a call of a hosted cluster: the next commit moves it"

// movesNext is the reason of each call that the second change of #632
// moves to requestNoRedirect or requestSentNoRedirect.
const movesNext = "a call of the register, claim, status, assess, re-enroll or deregister flow: the second change of #632 moves it"

// followSites are the calls of the package that can follow a redirect, as
// "<function> <callee>", and why each is still here. A call can follow a
// redirect when it sends with http.Client.Do (a call of Do, or Do as a
// value): request and requestSent send with it, and fetch, fetchStatus and
// registerPost run request. requestNoRedirect and requestSentNoRedirect
// send with the RoundTrip of the transport, which follows none. The bash
// twin is the allowlist of tests/unit/kubehz_no_redirect_test.bats.
var followSites = map[string]string{
	"request Do":          "a helper that follows a redirect",
	"requestSent Do":      "a helper that follows a redirect",
	"fetch request":       "a helper that follows a redirect",
	"fetchStatus request": "a helper that follows a redirect",
	"registerPost fetch":  "a helper that follows a redirect",
	"agentCall Do":        "the client of the agent commands: its CheckRedirect follows none",
	"tokenAttempt Do":     "the token client of the agent key: its CheckRedirect follows none",
	"fetchSnapshot fetch": "a presigned https URL of a handover snapshot, with no token",

	"Assess fetch":                  movesNext,
	"DeregisterCluster fetch":       movesNext,
	"DeregisterCluster fetchStatus": movesNext,
	"directClaim fetch":             movesNext,
	"directClaim registerPost":      movesNext,
	"ensureClaimKey fetch":          movesNext,
	"ensureClaimKey registerPost":   movesNext,
	"findOwnClaimKey fetch":         movesNext,
	"ReEnroll fetchStatus":          movesNext,
	"registerCluster registerPost":  movesNext,
	"ResolveClusterID fetch":        movesNext,
	"statusReport fetchStatus":      movesNext,
	"liveStatus fetch":              movesHosted,
	"ProvisionHosted requestSent":   movesHosted,
	"hostedKubeconfig fetchStatus":  movesHosted,
	"hostedListed fetchStatus":      movesHosted,
	"DestroyHosted fetchStatus":     movesHosted,
}

// Each call of the package that can follow a redirect is an entry of
// followSites, and each entry is such a call. A new call with the token
// sends with requestNoRedirect or requestSentNoRedirect.
func TestRedirectFollowingCallSites(t *testing.T) {
	t.Parallel()
	sites, values := followCallSitesIn(t, ".")
	if len(sites) == 0 {
		t.Fatal("no call found: followCallSitesIn is broken")
	}
	for _, v := range values {
		t.Errorf("%s: a helper that follows a redirect, used as a value: call it in a function", v)
	}
	seen := map[string]bool{}
	for _, s := range sites {
		seen[s] = true
		if _, ok := followSites[s]; !ok {
			t.Errorf("%s can follow a redirect: send with requestNoRedirect or requestSentNoRedirect, or name the call in followSites with the reason", s)
		}
	}
	for s := range followSites {
		if !seen[s] {
			t.Errorf("followSites: no call %q in the package: remove the entry", s)
		}
	}
}

// followCallSitesIn on a fixture: each call shape, with its function, and
// a helper used as a value.
func TestRedirectFollowingCallSitesFixture(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	src := "package x\n\n" +
		"func (c *C) one() { _, _ = c.fetch(nil, \"GET\", \"u\", bearer{}, nil) }\n" +
		"func (c *C) two() { go func() { _, _ = c.fetchStatus(nil, \"GET\", \"u\", bearer{}, nil) }() }\n" +
		"func (c *C) three() { _, _ = c.send(nil, c.httpClient().Do, \"GET\", \"u\", bearer{}, nil) }\n" +
		"func four(cl *http.Client, r *http.Request) { _, _ = cl.Do(r) }\n" +
		"func (c *C) five() { f := c.request; _ = f }\n" +
		"func (c *C) six() { _, _ = c.requestNoRedirect(nil, \"GET\", \"u\", bearer{}, nil) }\n"
	if err := os.WriteFile(filepath.Join(dir, "x.go"), []byte(src), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "x_test.go"), []byte("package x\n\nfunc t(c *C) { c.fetch() }\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	sites, values := followCallSitesIn(t, dir)
	if got, want := strings.Join(sites, "|"), "four Do|one fetch|three Do|two fetchStatus"; got != want {
		t.Errorf("sites\n%s\nwant\n%s", got, want)
	}
	if got, want := strings.Join(values, "|"), "five request"; got != want {
		t.Errorf("values\n%s\nwant\n%s", got, want)
	}
}

// followNames are the helpers that follow a redirect.
var followNames = map[string]bool{"request": true, "requestSent": true, "fetch": true, "fetchStatus": true, "registerPost": true}

// followCallSitesIn lists, for the non-test Go files of dir, each call of
// a helper of followNames and each Do (a call or a method value), as
// "<function> <name>". A call in a closure counts for the function that
// holds it. values holds each use of a helper of followNames that is not a
// call. The match is by name, not by type.
func followCallSitesIn(t *testing.T, dir string) (sites, values []string) {
	t.Helper()
	fset := token.NewFileSet()
	files, err := filepath.Glob(filepath.Join(dir, "*.go"))
	if err != nil {
		t.Fatal(err)
	}
	for _, f := range files {
		if strings.HasSuffix(f, "_test.go") {
			continue
		}
		file, err := parser.ParseFile(fset, f, nil, 0)
		if err != nil {
			t.Fatal(err)
		}
		for _, d := range file.Decls {
			fd, ok := d.(*ast.FuncDecl)
			if !ok || fd.Body == nil {
				continue
			}
			called := map[*ast.Ident]bool{}
			ast.Inspect(fd.Body, func(n ast.Node) bool {
				switch n := n.(type) {
				case *ast.CallExpr:
					// ast.Inspect visits the call before its callee.
					if id := calleeIdent(n); id != nil && followNames[id.Name] {
						called[id] = true
						sites = append(sites, fd.Name.Name+" "+id.Name)
					}
				case *ast.SelectorExpr:
					if n.Sel.Name == "Do" {
						sites = append(sites, fd.Name.Name+" Do")
					}
				case *ast.Ident:
					if followNames[n.Name] && !called[n] {
						values = append(values, fd.Name.Name+" "+n.Name)
					}
				}
				return true
			})
		}
	}
	sort.Strings(sites)
	sort.Strings(values)
	return sites, values
}
