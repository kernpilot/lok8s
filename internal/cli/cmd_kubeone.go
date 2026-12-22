package cli

// lo kubeone host-keys capture|forget — Go only, no twin in the frozen tree.
//
// KubeOne accepts any ssh host key of a node unless the manifest gives one
// (hosts[].sshHostPublicKey). The KubeOne inventory (bash _append_inventory,
// both implementations) writes the pin of each host from
// clusters/<domain>/host-keys.yaml and stops on a host with no pin. capture
// fills that file for a running cluster: one short read-only pod per Node
// reads the host's ECDSA public key file, and the key comes back in the
// pod status (internal/driver/kubeone/capture.go). forget removes a pin, the
// first step of the refresh of a rebuilt host.

import (
	"context"
	"errors"
	"path/filepath"

	"github.com/spf13/cobra"

	"github.com/kernpilot/lok8s/internal/config"
	"github.com/kernpilot/lok8s/internal/driver"
	"github.com/kernpilot/lok8s/internal/driver/kubeone"
	"github.com/kernpilot/lok8s/internal/fsutil"
	"github.com/kernpilot/lok8s/internal/interrupt"
	"github.com/kernpilot/lok8s/internal/provider/bridge"
	"github.com/kernpilot/lok8s/internal/provision"
	"github.com/kernpilot/lok8s/internal/ui"
)

// hostKeyDeclared reads the server names of the descriptor (bash
// kubeone::declared_hosts through the provider bridge). A test replaces it.
var hostKeyDeclared = func(ctx context.Context, loader *bridge.Loader, configFile string) ([]string, error) {
	return loader.KubeoneDeclaredHosts(ctx, configFile)
}

func newKubeoneCommand(paths *config.Paths) *cobra.Command {
	cmd := &cobra.Command{
		Use:          "kubeone",
		Short:        "KubeOne helpers: the pinned ssh host keys of the hosts",
		GroupID:      groupConfigure,
		Args:         cobra.NoArgs,
		SilenceUsage: true,
		RunE: func(cmd *cobra.Command, args []string) error {
			return cmd.Help()
		},
	}
	hk := &cobra.Command{
		Use:          "host-keys",
		Short:        "Pin the ssh host keys in clusters/<domain>/host-keys.yaml",
		Args:         cobra.NoArgs,
		SilenceUsage: true,
		RunE: func(cmd *cobra.Command, args []string) error {
			return cmd.Help()
		},
	}
	hk.AddCommand(newKubeoneHostKeysCaptureCommand(paths), newKubeoneHostKeysForgetCommand(paths))
	cmd.AddCommand(hk)
	return cmd
}

// kubeoneDomain resolves the domain and checks that it is a KubeOne cluster
// domain. It returns the spec file.
func kubeoneDomain(cmd *cobra.Command, paths *config.Paths) (string, string, error) {
	stderr := cmd.ErrOrStderr()
	d := ambientMainEnv(cmd, paths)
	spec, err := provision.ResolveSpec(paths, d, stderr)
	if err != nil {
		return "", "", ErrHandled
	}
	if spec.Kind != provision.SpecKindCluster {
		ui.ErrorTo(stderr, "kubeone host-keys: %s is a deployment domain; its hosts belong to the cluster domain of its clusterRef.", d)
		return "", "", ErrHandled
	}
	kind, err := provision.ReadKind(spec.File, stderr)
	if err != nil {
		return "", "", ErrHandled
	}
	if kind != kubeone.Name {
		ui.ErrorTo(stderr, "kubeone host-keys: %s is a %s cluster, not a KubeOne cluster.", d, kind)
		return "", "", ErrHandled
	}
	return d, spec.File, nil
}

