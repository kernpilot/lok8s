package bootstrap

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/driver"
	"github.com/kernpilot/lok8s/internal/testutil"
)

// The tests of this file check the gate only: each one runs the Preflight
// (or a Preflight and an Apply that stops), which renders nothing, so a
// chart of helmCharts needs no helm.

// appEntry writes the kustomization of the entry ./targets/app of the
// fixture and puts that entry in place of testcni. It returns the folder of
// the entry.
func appEntry(t *testing.T, fx submoduleFixture, kustomization string) string {
	t.Helper()
	app := filepath.Join(fx.base, "clusters", "test.lok8s.dev", "targets", "app")
	testutil.WriteFile(t, filepath.Join(app, "kustomization.yaml"), kustomization)
	testutil.WriteFile(t, fx.spec, strings.Replace(mustRead(t, fx.spec), "    - testcni\n", "    - ./targets/app\n", 1))
	return app
}

// symlink makes the link link to target, and the folder of the link.
func symlink(t *testing.T, target, link string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(link), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(target, link); err != nil {
		t.Fatal(err)
	}
}

// nestedCheckout makes q, an independent checkout in the folder dir (not a
// submodule of the project), with an initialised submodule vendor/lib that
// is not at its pinned commit, and gives g the state of both. It returns
// the path of q.
func nestedCheckout(t *testing.T, g *gitStub, dir string) string {
	t.Helper()
	q := filepath.Join(dir, "q")
	if err := os.MkdirAll(filepath.Join(q, ".git"), 0o755); err != nil {
		t.Fatal(err)
	}
	lib := filepath.Join(q, "vendor", "lib")
	testutil.WriteFile(t, filepath.Join(lib, ".git"), "gitdir: x\n")
	g.repos[q] = stubRepo{ls: []string{gitlink("vendor/lib")}}
	g.repos[lib] = stubRepo{head: strings.Repeat("b", 40), super: q}
	return q
}

// preflightRefuses runs the Preflight of fx: it must stop (rc 1) with a stderr that
// ends with want, after calls git calls and nothing else.
func preflightRefuses(t *testing.T, fx submoduleFixture, want string, calls int) {
	t.Helper()
	err := fx.e.Preflight(t.Context(), "test.lok8s.dev", fx.spec)
	if err == nil || driver.ExitCode(err) != 1 {
		t.Fatalf("Preflight = %v (rc %d), want the refusal (rc 1)\n%s", err, driver.ExitCode(err), stderrOf(fx.e))
	}
	if !strings.HasSuffix(stderrOf(fx.e), want) {
		t.Errorf("stderr:\n%s\nwant it to end with:\n%s", stderrOf(fx.e), want)
	}
	assertNothingRendered(t, fx.g, calls)
}

// preflightPasses runs the Preflight of fx: it must go on with no line, after calls
// git calls and nothing else.
func preflightPasses(t *testing.T, fx submoduleFixture, calls int) {
	t.Helper()
	if err := fx.e.Preflight(t.Context(), "test.lok8s.dev", fx.spec); err != nil {
		t.Fatalf("Preflight: %v\n%s", err, stderrOf(fx.e))
	}
	if stderrOf(fx.e) != "" {
		t.Errorf("stderr:\n%s\nwant no line", stderrOf(fx.e))
	}
	assertNothingRendered(t, fx.g, calls)
}

// otherCalls is the number of git calls of a check of the fixture that also
// reads the checkout of otherCheckout or nestedCheckout: two calls on the
// way up from vendor/lib, two in that checkout and five in vendor/lib.
const otherCalls = fullCheck + 2 + 2 + 5

// lo opens a value file as the system does: a ".." after a link goes up from
// the target of the link. So the check takes the checkout of the file that
// lo reads, not of the path cleaned first. Here the folder of the domain
// holds link, a link to the folder child of a submodule of another
// checkout, and the entry reads link/../values.yaml: the values.yaml of that
// submodule. The same entry passes when link leads to a folder of the
// project.
func TestTheCheckTakesAValueFileAsTheSystemOpensIt(t *testing.T) {
	const entry = `testcni: {valueFiles: ["link/../values.yaml"]}`
	t.Run("a link into a submodule of another checkout", func(t *testing.T) {
		fx := submoduleEngine(t, "KubeOne", entry)
		fx.g.repos = pinnedRepos(fx.base)
		other := otherCheckout(t, fx.g)
		lib := filepath.Join(other, "vendor", "lib")
		testutil.WriteFile(t, filepath.Join(lib, "values.yaml"), "a: 1\n")
		testutil.WriteFile(t, filepath.Join(lib, "child", "keep.yaml"), "b: 2\n")
		symlink(t, filepath.Join(lib, "child"), filepath.Join(fx.base, "clusters", "test.lok8s.dev", "link"))
		preflightRefuses(t, fx, libOff(t, fx.base, other), otherCalls)
	})
	t.Run("a link into the project", func(t *testing.T) {
		fx := submoduleEngine(t, "KubeOne", entry)
		fx.g.repos = pinnedRepos(fx.base)
		domain := filepath.Join(fx.base, "clusters", "test.lok8s.dev")
		testutil.WriteFile(t, filepath.Join(domain, "values.yaml"), "a: 1\n")
		testutil.WriteFile(t, filepath.Join(domain, "sub", "keep.yaml"), "b: 2\n")
		symlink(t, filepath.Join(domain, "sub"), filepath.Join(domain, "link"))
		preflightPasses(t, fx, fullCheck)
	})
}

