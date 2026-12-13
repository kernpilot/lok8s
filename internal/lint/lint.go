// Package lint is the Go port of .lok8s/libs/lint — structure and spec
// validation. Validates domain specs, spec.bootstrap entries (driver addons
// exist), kustomization references, label conventions, and secrets
// encryption status. Every message is byte-identical to the bash
// implementation.
package lint

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"os"
	"regexp"
	"strconv"
	"strings"

	"github.com/kernpilot/lok8s/internal/config"
	"github.com/kernpilot/lok8s/internal/domain"
	lodriver "github.com/kernpilot/lok8s/internal/driver/lo"
	"github.com/kernpilot/lok8s/internal/fsutil"
	"github.com/kernpilot/lok8s/internal/secrets"
	"github.com/kernpilot/lok8s/internal/ui"
	"github.com/kernpilot/lok8s/internal/yqsem"
	"gopkg.in/yaml.v3"
)

// ErrHandled marks an error whose message was already printed in the bash
// implementation's own format ([error] … on stderr).
var ErrHandled = ui.ErrHandled // one sentinel for every package; see internal/ui

// Linter runs the lint checks against a resolved project layout.
type Linter struct {
	Paths  *config.Paths
	Out    io.Writer
	ErrOut io.Writer
	// Implementation validates the spec.implementation block of the
	// project file (Go-only; the cli supplies it, nil skips the check).
	// The warnings (unknown keys) print as such; a non-nil error is one
	// repo-global finding.
	Implementation func() (warnings []string, err error)
	// Notes prints the `[note]` advisory for spec keys equal to their
	// documented default (Go-only, `lo lint --notes`; see defaults.go).
	// Off by default: the bash lint has no such line, and the parity
	// harnesses diff every lint case byte for byte.
	Notes bool
}

// Run is main::lint: per-domain checks for the given domain (all domains when
// empty — unreachable through the CLI, where the resolver always yields one),
// then the repo-global checks.
func (l *Linter) Run(domain string) error {
	var domains []string
	if domain != "" {
		domains = []string{domain}
	} else {
		domains = l.listDomains()
	}

	errorCount := 0
	for _, d := range domains {
		if !l.all(d) {
			errorCount++
		}
	}

	// Repo-global checks (not per-domain): the services.yaml catalog + every
	// per-service lok8s.yaml, the one-cluster-per-apex topology, plus
	// Tiltfile/label drift. These run once regardless of how many domains
	// exist.
	if !l.services() {
		errorCount++
	}
	if !l.apex() {
		errorCount++
	}
	if !l.implementation() {
		errorCount++
	}
	l.drift() // warnings only — never bumps the error count

	if errorCount != 0 {
		ui.ErrorTo(l.ErrOut, "%d validation error(s)", errorCount)
		return ErrHandled
	}
	return nil
}

// implementation reports the spec.implementation finding (Go-only, see
// Linter.Implementation). Returns false on an error.
func (l *Linter) implementation() bool {
	if l.Implementation == nil {
		return true
	}
	warnings, err := l.Implementation()
	for _, w := range warnings {
		ui.WarnTo(l.ErrOut, "%s", w)
	}
	if err != nil {
		ui.ErrorTo(l.ErrOut, "%v", err)
		return false
	}
	return true
}

// listDomains lists all domain names from clusters/, excluding hidden dirs
// (bash: _list_domains in the entrypoint).
func (l *Linter) listDomains() []string {
	return sortedDirNames(l.Paths.Clusters)
}

// all runs every lint check on a single domain (bash: lint::all). Returns
// false when the domain has validation errors.
func (l *Linter) all(domain string) bool {
	domainDir := l.Paths.Clusters + "/" + domain

	fmt.Fprintf(l.Out, "Validating: %s\n", domain)

	// Check spec file exists
	clusterSpec := domainDir + "/cluster.lok8s.yaml"
	deploySpec := domainDir + "/deploy.lok8s.yaml"
	if !fsutil.IsRegular(clusterSpec) && !fsutil.IsRegular(deploySpec) {
		ui.ErrorTo(l.ErrOut, "  Missing cluster.lok8s.yaml or deploy.lok8s.yaml")
		return false
	}

	specFile := SpecFile(domainDir)

	// The document layout comes first (bash: the same check in lint::all):
	// a spec file with more than one YAML document reads as two different
	// specs in the two implementations, so no other check runs on it.
	if problem, ok := specLayout(specFile); !ok {
		ui.ErrorTo(l.ErrOut, "  %s %s", specFile, problem)
		ui.ErrorTo(l.ErrOut, "1 validation error(s)")
		return false
	}

	errs := l.kindMalformed(domainDir, specFile)
	errs += l.schema(domainDir, specFile)
	errs += l.kubernetesVersion(domainDir, specFile)
	errs += l.dnsSearch(specFile)
	l.notes(specFile)
	errs += l.clusterref(domainDir, specFile)
	errs += l.bootstrap(domainDir, specFile, domain)
	errs += l.kustomization(domainDir)
	// Advisory by design, and deliberately not added to `errs`: labels
	// reports a missing convention label, and secrets is documented
	// warnings-only at its own definition — as is drift at the repo-wide
	// aggregator. Their findings print; they do not decide the verdict.
	l.labels(domainDir)
	l.secrets(domainDir, domain)

	// The verdict is printed AFTER it is computed: an unconditional "  OK"
	// above this check once printed "  OK" followed by "N validation
	// error(s)" — the exit code was right, but the per-domain line an
	// operator scans was not.
	if errs != 0 {
		ui.ErrorTo(l.ErrOut, "%d validation error(s)", errs)
		return false
	}

	fmt.Fprintln(l.Out, "  OK")
	return true
}

