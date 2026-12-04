package submodules

import (
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

// The records of git status --porcelain=v2 for a gitlink that is not a
// plain change (statusCases holds them as text): a merge conflict (type
// u), a rename (type 2, with the old path in the next field) and a staged
// removal (type 1 with D in X). Each case makes the record with the real
// git, checks that the status of the check prints it, and then that the
// check names the submodule as not at the pinned commit.
func TestCheckReadsEachGitlinkRecordWithTheRealGit(t *testing.T) {
	for _, tc := range []struct {
		name   string
		setup  func(t *testing.T, f fixture)
		record string // the start of the status record of the gitlink
		want   []Off
	}{
		{"a merge conflict of the gitlink", func(t *testing.T, f fixture) {
			lib := filepath.Join(f.proj, "lib")
			pin := strings.TrimSpace(git(t, f.proj, "rev-parse", "HEAD:lib"))
			git(t, f.proj, "checkout", "-q", "-b", "other")
			commitIn(t, lib, "other.yaml")
			git(t, f.proj, "add", "lib")
			git(t, f.proj, "commit", "-q", "-m", "other")
			git(t, f.proj, "checkout", "-q", "main")
			git(t, lib, "checkout", "-q", pin)
			commitIn(t, lib, "main.yaml")
			git(t, f.proj, "add", "lib")
			git(t, f.proj, "commit", "-q", "-m", "main")
			cmd := exec.Command("git", "merge", "-q", "other")
			cmd.Dir = f.proj
			if out, err := cmd.CombinedOutput(); err == nil {
				t.Fatalf("the merge of two commits of lib that do not follow each other did not stop on a conflict:\n%s", out)
			}
		}, "u UU S", []Off{{Path: "lib", Moved: true}}},
		{"a rename of the gitlink", func(t *testing.T, f fixture) {
			if err := os.Mkdir(filepath.Join(f.proj, "apps"), 0o755); err != nil {
				t.Fatal(err)
			}
			git(t, f.proj, "mv", "lib", "apps/lib")
		}, "2 R. S", []Off{{Path: "apps/lib", Moved: true}}},
		{"a staged removal of the gitlink", func(t *testing.T, f fixture) {
			git(t, f.proj, "rm", "-q", "--cached", "lib")
		}, "1 D. S", []Off{{Path: "lib", Moved: true}}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			hermeticGit(t)
			f := newFixture(t)
			tc.setup(t, f)
			status := git(t, f.proj, "status", "--porcelain=v2", "-z", "--ignore-submodules=dirty", "--untracked-files=no")
			if !strings.HasPrefix(status, tc.record) && !strings.Contains(status, "\x00"+tc.record) {
				t.Fatalf("git status prints no record that starts with %q:\n%q", tc.record, status)
			}
			if got, want := realCheck(t, f.proj), checked(t, f.proj, tc.want...); !reflect.DeepEqual(got, want) {
				t.Errorf("Check = %+v, want %+v\ngit status:\n%q", got, want, status)
			}
		})
	}
}
