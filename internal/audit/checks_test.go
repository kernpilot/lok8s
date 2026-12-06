package audit

import (
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/kernpilot/lok8s/internal/testutil"
	"github.com/kernpilot/lok8s/internal/yqsem"
)

// specWith builds a minimal cluster spec with extra spec-level YAML appended.
func setupDomain(t *testing.T, a *Auditor, name, spec string) string {
	t.Helper()
	dir := filepath.Join(a.Paths.Clusters, name)
	writeFileT(t, filepath.Join(dir, "cluster.lok8s.yaml"), spec)
	return dir
}

// ── encryption-at-rest ───────────────────────────────────────────────────────

func TestCheckEncryptionLoShortCircuits(t *testing.T) {
	a := newFixtureAuditor(t)
	// Even an explicit enable: false must not degrade a kind=lo cluster —
	// the short-circuit runs BEFORE any evaluation.
	setupDomain(t, a, "d.dev", "kind: Lo\nspec:\n  features:\n    encryptionProviders:\n      enable: false\n")
	f := findingByID(t, a.RunDomain("d.dev"), "encryption-at-rest")
	if f.Status != "pass" || f.Severity != "high" {
		t.Errorf("kind=lo must pass: %+v", f)
	}
	if !strings.Contains(f.Detail, "kind=lo") {
		t.Errorf("detail = %q", f.Detail)
	}
}

func TestCheckEncryptionSpecFlag(t *testing.T) {
	cases := []struct {
		name, spec, wantStatus, wantSeverity string
	}{
		{"explicit true passes", "kind: KubeOne\nspec:\n  features:\n    encryptionProviders:\n      enable: true\n", "pass", "high"},
		{"explicit false fails on prod intent", "kind: KubeOne\nspec:\n  features:\n    encryptionProviders:\n      enable: false\n", "fail", "high"},
		{"atRest fallback true", "kind: KubeOne\nspec:\n  encryption:\n    atRest: true\n", "pass", "high"},
		{"atRest fallback false", "kind: KubeOne\nspec:\n  encryption:\n    atRest: false\n", "fail", "high"},
		// Only an exact true/false counts — yes/True/1 are NOT booleans to
		// the string compare (yq preserves the literal).
		{"non-boolean literal is not a flag", "kind: Capi\nspec:\n  features:\n    encryptionProviders:\n      enable: yes\n", "unknown", "high"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			a := newFixtureAuditor(t)
			setupDomain(t, a, "d.dev", tc.spec)
			f := findingByID(t, a.RunDomain("d.dev"), "encryption-at-rest")
			if f.Status != tc.wantStatus || f.Severity != tc.wantSeverity {
				t.Errorf("status/severity = %s/%s, want %s/%s", f.Status, f.Severity, tc.wantStatus, tc.wantSeverity)
			}
		})
	}
}

func TestCheckEncryptionDriverDefault(t *testing.T) {
	a := newFixtureAuditor(t)
	setupDomain(t, a, "d.dev", "kind: KubeOne\n")
	writeFileT(t, filepath.Join(a.Paths.Lok8s, "drivers", "kubeone", "cluster", "core", "kubeone.yaml"),
		"features:\n  encryptionProviders:\n    enable: true\n")
	f := findingByID(t, a.RunDomain("d.dev"), "encryption-at-rest")
	if f.Status != "pass" {
		t.Errorf("kubeone driver default enable:true must pass, got %s", f.Status)
	}
}

func TestCheckEncryptionArtifacts(t *testing.T) {
	realProvider := `kind: EncryptionConfiguration
resources:
  - resources: [secrets]
    providers:
      - aescbc:
          keys: []
      - identity: {}
`
	identityOnly := `kind: EncryptionConfiguration
resources:
  - resources: [secrets]
    providers:
      - identity: {}
`
	// The apiserver honors the FIRST matching resources group: identity for
	// `secrets` listed before `*.* → aescbc` writes Secrets PLAINTEXT.
	identityFirstGroup := `kind: EncryptionConfiguration
resources:
  - resources: [secrets]
    providers:
      - identity: {}
  - resources: ["*.*"]
    providers:
      - aescbc:
          keys: []
`
	wildcard := `kind: EncryptionConfiguration
resources:
  - resources: ["*.*"]
    providers:
      - secretbox:
          keys: []
`
	cases := []struct {
		name, artifacts, wantStatus string
	}{
		{"real provider proves encryption", realProvider, "pass"},
		{"identity-only present fails", identityOnly, "fail"},
		{"first covering group wins", identityFirstGroup, "fail"},
		{"wildcard group with real provider passes", wildcard, "pass"},
		// Present but unparseable = fail-CLOSED: the presence is readable
		// (grep), only the proof is not.
		{"unparseable config fails closed", "kind: EncryptionConfiguration\nresources: [::bad\n", "fail"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			a := newFixtureAuditor(t)
			dir := setupDomain(t, a, "d.dev", "kind: KubeOne\n")
			// The binary ships the kubeone core template (which enables
			// encryption); a local copy WITHOUT the feature wins over it,
			// so the artifacts fallback is what decides here.
			writeFileT(t, filepath.Join(a.Paths.Lok8s, "drivers", "kubeone", "cluster", "core", "kubeone.yaml"), "features: {}\n")
			writeFileT(t, filepath.Join(dir, "artifacts.yaml"), tc.artifacts)
			f := findingByID(t, a.RunDomain("d.dev"), "encryption-at-rest")
			if f.Status != tc.wantStatus {
				t.Errorf("status = %s, want %s (%s)", f.Status, tc.wantStatus, f.Detail)
			}
		})
	}
}

func TestCheckEncryptionUnknown(t *testing.T) {
	a := newFixtureAuditor(t)
	setupDomain(t, a, "d.dev", "kind: Capi\n")
	f := findingByID(t, a.RunDomain("d.dev"), "encryption-at-rest")
	if f.Status != "unknown" {
		t.Errorf("no signal must be unknown, got %s", f.Status)
	}
	if !strings.Contains(f.Detail, "kind=capi") {
		t.Errorf("detail = %q", f.Detail)
	}
	if !strings.Contains(f.Remediation, "lo build d.dev") {
		t.Errorf("remediation = %q", f.Remediation)
	}
}

// ── cilium-policy-enforcement ────────────────────────────────────────────────

// ciliumAddon writes a chart-shaped cilium addon with the given values files.
func ciliumAddon(t *testing.T, a *Auditor, values map[string]string) {
	t.Helper()
	dir := filepath.Join(a.Paths.Lok8s, "addons", "cilium")
	writeFileT(t, filepath.Join(dir, "chart.yaml"), "name: cilium\n")
	for name, content := range values {
		writeFileT(t, filepath.Join(dir, name), content)
	}
}

func TestCheckCiliumNotDeployed(t *testing.T) {
	a := newFixtureAuditor(t)
	// KubeOne with an ABSENT bootstrap key: the per-driver default adds
	// cilium only for kind=lo.
	setupDomain(t, a, "d.dev", "kind: KubeOne\n")
	f := findingByID(t, a.RunDomain("d.dev"), "cilium-policy-enforcement")
	if f.Status != "pass" || !strings.Contains(f.Detail, "not in spec.bootstrap") {
		t.Errorf("%+v", f)
	}
}

func TestCheckCiliumExplicitEmptyOptOut(t *testing.T) {
	a := newFixtureAuditor(t)
	ciliumAddon(t, a, map[string]string{"values.yaml": "policyAuditMode: true\n"})
	// `bootstrap: []` is the authoritative opt-out even for kind=lo.
	setupDomain(t, a, "d.dev", "kind: Lo\nspec:\n  bootstrap: []\n")
	f := findingByID(t, a.RunDomain("d.dev"), "cilium-policy-enforcement")
	if f.Status != "pass" || !strings.Contains(f.Detail, "not in spec.bootstrap") {
		t.Errorf("%+v", f)
	}
}

