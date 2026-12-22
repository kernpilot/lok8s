package bridge

import (
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/assets"
	"github.com/kernpilot/lok8s/internal/config"
	"github.com/kernpilot/lok8s/internal/driver"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/testutil"
)

type fakeRunner struct {
	calls   []execx.Cmd
	handler func(c execx.Cmd) error
}

func (r *fakeRunner) Run(ctx context.Context, c execx.Cmd) error {
	r.calls = append(r.calls, c)
	if r.handler != nil {
		return r.handler(c)
	}
	return nil
}

// testLoader is a Loader over a project that holds the bash tree
// (.lok8s/lo), so the children's PATH_LOK8S is the project's own tree
// (precedence: a checkout wins over the cache).
func testLoader(t *testing.T) (*Loader, *fakeRunner, *strings.Builder) {
	t.Helper()
	base := t.TempDir()
	p := &config.Paths{Base: base, Bin: filepath.Join(base, ".bin"), Lok8s: filepath.Join(base, ".lok8s"), Clusters: filepath.Join(base, "clusters")}
	testutil.WriteFile(t, filepath.Join(p.Lok8s, "lo"), "#!/usr/bin/env bash\n")
	r := &fakeRunner{}
	var errBuf strings.Builder
	return &Loader{Paths: p, Runner: r, Stdout: io.Discard, Stderr: &errBuf}, r, &errBuf
}

func hasEnv(c execx.Cmd, kv string) bool {
	return slices.Contains(c.Env, kv)
}

func TestLoadProbesThenCallsThroughBash(t *testing.T) {
	l, r, _ := testLoader(t)
	prov, err := l.Load(t.Context(), "hetzner")
	if err != nil {
		t.Fatal(err)
	}
	if len(r.calls) != 1 || r.calls[0].Name != "bash" || r.calls[0].Args[2] != "lo-provider" || r.calls[0].Args[3] != "hetzner" {
		t.Fatalf("probe call = %+v", r.calls)
	}
	if !strings.Contains(r.calls[0].Args[1], "provider::load") {
		t.Errorf("probe script does not load the provider: %q", r.calls[0].Args[1])
	}
	for _, kv := range []string{"PATH_BASE=" + l.Paths.Base, "PATH_LOK8S=" + l.Paths.Lok8s, "PATH_SCRIPTS=" + l.Paths.Lok8s, "PROVIDER_NAME=hetzner"} {
		if !hasEnv(r.calls[0], kv) {
			t.Errorf("probe env missing %s: %v", kv, r.calls[0].Env)
		}
	}

	if err := prov.Provision(t.Context(), "/cfg.yaml", "/work"); err != nil {
		t.Fatal(err)
	}
	c := r.calls[1]
	want := []string{"lo-provider", "hetzner", "provider::provision", "/cfg.yaml", "/work"}
	if got := c.Args[2:]; strings.Join(got, " ") != strings.Join(want, " ") {
		t.Errorf("provision argv = %v, want %v", got, want)
	}
	if c.Dir != l.Paths.Base {
		t.Errorf("Dir = %q", c.Dir)
	}
}

func TestLoadFailsWhenProbeFails(t *testing.T) {
	l, r, _ := testLoader(t)
	r.handler = func(c execx.Cmd) error { return errors.New("exit status 1") }
	if _, err := l.Load(t.Context(), "nosuch"); err == nil {
		t.Fatal("expected the probe failure to surface")
	}
	if _, err := l.Load(t.Context(), "../evil"); err == nil {
		t.Fatal("expected the name allowlist to refuse a traversal")
	}
}

func TestCredentialDataAndOutputCaptureStdout(t *testing.T) {
	l, r, _ := testLoader(t)
	r.handler = func(c execx.Cmd) error {
		switch c.Args[4] {
		case "provider::credential_data":
			io.WriteString(c.Stdout, "hcloud-token=tok\nrobot-user=u\n\nbogus\n")
		case "provider::output":
			io.WriteString(c.Stdout, `{"nodes":[]}`)
			io.WriteString(c.Stderr, "noise")
		case "provider::status":
			io.WriteString(c.Stdout, "Running\n")
		}
		return nil
	}
	p := &Provider{l: l, name: "hetzner"}
	creds, err := p.CredentialData(t.Context(), "/cfg")
	if err != nil {
		t.Fatal(err)
	}
	if creds["hcloud-token"] != "tok" || creds["robot-user"] != "u" || len(creds) != 2 {
		t.Errorf("creds = %v", creds)
	}
	out, err := p.Output(t.Context(), "/cfg")
	if err != nil || string(out) != `{"nodes":[]}` {
		t.Errorf("output = %q err=%v", out, err)
	}
	st, err := p.ProviderStatus(t.Context(), "/cfg")
	if err != nil || st != "Running" {
		t.Errorf("status = %q err=%v", st, err)
	}
	var _ driver.ProviderStatuser = p
}

