package cli

// lo hooks — dev hook actions on rendered artifacts (internal; driven by the
// Tilt hooks: wrapper). Go port of .lok8s/libs/hooks (main::hooks); the
// actions live in internal/hooks.

import (
	"errors"
	"os"

	"github.com/spf13/cobra"

	"github.com/kernpilot/lok8s/internal/assets"
	"github.com/kernpilot/lok8s/internal/build"
	"github.com/kernpilot/lok8s/internal/config"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/hooks"
)

func init() { registerPorted("hooks", newHooksCommand) }

// hooksRun maps the hooks package's already-printed sentinel onto the cli one.
func hooksRun(err error) error {
	if errors.Is(err, hooks.ErrHandled) {
		return ErrHandled
	}
	return err
}

// hooksLong is the help of lo hooks: the verbs, and the stamp check of
// recreate and apply (hooks.Context.selectStamped).
const hooksLong = `Dev hook actions on the rendered artifact clusters/<domain>/artifacts.yaml,
for the objects that match --selector k=v,k2=v2. The hooks: entries of the
Tilt extension run them when a watched file changes.

  recreate  delete the objects, then apply them (immutable Jobs run again)
  restart   rollout restart the Deployments, StatefulSets and DaemonSets
  apply     apply the objects again (no delete)

Before recreate and apply delete or apply anything, they check the build
stamp as lo deploy does, but they do not read the checkout. They refuse
an artifact without a stamp, an artifact that changed after lo build
wrote it, the artifact of another lo, and a secret store that changed
after the build. They do not compare the commit and the uncommitted
changes, because a hook runs after an edit that lo build did not see yet.
restart applies nothing and does not check the stamp.`

func newHooksCommand(paths *config.Paths, spec commandSpec) *cobra.Command {
	cmd := &cobra.Command{
		Use:          "hooks",
		Aliases:      spec.aliases,
		Short:        spec.short,
		Long:         hooksLong,
		Hidden:       spec.hidden,
		Annotations:  spec.annotations(),
		SilenceUsage: true,
		RunE:         argshGroupRunE,
	}
	cmd.AddCommand(
		newHooksAction(paths, "recreate", "Delete + apply selected objects (immutable Jobs re-run)",
			commandSpec{destructive: true},
			func(c *hooks.Context, cmd *cobra.Command, selector string) error {
				return c.Recreate(cmd.Context(), selector)
			}),
		newHooksAction(paths, "restart", "Rollout restart selected workloads",
			commandSpec{destructive: true},
			func(c *hooks.Context, cmd *cobra.Command, selector string) error {
				return c.Restart(cmd.Context(), selector)
			}),
		newHooksAction(paths, "apply", "Re-apply selected objects",
			commandSpec{destructive: true, idempotent: true},
			func(c *hooks.Context, cmd *cobra.Command, selector string) error {
				return c.Apply(cmd.Context(), selector)
			}),
	)
	return cmd
}

func newHooksAction(paths *config.Paths, name, short string, marks commandSpec,
	run func(*hooks.Context, *cobra.Command, string) error) *cobra.Command {
	c := &cobra.Command{
		Use:          name,
		Short:        short,
		Annotations:  marks.annotations(),
		Args:         secretsArgs(0, 0),
		SilenceUsage: true,
		RunE: func(cmd *cobra.Command, args []string) error {
			// Driven by Tilt's local_resource — there is no controlling
			// terminal. Force non-interactive so kapply (and anything else)
			// skip the /dev/tty progress UI + confirm prompts, which fail
			// with "No such device or address" here (bash: main::hooks).
			os.Setenv("LOK8S_NONINTERACTIVE", "1")
			d := ambientMainEnv(cmd, paths)
			// bash: _resolve_kubeconfig_for_domain — deploy domains follow
			// their clusterRef before any kubectl runs.
			if err := build.ResolveKubeconfigForDomain(paths, d, "", cmd.ErrOrStderr()); err != nil {
				return ErrHandled
			}
			selector, _ := cmd.Flags().GetString("selector")
			hc := &hooks.Context{
				Paths:  paths,
				Runner: execx.NewRunner(paths),
				Out:    cmd.OutOrStdout(),
				ErrOut: cmd.ErrOrStderr(),
				Domain: d,
				// The stamp check of recreate and apply compares it
				// with the lo line of the stamp.
				LoVersion: assets.Version(),
			}
			return hooksRun(run(hc, cmd, selector))
		},
	}
	c.Flags().String("selector", "", "Label selector (k=v,k2=v2)")
	return c
}