func TestCheckCiliumDefaultForLo(t *testing.T) {
	a := newFixtureAuditor(t)
	ciliumAddon(t, a, map[string]string{
		"values.yaml":    "policyAuditMode: false\n",
		"values.lo.yaml": "policyAuditMode: true\n",
	})
	setupDomain(t, a, "d.dev", "kind: Lo\n")
	f := findingByID(t, a.RunDomain("d.dev"), "cilium-policy-enforcement")
	// driver layer (values.lo.yaml) overrides base: audit mode on → FAIL.
	if f.Status != "fail" || !strings.Contains(f.Detail, "policyAuditMode: true") {
		t.Errorf("%+v", f)
	}
}

func TestCheckCiliumInlineOverrideWins(t *testing.T) {
	a := newFixtureAuditor(t)
	ciliumAddon(t, a, map[string]string{"values.yaml": "policyAuditMode: true\n"})
	setupDomain(t, a, "d.dev", `kind: Lo
spec:
  bootstrap:
    - cilium:
        policyAuditMode: false
        policyEnforcementMode: always
`)
	f := findingByID(t, a.RunDomain("d.dev"), "cilium-policy-enforcement")
	if f.Status != "pass" {
		t.Fatalf("inline override must win the merge: %+v", f)
	}
	if !strings.Contains(f.Detail, "policyEnforcementMode: always") {
		t.Errorf("detail must carry the effective mode: %q", f.Detail)
	}
}

func TestCheckCiliumEnforcementNever(t *testing.T) {
	a := newFixtureAuditor(t)
	ciliumAddon(t, a, map[string]string{"values.yaml": "policyAuditMode: false\npolicyEnforcementMode: never\n"})
	setupDomain(t, a, "d.dev", "kind: Lo\n")
	f := findingByID(t, a.RunDomain("d.dev"), "cilium-policy-enforcement")
	if f.Status != "fail" || !strings.Contains(f.Detail, "policyEnforcementMode: never") {
		t.Errorf("%+v", f)
	}
}

func TestCheckCiliumProviderLayer(t *testing.T) {
	a := newFixtureAuditor(t)
	ciliumAddon(t, a, map[string]string{
		"values.yaml":         "policyAuditMode: false\n",
		"values.hetzner.yaml": "policyAuditMode: true\n",
	})
	setupDomain(t, a, "d.dev", "kind: Lo\nspec:\n  provider:\n    name: hetzner\n")
	f := findingByID(t, a.RunDomain("d.dev"), "cilium-policy-enforcement")
	if f.Status != "fail" {
		t.Errorf("provider values layer must stack, got %s", f.Status)
	}
}

func TestCheckCiliumUnreadableValues(t *testing.T) {
	a := newFixtureAuditor(t)
	ciliumAddon(t, a, map[string]string{"values.yaml": "policyAuditMode: [broken\n"})
	setupDomain(t, a, "d.dev", "kind: Lo\n")
	f := findingByID(t, a.RunDomain("d.dev"), "cilium-policy-enforcement")
	if f.Status != "unknown" {
		t.Errorf("unparseable values must be unknown, never a fall-through pass: %+v", f)
	}
}

func TestCheckCiliumNonBooleanAuditModeIsUnknown(t *testing.T) {
	a := newFixtureAuditor(t)
	// yq preserves the literal: `True` is not `true` to the string compare.
	ciliumAddon(t, a, map[string]string{"values.yaml": "policyAuditMode: True\n"})
	setupDomain(t, a, "d.dev", "kind: Lo\n")
	f := findingByID(t, a.RunDomain("d.dev"), "cilium-policy-enforcement")
	if f.Status != "unknown" {
		t.Errorf("non-canonical boolean literal must be unknown: %+v", f)
	}
}

// The valueFiles and the values: map of the cilium chart.yaml go under the
// own files, in the stack that the render uses: values.yaml beats the
// listed file (audit mode off), and the values: map beats it too.
func TestCheckCiliumChartValuesStackUnderTheOwnFiles(t *testing.T) {
	a := newFixtureAuditor(t)
	ciliumAddon(t, a, map[string]string{"values.yaml": "policyAuditMode: false\n"})
	writeFileT(t, filepath.Join(a.Paths.Lok8s, "addons", "cilium-base.yaml"),
		"policyAuditMode: true\npolicyEnforcementMode: never\n")
	writeFileT(t, filepath.Join(a.Paths.Lok8s, "addons", "cilium", "chart.yaml"),
		"name: cilium\nvalueFiles:\n  - ../cilium-base.yaml\nvalues:\n  policyEnforcementMode: always\n")
	setupDomain(t, a, "d.dev", "kind: Lo\n")
	f := findingByID(t, a.RunDomain("d.dev"), "cilium-policy-enforcement")
	if f.Status != "pass" || !strings.Contains(f.Detail, "policyEnforcementMode: always") {
		t.Errorf("%+v", f)
	}
}

// With no own value file, the listed file of chart.yaml is the stack.
func TestCheckCiliumChartListedFileWithoutOwnFiles(t *testing.T) {
	a := newFixtureAuditor(t)
	writeFileT(t, filepath.Join(a.Paths.Lok8s, "addons", "cilium-base.yaml"), "policyAuditMode: true\n")
	writeFileT(t, filepath.Join(a.Paths.Lok8s, "addons", "cilium", "chart.yaml"),
		"name: cilium\nvalueFiles:\n  - ../cilium-base.yaml\n")
	setupDomain(t, a, "d.dev", "kind: Lo\n")
	f := findingByID(t, a.RunDomain("d.dev"), "cilium-policy-enforcement")
	if f.Status != "fail" || !strings.Contains(f.Detail, "policyAuditMode: true") {
		t.Errorf("%+v", f)
	}
}

// A listed file that is not there makes the values unreadable: unknown,
// never a pass on the own files alone.
func TestCheckCiliumChartListedFileMissingIsUnknown(t *testing.T) {
	a := newFixtureAuditor(t)
	ciliumAddon(t, a, map[string]string{"values.yaml": "policyAuditMode: false\n"})
	writeFileT(t, filepath.Join(a.Paths.Lok8s, "addons", "cilium", "chart.yaml"),
		"name: cilium\nvalueFiles:\n  - missing.yaml\n")
	setupDomain(t, a, "d.dev", "kind: Lo\n")
	f := findingByID(t, a.RunDomain("d.dev"), "cilium-policy-enforcement")
	if f.Status != "unknown" || !strings.Contains(f.Detail, "Could not parse/merge") {
		t.Errorf("%+v", f)
	}
}

// A value that only the listed file of chart.yaml sets survives the own
// files: a stack that drops the listed files when there are own files
// passes here. The bats twin is "cilium: a value that only the listed file
// of chart.yaml sets survives the own files" in tests/unit/audit_test.bats.
func TestCheckCiliumChartListedValueSurvivesTheOwnFiles(t *testing.T) {
	a := newFixtureAuditor(t)
	ciliumAddon(t, a, map[string]string{"values.yaml": "policyAuditMode: false\n"})
	writeFileT(t, filepath.Join(a.Paths.Lok8s, "addons", "cilium-base.yaml"), "policyEnforcementMode: never\n")
	writeFileT(t, filepath.Join(a.Paths.Lok8s, "addons", "cilium", "chart.yaml"),
		"name: cilium\nvalueFiles:\n  - ../cilium-base.yaml\n")
	setupDomain(t, a, "d.dev", "kind: Lo\n")
	f := findingByID(t, a.RunDomain("d.dev"), "cilium-policy-enforcement")
	if f.Status != "fail" || !strings.Contains(f.Detail, "policyEnforcementMode: never") {
		t.Errorf("%+v", f)
	}
}

