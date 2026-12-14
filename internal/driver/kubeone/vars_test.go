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

// The fields of ExtractVars are the reads of kubeone::extract_vars. The
// rows are the output of yq v4.54.3. `yq -r '<path> // "<def>"'` prints the
// text as written, passes an empty text, and gives the default for a null
// and for each boolean false, also a tagged `!!bool no`. A bare
// `yq -r '<path>'` prints null for a missing key and the text otherwise.
// The spec decoded these fields into Go types before: then a tagged
// `!!bool no` stopped the load of the whole spec, and a field printed its Go
// value (`true` for `True`, 31 for `0x1F`).
func TestExtractVarsReadsTheFieldsAsYq(t *testing.T) {
	for _, tc := range []struct{ name, meta, spec, env, want string }{
		{"name True", "True", "", "CLUSTER_NAME", "True"},
		{"name a tagged no", "!!bool no", "", "CLUSTER_NAME", "no"},
		{"no version", "test-prod", "", "K8S_VERSION", "null"},
		{"version a float", "test-prod", "  kubernetes:\n    version: 1.30\n", "K8S_VERSION", "1.30"},
		{"version a tagged no", "test-prod", "  kubernetes:\n    version: !!bool no\n", "K8S_VERSION", "no"},
		{"replicas True", "test-prod", "  controlPlane:\n    replicas: True\n", "CP_REPLICAS", "True"},
		{"replicas a hex int", "test-prod", "  controlPlane:\n    replicas: 0x1F\n", "CP_REPLICAS", "0x1F"},
		{"replicas 03", "test-prod", "  controlPlane:\n    replicas: 03\n", "CP_REPLICAS", "03"},
		{"replicas a tagged no", "test-prod", "  controlPlane:\n    replicas: !!bool no\n", "CP_REPLICAS", "1"},
		{"replicas a tagged yes", "test-prod", "  controlPlane:\n    replicas: !!bool yes\n", "CP_REPLICAS", "yes"},
		{"replicas FALSE", "test-prod", "  controlPlane:\n    replicas: FALSE\n", "CP_REPLICAS", "1"},
		{"replicas null", "test-prod", "  controlPlane:\n    replicas: ~\n", "CP_REPLICAS", "1"},
		{"replicas a quoted false", "test-prod", "  controlPlane:\n    replicas: \"false\"\n", "CP_REPLICAS", "false"},
		{"cni a tagged no", "test-prod", "  network:\n    cni: !!bool no\n", "CNI_PLUGIN", "canal"},
		{"cni False", "test-prod", "  network:\n    cni: False\n", "CNI_PLUGIN", "canal"},
		{"cni empty", "test-prod", "  network:\n    cni: \"\"\n", "CNI_PLUGIN", ""},
		{"csi a tagged no", "test-prod", "  network:\n    csi: !!bool no\n", "CSI_PLUGIN", "external"},
		{"podSubnet a tagged no", "test-prod", "  network:\n    podSubnet: !!bool no\n", "POD_SUBNET", "10.244.0.0/16"},
		{"serviceSubnet empty", "test-prod", "  network:\n    serviceSubnet: \"\"\n", "SERVICE_SUBNET", ""},
		{"kubeProxy a tagged no", "test-prod", "  network:\n    kubeProxy: !!bool no\n", "KUBE_PROXY_SKIP", "false"},
		{"domain False", "test-prod", "  cluster:\n    domain: False\n", "LOK8S_SPEC_CLUSTER_DOMAIN", ""},
		{"domainFilter a tagged no", "test-prod", "  dns:\n    domainFilter: !!bool no\n", "LOK8S_SPEC_DNS_DOMAINFILTER", ""},
		{"ssh user false", "test-prod", "  ssh:\n    user: false\n", "SSH_USER", "root"},
		{"ssh port a tagged no", "test-prod", "  ssh:\n    port: !!bool no\n", "SSH_PORT", "22"},
		{"ssh port a hex int", "test-prod", "  ssh:\n    port: 0x16\n", "SSH_PORT", "0x16"},
		{"addons enabled True", "test-prod", "  addons:\n    enabled: True\n", "ADDONS_ENABLED", "True"},
		{"addons enabled a tagged no", "test-prod", "  addons:\n    enabled: !!bool no\n", "ADDONS_ENABLED", "false"},
		{"addons path False", "test-prod", "  addons:\n    path: False\n", "ADDONS_PATH", "./addons"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			clearVarEnv(t)
			d, _, errBuf, _ := testDriver(t, nil)
			cy := writeSpec(t, d, "apiVersion: cluster.lok8s.dev/v1beta1\nkind: KubeOne\nmetadata:\n  name: "+tc.meta+
				"\nspec:\n  provider:\n    name: hetzner\n"+tc.spec)
			if err := d.ExtractVars(t.Context(), cy); err != nil {
				t.Fatalf("ExtractVars: %v\nstderr: %s", err, errBuf.String())
			}
			if got := os.Getenv(tc.env); got != tc.want {
				t.Errorf("%s = %q, want %q", tc.env, got, tc.want)
			}
		})
	}
}

