package submodules

import (
	"context"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"testing"
	"time"

	"github.com/kernpilot/lok8s/internal/config"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/testutil"
)

// setLimit sets gitTimeout and gitGrace for one test.
func setLimit(t *testing.T, timeout, grace time.Duration) {
	t.Helper()
	oldTimeout, oldGrace := gitTimeout, gitGrace
	gitTimeout, gitGrace = timeout, grace
	t.Cleanup(func() { gitTimeout, gitGrace = oldTimeout, oldGrace })
}

// runnerFunc is a Runner from a function.
type runnerFunc func(ctx context.Context, c execx.Cmd) error

func (f runnerFunc) Run(ctx context.Context, c execx.Cmd) error { return f(ctx, c) }

// A git call that has not ended at gitTimeout is stopped, and the check
// fails with the exit code of timeout(1) and a line that says why (bash:
// submodules::_git under timeout -k <grace> <bound>).
func TestAGitCallThatDoesNotEndIsStoppedAtTheLimit(t *testing.T) {
	setLimit(t, 50*time.Millisecond, time.Second)
	dir := checkout(t)
	calls := 0
	r := runnerFunc(func(ctx context.Context, c execx.Cmd) error {
		calls++
		<-ctx.Done()
		return exitErr(143)
	})
	got := Check(t.Context(), r, dir)
	want := Result{Checked: true, Dir: dir, GitRC: 124, GitErr: "lo stopped git after 0.05 s", GitDir: dir}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("Check = %+v, want %+v", got, want)
	}
	if calls != 1 {
		t.Errorf("%d git calls, want 1: the check stops at the first failed call", calls)
	}
}

// The limit is per git call, not per check: each call gets a new deadline
// gitTimeout from its start, and the deadline of a call ends with the call.
// The call runs in its own process group with gitGrace as the grace from
// SIGTERM to SIGKILL, and reads an empty stdin.
func TestEachGitCallHasItsOwnLimit(t *testing.T) {
	dir := checkout(t)
	initialised(t, dir, "lib")
	lib := filepath.Join(dir, "lib")
	g := &fakeGit{repos: map[string]fakeRepo{
		dir: {status: []string{moved("lib")}, ls: []string{link("lib")}},
		lib: {},
	}}
	var prev context.Context
	r := runnerFunc(func(ctx context.Context, c execx.Cmd) error {
		dl, ok := ctx.Deadline()
		if !ok {
			t.Errorf("call %q has no deadline", c.Args)
		} else if left := time.Until(dl); left > gitTimeout || left < gitTimeout-30*time.Second {
			t.Errorf("call %q has %s left, want about %s", c.Args, left, gitTimeout)
		}
		if prev != nil && prev.Err() != context.Canceled {
			t.Errorf("the deadline of the call before %q did not end with that call: %v", c.Args, prev.Err())
		}
		prev = ctx
		if !c.ProcessGroup || c.WaitDelay != gitGrace {
			t.Errorf("call %q: ProcessGroup %t, WaitDelay %s, want true and %s", c.Args, c.ProcessGroup, c.WaitDelay, gitGrace)
		}
		if c.Stdin == nil {
			t.Errorf("call %q reads the stdin of lo, want an empty one", c.Args)
		} else if b, err := io.ReadAll(c.Stdin); err != nil || len(b) != 0 {
			t.Errorf("call %q: stdin %q (%v), want empty", c.Args, b, err)
		}
		return g.Run(ctx, c)
	})
	got := Check(t.Context(), r, dir)
	if want := found(dir, dir, Off{Path: "lib", Moved: true}); !reflect.DeepEqual(got, want) {
		t.Errorf("Check = %+v, want %+v", got, want)
	}
	if len(g.calls) != 7 {
		t.Errorf("%d git calls, want 7", len(g.calls))
	}
}

// An end of the context of the run (a Ctrl-C, or a deadline of the caller
// that comes before gitTimeout) is not a stop at the limit: the call fails
// with its own exit code and line.
func TestAnEndOfTheRunIsNotAStopAtTheLimit(t *testing.T) {
	setLimit(t, time.Hour, time.Second)
	dir := checkout(t)
	r := runnerFunc(func(ctx context.Context, c execx.Cmd) error {
		<-ctx.Done()
		_, _ = io.WriteString(c.Stderr, "fatal: interrupted\n")
		return exitErr(130)
	})
	ctx, cancel := context.WithTimeout(t.Context(), 20*time.Millisecond)
	defer cancel()
	got := Check(ctx, r, dir)
	want := Result{Checked: true, Dir: dir, GitRC: 130, GitErr: "fatal: interrupted", GitDir: dir}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("Check = %+v, want %+v", got, want)
	}
}

// With the real runner, the stop reaches a git that does not end, also one
// that ignores SIGTERM (then SIGKILL after gitGrace). Without the limit
// each call would run for 30 s.
func TestARealGitThatDoesNotEndIsStopped(t *testing.T) {
	for name, script := range map[string]string{
		"a git that ends on SIGTERM": "#!/bin/sh\nexec sleep 30\n",
		"a git that ignores SIGTERM": "#!/bin/sh\ntrap '' TERM\nsleep 30\n",
		"a git whose child runs on":  "#!/bin/sh\nsleep 30 &\nwait\n",
	} {
		t.Run(name, func(t *testing.T) {
			setLimit(t, 300*time.Millisecond, 300*time.Millisecond)
			dir := checkout(t)
			bin := filepath.Join(t.TempDir(), "bin")
			testutil.WriteFile(t, filepath.Join(bin, "git"), script)
			if err := os.Chmod(filepath.Join(bin, "git"), 0o755); err != nil {
				t.Fatal(err)
			}
			start := time.Now()
			got := Check(t.Context(), execx.NewRunner(&config.Paths{Base: dir, Bin: bin}), dir)
			if took := time.Since(start); took > 10*time.Second {
				t.Errorf("the check took %s, want the limit and the grace (0.6 s) and a little more", took)
			}
			want := Result{Checked: true, Dir: dir, GitRC: 124, GitErr: "lo stopped git after 0.3 s", GitDir: dir}
			if !reflect.DeepEqual(got, want) {
				t.Errorf("Check = %+v, want %+v", got, want)
			}
		})
	}
}
