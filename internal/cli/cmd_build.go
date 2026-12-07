package cli

// lo build — build the domain kustomization into one artifacts.yaml (plus
// the spec-declared split emit). Go port of .lok8s/libs/build main::build;
// the pipeline itself lives in internal/build.

import (
	"context"
	"fmt"
	"io"
	"os"
	"path/filepath"

	"github.com/spf13/cobra"

	"github.com/kernpilot/lok8s/internal/assets"
	"github.com/kernpilot/lok8s/internal/build"
	"github.com/kernpilot/lok8s/internal/config"
	"github.com/kernpilot/lok8s/internal/domain"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/submodules"
	"github.com/kernpilot/lok8s/internal/ui"
)

func init() { registerPorted("build", newBuildCommand) }

// buildOpts are `lo build`'s flags after the parse.
type buildOpts struct {
	domainFlag, clusterFlag, clusterOverride string
	split, single, noSecrets, keysOnly       bool
}

// runBuild is main::build after the flag parse. stdout receives the
// render of --keys-only; every other build writes files only.
func runBuild(ctx context.Context, paths *config.Paths, o buildOpts, stdout, stderr io.Writer) error {
	// Domain: the canonical precedence chain (--domain flag > DOMAIN_NAME
	// env > clusters/.active > lok8s.dev). NOTE the argsh `~domain`
	// validator does NOT run here — argsh skips type validation for pre-set
	// locals, and main's resolved domain pre-sets it — so an unknown
	// --domain value flows through to the banner and fails at the
	// kustomization guard, exactly like bash (verified live against the
	// argsh implementation).
	d := domain.Resolve(o.domainFlag, paths.Clusters, stderr)

	if o.split && o.single {
		ui.ErrorTo(stderr, "--split and --single are mutually exclusive")
		return ErrHandled
	}
	// --keys-only writes the render to stdout and no file, so the flags
	// that shape the file output contradict it.
	if o.keysOnly && (o.split || o.single) {
		ui.ErrorTo(stderr, "--keys-only and --split/--single are mutually exclusive (--keys-only writes no file)")
		return ErrHandled
	}
	// --no-secrets is a split-time modifier: it only makes sense when a
	// split is actually emitted. With --single there is no split dir to
	// shape, so the flag would be a silent no-op — reject the
	// contradiction loudly.
	if o.noSecrets && o.single {
		ui.ErrorTo(stderr, "--no-secrets and --single are mutually exclusive (--no-secrets shapes the split emit)")
		return ErrHandled
	}

	// One YAML document (domain.CheckSpecLayout): another layout reads as
	// two different specs in the two implementations, so the build stops
	// before it reads the spec.
	if spec := build.SpecFile(filepath.Join(paths.Clusters, d)); spec != "" {
		if err := domain.CheckSpecLayout(spec, stderr); err != nil {
			return ErrHandled
		}
	}

	// The split trigger itself lives in build.Artifacts (so EVERY build
	// path honors the spec; a flag-only trigger would let dev builds
	// silently stale the committed GitOps dir). The flags are debug
	// overrides communicated via Options.SplitOverride (bash:
	// LOK8S_BUILD_SPLIT) and WARN when they contradict the spec.
	mode := build.ArtifactsMode(filepath.Join(paths.Clusters, d))
	override := ""
	if o.single {
		if mode == "split" {
			ui.WarnTo(stderr, "--single overrides spec.build.artifacts=split — the committed artifacts/ dir is now STALE for %s", d)
		}
		override = "0"
	} else if o.split {
		if mode != "split" {
			ui.WarnTo(stderr, "--split without spec.build.artifacts=split — one-off output; declare it in the spec so every build (CI, recovery) matches")
		}
		override = "1"
	}

	// Say which domain this is, BEFORE touching anything. `lo build`
	// writes clusters/<domain>/artifacts* and reads
	// clusters/<domain>/secrets — a run against the wrong domain renders
	// one cluster's manifests from another cluster's secret store (one
	// such run re-keyed a live database's encryption secrets and it could
	// no longer decrypt itself). The domain comes from --domain >
	// DOMAIN_NAME > clusters/.active, and that last one is state a `lo
	// use` persisted possibly hours ago; domain.Resolve warns on a
	// DISAGREEMENT, but not when nothing disagrees and the answer is
	// simply not what the operator assumed. Unconditional, on stderr, so
	// piping the artifacts is unaffected.
	fmt.Fprintf(stderr, "lo build: domain %s\n", d)

	// A build renders the working trees of the submodules: one [warn] line
	// names each one that is not at the commit that the project pins, or
	// has changes. The build never stops on it (the dev loop builds from
	// the submodules as they are on purpose); `lo bootstrap` does.
	warnSubmodules(ctx, newRunner(paths), paths.Base, stderr, filepath.Join(paths.Clusters, d))

	// Ambient KUBECONFIG default, exactly what the argsh entrypoint
	// exported before dispatching (lo main): spec metadata.name > --cluster
	// flag > LOK8S_CLUSTER_NAME > "local".
	os.Setenv("KUBECONFIG", build.AmbientKubeconfig(paths, d, o.clusterFlag))

	// Kubeconfig pass A: deploy domains follow their clusterRef.
	if err := build.ResolveKubeconfigForDomain(paths, d, o.clusterOverride, stderr); err != nil {
		return ErrHandled
	}

	// --keys-only: the render goes to stdout with the values of every
	// Secret emptied (build.KeysOnly). The keys-only run is passed
	// explicitly, never through the environment.
	if o.keysOnly {
		if err := build.KeysOnly(ctx, build.Options{Paths: paths, Domain: d, Stderr: stderr}, stdout); err != nil {
			return ErrHandled
		}
		return nil
	}

	// --no-secrets rides through independent of the split trigger — it
	// only shapes WHAT a split emits.
	err := build.Artifacts(ctx, build.Options{
		Paths:         paths,
		Domain:        d,
		SplitOverride: override,
		NoSecrets:     build.NoSecretsEffective(o.noSecrets),
		Stderr:        stderr,
		LoVersion:     assets.Version(),
	})
	if err != nil {
		return ErrHandled
	}
	return nil
}