// The audit follows the branch of the render. A listed file with more than
// one document is a form that the allow-list refuses on both branches (in
// place, Helm reads the first document only; stacked, the render refuses
// it): unknown, with the file named. When lo stacks (own files or inline
// values), the render refuses a folder that holds a name of its copy:
// values.merged.yaml, and values.inline.yaml with inline values. The bats
// twin is "cilium: the audit follows the branch of the render" in
// tests/unit/audit_test.bats.
func TestCheckCiliumFollowsTheBranchOfTheRender(t *testing.T) {
	const (
		twoDocs    = "policyAuditMode: true\n---\npolicyAuditMode: false\n"
		off        = "policyAuditMode: false\n"
		plain      = "kind: Lo\n"
		withInline = "kind: Lo\nspec:\n  bootstrap:\n    - cilium:\n        values:\n          other: 1\n"
		pass       = "Cilium enforces NetworkPolicies (policyAuditMode: false"
		unknown    = "Could not parse/merge"
		docs       = "Could not read the effective Cilium values: DIR/listed.yaml holds more than one YAML document,"
	)
	for _, tc := range []struct {
		name, spec, status, detail string
		files                      map[string]string
	}{
		{"in place, a listed file with two documents", plain, "unknown", docs,
			map[string]string{"listed.yaml": twoDocs}},
		// Three documents: a check for exactly two would pass this file,
		// whose last document turns the audit mode off.
		{"in place, a listed file with three documents", plain, "unknown", docs,
			map[string]string{"listed.yaml": "policyAuditMode: true\n---\nother: 1\n---\npolicyAuditMode: false\n"}},
		{"stacked, a listed file with two documents", plain, "unknown", docs,
			map[string]string{"listed.yaml": twoDocs, "values.yaml": "other: 1\n"}},
		{"own files and values.merged.yaml", plain, "unknown", unknown,
			map[string]string{"listed.yaml": off, "values.yaml": "other: 1\n", "values.merged.yaml": "other: 2\n"}},
		{"inline values and values.inline.yaml", withInline, "unknown", unknown,
			map[string]string{"listed.yaml": off, "values.inline.yaml": "other: 2\n"}},
		{"own files and values.inline.yaml without inline values", plain, "pass", pass,
			map[string]string{"listed.yaml": off, "values.yaml": "other: 1\n", "values.inline.yaml": "other: 2\n"}},
		{"in place and values.merged.yaml", plain, "pass", pass,
			map[string]string{"listed.yaml": off, "values.merged.yaml": "other: 2\n"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			a := newFixtureAuditor(t)
			dir := filepath.Join(a.Paths.Lok8s, "addons", "cilium")
			writeFileT(t, filepath.Join(dir, "chart.yaml"), "name: cilium\nvalueFiles:\n  - listed.yaml\n")
			for name, content := range tc.files {
				writeFileT(t, filepath.Join(dir, name), content)
			}
			setupDomain(t, a, "d.dev", tc.spec)
			f := findingByID(t, a.RunDomain("d.dev"), "cilium-policy-enforcement")
			if detail := strings.ReplaceAll(tc.detail, "DIR", dir); f.Status != tc.status || !strings.HasPrefix(f.Detail, detail) {
				t.Errorf("%+v, want %s %q", f, tc.status, detail)
			}
		})
	}
}

// A values file of the cilium stack that the allow-list refuses is
// unknown, with the file named, on both branches of the render (in place:
// no own file; stacked: an own values.yaml). Helm decodes a !!binary value
// (bmV2ZXI= is never), Helm reads ! false as a string, Helm applies a merge
// key (<<), Helm reads the plain key on as true, and lo's merge and Helm
// can keep other entries of a key twice. Each anchor and alias, a second
// document and a file that does not parse are unknown too. Plain values
// pass. The cilium entry is a path (./targets/cilium), so the files are
// named with the ./ of the entry. The bats twin is "cilium: a form that the
// audit does not model is unknown, with the file named" in
// tests/unit/audit_test.bats.
func TestCheckCiliumAFormThatTheAuditDoesNotModelIsUnknown(t *testing.T) {
	const (
		spec   = "kind: Lo\nspec:\n  bootstrap:\n    - ./targets/cilium\n"
		binary = "policyAuditMode: false\npolicyEnforcementMode: !!binary bmV2ZXI=\n"
		merge  = "policyAuditMode: false\n<<: {policyAuditMode: true}\n"
		twice  = "policyAuditMode: true\npolicyAuditMode: false\n"
		anchor = yqsem.FormAnchor
		pass   = "Cilium enforces NetworkPolicies (policyAuditMode: false, policyEnforcementMode: default)."
	)
	for _, tc := range []struct {
		name, listed, own, file, cause string
	}{
		{name: "in place, a !!binary value in the listed file", listed: binary, file: "listed.yaml", cause: yqsem.FormTag},
		{name: "stacked, a !!binary value in the listed file", listed: binary, own: "other: 1\n", file: "listed.yaml", cause: yqsem.FormTag},
		{name: "in place, the non-specific tag in the listed file", listed: "policyAuditMode: ! false\n", file: "listed.yaml", cause: yqsem.FormTag},
		{name: "in place, a core tag in the listed file", listed: "policyAuditMode: !!bool false\n", file: "listed.yaml", cause: yqsem.FormTag},
		{name: "in place, a merge key in the listed file", listed: merge, file: "listed.yaml", cause: yqsem.FormMergeKey},
		{name: "stacked, a merge key in the listed file", listed: merge, own: "other: 1\n", file: "listed.yaml", cause: yqsem.FormMergeKey},
		{name: "in place, a quoted merge key in the listed file", listed: "policyAuditMode: false\n\"<<\": {policyAuditMode: true}\n",
			file: "listed.yaml", cause: yqsem.FormMergeKey},
		{name: "stacked, a merge key in the second document", listed: "policyAuditMode: false\n---\n<<: {policyAuditMode: true}\n",
			own: "other: 1\n", file: "listed.yaml", cause: yqsem.FormDocuments},
		{name: "in place, a tagged key in the listed file", listed: "policyAuditMode: false\n!!binary cG9saWN5QXVkaXRNb2Rl: true\n",
			file: "listed.yaml", cause: yqsem.FormTag},
		{name: "stacked, a !!binary value in values.yaml", listed: "policyAuditMode: false\n",
			own: "policyEnforcementMode: !!binary bmV2ZXI=\n", file: "values.yaml", cause: yqsem.FormTag},
		{name: "in place, a key twice in the listed file", listed: twice, file: "listed.yaml", cause: yqsem.FormUnreadable},
		{name: "stacked, a key twice in values.yaml", listed: "policyAuditMode: false\n", own: twice,
			file: "values.yaml", cause: yqsem.FormUnreadable},
		{name: "in place, an alias as a key", listed: "a: &k policyAuditMode\n*k : true\n", file: "listed.yaml", cause: anchor},
		{name: "in place, an anchor on a key", listed: "&k policyAuditMode: false\n", file: "listed.yaml", cause: anchor},
		{name: "in place, a list key", listed: "policyAuditMode: false\n[a]: 1\n", file: "listed.yaml", cause: yqsem.FormComplexKey},
		{name: "in place, an explicit key", listed: "? policyAuditMode\n: true\n", file: "listed.yaml", cause: yqsem.FormUnreadable},
		{name: "in place, an alias that the audit reads", listed: "x: &f true\npolicyAuditMode: *f\n", file: "listed.yaml", cause: anchor},
		{name: "stacked, an alias that the audit reads", listed: "policyAuditMode: false\n",
			own: "x: &e never\npolicyEnforcementMode: *e\n", file: "values.yaml", cause: anchor},
		{name: "in place, an anchor on a value that the audit reads", listed: "policyAuditMode: &f false\nz: *f\n",
			file: "listed.yaml", cause: anchor},
		{name: "stacked, an anchor on the top-level mapping", listed: "&r {policyAuditMode: false}\n", own: "other: 1\n",
			file: "listed.yaml", cause: anchor},
		{name: "in place, a merge key below the top level and an alias elsewhere",
			listed: "policyAuditMode: false\nx: &x {a: 1}\nw:\n  <<: *x\nz: *x\n", file: "listed.yaml", cause: anchor},
		{name: "in place, a plain bool key", listed: "policyAuditMode: false\nhubble:\n  on: true\n",
			file: "listed.yaml", cause: yqsem.FormPlainKey},
		{name: "stacked, values.yaml that does not parse", listed: "policyAuditMode: false\n", own: "a: [\n",
			file: "values.yaml", cause: yqsem.FormUnreadable},
		{name: "in place, a list as the listed file", listed: "- policyAuditMode\n", file: "listed.yaml", cause: yqsem.FormRoot},
		{name: "in place, a byte order mark in a flow mapping of the listed file", listed: "{\n\xef\xbb\xbfpolicyAuditMode: true\n}\n",
			file: "listed.yaml", cause: yqsem.FormBOM},
		{name: "stacked, a directive in values.yaml", listed: "policyAuditMode: false\n", own: "%YAML 1.1\n---\nother: 1\n",
			file: "values.yaml", cause: yqsem.FormDirective},
		{name: "in place, a plain .nan in the listed file", listed: "policyAuditMode: false\nx: .nan\n",
			file: "listed.yaml", cause: yqsem.FormNonFinite},
		{name: "in place, a flow key that ends with a colon", listed: "policyAuditMode: false\nx: {a:}\n",
			file: "listed.yaml", cause: yqsem.FormUnreadable},
		{name: "in place, an escape that lo does not stack", listed: "policyAuditMode: false\nx: \"\\/\"\n",
			file: "listed.yaml", cause: yqsem.FormUnreadable},
		{name: "in place, plain values pass", listed: "policyAuditMode: false\nx: {a: 1}\n\"on\": quoted\n"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			a := newFixtureAuditor(t)
			dom := setupDomain(t, a, "d.dev", spec)
			writeFileT(t, filepath.Join(dom, "targets", "cilium", "chart.yaml"), "name: cilium\nvalueFiles:\n  - listed.yaml\n")
			writeFileT(t, filepath.Join(dom, "targets", "cilium", "listed.yaml"), tc.listed)
			if tc.own != "" {
				writeFileT(t, filepath.Join(dom, "targets", "cilium", "values.yaml"), tc.own)
			}
			f := findingByID(t, a.RunDomain("d.dev"), "cilium-policy-enforcement")
			if tc.cause == "" {
				if f.Status != "pass" || f.Detail != pass {
					t.Errorf("%+v", f)
				}
				return
			}
			wantReadProblem(t, f, a.Paths.Clusters+"/d.dev/./targets/cilium/"+tc.file, tc.cause)
		})
	}
}

