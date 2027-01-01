package kubeone

// apiserverflags_test.go pins the spec.controlPlane.apiServer.flags merge
// of kubeone::generate_config (drivers/kubeone/config,
// kubeone::_inject_apiserver_flags): the flags under
// controlPlaneComponents.apiServer.flags, each value as a string, the rest
// of the manifest unchanged, the specs that change nothing, and the
// refusals. The bats twin is tests/unit/kubeone_apiserver_flags_test.bats;
// TestAPIServerFlagsMatchBash runs the bash reader on the same specs.

import (
	"errors"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/testutil"
	"github.com/kernpilot/lok8s/internal/yqsem"
)

// flagsSpec is a spec.controlPlane block with the given flags lines
// (indented under flags).
func flagsSpec(flags string) string {
	return "  controlPlane:\n    apiServer:\n      flags:\n" + flags
}

// manifestFlags is controlPlaneComponents.apiServer.flags of the rendered
// manifest.
func manifestFlags(t *testing.T, outDir string) map[string]any {
	t.Helper()
	doc := parseManifest(t, filepath.Join(outDir, "kubeone.yaml"))
	flags, ok := dig(t, doc, "controlPlaneComponents", "apiServer", "flags").(map[string]any)
	if !ok {
		t.Fatalf("controlPlaneComponents.apiServer.flags missing: %v", doc["controlPlaneComponents"])
	}
	return flags
}

func TestGenerateConfigInjectsAPIServerFlags(t *testing.T) {
	d, cy, outDir := genDriver(t)
	testutil.WriteFile(t, cy, testSpecYAML+`  oidc:
    issuer: https://id.example.com
    clientID: kubectl
`+flagsSpec(`        etcd-servers: https://192.0.2.11:2379,https://192.0.2.12:2379
        shutdown-delay-duration: 10s
        profiling: false
        max-requests-inflight: 800
        goaway-chance: 0.001
        enable-priority-and-fairness: True
        service-account-issuer: "https://kubernetes.default.svc"
`))
	if err := d.GenerateConfig(t.Context(), cy, "hetzner", outDir); err != nil {
		t.Fatal(err)
	}
	// Each value is a string, as KubeOne reads a map of strings: a YAML
	// bool or number lands as its text.
	want := map[string]any{
		"etcd-servers":                 "https://192.0.2.11:2379,https://192.0.2.12:2379",
		"shutdown-delay-duration":      "10s",
		"profiling":                    "false",
		"max-requests-inflight":        "800",
		"goaway-chance":                "0.001",
		"enable-priority-and-fairness": "True",
		"service-account-issuer":       "https://kubernetes.default.svc",
	}
	if got := manifestFlags(t, outDir); !reflect.DeepEqual(got, want) {
		t.Errorf("controlPlaneComponents.apiServer.flags = %#v\nwant %#v", got, want)
	}
	// The sibling features survive the merge.
	doc := parseManifest(t, filepath.Join(outDir, "kubeone.yaml"))
	if got := dig(t, doc, "features", "openidConnect", "enable"); got != true {
		t.Errorf("openidConnect lost in merge: %v", got)
	}
	if got := dig(t, doc, "features", "encryptionProviders", "enable"); got != true {
		t.Errorf("encryptionProviders lost in merge: %v", got)
	}
	if cpc := doc["controlPlaneComponents"].(map[string]any); len(cpc) != 1 {
		t.Errorf("controlPlaneComponents = %v, want only apiServer", cpc)
	}
}

func TestGenerateConfigAPIServerFlagsChangeNothingElse(t *testing.T) {
	// The merge adds controlPlaneComponents and nothing else.
	d, cy, outDir := genDriver(t)
	if err := d.GenerateConfig(t.Context(), cy, "hetzner", outDir); err != nil {
		t.Fatal(err)
	}
	base := parseManifest(t, filepath.Join(outDir, "kubeone.yaml"))
	testutil.WriteFile(t, cy, testSpecYAML+flagsSpec("        shutdown-delay-duration: 10s\n"))
	if err := d.GenerateConfig(t.Context(), cy, "hetzner", outDir); err != nil {
		t.Fatal(err)
	}
	withFlags := parseManifest(t, filepath.Join(outDir, "kubeone.yaml"))
	if _, ok := withFlags["controlPlaneComponents"]; !ok {
		t.Fatal("no controlPlaneComponents in the manifest")
	}
	delete(withFlags, "controlPlaneComponents")
	if !reflect.DeepEqual(withFlags, base) {
		t.Errorf("the merge changed other content:\n got %v\nwant %v", withFlags, base)
	}
}

