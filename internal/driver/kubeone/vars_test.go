package kubeone

// vars_test.go covers the variable extraction in vars.go.

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestExtractVarsDefaults(t *testing.T) {
	clearVarEnv(t)
	d, _, _, _ := testDriver(t, nil)
	cy := writeSpec(t, d, testSpecYAML)

	if err := d.ExtractVars(t.Context(), cy); err != nil {
		t.Fatal(err)
	}
	want := map[string]string{
		"CLUSTER_NAME":                   "test-prod",
		"K8S_VERSION":                    "v1.35.5",
		"POD_SUBNET":                     "10.244.0.0/16",
		"SERVICE_SUBNET":                 "10.96.0.0/12",
		"CP_REPLICAS":                    "1",
		"CNI_PLUGIN":                     "canal",
		"CSI_PLUGIN":                     "external", // Ceph-first default (BREAKING vs old specs)
		"KUBE_PROXY_SKIP":                "false",
		"SSH_USER":                       "root",
		"SSH_PORT":                       "22",
		"ADDONS_ENABLED":                 "false",
		"ADDONS_PATH":                    "./addons",
		"LOK8S_SPEC_OIDC_USERNAMECLAIM":  "sub",
		"LOK8S_SPEC_OIDC_USERNAMEPREFIX": "oidc:",
		"LOK8S_SPEC_OIDC_GROUPSCLAIM":    "groups",
		"LOK8S_SPEC_OIDC_GROUPSPREFIX":   "oidc:",
		"LOK8S_SPEC_OIDC_ISSUER":         "",
		"LOK8S_SPEC_OIDC_CLIENTID":       "",
	}
	for k, v := range want {
		if got := os.Getenv(k); got != v {
			t.Errorf("%s = %q, want %q", k, got, v)
		}
	}
	// The export does not read the provider: GenerateConfig does.
	if v, ok := os.LookupEnv("CLOUD_PROVIDER"); ok {
		t.Errorf("CLOUD_PROVIDER = %q after ExtractVars, want it unset", v)
	}
}

func TestExtractVarsKubeProxyEnum(t *testing.T) {
	clearVarEnv(t)
	d, _, errBuf, _ := testDriver(t, nil)

	cy := writeSpec(t, d, testSpecYAML+"  network:\n    kubeProxy: disabled\n")
	if err := d.ExtractVars(t.Context(), cy); err != nil {
		t.Fatal(err)
	}
	if os.Getenv("KUBE_PROXY_SKIP") != "true" {
		t.Fatalf("disabled → KUBE_PROXY_SKIP = %q, want true", os.Getenv("KUBE_PROXY_SKIP"))
	}

	// A YAML bool `kubeProxy: false` is NOT recognized as disable — yq's
	// `// "enabled"` treats false as falsy and yields the default.
	cy = writeSpec(t, d, testSpecYAML+"  network:\n    kubeProxy: false\n")
	if err := d.ExtractVars(t.Context(), cy); err != nil {
		t.Fatal(err)
	}
	if os.Getenv("KUBE_PROXY_SKIP") != "false" {
		t.Fatalf("bool false must read as the default 'enabled'")
	}

	// The string enum rejects anything else, verbatim message.
	cy = writeSpec(t, d, testSpecYAML+"  network:\n    kubeProxy: nope\n")
	if err := d.ExtractVars(t.Context(), cy); err == nil {
		t.Fatal("expected failure")
	}
	if !strings.Contains(errBuf.String(), "extract_vars: invalid spec.network.kubeProxy 'nope' (expected 'enabled' or 'disabled')") {
		t.Errorf("stderr = %q", errBuf.String())
	}
}

func TestExtractVarsSSHFromProviderOutput(t *testing.T) {
	clearVarEnv(t)
	prov := &fakeProvider{output: []byte(`{"access":[{"user":"admin","port":2222,"privateKey":"~/.ssh/k","publicKey":"~/.ssh/k.pub"}]}`)}
	d, _, _, _ := testDriver(t, prov)
	cy := writeSpec(t, d, testSpecYAML)

	if err := d.ExtractVars(t.Context(), cy); err != nil {
		t.Fatal(err)
	}
	if os.Getenv("SSH_USER") != "admin" || os.Getenv("SSH_PORT") != "2222" {
		t.Fatalf("SSH from provider output: user=%q port=%q", os.Getenv("SSH_USER"), os.Getenv("SSH_PORT"))
	}
	if os.Getenv("SSH_PRIVATE_KEY") != "~/.ssh/k" {
		t.Fatalf("SSH_PRIVATE_KEY = %q", os.Getenv("SSH_PRIVATE_KEY"))
	}
}

// noProviderSpec is testSpecYAML without its spec.provider block.
func noProviderSpec(t *testing.T) string {
	t.Helper()
	s := strings.Replace(testSpecYAML, "  provider:\n    name: hetzner\n", "", 1)
	if s == testSpecYAML {
		t.Fatal("the test spec has no spec.provider block to remove")
	}
	return s
}

