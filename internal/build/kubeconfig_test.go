package build

import (
	"bytes"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"gopkg.in/yaml.v3"

	"github.com/kernpilot/lok8s/internal/config"
)

func testPaths(t *testing.T) *config.Paths {
	t.Helper()
	base := t.TempDir()
	return &config.Paths{
		Base:     base,
		Bin:      filepath.Join(base, ".bin"),
		Lok8s:    filepath.Join(base, ".lok8s"),
		Clusters: filepath.Join(base, "clusters"),
	}
}

func TestAmbientClusterName(t *testing.T) {
	p := testPaths(t)
	t.Setenv("LOK8S_CLUSTER_NAME", "")
	os.Unsetenv("LOK8S_CLUSTER_NAME")

	if got := AmbientClusterName(p, "d1", ""); got != "local" {
		t.Errorf("default = %q, want local", got)
	}
	t.Setenv("LOK8S_CLUSTER_NAME", "envname")
	if got := AmbientClusterName(p, "d1", ""); got != "envname" {
		t.Errorf("env = %q, want envname", got)
	}
	if got := AmbientClusterName(p, "d1", "flagname"); got != "flagname" {
		t.Errorf("flag = %q, want flagname", got)
	}
	writeFileT(t, filepath.Join(p.Clusters, "d1", "cluster.lok8s.yaml"), "metadata:\n  name: specname\n")
	if got := AmbientClusterName(p, "d1", "flagname"); got != "specname" {
		t.Errorf("spec metadata.name must win, got %q", got)
	}
	if got := AmbientKubeconfig(p, "d1", ""); got != filepath.Join(p.Base, ".kubeconfig", "specname.yaml") {
		t.Errorf("AmbientKubeconfig = %q", got)
	}
}

// aliasRatioSpec is a spec whose metadata is an alias of a mapping with
// 1001 keys, after twenty values under spec. yaml.v3 stops a decode when
// more than 99 % of more than 1000 node reads come through an alias. The
// decode of the build subset (specDoc) reads the twenty values too and
// passes; a decode of metadata alone does not.
func aliasRatioSpec() string {
	var b strings.Builder
	b.WriteString("m: &m\n  name: a\n")
	for i := range 1000 {
		fmt.Fprintf(&b, "  k%04d: 1\n", i)
	}
	b.WriteString("spec:\n  gitops:\n    age:\n")
	for i := range 20 {
		fmt.Fprintf(&b, "      - s%02d\n", i)
	}
	b.WriteString("metadata: *m\n")
	return b.String()
}

// The ambient name reads metadata.name as the bash entrypoint reads it, on
// its own. The decode of the build subset gives it when that decode works,
// also through a merge key or an alias. When yaml.v3 refuses another part
// of the subset, metadata is decoded alone, so the name does not fall back
// to the flag, the env or "local". A spec whose metadata that decode
// refuses too keeps the fallback (want ""), also when that decode set the
// name before its error (a merge of a scalar after the name). The
// string for the list spec.gitops.age makes the subset decode fail, so
// the rows with it read the merged and the aliased name through the
// decode of metadata alone. The bash entrypoint reads the
// last metadata of a file with metadata twice, and the bootstrap check
// refuses that file.
func TestAmbientClusterNameReadsMetadataOnItsOwn(t *testing.T) {
	p := testPaths(t)
	t.Setenv("LOK8S_CLUSTER_NAME", "envname")
	spec := filepath.Join(p.Clusters, "d1", "cluster.lok8s.yaml")
	for _, tc := range []struct{ name, src, want string }{
		{"a merge key in metadata", "m: &m {name: merged}\nmetadata:\n  <<: *m\n", "merged"},
		{"an alias as the name", "n: &n real\nmetadata:\n  name: *n\n", "real"},
		{"a merge key in metadata, a string for the list", "m: &m {name: merged}\nmetadata:\n  <<: *m\nspec:\n  gitops:\n    age: abc\n", "merged"},
		{"an alias as the name, a string for the list", "n: &n real\nmetadata:\n  name: *n\nspec:\n  gitops:\n    age: abc\n", "real"},
		{"a merge cycle under spec", "metadata: {name: a}\nbase: &b {<<: *b}\nspec: {<<: *b}\n", "a"},
		{"a field twice in spec", "metadata: {name: a}\nspec:\n  build: {}\n  build: {}\n", "a"},
		{"a string for the list spec.gitops.age", "metadata: {name: a}\nspec:\n  gitops:\n    age: abc\n", "a"},
		{"many reads through an alias", aliasRatioSpec(), "a"},
		{"a list as the name", "metadata: {name: [a]}\n", ""},
		{"metadata twice", "metadata: {name: a}\nmetadata: {name: b}\n", ""},
		{"a merge of a scalar in metadata, after the name", "metadata: {name: a, <<: 3}\n", ""},
	} {
		writeFileT(t, spec, tc.src)
		withFlag, withEnv := tc.want, tc.want
		if tc.want == "" {
			withFlag, withEnv = "flagname", "envname"
		}
		if got := AmbientClusterName(p, "d1", "flagname"); got != withFlag {
			t.Errorf("%s: AmbientClusterName with a flag = %q, want %q", tc.name, got, withFlag)
		}
		if got := AmbientClusterName(p, "d1", ""); got != withEnv {
			t.Errorf("%s: AmbientClusterName with no flag = %q, want %q", tc.name, got, withEnv)
		}
	}
	// The fixture shows the order of the two decodes only when a decode of
	// metadata alone stops on the alias limit of yaml.v3.
	var meta metadataDoc
	if err := yaml.Unmarshal([]byte(aliasRatioSpec()), &meta); err == nil {
		t.Errorf("a decode of metadata alone read the alias fixture (name %q): the fixture does not test the order of the two decodes", meta.Metadata.Name)
	}
}