// SpecFile is the file the linter validates for a domain directory:
// cluster.lok8s.yaml when it is a regular file, else deploy.lok8s.yaml.
// The finding formats charge a finding without a path to this file.
func SpecFile(domainDir string) string {
	if cluster := domainDir + "/cluster.lok8s.yaml"; fsutil.IsRegular(cluster) {
		return cluster
	}
	return domainDir + "/deploy.lok8s.yaml"
}

// kindRules are the fields that the rules of a driver check. They do not run
// for a spec whose kind is not a bare driver name.
const kindRules = "spec.kubernetes.version, spec.network.dnsSearch and spec.bootstrap"

// kindAdvice is the next step for a kind that is not a bare driver name. It
// fits each form that domain.SpecDriver refuses: a second kind key, an alias
// as the key, a value that is not a driver name (a list, a map, a bool, a
// number, a text such as Lo-x), a tag on the value (also a custom tag), a
// merge key (<<) and a key that is an alias (*name) in the top mapping.
const kindAdvice = "Write kind once, not as an alias, and give it a driver name with no tag, for example kind: Lo. If the top mapping has a merge key (<<) or a key that is an alias (*name), remove it. Then run lo lint again."

// kindMalformed reports a kind that is not a bare driver name
// (domain.ErrMalformedDriver) as one error, and names the fields that the
// rules of the driver do not check then (bash: the same line in lint::all).
// lo provision and lo bootstrap refuse such a spec. It checks a cluster
// spec only, as bootstrap does: the kind of a deploy spec selects no
// driver. No kind is not this error: schema reports a missing kind. Returns
// the number of errors.
func (l *Linter) kindMalformed(domainDir, specFile string) int {
	if !fsutil.IsRegular(domainDir + "/cluster.lok8s.yaml") {
		return 0
	}
	if _, err := domain.SpecDriver(specFile, ""); !errors.Is(err, domain.ErrMalformedDriver) {
		return 0
	}
	ui.ErrorTo(l.ErrOut, "  the kind of %s is not a bare driver name, so lo lint does not check %s. %s", specFile, kindRules, kindAdvice)
	return 1
}

// The problem lines of mergeProblem.
const (
	mergeCycleText = "the merge keys (<<) in %s form a cycle, so lo lint does not check %s. Remove the cycle."
	mergeReadsText = "the merge keys (<<) in %s need more than %d map reads, so lo lint does not check %s. Merge fewer maps."
	mergeShapeText = "%s in %s is %s, not a map, so lo lint does not check %s. Write %s as a YAML map."
)

// mergeProblem is the check before the merged reads of a rule (schema,
// clusterref). The version reader makes the same check for each mapping on
// its path (lodriver.KubernetesVersion). Each hop is a path from root,
// parents first: the reads of the rule go through the mappings at these
// paths. For each hop that is a mapping, mergeProblem counts the mapping
// reads that its merge keys cost (yqsem.MergeReads). A merge cycle, or
// more than lodriver.MaxMergeReads mapping reads, is the problem line,
// which names the fields that the rule does not check. A hop that is a
// list or a scalar (not null, an alias as the node that it names) is the
// problem line too, before its merge keys: the rule cannot read a field
// there, and yq cannot index a list. A null or missing hop costs no read
// (yqsem.MergeReads), and a hop under it reads nil (mergedOrNil). Bash
// twin: lint::_merge_guard. Returns "" when the reads can go on.
func mergeProblem(root *yaml.Node, specFile, fields string, hops ...[]string) string {
	for _, hop := range hops {
		n := mergedOrNil(root, hop...)
		if shape := hopShape(n); shape != "" {
			name := strings.Join(hop, ".")
			if name == "" {
				name = "the document"
			}
			return fmt.Sprintf(mergeShapeText, name, specFile, shape, fields, name)
		}
		reads, err := yqsem.MergeReads(n, lodriver.MaxMergeReads)
		if err != nil {
			return fmt.Sprintf(mergeCycleText, specFile, fields)
		}
		if reads > lodriver.MaxMergeReads {
			return fmt.Sprintf(mergeReadsText, specFile, lodriver.MaxMergeReads, fields)
		}
	}
	return ""
}

