package kubeone

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"

	"gopkg.in/yaml.v3"

	"github.com/kernpilot/lok8s/internal/oidc"
	"github.com/kernpilot/lok8s/internal/ui"
	"github.com/kernpilot/lok8s/internal/yqsem"
)

// clusterSpec is the subset of a cluster.lok8s.yaml the KubeOne driver
// reads. Fields that may legally hold non-string YAML scalars decode as
// `any` and are stringified with yq's `-r` + `//` semantics (yqStr).
type clusterSpec struct {
	Metadata struct {
		Name any `yaml:"name"`
	} `yaml:"metadata"`
	Spec struct {
		Kubernetes struct {
			Version any `yaml:"version"`
		} `yaml:"kubernetes"`
		Cluster struct {
			Domain string `yaml:"domain"`
		} `yaml:"cluster"`
		DNS struct {
			DomainFilter string `yaml:"domainFilter"`
		} `yaml:"dns"`
		Network struct {
			PodSubnet     string `yaml:"podSubnet"`
			ServiceSubnet string `yaml:"serviceSubnet"`
			CNI           string `yaml:"cni"`
			CSI           string `yaml:"csi"`
			KubeProxy     any    `yaml:"kubeProxy"`
		} `yaml:"network"`
		ControlPlane struct {
			Replicas any `yaml:"replicas"`
		} `yaml:"controlPlane"`
		// AWS stays a node: spec.aws can be a scalar (aws: false is no
		// aws, aws: FALSE is one), which a typed struct cannot decode.
		AWS yaml.Node `yaml:"aws"`
		SSH struct {
			User string `yaml:"user"`
			Port any    `yaml:"port"`
		} `yaml:"ssh"`
		Addons struct {
			Enabled any    `yaml:"enabled"`
			Path    string `yaml:"path"`
		} `yaml:"addons"`
		Datacenter string    `yaml:"datacenter"`
		Workers    yaml.Node `yaml:"workers"`
		Registries yaml.Node `yaml:"registries"`
	} `yaml:"spec"`

	// providerName, awsPresent and hcloudPresent back provider detection:
	// `.spec.provider.name // ""` (yqsem.LookupMerged and yqsem.Or),
	// `yq -e '.spec.aws'` and `yq -e '.spec.hcloud'` (yqsem.ExitStatus) in
	// provider::detect, each with the merge rule of the YAML spec.
	providerName  string
	awsPresent    bool
	hcloudPresent bool
}

// loadClusterSpec parses the cluster spec; unlike the dispatch's
// best-effort reads, the driver's own reads fail loud (they feed a manifest
// the apiserver trusts).
func loadClusterSpec(path string) (*clusterSpec, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var doc clusterSpec
	if err := yaml.Unmarshal(raw, &doc); err != nil {
		return nil, err
	}
	// The reads of provider::detect. spec.provider.name has the rule of
	// `//`: a null and a boolean false are no name (a string field would
	// take name: false as the text false). The presence probes for the
	// legacy provider inference have the rule of `yq -e`: spec.hcloud: false
	// is no hcloud, spec.hcloud: False is one. Each read takes a merge key
	// (<<) as yq --yaml-fix-merge-anchor-to-spec does: a key of the map wins
	// over a merged key. A merge cycle on the path is no name.
	var root yaml.Node
	if yaml.Unmarshal(raw, &root) == nil {
		if name, err := yqsem.LookupMerged(&root, "spec", "provider", "name"); err == nil {
			doc.providerName = yqsem.Or(name, "")
		}
		doc.hcloudPresent = yqsem.ExitStatus(&root, "spec", "hcloud")
		doc.awsPresent = yqsem.ExitStatus(&root, "spec", "aws")
	}
	return &doc, nil
}

// yqStr stringifies a decoded YAML scalar with yq's `value // "default"`
// semantics: the default fires on null/missing AND on `false` (jq/yq
// alternative-operator falsiness — this is why `kubeProxy: false` reads as
// the DEFAULT "enabled", exactly as the bash comment documents).
func yqStr(v any, def string) string {
	if v == nil {
		return def
	}
	if b, ok := v.(bool); ok && !b {
		return def
	}
	return fmt.Sprint(v)
}