func TestGenerateConfigAPIServerFlagsAbsentLeavesManifestUntouched(t *testing.T) {
	// Without flags the manifest is byte for byte the one of a spec
	// without the field, and it has no controlPlaneComponents key.
	d, cy, outDir := genDriver(t)
	if err := d.GenerateConfig(t.Context(), cy, "hetzner", outDir); err != nil {
		t.Fatal(err)
	}
	base, err := os.ReadFile(filepath.Join(outDir, "kubeone.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	if _, ok := parseManifest(t, filepath.Join(outDir, "kubeone.yaml"))["controlPlaneComponents"]; ok {
		t.Fatal("no spec.controlPlane ⇒ NO controlPlaneComponents")
	}
	for name, block := range map[string]string{
		"controlPlane null":           "  controlPlane:\n",
		"controlPlane with replicas":  "  controlPlane:\n    replicas: 3\n",
		"apiServer null":              "  controlPlane:\n    apiServer:\n",
		"apiServer empty":             "  controlPlane:\n    apiServer: {}\n",
		"flags null":                  "  controlPlane:\n    apiServer:\n      flags:\n",
		"flags ~":                     "  controlPlane:\n    apiServer:\n      flags: ~\n",
		"flags an empty mapping":      "  controlPlane:\n    apiServer:\n      flags: {}\n",
		"flags an empty flow mapping": "  controlPlane: {apiServer: {flags: {}}}\n",
	} {
		t.Run(name, func(t *testing.T) {
			testutil.WriteFile(t, cy, testSpecYAML+block)
			if err := d.GenerateConfig(t.Context(), cy, "hetzner", outDir); err != nil {
				t.Fatal(err)
			}
			got, err := os.ReadFile(filepath.Join(outDir, "kubeone.yaml"))
			if err != nil {
				t.Fatal(err)
			}
			if string(got) != string(base) {
				t.Errorf("the manifest changed:\n%s\nwant\n%s", got, base)
			}
		})
	}
}

func TestReadAPIServerFlagsGivesTheTextOfEachValue(t *testing.T) {
	// The text as the file writes it, in document order: yq -r prints the
	// same text.
	d, cy, _ := genDriver(t)
	testutil.WriteFile(t, cy, testSpecYAML+flagsSpec(`        z-last-name-first: a
        bool-true: true
        bool-title: True
        int: 10
        hex: 0x1F
        float: 1.50
        duration: 10s
        quoted-int: "10"
        single-quoted: 'x y'
        tagged: !!str 5
        empty: ""
        folded: >-
          one
          two
        spaces: " x "
`))
	got, err := d.readAPIServerFlags(cy)
	if err != nil {
		t.Fatal(err)
	}
	want := []apiServerFlag{
		{"z-last-name-first", "a"}, {"bool-true", "true"}, {"bool-title", "True"},
		{"int", "10"}, {"hex", "0x1F"}, {"float", "1.50"}, {"duration", "10s"},
		{"quoted-int", "10"}, {"single-quoted", "x y"}, {"tagged", "5"}, {"empty", ""},
		{"folded", "one two"}, {"spaces", " x "},
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("flags = %#v\nwant %#v", got, want)
	}
}

func TestReadAPIServerFlagsNoFlags(t *testing.T) {
	d, cy, _ := genDriver(t)
	for name, block := range map[string]string{
		"absent":      "",
		"null":        "  controlPlane:\n",
		"empty flags": flagsSpec("        {}\n"),
	} {
		t.Run(name, func(t *testing.T) {
			testutil.WriteFile(t, cy, testSpecYAML+block)
			got, err := d.readAPIServerFlags(cy)
			if err != nil || len(got) != 0 {
				t.Errorf("flags = %v, err %v; want none", got, err)
			}
		})
	}
}

// apiServerFlagsAliases is each spec with an alias or a merge key (<<) on
// the path to the flags, and the flags that land (none: the manifest does
// not change). An alias at a hop is the node that it names, as yq reads
// .spec.controlPlane.replicas through it. A merge key follows the merge
// rule of the YAML spec: a key of the mapping wins over a merged key, and
// in a merge list the first mapping wins. The bats twin has the same cases.
var apiServerFlagsAliases = []struct {
	name, doc string
	want      map[string]any
}{
	{"an alias at controlPlane, no flags", "cp: &cp {replicas: 3}\n" + testSpecYAML + "  controlPlane: *cp\n", nil},
	{"an alias to null at controlPlane", "nul: &nul ~\n" + testSpecYAML + "  controlPlane: *nul\n", nil},
	{"an alias to an empty mapping at flags", "fl: &fl {}\n" + testSpecYAML + "  controlPlane:\n    apiServer:\n      flags: *fl\n", nil},
	{"an alias at controlPlane", "cp: &cp {replicas: 3, apiServer: {flags: {shutdown-delay-duration: 10s}}}\n" + testSpecYAML + "  controlPlane: *cp\n",
		map[string]any{"shutdown-delay-duration": "10s"}},
	{"an alias at apiServer", "as: &as {flags: {shutdown-delay-duration: 10s}}\n" + testSpecYAML + "  controlPlane:\n    apiServer: *as\n",
		map[string]any{"shutdown-delay-duration": "10s"}},
	{"an alias at flags", "fl: &fl {shutdown-delay-duration: 10s, profiling: false}\n" + testSpecYAML + "  controlPlane:\n    apiServer:\n      flags: *fl\n",
		map[string]any{"shutdown-delay-duration": "10s", "profiling": "false"}},
	{"an alias at each hop", "fl: &fl {etcd-servers: https://192.0.2.11:2379}\nas: &as {flags: *fl}\ncp: &cp {apiServer: *as}\n" + testSpecYAML + "  controlPlane: *cp\n",
		map[string]any{"etcd-servers": "https://192.0.2.11:2379"}},
	{"a merge key at controlPlane, no flags", "base: &base {replicas: 3}\n" + testSpecYAML + "  controlPlane: {<<: *base}\n", nil},
	{"a merge key at controlPlane", "base: &base {apiServer: {flags: {profiling: \"false\"}}}\n" + testSpecYAML + "  controlPlane: {<<: *base}\n",
		map[string]any{"profiling": "false"}},
	{"a merge key at apiServer", "as: &as {flags: {shutdown-delay-duration: 10s}}\n" + testSpecYAML + "  controlPlane:\n    apiServer: {<<: *as}\n",
		map[string]any{"shutdown-delay-duration": "10s"}},
	{"a key of the mapping wins over a merged key", "base: &base {apiServer: {flags: {profiling: \"false\"}}}\n" + testSpecYAML + "  controlPlane: {<<: *base, apiServer: {flags: {profiling: \"true\"}}}\n",
		map[string]any{"profiling": "true"}},
	{"a key of the mapping before the merge key wins too", "base: &base {apiServer: {flags: {profiling: \"false\"}}}\n" + testSpecYAML + "  controlPlane: {apiServer: {flags: {profiling: \"true\"}}, <<: *base}\n",
		map[string]any{"profiling": "true"}},
	{"a mapping of the spec wins over a merged text", "base: &base {apiServer: 5}\n" + testSpecYAML + "  controlPlane: {apiServer: {flags: {profiling: \"true\"}}, <<: *base}\n",
		map[string]any{"profiling": "true"}},
	{"a null of the spec wins over a merged mapping", "base: &base {apiServer: {flags: {profiling: \"false\"}}}\n" + testSpecYAML + "  controlPlane: {apiServer: ~, <<: *base}\n", nil},
	// The second mapping of the list holds another kind of value: a read
	// of the value without the merge rule of the YAML spec would take it
	// (the last mapping), so these pin the rule on the tag read and on the
	// control character read of the bash twin.
	{"a merge list: a null in the second mapping does not count", "a: &a {flags: {profiling: \"false\"}}\nb: &b {flags: {profiling: ~}}\n" + testSpecYAML + "  controlPlane:\n    apiServer: {<<: [*a, *b]}\n",
		map[string]any{"profiling": "false"}},
	{"a merge list: a line end in the second mapping does not count", "a: &a {flags: {profiling: \"false\"}}\nb: &b {flags: {profiling: \"x\\ny\"}}\n" + testSpecYAML + "  controlPlane:\n    apiServer: {<<: [*a, *b]}\n",
		map[string]any{"profiling": "false"}},
	{"the first mapping of a merge list wins", "a: &a {flags: {profiling: \"false\"}}\nb: &b {flags: {profiling: \"true\"}}\n" + testSpecYAML + "  controlPlane:\n    apiServer: {<<: [*a, *b]}\n",
		map[string]any{"profiling": "false"}},
}

func TestGenerateConfigAPIServerFlagsFollowAnAlias(t *testing.T) {
	for _, tc := range apiServerFlagsAliases {
		t.Run(tc.name, func(t *testing.T) {
			d, cy, outDir := genDriver(t)
			if err := d.GenerateConfig(t.Context(), cy, "hetzner", outDir); err != nil {
				t.Fatal(err)
			}
			base, err := os.ReadFile(filepath.Join(outDir, "kubeone.yaml"))
			if err != nil {
				t.Fatal(err)
			}
			testutil.WriteFile(t, cy, tc.doc)
			if err := d.GenerateConfig(t.Context(), cy, "hetzner", outDir); err != nil {
				t.Fatal(err)
			}
			if tc.want == nil {
				got, err := os.ReadFile(filepath.Join(outDir, "kubeone.yaml"))
				if err != nil {
					t.Fatal(err)
				}
				if string(got) != string(base) {
					t.Errorf("the manifest changed:\n%s\nwant\n%s", got, base)
				}
				return
			}
			if got := manifestFlags(t, outDir); !reflect.DeepEqual(got, tc.want) {
				t.Errorf("flags = %#v\nwant %#v", got, tc.want)
			}
		})
	}
}

// apiServerFlagsRefusals is each spec that the check refuses, with its
// error line (CY is the cluster file). The bats twin and
// TestAPIServerFlagsMatchBash use the same cases.
var apiServerFlagsRefusals = []struct {
	name, doc, wantErr string
}{
	{"controlPlane a scalar", testSpecYAML + "  controlPlane: 3\n",
		"apiserver flags: spec.controlPlane in CY is not a mapping. Set spec.controlPlane.apiServer.flags to a mapping of kube-apiserver flag names to values."},
	{"controlPlane a list", testSpecYAML + "  controlPlane: [a]\n",
		"apiserver flags: spec.controlPlane in CY is not a mapping."},
	{"apiServer a scalar", testSpecYAML + "  controlPlane:\n    apiServer: true\n",
		"apiserver flags: spec.controlPlane.apiServer in CY is not a mapping. Set spec.controlPlane.apiServer.flags to a mapping of kube-apiserver flag names to values."},
	{"controlPlane an alias to a text", "three: &three 3\n" + testSpecYAML + "  controlPlane: *three\n",
		"apiserver flags: spec.controlPlane in CY is not a mapping. Set spec.controlPlane.apiServer.flags to a mapping of kube-apiserver flag names to values."},
	{"apiServer an unknown field", testSpecYAML + "  controlPlane:\n    apiServer:\n      flag:\n        a: b\n",
		"apiserver flags: spec.controlPlane.apiServer.flag in CY is not a known field. Use flags."},
	{"apiServer a field twice", testSpecYAML + "  controlPlane:\n    apiServer:\n      flags: {a: b}\n      \"flags\": {c: d}\n",
		"apiserver flags: cannot read the fields of spec.controlPlane.apiServer in CY"},
	{"flags a list", testSpecYAML + flagsSpec("        - shutdown-delay-duration=10s\n"),
		"apiserver flags: spec.controlPlane.apiServer.flags in CY is not a mapping. Set spec.controlPlane.apiServer.flags to a mapping of kube-apiserver flag names to values."},
	{"flags a text", testSpecYAML + "  controlPlane:\n    apiServer:\n      flags: --profiling=false\n",
		"apiserver flags: spec.controlPlane.apiServer.flags in CY is not a mapping."},
	{"flags an alias to a list", "fl: &fl [a]\n" + testSpecYAML + "  controlPlane:\n    apiServer:\n      flags: *fl\n",
		"apiserver flags: spec.controlPlane.apiServer.flags in CY is not a mapping."},
	{"an alias as a name in an aliased mapping", "n: &n profiling\nfl: &fl {*n : \"false\"}\n" + testSpecYAML + "  controlPlane:\n    apiServer:\n      flags: *fl\n",
		"apiserver flags: cannot read the flag names of spec.controlPlane.apiServer.flags in CY"},
	{"an alias value in an aliased mapping", "v: &v 10s\nfl: &fl {shutdown-delay-duration: *v}\n" + testSpecYAML + "  controlPlane:\n    apiServer:\n      flags: *fl\n",
		"apiserver flags: spec.controlPlane.apiServer.flags.shutdown-delay-duration in CY is an alias (*name). Write the value out in full."},
	{"a merge key in the flags", "m: &m {profiling: \"false\"}\n" + testSpecYAML + flagsSpec("        <<: *m\n"),
		"apiserver flags: spec.controlPlane.apiServer.flags.<< in CY is not a valid flag name."},
	{"an unknown field next to a merge key in apiServer", "as: &as {flags: {profiling: \"false\"}}\n" + testSpecYAML + "  controlPlane:\n    apiServer: {<<: *as, flag: {a: b}}\n",
		"apiserver flags: spec.controlPlane.apiServer.flag in CY is not a known field. Use flags."},
	{"a name twice", testSpecYAML + flagsSpec("        profiling: \"false\"\n        \"profiling\": \"true\"\n"),
		"apiserver flags: cannot read the flag names of spec.controlPlane.apiServer.flags in CY"},
	{"a name with a line end", testSpecYAML + flagsSpec("        \"profiling\\nx\": \"false\"\n"),
		"apiserver flags: cannot read the flag names of spec.controlPlane.apiServer.flags in CY"},
	{"an alias as a name", "n: &n profiling\n" + testSpecYAML + flagsSpec("        *n : \"false\"\n"),
		"apiserver flags: cannot read the flag names of spec.controlPlane.apiServer.flags in CY"},
	{"a name with the dashes", testSpecYAML + flagsSpec("        --etcd-servers: https://192.0.2.11:2379\n"),
		"apiserver flags: spec.controlPlane.apiServer.flags.--etcd-servers in CY is not a valid flag name. Write the name without the leading dashes, in lowercase letters, digits and hyphens, for example shutdown-delay-duration."},
	{"a name in uppercase", testSpecYAML + flagsSpec("        Profiling: \"false\"\n"),
		"apiserver flags: spec.controlPlane.apiServer.flags.Profiling in CY is not a valid flag name."},
	{"a name with an underscore", testSpecYAML + flagsSpec("        max_requests_inflight: 800\n"),
		"apiserver flags: spec.controlPlane.apiServer.flags.max_requests_inflight in CY is not a valid flag name."},
	{"a name that ends in a hyphen", testSpecYAML + flagsSpec("        profiling-: \"false\"\n"),
		"apiserver flags: spec.controlPlane.apiServer.flags.profiling- in CY is not a valid flag name."},
	{"a name with a value in it", testSpecYAML + flagsSpec("        \"profiling=false\": \"x\"\n"),
		"apiserver flags: spec.controlPlane.apiServer.flags.profiling=false in CY is not a valid flag name."},
	{"an empty name", testSpecYAML + flagsSpec("        \"\": x\n"),
		"apiserver flags: spec.controlPlane.apiServer.flags. in CY is not a valid flag name."},
	{"feature-gates", testSpecYAML + flagsSpec("        feature-gates: SomeGate=true\n"),
		"apiserver flags: spec.controlPlane.apiServer.flags.feature-gates in CY is not supported. This field does not set feature gates, and KubeOne refuses the feature-gates flag here. Remove the flag."},
	{"encryption-provider-config", testSpecYAML + flagsSpec("        encryption-provider-config: /etc/kubernetes/encryption.yaml\n"),
		"apiserver flags: spec.controlPlane.apiServer.flags.encryption-provider-config in CY is not supported. KubeOne sets this flag for the encryption of Secrets at rest (features.encryptionProviders in the KubeOne template), and a flag here conflicts with it."},
	{"authentication-config", testSpecYAML + flagsSpec("        authentication-config: /etc/kubernetes/auth.yaml\n"),
		"apiserver flags: spec.controlPlane.apiServer.flags.authentication-config in CY is not supported. Use spec.oidc for the OIDC settings: the driver cannot put an authentication config file on each control plane, and kube-apiserver refuses the flag next to the OIDC flags of spec.oidc."},
	{"an oidc flag", testSpecYAML + flagsSpec("        oidc-issuer-url: https://id.example.com\n"),
		"apiserver flags: spec.controlPlane.apiServer.flags.oidc-issuer-url in CY is not supported. Use spec.oidc for the OIDC settings: the driver gives spec.oidc to KubeOne, and a flag here conflicts with it."},
	{"an audit flag", testSpecYAML + flagsSpec("        audit-log-maxage: \"30\"\n"),
		"apiserver flags: spec.controlPlane.apiServer.flags.audit-log-maxage in CY is not supported. Use spec.auditLog for the audit log settings: the driver gives spec.auditLog to KubeOne, and a flag here conflicts with it."},
	{"a null value", testSpecYAML + flagsSpec("        shutdown-delay-duration:\n"),
		"apiserver flags: spec.controlPlane.apiServer.flags.shutdown-delay-duration in CY has no value. Set a value, or remove the flag."},
	{"a ~ value", testSpecYAML + flagsSpec("        shutdown-delay-duration: ~\n"),
		"apiserver flags: spec.controlPlane.apiServer.flags.shutdown-delay-duration in CY has no value."},
	{"a mapping value", testSpecYAML + flagsSpec("        etcd-servers: {a: b}\n"),
		"apiserver flags: spec.controlPlane.apiServer.flags.etcd-servers in CY is not a single value (found !!map). Set it to one text, number or boolean."},
	{"a list value", testSpecYAML + flagsSpec("        etcd-servers:\n          - https://192.0.2.11:2379\n"),
		"apiserver flags: spec.controlPlane.apiServer.flags.etcd-servers in CY is not a single value (found !!seq)."},
	{"an alias value", "v: &v 10s\n" + testSpecYAML + flagsSpec("        shutdown-delay-duration: *v\n"),
		"apiserver flags: spec.controlPlane.apiServer.flags.shutdown-delay-duration in CY is an alias (*name). Write the value out in full."},
	{"a value with a line end", testSpecYAML + flagsSpec("        etcd-servers: \"a\\nb\"\n"),
		"apiserver flags: the value of spec.controlPlane.apiServer.flags.etcd-servers in CY has a control character, for example a line end or a tab. Write the value on one line."},
	{"a block value", testSpecYAML + flagsSpec("        etcd-servers: |\n          https://192.0.2.11:2379\n"),
		"apiserver flags: the value of spec.controlPlane.apiServer.flags.etcd-servers in CY has a control character"},
	{"a value with a tab", testSpecYAML + flagsSpec("        etcd-servers: \"a\\tb\"\n"),
		"apiserver flags: the value of spec.controlPlane.apiServer.flags.etcd-servers in CY has a control character"},
	{"a value with a NUL", testSpecYAML + flagsSpec("        etcd-servers: \"a\\0b\"\n"),
		"apiserver flags: the value of spec.controlPlane.apiServer.flags.etcd-servers in CY has a control character"},
	{"a spec that is a list", "kind: KubeOne\nspec: [a]\n",
		"apiserver flags: cannot read CY"},
	{"a spec that is a text", "kind: KubeOne\nspec: x\n",
		"apiserver flags: spec.controlPlane in CY is not a mapping."},
}

func TestGenerateConfigAPIServerFlagsRefusesBadSpec(t *testing.T) {
	for _, tc := range apiServerFlagsRefusals {
		t.Run(tc.name, func(t *testing.T) {
			d, cy, outDir := genDriver(t)
			errBuf := d.deps.Stderr.(interface{ String() string })
			testutil.WriteFile(t, cy, tc.doc)
			if _, err := d.readAPIServerFlags(cy); err == nil {
				t.Fatal("expected failure")
			}
			want := strings.ReplaceAll(tc.wantErr, "CY", cy)
			if !strings.Contains(errBuf.String(), want) {
				t.Errorf("stderr = %q\nwant  %q", errBuf.String(), want)
			}
			// The render refuses the spec too, and leaves no manifest. A
			// spec that the load of the cluster spec refuses first stops
			// the render with another error.
			if err := d.GenerateConfig(t.Context(), cy, "hetzner", outDir); err == nil {
				t.Fatal("the render must fail")
			}
			assertNoManifest(t, outDir)
		})
	}
}

func TestReadAPIServerFlagsMergeCycle(t *testing.T) {
	// A merge chain that comes back to its own mapping: yq recurses on it
	// until it fails, and the bash prints the same line. Go finds the
	// cycle (yqsem.ErrMergeCycle). Not in TestAPIServerFlagsMatchBash: yq
	// can take a long time and much memory before it fails.
	d, cy, _ := genDriver(t)
	errBuf := d.deps.Stderr.(interface{ String() string })
	testutil.WriteFile(t, cy, testSpecYAML+"  controlPlane: &cp {<<: *cp}\n")
	_, err := d.readAPIServerFlags(cy)
	if !errors.Is(err, yqsem.ErrMergeCycle) {
		t.Fatalf("err = %v, want the merge cycle", err)
	}
	if want := "apiserver flags: cannot read " + cy; !strings.Contains(errBuf.String(), want) {
		t.Errorf("stderr = %q\nwant  %q", errBuf.String(), want)
	}
}

func TestGenerateConfigAPIServerFlagsKeepTemplateFlags(t *testing.T) {
	// A project's ejected template may already carry flags. The merge sets
	// the flags of the spec, a flag of the spec wins, and the template's
	// other flags and feature gates stay.
	d, cy, outDir := genDriver(t)
	core := realCoreTemplate(t) + `
controlPlaneComponents:
  apiServer:
    flags:
      profiling: "false"
      shutdown-delay-duration: 5s
    featureGates:
      SomeGate: true
`
	testutil.WriteFile(t, filepath.Join(d.deps.Paths.Lok8s, "drivers", "kubeone", "cluster", "core", "kubeone.yaml"), core)
	testutil.WriteFile(t, cy, testSpecYAML+flagsSpec("        shutdown-delay-duration: 30s\n        etcd-servers: https://192.0.2.11:2379\n"))
	if err := d.GenerateConfig(t.Context(), cy, "hetzner", outDir); err != nil {
		t.Fatal(err)
	}
	want := map[string]any{"profiling": "false", "shutdown-delay-duration": "30s", "etcd-servers": "https://192.0.2.11:2379"}
	if got := manifestFlags(t, outDir); !reflect.DeepEqual(got, want) {
		t.Errorf("flags = %#v\nwant %#v", got, want)
	}
	doc := parseManifest(t, filepath.Join(outDir, "kubeone.yaml"))
	if got := dig(t, doc, "controlPlaneComponents", "apiServer", "featureGates", "SomeGate"); got != true {
		t.Errorf("the template's featureGates were lost: %v", got)
	}
}

func TestInjectAPIServerFlagsNamesTheCause(t *testing.T) {
	// A manifest that does not parse is a template problem; a write that
	// fails is a disk or permission problem. Each gets its own next step.
	d, cy, outDir := genDriver(t)
	errBuf := d.deps.Stderr.(interface{ String() string })
	testutil.WriteFile(t, cy, testSpecYAML+flagsSpec("        shutdown-delay-duration: 10s\n"))
	manifest := filepath.Join(outDir, "kubeone.yaml")
	err := d.injectAPIServerFlags(manifest, cy) // no manifest yet: a read error
	want := "apiserver flags: lok8s cannot read the rendered manifest in " + outDir + ". Check the permissions of the directory, then run lo provision again."
	if err == nil || !strings.Contains(errBuf.String(), want) {
		t.Errorf("err %v, stderr = %q\nwant  %q", err, errBuf.String(), want)
	}
	if !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("error %v does not wrap the read error", err)
	}

	testutil.WriteFile(t, manifest, "features: [\n")
	err = d.injectAPIServerFlags(manifest, cy)
	want = "apiserver flags: lok8s cannot parse the rendered manifest in " + outDir + " as YAML. Check the KubeOne template (drivers/kubeone/cluster/core/kubeone.yaml), then run lo provision again."
	if err == nil || !strings.Contains(errBuf.String(), want) {
		t.Errorf("err %v, stderr = %q\nwant  %q", err, errBuf.String(), want)
	}
	if errors.Unwrap(err) == nil {
		t.Errorf("error %v does not keep its cause", err)
	}

	if os.Geteuid() == 0 {
		t.Skip("root writes a read-only file")
	}
	testutil.WriteFile(t, manifest, "features: {}\n")
	if err := os.Chmod(manifest, 0o400); err != nil {
		t.Fatal(err)
	}
	err = d.injectAPIServerFlags(manifest, cy)
	want = "apiserver flags: cannot write the manifest in " + outDir + ". Check the free disk space and the permissions of the directory, then run lo provision again."
	if err == nil || !strings.Contains(errBuf.String(), want) {
		t.Errorf("err %v, stderr = %q\nwant  %q", err, errBuf.String(), want)
	}
	if !errors.Is(err, fs.ErrPermission) {
		t.Errorf("error %v does not wrap the permission error", err)
	}
}

