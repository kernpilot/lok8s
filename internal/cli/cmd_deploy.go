package cli

// lo deploy — apply the domain artifact (clusters/<domain>/artifacts.yaml).
// Go port of .lok8s/libs/deploy main::deploy; the apply phases live in
// internal/deploy over the ported kapply.Applier.

import (
	"context"
	"errors"
	"io"
	"path/filepath"

	"github.com/spf13/cobra"

	"github.com/kernpilot/lok8s/internal/assets"
	"github.com/kernpilot/lok8s/internal/build"
	"github.com/kernpilot/lok8s/internal/config"
	"github.com/kernpilot/lok8s/internal/deploy"
	"github.com/kernpilot/lok8s/internal/domain"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/kapply"
)

func init() { registerPorted("deploy", newDeployCommand) }

// deployer is the routing seam main::deploy selects on (bash: the bats stub
// deploy::apply / deploy::apply_filtered to assert the -l routing).
type deployer interface {
	Apply(ctx context.Context, domain string) error
	ApplyFiltered(ctx context.Context, domain, labelKey, labelValue string) error
}

// deployLong is the help of lo deploy: the check of the build stamp
// (build.CheckStamp), its one-line refusal, and the check outside a git
// checkout.
const deployLong = `Apply clusters/<domain>/artifacts.yaml to the cluster, server-side. With
the flag -l key=value, lo deploy applies only the objects with that label.

Before it applies anything, lo deploy compares the build stamp
clusters/<domain>/artifacts.yaml.stamp, which lo build writes, with the
artifact, the lo version, the secret store and the checkout. It refuses
the artifact on the first difference, in this order:
  - the artifact has no stamp,
  - the stamp is not a regular file (a link, a folder, a named pipe),
  - the stamp does not parse,
  - the stamp is for another domain,
  - the artifact changed after lo build wrote it,
  - another lo version built it (a leading v does not count),
  - the secret store changed or the stamp key is gone (only when the
    stamp records a store),
  - lo cannot read the state of the checkout,
  - the project is in no git checkout, and lo build made the artifact in
    a git checkout,
  - the project is in another folder of its checkout,
  - the checkout is at another commit,
  - the uncommitted changes are not the ones that lo build saw,
  - a submodule or another repository that the render reads changed, is
    new or is gone.

On a refusal, lo deploy prints one line, applies nothing and exits with
code 1. Run lo build --domain <domain> again, then lo deploy. Remove a
stamp that is not a regular file first: lo build does not write over it.

    [error] refusing to apply <domain>: <the difference>

When the project is in no git checkout, lo deploy checks the domain, the
artifact, the lo version and the secret store. When lo build made the
artifact in a git checkout (for example before a copy of the checkout
without its .git), lo deploy cannot compare the sources, so it refuses the
artifact: deploy from the checkout that built it, or run lo build again.
When lo build also ran in no git checkout, lo deploy prints this line in
place of the compare of the sources, and applies the artifact:

    [warn] lo deploy: <domain> is not in a git checkout, so lo cannot tell which source built <artifact>.

An artifact without a stamp is always refused.`

func newDeployCommand(paths *config.Paths, spec commandSpec) *cobra.Command {
	var (
		label           string
		clusterOverride string
	)
	cmd := &cobra.Command{
		Use:          "deploy",
		Aliases:      spec.aliases,
		Short:        spec.short,
		Long:         deployLong,
		GroupID:      spec.group,
		Annotations:  spec.annotations(),
		Args:         argshNoArgs,
		SilenceUsage: true,
		RunE: func(cmd *cobra.Command, args []string) error {
			stderr := cmd.ErrOrStderr()
			// No positional in the argsh spec: a stray one is a parse error
			// there ("too many arguments", rc 2); same message, exit 1.
			// The entrypoint's pre-dispatch exports (DEBUG, LOK8S_FORCE_RECREATE,
			// DOMAIN_NAME, the ambient KUBECONFIG …) — kapply reads
			// LOK8S_FORCE_RECREATE at construction, so this runs first.
			d := ambientMainEnv(cmd, paths)

			// One YAML document (domain.CheckSpecLayout) for the spec of the
			// domain; ResolveKubeconfigForDomain checks the cluster spec that
			// a deploy spec names (provision.ResolveClusterRef).
			if spec := build.SpecFile(filepath.Join(paths.Clusters, d)); spec != "" {
				if err := domain.CheckSpecLayout(spec, stderr); err != nil {
					return ErrHandled
				}
			}

			// Kubeconfig pass A: a deploy domain follows its clusterRef (or the
			// --cluster-override) BEFORE the label is even looked at, like bash.
			if err := build.ResolveKubeconfigForDomain(paths, d, clusterOverride, stderr); err != nil {
				return ErrHandled
			}

			// lo deploy checks the build stamp of the artifact: it refuses an
			// artifact that the checkout of today did not build
			// (build.CheckStamp).
			runner := execx.NewRunner(paths)
			dep := &deploy.Deployer{
				Paths:        paths,
				Applier:      kapply.NewApplier(runner, cmd.OutOrStdout(), stderr),
				Stderr:       stderr,
				RequireStamp: true,
				Runner:       runner,
				LoVersion:    assets.Version(),
			}
			return runDeploy(cmd.Context(), dep, stderr, d, label)
		},
	}
	f := cmd.Flags()
	f.StringVarP(&label, "label", "l", "", "Only deploy resources with this label (key=value; key may be lok8s.dev/<x> or any label key)")
	f.StringVar(&clusterOverride, "cluster-override", "", "Override cluster domain for kubeconfig resolution")
	return cmd
}

// runDeploy is the -l routing (bash: main::deploy after the kubeconfig
// resolution): a label routes to the filtered apply after the key=value
// guard; none routes to the full artifact apply.
func runDeploy(ctx context.Context, dep deployer, stderr io.Writer, domain, label string) error {
	if label != "" {
		key, value, err := deploy.ParseLabel(stderr, label)
		if err != nil {
			return deployRun(err)
		}
		return deployRun(dep.ApplyFiltered(ctx, domain, key, value))
	}
	return deployRun(dep.Apply(ctx, domain))
}

// deployRun maps the deploy package's outcomes onto the process contract:
// an already-printed error exits 1 silently; a kubectl apply failure exits
// with kubectl's own status (bash: set -e propagated it).
func deployRun(err error) error {
	if err == nil {
		return nil
	}
	if errors.Is(err, deploy.ErrHandled) {
		return ErrHandled
	}
	if ee, ok := errors.AsType[*deploy.ExitError](err); ok {
		exitNow(ee.Code)
	}
	return err
}