// hopShape is "a list" or "a scalar" for a node of mergeProblem that is a
// list or a scalar that is not null, an alias as the node that it names,
// or "" (a mapping, a null, a missing node). Bash: the case of
// lint::_merge_guard.
func hopShape(n *yaml.Node) string {
	n = yqsem.Deref(n)
	switch {
	case n == nil:
		return ""
	case n.Kind == yaml.SequenceNode:
		return "a list"
	case n.Kind == yaml.ScalarNode && n.ShortTag() != "!!null":
		return "a scalar"
	}
	return ""
}

// schema validates required fields: kind, apiVersion, metadata.name,
// spec.kind (cluster). Bash: lint::schema. Each read follows merge keys as
// yq --yaml-fix-merge-anchor-to-spec does (LookupMerged): a field that only
// a merge key holds is there, and an own key wins over a merge key. First,
// mergeProblem checks the merge keys of the mappings that the reads go
// through: a cycle, or too many mapping reads, is one error, and no field
// is checked. Returns the number of errors.
func (l *Linter) schema(domainDir, specFile string) int {
	root := firstDoc(specFile)
	errs := 0

	cluster := fsutil.IsRegular(domainDir + "/cluster.lok8s.yaml")
	fields := "kind, apiVersion and metadata.name"
	hops := [][]string{{}, {"metadata"}}
	if cluster {
		fields = "kind, apiVersion, metadata.name and spec.kind"
		hops = append(hops, []string{"spec"})
	}
	if problem := mergeProblem(root, specFile, fields, hops...); problem != "" {
		ui.ErrorTo(l.ErrOut, "  %s", problem)
		return 1
	}

	if valueOr(mergedOrNil(root, "kind"), "") == "" {
		ui.ErrorTo(l.ErrOut, "  Missing required field: kind")
		errs++
	}
	if valueOr(mergedOrNil(root, "apiVersion"), "") == "" {
		ui.ErrorTo(l.ErrOut, "  Missing required field: apiVersion")
		errs++
	}
	if valueOr(mergedOrNil(root, "metadata", "name"), "") == "" {
		ui.ErrorTo(l.ErrOut, "  Missing required field: metadata.name")
		errs++
	}

	if cluster {
		// `.spec.kind // .kind // ""`.
		specRuntime := valueOr(mergedOrNil(root, "spec", "kind"), "")
		if specRuntime == "" {
			specRuntime = valueOr(mergedOrNil(root, "kind"), "")
		}
		if specRuntime == "" || specRuntime == "null" {
			ui.WarnTo(l.ErrOut, "  Missing spec.kind (cluster runtime type)")
		}
	}
	return errs
}

// kubernetesVersion validates spec.kubernetes.version of a Lo cluster spec
// through the reader the driver uses (lodriver.NodeVersion), so `lo lint`
// reports the value that `lo provision` refuses. An unset version is valid:
// kind then uses its default node image. Bash: lint::kubernetes_version.
// Returns the number of errors.
func (l *Linter) kubernetesVersion(domainDir, specFile string) int {
	if !fsutil.IsRegular(domainDir + "/cluster.lok8s.yaml") {
		return 0
	}
	if kind, err := domain.SpecDriver(specFile, ""); err != nil || kind != lodriver.Name {
		return 0
	}
	if _, err := lodriver.NodeVersion(specFile); err != nil {
		ui.ErrorTo(l.ErrOut, "  %v", err)
		return 1
	}
	return 0
}

