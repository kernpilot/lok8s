package audit

// The six audit checks, transcribed 1:1 from .lok8s/libs/audit — every
// message, severity, status, and branch order is load-bearing (the parity
// harness diffs the output byte-for-byte against the bash implementation).

import (
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

	"github.com/kernpilot/lok8s/internal/addons"
	"github.com/kernpilot/lok8s/internal/assets"
	lodriver "github.com/kernpilot/lok8s/internal/driver/lo"
	"github.com/kernpilot/lok8s/internal/fsutil"
	"github.com/kernpilot/lok8s/internal/yqsem"
)

var minorRe = regexp.MustCompile(`^([0-9]+)\.([0-9]+)`)

// checkEncryption — is the apiserver told to encrypt Secrets before writing
// them to etcd? For KubeOne the authoritative static signal is the driver's
// features.encryptionProviders.enable; a spec override wins; a rendered
// EncryptionConfiguration in artifacts is accepted as proof ONLY when it uses
// a real provider for the `secrets` resource — an identity-only or empty
// config encrypts NOTHING and is treated as DISABLED, not pass. FAIL if
// explicitly disabled on a prod-intent cluster. kind=lo (local kind/dev)
// short-circuits to n/a (pass) FIRST — the documented contract — so no other
// path (an explicit enable: false, an identity-only config) can degrade a
// throwaway dev cluster to warn.
func (a *Auditor) checkEncryption(r *run, domainName, domainDir, specFile, kind string) {
	const id = "encryption-at-rest"
	const title = "Secret encryption at rest (etcd)"

	if kind == "lo" {
		r.emit(Finding{ID: id, Title: title, Severity: "high", Status: "pass",
			Detail:      "kind=lo (local kind/dev cluster) — at-rest encryption is not required for a throwaway cluster.",
			Remediation: "For a production cluster (KubeOne), keep features.encryptionProviders.enable: true (the shipped default)."})
		return
	}

	// 1. Spec override wins (a user can force it on or off). Read WITHOUT the
	// `//` default operator — `//` treats a literal `false` as empty and
	// would swallow an explicit enable: false, mis-reporting a disabled
	// cluster as unset. yqRenderNode keeps the raw literal ("null" when
	// absent), so ONLY an exact true/false counts — the same strictness as
	// the bash string compare.
	specDoc := firstDocNode(specFile)
	specEnable := yqRenderNode(yqsem.Lookup(specDoc, "spec", "features", "encryptionProviders", "enable"))
	if specEnable == "null" {
		specEnable = yqRenderNode(yqsem.Lookup(specDoc, "spec", "encryption", "atRest"))
	}
	if specEnable == "null" {
		specEnable = ""
	}

	// 2. KubeOne driver default — the authoritative static signal for kubeone.
	driverEnable := ""
	koCore, _, _ := assets.Peek(a.Paths, "drivers/kubeone/cluster/core/kubeone.yaml")
	if kind == "kubeone" && fsutil.FileExists(koCore) {
		driverEnable = yqRenderNode(lookupFile(koCore, "features", "encryptionProviders", "enable"))
		if driverEnable == "null" {
			driverEnable = ""
		}
	}

	// 3. Rendered-artifacts fallback (any driver): a REAL
	// EncryptionConfiguration. Presence records that a config exists;
	// encryptionEncryptsSecrets requires a real provider to be the write
	// provider for the `secrets` resource.
	artifacts := artifactFiles(domainDir)
	artifactPresent := artifactsContain(artifacts, "kind: EncryptionConfiguration")
	artifactEncrypts := artifactPresent && encryptionEncryptsSecrets(artifacts)

	enabled := "" // true | false | "" (unknown)
	if specEnable == "true" || specEnable == "false" {
		enabled = specEnable
	} else if driverEnable != "" {
		enabled = driverEnable
	}

	// PASS: an explicit enable, or artifacts that PROVABLY encrypt Secrets.
	if enabled == "true" || artifactEncrypts {
		r.emit(Finding{ID: id, Title: title, Severity: "high", Status: "pass",
			Detail:      "At-rest encryption is configured — the apiserver encrypts Secrets before writing them to etcd.",
			Remediation: "No action. Rotate the encryption key periodically (KubeOne re-encrypts Secrets on apply)."})
		return
	}
	// FAIL/WARN: explicitly disabled (flag false) OR a rendered
	// EncryptionConfiguration that leaves `secrets` unencrypted (identity-only
	// / empty / identity as the write provider). Both leave Secrets base64 in
	// etcd.
	if enabled == "false" || artifactPresent {
		severity, status := "high", "fail"
		if !prodIntent(kind) {
			severity, status = "medium", "warn"
		}
		detail := "A rendered EncryptionConfiguration does NOT encrypt Secrets — no aescbc/secretbox/kms provider is the write provider for the 'secrets' resource (identity-only or empty) — Secrets are stored base64-only in etcd."
		if enabled == "false" {
			detail = "At-rest encryption is DISABLED (encryptionProviders.enable: false) — Secrets are stored base64-only in etcd."
		}
		r.emit(Finding{ID: id, Title: title, Severity: severity, Status: status,
			Detail:      detail,
			Remediation: "Set features.encryptionProviders.enable: true (KubeOne driver) and re-provision so the apiserver encrypts Secrets with a real provider (aescbc/secretbox/kms), not identity."})
		return
	}
	r.emit(Finding{ID: id, Title: title, Severity: "high", Status: "unknown",
		Detail:      "Could not statically determine at-rest encryption for kind=" + kind + " — no spec/driver flag and no rendered EncryptionConfiguration.",
		Remediation: "Run 'lo build " + domainName + "' to render artifacts, or confirm the control plane sets --encryption-provider-config."})
}