// hostedSpecYAML has the shape of tests/fixtures/kubehz-hosted.lok8s.yaml:
// kubehz runs the control plane, and the spec has no provider, hcloud or
// aws section.
const hostedSpecYAML = `apiVersion: cluster.lok8s.dev/v1beta1
kind: KubeOne
metadata:
  name: hosted-test
spec:
  kubernetes:
    version: "v1.31.10"
  cluster:
    domain: hosted.kubehz.dev
    namespace: default
  kubehz:
    hosting: hosted
    access: managed
    apiUrl: https://api.kubehz.dev
  runner:
    type: hetzner
    location: fsn1
`

// Export does not read the provider (bash: kubeone::extract_vars): only
// the manifest reads it (GenerateConfig). So a hosted spec with no provider
// section exports its variables. hack/parity-orchestrate.sh runs lo
// bootstrap on the same shape on both sides.
func TestExportGoesOnWithNoProvider(t *testing.T) {
	clearVarEnv(t)
	d, _, errBuf, _ := testDriver(t, nil)
	writeSpec(t, d, hostedSpecYAML)

	if err := d.Export(t.Context(), "test.lok8s.dev"); err != nil {
		t.Fatalf("Export of a hosted spec with no provider: %v (stderr %q)", err, errBuf.String())
	}
	if errBuf.Len() != 0 {
		t.Errorf("stderr = %q, want nothing", errBuf.String())
	}
	if v, ok := os.LookupEnv("CLOUD_PROVIDER"); ok {
		t.Errorf("CLOUD_PROVIDER = %q after Export, want it unset", v)
	}
	for k, want := range map[string]string{
		"CLUSTER_NAME":              "hosted-test",
		"LOK8S_SPEC_CLUSTER_DOMAIN": "hosted.kubehz.dev",
		"ADDONS_PATH":               "./addons",
	} {
		if got := os.Getenv(k); got != want {
			t.Errorf("%s = %q, want %q", k, got, want)
		}
	}
}

// A spec with no provider stops GenerateConfig at the error line of
// provider::detect, before the render: no CLOUD_PROVIDER and no manifest.
// The bash twin (kubeone::generate_config) returns 1 at the same spot
// (tests/unit/kubeone_provider_test.bats).
func TestGenerateConfigStopsOnASpecWithNoProvider(t *testing.T) {
	d, cy, outDir := genDriver(t)
	errBuf := d.deps.Stderr.(interface{ String() string })
	writeSpec(t, d, noProviderSpec(t))

	if err := d.GenerateConfig(t.Context(), cy, "", outDir); err == nil {
		t.Fatal("GenerateConfig of a spec with no provider returned nil")
	}
	if want := "No provider found in cluster spec: " + cy; !strings.Contains(errBuf.String(), want) {
		t.Errorf("stderr = %q, want a line with %q", errBuf.String(), want)
	}
	if v, ok := os.LookupEnv("CLOUD_PROVIDER"); ok {
		t.Errorf("CLOUD_PROVIDER = %q after the stop, want it unset", v)
	}
	if _, err := os.Stat(filepath.Join(outDir, "kubeone.yaml")); !os.IsNotExist(err) {
		t.Errorf("kubeone.yaml after the stop: stat error %v, want no file", err)
	}
}

// detectProvider reads spec.provider.name with the rule of `//` in
// provider::detect: name: false is no name. With no name, the provider
// comes from spec.hcloud or spec.aws, with the rule of `yq -e`: false and a
// null are no value, False and an alias are one. A merge key (<<) has the
// rule of yq --yaml-fix-merge-anchor-to-spec: a key of the map wins over a
// merged key, and the first merged map wins. Only GenerateConfig reads the
// provider, and lo provision loads the provider plugin from
// spec.provider.name, which wins here: so the inference from spec.hcloud
// and spec.aws runs only in these tables. The same rows are in
// tests/unit/kubeone_provider_test.bats and in the CAPI twin.
func TestDetectProviderReadsTheLegacyProviderAsYqDashE(t *testing.T) {
	base := noProviderSpec(t)
	for _, tc := range []struct {
		name, spec, want string
	}{
		{"hcloud false", "  hcloud: false\n", ""},
		{"hcloud null", "  hcloud: null\n", ""},
		{"hcloud False", "  hcloud: False\n", "hetzner"},
		{"hcloud an empty map", "  hcloud: {}\n", "hetzner"},
		{"hcloud an alias of false", "  extra: &f false\n  hcloud: *f\n", "hetzner"},
		{"hcloud false, aws a map", "  hcloud: false\n  aws: {region: x}\n", "aws"},
		{"aws false", "  aws: false\n", ""},
		{"aws FALSE", "  aws: FALSE\n", "aws"},
		{"name false", "  provider:\n    name: false\n", ""},
		{"name false, hcloud an empty map", "  provider:\n    name: false\n  hcloud: {}\n", "hetzner"},
		{"name a tagged no", "  provider:\n    name: !!bool no\n", ""},
		{"a merged name", "  p: &p {name: hetzner}\n  provider:\n    <<: *p\n", "hetzner"},
		{"a local name, then a merged name", "  p: &p {name: hetzner}\n  provider:\n    name: aws\n    <<: *p\n", "aws"},
		{"a local hcloud false, then a merged map", "  m: &m {hcloud: {}}\n  hcloud: false\n  <<: *m\n", ""},
		{"a merge list, the first map with hcloud false", "  a: &a {hcloud: false}\n  b: &b {hcloud: {}}\n  <<: [*a, *b]\n", ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			path := filepath.Join(t.TempDir(), "cluster.lok8s.yaml")
			if err := os.WriteFile(path, []byte(base+tc.spec), 0o600); err != nil {
				t.Fatal(err)
			}
			spec, err := loadClusterSpec(path)
			if err != nil {
				t.Fatalf("loadClusterSpec: %v", err)
			}
			var errBuf strings.Builder
			got, err := detectProvider(spec, path, &errBuf)
			if tc.want == "" {
				if err == nil {
					t.Fatalf("detectProvider = %q, want the stop", got)
				}
				if want := "No provider found in cluster spec: " + path; !strings.Contains(errBuf.String(), want) {
					t.Errorf("stderr = %q, want a line with %q", errBuf.String(), want)
				}
				return
			}
			if err != nil {
				t.Fatalf("detectProvider: %v (stderr %q)", err, errBuf.String())
			}
			if got != tc.want {
				t.Errorf("detectProvider = %q, want %q", got, tc.want)
			}
		})
	}
}