// clusterref validates spec.clusterRef for deploy domains (bash:
// lint::clusterref). The reads follow merge keys as schema does, after the
// same check of the merge keys on their path (mergeProblem). Returns the
// number of errors.
func (l *Linter) clusterref(domainDir, specFile string) int {
	if !fsutil.IsRegular(domainDir + "/deploy.lok8s.yaml") {
		return 0
	}
	root := firstDoc(specFile)
	errs := 0

	if problem := mergeProblem(root, specFile, "spec.clusterRef", []string{}, []string{"spec"}, []string{"spec", "clusterRef"}); problem != "" {
		ui.ErrorTo(l.ErrOut, "  %s", problem)
		return 1
	}
	clusterRef := valueOr(mergedOrNil(root, "spec", "clusterRef"), "")
	if clusterRef == "" || clusterRef == "null" {
		ui.ErrorTo(l.ErrOut, "  Missing required field: spec.clusterRef")
		errs++
		return errs
	}
	// Validate clusterRef.domain points to a valid cluster domain
	refDomain := valueOr(mergedOrNil(root, "spec", "clusterRef", "domain"), "")
	if refDomain != "" {
		if !fsutil.DirExists(l.Paths.Clusters + "/" + refDomain) {
			ui.ErrorTo(l.ErrOut, "  clusterRef.domain '%s' not found in .lok8s/", refDomain)
			errs++
		} else if !fsutil.IsRegular(l.Paths.Clusters + "/" + refDomain + "/cluster.lok8s.yaml") {
			ui.ErrorTo(l.ErrOut, "  clusterRef.domain '%s' has no cluster.lok8s.yaml", refDomain)
			errs++
		}
	}
	return errs
}

// kustomization validates kustomization.yaml exists in targets and its
// resource references resolve (bash: lint::kustomization). Returns the
// number of errors.
func (l *Linter) kustomization(domainDir string) int {
	errs := 0
	targetsDir := domainDir + "/targets"
	if !fsutil.DirExists(targetsDir) {
		return 0
	}
	for _, tname := range sortedDirNames(targetsDir) {
		tdir := targetsDir + "/" + tname + "/"
		kustfile := tdir + "kustomization.yaml"
		if !fsutil.IsRegular(kustfile) {
			ui.WarnTo(l.ErrOut, "  Target %s/ missing kustomization.yaml", tname)
			continue
		}
		for _, item := range yqsem.SeqItems(yqsem.Lookup(firstDoc(kustfile), "resources")) {
			// yq -r renders a null element as the literal "null" (which then
			// fails the existence check, like bash); a map/seq element would
			// render as multi-line YAML — not a path, skipped here.
			res := scalarText(item)
			if res == "" {
				continue
			}
			// Remote references (URLs, repo refs) are not checked locally
			if strings.Contains(res, "://") {
				continue
			}
			// Resources may be files or directories (bases)
			if !fsutil.Exists(tdir + res) {
				ui.ErrorTo(l.ErrOut, "  Target %s/: kustomization.yaml references missing path: %s", tname, res)
				errs++
			}
		}
	}
	return errs
}

var lok8sLabelRe = regexp.MustCompile(`^lok8s\.dev/`)

// labels warns about manifests missing lok8s.dev/* labels (bash:
// lint::labels; warnings only).
func (l *Linter) labels(domainDir string) {
	targetsDir := domainDir + "/targets"
	if !fsutil.DirExists(targetsDir) {
		return
	}
	for _, tname := range sortedDirNames(targetsDir) {
		tdir := targetsDir + "/" + tname + "/"
		for _, mbase := range sortedFileNames(targetsDir+"/"+tname, ".yaml") {
			if mbase == "kustomization.yaml" {
				continue
			}
			if labelsQuery(tdir+mbase) == "0" {
				ui.WarnTo(l.ErrOut, "  %s/%s: missing lok8s.dev/* label", tname, mbase)
			}
		}
	}
}

// labelsQuery replays the bash label probe byte for byte:
//
//	yq -r '.metadata.labels | keys | map(select(test("^lok8s\\.dev/"))) | length' 2>/dev/null || echo "0"
//
// yq emits one count PER DOCUMENT and aborts at the first document whose
// .metadata.labels is not a map (the `|| echo "0"` then appends a lone "0").
// The bash test fires only when the whole capture equals exactly "0" — so a
// multi-document manifest whose FIRST document carries the label never warns,
// while an unparseable file always does. Faithfully quirky.
func labelsQuery(path string) string {
	raw, err := os.ReadFile(path)
	if err != nil {
		return "0"
	}
	docs := parseDocs(raw)
	if docs == nil {
		return "0" // parse error → yq rc≠0, no output → echo "0"
	}
	var outputs []string
	for _, doc := range docs {
		labels := yqsem.Lookup(doc, "metadata", "labels")
		if keys, ok := yqsem.MapKeys(labels); ok {
			count := 0
			for _, k := range keys {
				if lok8sLabelRe.MatchString(k) {
					count++
				}
			}
			outputs = append(outputs, strconv.Itoa(count))
			continue
		}
		// `keys` on a non-map errors: yq stops, echo appends "0".
		outputs = append(outputs, "0")
		break
	}
	return strings.Join(outputs, "\n")
}