// checkCilium — AUDIT mode logs policy verdicts but enforces NOTHING, so a
// cluster in policyAuditMode: true has NetworkPolicies that block nothing.
// This is a HIGH finding and is the shipped default for KubeOne
// (addons/cilium/values.kubeone.yaml: policyAuditMode: true), so it fires on
// the stock pilot config — by design.
func (a *Auditor) checkCilium(r *run, domainName, specFile, kind, provider string) {
	const id = "cilium-policy-enforcement"
	const title = "Cilium network-policy enforcement"

	// Is cilium deployed? Resolve spec.bootstrap through the SAME parser the
	// apply path uses, then find the entry whose resolved dir basename is
	// 'cilium'. A cilium entry that fails the parse is found all the same
	// (a valueFiles file that the allow-list refuses, a merge that fails, a
	// field that the parse refuses): it is an unknown below, never "not in
	// spec.bootstrap". An entry whose parse fails before it finds the folder
	// of the entry can be the cilium entry: with no other cilium entry, the
	// check is unknown. Another entry that fails the parse is skipped (bash:
	// the same loop in audit::check_cilium).
	//
	// Before the search: a spec file that holds a form that lo does not
	// stack (yqsem.BootstrapProblem), also a file that lo cannot read, is
	// unknown, with the file named. Such a form can hide an entry from one
	// implementation (an explicit key ?bootstrap, a key twice, a plain .nan
	// that the JSON of the bash resolve cannot hold), and lo bootstrap
	// refuses the spec (bash: the same check first in audit::check_cilium).
	if p := specReadProblem(specFile); p != "" {
		emitReadProblem(r, id, title, specFile, p)
		return
	}
	var cil bootstrapEntry
	found, parseFailed, unplaced := false, false, false
	for _, entry := range resolveBootstrapEntries(specFile, kind) {
		e, ok := a.parseBootstrapEntry(domainName, entry)
		// A parse that fails before it finds the folder of the entry (a map
		// with more than one key, a value that is not a map) cannot tell
		// whether the entry is cilium.
		if e.dir == "" {
			unplaced = unplaced || !ok
			continue
		}
		if filepath.Base(e.dir) != "cilium" {
			continue
		}
		cil = e
		found, parseFailed = true, !ok
		break
	}
	if !found && unplaced {
		r.emit(Finding{ID: id, Title: title, Severity: "high", Status: "unknown",
			Detail:      "Could not read the effective Cilium values: lo cannot parse an entry of spec.bootstrap in " + specFile + " (lo bootstrap refuses it), so the audit cannot tell whether it is the cilium entry.",
			Remediation: "Fix the entries of spec.bootstrap in " + specFile + " (run 'lo bootstrap --dry-run' to see the error), then re-run 'lo audit'."})
		return
	}
	if !found {
		r.emit(Finding{ID: id, Title: title, Severity: "high", Status: "pass",
			Detail:      "Cilium is not in spec.bootstrap — network-policy enforcement is provided by another CNI (not audited here).",
			Remediation: "If this cluster uses a different CNI, ensure its NetworkPolicy support is enabled and enforcing."})
		return
	}

	// A file of the entry that the audit reads and that the allow-list
	// refuses is unknown, with the file named, before the merge (bash: the
	// same order in audit::check_cilium): the valueFiles of the entry, then
	// chart.yaml.
	if file, cause := entryReadProblem(cil); file != "" {
		emitReadProblem(r, id, title, file, cause)
		return
	}
	// A cilium entry that the parse refuses for another reason (a merge
	// of its valueFiles that fails) is unknown too: lo bootstrap refuses
	// it.
	if parseFailed {
		r.emit(Finding{ID: id, Title: title, Severity: "high", Status: "unknown",
			Detail:      "Could not read the effective Cilium values: lo cannot parse the cilium entry of spec.bootstrap in " + specFile + " (lo bootstrap refuses it), so the enforcement state cannot be proven.",
			Remediation: "Fix the cilium entry of spec.bootstrap in " + specFile + " (run 'lo bootstrap --dry-run' to see the error), then re-run 'lo audit'."})
		return
	}

	// Effective values: the chart's own values < base < driver(kind) <
	// provider < inline (later wins), the stack of addons.ValueStack that
	// addons::render uses, but a pure deep merge (no kustomize/network). A
	// stack that lo cannot read (a valueFiles entry that is not there), or
	// that the render does not give khelm as the audit reads it
	// (renderBranchError), is the unknown below.
	own := addons.OwnValueFiles(cil.dir, kind, provider)
	layers, stackErr := addons.ValueStack(cil.dir, own)
	hasInline := cil.inlineInclude
	if stackErr == nil {
		stackErr = renderBranchError(cil.dir, len(own) > 0 || hasInline, hasInline)
	}
	// A values file of the stack that the allow-list refuses
	// (layerReadProblem) is unknown too, with the file named. It holds on
	// both branches: lo merges the file, or khelm reads it in place.
	if stackErr == nil {
		if file, cause := layerReadProblem(layers); file != "" {
			emitReadProblem(r, id, title, file, cause)
			return
		}
	}
	if stackErr == nil && len(layers) == 0 && !hasInline {
		r.emit(Finding{ID: id, Title: title, Severity: "high", Status: "unknown",
			Detail:      "Could not read Cilium values under " + cil.dir + ".",
			Remediation: "Ensure the cilium addon ships values.yaml / values." + kind + ".yaml."})
		return
	}
	var inline = cil.inline
	if !hasInline {
		inline = nil
	}
	auditMode, enforceMode := "", ""
	if merged, err := mergeValueLayers(layers, inline); stackErr == nil && err == nil {
		auditMode = altNode(yqsem.MapGet(merged, "policyAuditMode"), "false")
		enforceMode = altNode(yqsem.MapGet(merged, "policyEnforcementMode"), "")
	}
	// Merge/parse failure (e.g. an unparseable inline override in
	// spec.bootstrap) → UNKNOWN, never a fall-through pass and never a crash:
	// values we cannot read cannot prove enforcement is on. A successful read
	// always yields "true"/"false" for auditMode, so anything else means
	// unreadable values.
	if auditMode != "true" && auditMode != "false" {
		r.emit(Finding{ID: id, Title: title, Severity: "high", Status: "unknown",
			Detail:      "Could not parse/merge the effective Cilium values (base/driver/provider/inline override) — the values are unreadable, so the enforcement state cannot be proven.",
			Remediation: "Fix the YAML (addons/cilium/values*.yaml or the spec.bootstrap cilium override), then re-run 'lo audit'."})
		return
	}

	if auditMode == "true" {
		r.emit(Finding{ID: id, Title: title, Severity: "high", Status: "fail",
			Detail:      "Cilium policyAuditMode: true — NetworkPolicies (incl. host-firewall CCNPs) are LOGGED, not enforced; nothing is actually blocked.",
			Remediation: "Validate the allow-set (hubble observe --verdict AUDIT covers etcd 2379/2380, apiserver 6443, kubelet 10250, vxlan 8472), then set policyAuditMode: false in addons/cilium/values." + kind + ".yaml (or a spec.bootstrap cilium override) to ENFORCE."})
		return
	}
	if enforceMode == "never" {
		r.emit(Finding{ID: id, Title: title, Severity: "high", Status: "fail",
			Detail:      "Cilium policyEnforcementMode: never — NetworkPolicy enforcement is disabled cluster-wide.",
			Remediation: "Set policyEnforcementMode to 'default' (or 'always') so NetworkPolicies are honored."})
		return
	}
	if enforceMode == "" {
		enforceMode = "default"
	}
	r.emit(Finding{ID: id, Title: title, Severity: "high", Status: "pass",
		Detail:      "Cilium enforces NetworkPolicies (policyAuditMode: false, policyEnforcementMode: " + enforceMode + ").",
		Remediation: "No action — keep policyAuditMode off; add NetworkPolicies to restrict east-west traffic."})
}