// metadataName is the text of the name for the path of the kubeconfig, and
// "" when the name is missing or null, or the spec does not load (a map
// name). The bash reads the name with a bare yq -r: it gives null for a
// missing name, the null as the file writes it (~), and the YAML of a map.
// The last three rows hold these older differences.
func TestMetadataNameIsTheText(t *testing.T) {
	for _, tc := range []struct{ name, spec, want string }{
		{"a name", "metadata:\n  name: prod\n", "prod"},
		{"True", "metadata:\n  name: True\n", "True"},
		{"a tagged no", "metadata:\n  name: !!bool no\n", "no"},
		{"a hex int", "metadata:\n  name: 0x1F\n", "0x1F"},
		{"no name, where yq prints null", "metadata: {}\n", ""},
		{"a null, where yq prints the null as written", "metadata:\n  name: ~\n", ""},
		{"a map, which the load refuses", "metadata:\n  name: {a: b}\n", ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			path := filepath.Join(t.TempDir(), "cluster.lok8s.yaml")
			if err := os.WriteFile(path, []byte(tc.spec), 0o600); err != nil {
				t.Fatal(err)
			}
			if got := metadataName(path); got != tc.want {
				t.Errorf("metadataName = %q, want %q", got, tc.want)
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

// A scalar field of the spec that holds a map or a list stops the load
// with an error that names the field. yq -r prints such a field as YAML
// text, and yqsem.Or would give the default without an error: kubeProxy:
// [disabled] gave KUBE_PROXY_SKIP=false, a cni map gave canal. The
// typed fields of the spec refused most of these values at the load.
func TestExtractVarsRefusesAFieldThatIsNotAScalar(t *testing.T) {
	for _, tc := range []struct{ name, meta, spec, want string }{
		{"metadata.name a list", "[disabled]", "", "metadata.name must be a scalar, got a list"},
		{"metadata.name a map", "{a: b}", "", "metadata.name must be a scalar, got a map"},
		{"spec.kubernetes.version a list", "test-prod", "  kubernetes:\n    version: [disabled]\n", "spec.kubernetes.version must be a scalar, got a list"},
		{"spec.kubernetes.version a map", "test-prod", "  kubernetes:\n    version: {a: b}\n", "spec.kubernetes.version must be a scalar, got a map"},
		{"spec.cluster.domain a list", "test-prod", "  cluster:\n    domain: [disabled]\n", "spec.cluster.domain must be a scalar, got a list"},
		{"spec.cluster.domain a map", "test-prod", "  cluster:\n    domain: {a: b}\n", "spec.cluster.domain must be a scalar, got a map"},
		{"spec.dns.domainFilter a list", "test-prod", "  dns:\n    domainFilter: [disabled]\n", "spec.dns.domainFilter must be a scalar, got a list"},
		{"spec.dns.domainFilter a map", "test-prod", "  dns:\n    domainFilter: {a: b}\n", "spec.dns.domainFilter must be a scalar, got a map"},
		{"spec.network.podSubnet a list", "test-prod", "  network:\n    podSubnet: [disabled]\n", "spec.network.podSubnet must be a scalar, got a list"},
		{"spec.network.podSubnet a map", "test-prod", "  network:\n    podSubnet: {a: b}\n", "spec.network.podSubnet must be a scalar, got a map"},
		{"spec.network.serviceSubnet a list", "test-prod", "  network:\n    serviceSubnet: [disabled]\n", "spec.network.serviceSubnet must be a scalar, got a list"},
		{"spec.network.serviceSubnet a map", "test-prod", "  network:\n    serviceSubnet: {a: b}\n", "spec.network.serviceSubnet must be a scalar, got a map"},
		{"spec.network.cni a list", "test-prod", "  network:\n    cni: [disabled]\n", "spec.network.cni must be a scalar, got a list"},
		{"spec.network.cni a map", "test-prod", "  network:\n    cni: {a: b}\n", "spec.network.cni must be a scalar, got a map"},
		{"spec.network.csi a list", "test-prod", "  network:\n    csi: [disabled]\n", "spec.network.csi must be a scalar, got a list"},
		{"spec.network.csi a map", "test-prod", "  network:\n    csi: {a: b}\n", "spec.network.csi must be a scalar, got a map"},
		{"spec.network.kubeProxy a list", "test-prod", "  network:\n    kubeProxy: [disabled]\n", "spec.network.kubeProxy must be a scalar, got a list"},
		{"spec.network.kubeProxy a map", "test-prod", "  network:\n    kubeProxy: {a: b}\n", "spec.network.kubeProxy must be a scalar, got a map"},
		{"spec.controlPlane.replicas a list", "test-prod", "  controlPlane:\n    replicas: [disabled]\n", "spec.controlPlane.replicas must be a scalar, got a list"},
		{"spec.controlPlane.replicas a map", "test-prod", "  controlPlane:\n    replicas: {a: b}\n", "spec.controlPlane.replicas must be a scalar, got a map"},
		{"spec.ssh.user a list", "test-prod", "  ssh:\n    user: [disabled]\n", "spec.ssh.user must be a scalar, got a list"},
		{"spec.ssh.user a map", "test-prod", "  ssh:\n    user: {a: b}\n", "spec.ssh.user must be a scalar, got a map"},
		{"spec.ssh.port a list", "test-prod", "  ssh:\n    port: [disabled]\n", "spec.ssh.port must be a scalar, got a list"},
		{"spec.ssh.port a map", "test-prod", "  ssh:\n    port: {a: b}\n", "spec.ssh.port must be a scalar, got a map"},
		{"spec.addons.enabled a list", "test-prod", "  addons:\n    enabled: [disabled]\n", "spec.addons.enabled must be a scalar, got a list"},
		{"spec.addons.enabled a map", "test-prod", "  addons:\n    enabled: {a: b}\n", "spec.addons.enabled must be a scalar, got a map"},
		{"spec.addons.path a list", "test-prod", "  addons:\n    path: [disabled]\n", "spec.addons.path must be a scalar, got a list"},
		{"spec.addons.path a map", "test-prod", "  addons:\n    path: {a: b}\n", "spec.addons.path must be a scalar, got a map"},
		{"spec.datacenter a list", "test-prod", "  datacenter: [disabled]\n", "spec.datacenter must be a scalar, got a list"},
		{"spec.datacenter a map", "test-prod", "  datacenter: {a: b}\n", "spec.datacenter must be a scalar, got a map"},
		{"kubeProxy an alias of a list", "test-prod", "  workers: &l [disabled]\n  network:\n    kubeProxy: *l\n", "spec.network.kubeProxy must be a scalar, got a list"},
		{"datacenter an alias of a map", "test-prod", "  workers: &m {a: b}\n  datacenter: *m\n", "spec.datacenter must be a scalar, got a map"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			clearVarEnv(t)
			d, _, errBuf, _ := testDriver(t, nil)
			cy := writeSpec(t, d, "apiVersion: cluster.lok8s.dev/v1beta1\nkind: KubeOne\nmetadata:\n  name: "+tc.meta+
				"\nspec:\n  provider:\n    name: hetzner\n"+tc.spec)
			err := d.ExtractVars(t.Context(), cy)
			if err == nil || err.Error() != "cluster spec: "+tc.want {
				t.Fatalf("ExtractVars = %v, want the error %q\nstderr: %s", err, "cluster spec: "+tc.want, errBuf.String())
			}
		})
	}
}

// A field that is an alias of a scalar passes: yqsem reads the scalar that
// the alias names, where yq -r prints the alias as *name (an older
// difference).
func TestExtractVarsTakesAnAliasOfAScalar(t *testing.T) {
	clearVarEnv(t)
	d, _, errBuf, _ := testDriver(t, nil)
	cy := writeSpec(t, d, "apiVersion: cluster.lok8s.dev/v1beta1\nkind: KubeOne\nmetadata:\n  name: test-prod\n"+
		"spec:\n  provider:\n    name: hetzner\n  dns:\n    domainFilter: &c cilium\n  network:\n    cni: *c\n")
	if err := d.ExtractVars(t.Context(), cy); err != nil {
		t.Fatalf("ExtractVars: %v\nstderr: %s", err, errBuf.String())
	}
	if got := os.Getenv("CNI_PLUGIN"); got != "cilium" {
		t.Errorf("CNI_PLUGIN = %q, want %q", got, "cilium")
	}
}
