package recover

// bridge_test.go covers the bash bridge argv.

import (
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/assets"
	"github.com/kernpilot/lok8s/internal/testutil"
)

func TestBashBridgeArgv(t *testing.T) {
	h := newHarness(t)
	rec := &argvRecorder{probe: "rebuild\ndoctor\n"}
	h.r.Exec = rec
	prov, err := h.r.bashProvider(t.Context(), "hetzner")
	if err != nil {
		t.Fatal(err)
	}
	if !prov.HasRebuild() || !prov.HasDoctor() {
		t.Error("probe not parsed")
	}
	_ = prov.Doctor(t.Context(), "/cfg")
	_ = prov.Rebuild(t.Context(), "/cfg", "/wd")
	_, _ = prov.Output(t.Context(), "/cfg")
	// Expand: envsubst in the shell of the provider, the config on its
	// stdin, its stdout returned, its stderr dropped.
	testutil.WriteFile(t, h.cfg, `{"cluster_name": "${NAME}"}`)
	expanded, err := prov.Expand(t.Context(), h.cfg)
	if err != nil || string(expanded) != rec.probe {
		t.Errorf("Expand = %q, %v; want the stdout of the child", expanded, err)
	}
	if got := rec.stdins[len(rec.stdins)-1]; got != `{"cluster_name": "${NAME}"}` {
		t.Errorf("Expand stdin = %q, want the config", got)
	}
	if c := rec.cmds[len(rec.cmds)-1]; c.Stderr != io.Discard {
		t.Errorf("Expand stderr = %v, want io.Discard", c.Stderr)
	}
	if _, err := prov.Expand(t.Context(), filepath.Join(t.TempDir(), "none.json")); err == nil {
		t.Error("Expand of a config that does not exist: no error")
	}
	_ = h.r.bashProvision(t.Context(), "test.dom", false)
	_ = h.r.bashProvision(t.Context(), "test.dom", true)

	wantArgs := [][]string{
		{"-c", providerProbeScript, "lo-recover-provider", "hetzner"},
		{"-c", providerCallScript, "lo-recover-provider", "hetzner", "provider::doctor", "/cfg"},
		{"-c", providerCallScript, "lo-recover-provider", "hetzner", "provider::rebuild", "/cfg", "/wd"},
		{"-c", providerCallScript, "lo-recover-provider", "hetzner", "provider::output", "/cfg"},
		{"-c", providerCallScript, "lo-recover-provider", "hetzner", "envsubst"},
		{"-c", provisionScript, "lo-recover-provision", "test.dom", "0"},
		{"-c", provisionScript, "lo-recover-provision", "test.dom", "1"},
	}
	if len(rec.cmds) != len(wantArgs) {
		t.Fatalf("%d children, want %d", len(rec.cmds), len(wantArgs))
	}
	p := h.r.Paths
	for i, c := range rec.cmds {
		if c.Name != "bash" || strings.Join(c.Args, "\x00") != strings.Join(wantArgs[i], "\x00") {
			t.Errorf("child %d: %s %q", i, c.Name, c.Args)
		}
		if c.Dir != p.Base {
			t.Errorf("child %d: dir = %q", i, c.Dir)
		}
		env := strings.Join(c.Env, "\n")
		for _, want := range []string{"PATH_BASE=" + p.Base, "PATH_BIN=" + p.Bin, "PATH_LOK8S=" + p.Lok8s, "PATH_CLUSTERS=" + p.Clusters, "PATH_SCRIPTS=" + p.Lok8s, "PATH_SECRETS=" + filepath.Join(p.Base, ".secrets")} {
			if !strings.Contains(env, want) {
				t.Errorf("child %d: env missing %q", i, want)
			}
		}
		// shimEnv order: .bin ends up first, then .lok8s, then the inherited PATH.
		if !strings.HasPrefix(c.Env[0], "PATH="+p.Bin+string(os.PathListSeparator)+p.Lok8s+string(os.PathListSeparator)) {
			t.Errorf("child %d: PATH = %q", i, c.Env[0])
		}
	}
	// Without a tree in the project the children source the cache copy.
	cacheRoot := t.TempDir()
	t.Setenv(assets.EnvCacheHome, cacheRoot)
	bare := newHarness(t)
	os.Remove(filepath.Join(bare.r.Paths.Lok8s, "lo"))
	rec2 := &argvRecorder{probe: "rebuild\ndoctor\n"}
	bare.r.Exec = rec2
	if _, err := bare.r.bashProvider(t.Context(), "hetzner"); err != nil {
		t.Fatal(err)
	}
	tree := filepath.Join(cacheRoot, "lok8s", assets.Version(), "lok8s")
	if env := strings.Join(rec2.cmds[0].Env, "\n"); !strings.Contains(env, "PATH_LOK8S="+tree+"\n") || !strings.Contains(env, "PATH_BASE="+bare.r.Paths.Base+"\n") {
		t.Errorf("cache env: %q", env)
	}
	if _, err := os.Stat(filepath.Join(tree, "libs", "recover")); err != nil {
		t.Errorf("cache tree not extracted: %v", err)
	}

	// The scripts hold the load-bearing pieces verbatim.
	for _, want := range []string{`provider::load "${1}" >/dev/null`, "declare -F provider::rebuild", "declare -F provider::doctor"} {
		if !strings.Contains(providerProbeScript, want) {
			t.Errorf("probe script missing %q", want)
		}
	}
	for _, want := range []string{"import ^libs/provision", "import ^libs/bootstrap", "import ^libs/kubehz/main", "import ^libs/inventory/main", "import ^libs/gitops", "force=1\nbootstrap_allow_unpinned=\"${2}\"\nprovision::dispatch \"${1}\""} {
		if !strings.Contains(provisionScript, want) {
			t.Errorf("provision script missing %q", want)
		}
	}
	// A failing probe is a failed load.
	h.r.Exec = &argvRecorder{fail: true}
	if _, err := h.r.bashProvider(t.Context(), "nosuch"); err == nil {
		t.Error("failed probe must fail the load")
	}
}