// renderBranchError returns why the audit cannot read the values of the
// chart addon in dir as its render gives them to khelm, or nil (bash: the
// same check in audit::check_cilium). When lo stacks (stacks: own files or
// inline values), the render refuses a folder that holds a name that it
// writes into its copy (addons.StagedNameInUse). When nothing stacks,
// khelm renders chart.yaml in place: a listed file with more than one
// document (Helm reads the first one only) is a form that the allow-list
// refuses, and layerReadProblem names it.
func renderBranchError(dir string, stacks, inline bool) error {
	if !stacks || !fsutil.FileExists(filepath.Join(dir, "chart.yaml")) {
		return nil
	}
	if name := addons.StagedNameInUse(dir, inline); name != "" {
		return fmt.Errorf("%s holds %s, a name of the copy of the render", dir, name)
	}
	return nil
}

// emitReadProblem emits the unknown for a file that the cilium check reads
// and that holds cause, a form that the allow-list of the values that lo
// stacks refuses (bash: audit::_read_problem_emit).
func emitReadProblem(r *run, id, title, file, cause string) {
	r.emit(Finding{ID: id, Title: title, Severity: "high", Status: "unknown",
		Detail:      "Could not read the effective Cilium values: " + file + " holds " + cause + ", which the audit does not model, so the enforcement state cannot be proven.",
		Remediation: "Remove this form from " + file + ", then re-run 'lo audit'."})
}

