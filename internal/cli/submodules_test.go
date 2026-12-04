package cli

// submodules_test.go: the --allow-unpinned-submodules flag of `lo bootstrap`,
// `lo provision`, `lo up` and `lo recover`, and the [warn] line of `lo
// build` (the check itself: internal/submodules and internal/bootstrap).

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/spf13/cobra"

	"github.com/kernpilot/lok8s/internal/config"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/recover"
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

// lo recover gives --allow-unpinned-submodules to the Runner, which runs
// the check before the rebuild and passes the flag to the provision. It is
// off without the flag. runRecover stands in for Runner.Run: nothing runs.
func TestRecoverGivesTheFlagToTheRunner(t *testing.T) {
	p := synthProject(t)
	t.Setenv("DOMAIN_NAME", "")
	old := runRecover
	t.Cleanup(func() { runRecover = old })
	for _, tc := range []struct {
		argv []string
		want bool
	}{
		{[]string{"recover", "--allow-unpinned-submodules", "sub.cloud"}, true},
		{[]string{"recover", "--dry-run", "sub.cloud", "--allow-unpinned-submodules"}, true},
		{[]string{"recover", "sub.cloud"}, false},
	} {
		var got *recover.Runner
		var domain string
		runRecover = func(_ context.Context, r *recover.Runner, d string, _, _ bool) error {
			got, domain = r, d
			return nil
		}
		root := NewRoot(p)
		var out, errOut bytes.Buffer
		root.SetOut(&out)
		root.SetErr(&errOut)
		root.SetArgs(tc.argv)
		if err := root.Execute(); err != nil {
			t.Fatalf("lo %s: %v\n%s", strings.Join(tc.argv, " "), err, errOut.String())
		}
		if got == nil || domain != "sub.cloud" || got.AllowUnpinnedSubmodules != tc.want {
			t.Errorf("lo %s: Runner %+v for %q, want AllowUnpinnedSubmodules %t for sub.cloud", strings.Join(tc.argv, " "), got, domain, tc.want)
		}
	}
}

func TestBootstrapProvisionAndUpHaveTheFlag(t *testing.T) {
	p := synthProject(t)
	root := NewRoot(p)
	for _, name := range []string{"bootstrap", "provision", "up"} {
		cmd, _, err := root.Find([]string{name})
		if err != nil {
			t.Fatal(err)
		}
		if cmd.Flags().Lookup("allow-unpinned-submodules") == nil {
			t.Errorf("lo %s has no --allow-unpinned-submodules", name)
		}
	}
}

var (
	fakeOID = strings.Repeat("a", 40)
	// libMoved is the status of a project whose submodule lib has another
	// commit, and of a changed file of the project (which does not count).
	libMoved = []string{
		"1 .M N... 100644 100644 100644 " + fakeOID + " " + fakeOID + " kustomization.yaml",
		"1 .M SC.. 160000 160000 160000 " + fakeOID + " " + fakeOID + " lib",
	}
	libLink = "H 160000 " + fakeOID + " 0\tlib"
)

// checkCalls is the number of git calls of a full check of a checkout with n
// gitlinks in its index, each one a submodule with no submodules of its own:
// two in the checkout (status, ls-files --stage) and five in each submodule
// (rev-parse, status, ls-files --stage and the two ls-files --others calls).
func checkCalls(n int) int { return 2 + 5*n }

// gitCheckout makes the project directory of p a git checkout (a .git
// directory and a .gitmodules file) with an initialised submodule lib, and
// returns the physical path of the project.
func gitCheckout(t *testing.T, p *config.Paths) string {
	t.Helper()
	base, err := filepath.EvalSymlinks(p.Base)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(base, ".git"), 0o755); err != nil {
		t.Fatal(err)
	}
	testutil.WriteFile(t, filepath.Join(base, ".gitmodules"), "[submodule \"lib\"]\n\tpath = lib\n\turl = ../lib\n")
	testutil.WriteFile(t, filepath.Join(base, "lib", ".git"), "gitdir: x\n")
	return base
}

