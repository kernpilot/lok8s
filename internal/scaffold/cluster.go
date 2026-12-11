package scaffold

// cluster.go — the first cluster spec: the smallest
// clusters/<domain>/cluster.lok8s.yaml the readers accept (kind,
// metadata.name, spec.cluster.domain, spec.bootstrap), in the shape the
// lok8s-cluster-spec skill documents. `lo init project --cluster <domain>
// --driver <driver>` and the init wizard write it through the same
// function. Go-only: the frozen tree has no project scaffold.

import (
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"

	"github.com/kernpilot/lok8s/internal/domain"
	"github.com/kernpilot/lok8s/internal/fsutil"
	"github.com/kernpilot/lok8s/internal/ui"
)

// Driver is one entry of the driver menu.
type Driver struct {
	// Name is the --driver value.
	Name string
	// Kind is the spec's `kind`.
	Kind string
	// Label describes the driver in one line (the wizard's option text).
	Label string
	// Bootstrap is the explicit spec.bootstrap list the file carries: the
	// driver's default made visible (Lo ships no CNI, so its default is
	// cilium; the others default to none).
	Bootstrap []string
	// kubehz is the spec.kubehz block for the hosted control plane.
	kubehz bool
	// stubs is whether the file carries the KubeOne fields the
	// lok8s-cluster-spec skill calls minimal (spec.kubernetes.version,
	// spec.provider) as commented stubs with the documented example
	// values: there is no default for them, they must be filled in before
	// lo provision.
	stubs bool
}

// Drivers is the menu, in the order the wizard offers it.
var Drivers = []Driver{
	{Name: "lo", Kind: "Lo", Label: "lo: kind on local Docker (dev clusters)", Bootstrap: []string{"cilium"}},
	{Name: "kubeone", Kind: "KubeOne", Label: "kubeone: KubeOne on VMs or bare metal (self-managed production)", stubs: true},
	{Name: "capi", Kind: "Capi", Label: "capi: Cluster API managed clusters"},
	{Name: "kkp", Kind: "Kkp", Label: "kkp: Kubermatic (KKP) user clusters"},
	{Name: "kubehz-hosted", Kind: "KubeOne", Label: "kubehz-hosted: kubehz runs the control plane, workers on your Hetzner account", kubehz: true, stubs: true},
}

// DriverNames lists the --driver values.
func DriverNames() []string {
	names := make([]string, 0, len(Drivers))
	for _, d := range Drivers {
		names = append(names, d.Name)
	}
	return names
}

// DriverFor resolves a --driver value.
func DriverFor(name string) (Driver, bool) {
	for _, d := range Drivers {
		if d.Name == name {
			return d, true
		}
	}
	return Driver{}, false
}

// ValidateDomain is the domain rule `lo use` applies (domain.NameRe: the
// character allowlist that is also the path-traversal guard), with the
// empty value refused.
func ValidateDomain(name string) error {
	if name == "" {
		return fmt.Errorf("domain is required")
	}
	if !domain.NameRe.MatchString(name) {
		return fmt.Errorf("invalid domain name: %s (must match %s)", name, domain.NameRe.String())
	}
	return nil
}

// ClusterName is the metadata.name a domain implies: its first label
// (`demo.dev` → `demo`), the kubeconfig file name.
func ClusterName(dom string) string {
	name, _, _ := strings.Cut(dom, ".")
	return name
}

