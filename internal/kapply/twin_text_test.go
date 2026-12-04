package kapply

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The bash tree prints the same fixed line as UncheckedImmutableText
// (utils/kapply.sh): the scheduler parks an entry on the text of its
// stderr, and the tests of both trees look for this line.
func TestUncheckedImmutableTextMatchesTheBashTwin(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", ".lok8s", "utils", "kapply.sh"))
	if err != nil {
		t.Fatal(err)
	}
	want := `warn "` + UncheckedImmutableText + `"`
	if n := strings.Count(string(raw), want); n != 1 {
		t.Errorf("utils/kapply.sh holds the line %q %d times, want once", want, n)
	}
}
