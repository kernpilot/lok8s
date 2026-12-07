package env

import (
	"io"
	"testing"

	"github.com/kernpilot/lok8s/internal/config"
)

// lo env kustomization (the Tilt flow) builds the artifact with the lo
// version of the Context, and the build stamp records it. Without it the
// stamp records "lo dev", and each later lo deploy refuses the artifact:
// another lo built it.
func TestBuildOptionsGiveTheLoVersion(t *testing.T) {
	p := &config.Paths{}
	c := &Context{Paths: p, Domain: "d.dev", LoVersion: "9.8.7-envtest", ErrOut: io.Discard}
	o := c.buildOptions()
	if o.LoVersion != "9.8.7-envtest" {
		t.Errorf("buildOptions: LoVersion %q, want %q", o.LoVersion, "9.8.7-envtest")
	}
	if o.Paths != p || o.Domain != "d.dev" || o.Stderr != io.Discard {
		t.Errorf("buildOptions: %+v, want the paths, the domain and the stderr of the Context", o)
	}
}