// kustomize loads a file only from inside the root of the kustomization
// that names it, but that root can hold another checkout: here q, an
// independent repository in the folder of the entry (not a submodule of
// the project), whose submodule vendor/lib is not at its pinned commit. The
// check takes the checkout of each file that kustomize loads, not of the
// root. The same files in a folder of the project pass.
func TestTheCheckTakesTheCheckoutOfEachFileThatKustomizeLoads(t *testing.T) {
	for _, tc := range []struct{ name, kustomization, file string }{
		{"a files source of configMapGenerator", "configMapGenerator:\n  - name: cfg\n    files:\n      - cfg.txt=%s\n", "config.txt"},
		{"an envs item of secretGenerator", "secretGenerator:\n  - name: s\n    envs:\n      - %s\n", "app.env"},
		{"the path of a patch", "patches:\n  - path: %s\n", "patch.yaml"},
		{"a file in resources", "resources:\n  - %s\n", "cm.yaml"},
		{"openapi.path", "openapi:\n  path: %s\n", "schema.json"},
		{"the path of a replacement", "replacements:\n  - path: %s\n", "replacement.yaml"},
		{"the path of an inline PatchTransformer config", "transformers:\n  - |\n    apiVersion: builtin\n    kind: PatchTransformer\n    metadata:\n      name: p\n    path: %s\n", "patch.yaml"},
	} {
		t.Run(tc.name+" in a nested checkout", func(t *testing.T) {
			fx := submoduleEngine(t, "KubeOne")
			fx.g.repos = pinnedRepos(fx.base)
			app := filepath.Join(fx.base, "clusters", "test.lok8s.dev", "targets", "app")
			q := nestedCheckout(t, fx.g, app)
			testutil.WriteFile(t, filepath.Join(q, "vendor", "lib", tc.file), "a: 1\n")
			appEntry(t, fx, fmt.Sprintf(tc.kustomization, "q/vendor/lib/"+tc.file))
			want := "[error] bootstrap: submodule clusters/test.lok8s.dev/targets/app/q/vendor/lib: not at the pinned commit\n" + refusal(1, q)
			preflightRefuses(t, fx, want, otherCalls)
		})
		t.Run(tc.name+" in a folder of the project", func(t *testing.T) {
			fx := submoduleEngine(t, "KubeOne")
			fx.g.repos = pinnedRepos(fx.base)
			app := filepath.Join(fx.base, "clusters", "test.lok8s.dev", "targets", "app")
			testutil.WriteFile(t, filepath.Join(app, "local", tc.file), "a: 1\n")
			appEntry(t, fx, fmt.Sprintf(tc.kustomization, "local/"+tc.file))
			preflightPasses(t, fx, fullCheck)
		})
	}
}

// A path field with the wrong type stops the walk: lo does not pass what it
// could not read. The line names the entry, the kustomization file and the
// field.
func TestAPathFieldWithTheWrongTypeStopsTheCheck(t *testing.T) {
	for _, tc := range []struct{ kustomization, field string }{
		{"patches:\n  - path: 1\n", "patches[].path"},
		{"patches:\n  - patch.yaml\n", "patches"},
		{"configMapGenerator:\n  - name: cfg\n    files: a.txt\n", "configMapGenerator[].files"},
		{"openapi: schema.json\n", "openapi"},
		{"helmCharts:\n  - name: [app]\n", "helmCharts[].name"},
		{"openapi:\n  path: [a]\n", "openapi.path"},
		{"secretGenerator:\n  - name: s\n    envs: [[a]]\n", "secretGenerator[].envs"},
		{"helmGlobals:\n  chartHome: true\n", "helmGlobals.chartHome"},
		{"helmChartInflationGenerator:\n  - chartName: app\n    chartHome: 1\n", "helmChartInflationGenerator[].chartHome"},
		{"replacements:\n  - path: {a: b}\n", "replacements[].path"},
		{"transformers:\n  - |\n    kind: PatchTransformer\n    path: [a]\n", "transformers[].path"},
		{"resources: a\nopenapi: b\n", "resources"},
	} {
		t.Run(tc.field, func(t *testing.T) {
			fx := submoduleEngine(t, "KubeOne")
			fx.g.repos = pinnedRepos(fx.base)
			app := appEntry(t, fx, tc.kustomization)
			err := fx.e.Preflight(t.Context(), "test.lok8s.dev", fx.spec)
			if err == nil || driver.ExitCode(err) != 1 {
				t.Fatalf("Preflight = %v (rc %d), want the refusal (rc 1)", err, driver.ExitCode(err))
			}
			why := "the entry './targets/app' reads '" + filepath.Join(app, "kustomization.yaml") + "', and lo cannot parse its field " + tc.field
			want := "[error] bootstrap: lo cannot check the submodules (" + why + "), so it stops before the render. To render them as they are on disk, pass --allow-unpinned-submodules\n"
			if stderrOf(fx.e) != want {
				t.Errorf("stderr:\n%s\nwant:\n%s", stderrOf(fx.e), want)
			}
			assertNothingRendered(t, fx.g, 0)
		})
	}
}