// A failed provider::output gives its stderr back to the caller (bash shows
// it), bounded to the last stderrTailLines lines; the error text stays the
// error of the call. A call that succeeds drops its stderr (above).
func TestFailedOutputCarriesTheEndOfItsStderr(t *testing.T) {
	l, r, errBuf := testLoader(t)
	var lines []string
	for i := 1; i <= stderrTailLines+5; i++ {
		lines = append(lines, "line "+strconv.Itoa(i))
	}
	r.handler = func(c execx.Cmd) error {
		io.WriteString(c.Stderr, strings.Join(lines, "\n")+"\n")
		return errors.New("exit status 1")
	}
	p := &Provider{l: l, name: "hetzner"}
	_, err := p.Output(t.Context(), "/cfg")
	if err == nil || err.Error() != "exit status 1" {
		t.Fatalf("err = %v, want the error of the call", err)
	}
	want := "[...]\n" + strings.Join(lines[5:], "\n")
	if got := driver.ProviderMessage(err); got != want {
		t.Errorf("message = %q, want the last %d lines %q", got, stderrTailLines, want)
	}
	if errBuf.Len() != 0 {
		t.Errorf("the message was streamed too: %q", errBuf.String())
	}

	// One short line: no cut mark.
	r.handler = func(c execx.Cmd) error {
		io.WriteString(c.Stderr, "hcloud: unauthorized\n")
		return errors.New("exit status 1")
	}
	if _, err := p.Output(t.Context(), "/cfg"); driver.ProviderMessage(err) != "hcloud: unauthorized" {
		t.Errorf("message = %q", driver.ProviderMessage(err))
	}
}

// provider::destroy streams: the lines it prints reach the Go CLI as they
// reach the bash one. The hetzner destroy ends with the line that counts
// the parts it kept (no owner mark of this cluster) and exits 0; that line
// must not be lost (hack/parity-orchestrate.sh runs it in both CLIs).
func TestDestroyStreamsTheProviderOutput(t *testing.T) {
	l, r, errBuf := testLoader(t)
	var out strings.Builder
	l.Stdout = &out
	const kept = "[warn] lo destroy: kept 1 resource with lok8s.dev/cluster=prod that does not have the owner mark of this cluster (1 network): network 9 'net'. Delete it by hand only if it is yours and you want it gone.\n"
	r.handler = func(c execx.Cmd) error {
		if c.Args[4] == "provider::destroy" {
			io.WriteString(c.Stdout, "stdout line\n")
			io.WriteString(c.Stderr, kept)
		}
		return nil
	}
	p := &Provider{l: l, name: "hetzner"}
	if err := p.Destroy(t.Context(), "/cfg", "/work"); err != nil {
		t.Fatal(err)
	}
	if errBuf.String() != kept || out.String() != "stdout line\n" {
		t.Errorf("stderr = %q, stdout = %q: the destroy output did not pass through", errBuf.String(), out.String())
	}
}

// The tail keeps at most stderrTailBytes bytes, also from one large write,
// and marks the cut.
func TestTailBufferIsBounded(t *testing.T) {
	var tb tailBuffer
	// Write takes every byte (an io.Writer that returns less fails the
	// copy of the child's stderr), also the bytes that it drops.
	big := []byte(strings.Repeat("x", 3*stderrTailBytes) + "\nlast\n")
	if n, err := tb.Write(big); n != len(big) || err != nil {
		t.Fatalf("Write = %d, %v; want %d, nil", n, err, len(big))
	}
	if len(tb.b) > stderrTailBytes {
		t.Fatalf("kept %d bytes, want at most %d", len(tb.b), stderrTailBytes)
	}
	if got := tb.lines(stderrTailLines); got != "[...]\nlast" {
		t.Errorf("lines = %q", got)
	}
	tb = tailBuffer{}
	for range 2 * stderrTailBytes / 10 {
		if n, err := tb.Write([]byte("123456789\n")); n != 10 || err != nil {
			t.Fatalf("Write = %d, %v; want 10, nil", n, err)
		}
	}
	if len(tb.b) > stderrTailBytes {
		t.Fatalf("kept %d bytes, want at most %d", len(tb.b), stderrTailBytes)
	}
	if got := tb.lines(2); got != "[...]\n123456789\n123456789" {
		t.Errorf("lines = %q", got)
	}
}