func TestInjectAPIServerFlagsWithoutFlagsDoesNotReadTheManifest(t *testing.T) {
	// No flags: the merge returns before it reads the manifest, so a
	// manifest it could not parse stays as it is.
	d, cy, outDir := genDriver(t)
	manifest := filepath.Join(outDir, "kubeone.yaml")
	testutil.WriteFile(t, manifest, "features: [\n")
	if err := d.injectAPIServerFlags(manifest, cy); err != nil {
		t.Fatalf("no flags, but the merge failed: %v", err)
	}
	if got, _ := os.ReadFile(manifest); string(got) != "features: [\n" {
		t.Errorf("the manifest changed: %q", got)
	}
}

func TestProvisionChecksAPIServerFlagsBeforeTheInfrastructure(t *testing.T) {
	clearVarEnv(t)
	prov := &fakeProvider{}
	d, _, errBuf, p := testDriver(t, prov)
	cy := filepath.Join(p.Clusters, "test.lok8s.dev", "cluster.lok8s.yaml")
	testutil.WriteFile(t, cy, testSpecYAML+flagsSpec("        --shutdown-delay-duration: 10s\n"))
	if err := d.Provision(t.Context(), "test.lok8s.dev"); err == nil {
		t.Fatal("expected failure")
	}
	if !strings.Contains(errBuf.String(), "spec.controlPlane.apiServer.flags.--shutdown-delay-duration") {
		t.Errorf("stderr = %q", errBuf.String())
	}
	for _, l := range prov.log {
		if strings.HasPrefix(l, "provision:") {
			t.Fatalf("the provider provisioned before the spec.controlPlane.apiServer.flags check: %v", prov.log)
		}
	}
}