// wantReadProblem reports f when it is not the unknown of the cilium check
// for file, which holds cause.
func wantReadProblem(t *testing.T, f Finding, file, cause string) {
	t.Helper()
	wantDetail := "Could not read the effective Cilium values: " + file + " holds " + cause +
		", which the audit does not model, so the enforcement state cannot be proven."
	wantRemedy := "Remove this form from " + file + ", then re-run 'lo audit'."
	if f.Status != "unknown" || f.Detail != wantDetail || f.Remediation != wantRemedy {
		t.Errorf("got %+v\nwant detail %q", f, wantDetail)
	}
}

// The audit reads each file that it merges for the cilium entry, before
// the merge: spec.bootstrap as the spec file writes it, the valueFiles of
// the entry, and chart.yaml. The render gets the inline values of the entry
// as compact JSON, which keeps no tag and no anchor (`! false` and
// `!!binary` arrive as a bool and a text), so the audit reads
// spec.bootstrap as YAML and gives unknown for each form that the
// allow-list refuses (yqsem.BootstrapProblem), with the spec file named;
// lo bootstrap refuses such a spec. A key twice and an explicit key count
// in the whole spec file, outside spec.bootstrap too: they can change the
// entries that each implementation reads. An anchor, an alias and a merge
// key count on the path to spec.bootstrap (the root mapping, the value of
// spec, their keys) and under it; one elsewhere passes. A valueFiles file that
// the allow-list refuses, or that does not
// parse, fails the parse of the entry: the audit gives unknown for it, with
// the file named, not "not in spec.bootstrap". A merge of the valueFiles
// that fails is unknown too. A plain .nan or .inf in spec.bootstrap, also
// in another entry, does not hide the cilium entry (bash: JSON has no such
// number). A form in a spec with no spec.bootstrap is unknown for the
// per-driver default entry (lo: cilium). The bats twin is "cilium: the
// spec entry, its valueFiles and chart.yaml are read before the merge" in
// tests/unit/audit_test.bats.
func TestCheckCiliumReadsTheEntryItsValueFilesAndChartYAML(t *testing.T) {
	const (
		entry   = "kind: Lo\nspec:\n  bootstrap:\n    - ./targets/cilium: "
		vfEntry = entry + "{valueFiles: [./vf.yaml]}\n"
	)
	for _, tc := range []struct {
		name, spec, vf, chart, file, cause string
	}{
		{name: "a !!binary value in the inline values", spec: entry + "{values: {policyEnforcementMode: !!binary bmV2ZXI=}}\n",
			file: "SPEC", cause: yqsem.FormTag},
		{name: "the non-specific tag in the inline values", spec: entry + "{values: {policyAuditMode: ! false}}\n",
			file: "SPEC", cause: yqsem.FormTag},
		{name: "an anchor on the inline values", spec: entry + "{values: &v {policyAuditMode: false}}\n",
			file: "SPEC", cause: yqsem.FormAnchor},
		{name: "a merge key in the inline values", spec: entry + "{values: {<<: {policyAuditMode: true}, other: 1}}\n",
			file: "SPEC", cause: yqsem.FormMergeKey},
		{name: "a key twice in the inline values", spec: entry + "{values: {policyAuditMode: true, policyAuditMode: false}}\n",
			file: "SPEC", cause: yqsem.FormUnreadable},
		{name: "a plain bool key in the inline values", spec: entry + "{values: {hubble: {on: true}}}\n",
			file: "SPEC", cause: yqsem.FormPlainKey},
		{name: "an anchor in another entry", spec: "kind: Lo\nspec:\n  bootstrap:\n    - x: {values: &v {a: 1}}\n    - ./targets/cilium: {}\n",
			file: "SPEC", cause: yqsem.FormAnchor},
		{name: "a key twice outside spec.bootstrap", spec: "kind: Lo\nx: 1\nx: 2\nspec:\n  bootstrap:\n    - ./targets/cilium: {}\n",
			file: "SPEC", cause: yqsem.FormUnreadable},
		{name: "an anchor outside spec.bootstrap passes", spec: "kind: Lo\nx: &a 1\nspec:\n  bootstrap:\n    - ./targets/cilium: {values: {policyAuditMode: false}}\n"},
		{name: "an anchor on the path to spec.bootstrap", spec: "kind: Lo\nspec: &s\n  bootstrap:\n    - ./targets/cilium: {values: {policyAuditMode: false}}\n",
			file: "SPEC", cause: yqsem.FormAnchor},
		{name: "a merge key in spec", spec: "kind: Lo\nspec:\n  <<: {kubeone: {a: 1}}\n  bootstrap:\n    - ./targets/cilium: {values: {policyAuditMode: false}}\n",
			file: "SPEC", cause: yqsem.FormMergeKey},
		{name: "an explicit key before spec.bootstrap", spec: "kind: Lo\n? spec\n: {bootstrap: [./targets/cilium]}\n",
			file: "SPEC", cause: yqsem.FormUnreadable},
		{name: "a tag outside spec.bootstrap passes", spec: "kind: Lo\nx: !!str y\nspec:\n  bootstrap:\n    - ./targets/cilium: {values: {policyAuditMode: false}}\n"},
		{name: "a tag in a valueFiles file", spec: vfEntry, vf: "policyAuditMode: ! false\n",
			file: "VF", cause: yqsem.FormTag},
		{name: "a key twice in a valueFiles file", spec: vfEntry, vf: "policyAuditMode: true\npolicyAuditMode: false\n",
			file: "VF", cause: yqsem.FormUnreadable},
		{name: "a merge key in a valueFiles file", spec: vfEntry, vf: "<<: {policyAuditMode: true}\n",
			file: "VF", cause: yqsem.FormMergeKey},
		{name: "an alias in a valueFiles file", spec: vfEntry, vf: "x: &f true\npolicyAuditMode: *f\n",
			file: "VF", cause: yqsem.FormAnchor},
		{name: "a second document in a valueFiles file", spec: vfEntry, vf: "policyAuditMode: true\n---\npolicyAuditMode: false\n",
			file: "VF", cause: yqsem.FormDocuments},
		{name: "a valueFiles file that does not parse", spec: vfEntry, vf: "policyAuditMode: [\n",
			file: "VF", cause: yqsem.FormUnreadable},
		{name: "an anchor in chart.yaml", spec: entry + "{}\n", chart: "name: cilium\nmetadata: &m {a: 1}\n",
			file: "CHART", cause: yqsem.FormAnchor},
		{name: "a tag in chart.yaml", spec: entry + "{}\n", chart: "name: ! cilium\n",
			file: "CHART", cause: yqsem.FormTag},
		{name: "a plain .nan in the inline values", spec: entry + "{values: {policyAuditMode: false, x: .nan}}\n",
			file: "SPEC", cause: yqsem.FormNonFinite},
		{name: "a byte order mark in the inline values", spec: entry + "{values: {policyAuditMode: false,\n\xef\xbb\xbfx: 1}}\n",
			file: "SPEC", cause: yqsem.FormBOM},
		{name: "a byte order mark in chart.yaml", spec: entry + "{}\n", chart: "{name: cilium,\n\xef\xbb\xbfvalueFiles: []}\n",
			file: "CHART", cause: yqsem.FormBOM},
		{name: "a plain .inf in another entry", spec: "kind: Lo\nspec:\n  bootstrap:\n    - ./targets/x: {values: {a: .inf}}\n    - ./targets/cilium: {}\n",
			file: "SPEC", cause: yqsem.FormNonFinite},
		{name: "a byte order mark in a spec with no spec.bootstrap (the default entry of lo)", spec: "\xef\xbb\xbfkind: Lo\nspec: {}\n",
			file: "SPEC", cause: yqsem.FormBOM},
		{name: "an explicit key in the inline values", spec: entry + "{values: {?policyAuditMode: true}}\n",
			file: "SPEC", cause: yqsem.FormUnreadable},
		{name: "an explicit key valueFiles in the entry", spec: entry + "{?valueFiles: [./vf.yaml]}\n", vf: "policyAuditMode: true\n",
			file: "SPEC", cause: yqsem.FormUnreadable},
		{name: "an explicit key in a valueFiles file", spec: vfEntry, vf: "? policyAuditMode\n: true\n",
			file: "VF", cause: yqsem.FormUnreadable},
		{name: "an explicit key valueFiles in chart.yaml", spec: entry + "{}\n", chart: "{name: cilium, ?valueFiles: [x.yaml]}\n",
			file: "CHART", cause: yqsem.FormUnreadable},
		{name: "a plain .nan key twice in the inline values", spec: entry + "{values: {.nan: 1, .nan: 2}}\n",
			file: "SPEC", cause: yqsem.FormUnreadable},
		{name: "an alias of a .nan outside spec.bootstrap", spec: "kind: Lo\nx: &n .nan\nspec:\n  bootstrap:\n    - ./targets/cilium: {values: {policyAuditMode: false, a: *n}}\n",
			file: "SPEC", cause: yqsem.FormAnchor},
		{name: "the escape \\' in the inline values", spec: entry + "{values: {policyAuditMode: false, a: \"\\'\"}}\n",
			file: "SPEC", cause: yqsem.FormUnreadable},
		{name: "plain forms pass", spec: entry + "{values: {policyAuditMode: false}, valueFiles: [./vf.yaml]}\n",
			vf: "x: 1\nz: [1, {\"on\": 2}]\n"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			a := newFixtureAuditor(t)
			dom := setupDomain(t, a, "d.dev", tc.spec)
			chart := tc.chart
			if chart == "" {
				chart = "name: cilium\n"
			}
			writeFileT(t, filepath.Join(dom, "targets", "cilium", "chart.yaml"), chart)
			writeFileT(t, filepath.Join(dom, "targets", "cilium", "values.yaml"), "policyAuditMode: false\n")
			if tc.vf != "" {
				writeFileT(t, filepath.Join(dom, "vf.yaml"), tc.vf)
			}
			f := findingByID(t, a.RunDomain("d.dev"), "cilium-policy-enforcement")
			if tc.cause == "" {
				if f.Status != "pass" {
					t.Errorf("%+v", f)
				}
				return
			}
			file := strings.NewReplacer(
				"SPEC", filepath.Join(dom, "cluster.lok8s.yaml"),
				"VF", a.Paths.Clusters+"/d.dev/./vf.yaml",
				"CHART", a.Paths.Clusters+"/d.dev/./targets/cilium/chart.yaml",
			).Replace(tc.file)
			wantReadProblem(t, f, file, tc.cause)
		})
	}
	// A merge of the valueFiles of the cilium entry that fails (a list of
	// inline values on a map) fails the parse of the entry: unknown, never
	// "not in spec.bootstrap".
	a := newFixtureAuditor(t)
	dom := setupDomain(t, a, "d.dev", entry+"{valueFiles: [./vf.yaml], values: [1]}\n")
	writeFileT(t, filepath.Join(dom, "targets", "cilium", "chart.yaml"), "name: cilium\n")
	writeFileT(t, filepath.Join(dom, "vf.yaml"), "policyAuditMode: false\n")
	spec := filepath.Join(dom, "cluster.lok8s.yaml")
	f := findingByID(t, a.RunDomain("d.dev"), "cilium-policy-enforcement")
	wantDetail := "Could not read the effective Cilium values: lo cannot parse the cilium entry of spec.bootstrap in " +
		spec + " (lo bootstrap refuses it), so the enforcement state cannot be proven."
	if f.Status != "unknown" || f.Detail != wantDetail {
		t.Errorf("a merge that fails: %+v, want unknown %q", f, wantDetail)
	}
	// A cilium entry that fails the parse before its valueFiles is found
	// all the same: unknown, never "not in spec.bootstrap".
	a = newFixtureAuditor(t)
	dom = setupDomain(t, a, "d.dev", entry+"{valueFiles: [./missing.yaml]}\n")
	writeFileT(t, filepath.Join(dom, "targets", "cilium", "chart.yaml"), "name: cilium\n")
	spec = filepath.Join(dom, "cluster.lok8s.yaml")
	f = findingByID(t, a.RunDomain("d.dev"), "cilium-policy-enforcement")
	wantDetail = "Could not read the effective Cilium values: lo cannot parse the cilium entry of spec.bootstrap in " +
		spec + " (lo bootstrap refuses it), so the enforcement state cannot be proven."
	if f.Status != "unknown" || f.Detail != wantDetail {
		t.Errorf("a valueFiles file that is not there: %+v, want unknown %q", f, wantDetail)
	}
}

