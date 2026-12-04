//go:build linux

package addons

// folderstamp_linux_test.go: the stamp of a folder that a test watches for
// writes (folderStamp). A file that lo makes in the folder and removes
// again before it returns leaves no entry, but it changes the modification
// time and the change time (ctime) of the folder. The stamp holds both, in
// nanoseconds, and the inode of each entry.

import (
	"fmt"
	"os"
	"sort"
	"syscall"
	"testing"
)

// folderStamp returns the modification time and the ctime of dir, in
// nanoseconds, and the inode and the name of each entry of dir. Call
// agedFolder first: then a write in the folder moves the modification time
// to now, also when the clock of the kernel has not ticked since.
func folderStamp(t *testing.T, dir string) string {
	t.Helper()
	var st syscall.Stat_t
	if err := syscall.Stat(dir, &st); err != nil {
		t.Fatal(err)
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	inodes := make([]string, 0, len(entries))
	for _, e := range entries {
		info, err := e.Info()
		if err != nil {
			t.Fatal(err)
		}
		ino := uint64(0)
		if s, ok := info.Sys().(*syscall.Stat_t); ok {
			ino = s.Ino
		}
		inodes = append(inodes, fmt.Sprintf("%d %s", ino, e.Name()))
	}
	sort.Strings(inodes)
	return fmt.Sprintf("mtime %d.%09d ctime %d.%09d entries %q",
		st.Mtim.Sec, st.Mtim.Nsec, st.Ctim.Sec, st.Ctim.Nsec, inodes)
}
