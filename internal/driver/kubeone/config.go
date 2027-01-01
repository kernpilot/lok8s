package kubeone

import (
	"bytes"
	"context"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"

	"gopkg.in/yaml.v3"

	"github.com/kernpilot/lok8s/internal/assets"
	"github.com/kernpilot/lok8s/internal/build"
	"github.com/kernpilot/lok8s/internal/fsutil"
	"github.com/kernpilot/lok8s/internal/oidc"
	"github.com/kernpilot/lok8s/internal/ui"
	"github.com/kernpilot/lok8s/internal/yqsem"
	"github.com/kernpilot/lok8s/kustomize/pkg/storeguard"
)

// coreTemplateVars is the whitelisted variable set of the core-template
// render (bash: the template::envsubst positional whitelist — restricting
// substitution keeps arbitrary `$…` in the template untouched).
var coreTemplateVars = []string{
	"CLUSTER_NAME", "K8S_VERSION", "CLOUD_PROVIDER",
	"POD_SUBNET", "SERVICE_SUBNET", "CNI_PLUGIN", "KUBE_PROXY_SKIP",
}

var (
	poolNameRe   = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9-]*$`)
	numericRe    = regexp.MustCompile(`^[0-9]+$`)
	safeTokenRe  = regexp.MustCompile(`^[a-zA-Z0-9._-]+$`)
	regHostRe    = regexp.MustCompile(`^[a-zA-Z0-9._:-]+$`)
	secretNameRe = regexp.MustCompile(`^[a-zA-Z0-9._-]+$`)
)

// GenerateConfig ports kubeone::generate_config: render kubeone.yaml from
// the core template + cluster spec, append a dynamicWorkers block for each
// pool in spec.workers, then merge spec.oidc (features.openidConnect),
// spec.auditLog (features.staticAuditLog),
// spec.controlPlane.apiServer.flags (controlPlaneComponents.apiServer.flags)
// and spec.registries (containerd registry auth) into the manifest. Writes
// <outputDir>/kubeone.yaml.
func (d *Driver) GenerateConfig(ctx context.Context, clusterYAML, provider, outputDir string) error {
	return d.generateConfig(ctx, clusterYAML, provider, outputDir, "kubeone.yaml")
}

// generateConfig is GenerateConfig with the name of the manifest in
// outputDir (bash: the fourth argument of kubeone::generate_config):
// Provision writes kubeone.staging.yaml (buildManifest).
func (d *Driver) generateConfig(ctx context.Context, clusterYAML, provider, outputDir, name string) error {
	stderr := d.stderr()
	// The project's copy wins; else the embedded template (ejected on first
	// use into .lok8s/drivers/kubeone/cluster/).
	coreTmpl, _, err := assets.Resolve(d.deps.Paths, "drivers/kubeone/cluster/core/kubeone.yaml")
	if err != nil {
		return err
	}
	if !fsutil.FileExists(coreTmpl) {
		ui.ErrorTo(stderr, "KubeOne core template not found: %s", coreTmpl)
		return ui.Handled(fmt.Errorf("kubeone: core template not found: %s", coreTmpl))
	}
	if err := os.MkdirAll(outputDir, 0o755); err != nil {
		return err
	}

	// Ensure the template variables are exported. Guarded: extract_vars can
	// fail (e.g. an invalid spec.network.kubeProxy) and must propagate
	// cleanly instead of rendering with stale env (issue #91's family).
	if err := d.ExtractVars(ctx, clusterYAML); err != nil {
		return err
	}
	spec, err := loadClusterSpec(clusterYAML)
	if err != nil {
		return err
	}
	// The provider of the manifest: the cloudProvider key of the core
	// template (CLOUD_PROVIDER). Only the manifest reads it, so ExtractVars
	// and with it Export do not read it. A spec with no provider stops here,
	// before the render (bash: kubeone::generate_config).
	cloudProvider, err := detectProvider(spec, clusterYAML, stderr)
	if err != nil {
		return err
	}
	os.Setenv("CLOUD_PROVIDER", cloudProvider)

	raw, err := os.ReadFile(coreTmpl)
	if err != nil {
		return err
	}
	rendered := build.Envsubst(raw, coreTemplateVars)
	if len(bytes.TrimSpace(rendered)) == 0 {
		ui.ErrorTo(stderr, "the KubeOne manifest rendered EMPTY from %s — refusing to continue", coreTmpl)
		return ui.Handled(fmt.Errorf("kubeone: manifest rendered empty from %s", coreTmpl))
	}
	var out strings.Builder
	out.WriteString(strings.TrimRight(string(rendered), "\n"))

	pools, err := workerPools(&spec.Spec.Workers)
	if err != nil {
		ui.ErrorTo(stderr, "cannot read the worker pools (spec.workers) of %s", clusterYAML)
		return ui.Handled(fmt.Errorf("kubeone: spec.workers: %w", err))
	}
	if len(pools) > 0 {
		out.WriteString("\n\ndynamicWorkers:")
		for _, pool := range pools {
			// The ONE pool-name rule (utils/spec.sh): the name lands in
			// rendered YAML, so it is constrained to what a Kubernetes
			// object name can hold anyway.
			if !poolNameRe.MatchString(pool.name) {
				ui.ErrorTo(stderr, "Invalid worker pool name: %s (must be alphanumeric with hyphens)", pool.name)
				return ui.Handled(fmt.Errorf("kubeone: invalid pool name %q", pool.name))
			}
			replicas := pool.field("replicas", "1")
			poolType := pool.field("type", "")
			// Spec-controlled values are interpolated into YAML — validate
			// before use so newlines/quotes/colons can't inject fields.
			if !numericRe.MatchString(replicas) {
				ui.ErrorTo(stderr, "Invalid replicas for pool %s: %s (must be numeric)", pool.name, replicas)
				return ui.Handled(fmt.Errorf("kubeone: invalid replicas for pool %s", pool.name))
			}
			if !safeTokenRe.MatchString(poolType) {
				ui.ErrorTo(stderr, "Invalid server/instance type for pool %s: %s", pool.name, poolType)
				return ui.Handled(fmt.Errorf("kubeone: invalid type for pool %s", pool.name))
			}

			out.WriteString("\n- name: " + pool.name)
			out.WriteString("\n  replicas: " + replicas)
			out.WriteString("\n  providerSpec:")
			out.WriteString("\n    cloudProviderSpec:")

			switch provider {
			case "hetzner":
				datacenter := yqsem.Or(&spec.Spec.Datacenter, "fsn1")
				image := pool.field("image", "ubuntu-22.04")
				if !safeTokenRe.MatchString(datacenter) {
					ui.ErrorTo(stderr, "Invalid datacenter: %s", datacenter)
					return ui.Handled(fmt.Errorf("kubeone: invalid datacenter %q", datacenter))
				}
				if !safeTokenRe.MatchString(image) {
					ui.ErrorTo(stderr, "Invalid image for pool %s: %s", pool.name, image)
					return ui.Handled(fmt.Errorf("kubeone: invalid image for pool %s", pool.name))
				}
				out.WriteString("\n      serverType: \"" + poolType + "\"")
				out.WriteString("\n      location: \"" + datacenter + "\"")
				out.WriteString("\n      image: \"" + image + "\"")
				out.WriteString("\n      networks:")
				out.WriteString("\n        - \"" + os.Getenv("CLUSTER_NAME") + "\"")
			case "aws":
				region := awsRegion(&spec.Spec.AWS)
				ami := pool.field("ami", "")
				if !safeTokenRe.MatchString(region) {
					ui.ErrorTo(stderr, "Invalid region: %s", region)
					return ui.Handled(fmt.Errorf("kubeone: invalid region %q", region))
				}
				if ami != "" && !safeTokenRe.MatchString(ami) {
					ui.ErrorTo(stderr, "Invalid ami for pool %s: %s", pool.name, ami)
					return ui.Handled(fmt.Errorf("kubeone: invalid ami for pool %s", pool.name))
				}
				out.WriteString("\n      instanceType: \"" + poolType + "\"")
				out.WriteString("\n      region: \"" + region + "\"")
				if ami != "" {
					out.WriteString("\n      ami: \"" + ami + "\"")
				}
			default:
				ui.ErrorTo(stderr, "Unsupported provider for dynamic workers: %s", provider)
				return ui.Handled(fmt.Errorf("kubeone: unsupported provider %q for dynamic workers", provider))
			}
		}
	}

	// The render and the merges below write a temp file beside the
	// manifest. It replaces kubeone.yaml only when every merge succeeded,
	// so a refused merge never leaves a half-written manifest (an older,
	// complete one stays). The temp file is 0600, like the bash mktemp:
	// the registry merge can write credentials into it.
	manifest := filepath.Join(outputDir, name)
	diskHint := "Check the free disk space and the permissions of the directory, then run lo provision again."
	tmp, err := os.CreateTemp(outputDir, ".kubeone.yaml.")
	if err != nil {
		ui.ErrorTo(stderr, "cannot create a temp file in %s. %s", outputDir, diskHint)
		return ui.Handled(fmt.Errorf("kubeone: temp manifest: %w", err))
	}
	// Removed on every return but the success one (work is cleared after
	// the rename). On the first SIGINT or SIGTERM lo cancels the context
	// (cli.WatchInterrupt) and this function still returns, so the defer
	// runs then too. A SIGHUP or a second signal ends lo at once and can
	// leave the file: WatchInterrupt does not catch SIGHUP, because
	// signal.Notify would undo the SIGHUP ignore of `nohup lo …` (only
	// Apply catches it, while its run copy exists: interrupt.CatchHangup).
	// (The bash removes the file on INT, TERM and HUP.)
	work := tmp.Name()
	defer func() {
		if work != "" {
			_ = os.Remove(work)
		}
	}()
	_, werr := tmp.WriteString(out.String() + "\n")
	if cerr := tmp.Close(); werr == nil {
		werr = cerr
	}
	if werr != nil {
		ui.ErrorTo(stderr, "cannot write the manifest in %s. %s", outputDir, diskHint)
		return ui.Handled(fmt.Errorf("kubeone: write manifest: %w", werr))
	}

	// spec.oidc → features.openidConnect, merged into the manifest's
	// features block (no-op without spec.oidc). KubeOne-native: propagates
	// to joiners, no file delivery.
	if err := d.injectOIDC(work); err != nil {
		return err
	}
	// spec.auditLog → features.staticAuditLog, merged the same way (no-op
	// without spec.auditLog). KubeOne uploads the policy file itself.
	if err := d.injectAuditLog(work, clusterYAML); err != nil {
		return err
	}
	// spec.controlPlane.apiServer.flags → controlPlaneComponents.apiServer.
	// flags, merged the same way (no-op without flags).
	if err := d.injectAPIServerFlags(work, clusterYAML); err != nil {
		return err
	}
	// spec.registries → containerd registry auth (optional secretRef).
	if err := d.injectRegistryAuth(work, clusterYAML); err != nil {
		return err
	}
	if err := os.Rename(work, manifest); err != nil {
		ui.ErrorTo(stderr, "cannot replace %s. Check the permissions of %s, then run lo provision again.", manifest, outputDir)
		return ui.Handled(fmt.Errorf("kubeone: rename manifest: %w", err))
	}
	work = ""
	ui.DebugTo(stderr, "Generated kubeone.yaml at %s", manifest)
	return nil
}

// ── worker pools (the utils/spec.sh reader, natively) ─────

type pool struct {
	name string
	node *yaml.Node // the pool's mapping node
}

// field reads one field of the pool with the shared default rule: the
// default is applied for missing AND null values, and a legitimate `false`
// is preserved (bash spec::pool_field applies the default itself for
// exactly that reason).
func (p pool) field(name, def string) string {
	if p.node == nil || p.node.Kind != yaml.MappingNode {
		return def
	}
	for i := 0; i+1 < len(p.node.Content); i += 2 {
		if p.node.Content[i].Value == name {
			v := p.node.Content[i+1]
			if v.Tag == "!!null" || v.Value == "" && len(v.Content) == 0 {
				return def
			}
			return v.Value
		}
	}
	return def
}

// workerPools iterates spec.workers in DOCUMENT ORDER (bash: yq keys —
// mikefarah yq preserves map order). The names are read as the bash reads
// them (spec::pool_list, yqsem.ReadMapKeys): a spec.workers that is an
// alias or not a mapping, a name that is not a scalar, a name with a
// control character and a name twice are an error.
func workerPools(workers *yaml.Node) ([]pool, error) {
	names, w, err := yqsem.ReadMapKeys(workers)
	if err != nil || w == nil {
		return nil, err
	}
	pools := make([]pool, 0, len(names))
	for i, name := range names {
		pools = append(pools, pool{name: name, node: w.Content[2*i+1]})
	}
	return pools, nil
}

// ── OIDC injection (kubeone::_inject_oidc) ────────────────

func (d *Driver) injectOIDC(manifest string) error {
	stderr := d.stderr()
	if !oidc.Enabled() {
		return nil
	}
	if !fsutil.FileExists(manifest) {
		ui.ErrorTo(stderr, "OIDC: manifest not found: %s", manifest)
		return ui.Handled(fmt.Errorf("kubeone: OIDC manifest not found: %s", manifest))
	}
	doc, err := loadYAMLDoc(manifest)
	if err != nil {
		ui.ErrorTo(stderr, "OIDC: failed to inject features.openidConnect")
		return ui.Handled(fmt.Errorf("kubeone: OIDC injection failed: %w", err))
	}
	oc := ensureMapPath(doc, "features", "openidConnect")
	setKey(oc, "enable", boolNode(true))
	cfg := ensureMapPath(doc, "features", "openidConnect", "config")
	setKey(cfg, "issuerUrl", strNode(os.Getenv(oidc.EnvIssuer)))
	setKey(cfg, "clientId", strNode(os.Getenv(oidc.EnvClientID)))
	setKey(cfg, "usernameClaim", strNode(os.Getenv(oidc.EnvUsernameClaim)))
	setKey(cfg, "usernamePrefix", strNode(os.Getenv(oidc.EnvUsernamePrefix)))
	setKey(cfg, "groupsClaim", strNode(os.Getenv(oidc.EnvGroupsClaim)))
	setKey(cfg, "groupsPrefix", strNode(os.Getenv(oidc.EnvGroupsPrefix)))

	// caBundle (optional): KubeOne auto-uploads + mounts the caFile, so a
	// custom-CA issuer just needs the local file + caFile path.
	if ca := os.Getenv(oidc.EnvCABundle); ca != "" {
		caDir := filepath.Join(filepath.Dir(manifest), ".oidc")
		if err := os.MkdirAll(caDir, 0o755); err != nil {
			return err
		}
		caFile := filepath.Join(caDir, "oidc-ca.pem")
		if err := os.WriteFile(caFile, []byte(ca+"\n"), 0o644); err != nil { // #nosec G306 -- a public CA certificate
			ui.ErrorTo(stderr, "OIDC: failed to set caFile")
			return ui.Handled(fmt.Errorf("kubeone: OIDC caFile write failed: %w", err))
		}
		setKey(cfg, "caFile", strNode(caFile))
	}
	if err := saveYAMLDoc(manifest, doc); err != nil {
		ui.ErrorTo(stderr, "OIDC: failed to inject features.openidConnect")
		return ui.Handled(fmt.Errorf("kubeone: OIDC injection failed: %w", err))
	}
	ui.DebugTo(stderr, "OIDC: features.openidConnect injected (issuer %s)", os.Getenv(oidc.EnvIssuer))
	return nil
}

// ── Registry auth injection (kubeone::_inject_registry_auth) ─

// injectRegistryAuth resolves spec.registries secretRefs from the
// per-domain secret store and writes containerRuntime.containerd.
// registries.<host>.auth so EVERY node authenticates — creds never enter
// the spec. No-op without spec.registries. A spec that ASKS for auth but
// ends up with NONE configured is a breaking misconfig, not a silent
// fall-back to anonymous pulls.
func (d *Driver) injectRegistryAuth(manifest, clusterYAML string) error {
	stderr := d.stderr()
	spec, err := loadClusterSpec(clusterYAML)
	if err != nil {
		// A spec that cannot be read is not "no registries" (bash: the two
		// checked reads of spec.registries).
		ui.ErrorTo(stderr, "registry auth: cannot read spec.registries of %s", clusterYAML)
		return ui.Handled(fmt.Errorf("kubeone: registry auth: %w", err))
	}
	// bash: the count of spec.registries, a checked read: a
	// spec.registries that is not a mapping is not "no registries". An
	// alias is not one either: yq's tag gives an alias no tag (the field
	// keeps the alias node; yaml.v3 does not resolve it for a yaml.Node).
	// The alias first: IsNull and IsFalse follow it (an alias to null is
	// still refused in yq).
	regs := &spec.Spec.Registries
	if regs.Kind != yaml.AliasNode && (regs.Kind == 0 || yqsem.IsNull(regs) || yqsem.IsFalse(regs)) {
		return nil
	}
	if regs.Kind != yaml.MappingNode {
		ui.ErrorTo(stderr, "registry auth: cannot read spec.registries of %s", clusterYAML)
		return ui.Handled(fmt.Errorf("kubeone: registry auth: spec.registries is not a mapping"))
	}
	if len(regs.Content) == 0 {
		return nil
	}
	// DOMAIN_NAME anchors the per-domain secrets path; without it the
	// secretRefs would resolve under the wrong store — fail loud instead.
	domainName := os.Getenv("DOMAIN_NAME")
	if domainName == "" {
		ui.ErrorTo(stderr, "registry auth: DOMAIN_NAME not exported; cannot resolve registry secrets")
		return ui.Handled(fmt.Errorf("kubeone: registry auth without DOMAIN_NAME"))
	}
	secretsDir := filepath.Join(d.deps.Paths.Clusters, domainName, "secrets")
	entries, err := registryEntries(regs)
	if err != nil {
		ui.ErrorTo(stderr, "registry auth: cannot read spec.registries of %s", clusterYAML)
		return ui.Handled(fmt.Errorf("kubeone: registry auth: %w", err))
	}

	doc, err := loadYAMLDoc(manifest)
	if err != nil {
		return err
	}
	nSpecified, nConfigured := 0, 0
	for _, e := range entries {
		if e.host == "" || e.secretName == "" {
			continue
		}
		nSpecified++
		if !regHostRe.MatchString(e.host) {
			ui.WarnTo(stderr, "registry auth: skipping invalid host '%s'", e.host)
			continue
		}
		if !secretNameRe.MatchString(e.secretName) {
			ui.WarnTo(stderr, "registry auth: skipping invalid secret name '%s'", e.secretName)
			continue
		}
		if e.namespace != "" && !secretNameRe.MatchString(e.namespace) {
			ui.WarnTo(stderr, "registry auth: skipping invalid namespace '%s'", e.namespace)
			continue
		}
		ns := defaultStr(e.namespace, "provisioning")
		username := readSecretFile(filepath.Join(secretsDir, storeguard.EntryName(e.secretName, ns, "username")))
		password := readSecretFile(filepath.Join(secretsDir, storeguard.EntryName(e.secretName, ns, "password")))
		if username == "" || password == "" {
			ui.WarnTo(stderr, "registry auth: secret %s/%s lacks username/password — '%s' left anonymous", ns, e.secretName, e.host)
			continue
		}
		auth := ensureMapPath(doc, "containerRuntime", "containerd", "registries", e.host, "auth")
		setKey(auth, "username", strNode(username))
		setKey(auth, "password", strNode(password))
		nConfigured++
		ui.DebugTo(stderr, "registry auth: %s ← %s/%s", e.host, ns, e.secretName)
	}
	if nSpecified > 0 && nConfigured == 0 {
		ui.ErrorTo(stderr, "registry auth: %d registry(ies) declared in spec.registries but none could be configured (missing/invalid secretRef creds) — populate the secret(s) or remove spec.registries", nSpecified)
		return ui.Handled(fmt.Errorf("kubeone: registry auth configured nothing"))
	}
	if nConfigured > 0 {
		return saveYAMLDoc(manifest, doc)
	}
	return nil
}

type registryEntry struct {
	host       string
	secretName string
	namespace  string
}

// registryField walks auth.secretRef.<key> from the value v of an entry of
// spec.registries as yq walks `.value.auth.secretRef.<key>`: a hop that is
// missing or a scalar reads null (nil), and a hop that is a list is an
// error (yq cannot index a list by a name). The leaf comes back resolved
// (an alias is its value, as after explode).
func registryField(v *yaml.Node, key string) (*yaml.Node, error) {
	n := yqsem.Deref(v)
	for _, hop := range []string{"auth", "secretRef", key} {
		if n == nil {
			return nil, nil
		}
		switch n.Kind {
		case yaml.SequenceNode:
			return nil, fmt.Errorf("a list on the way to %s", hop)
		case yaml.MappingNode:
			n = yqsem.MapGet(n, hop)
		default:
			return nil, nil
		}
	}
	return n, nil
}

// registryEntries reads the mapping spec.registries in document order as
// the bash reads it (kubeone::_registry_rows: yq's
// `[.key, ((.value.auth.secretRef.name | explode(.)) // ""),
// ((.value.auth.secretRef.namespace | explode(.)) // "provisioning")] |
// @tsv`): host → auth.secretRef.{name, namespace}, through yq's walk
// (registryField) and its `//`. The hosts are read as yqsem.ReadKeys reads
// keys: a host that is not a scalar (an alias, a list), a host with a
// control character and a host twice are an error. So are a name or a
// namespace that is a list or a mapping (yq's @tsv refuses a field that is
// not a scalar), a list on the way to one, and a name or a namespace with
// a control character (the bash leaves its row out, and the count of the
// rows then disagrees).
func registryEntries(regs *yaml.Node) ([]registryEntry, error) {
	hosts, err := yqsem.ReadKeys(regs)
	if err != nil {
		return nil, err
	}
	out := make([]registryEntry, 0, len(hosts))
	for i, host := range hosts {
		v := regs.Content[2*i+1]
		var fields [2]*yaml.Node
		for j, key := range []string{"name", "namespace"} {
			n, err := registryField(v, key)
			if err != nil {
				return nil, fmt.Errorf("%q in spec.registries: %w", host, err)
			}
			if n != nil && n.Kind != yaml.ScalarNode {
				return nil, fmt.Errorf("the secretRef of %q in spec.registries is not a scalar", host)
			}
			fields[j] = n
		}
		e := registryEntry{host: host, secretName: yqsem.Or(fields[0], ""), namespace: yqsem.Or(fields[1], "provisioning")}
		if yqsem.HasControl(e.secretName) || yqsem.HasControl(e.namespace) {
			return nil, fmt.Errorf("an entry of spec.registries has a control character")
		}
		out = append(out, e)
	}
	return out, nil
}

// readSecretFile reads a per-domain secret cache file like the bash
// `$(cat …)` — trailing newlines stripped, "" on any error.
func readSecretFile(path string) string {
	raw, err := os.ReadFile(path)
	if err != nil {
		return ""
	}
	return strings.TrimRight(string(raw), "\n")
}