// The helm generator of kustomize reads the folder of each chart under the
// chart home (charts/<name>, or charts/<name>-<version>/<name> when the
// chart sets a version and a repo), and the loader of helm follows each
// link in a chart folder. The check takes the checkout of the chart folder
// and of the target of each link. A link inside the checkout of the
// project passes. Core lo and the bash render pass --enable-alpha-plugins,
// which turns the helm generator on, as lo-full does in-process; these
// tests run the gate only.
func TestTheCheckFollowsTheChartsOfHelmChartsAndTheLinksInThem(t *testing.T) {
	const chartYAML = "apiVersion: v2\nname: app\nversion: 1.0.0\n"
	for _, tc := range []struct {
		name, kustomization string
		// setup makes the chart for the folder app of the entry; lib is the
		// submodule vendor/lib of the other checkout.
		setup func(t *testing.T, app, lib string)
	}{
		{"a chart folder that is a link into a submodule of another checkout", "helmCharts:\n  - name: app\n", func(t *testing.T, app, lib string) {
			testutil.WriteFile(t, filepath.Join(lib, "chart", "Chart.yaml"), chartYAML)
			symlink(t, filepath.Join(lib, "chart"), filepath.Join(app, "charts", "app"))
		}},
		{"the folder of a chart with a version and a repo", "helmCharts:\n  - name: app\n    version: 1.0.0\n    repo: https://charts.example.com\n", func(t *testing.T, app, lib string) {
			testutil.WriteFile(t, filepath.Join(lib, "chart", "Chart.yaml"), chartYAML)
			symlink(t, filepath.Join(lib, "chart"), filepath.Join(app, "charts", "app-1.0.0", "app"))
		}},
		{"a chart under helmGlobals.chartHome", "helmGlobals:\n  chartHome: vendored\nhelmCharts:\n  - name: app\n", func(t *testing.T, app, lib string) {
			testutil.WriteFile(t, filepath.Join(lib, "chart", "Chart.yaml"), chartYAML)
			symlink(t, filepath.Join(lib, "chart"), filepath.Join(app, "vendored", "app"))
		}},
		{"a link in a chart folder into a submodule of another checkout", "helmCharts:\n  - name: app\n", func(t *testing.T, app, lib string) {
			testutil.WriteFile(t, filepath.Join(app, "charts", "app", "Chart.yaml"), chartYAML)
			testutil.WriteFile(t, filepath.Join(lib, "deployment.yaml"), "kind: Deployment\n")
			symlink(t, filepath.Join(lib, "deployment.yaml"), filepath.Join(app, "charts", "app", "templates", "deployment.yaml"))
		}},
		{"a link in the local chart of a ChartRenderer", "generators:\n  - |\n    apiVersion: khelm.mgoltzsche.github.com/v2\n    kind: ChartRenderer\n    metadata:\n      name: app\n    chart: ./local\n", func(t *testing.T, app, lib string) {
			testutil.WriteFile(t, filepath.Join(app, "local", "Chart.yaml"), chartYAML)
			testutil.WriteFile(t, filepath.Join(lib, "deployment.yaml"), "kind: Deployment\n")
			symlink(t, filepath.Join(lib, "deployment.yaml"), filepath.Join(app, "local", "templates", "deployment.yaml"))
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			fx := submoduleEngine(t, "KubeOne")
			fx.g.repos = pinnedRepos(fx.base)
			other := otherCheckout(t, fx.g)
			app := appEntry(t, fx, tc.kustomization)
			tc.setup(t, app, filepath.Join(other, "vendor", "lib"))
			preflightRefuses(t, fx, libOff(t, fx.base, other), otherCalls)
		})
	}
	t.Run("a link in a chart folder into the project", func(t *testing.T) {
		fx := submoduleEngine(t, "KubeOne")
		fx.g.repos = pinnedRepos(fx.base)
		app := appEntry(t, fx, "helmCharts:\n  - name: app\n")
		testutil.WriteFile(t, filepath.Join(app, "charts", "app", "Chart.yaml"), chartYAML)
		shared := filepath.Join(fx.base, "shared", "deployment.yaml")
		testutil.WriteFile(t, shared, "kind: Deployment\n")
		symlink(t, shared, filepath.Join(app, "charts", "app", "templates", "deployment.yaml"))
		// A link to a folder above it does not make the walk loop.
		symlink(t, filepath.Join(app, "charts"), filepath.Join(app, "charts", "app", "loop"))
		preflightPasses(t, fx, fullCheck)
	})
}