// specReadProblem returns the form of the spec file that lo does not stack
// for spec.bootstrap (yqsem.BootstrapProblem), yqsem.FormUnreadable for a
// file that lo cannot read, or "". The render gets the inline values as
// compact JSON, which keeps no anchor and no tag, and lo bootstrap refuses
// such a spec.
func specReadProblem(specFile string) string {
	raw, err := os.ReadFile(specFile)
	if err != nil {
		return yqsem.FormUnreadable
	}
	return yqsem.BootstrapProblem(raw)
}

// entryReadProblem returns the first file of the cilium entry cil that
// the allow-list refuses, and the form that it holds, or "" (bash: the same
// order in audit::check_cilium):
//
//  1. a valueFiles file of the entry (readProblem), also one that does not
//     parse;
//  2. chart.yaml of the entry's folder, when it is there (yqsem.CheckFile).
func entryReadProblem(cil bootstrapEntry) (file, cause string) {
	if file, cause := filesReadProblem(cil.valueFiles); file != "" {
		return file, cause
	}
	chart := cil.dir + "/chart.yaml"
	if _, err := os.Stat(chart); err == nil {
		if p := yqsem.CheckFile(chart); p != "" {
			return chart, p
		}
	}
	return "", ""
}

// filesReadProblem returns the first of files that the allow-list refuses
// (readProblem), and the form that it holds, or "".
func filesReadProblem(files []string) (file, cause string) {
	for _, f := range files {
		if p := readProblem(f); p != "" {
			return f, p
		}
	}
	return "", ""
}