func TestCheckCiliumNoValuesAtAll(t *testing.T) {
	a := newFixtureAuditor(t)
	writeFileT(t, filepath.Join(a.Paths.Lok8s, "addons", "cilium", "chart.yaml"), "name: cilium\n")
	setupDomain(t, a, "d.dev", "kind: Lo\n")
	f := findingByID(t, a.RunDomain("d.dev"), "cilium-policy-enforcement")
	if f.Status != "unknown" || !strings.Contains(f.Detail, "Could not read Cilium values under ") {
		t.Errorf("%+v", f)
	}
}

// An entry that the parse refuses before it finds the folder of the entry
// (a map with more than one key, a value that is not a map) can be the
// cilium entry: with no other cilium entry, the check is unknown, never "not
// in spec.bootstrap". With a cilium entry that parses, the audit reads that
// entry. A failed entry that is not cilium is skipped. The bats twin is
// "cilium: an entry that the parse cannot place is unknown" in
// tests/unit/audit_test.bats.
func TestCheckCiliumMalformedEntry(t *testing.T) {
	const unplaced = "Could not read the effective Cilium values: lo cannot parse an entry of spec.bootstrap in %s (lo bootstrap refuses it), so the audit cannot tell whether it is the cilium entry."
	for _, tc := range []struct {
		name, spec, status, detail string
	}{
		{"a map with two keys", "kind: Lo\nspec:\n  bootstrap:\n    - cilium: {}\n      other: {}\n", "unknown", unplaced},
		{"a value that is not a map", "kind: Lo\nspec:\n  bootstrap:\n    - cilium: [1]\n", "unknown", unplaced},
		{"a map with two keys, then cilium", "kind: Lo\nspec:\n  bootstrap:\n    - a: {}\n      b: {}\n    - cilium\n", "fail", ""},
		{"another entry that fails", "kind: Lo\nspec:\n  bootstrap:\n    - ./targets/x: {wait: maybe}\n", "pass", ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			a := newFixtureAuditor(t)
			ciliumAddon(t, a, map[string]string{"values.yaml": "policyAuditMode: true\n"})
			dom := setupDomain(t, a, "d.dev", tc.spec)
			f := findingByID(t, a.RunDomain("d.dev"), "cilium-policy-enforcement")
			if f.Status != tc.status {
				t.Errorf("%+v, want %s", f, tc.status)
			}
			if tc.detail != "" && f.Detail != fmt.Sprintf(tc.detail, filepath.Join(dom, "cluster.lok8s.yaml")) {
				t.Errorf("detail %q", f.Detail)
			}
			if tc.status == "pass" && !strings.Contains(f.Detail, "not in spec.bootstrap") {
				t.Errorf("detail %q, want not in spec.bootstrap", f.Detail)
			}
		})
	}
}