var secretDataRe = regexp.MustCompile(`(?m)^(data|stringData):`)

// secrets warns about unencrypted secret files in the secrets/ directory and
// in the secrets store (bash: lint::secrets; warnings only — the underlying
// checks' non-zero returns are deliberately swallowed, exactly like the
// `|| true` the bash pipes need under `set -euo pipefail`).
func (l *Linter) secrets(domainDir, domain string) {
	// Legacy per-domain secrets/ directory (YAML Secret manifests)
	secretsDir := domainDir + "/secrets"
	if fsutil.DirExists(secretsDir) {
		for _, sbase := range sortedFileNames(secretsDir, "") {
			if strings.HasSuffix(sbase, ".enc") || strings.HasSuffix(sbase, ".age") {
				continue
			}
			raw, err := os.ReadFile(secretsDir + "/" + sbase)
			if err == nil && secretDataRe.Match(raw) {
				ui.WarnTo(l.ErrOut, "  secrets/%s: appears unencrypted (contains data/stringData)", sbase)
			}
		}
	}

	// Secret cache ($PATH_SECRETS) — check for missing .enc counterparts.
	// The bash pipes check_unencrypted's stderr through `warn "  <line>"`, so
	// each captured line (already carrying its own colored [warn] prefix)
	// gains a second one. Preserved: the nested prefix IS the bash output.
	// A domain without its own store in a project that keeps one per domain
	// stops check_unencrypted at its secrets::path (set -e): the refusal
	// lines (on its stderr, piped through) are all the check prints.
	var buf bytes.Buffer
	ctx := &secrets.Context{Paths: l.Paths, Domain: domain, ErrOut: &buf}
	if dir, err := ctx.ResolveStore(); err == nil {
		secrets.CheckUnencrypted(dir, &buf)
	}
	for _, line := range bufLines(&buf) {
		ui.WarnTo(l.ErrOut, "  %s", line)
	}

	// Deprecated flat-store shadows: a per-domain secret ALSO present in the
	// flat .secrets/ store. The two diverge silently and different tools read
	// different stores, which can re-key a live cluster from the wrong one.
	// (check_flat_shadows echoes to stdout — no 2>&1 — so the single warn
	// below is the only prefix.)
	flat := l.Paths.SecretsEnv
	if flat == "" {
		flat = l.Paths.Base + "/.secrets"
	}
	buf.Reset()
	secrets.CheckFlatShadows(flat, domainDir, &buf)
	for _, line := range bufLines(&buf) {
		ui.WarnTo(l.ErrOut, "  %s", line)
	}
}

// apex is the repo-global topology check: a cluster.lok8s.yaml must NOT be a
// subdomain of another cluster.lok8s.yaml. ONE cluster per plane/apex —
// subdomains (app., api., auth., kkp. …) are routing + targets INSIDE the
// apex cluster, not their own cluster specs. Catches the recurring mistake of
// inventing clusters/<sub>.<apex>/cluster.lok8s.yaml (see docs/guide/concepts:
// "One cluster per plane — NOT per subdomain"). deploy.lok8s.yaml domains are
// exempt (they are deploy targets with a clusterRef, not clusters). Returns
// false on any violation.
func (l *Linter) apex() bool {
	var domains []string
	for _, d := range sortedDirNames(l.Paths.Clusters) {
		if fsutil.IsRegular(l.Paths.Clusters + "/" + d + "/cluster.lok8s.yaml") {
			domains = append(domains, d)
		}
	}

	ok := true
	for _, a := range domains {
		for _, b := range domains {
			if a == b {
				continue
			}
			// a is a strict subdomain of b (a ends with ".b")
			if strings.HasSuffix(a, "."+b) {
				ui.ErrorTo(l.ErrOut, "  cluster '%s' is a subdomain of cluster '%s' — one cluster per plane: express '%s' as a target/HTTPRoute inside clusters/%s/, not a separate cluster.lok8s.yaml (docs/guide/concepts: 'One cluster per plane')", a, b, a, b)
				ok = false
			}
		}
	}
	return ok
}

// bufLines splits a captured stream into its complete lines.
func bufLines(buf *bytes.Buffer) []string {
	s := strings.TrimRight(buf.String(), "\n")
	if s == "" {
		return nil
	}
	return strings.Split(s, "\n")
}

// specLayout is domain.SpecLayout (the per-domain run's `domain` parameter
// hides the package name there).
func specLayout(specFile string) (problem string, ok bool) {
	return domain.SpecLayout(specFile)
}