// layerReadProblem returns the first values file of the value stack layers
// that the allow-list refuses (readProblem), and the form that it holds,
// or "" (bash: the same loop in audit::check_cilium). The values:
// map of chart.yaml is not a file: entryReadProblem and addons.ValueStack
// check it.
func layerReadProblem(layers []addons.ValueLayer) (file, cause string) {
	for _, l := range layers {
		if l.File == "" {
			continue
		}
		if p := readProblem(l.File); p != "" {
			return l.File, p
		}
	}
	return "", ""
}

// readProblem returns the form of the values file at path that the
// allow-list of the values that lo stacks refuses, or "" (yqsem.CheckFile;
// bash: addons::_form_problem in audit::_first_read_problem). A file that
// does not parse is refused too: the audit cannot read it as Helm does.
func readProblem(path string) string {
	return yqsem.CheckFile(path)
}

// checkExposed — NodePort Services (reachable on every node), LoadBalancer
// Services, and HTTPRoutes without a default-Deny SecurityPolicy
// (IP-allowlist) carve-out, plus route-level policies that silently CANCEL
// such a carve-out (see secpolScan). Scans the cluster's own targets + any
// `lo build` artifacts. Fail-soft: nothing to scan → unknown.
func (a *Auditor) checkExposed(r *run, domainName, domainDir string) {
	const id = "exposed-endpoints"
	const title = "Publicly-exposed endpoints"

	files := append(targetFiles(domainDir), artifactFiles(domainDir)...)
	if len(files) == 0 {
		r.emit(Finding{ID: id, Title: title, Severity: "medium", Status: "unknown",
			Detail:      "No rendered targets/artifacts found to scan for exposed endpoints.",
			Remediation: "Run 'lo build " + domainName + "' first for full endpoint coverage."})
		return
	}

	nodeport := grepCountFiles(reNodePort, files)
	lb := grepCountFiles(reLoadBalancer, files)
	routes := grepCountFiles(reHTTPRoute, files)
	denyPolicies, openPolicies := secpolScan(files)
	secpolDeny := denyPolicies > 0

	// The deny is only a carve-out if nothing quietly cancels it. A
	// route-level SecurityPolicy without a usable mergeType REPLACES the
	// gateway-wide one for every route it selects. A NodePort found at the
	// same time is reported WITH the override, not swallowed by it (one
	// finding per check id is the report's contract — the renderers and the
	// score walk a flat list, and duplicate ids would double-count a check).
	if denyPolicies > 0 && openPolicies > 0 {
		detail := fmt.Sprintf("%d route-level SecurityPolicy(ies) carry no usable mergeType, so each REPLACES the gateway-wide default-Deny for the routes it selects — the allowlist survives in the manifests and is gone at runtime. Not correlated by gateway: confirm the flagged policies select routes attached to the Gateway that carries the deny.", openPolicies)
		remedy := "Set 'mergeType: StrategicMerge' (or 'JSONMerge') on every route-level SecurityPolicy (needs Envoy Gateway v1.8+) so it merges into the Gateway's policy instead of replacing it. No other value merges — the CRD has no enum, so a typo is accepted and silently replaces."
		if nodeport > 0 {
			detail += fmt.Sprintf(" SEPARATELY, %d manifest(s) declare a NodePort Service, reachable on EVERY node's IP — that one bypasses the gateway and its allowlist outright, so fixing the mergeType does not close it.", nodeport)
			remedy += " Then handle the NodePort Service(s) as their own fix: route through the shared LoadBalancer/gateway, or restrict the node ports at the firewall."
		}
		r.emit(Finding{ID: id, Title: title, Severity: "high", Status: "fail", Detail: detail, Remediation: remedy})
		return
	}

	if nodeport > 0 {
		r.emit(Finding{ID: id, Title: title, Severity: "medium", Status: "fail",
			Detail:      fmt.Sprintf("%d manifest(s) declare a NodePort Service — a node port is reachable on EVERY node's IP, bypassing the gateway.", nodeport),
			Remediation: "Route through the single shared LoadBalancer/gateway instead; drop NodePort or restrict it at the firewall."})
		return
	}
	if routes > 0 && !secpolDeny {
		r.emit(Finding{ID: id, Title: title, Severity: "medium", Status: "warn",
			Detail:      fmt.Sprintf("%d HTTPRoute(s) exposed with no default-Deny SecurityPolicy (IP-allowlist) carve-out.", routes),
			Remediation: "For a pre-prod/locked-down plane attach an Envoy Gateway SecurityPolicy (authorization.defaultAction: Deny + allow CIDRs) to the Gateway."})
		return
	}
	if lb > 0 && secpolDeny {
		r.emit(Finding{ID: id, Title: title, Severity: "low", Status: "pass",
			Detail:      fmt.Sprintf("%d LoadBalancer + a default-Deny SecurityPolicy carve-out — external exposure is IP-allowlisted.", lb),
			Remediation: "No action — keep the allowlist current; widen it only deliberately."})
		return
	}
	if lb > 0 {
		r.emit(Finding{ID: id, Title: title, Severity: "low", Status: "warn",
			Detail:      fmt.Sprintf("%d LoadBalancer Service exposed (expected for the shared gateway); no default-Deny allowlist detected.", lb),
			Remediation: "Fine for a public plane fronted by TLS + per-route auth; add a SecurityPolicy allowlist for a locked-down plane."})
		return
	}
	r.emit(Finding{ID: id, Title: title, Severity: "low", Status: "pass",
		Detail:      "No NodePort/LoadBalancer/HTTPRoute exposure found in the scanned manifests.",
		Remediation: "No action."})
}