func TestCheckCiliumTargetPathEntry(t *testing.T) {
	a := newFixtureAuditor(t)
	dir := setupDomain(t, a, "d.dev", `kind: KubeOne
spec:
  bootstrap:
    - ./targets/cilium
`)
	writeFileT(t, filepath.Join(dir, "targets", "cilium", "values.yaml"), "policyAuditMode: true\n")
	f := findingByID(t, a.RunDomain("d.dev"), "cilium-policy-enforcement")
	if f.Status != "fail" {
		t.Errorf("path-resolved cilium dir must be audited: %+v", f)
	}
}

// ── exposed-endpoints ────────────────────────────────────────────────────────

func exposedFinding(t *testing.T, targets map[string]string) Finding {
	t.Helper()
	a := newFixtureAuditor(t)
	dir := setupDomain(t, a, "d.dev", "kind: KubeOne\n")
	for name, content := range targets {
		writeFileT(t, filepath.Join(dir, name), content)
	}
	return findingByID(t, a.RunDomain("d.dev"), "exposed-endpoints")
}

func TestCheckExposedNothingToScan(t *testing.T) {
	f := exposedFinding(t, nil)
	if f.Status != "unknown" || f.Severity != "medium" {
		t.Errorf("%+v", f)
	}
}

func TestCheckExposedNodePort(t *testing.T) {
	f := exposedFinding(t, map[string]string{"targets/svc.yaml": "spec:\n  type: NodePort\n"})
	if f.Status != "fail" || f.Severity != "medium" ||
		!strings.Contains(f.Detail, "1 manifest(s) declare a NodePort Service") {
		t.Errorf("%+v", f)
	}
}

func TestCheckExposedWordBoundary(t *testing.T) {
	// NodePortXyz must NOT match — the portable word-boundary contract.
	f := exposedFinding(t, map[string]string{"targets/svc.yaml": "spec:\n  type: NodePortXyz\n"})
	if f.Status != "pass" {
		t.Errorf("NodePortXyz must not count as NodePort: %+v", f)
	}
}

func TestCheckExposedRoutesWithoutDeny(t *testing.T) {
	f := exposedFinding(t, map[string]string{"targets/route.yaml": "kind: HTTPRoute\n"})
	if f.Status != "warn" || !strings.Contains(f.Detail, "1 HTTPRoute(s) exposed with no default-Deny") {
		t.Errorf("%+v", f)
	}
}

func TestCheckExposedLoadBalancer(t *testing.T) {
	f := exposedFinding(t, map[string]string{"targets/svc.yaml": "spec:\n  type: LoadBalancer\n"})
	if f.Status != "warn" || f.Severity != "low" {
		t.Errorf("%+v", f)
	}
}

const gatewayDeny = `kind: SecurityPolicy
spec:
  targetRefs:
    - kind: Gateway
      name: shared
  authorization:
    defaultAction: Deny
    rules:
      - action: Allow
        principal:
          clientCIDRs: ["10.0.0.0/8"]
`

func TestCheckExposedLBWithDenyPasses(t *testing.T) {
	f := exposedFinding(t, map[string]string{
		"targets/svc.yaml":    "spec:\n  type: LoadBalancer\n",
		"targets/policy.yaml": gatewayDeny,
	})
	if f.Status != "pass" || !strings.Contains(f.Detail, "1 LoadBalancer + a default-Deny") {
		t.Errorf("%+v", f)
	}
}

func TestCheckExposedRouteOverrideCancelsDeny(t *testing.T) {
	f := exposedFinding(t, map[string]string{
		"targets/policy.yaml": gatewayDeny + `---
kind: SecurityPolicy
spec:
  targetRef:
    kind: HTTPRoute
    name: app
  authorization:
    defaultAction: Allow
`,
	})
	if f.Status != "fail" || f.Severity != "high" {
		t.Fatalf("unmerged route policy must cancel the carve-out: %+v", f)
	}
	if !strings.Contains(f.Detail, "1 route-level SecurityPolicy(ies) carry no usable mergeType") {
		t.Errorf("detail = %q", f.Detail)
	}
	if strings.Contains(f.Detail, "SEPARATELY") {
		t.Errorf("no NodePort → no SEPARATELY clause: %q", f.Detail)
	}
}

func TestCheckExposedOverridePlusNodePortSharesOneFinding(t *testing.T) {
	f := exposedFinding(t, map[string]string{
		"targets/svc.yaml": "spec:\n  type: NodePort\n",
		"targets/policy.yaml": gatewayDeny + `---
kind: SecurityPolicy
spec:
  targetRef:
    kind: HTTPRoute
    name: app
  authorization:
    defaultAction: Allow
`,
	})
	if f.Status != "fail" || f.Severity != "high" {
		t.Fatalf("%+v", f)
	}
	// The NodePort is reported WITH the override, not swallowed by it (one
	// finding per check id is the report's contract).
	if !strings.Contains(f.Detail, "SEPARATELY, 1 manifest(s) declare a NodePort Service") {
		t.Errorf("detail = %q", f.Detail)
	}
	if !strings.Contains(f.Remediation, "Then handle the NodePort Service(s) as their own fix") {
		t.Errorf("remediation = %q", f.Remediation)
	}
}