// The AWS region is
// `yq --yaml-fix-merge-anchor-to-spec -r '.spec.aws.region // "eu-central-1"'`
// in the bash config. A scalar spec.aws must not stop the decode of the
// spec. The rows are the output of yq v4.54.3, with two exceptions. A map region is
// "" here and its YAML in the bash. A list spec.aws fails the yq read, so
// the bash region is empty, and "" here. The region check refuses each "".
func TestAWSRegionReadsAsYq(t *testing.T) {
	for _, tc := range []struct{ name, spec, want string }{
		{"no spec.aws", "  other: 1\n", "eu-central-1"},
		{"aws false", "  aws: false\n", "eu-central-1"},
		{"aws FALSE", "  aws: FALSE\n", "eu-central-1"},
		{"aws a string", "  aws: x\n", "eu-central-1"},
		{"region set", "  aws:\n    region: eu-west-1\n", "eu-west-1"},
		{"region null", "  aws:\n    region: ~\n", "eu-central-1"},
		{"region false", "  aws:\n    region: false\n", "eu-central-1"},
		{"region False", "  aws:\n    region: False\n", "eu-central-1"},
		{"region a tagged no", "  aws:\n    region: !!bool no\n", "eu-central-1"},
		{"region empty", "  aws:\n    region: \"\"\n", ""},
		{"region a map", "  aws:\n    region: {a: b}\n", ""},
		{"aws an alias of a map", "  extra: &r {region: eu-north-1}\n  aws: *r\n", "eu-north-1"},
		{"aws a list", "  aws: [a]\n", ""},
		{"aws an empty list", "  aws: []\n", ""},
		{"aws an alias of a list", "  extra: &l [a]\n  aws: *l\n", ""},
		{"a merged region", "  r: &r {region: eu-north-1}\n  aws:\n    <<: *r\n", "eu-north-1"},
		{"a local region, then a merged region", "  r: &r {region: eu-north-1}\n  aws:\n    region: eu-west-1\n    <<: *r\n", "eu-west-1"},
		{"a merge list of two regions", "  a: &a {region: eu-north-1}\n  b: &b {region: eu-west-1}\n  aws:\n    <<: [*a, *b]\n", "eu-north-1"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			path := filepath.Join(t.TempDir(), "cluster.lok8s.yaml")
			if err := os.WriteFile(path, []byte("spec:\n"+tc.spec), 0o600); err != nil {
				t.Fatal(err)
			}
			spec, err := loadClusterSpec(path)
			if err != nil {
				t.Fatalf("loadClusterSpec: %v", err)
			}
			if got := awsRegion(&spec.Spec.AWS); got != tc.want {
				t.Errorf("awsRegion = %q, want %q", got, tc.want)
			}
		})
	}
}

func TestOIDCHTTPSBoundary(t *testing.T) {
	clearVarEnv(t)
	d, _, errBuf, _ := testDriver(t, nil)
	cy := writeSpec(t, d, testSpecYAML+"  oidc:\n    issuer: http://id.example.com\n    clientID: kubectl\n")
	if err := d.ExtractVars(t.Context(), cy); err == nil {
		t.Fatal("expected failure — plain-http issuer must not pass the boundary")
	}
	if !strings.Contains(errBuf.String(), "spec.oidc.issuer must be an https:// URL, got 'http://id.example.com'") {
		t.Errorf("stderr = %q", errBuf.String())
	}
}