// checkK8sVersion — is spec.kubernetes.version still a supported minor? EOL →
// FAIL (prod-intent) / WARN (dev); newer-than-known → WARN (update the list);
// unparseable → unknown. Every verdict here is keyed to ONE spec value, so
// every finding carries its location (file + the version key's line) for the
// SARIF renderer.
func (a *Auditor) checkK8sVersion(r *run, specFile, kind string) {
	const id = "k8s-version-support"
	const title = "Kubernetes version support (EOL)"

	specURI := a.relURI(specFile)
	specLineno := specLine(specFile, "spec", "kubernetes", "version")
	supportedMinors := k8sSupportedMinors(k8sToday())
	supported := strings.Join(supportedMinors, ", ")
	latest := k8sLatestMinor()

	// The version comes from the one reader (lodriver.KubernetesVersion,
	// bash: spec::kubernetes_version), so the audit evaluates the value
	// that `lo provision` and `lo lint` read: merge keys and aliases
	// resolved, the last duplicate key, one document.
	version, err := lodriver.KubernetesVersion(specFile)
	if err != nil {
		r.emit(Finding{ID: id, Title: title, Severity: "medium", Status: "unknown",
			Detail:      err.Error(),
			Remediation: "Set spec.kubernetes.version to a supported release, e.g. v" + latest + ".x.",
			File:        specURI, Line: specLineno})
		return
	}

	// A Lo cluster without a version uses the default node image of the
	// installed kind: there is no version to parse, and nothing is wrong.
	if kind == "lo" && version == "" {
		r.emit(Finding{ID: id, Title: title, Severity: "low", Status: "pass",
			Detail:      "spec.kubernetes.version is not set. The Lo cluster uses the default node image of the installed kind release.",
			Remediation: "No action. To pin the Kubernetes version, set spec.kubernetes.version to a kindest/node image tag of a supported minor, for example v" + latest + ".x.",
			File:        specURI, Line: specLineno})
		return
	}

	raw := version
	if i := strings.Index(raw, "@"); i >= 0 {
		raw = raw[:i]
	}
	raw = strings.TrimPrefix(raw, "v")
	m := minorRe.FindStringSubmatch(raw)
	if m == nil {
		display := raw
		if display == "" {
			display = "<empty>"
		}
		r.emit(Finding{ID: id, Title: title, Severity: "medium", Status: "unknown",
			Detail:      "Could not parse spec.kubernetes.version ('" + display + "').",
			Remediation: "Set spec.kubernetes.version to a supported release, e.g. v" + latest + ".x.",
			File:        specURI, Line: specLineno})
		return
	}
	minor := m[1] + "." + m[2]
	rank := minorRank(minor)

	if slices.Contains(supportedMinors, minor) {
		r.emit(Finding{ID: id, Title: title, Severity: "high", Status: "pass",
			Detail:      "Kubernetes " + minor + " is within the supported window (" + supported + ").",
			Remediation: "Keep upgrading within the window; plan the next minor before this one reaches EOL.",
			File:        specURI, Line: specLineno})
		return
	}
	if rank > minorRank(latest) {
		r.emit(Finding{ID: id, Title: title, Severity: "low", Status: "warn",
			Detail:      "Kubernetes " + minor + " is newer than the newest minor this audit knows (" + latest + ") — the support list may be stale.",
			Remediation: "Add the minor and its EOL date to the support table (k8sMinorEOL in internal/audit/audit.go and _AUDIT_K8S_MINOR_EOL in .lok8s/libs/audit; see https://kubernetes.io/releases/).",
			File:        specURI, Line: specLineno})
		return
	}
	// Every row of the table is past its EOL: the table itself is out of
	// date, and no minor can be called supported.
	if len(supportedMinors) == 0 {
		r.emit(Finding{ID: id, Title: title, Severity: "low", Status: "warn",
			Detail:      "Kubernetes " + minor + ": every minor this audit knows is past its EOL date. The support table is out of date.",
			Remediation: "Add the newer minors and their EOL dates to the support table (k8sMinorEOL in internal/audit/audit.go and _AUDIT_K8S_MINOR_EOL in .lok8s/libs/audit; see https://kubernetes.io/releases/).",
			File:        specURI, Line: specLineno})
		return
	}
	oldest := supportedMinors[0]
	severity, status := "high", "fail"
	if !prodIntent(kind) {
		severity, status = "medium", "warn"
	}
	r.emit(Finding{ID: id, Title: title, Severity: severity, Status: status,
		Detail:      "Kubernetes " + minor + " is End-of-Life (oldest supported minor: " + oldest + ") — no upstream security patches.",
		Remediation: "Upgrade to a supported minor (" + supported + "); for KubeOne bump spec.kubernetes.version and run 'lo provision'.",
		File:        specURI, Line: specLineno})
}