// answerGit answers the git calls of the check in each repository (-C
// <dir> --git-dir=<x> --work-tree=<y> <command> ...): the fields of status
// and of ls-files --stage for the project base, the pin of libLink for
// rev-parse HEAD, no checkout that holds the repository for rev-parse
// --show-superproject-working-tree, and nothing for the other calls. It
// fails every call that the check does not make.
func answerGit(base string, status, ls []string) func(c execx.Cmd) error {
	return func(c execx.Cmd) error {
		i := slices.Index(c.Args, "-C")
		if c.Name != "git" || i < 0 || len(c.Args) < i+5 {
			return errors.New("no exec under test")
		}
		var fields []string
		switch command, top := c.Args[i+4], c.Args[i+1] == base; {
		case command == "rev-parse" && slices.Contains(c.Args, "--show-superproject-working-tree"):
			return nil
		case command == "rev-parse":
			fmt.Fprintln(c.Stdout, fakeOID)
			return nil
		case command == "ls-files" && slices.Contains(c.Args, "--others"):
		case command == "ls-files":
			if top {
				fields = ls
			}
		case command == "status":
			if top {
				fields = status
			}
		default:
			return fmt.Errorf("a git call that the check does not make: %q", c.Args)
		}
		for _, f := range fields {
			fmt.Fprint(c.Stdout, f+"\x00")
		}
		return nil
	}
}

// `lo provision` and `lo up` check the submodules of the project before the
// real-infrastructure gate: without the flag the run stops
// there with [error] lines; with the flag the lines are [warn] lines and
// the run goes on to the gate (which refuses non-interactively). The flag
// must reach the hooks of the real dispatcher.
func TestProvisionAndUpCheckTheSubmodulesBeforeTheGate(t *testing.T) {
	for _, tc := range []struct {
		name string
		argv []string
		flag bool
	}{
		{"provision", []string{"provision", "--domain", "sub.cloud"}, false},
		{"provision with the flag", []string{"provision", "--domain", "sub.cloud", "--allow-unpinned-submodules"}, true},
		{"up", []string{"up", "--domain", "sub.cloud"}, false},
		{"up with the flag", []string{"up", "--domain", "sub.cloud", "--allow-unpinned-submodules"}, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			p, r, exits := orchestrateProject(t)
			base := gitCheckout(t, p)
			testutil.WriteFile(t, filepath.Join(p.Lok8s, "addons", "testcni", "chart.yaml"),
				"apiVersion: khelm.mgoltzsche.github.com/v2\nkind: ChartRenderer\nmetadata:\n  name: testcni\n")
			testutil.WriteFile(t, filepath.Join(p.Clusters, "sub.cloud", "cluster.lok8s.yaml"),
				"kind: KubeOne\nmetadata:\n  name: sub\nspec:\n  kubernetes:\n    version: \"1.31.0\"\n  bootstrap:\n    - testcni\n")
			r.handler = answerGit(base, libMoved, []string{libLink})
			_, stderr, err := runLo(t, NewRoot(p), tc.argv...)
			if tc.flag {
				for _, want := range []string{
					"[warn] bootstrap: submodule lib: not at the pinned commit\n",
					"[warn] bootstrap: lo renders these submodules as they are on disk (--allow-unpinned-submodules)\n",
					"real infrastructure",
				} {
					if !strings.Contains(stderr, want) {
						t.Errorf("stderr misses %q:\n%s", want, stderr)
					}
				}
				if len(*exits) != 1 || (*exits)[0] != 3 {
					t.Errorf("exits = %v, want the decline of the gate (3)", *exits)
				}
				return
			}
			if !errors.Is(err, ErrHandled) || len(*exits) != 0 {
				t.Errorf("err = %v, exits = %v, want the refusal (handled, no exit)", err, *exits)
			}
			for _, want := range []string{
				"[error] bootstrap: submodule lib: not at the pinned commit\n",
				"[error] bootstrap: 1 submodule(s) of the project are not at the commit that the project pins",
			} {
				if !strings.Contains(stderr, want) {
					t.Errorf("stderr misses %q:\n%s", want, stderr)
				}
			}
			if strings.Contains(stderr, "real infrastructure") {
				t.Errorf("the gate ran after the refusal:\n%s", stderr)
			}
		})
	}
}