// yqScalar stringifies like a bare `yq -r '.path'` (no `//`): missing/null
// prints "null".
func yqScalar(v any) string {
	if v == nil {
		return "null"
	}
	return fmt.Sprint(v)
}

// detectProvider ports provider::detect: explicit spec.provider.name wins;
// legacy specs are inferred from spec.hcloud / spec.aws.
//
// Only GenerateConfig reads the provider (the cloudProvider key of the
// manifest), as kubeone::generate_config does. ExtractVars, and with it
// Export, does not read it, so a spec with no provider section (a hosted
// spec) exports its variables. A spec with no provider stops GenerateConfig
// before the render, in both implementations.
func detectProvider(spec *clusterSpec, clusterYAML string, stderr io.Writer) (string, error) {
	if spec.providerName != "" {
		return spec.providerName, nil
	}
	if spec.hcloudPresent {
		return "hetzner", nil
	}
	if spec.awsPresent {
		return "aws", nil
	}
	ui.ErrorTo(stderr, "No provider found in cluster spec: %s", clusterYAML)
	return "", ui.Handled(fmt.Errorf("kubeone: no provider in %s", clusterYAML))
}

// awsRegion is `yq -r '.spec.aws.region // "eu-central-1"'` in the bash
// config: a missing, null or false region, or a scalar spec.aws, gives the
// default, and an empty string stays empty. A list spec.aws gives "": yq
// cannot read a key of a list, its read fails, and the bash region is
// empty. A map or a list region gives "" too (the bash prints the YAML of
// the value there). The region check refuses each "". A merge key (<<) in
// spec.aws has the merge rule of the YAML spec, as the bash read with
// --yaml-fix-merge-anchor-to-spec: a key of the map wins over a merged key,
// and the first merged map wins. A merge cycle gives "".
func awsRegion(aws *yaml.Node) string {
	if a := yqsem.Deref(aws); a != nil && a.Kind == yaml.SequenceNode {
		return ""
	}
	n, _, err := yqsem.MapGetMerged(aws, "region")
	if err != nil {
		return ""
	}
	if n != nil && n.Kind != yaml.ScalarNode {
		return ""
	}
	return yqsem.Or(n, "eu-central-1")
}

func defaultStr(v, def string) string {
	if v == "" {
		return def
	}
	return v
}