// minorRank orders "maj.min" numerically (bash: audit::_minor_rank).
func minorRank(v string) int {
	m := minorRe.FindStringSubmatch(v)
	if m == nil {
		return 0
	}
	major, minor := atoi(m[1]), atoi(m[2])
	return major*1000 + minor
}

func atoi(s string) int {
	n := 0
	for _, c := range s {
		n = n*10 + int(c-'0')
	}
	return n
}

// checkPrivileged — privileged securityContext, hostNetwork, or hostPath in
// the cluster's OWN targets. Scoped to targets/ (not the vetted framework
// addons, which legitimately need host access) to avoid noise. WARN, since
// some per-cluster glue genuinely needs it — the point is to make it visible.
func (a *Auditor) checkPrivileged(r *run, domainDir string) {
	const id = "privileged-workloads"
	const title = "Privileged / host-level workloads"

	files := targetFiles(domainDir)
	if len(files) == 0 {
		r.emit(Finding{ID: id, Title: title, Severity: "medium", Status: "pass",
			Detail:      "No per-cluster target manifests to scan (framework addons are vetted separately).",
			Remediation: "No action."})
		return
	}
	priv := grepCountFiles(rePrivileged, files)
	hostNet := grepCountFiles(reHostNetwork, files)
	hostPath := grepCountFiles(reHostPath, files)
	if priv+hostNet+hostPath == 0 {
		r.emit(Finding{ID: id, Title: title, Severity: "medium", Status: "pass",
			Detail:      "No privileged / hostNetwork / hostPath usage in per-cluster targets.",
			Remediation: "No action."})
		return
	}
	r.emit(Finding{ID: id, Title: title, Severity: "medium", Status: "warn",
		Detail:      fmt.Sprintf("Per-cluster targets use elevated access: privileged=%d, hostNetwork=%d, hostPath=%d manifest(s).", priv, hostNet, hostPath),
		Remediation: "Confirm each is required; drop privileged/hostNetwork/hostPath where possible and prefer a least-privilege securityContext."})
}

