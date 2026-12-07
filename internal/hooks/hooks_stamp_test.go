package hooks

// hooks_stamp_test.go: recreate and apply check the build stamp of the
// artifact before they delete or apply anything, as lo deploy does, but
// without a read of the checkout (build.StampCheck.SkipSources). Bash
// twin: the stamp rows of tests/unit/hooks_test.bats.

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/build"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/submodules"
)

// testLo is the lo line of the stamps of the tests. testCtx gives the
// Context the lo version v1.2.3-test, and the stamp drops the v.
const testLo = "1.2.3-test"

// sha256Text is the SHA-256 of text, as hex.
func sha256Text(text string) string {
	sum := sha256.Sum256([]byte(text))
	return hex.EncodeToString(sum[:])
}

// writeStamp writes the build stamp s of the artifact at path. An empty
// field gets the value of a build of d.dev by lo 1.2.3-test in a project in
// no checkout, with no store.
func writeStamp(t *testing.T, path string, s build.Stamp) {
	t.Helper()
	if s.Domain == "" {
		s.Domain = "d.dev"
	}
	if s.Lo == "" {
		s.Lo = testLo
	}
	if s.Project == "" {
		s.Project = "none"
		s.Sources = []submodules.Source{{Path: ".", Head: "none", Changes: "none"}}
	}
	s.Docs, s.Built = 1, "2026-12-07T00:00:00Z"
	if err := os.WriteFile(build.StampPath(path), s.Bytes(), 0o600); err != nil {
		t.Fatal(err)
	}
}

// stampVerbs are the two verbs that apply objects of the artifact.
func stampVerbs(t *testing.T) map[string]func(*Context) error {
	return map[string]func(*Context) error{
		"recreate": func(c *Context) error { return c.Recreate(t.Context(), "lok8s.dev/role=seed") },
		"apply":    func(c *Context) error { return c.Apply(t.Context(), "lok8s.dev/role=seed") },
	}
}

// noSessionNoLiveObject is the fake of a host with no Tilt session and no
// live object: recreate goes the way of kubectl delete and apply.
func noSessionNoLiveObject(cmd execx.Cmd, _ string) error {
	if cmd.Name == "tilt" || (cmd.Name == "kubectl" && len(cmd.Args) > 0 && cmd.Args[0] == "get") {
		return &fakeExit{1}
	}
	return nil
}

