package fsutil

import (
	"net"
	"os"
	"path/filepath"
	"testing"
)

func TestPredicates(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	file := filepath.Join(dir, "f")
	if err := os.WriteFile(file, []byte("x"), 0o644); err != nil {
		t.Fatal(err)
	}
	sub := filepath.Join(dir, "d")
	if err := os.Mkdir(sub, 0o755); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(dir, "l")
	if err := os.Symlink(file, link); err != nil {
		t.Fatal(err)
	}
	sock := filepath.Join(dir, "s")
	ln, err := net.Listen("unix", sock)
	if err != nil {
		t.Skipf("unix socket: %v", err)
	}
	defer ln.Close()
	missing := filepath.Join(dir, "missing")

	rows := []struct {
		path                                     string
		fileExists, isRegular, dirExists, exists bool
	}{
		{file, true, true, false, true},
		{link, true, true, false, true}, // Stat follows the link
		{sub, false, false, true, true},
		{sock, true, false, false, true}, // the two file flavours differ here
		{missing, false, false, false, false},
	}
	for _, r := range rows {
		name := filepath.Base(r.path)
		if got := FileExists(r.path); got != r.fileExists {
			t.Errorf("FileExists(%s) = %v", name, got)
		}
		if got := IsRegular(r.path); got != r.isRegular {
			t.Errorf("IsRegular(%s) = %v", name, got)
		}
		if got := DirExists(r.path); got != r.dirExists {
			t.Errorf("DirExists(%s) = %v", name, got)
		}
		if got := Exists(r.path); got != r.exists {
			t.Errorf("Exists(%s) = %v", name, got)
		}
	}
}

// HasControlChar is true for U+0000 to U+001F and U+007F to U+009F only: a
// character above them (an accented letter, a no-break space) is a plain
// path. The class is of code points, not of bytes: the UTF-8 form of the euro
// sign (e2 82 ac) and of an emoji (f0 9f 98 80) holds bytes in 0x80 to 0x9f,
// and neither is a control character.
func TestHasControlChar(t *testing.T) {
	t.Parallel()
	rows := []struct {
		path string
		want bool
	}{
		{"values/dev.yaml", false},
		{"caf\u00e9\u00a0listed.yaml", false},
		{"a b.yaml", false},
		{"price-\u20ac.yaml", false},
		{"\U0001F600.yaml", false},
		{"a\x00b", true},
		{"a\nb.yaml", true},
		{"a\tb.yaml", true},
		{"a\x1fb", true},
		{"a\u007fb", true},
		{"a\u0085b", true},
		{"a\u009fb", true},
	}
	for _, r := range rows {
		if got := HasControlChar(r.path); got != r.want {
			t.Errorf("HasControlChar(%q) = %v, want %v", r.path, got, r.want)
		}
	}
}