// checkPlaintext — a non-HTTPS OIDC issuer is a FAIL (the apiserver would
// trust tokens over cleartext); http:// endpoints referenced in per-cluster
// targets are a WARN. Best-effort scan (excludes localhost / schema URLs /
// in-cluster .svc).
func (a *Auditor) checkPlaintext(r *run, domainDir, specFile string) {
	const id = "plaintext-endpoints"
	const title = "Plaintext (non-HTTPS) endpoints"

	issuer := altNode(lookupFile(specFile, "spec", "oidc", "issuer"), "")
	if issuer != "" && !strings.HasPrefix(issuer, "https://") {
		// This verdict is keyed to one spec value → carry its location for SARIF.
		r.emit(Finding{ID: id, Title: title, Severity: "high", Status: "fail",
			Detail:      "spec.oidc.issuer is not HTTPS ('" + issuer + "') — the apiserver would trust an OIDC token issuer over plaintext.",
			Remediation: "Use an https:// URL for spec.oidc.issuer.",
			File:        a.relURI(specFile), Line: specLine(specFile, "spec", "oidc", "issuer")})
		return
	}

	if hits := plaintextHits(targetFiles(domainDir)); hits > 0 {
		r.emit(Finding{ID: id, Title: title, Severity: "medium", Status: "warn",
			Detail:      fmt.Sprintf("%d plaintext http:// endpoint(s) referenced in per-cluster targets.", hits),
			Remediation: "Prefer https:// for every external endpoint; terminate TLS at the shared Envoy gateway."})
		return
	}
	r.emit(Finding{ID: id, Title: title, Severity: "high", Status: "pass",
		Detail:      "No plaintext OIDC issuer or http:// endpoints found.",
		Remediation: "Keep all external endpoints on HTTPS."})
}