func TestCheckExposedMergedRoutePolicyKeepsDeny(t *testing.T) {
	f := exposedFinding(t, map[string]string{
		"targets/svc.yaml": "spec:\n  type: LoadBalancer\n",
		"targets/policy.yaml": gatewayDeny + `---
kind: SecurityPolicy
spec:
  targetRef:
    kind: HTTPRoute
    name: app
  mergeType: StrategicMerge
  authorization:
    defaultAction: Allow
`,
	})
	if f.Status != "pass" {
		t.Errorf("StrategicMerge route policy must not cancel the deny: %+v", f)
	}
}

func TestCheckExposedScansArtifactsToo(t *testing.T) {
	a := newFixtureAuditor(t)
	dir := setupDomain(t, a, "d.dev", "kind: KubeOne\n")
	writeFileT(t, filepath.Join(dir, "artifacts.yaml"), "spec:\n  type: NodePort\n")
	f := findingByID(t, a.RunDomain("d.dev"), "exposed-endpoints")
	if f.Status != "fail" {
		t.Errorf("artifacts.yaml must be scanned: %+v", f)
	}
}

// ── k8s-version-support ──────────────────────────────────────────────────────

func k8sFinding(t *testing.T, spec string) Finding {
	t.Helper()
	a := newFixtureAuditor(t)
	setupDomain(t, a, "d.dev", spec)
	return findingByID(t, a.RunDomain("d.dev"), "k8s-version-support")
}

func TestCheckK8sVersion(t *testing.T) {
	cases := []struct {
		name, today, version, kind, wantStatus, wantSeverity, wantDetail string
	}{
		{"supported passes", "2026-10-06", "v1.35.4", "KubeOne", "pass", "high", "Kubernetes 1.35 is within the supported window (1.34, 1.35, 1.36, 1.37)."},
		{"eol fails on prod intent", "2026-10-06", "v1.33.2", "KubeOne", "fail", "high", "Kubernetes 1.33 is End-of-Life (oldest supported minor: 1.34) — no upstream security patches."},
		{"eol warns on dev", "2026-10-06", "v1.33.2", "Lo", "warn", "medium", "Kubernetes 1.33 is End-of-Life (oldest supported minor: 1.34) — no upstream security patches."},
		{"newer than known warns", "2026-10-06", "v1.99.0", "KubeOne", "warn", "low", "Kubernetes 1.99 is newer than the newest minor this audit knows (1.37) — the support list may be stale."},
		{"pinned digest suffix stripped", "2026-10-06", "v1.34.1@sha256:abc", "KubeOne", "pass", "high", "Kubernetes 1.34 is within the supported window (1.34, 1.35, 1.36, 1.37)."},
		{"unparseable is unknown", "2026-10-06", "latest", "KubeOne", "unknown", "medium", "Could not parse spec.kubernetes.version ('latest')."},
		// The table is dated: a minor reaches EOL on its date with no code change.
		{"the day before the EOL date still passes", "2026-10-26", "v1.34.8", "KubeOne", "pass", "high", "Kubernetes 1.34 is within the supported window (1.34, 1.35, 1.36, 1.37)."},
		{"on the EOL date it fails", "2026-10-27", "v1.34.8", "KubeOne", "fail", "high", "Kubernetes 1.34 is End-of-Life (oldest supported minor: 1.35) — no upstream security patches."},
		{"a table that is all past EOL warns that it is out of date", "2028-01-01", "v1.36.1", "KubeOne", "warn", "low", "Kubernetes 1.36: every minor this audit knows is past its EOL date. The support table is out of date."},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			t.Setenv(k8sTodayEnv, tc.today)
			f := k8sFinding(t, fmt.Sprintf("kind: %s\nspec:\n  kubernetes:\n    version: %s\n", tc.kind, tc.version))
			if f.Status != tc.wantStatus || f.Severity != tc.wantSeverity {
				t.Errorf("status/severity = %s/%s, want %s/%s", f.Status, f.Severity, tc.wantStatus, tc.wantSeverity)
			}
			if f.Detail != tc.wantDetail {
				t.Errorf("detail = %q, want %q", f.Detail, tc.wantDetail)
			}
			// Every verdict is keyed to one spec value → every finding
			// carries its location for SARIF.
			if f.File == "" {
				t.Error("k8s-version finding must carry its file")
			}
			if f.Line != 4 {
				t.Errorf("line = %d, want 4 (the version key's line)", f.Line)
			}
		})
	}
}

func TestCheckK8sVersionAbsent(t *testing.T) {
	t.Setenv(k8sTodayEnv, "2026-10-06")
	f := k8sFinding(t, "kind: KubeOne\n")
	if f.Status != "unknown" || f.Detail != "Could not parse spec.kubernetes.version ('<empty>')." {
		t.Errorf("%+v", f)
	}
	if f.Line != 0 {
		t.Errorf("absent key line = %d, want 0", f.Line)
	}
}

// TestCheckK8sVersionLoWithoutVersion: a Lo cluster without a version uses
// the default node image of kind. The audit reports that as a neutral pass,
// not as a version it could not parse. Bash twin: the "a Lo cluster without
// spec.kubernetes.version" tests in tests/unit/audit_test.bats.
func TestCheckK8sVersionLoWithoutVersion(t *testing.T) {
	t.Setenv(k8sTodayEnv, "2026-10-06")
	const detail = "spec.kubernetes.version is not set. The Lo cluster uses the default node image of the installed kind release."
	const remediation = "No action. To pin the Kubernetes version, set spec.kubernetes.version to a kindest/node image tag of a supported minor, for example v1.37.x."
	for _, spec := range []string{
		"kind: Lo\n",
		"kind: Lo\nspec:\n  kubernetes: {}\n",
		"kind: Lo\nspec:\n  kubernetes:\n    version: ~\n",
		"kind: Lo\nspec:\n  kubernetes:\n    version: \"\"\n",
		"kind: Lo\nspec:\n  kubernetes:\n    version: \"null\"\n",
		"kind: Lo\nspec:\n  kubernetes:\n    version: |\n      null\n",
	} {
		f := k8sFinding(t, spec)
		if f.Status != "pass" || f.Severity != "low" || f.Detail != detail || f.Remediation != remediation {
			t.Errorf("%q: %+v", spec, f)
		}
	}
	for _, tc := range []struct{ name, spec, status, detail string }{
		// Only a Lo cluster follows the kind default.
		{"KubeOne without a version", "kind: KubeOne\n", "unknown", "Could not parse spec.kubernetes.version ('<empty>')."},
		// A spec that the reader refuses is not "not set": the finding names
		// the reader's problem.
		{"Lo with a list", "kind: Lo\nspec:\n  kubernetes: []\n", "unknown",
			"spec.kubernetes.version cannot be read: spec.kubernetes is a list, not a map. Write spec.kubernetes as a YAML map."},
		{"Lo with a merge key of a scalar", "s: &s v1.31.4\nkind: Lo\nspec:\n  kubernetes: {<<: *s}\n", "unknown",
			"spec.kubernetes.version cannot be read: a merge key (<<) in the spec file does not refer to a map or a list of maps. Correct the merge key."},
		{"Lo with a custom tag", "kind: Lo\nspec:\n  kubernetes:\n    version: latest\n", "unknown", "Could not parse spec.kubernetes.version ('latest')."},
		// The audit takes the version from the reader: a merged version and
		// the last duplicate key get their support verdict.
		{"Lo with a merged version", "x: &v {version: v1.35.4}\nkind: Lo\nspec:\n  kubernetes:\n    <<: *v\n", "pass",
			"Kubernetes 1.35 is within the supported window (1.34, 1.35, 1.36, 1.37)."},
		{"KubeOne with a merged version", "x: &v {version: v1.33.2}\nkind: KubeOne\nspec:\n  kubernetes:\n    <<: *v\n", "fail",
			"Kubernetes 1.33 is End-of-Life (oldest supported minor: 1.34) — no upstream security patches."},
		{"the last duplicate key", "kind: KubeOne\nspec:\n  kubernetes:\n    version: v1.33.2\n    version: v1.35.4\n", "pass",
			"Kubernetes 1.35 is within the supported window (1.34, 1.35, 1.36, 1.37)."},
	} {
		if f := k8sFinding(t, tc.spec); f.Status != tc.status || f.Detail != tc.detail {
			t.Errorf("%s: %+v", tc.name, f)
		}
	}
}