func TestResolveKubeconfigForDomainDeployRef(t *testing.T) {
	p := testPaths(t)
	writeFileT(t, filepath.Join(p.Clusters, "dep", "deploy.lok8s.yaml"), "spec:\n  clusterRef:\n    domain: target\n")
	writeFileT(t, filepath.Join(p.Clusters, "target", "cluster.lok8s.yaml"), "metadata:\n  name: tgt\n")

	// No secret.<ref>.yaml, no <name>.yaml → canonical secret path anyway.
	t.Setenv("KUBECONFIG", "/ambient")
	var errBuf bytes.Buffer
	if err := ResolveKubeconfigForDomain(p, "dep", "", &errBuf); err != nil {
		t.Fatalf("unexpected error: %v (%s)", err, errBuf.String())
	}
	want := filepath.Join(p.Base, ".kubeconfig", "secret.target.yaml")
	if got := os.Getenv("KUBECONFIG"); got != want {
		t.Errorf("KUBECONFIG = %q, want %q", got, want)
	}

	// metadata.name fallback fires when secret.<ref>.yaml is absent and
	// <name>.yaml exists.
	writeFileT(t, filepath.Join(p.Base, ".kubeconfig", "tgt.yaml"), "clusters: []\n")
	if err := ResolveKubeconfigForDomain(p, "dep", "", &errBuf); err != nil {
		t.Fatal(err)
	}
	want = filepath.Join(p.Base, ".kubeconfig", "tgt.yaml")
	if got := os.Getenv("KUBECONFIG"); got != want {
		t.Errorf("fallback KUBECONFIG = %q, want %q", got, want)
	}

	// The canonical secret.<ref>.yaml wins when present.
	writeFileT(t, filepath.Join(p.Base, ".kubeconfig", "secret.target.yaml"), "clusters: []\n")
	if err := ResolveKubeconfigForDomain(p, "dep", "", &errBuf); err != nil {
		t.Fatal(err)
	}
	want = filepath.Join(p.Base, ".kubeconfig", "secret.target.yaml")
	if got := os.Getenv("KUBECONFIG"); got != want {
		t.Errorf("canonical KUBECONFIG = %q, want %q", got, want)
	}
}

func TestResolveKubeconfigForDomainOverrideAndAmbient(t *testing.T) {
	p := testPaths(t)
	writeFileT(t, filepath.Join(p.Clusters, "c1", "cluster.lok8s.yaml"), "metadata:\n  name: c1\n")

	// Cluster domain without override: ambient KUBECONFIG untouched.
	t.Setenv("KUBECONFIG", "/ambient")
	var errBuf bytes.Buffer
	if err := ResolveKubeconfigForDomain(p, "c1", "", &errBuf); err != nil {
		t.Fatal(err)
	}
	if got := os.Getenv("KUBECONFIG"); got != "/ambient" {
		t.Errorf("no ref must keep ambient KUBECONFIG, got %q", got)
	}

	// Cluster domain WITH --cluster-override follows the override.
	if err := ResolveKubeconfigForDomain(p, "c1", "other", &errBuf); err != nil {
		t.Fatal(err)
	}
	want := filepath.Join(p.Base, ".kubeconfig", "secret.other.yaml")
	if got := os.Getenv("KUBECONFIG"); got != want {
		t.Errorf("override KUBECONFIG = %q, want %q", got, want)
	}
}