// The state that the apply compares with the state of the Preflight holds
// everything that its decision depends on, and the decision always runs.
// A Preflight on a kind cluster only warns; an apply on a domain that is
// not a kind cluster, with the same submodules off, stops. A Preflight with
// --allow-unpinned-submodules, then an apply of the same domain without
// it, stops too. (The same domain twice prints its lines once:
// TestTheApplyAfterAPreflightChecksAgainAndPrintsNoLineTwice.)
func TestTheApplyDecidesAgainWhenTheDomainTheKindOrTheFlagChanged(t *testing.T) {
	t.Run("a kind domain, then a domain that is not a kind cluster", func(t *testing.T) {
		fx := submoduleEngine(t, "KubeOne")
		kindSpec := filepath.Join(fx.e.Paths.Clusters, "kind.lok8s.dev", "cluster.lok8s.yaml")
		testutil.WriteFile(t, kindSpec, strings.Replace(mustRead(t, fx.spec), "kind: KubeOne\n", "kind: Lo\n", 1))
		if err := fx.e.Preflight(t.Context(), "kind.lok8s.dev", kindSpec); err != nil {
			t.Fatalf("Preflight: %v", err)
		}
		if !strings.Contains(stderrOf(fx.e), "(a kind cluster)\n") {
			t.Fatalf("the Preflight of the kind domain did not warn:\n%s", stderrOf(fx.e))
		}
		err := fx.e.Apply(t.Context(), "test.lok8s.dev", fx.spec, fx.kc)
		if err == nil || driver.ExitCode(err) != 1 {
			t.Fatalf("Apply = %v (rc %d), want the refusal (rc 1)", err, driver.ExitCode(err))
		}
		if want := tagLines("[error]", offLines) + refusal(2, fx.base); !strings.HasSuffix(stderrOf(fx.e), want) {
			t.Errorf("stderr:\n%s\nwant it to end with:\n%s", stderrOf(fx.e), want)
		}
		assertNothingRendered(t, fx.g, 2*fullCheck)
	})
	t.Run("the flag, then no flag", func(t *testing.T) {
		fx := submoduleEngine(t, "KubeOne")
		fx.e.Options.AllowUnpinnedSubmodules = true
		if err := fx.e.Preflight(t.Context(), "test.lok8s.dev", fx.spec); err != nil {
			t.Fatalf("Preflight: %v", err)
		}
		fx.e.Options.AllowUnpinnedSubmodules = false
		err := fx.e.Apply(t.Context(), "test.lok8s.dev", fx.spec, fx.kc)
		if err == nil || driver.ExitCode(err) != 1 {
			t.Fatalf("Apply = %v (rc %d), want the refusal (rc 1)", err, driver.ExitCode(err))
		}
		if want := tagLines("[error]", offLines) + refusal(2, fx.base); !strings.HasSuffix(stderrOf(fx.e), want) {
			t.Errorf("stderr:\n%s\nwant it to end with:\n%s", stderrOf(fx.e), want)
		}
		assertNothingRendered(t, fx.g, 2*fullCheck)
	})
	// The flag in both, and the same submodules off, but another domain:
	// the apply prints its [warn] lines again.
	t.Run("another domain, both with the flag", func(t *testing.T) {
		fx := submoduleEngine(t, "KubeOne")
		fx.e.Options.AllowUnpinnedSubmodules = true
		otherSpec := filepath.Join(fx.e.Paths.Clusters, "other.lok8s.dev", "cluster.lok8s.yaml")
		testutil.WriteFile(t, otherSpec, mustRead(t, fx.spec))
		if err := fx.e.Preflight(t.Context(), "other.lok8s.dev", otherSpec); err != nil {
			t.Fatalf("Preflight: %v", err)
		}
		if err := fx.e.Apply(t.Context(), "test.lok8s.dev", fx.spec, fx.kc); err != nil {
			t.Fatalf("Apply: %v", err)
		}
		if n := strings.Count(stderrOf(fx.e), "[warn] bootstrap: submodule lib:"); n != 2 {
			t.Errorf("the Apply did not print its line again: %d lines of lib, want 2:\n%s", n, stderrOf(fx.e))
		}
	})
}