// The support table: newest first, one row per minor, valid dates, and each
// EOL date before the date of the row above it.
func TestK8sMinorEOLTable(t *testing.T) {
	for i, row := range k8sMinorEOL {
		if _, err := time.Parse("2006-01-02", row.eol); err != nil {
			t.Errorf("row %d (%s): EOL %q is not yyyy-mm-dd", i, row.minor, row.eol)
		}
		if i > 0 {
			prev := k8sMinorEOL[i-1]
			if minorRank(row.minor) >= minorRank(prev.minor) {
				t.Errorf("row %d: %s is not older than %s", i, row.minor, prev.minor)
			}
			if row.eol >= prev.eol {
				t.Errorf("row %d: %s ends %s, not before %s (%s)", i, row.minor, row.eol, prev.minor, prev.eol)
			}
		}
	}
}

// The bash twin reads the same table (_AUDIT_K8S_MINOR_EOL in the embedded
// mirror of .lok8s/libs/audit). Two hand-kept copies drift; this fails first.
func TestK8sMinorEOLMatchesBash(t *testing.T) {
	src, err := os.ReadFile(filepath.Join(testutil.RepoRoot(t), "internal", "assets", "lok8s", "libs", "audit"))
	if err != nil {
		t.Fatal(err)
	}
	m := regexp.MustCompile(`(?m)^_AUDIT_K8S_MINOR_EOL="([^"]*)"$`).FindSubmatch(src)
	if m == nil {
		t.Fatal("_AUDIT_K8S_MINOR_EOL not found in libs/audit")
	}
	var goRows []string
	for _, row := range k8sMinorEOL {
		goRows = append(goRows, row.minor+":"+row.eol)
	}
	if got, want := string(m[1]), strings.Join(goRows, " "); got != want {
		t.Errorf("bash table %q != Go table %q", got, want)
	}
}

func TestK8sTodayEnv(t *testing.T) {
	t.Setenv(k8sTodayEnv, "2026-10-27")
	if got := k8sToday(); got != "2026-10-27" {
		t.Errorf("pinned today = %q", got)
	}
	t.Setenv(k8sTodayEnv, "not-a-date")
	// k8sToday reads the clock between the two reads here, so its date is one
	// of the two: equal to both except across UTC midnight.
	before := time.Now().UTC().Format("2006-01-02")
	got := k8sToday()
	after := time.Now().UTC().Format("2006-01-02")
	if got != before && got != after {
		t.Errorf("a malformed pin must fall back to today (%s..%s), got %q", before, after, got)
	}
}

// ── privileged-workloads ─────────────────────────────────────────────────────

func TestCheckPrivileged(t *testing.T) {
	cases := []struct {
		name       string
		targets    map[string]string
		wantStatus string
		wantDetail string
	}{
		{"no targets", nil, "pass", "No per-cluster target manifests to scan (framework addons are vetted separately)."},
		{"clean targets", map[string]string{"targets/a.yaml": "kind: ConfigMap\n"}, "pass",
			"No privileged / hostNetwork / hostPath usage in per-cluster targets."},
		{"elevated access", map[string]string{
			"targets/a.yaml": "privileged: true\nhostNetwork: true\n",
			"targets/b.yml":  "hostPath:\n  path: /\n",
		}, "warn", "Per-cluster targets use elevated access: privileged=1, hostNetwork=1, hostPath=1 manifest(s)."},
		{"privilegedX word boundary", map[string]string{"targets/a.yaml": "privileged: trueX\n"}, "pass",
			"No privileged / hostNetwork / hostPath usage in per-cluster targets."},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			a := newFixtureAuditor(t)
			dir := setupDomain(t, a, "d.dev", "kind: KubeOne\n")
			for name, content := range tc.targets {
				writeFileT(t, filepath.Join(dir, name), content)
			}
			f := findingByID(t, a.RunDomain("d.dev"), "privileged-workloads")
			if f.Status != tc.wantStatus || f.Detail != tc.wantDetail {
				t.Errorf("got %s %q, want %s %q", f.Status, f.Detail, tc.wantStatus, tc.wantDetail)
			}
		})
	}
}

func TestCheckPrivilegedIgnoresArtifacts(t *testing.T) {
	a := newFixtureAuditor(t)
	dir := setupDomain(t, a, "d.dev", "kind: KubeOne\n")
	// Scoped to targets/ — the vetted framework addons (rendered into
	// artifacts) legitimately need host access.
	writeFileT(t, filepath.Join(dir, "artifacts.yaml"), "privileged: true\n")
	f := findingByID(t, a.RunDomain("d.dev"), "privileged-workloads")
	if f.Status != "pass" {
		t.Errorf("artifacts must not count for privileged: %+v", f)
	}
}

// ── plaintext-endpoints ──────────────────────────────────────────────────────

func TestCheckPlaintextIssuer(t *testing.T) {
	a := newFixtureAuditor(t)
	setupDomain(t, a, "d.dev", "kind: KubeOne\nspec:\n  oidc:\n    issuer: http://id.example.com\n")
	f := findingByID(t, a.RunDomain("d.dev"), "plaintext-endpoints")
	if f.Status != "fail" || f.Severity != "high" {
		t.Fatalf("%+v", f)
	}
	if f.Detail != "spec.oidc.issuer is not HTTPS ('http://id.example.com') — the apiserver would trust an OIDC token issuer over plaintext." {
		t.Errorf("detail = %q", f.Detail)
	}
	if f.File == "" || f.Line != 4 {
		t.Errorf("issuer finding must carry file+line, got %q:%d", f.File, f.Line)
	}
}

func TestCheckPlaintextTargets(t *testing.T) {
	a := newFixtureAuditor(t)
	dir := setupDomain(t, a, "d.dev", "kind: KubeOne\nspec:\n  oidc:\n    issuer: https://id.example.com\n")
	writeFileT(t, filepath.Join(dir, "targets", "cm.yaml"), strings.Join([]string{
		"a: http://plain.example.com/path",
		"dup: http://plain.example.com/other", // same endpoint → sort -u dedupes
		"b: http://second.example.org",
		"skip1: http://localhost:8080",
		"skip2: http://127.0.0.1/x",
		"skip3: http://www.w3.org/2001/XMLSchema",
		"skip4: http://schemas.example.com/x",
		"skip5: http://svc.ns.svc.cluster.local",
		""}, "\n"))
	f := findingByID(t, a.RunDomain("d.dev"), "plaintext-endpoints")
	if f.Status != "warn" {
		t.Fatalf("%+v", f)
	}
	if f.Detail != "2 plaintext http:// endpoint(s) referenced in per-cluster targets." {
		t.Errorf("detail = %q (exclusions/dedupe broken)", f.Detail)
	}
}

func TestCheckPlaintextClean(t *testing.T) {
	a := newFixtureAuditor(t)
	setupDomain(t, a, "d.dev", "kind: KubeOne\nspec:\n  oidc:\n    issuer: https://id.example.com\n")
	f := findingByID(t, a.RunDomain("d.dev"), "plaintext-endpoints")
	if f.Status != "pass" || f.Detail != "No plaintext OIDC issuer or http:// endpoints found." {
		t.Errorf("%+v", f)
	}
}