// warnSubmodules is the check of the submodules of `lo build` (bash:
// build::_warn_submodules): one [warn] line for all the submodules that are
// not at their pinned commit or have changes, or one when git fails. No
// line when there is nothing to check or nothing is off. It reads the
// checkout of the project directory dir, and the checkout of each also
// directory: the folder of the domain, which is in another checkout when
// PATH_CLUSTERS points there.
func warnSubmodules(ctx context.Context, r execx.Runner, dir string, stderr io.Writer, also ...string) {
	res := submodules.Check(ctx, r, dir, also...)
	switch {
	case ctx.Err() != nil, !res.Checked:
	case res.GitRC != 0:
		ui.WarnTo(stderr, "lo build: lo cannot check the submodules (%s)", res.GitFailure())
	case len(res.Off) > 0:
		ui.WarnTo(stderr, "lo build: the build renders submodules that are not at the commit that the project pins, or that have changes: %s", submodules.Summary(res.Off))
	}
}

// buildLong is the help of lo build: the build stamp that it writes beside
// the artifact (build.Stamp), and the cases in which it writes none.
const buildLong = `Render clusters/<domain>/kustomization.yaml with kustomize and the lok8s
plugins, and write the result to clusters/<domain>/artifacts.yaml.

After each successful render, lo build also writes the build stamp
clusters/<domain>/artifacts.yaml.stamp (mode 0600). The stamp records the
domain, the SHA-256 of the artifact, the lo version, one keyed digest of
the secret store (none with --no-secrets; the key is
clusters/<domain>/.artifacts.stamp.key), the folder of the project in its
checkout, and the commit and the uncommitted changes of each repository
that the render can read. lo reads each repository as a whole: each
untracked file that git does not exclude (.gitignore, .git/info/exclude,
core.excludesFile) counts, so exclude the work folders of the checkout. lo
deploy refuses an artifact whose stamp does not agree with the checkout.
--keys-only writes no file and no stamp.

When lo cannot read the state of the checkout (also when a symbolic link
leads to a directory outside the checkout), when lo cannot read or make
the stamp key, when the checkout or the secret store changes while lo
build runs, or when lo cannot write the stamp, lo build removes the old
stamp, writes no new one and prints a [warn] line. The build goes on. lo build also prints a [warn] line when
git does not ignore the stamp or the stamp key, and names each of them.
Add these lines to .gitignore:

    **/clusters/*/artifacts.yaml.stamp
    **/clusters/*/artifacts.yaml.stamp.*
    **/clusters/*/.artifacts.stamp.key
    **/clusters/*/.artifacts.stamp.key.*`

func newBuildCommand(paths *config.Paths, spec commandSpec) *cobra.Command {
	var (
		clusterOverride string
		splitFlag       bool
		singleFlag      bool
		noSecretsFlag   bool
		keysOnlyFlag    bool
	)
	cmd := &cobra.Command{
		Use:          "build",
		Aliases:      spec.aliases,
		Short:        spec.short,
		Long:         buildLong,
		GroupID:      spec.group,
		Annotations:  spec.annotations(),
		Args:         cobra.NoArgs,
		SilenceUsage: true,
		RunE: func(cmd *cobra.Command, args []string) error {
			// -v/--verbose → DEBUG, like the argsh entrypoint.
			setDebugFromVerbose(cmd)
			domainFlag, _ := cmd.Flags().GetString("domain")
			clusterFlag, _ := cmd.Flags().GetString("cluster")
			return runBuild(cmd.Context(), paths, buildOpts{
				domainFlag: domainFlag, clusterFlag: clusterFlag, clusterOverride: clusterOverride,
				split: splitFlag, single: singleFlag, noSecrets: noSecretsFlag, keysOnly: keysOnlyFlag,
			}, cmd.OutOrStdout(), cmd.ErrOrStderr())
		},
	}
	f := cmd.Flags()
	f.StringVar(&clusterOverride, "cluster-override", "", "Override cluster domain for kubeconfig resolution")
	f.BoolVar(&splitFlag, "split", false, "Also emit per-resource files under artifacts/ (debug override; declare it in spec.build.artifacts instead)")
	f.BoolVar(&singleFlag, "single", false, "Skip the split emit even when the spec declares it (debug override)")
	f.BoolVar(&noSecretsFlag, "no-secrets", false, "Split ONLY non-Secret resources; never render, re-encrypt, prune, or even read committed Secret.*.sops.yaml (CI render path — no store/key needed)")
	f.BoolVar(&keysOnlyFlag, "keys-only", false, "Print the render to stdout with every Secret emptied: its values, label and annotation values and comments (key names kept; other kinds as rendered); reads no store, writes no file")
	return cmd
}