func TestKubeoneSeamsBindTheProviderAtConstruction(t *testing.T) {
	l, r, _ := testLoader(t)
	// No provider in Deps when the driver is built: the inventory seam
	// reports it, whatever happens to Deps later (the dispatch completes
	// Deps BEFORE it builds the driver, so nothing does).
	bare := &driver.Deps{Paths: l.Paths}
	noProv := l.KubeoneAppendInventory(bare)
	bare.Provider, bare.ProviderName = &Provider{l: l, name: "hetzner"}, "hetzner"
	if err := noProv(t.Context(), "/cfg", "/work/kubeone.yaml"); !errors.Is(err, ErrNoProvider) {
		t.Fatalf("expected ErrNoProvider for a driver built without a provider, got %v", err)
	}
	deps := &driver.Deps{Paths: l.Paths, Provider: &Provider{l: l, name: "hetzner"}, ProviderName: "hetzner"}
	appendInv := l.KubeoneAppendInventory(deps)
	if err := appendInv(t.Context(), "/cfg", "/work/kubeone.yaml"); err != nil {
		t.Fatal(err)
	}
	c := r.calls[len(r.calls)-1]
	if got := strings.Join(c.Args[2:], " "); got != "lo-kubeone hetzner _append_inventory /cfg /work/kubeone.yaml" {
		t.Errorf("append argv = %q", got)
	}
	if !strings.Contains(c.Args[1], `source "${PATH_LOK8S}/drivers/kubeone/main"`) {
		t.Errorf("append script does not source the bash driver")
	}

	prep := l.KubeonePrepareApply(deps)
	if err := prep(t.Context(), "/work", "/spec.yaml"); err != nil {
		t.Fatal(err)
	}
	c = r.calls[len(r.calls)-1]
	if got := strings.Join(c.Args[2:], " "); got != "lo-kubeone hetzner /work /spec.yaml" {
		t.Errorf("prepare argv = %q", got)
	}
	script := c.Args[1]
	for _, want := range []string{"set -euo pipefail\n", "\nkubeone::_clean_reinstalled_workers \"${2}\" || exit 1\n", `kubeone::_name_robot_workers "${2}/kubeone.yaml"`, `kubeone::render_addons "${2}" "${3}"`} {
		if !strings.Contains(script, want) {
			t.Errorf("prepare script missing %q", want)
		}
	}
	// A failed cleanup stops the trio (errexit): no step of it is
	// fail-ignored.
	if strings.Contains(script, "|| true") || strings.Contains(script, "|| :") {
		t.Errorf("a step of the prepare script is fail-ignored:\n%s", script)
	}
}

// Without a checkout the children source the embedded tree, extracted
// into the versioned cache: PATH_LOK8S/PATH_SCRIPTS point there, the
// project paths stay the project's, and the project gets no .lok8s.
func TestLoaderResolvesTheCacheWithoutACheckout(t *testing.T) {
	cacheRoot := t.TempDir()
	t.Setenv(assets.EnvCacheHome, cacheRoot)
	base := t.TempDir()
	p := &config.Paths{Base: base, Bin: filepath.Join(base, ".bin"), Lok8s: filepath.Join(base, ".lok8s"), Clusters: filepath.Join(base, "clusters")}
	r := &fakeRunner{}
	l := &Loader{Paths: p, Runner: r, Stdout: io.Discard, Stderr: io.Discard}
	if _, err := l.Load(t.Context(), "hetzner"); err != nil {
		t.Fatal(err)
	}
	tree := filepath.Join(cacheRoot, "lok8s", assets.Version(), "lok8s")
	for _, kv := range []string{"PATH_LOK8S=" + tree, "PATH_SCRIPTS=" + tree, "PATH_BASE=" + base, "PATH_BIN=" + p.Bin} {
		if !hasEnv(r.calls[0], kv) {
			t.Errorf("env missing %s: %v", kv, r.calls[0].Env)
		}
	}
	if _, err := os.Stat(filepath.Join(tree, "providers", "hetzner", "main")); err != nil {
		t.Fatalf("cache tree not extracted: %v", err)
	}
	if _, err := os.Stat(p.Lok8s); err == nil {
		t.Fatal("the bridge wrote into the project")
	}
}

