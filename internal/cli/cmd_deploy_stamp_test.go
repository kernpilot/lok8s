package cli

// cmd_deploy_stamp_test.go: `lo deploy` checks the build stamp of the
// artifact (B747). Bash twin: "main::deploy refuses an artifact without a
// build stamp" in tests/unit/stamp_test.bats. The rows of the check itself
// are in internal/build/stamp_test.go.

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/kernpilot/lok8s/internal/testutil"
)

// lo deploy refuses an artifact that has no build stamp: one [error] line
// that names the date of the file, and no kubectl call. Both routes: the
// full apply and the label subset.
func TestDeployRefusesAnArtifactWithoutABuildStamp(t *testing.T) {
	for _, env := range []string{"DOMAIN_NAME", "LOK8S_DOMAIN_EXPLICIT", "KUBECONFIG", "KIND_EXPERIMENTAL_DOCKER_NETWORK"} {
		t.Setenv(env, "")
	}
	for _, args := range [][]string{
		{"deploy", "--domain", "a.dev"},
		{"deploy", "--domain", "a.dev", "-l", "app=web"},
	} {
		t.Run(strings.Join(args, " "), func(t *testing.T) {
			p := synthProject(t)
			calls := filepath.Join(t.TempDir(), "kubectl.calls")
			testutil.WriteFile(t, filepath.Join(p.Bin, "kubectl"), "#!/bin/sh\necho \"kubectl $*\" >> '"+calls+"'\n")
			if err := os.Chmod(filepath.Join(p.Bin, "kubectl"), 0o755); err != nil {
				t.Fatal(err)
			}
			artifact := filepath.Join(p.Clusters, "a.dev", "artifacts.yaml")
			testutil.WriteFile(t, artifact, "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: web\n  labels:\n    app: web\n")
			when := time.Date(2026, 10, 3, 4, 5, 6, 0, time.UTC)
			if err := os.Chtimes(artifact, when, when); err != nil {
				t.Fatal(err)
			}
			_, stderr, err := runLo(t, NewRoot(p), args...)
			if err == nil {
				t.Fatal("lo deploy passed")
			}
			want := "[error] refusing to apply a.dev: " + artifact + " has no build stamp (" + artifact + ".stamp), so lo cannot tell which checkout built it (the file is from 2026-10-03T04:05:06Z). Run 'lo build --domain a.dev', then 'lo deploy --domain a.dev' again.\n"
			if stderr != want {
				t.Errorf("stderr = %q\nwant     %q", stderr, want)
			}
			if _, err := os.Stat(calls); err == nil {
				raw, _ := os.ReadFile(calls)
				t.Errorf("kubectl ran:\n%s", raw)
			}
		})
	}
}