func newKubeoneHostKeysCaptureCommand(paths *config.Paths) *cobra.Command {
	var nodes []string
	cmd := &cobra.Command{
		Use:   "capture",
		Short: "Read and pin the host key of each Node (Kubernetes API)",
		Long: `Read the ECDSA host key (` + kubeone.HostKeyPubFile + `) of each host of the
descriptor that is a Ready Node, and pin it in clusters/<domain>/host-keys.yaml.

For each Node, lo creates one short pod in kube-system, bound to the Node by
nodeName: user nobody, no service account token, a read-only root file
system, no capability, the image by digest, and one read-only hostPath
volume (the public key file). The key comes back in the termination message
of the pod (the pod status, which the kubelet writes), never in its log. lo
deletes the pods when it ends, also on an error or a signal.

lo prints the SHA256 fingerprint of each host. Compare it with the console of
the host, then commit host-keys.yaml. lo never replaces a pin: a Node that
reports another key stops the run, and nothing is written.`,
		Args:         argshNoArgs,
		SilenceUsage: true,
		RunE: func(cmd *cobra.Command, args []string) error {
			stdout, stderr := cmd.OutOrStdout(), cmd.ErrOrStderr()
			d, specFile, err := kubeoneDomain(cmd, paths)
			if err != nil {
				return err
			}
			runner := newRunner(paths)
			kc, err := kubeone.New(&driver.Deps{Paths: paths, Runner: runner, Stderr: stderr}).Kubeconfig(cmd.Context(), d)
			if err != nil {
				return err
			}
			if !fsutil.FileExists(kc) {
				ui.ErrorTo(stderr, "kubeone host-keys: no kubeconfig at %s. The capture reads the hosts through the cluster: run it on a cluster that lo provision made.", kc)
				return ErrHandled
			}
			configFile, cleanup, err := provision.WriteProviderConfig(specFile, stderr)
			if err != nil {
				return ErrHandled
			}
			if cleanup != nil {
				defer cleanup()
			}
			loader := &bridge.Loader{Paths: paths, Runner: runner, Stdout: stdout, Stderr: stderr}
			declared, err := hostKeyDeclared(cmd.Context(), loader, configFile)
			if err != nil {
				ui.ErrorTo(stderr, "kubeone host-keys: cannot read the servers of the descriptor of %s: %v", d, err)
				return ErrHandled
			}
			// A SIGHUP ends the run like SIGINT and SIGTERM: the capture
			// pods are deleted before lo ends (interrupt.Exit).
			ctx, stopHangup := interrupt.CatchHangup(cmd.Context())
			defer stopHangup()
			c := &kubeone.HostKeyCapture{Runner: runner, Kubeconfig: kc, Stderr: stderr}
			err = c.Run(ctx, stdout, kubeone.CaptureRequest{
				File:     kubeone.HostKeysPath(paths.Clusters, d),
				Domain:   d,
				Declared: declared,
				Only:     nodes,
			})
			if errors.Is(err, kubeone.ErrCaptureRefused) {
				return ErrHandled
			}
			return err
		},
	}
	cmd.Flags().StringArrayVar(&nodes, "node", nil, "Capture only this host (a server name of the descriptor that is a Ready Node; repeatable). Without it: each such host, and a warning for each other one")
	return cmd
}

func newKubeoneHostKeysForgetCommand(paths *config.Paths) *cobra.Command {
	cmd := &cobra.Command{
		Use:   "forget <name>...",
		Short: "Remove the pin of a host (the first step after a rebuild)",
		Long: `Remove the pin of each named host from clusters/<domain>/host-keys.yaml.

A rebuilt host has a new ssh host key, and its pin then stops lo provision and
KubeOne. Check the host first. Then forget its pin, and pin the new key: with
lo kubeone host-keys capture --node <name> when the host is a Ready Node, or
with lo provision --trust-host-key <name>=SHA256:<fingerprint> (the
fingerprint from the console of the provider) for a host that must join
first. Commit host-keys.yaml.`,
		Args:         cobra.MinimumNArgs(1),
		SilenceUsage: true,
		RunE: func(cmd *cobra.Command, args []string) error {
			d, _, err := kubeoneDomain(cmd, paths)
			if err != nil {
				return err
			}
			file := filepath.Join(paths.Clusters, d, kubeone.HostKeysFile)
			if err := kubeone.Forget(cmd.Context(), cmd.OutOrStdout(), cmd.ErrOrStderr(), file, args); err != nil {
				return ErrHandled
			}
			return nil
		},
	}
	return cmd
}