func TestResolveKubeconfigForDomainBadRef(t *testing.T) {
	p := testPaths(t)
	writeFileT(t, filepath.Join(p.Clusters, "dep", "deploy.lok8s.yaml"), "spec: {}\n")
	var errBuf bytes.Buffer
	if err := ResolveKubeconfigForDomain(p, "dep", "", &errBuf); err == nil {
		t.Fatal("missing clusterRef must fail")
	}
	if want := "deploy.lok8s.yaml for dep missing spec.clusterRef.domain"; !bytes.Contains(errBuf.Bytes(), []byte(want)) {
		t.Errorf("stderr = %q, want it to contain %q", errBuf.String(), want)
	}
}

func TestRenderKubeconfigPassB(t *testing.T) {
	t.Parallel()
	p := testPaths(t)
	writeFileT(t, filepath.Join(p.Clusters, "d", "cluster.lok8s.yaml"), "metadata:\n  name: named\n")

	// Neither file exists → canonical secret path (may be nonexistent —
	// tolerated).
	want := filepath.Join(p.Base, ".kubeconfig", "secret.d.yaml")
	if got := renderKubeconfig(p, "d"); got != want {
		t.Errorf("renderKubeconfig = %q, want %q", got, want)
	}
	// metadata.name fallback.
	writeFileT(t, filepath.Join(p.Base, ".kubeconfig", "named.yaml"), "clusters: []\n")
	want = filepath.Join(p.Base, ".kubeconfig", "named.yaml")
	if got := renderKubeconfig(p, "d"); got != want {
		t.Errorf("renderKubeconfig fallback = %q, want %q", got, want)
	}
	// secret.<domain>.yaml wins.
	writeFileT(t, filepath.Join(p.Base, ".kubeconfig", "secret.d.yaml"), "clusters: []\n")
	want = filepath.Join(p.Base, ".kubeconfig", "secret.d.yaml")
	if got := renderKubeconfig(p, "d"); got != want {
		t.Errorf("renderKubeconfig canonical = %q, want %q", got, want)
	}
}

func TestResolveAPI(t *testing.T) {
	p := testPaths(t)
	domainDir := filepath.Join(p.Clusters, "d")
	kc := filepath.Join(p.Base, ".kubeconfig", "api.yaml")
	writeFileT(t, kc, "clusters:\n  - cluster:\n      server: https://10.0.0.9:8443\n")

	t.Setenv("KUBECONFIG", kc)
	t.Setenv("LOK8S_USER_API_HOST", "")
	t.Setenv("LOK8S_USER_API_PORT", "")
	resolveAPI(p, domainDir)
	if got := os.Getenv("LOK8S_USER_API_HOST"); got != "10.0.0.9" {
		t.Errorf("HOST = %q", got)
	}
	if got := os.Getenv("LOK8S_USER_API_PORT"); got != "8443" {
		t.Errorf("PORT = %q", got)
	}

	// No port → 6443 default.
	writeFileT(t, kc, "clusters:\n  - cluster:\n      server: https://api.example.com\n")
	resolveAPI(p, domainDir)
	if got := os.Getenv("LOK8S_USER_API_PORT"); got != "6443" {
		t.Errorf("default PORT = %q", got)
	}

	// Missing kubeconfig, no cluster spec fallback → exports untouched.
	t.Setenv("KUBECONFIG", filepath.Join(p.Base, "nope.yaml"))
	t.Setenv("LOK8S_USER_API_HOST", "prev")
	resolveAPI(p, domainDir)
	if got := os.Getenv("LOK8S_USER_API_HOST"); got != "prev" {
		t.Errorf("best-effort resolveAPI must not export on failure, got %q", got)
	}

	// metadata.name fallback path.
	writeFileT(t, filepath.Join(domainDir, "cluster.lok8s.yaml"), "metadata:\n  name: fb\n")
	writeFileT(t, filepath.Join(p.Base, ".kubeconfig", "fb.yaml"), "clusters:\n  - cluster:\n      server: https://5.6.7.8:6444\n")
	resolveAPI(p, domainDir)
	if got := os.Getenv("LOK8S_USER_API_HOST"); got != "5.6.7.8" {
		t.Errorf("fallback HOST = %q", got)
	}
	if got := os.Getenv("LOK8S_USER_API_PORT"); got != "6444" {
		t.Errorf("fallback PORT = %q", got)
	}
}