func TestPATHPrependsProjectDirsOnce(t *testing.T) {
	p := &config.Paths{Base: "/p", Bin: "/p/.bin", Lok8s: "/p/.lok8s"}
	t.Setenv("PATH", "/usr/bin:/p/.bin")
	got := PathEnv(p, p.Lok8s)
	if !strings.HasPrefix(got, "/p/.lok8s"+string(os.PathListSeparator)) || strings.Count(got, "/p/.bin") != 1 {
		t.Errorf("PATH = %q", got)
	}
}

// The bash tree's kustomize runs need the plugin home the shim gives the
// binary's own kustomize children; a clean shell has no such variable.
func TestEnvCarriesKustomizePluginHome(t *testing.T) {
	p := &config.Paths{Base: "/proj", Bin: "/proj/.bin", Clusters: "/proj/clusters"}
	has := func(want string) bool { return slices.Contains(Env(p, "/tree"), want) }
	t.Setenv(config.KustomizePluginHomeEnv, "")
	if !has("KUSTOMIZE_PLUGIN_HOME=/proj/.kustomize") {
		t.Fatalf("Env lacks the project's plugin home: %v", Env(p, "/tree"))
	}
	// An exported value wins, as it does for the shim.
	t.Setenv(config.KustomizePluginHomeEnv, "/opt/plugins")
	if !has("KUSTOMIZE_PLUGIN_HOME=/opt/plugins") {
		t.Fatalf("Env ignores the exported plugin home: %v", Env(p, "/tree"))
	}
}

func TestDestroyPlanCallsTheOptionalHook(t *testing.T) {
	l, r, _ := testLoader(t)
	p := &Provider{l: l, name: "hetzner"}
	var _ driver.ProviderDestroyPlanner = p

	r.handler = func(c execx.Cmd) error {
		io.WriteString(c.Stdout, "plan\ncluster\tprod-a\nserver\t42\tcp-0\n")
		return nil
	}
	plan, ok, err := p.DestroyPlan(t.Context(), "/cfg.json", "/work")
	if err != nil || !ok || plan != "cluster\tprod-a\nserver\t42\tcp-0\n" {
		t.Fatalf("plan = %q ok=%v err=%v", plan, ok, err)
	}
	c := r.calls[0]
	if got := strings.Join(c.Args[2:], " "); got != "lo-provider hetzner /cfg.json /work" {
		t.Errorf("argv = %q", got)
	}
	if !strings.Contains(c.Args[1], "declare -F provider::destroy_plan") || !strings.Contains(c.Args[1], `provider::destroy_plan "${2}" "${3}"`) {
		t.Errorf("script does not probe and call the hook: %q", c.Args[1])
	}

	// A plugin without the hook prints nothing: ok=false, no error.
	r.handler = func(c execx.Cmd) error { return nil }
	if plan, ok, err := p.DestroyPlan(t.Context(), "/cfg.json", "/work"); err != nil || ok || plan != "" {
		t.Fatalf("no hook: plan = %q ok=%v err=%v", plan, ok, err)
	}

	// A failed plan is an error.
	r.handler = func(c execx.Cmd) error { return errors.New("exit status 1") }
	if _, _, err := p.DestroyPlan(t.Context(), "/cfg.json", "/work"); err == nil {
		t.Fatal("expected the failure to surface")
	}
}

