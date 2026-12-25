package kubehz

// redirect_test.go covers redirectHost, the host that the refusal of a
// redirect shows.

import (
	"os"
	"path/filepath"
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
