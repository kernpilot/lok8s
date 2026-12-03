package cli

// submodules_test.go: the --allow-unpinned-submodules flag of `lo bootstrap`
// and `lo provision`, and the [warn] line of `lo build` (the check itself:
// internal/submodules and internal/bootstrap).

import (
	"bytes"
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/spf13/cobra"

	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/testutil"
)

// The flag reaches the engine on a full provision too (it is not in the
// list of the flags that need --bootstrap), and is off by default.
func TestAllowUnpinnedSubmodulesReachesTheEngineOptions(t *testing.T) {
	for _, tc := range []struct {
		name          string
		argv          []string
		bootstrapOnly bool
		want          bool
	}{
		{"a full provision with the flag", []string{"--allow-unpinned-submodules"}, false, true},
		{"a bootstrap with the flag", []string{"--allow-unpinned-submodules"}, true, true},
		{"a dry run with the flag", []string{"--dry-run", "--allow-unpinned-submodules"}, true, true},
		{"no flag", nil, true, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var f bootstrapModeFlags
			cmd := &cobra.Command{Use: "test"}
			f.bind(cmd)
			if err := cmd.ParseFlags(tc.argv); err != nil {
				t.Fatal(err)
			}
			var stderr bytes.Buffer
			opts, err := f.options(&stderr, tc.bootstrapOnly, false)
			if err != nil || opts.AllowUnpinnedSubmodules != tc.want {
				t.Errorf("options: err=%v AllowUnpinnedSubmodules=%v, want %v (stderr %q)", err, opts.AllowUnpinnedSubmodules, tc.want, stderr.String())
			}
		})
	}
}

func TestBootstrapAndProvisionHaveTheFlag(t *testing.T) {
	p := synthProject(t)
	root := NewRoot(p)
	for _, name := range []string{"bootstrap", "provision"} {
		cmd, _, err := root.Find([]string{name})
		if err != nil {
			t.Fatal(err)
		}
		if cmd.Flags().Lookup("allow-unpinned-submodules") == nil {
			t.Errorf("lo %s has no --allow-unpinned-submodules", name)
		}
	}
}

// buildGit answers the git status of the check with out and err.
type buildGit struct {
	calls int
	out   string
	err   error
}

func (g *buildGit) Run(_ context.Context, c execx.Cmd) error {
	g.calls++
	if c.Stdout != nil {
		fmt.Fprint(c.Stdout, g.out)
	}
	return g.err
}

type exitCodeErr int

func (e exitCodeErr) Error() string { return "exit status" }
func (e exitCodeErr) ExitCode() int { return int(e) }

func TestBuildWarnsOnceForTheSubmodulesThatAreOff(t *testing.T) {
	dir := t.TempDir()
	if err := os.Mkdir(filepath.Join(dir, ".git"), 0o755); err != nil {
		t.Fatal(err)
	}
	testutil.WriteFile(t, filepath.Join(dir, ".gitmodules"), "[submodule \"lib\"]\n\tpath = lib\n\turl = ../lib\n")
	h := strings.Repeat("a", 40)
	twoOff := "1 .M N... 100644 100644 100644 " + h + " " + h + " kustomization.yaml\n" +
		"1 .M SC.. 160000 160000 160000 " + h + " " + h + " lib\n" +
		"1 .M S.MU 160000 160000 160000 " + h + " " + h + " apps/lib2\n"
	for _, tc := range []struct {
		name string
		git  *buildGit
		want string
	}{
		{"two submodules off", &buildGit{out: twoOff},
			"[warn] lo build: the build renders submodules that are not at the commit that the project pins, or that have changes: lib (not at the pinned commit); apps/lib2 (uncommitted changes, untracked files)\n"},
		{"a failed git", &buildGit{out: twoOff, err: exitCodeErr(128)},
			"[warn] lo build: lo cannot check the submodules (git exited 128)\n"},
		{"all submodules at their pins", &buildGit{out: "? clusters/\n"}, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var stderr bytes.Buffer
			warnSubmodules(t.Context(), tc.git, dir, &stderr)
			if stderr.String() != tc.want || tc.git.calls != 1 {
				t.Errorf("stderr = %q after %d git calls, want %q after 1", stderr.String(), tc.git.calls, tc.want)
			}
		})
	}
	t.Run("a cancelled build", func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		cancel()
		var stderr bytes.Buffer
		warnSubmodules(ctx, &buildGit{out: twoOff}, dir, &stderr)
		if stderr.Len() != 0 {
			t.Errorf("stderr = %q, want empty", stderr.String())
		}
	})
}