// The provision child gets the host key opt-outs of lo recover in its
// environment, both names in every run: empty and "0" without the flags.
// No other child gets them.
func TestBashProvisionCarriesTheHostKeyOptOuts(t *testing.T) {
	h := newHarness(t)
	rec := &argvRecorder{probe: "rebuild\ndoctor\n"}
	h.r.Exec = rec
	_ = h.r.bashProvision(t.Context(), "test.dom", false)
	h.r.TrustHostKeys = []string{"cp-0=SHA256:fdpifSZgtMA8d8oWMAKYSZY3op/bzOVByGAqb6VFBEk", "worker-0=SHA256:a5nKWJuQVNgxGJNZfo9ZO+pJQORRB7xzbDp8/jWOHwE"}
	h.r.AcceptNewHostKeys = true
	_ = h.r.bashProvision(t.Context(), "test.dom", false)
	prov, err := h.r.bashProvider(t.Context(), "hetzner")
	if err != nil {
		t.Fatal(err)
	}
	_ = prov.Rebuild(t.Context(), "/cfg", "/wd")
	if len(rec.cmds) != 4 {
		t.Fatalf("%d children, want 4", len(rec.cmds))
	}
	tail := func(env []string) string { return strings.Join(env[len(env)-2:], "|") }
	if got := tail(rec.cmds[0].Env); got != "LOK8S_TRUST_HOST_KEYS=|LOK8S_ACCEPT_NEW_HOST_KEYS=0" {
		t.Errorf("without the flags: %q", got)
	}
	if got := tail(rec.cmds[1].Env); got != "LOK8S_TRUST_HOST_KEYS=cp-0=SHA256:fdpifSZgtMA8d8oWMAKYSZY3op/bzOVByGAqb6VFBEk\nworker-0=SHA256:a5nKWJuQVNgxGJNZfo9ZO+pJQORRB7xzbDp8/jWOHwE|LOK8S_ACCEPT_NEW_HOST_KEYS=1" {
		t.Errorf("with the flags: %q", got)
	}
	for _, c := range rec.cmds[2:] {
		if strings.Contains(strings.Join(c.Env, "\n"), "LOK8S_TRUST_HOST_KEYS") {
			t.Errorf("child %q got the host key opt-outs", c.Args[2:])
		}
	}
}
