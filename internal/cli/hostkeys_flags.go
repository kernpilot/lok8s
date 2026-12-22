package cli

// hostkeys_flags.go — the two host key opt-outs of `lo provision` and `lo
// recover`. KubeOne accepts any ssh host key of a node unless the manifest
// gives one, so the KubeOne inventory (bash _append_inventory, through the
// provider bridge) writes the pin of each host from
// clusters/<domain>/host-keys.yaml and stops on a host with no pin. These
// flags are the only way to read a key from a host that has no pin. The
// bash twins are the args of main::provision (.lok8s/libs/provision) and
// main::recover (.lok8s/libs/recover), and provision::trust_host_keys.

import (
	"io"
	"regexp"

	"github.com/spf13/cobra"

	"github.com/kernpilot/lok8s/internal/ui"
)

const (
	trustHostKeyFlag      = "trust-host-key"
	acceptNewHostKeysFlag = "accept-new-host-keys"

	trustHostKeyHelp      = "KubeOne: trust the ssh host key of a host with no pin in host-keys.yaml when its SHA256 fingerprint is the given one, and record it there: <name>=SHA256:<fingerprint> (repeatable)"
	acceptNewHostKeysHelp = "KubeOne: trust the ssh host key of each host with no pin in host-keys.yaml on first use, and record it there (for the first provision of a new cluster)"
)

// trustHostKeyRe is one --trust-host-key value: a server name of the
// descriptor and the SHA256 fingerprint of its ECDSA host key, as
// ssh-keygen -l prints it.
var trustHostKeyRe = regexp.MustCompile(`^([a-zA-Z0-9][a-zA-Z0-9._-]*)=SHA256:[A-Za-z0-9+/]{43}$`)

// bindHostKeyFlags adds --trust-host-key (repeatable) and
// --accept-new-host-keys to cmd.
func bindHostKeyFlags(cmd *cobra.Command, trust *[]string, acceptNew *bool) {
	cmd.Flags().StringArrayVar(trust, trustHostKeyFlag, nil, trustHostKeyHelp)
	cmd.Flags().BoolVar(acceptNew, acceptNewHostKeysFlag, false, acceptNewHostKeysHelp)
}

// checkTrustHostKeys checks the values of --trust-host-key before any
// change (bash: provision::trust_host_keys): each one is
// <name>=SHA256:<fingerprint>, and each name comes once. The message of a
// bad value does not repeat the value.
func checkTrustHostKeys(stderr io.Writer, values []string) error {
	seen := map[string]bool{}
	for _, v := range values {
		m := trustHostKeyRe.FindStringSubmatch(v)
		if m == nil {
			ui.ErrorTo(stderr, "--trust-host-key takes <name>=SHA256:<fingerprint>: the server name of a host of the descriptor, and the SHA256 fingerprint of its ECDSA host key (SHA256: and 43 base64 characters, as ssh-keygen -l prints it).")
			return ErrHandled
		}
		if seen[m[1]] {
			ui.ErrorTo(stderr, "--trust-host-key names %s twice.", m[1])
			return ErrHandled
		}
		seen[m[1]] = true
	}
	return nil
}