// TestAPIServerFlagsMatchBash runs the bash twin kubeone::_apiserver_flags_read
// on each refused spec and on specs that it accepts, and compares its
// stderr and its flags with the Go reader. It needs bash and the pinned yq
// (.bin/yq); it skips without them, and fails without them under CI=true.
func TestAPIServerFlagsMatchBash(t *testing.T) {
	root := testutil.RepoRoot(t)
	yq := filepath.Join(root, ".bin", "yq")
	if _, err := os.Stat(yq); err != nil {
		if os.Getenv("CI") == "true" {
			t.Fatalf("the pinned yq is missing under CI: %v", err)
		}
		t.Skip("no .bin/yq (b install)")
	}
	tree := filepath.Join(root, ".lok8s")
	cases := []struct{ name, doc string }{
		{"absent", testSpecYAML},
		{"controlPlane null", testSpecYAML + "  controlPlane:\n"},
		{"replicas only", testSpecYAML + "  controlPlane:\n    replicas: 3\n"},
		{"empty flags", testSpecYAML + flagsSpec("        {}\n")},
		{"flags", testSpecYAML + flagsSpec(`        etcd-servers: https://192.0.2.11:2379,https://192.0.2.12:2379
        shutdown-delay-duration: 10s
        profiling: false
        bool-title: True
        hex: 0x1F
        float: 1.50
        quoted-int: "10"
        tagged: !!str 5
        empty: ""
        folded: >-
          one
          two
        spaces: " x "
`)},
	}
	for _, a := range apiServerFlagsAliases {
		cases = append(cases, struct{ name, doc string }{a.name, a.doc})
	}
	for _, r := range apiServerFlagsRefusals {
		cases = append(cases, struct{ name, doc string }{r.name, r.doc})
	}
	// The bash prints each flag as <name>=<value> on stdout.
	script := `import() { :; }
source "$1/utils/verbose.sh"; source "$1/utils/spec.sh"; source "$1/drivers/kubeone/config"
kubeone::_apiserver_flags_read "$2" || exit 1
for i in "${!_APISERVER_FLAG_NAMES[@]}"; do printf '%s=%s\n' "${_APISERVER_FLAG_NAMES[i]}" "${_APISERVER_FLAG_VALUES[i]}"; done`
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			d, cy, _ := genDriver(t)
			errBuf := d.deps.Stderr.(interface{ String() string })
			testutil.WriteFile(t, cy, tc.doc)
			flags, goErr := d.readAPIServerFlags(cy)
			var goOut strings.Builder
			for _, f := range flags {
				goOut.WriteString(f.name + "=" + f.value + "\n")
			}

			cmd := exec.CommandContext(t.Context(), "bash", "-c", script, "bash", tree, cy)
			cmd.Env = append(os.Environ(), "PATH="+filepath.Join(root, ".bin")+string(os.PathListSeparator)+os.Getenv("PATH"), "NO_COLOR=1")
			var stdout, stderr strings.Builder
			cmd.Stdout, cmd.Stderr = &stdout, &stderr
			bashErr := cmd.Run()

			if (goErr == nil) != (bashErr == nil) {
				t.Fatalf("Go err %v, bash err %v (bash stderr %q)", goErr, bashErr, stderr.String())
			}
			if stderr.String() != errBuf.String() {
				t.Errorf("stderr differs:\n  Go   %q\n  bash %q", errBuf.String(), stderr.String())
			}
			if stdout.String() != goOut.String() {
				t.Errorf("flags differ:\n  Go   %q\n  bash %q", goOut.String(), stdout.String())
			}
		})
	}
}