// ExtractVars ports kubeone::extract_vars: export the spec-derived template
// and bootstrap env (CLUSTER_NAME, K8S_VERSION, POD_SUBNET, SERVICE_SUBNET,
// CP_REPLICAS, CNI_PLUGIN, CSI_PLUGIN, KUBE_PROXY_SKIP,
// SSH_USER, SSH_PORT, ADDONS_ENABLED, ADDONS_PATH,
// LOK8S_SPEC_CLUSTER_DOMAIN, LOK8S_SPEC_DNS_DOMAINFILTER, and the
// LOK8S_SPEC_OIDC_* family). Pure spec→env, idempotent, no side effects
// beyond the process environment. It does not read the provider:
// GenerateConfig reads it (detectProvider).
func (d *Driver) ExtractVars(ctx context.Context, clusterYAML string) error {
	stderr := d.stderr()

	// spec.oidc first — internal/oidc is the single source of truth for
	// the reads + defaults (bash: oidc::load_spec), shared by both drivers
	// and the OIDC kubeconfig.
	if err := oidc.LoadSpec(clusterYAML, stderr); err != nil {
		return err
	}

	spec, err := loadClusterSpec(clusterYAML)
	if err != nil {
		return err
	}

	os.Setenv("CLUSTER_NAME", yqScalar(spec.Metadata.Name))
	os.Setenv("K8S_VERSION", yqScalar(spec.Spec.Kubernetes.Version))
	os.Setenv("LOK8S_SPEC_CLUSTER_DOMAIN", spec.Spec.Cluster.Domain)
	os.Setenv("LOK8S_SPEC_DNS_DOMAINFILTER", spec.Spec.DNS.DomainFilter)
	os.Setenv("POD_SUBNET", defaultStr(spec.Spec.Network.PodSubnet, "10.244.0.0/16"))
	os.Setenv("SERVICE_SUBNET", defaultStr(spec.Spec.Network.ServiceSubnet, "10.96.0.0/12"))
	os.Setenv("CP_REPLICAS", yqStr(spec.Spec.ControlPlane.Replicas, "1"))
	os.Setenv("CNI_PLUGIN", defaultStr(spec.Spec.Network.CNI, "canal"))
	// spec.network.csi — provider-CSI selector. Default "external" =
	// Ceph-first: lok8s owns storage and KubeOne's embedded provider CSI is
	// shadowed (validated later, in the addon render).
	os.Setenv("CSI_PLUGIN", defaultStr(spec.Spec.Network.CSI, "external"))

	// spec.network.kubeProxy — STRING enum (a YAML bool `kubeProxy: false`
	// is NOT recognized as disable: yq's `// "enabled"` treats false as
	// falsy and yields the default).
	kubeProxy := yqStr(spec.Spec.Network.KubeProxy, "enabled")
	switch kubeProxy {
	case "enabled":
		os.Setenv("KUBE_PROXY_SKIP", "false")
	case "disabled":
		os.Setenv("KUBE_PROXY_SKIP", "true")
	default:
		ui.ErrorTo(stderr, "extract_vars: invalid spec.network.kubeProxy '%s' (expected 'enabled' or 'disabled')", kubeProxy)
		return ui.Handled(fmt.Errorf("kubeone: invalid spec.network.kubeProxy %q", kubeProxy))
	}

	// SSH config — read from the provider output access[] when a provider
	// is loaded, fall back to spec.ssh for backward compatibility. The
	// provider read is best-effort (bash: `|| true`).
	sshUser, sshPort := "", ""
	if d.deps.Provider != nil && d.deps.ProviderConfigFile != "" {
		if out, oerr := d.deps.Provider.Output(ctx, d.deps.ProviderConfigFile); oerr == nil && len(out) > 0 {
			var inv struct {
				Access []struct {
					User       string `json:"user"`
					Port       any    `json:"port"`
					PrivateKey string `json:"privateKey"`
					PublicKey  string `json:"publicKey"`
				} `json:"access"`
			}
			if json.Unmarshal(out, &inv) == nil && len(inv.Access) > 0 {
				a := inv.Access[0]
				sshUser = defaultStr(a.User, "root")
				sshPort = yqStr(a.Port, "22")
				os.Setenv("SSH_PRIVATE_KEY", a.PrivateKey)
				os.Setenv("SSH_PUBLIC_KEY", a.PublicKey)
			}
		}
	}
	// `: "${SSH_USER:=fallback}"` — an already-exported non-empty value is
	// kept when the provider path didn't set one.
	if sshUser == "" {
		sshUser = os.Getenv("SSH_USER")
	}
	if sshUser == "" {
		sshUser = defaultStr(spec.Spec.SSH.User, "root")
	}
	if sshPort == "" {
		sshPort = os.Getenv("SSH_PORT")
	}
	if sshPort == "" {
		sshPort = yqStr(spec.Spec.SSH.Port, "22")
	}
	os.Setenv("SSH_USER", sshUser)
	os.Setenv("SSH_PORT", sshPort)

	os.Setenv("ADDONS_ENABLED", yqStr(spec.Spec.Addons.Enabled, "false"))
	os.Setenv("ADDONS_PATH", defaultStr(spec.Spec.Addons.Path, "./addons"))
	return nil
}

// metadataName reads .metadata.name for path construction, "" when
// missing/unreadable.
func metadataName(clusterYAML string) string {
	spec, err := loadClusterSpec(clusterYAML)
	if err != nil || spec.Metadata.Name == nil {
		return ""
	}
	return fmt.Sprint(spec.Metadata.Name)
}
