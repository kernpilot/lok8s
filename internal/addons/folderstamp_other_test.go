//go:build !linux

package addons

// folderstamp_other_test.go: folderStamp without the ctime and the inodes
// of Linux. The modification time of the folder still shows a file that lo
// makes and removes again.

import (
	"fmt"
	"os"
	"testing"
)

// folderStamp returns the modification time of dir, in nanoseconds, and
// the name of each entry of dir. Call agedFolder first.
func folderStamp(t *testing.T, dir string) string {
	t.Helper()
	info, err := os.Stat(dir)
	if err != nil {
		t.Fatal(err)
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	names := make([]string, 0, len(entries))
	for _, e := range entries {
		names = append(names, e.Name())
	}
	return fmt.Sprintf("mtime %d entries %q", info.ModTime().UnixNano(), names)
}