func TestBuildWarnsOnceForTheSubmodulesThatAreOff(t *testing.T) {
	p := synthProject(t)
	base := gitCheckout(t, p)
	twoOff := append(append([]string{}, libMoved...), "1 M. S... 160000 160000 160000 "+fakeOID+" "+fakeOID+" apps/lib2")
	// The index holds one gitlink (lib). apps/lib2 is only a line of the
	// status (a staged removal): the check reads no repository there.
	links := []string{libLink}
	for _, tc := range []struct {
		name   string
		git    func(c execx.Cmd) error
		want   string
		nCalls int
	}{
		{"two submodules off", answerGit(base, twoOff, links),
			"[warn] lo build: the build renders submodules that are not at the commit that the project pins, or that have changes: lib (not at the pinned commit); apps/lib2 (not at the pinned commit)\n", checkCalls(len(links))},
		{"a failed git", func(c execx.Cmd) error {
			fmt.Fprint(c.Stderr, "fatal: not a git repository\n")
			return exitCodeErr(128)
		}, "[warn] lo build: lo cannot check the submodules (git exited 128 in '" + base + "': fatal: not a git repository)\n", 1},
		{"a failed git with no stderr", func(execx.Cmd) error { return exitCodeErr(128) },
			"[warn] lo build: lo cannot check the submodules (git exited 128 in '" + base + "')\n", 1},
		{"all submodules at their pins", answerGit(base, []string{"? clusters/"}, links), "", checkCalls(len(links))},
	} {
		t.Run(tc.name, func(t *testing.T) {
			r := &scriptRunner{handler: tc.git}
			var stderr bytes.Buffer
			warnSubmodules(t.Context(), r, p.Base, &stderr)
			if stderr.String() != tc.want || len(r.calls) != tc.nCalls {
				t.Errorf("stderr = %q after %d git calls, want %q after %d", stderr.String(), len(r.calls), tc.want, tc.nCalls)
			}
		})
	}
	// The folder of the domain in another checkout (PATH_CLUSTERS points
	// there): the build renders it, so its submodule that is off counts.
	t.Run("a domain folder in another checkout", func(t *testing.T) {
		other, err := filepath.EvalSymlinks(t.TempDir())
		if err != nil {
			t.Fatal(err)
		}
		testutil.WriteFile(t, filepath.Join(other, "vendor", "lib", ".git"), "gitdir: x\n")
		if err := os.MkdirAll(filepath.Join(other, ".git"), 0o755); err != nil {
			t.Fatal(err)
		}
		domain := filepath.Join(other, "clusters", "a")
		if err := os.MkdirAll(domain, 0o755); err != nil {
			t.Fatal(err)
		}
		rel, err := filepath.Rel(base, filepath.Join(other, "vendor", "lib"))
		if err != nil {
			t.Fatal(err)
		}
		inProject := answerGit(base, nil, links)
		inOther := answerGit(other, []string{"1 .M SC.. 160000 160000 160000 " + fakeOID + " " + fakeOID + " vendor/lib"},
			[]string{"H 160000 " + fakeOID + " 0\tvendor/lib"})
		r := &scriptRunner{handler: func(c execx.Cmd) error {
			if i := slices.Index(c.Args, "-C"); i >= 0 && i+1 < len(c.Args) && (c.Args[i+1] == other || strings.HasPrefix(c.Args[i+1], other+"/")) {
				return inOther(c)
			}
			return inProject(c)
		}}
		var stderr bytes.Buffer
		warnSubmodules(t.Context(), r, p.Base, &stderr, domain)
		want := "[warn] lo build: the build renders submodules that are not at the commit that the project pins, or that have changes: " + rel + " (not at the pinned commit)\n"
		// The check of each checkout, and one call that asks for the
		// checkout that holds the other checkout.
		if calls := 2*checkCalls(1) + 1; stderr.String() != want || len(r.calls) != calls {
			t.Errorf("stderr = %q after %d git calls, want %q after %d", stderr.String(), len(r.calls), want, calls)
		}
	})
	t.Run("a cancelled build", func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		cancel()
		var stderr bytes.Buffer
		warnSubmodules(ctx, &scriptRunner{handler: answerGit(base, twoOff, []string{libLink})}, p.Base, &stderr)
		if stderr.Len() != 0 {
			t.Errorf("stderr = %q, want empty", stderr.String())
		}
	})
}

