package main

// main_hostkeys_test.go — the process-start clear of the two host key
// opt-outs of the KubeOne inventory. Only the flags of lo provision and lo
// recover set them, in the environment of the one child that runs the
// inventory. An inherited value must reach no child.

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/driver"
)

const hostKeyStub = `#!/bin/sh
printf '%s trust=%s accept=%s\n' "$(basename "$0")" "${` + driver.TrustHostKeysEnv + `-<unset>}" "${` + driver.AcceptNewHostKeysEnv + `-<unset>}" >> "${STUB_LOG}"
echo "stub v1.2.3"
`

func TestHostKeyOptOutsClearedAtProcessStart(t *testing.T) {
	proj, log := mainFixture(t)
	for _, tool := range []string{"argsh", "yq", "kustomize", "kubectl", "kind", "tilt", "docker"} {
		if err := os.WriteFile(filepath.Join(proj, ".bin", tool), []byte(hostKeyStub), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	extra := []string{driver.TrustHostKeysEnv + "=cp-0=SHA256:fdpifSZgtMA8d8oWMAKYSZY3op/bzOVByGAqb6VFBEk", driver.AcceptNewHostKeysEnv + "=1"}
	if out, errOut, err := runLoEnv(t, proj, log, "", extra, "version"); err != nil {
		t.Fatalf("lo version: %v\n%s%s", err, out, errOut)
	}
	lines := readLog(t, log)
	if len(lines) != 7 {
		t.Fatalf("want the 7 toolchain stubs started, got %d: %q", len(lines), lines)
	}
	for _, ln := range lines {
		if !strings.HasSuffix(ln, " trust=<unset> accept=<unset>") {
			t.Errorf("a child inherited a host key opt-out: %q", ln)
		}
	}
}
