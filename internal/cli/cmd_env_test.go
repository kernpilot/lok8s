package cli

import (
	"testing"

	"github.com/spf13/cobra"

	"github.com/kernpilot/lok8s/internal/assets"
)

// lo env kustomization (the Tilt flow) builds the artifact, and the build
// stamp records the lo version that envContext gives. Without it the stamp
// records "lo dev", and each later lo deploy refuses the artifact: another
// lo built it.
func TestEnvContextGivesTheLoVersion(t *testing.T) {
	v := assets.Version()
	if v == "" || v == "dev" {
		t.Fatalf("assets.Version() is %q: the test needs the version of a build", v)
	}
	ec := envContext(&cobra.Command{}, projectPaths(t.TempDir()), "d.dev")
	if ec.LoVersion != v {
		t.Errorf("envContext: LoVersion %q, want %q (assets.Version())", ec.LoVersion, v)
	}
}