// A stamp that does not agree with the artifact, the lo version, the
// domain or the store: recreate and apply print the refusal line of lo
// deploy and run no command. Recreate deletes nothing.
func TestRecreateAndApplyRefuseAStampThatDoesNotAgree(t *testing.T) {
	const key = "clusters/d.dev/.artifacts.stamp.key"
	writeKey := func(t *testing.T, c *Context) {
		if err := os.WriteFile(build.StampKeyPath(c.Paths, "d.dev"), []byte(strings.Repeat("ab", 32)+"\n"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	withStore := func(t *testing.T, c *Context, artifact string) {
		if err := os.MkdirAll(filepath.Join(c.Paths.Clusters, "d.dev", "secrets"), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(c.Paths.Clusters, "d.dev", "secrets", "store.txt"), []byte("k: v\n"), 0o600); err != nil {
			t.Fatal(err)
		}
		// A digest that is not the keyed digest of the store: the store
		// changed after the build.
		writeStamp(t, artifact, build.Stamp{Artifact: sha256Text(twoJobs), Store: "clusters/d.dev/secrets", StoreSum: strings.Repeat("0", 64)})
	}
	for _, tc := range []struct {
		name   string
		change func(t *testing.T, c *Context, artifact string)
		want   string
	}{
		{"no stamp", func(t *testing.T, _ *Context, artifact string) {
			if err := os.Remove(build.StampPath(artifact)); err != nil {
				t.Fatal(err)
			}
		}, " has no build stamp ("},
		{"another domain", func(t *testing.T, _ *Context, artifact string) {
			writeStamp(t, artifact, build.Stamp{Domain: "other.dev", Artifact: sha256Text(twoJobs)})
		}, "the build stamp of %a is for the domain other.dev. Run 'lo build --domain d.dev' again."},
		{"an edited artifact", func(t *testing.T, _ *Context, artifact string) {
			if err := os.WriteFile(artifact, []byte(twoJobs+"# edited\n"), 0o644); err != nil {
				t.Fatal(err)
			}
		}, "%a changed after lo build wrote it (sha256 "},
		{"another lo", func(t *testing.T, _ *Context, artifact string) {
			writeStamp(t, artifact, build.Stamp{Artifact: sha256Text(twoJobs), Lo: "0.0.0-other"})
		}, "lo 0.0.0-other built %a, and this is lo 1.2.3-test. Run 'lo build --domain d.dev' again."},
		{"a store that changed", func(t *testing.T, c *Context, artifact string) {
			withStore(t, c, artifact)
			writeKey(t, c)
		}, "the secret store clusters/d.dev/secrets changed after lo build made %a. Run 'lo build --domain d.dev' again."},
		{"a stamp key that is gone", withStore,
			"lo cannot read the stamp key " + key + ", so it cannot compare the secret store clusters/d.dev/secrets with the build stamp of %a."},
	} {
		for verb, run := range stampVerbs(t) {
			t.Run(tc.name+"/"+verb, func(t *testing.T) {
				c, runner, _, errOut := testCtx(t)
				runner.handler = noSessionNoLiveObject
				writeArtifact(t, c, twoJobs)
				artifact := filepath.Join(c.Paths.Clusters, "d.dev", "artifacts.yaml")
				tc.change(t, c, artifact)
				if err := run(c); !errors.Is(err, ErrHandled) {
					t.Fatalf("err = %v\n%s", err, errOut.String())
				}
				want := strings.ReplaceAll(tc.want, "%a", artifact)
				if got := errOut.String(); !strings.HasPrefix(got, "[error] refusing to apply d.dev: ") || !strings.Contains(got, want) || strings.Count(got, "\n") != 1 {
					t.Errorf("stderr = %q\nwant one [error] line with %q", got, want)
				}
				// No delete, no apply, and no Tilt probe: the check runs
				// before the selection.
				if len(runner.calls) != 0 {
					t.Errorf("a command ran: %v", runner.calls)
				}
			})
		}
	}
}

// A stamp that agrees: recreate and apply run, with no line of the check
// and no git call (the check does not read the checkout).
func TestRecreateAndApplyPassAStampThatAgrees(t *testing.T) {
	for verb, run := range stampVerbs(t) {
		t.Run(verb, func(t *testing.T) {
			c, runner, _, errOut := testCtx(t)
			runner.handler = noSessionNoLiveObject
			writeArtifact(t, c, twoJobs)
			if err := run(c); err != nil {
				t.Fatalf("err = %v\n%s", err, errOut.String())
			}
			// MUTATION CHECK: drop the SkipSources stop in CheckStamp and
			// the check reads the identity: in no checkout it prints the
			// [warn] line of lo deploy.
			if strings.Contains(errOut.String(), "lo deploy:") || strings.Contains(errOut.String(), "[error]") {
				t.Errorf("stderr = %q", errOut.String())
			}
			if len(runner.matching("apply --server-side")) == 0 {
				t.Errorf("kubectl apply did not run: %v", runner.calls)
			}
			if git := runner.matching("git "); len(git) != 0 {
				t.Errorf("git ran: %v", git)
			}
		})
	}
}

// restart applies nothing, so it does not check the stamp: it runs with
// no stamp at all.
func TestRestartDoesNotCheckTheStamp(t *testing.T) {
	c, runner, _, errOut := testCtx(t)
	writeArtifact(t, c, "kind: Deployment\nmetadata:\n  name: web\n  labels: {app: web}\n")
	if err := os.Remove(build.StampPath(filepath.Join(c.Paths.Clusters, "d.dev", "artifacts.yaml"))); err != nil {
		t.Fatal(err)
	}
	if err := c.Restart(t.Context(), "app=web"); err != nil {
		t.Fatalf("err = %v\n%s", err, errOut.String())
	}
	if len(runner.matching("rollout restart deployment/web")) != 1 {
		t.Errorf("calls: %v", runner.calls)
	}
}

// hookGit gives the test a git with no host configuration and no GIT_*
// variable of the host (as stampGit of internal/build).
func hookGit(t *testing.T) {
	t.Helper()
	if _, err := exec.LookPath("git"); err != nil {
		if os.Getenv("CI") != "" {
			t.Fatal("git is not installed, and CI must run the tests with the real git")
		}
		t.Skip("git is not installed")
	}
	home := t.TempDir()
	global := filepath.Join(home, "gitconfig")
	if err := os.WriteFile(global, nil, 0o644); err != nil {
		t.Fatal(err)
	}
	for _, kv := range os.Environ() {
		if name, _, _ := strings.Cut(kv, "="); strings.HasPrefix(name, "GIT_") {
			t.Setenv(name, "")
			os.Unsetenv(name)
		}
	}
	for k, v := range map[string]string{
		"HOME": home, "XDG_CONFIG_HOME": home, "GIT_CONFIG_GLOBAL": global, "GIT_CONFIG_NOSYSTEM": "1",
		"GIT_AUTHOR_NAME": "lo test", "GIT_AUTHOR_EMAIL": "test@example.com",
		"GIT_COMMITTER_NAME": "lo test", "GIT_COMMITTER_EMAIL": "test@example.com",
	} {
		t.Setenv(k, v)
	}
}

// hookGitIn runs the real git in dir and returns its stdout.
func hookGitIn(t *testing.T, dir string, args ...string) string {
	t.Helper()
	cmd := exec.Command("git", args...)
	cmd.Dir = dir
	var stderr strings.Builder
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		t.Fatalf("git %s: %v\n%s", strings.Join(args, " "), err, stderr.String())
	}
	return string(out)
}

// The Tilt case: lo build made the artifact in a clean checkout, then a
// file of a service directory changed (a hook runs after such an edit).
// The full check of lo deploy refuses the artifact now. recreate and apply
// do not compare the sources, so they run.
func TestRecreateAndApplyPassAnUncommittedEditInAServiceDirectory(t *testing.T) {
	hookGit(t)
	for verb, run := range stampVerbs(t) {
		t.Run(verb, func(t *testing.T) {
			c, runner, _, errOut := testCtx(t)
			real := execx.NewRunner(c.Paths)
			runner.handler = func(cmd execx.Cmd, stdin string) error {
				if cmd.Name == "git" {
					// The real git: a check that reads the checkout sees
					// the edit, as the check of lo deploy does.
					return real.Run(t.Context(), cmd)
				}
				return noSessionNoLiveObject(cmd, stdin)
			}
			base := c.Paths.Base
			for name, content := range map[string]string{
				".gitignore":         "**/clusters/*/artifacts.yaml\n**/clusters/*/artifacts.yaml.stamp\n",
				"services.yaml":      "services:\n  svc:\n    path: ./apps/svc\n",
				"apps/svc/main.go":   "package main\n",
				"clusters/d.dev/k.y": "resources: []\n",
			} {
				path := filepath.Join(base, filepath.FromSlash(name))
				if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
					t.Fatal(err)
				}
			}
			hookGitIn(t, base, "init", "-q", "-b", "main")
			hookGitIn(t, base, "add", ".")
			hookGitIn(t, base, "commit", "-q", "-m", "project")
			head := strings.TrimSpace(hookGitIn(t, base, "rev-parse", "HEAD"))
			artifact := filepath.Join(c.Paths.Clusters, "d.dev", "artifacts.yaml")
			if err := os.WriteFile(artifact, []byte(twoJobs), 0o644); err != nil {
				t.Fatal(err)
			}
			writeStamp(t, artifact, build.Stamp{
				Artifact: sha256Text(twoJobs), Project: ".",
				Sources: []submodules.Source{{Path: ".", Head: head, Changes: "clean"}},
			})
			full := func() (string, error) {
				var buf bytes.Buffer
				err := build.CheckStamp(t.Context(), build.StampCheck{
					Paths: c.Paths, Runner: execx.NewRunner(c.Paths), Domain: "d.dev",
					Artifact: artifact, Content: []byte(twoJobs), LoVersion: "v" + testLo, Stderr: &buf,
				})
				return buf.String(), err
			}
			if got, err := full(); err != nil || got != "" {
				t.Fatalf("the full check before the edit: %v\n%s", err, got)
			}
			if err := os.WriteFile(filepath.Join(base, "apps", "svc", "main.go"), []byte("package main\n\n// edited\n"), 0o644); err != nil {
				t.Fatal(err)
			}
			if got, err := full(); !errors.Is(err, build.ErrHandled) || !strings.Contains(got, "the uncommitted changes of the checkout are not the ones lo build saw") {
				t.Fatalf("the full check after the edit: %v\n%s", err, got)
			}
			// MUTATION CHECK: ignore SkipSources in CheckStamp and this
			// fails: the check compares the sources and refuses the edit.
			if err := run(c); err != nil {
				t.Fatalf("err = %v\n%s", err, errOut.String())
			}
			if errOut.Len() != 0 {
				t.Errorf("stderr = %q", errOut.String())
			}
			if len(runner.matching("apply --server-side")) == 0 {
				t.Errorf("kubectl apply did not run: %v", runner.calls)
			}
			if git := runner.matching("git "); len(git) != 0 {
				t.Errorf("git ran: %v", git)
			}
		})
	}
}