// The inventory child always gets both host key names: empty and "0"
// without the flags, the checked values with them. They come after the
// inherited environment (os/exec keeps the last entry of a name), so a
// value in lo's own environment never reaches the check.
func TestKubeoneAppendInventoryCarriesTheHostKeyOptOuts(t *testing.T) {
	l, r, _ := testLoader(t)
	t.Setenv(driver.TrustHostKeysEnv, "cp-0=SHA256:inherited")
	t.Setenv(driver.AcceptNewHostKeysEnv, "1")
	deps := &driver.Deps{Paths: l.Paths, Provider: &Provider{l: l, name: "hetzner"}, ProviderName: "hetzner"}
	if err := l.KubeoneAppendInventory(deps)(t.Context(), "/cfg", "/work/kubeone.yaml"); err != nil {
		t.Fatal(err)
	}
	c := r.calls[len(r.calls)-1]
	if n := len(c.Env); n < 2 || c.Env[n-2] != driver.TrustHostKeysEnv+"=" || c.Env[n-1] != driver.AcceptNewHostKeysEnv+"=0" {
		t.Errorf("without the flags the env ends with %q", c.Env)
	}

	l.TrustHostKeys = []string{"cp-0=SHA256:fdpifSZgtMA8d8oWMAKYSZY3op/bzOVByGAqb6VFBEk", "worker-0=SHA256:a5nKWJuQVNgxGJNZfo9ZO+pJQORRB7xzbDp8/jWOHwE"}
	l.AcceptNewHostKeys = true
	if err := l.KubeoneAppendInventory(deps)(t.Context(), "/cfg", "/work/kubeone.yaml"); err != nil {
		t.Fatal(err)
	}
	c = r.calls[len(r.calls)-1]
	if got := strings.Join(c.Args[2:], " "); got != "lo-kubeone hetzner _append_inventory /cfg /work/kubeone.yaml" {
		t.Errorf("append argv = %q", got)
	}
	if !hasEnv(c, driver.TrustHostKeysEnv+"=cp-0=SHA256:fdpifSZgtMA8d8oWMAKYSZY3op/bzOVByGAqb6VFBEk\nworker-0=SHA256:a5nKWJuQVNgxGJNZfo9ZO+pJQORRB7xzbDp8/jWOHwE") ||
		!hasEnv(c, driver.AcceptNewHostKeysEnv+"=1") {
		t.Errorf("with the flags the env is %q", c.Env)
	}
	// Only the inventory child gets them: the pre-apply child keeps no
	// opt-out (it trusts the pins of the manifest only).
	if err := l.KubeonePrepareApply(deps)(t.Context(), "/work", "/spec.yaml"); err != nil {
		t.Fatal(err)
	}
	c = r.calls[len(r.calls)-1]
	for _, e := range c.Env {
		if strings.HasPrefix(e, driver.TrustHostKeysEnv+"=") || strings.HasPrefix(e, driver.AcceptNewHostKeysEnv+"=") {
			t.Errorf("the pre-apply child got %q", e)
		}
	}
}

func TestKubeoneDeclaredHostsReadsTheBashList(t *testing.T) {
	l, r, _ := testLoader(t)
	r.handler = func(c execx.Cmd) error {
		_, err := io.WriteString(c.Stdout, "[\"cp-0\",\"worker-0\"]\n")
		return err
	}
	names, err := l.KubeoneDeclaredHosts(t.Context(), "/cfg/hetzner.json")
	if err != nil {
		t.Fatal(err)
	}
	if !slices.Equal(names, []string{"cp-0", "worker-0"}) {
		t.Errorf("names = %q", names)
	}
	c := r.calls[0]
	if got := strings.Join(c.Args[2:], " "); got != "lo-kubeone  kubeone::declared_hosts /cfg/hetzner.json" {
		t.Errorf("argv = %q", got)
	}
	if c.Args[1] != kubeoneScript {
		t.Error("the child does not run the kubeone script")
	}
	for _, e := range c.Env {
		if strings.HasPrefix(e, "PROVIDER_NAME=") {
			t.Errorf("the declared-host read loads a provider: %q", e)
		}
	}
	r.handler = func(c execx.Cmd) error {
		_, err := io.WriteString(c.Stdout, "not json\n")
		return err
	}
	if _, err := l.KubeoneDeclaredHosts(t.Context(), "/cfg/hetzner.json"); err == nil {
		t.Error("a child that prints no list gave no error")
	}
	r.handler = func(execx.Cmd) error { return errors.New("exit status 2") }
	if _, err := l.KubeoneDeclaredHosts(t.Context(), "/cfg/hetzner.json"); err == nil {
		t.Error("a failed child gave no error")
	}
}