type exitCodeErr int

func (e exitCodeErr) Error() string { return "exit status" }
func (e exitCodeErr) ExitCode() int { return int(e) }

// runBuild warns with the runner of newRunner, before the render.
func TestRunBuildWarnsForTheSubmodulesThatAreOff(t *testing.T) {
	p, r, _ := orchestrateProject(t)
	t.Setenv("KUBECONFIG", "") // runBuild sets it
	base := gitCheckout(t, p)
	r.handler = answerGit(base, libMoved, []string{libLink})
	var stdout, stderr bytes.Buffer
	_ = runBuild(t.Context(), p, buildOpts{domainFlag: "nope.dev"}, &stdout, &stderr)
	want := "lo build: domain nope.dev\n[warn] lo build: the build renders submodules that are not at the commit that the project pins, or that have changes: lib (not at the pinned commit)\n"
	if !strings.Contains(stderr.String(), want) {
		t.Errorf("stderr:\n%s\nwant it to hold:\n%s", stderr.String(), want)
	}
}

// runBuild also reads the checkout of the folder of the domain: with
// PATH_CLUSTERS in another checkout, a submodule of that checkout that is
// off gets the warning, also when the checkout of the project is at its
// pins.
func TestRunBuildReadsTheCheckoutOfTheFolderOfTheDomain(t *testing.T) {
	p, r, _ := orchestrateProject(t)
	t.Setenv("KUBECONFIG", "") // runBuild sets it
	base := gitCheckout(t, p)
	other, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	testutil.WriteFile(t, filepath.Join(other, "vendor", "lib", ".git"), "gitdir: x\n")
	for _, d := range []string{".git", filepath.Join("clusters", "nope.dev")} {
		if err := os.MkdirAll(filepath.Join(other, d), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	p.Clusters = filepath.Join(other, "clusters")
	rel, err := filepath.Rel(base, filepath.Join(other, "vendor", "lib"))
	if err != nil {
		t.Fatal(err)
	}
	inProject := answerGit(base, nil, []string{libLink})
	inOther := answerGit(other, []string{"1 .M SC.. 160000 160000 160000 " + fakeOID + " " + fakeOID + " vendor/lib"},
		[]string{"H 160000 " + fakeOID + " 0\tvendor/lib"})
	r.handler = func(c execx.Cmd) error {
		if i := slices.Index(c.Args, "-C"); i >= 0 && i+1 < len(c.Args) && (c.Args[i+1] == other || strings.HasPrefix(c.Args[i+1], other+"/")) {
			return inOther(c)
		}
		return inProject(c)
	}
	var stdout, stderr bytes.Buffer
	_ = runBuild(t.Context(), p, buildOpts{domainFlag: "nope.dev"}, &stdout, &stderr)
	want := "lo build: domain nope.dev\n[warn] lo build: the build renders submodules that are not at the commit that the project pins, or that have changes: " + rel + " (not at the pinned commit)\n"
	if !strings.Contains(stderr.String(), want) {
		t.Errorf("stderr:\n%s\nwant it to hold:\n%s", stderr.String(), want)
	}
}