// ClusterSpec renders the minimal spec for a domain and driver.
func ClusterSpec(dom, driverName string) (string, error) {
	if err := ValidateDomain(dom); err != nil {
		return "", err
	}
	d, ok := DriverFor(driverName)
	if !ok {
		return "", fmt.Errorf("--driver must be one of %s, got %q", strings.Join(DriverNames(), "|"), driverName)
	}
	var b strings.Builder
	fmt.Fprintf(&b, "# clusters/%s/cluster.lok8s.yaml — the %s cluster (driver: %s).\n", dom, dom, d.Name)
	b.WriteString("# The minimal spec: every other key has a documented default (lo lint --notes\n")
	b.WriteString("# names the ones you can drop). Schema: docs/reference/specs.md.\n")
	if d.stubs {
		b.WriteString("# Fill in before lo provision: spec.kubernetes.version and spec.provider (the\n")
		b.WriteString("# commented stubs below carry the documented example values).\n")
	}
	b.WriteString("apiVersion: cluster.lok8s.dev/v1beta1\n")
	b.WriteString("kind: " + d.Kind + "\n")
	b.WriteString("metadata:\n")
	b.WriteString("  name: " + ClusterName(dom) + "\n")
	b.WriteString("spec:\n")
	if d.stubs {
		b.WriteString("  # kubernetes:\n")
		b.WriteString("  #   version: \"v1.31.12\"              # quote the version\n")
	}
	b.WriteString("  cluster:\n")
	b.WriteString("    domain: " + dom + "\n")
	if d.stubs {
		b.WriteString("  # provider:\n")
		b.WriteString("  #   name: hetzner\n")
		b.WriteString("  #   configRef: hetzner.json          # see the lok8s-bare-metal skill\n")
	}
	if d.kubehz {
		b.WriteString("  kubehz:\n")
		b.WriteString("    hosting: hosted                  # the platform runs the control plane\n")
		b.WriteString("    apiUrl: https://api.kubehz.cloud\n")
	}
	if len(d.Bootstrap) == 0 {
		b.WriteString("  bootstrap: []                      # addons, applied in order (lo addons lists them)\n")
	} else {
		b.WriteString("  bootstrap:                         # addons, applied in order (lo addons lists them)\n")
		for _, a := range d.Bootstrap {
			b.WriteString("    - " + a + "\n")
		}
	}
	return b.String(), nil
}

// WriteClusterSpec writes clusters/<domain>/cluster.lok8s.yaml under
// clusters (kept unless force).
func WriteClusterSpec(clusters, dom, driverName string, force bool, out, stderr io.Writer) error {
	content, err := ClusterSpec(dom, driverName)
	if err != nil {
		ui.ErrorTo(stderr, "%v", err)
		return ErrHandled
	}
	// The cluster name names the kubeconfig file, and the provider's
	// cluster_name selects what lo destroy deletes. A second domain with the
	// same name shares the kubeconfig, and its destroy can delete the
	// resources of the other (domain.ClusterNameUsers).
	name := ClusterName(dom)
	users, err := domain.ClusterNameUsers(clusters, dom, name)
	if merge := (*domain.MergeKeyError)(nil); errors.As(err, &merge) {
		ui.ErrorTo(stderr, "the cluster name '%s' (the first label of %s) cannot be compared with the other domains: a domain has a merge key (<<) or an alias key on the path to the cluster_name of its provider config or to the metadata.name of its cluster.lok8s.yaml, or an alias on one of these paths in a file that has a key twice in one mapping: %s. Nothing was written. Write those keys as literal keys, without a merge key, an alias key or an alias on their paths, in that domain, then run lo init cluster again.", name, dom, strings.Join(merge.Domains, ", "))
		return ErrHandled
	}
	if err != nil {
		unread := domain.UnreadableDir(err, clusters)
		ui.ErrorTo(stderr, "could not check if another domain uses the cluster name '%s' (the first label of %s): lo cannot read the directory %s. Nothing was written. Make %s a directory that you can read and search, then run lo init cluster again.", name, dom, unread, unread)
		return ErrHandled
	}
	if len(users) > 0 {
		ui.ErrorTo(stderr, "the cluster name '%s' (the first label of %s) is already in use by: %s, as metadata.name or as the provider cluster_name. Two domains with one cluster name share a kubeconfig, and lo destroy of one can delete the resources of the other. Nothing was written. Choose a domain with another first label.", name, dom, strings.Join(users, ", "))
		return ErrHandled
	}
	dir := filepath.Join(clusters, dom)
	file := filepath.Join(dir, "cluster.lok8s.yaml")
	if fsutil.FileExists(file) && !force {
		fmt.Fprintf(out, "Kept %s (exists; --force overwrites)\n", file)
		return nil
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	if err := os.WriteFile(file, []byte(content), 0o644); err != nil {
		return err
	}
	fmt.Fprintf(out, "Scaffolded %s\n", file)
	return nil
}
