package bootstrap

import (
	"fmt"
	"maps"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/config"
	"github.com/kernpilot/lok8s/internal/driver"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/testutil"
	"github.com/kernpilot/lok8s/internal/yqsem"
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
// reads the checkout of otherCheckout: two calls on the way up from
// vendor/lib, two in that checkout and five in vendor/lib. nestedCalls is
// the same for nestedCheckout in a root folder: the walk of the folder finds
// q and vendor/lib, so the way up also starts at q (one more call).
var (
	otherCalls  = fullCheck + 2 + 2 + 5
	nestedCalls = otherCalls + 1
)

// lo opens a value file as the system does: a ".." after a link goes up from
// the target of the link. So the check takes the checkout of the file that
// lo reads, not of the path cleaned first. Here the folder vals of the
// project (no root folder: no walk reaches it) holds link, a link to the
// folder child of a submodule of another checkout, and the entry reads
// ../../vals/link/../values.yaml: the values.yaml of that submodule. The
// same entry passes when link leads to a folder of the project.
func TestTheCheckTakesAValueFileAsTheSystemOpensIt(t *testing.T) {
	const entry = `testcni: {valueFiles: ["../../vals/link/../values.yaml"]}`
	t.Run("a link into a submodule of another checkout", func(t *testing.T) {
		fx := submoduleEngine(t, "KubeOne", entry)
		fx.g.repos = pinnedRepos(fx.base)
		other := otherCheckout(t, fx.g)
		lib := filepath.Join(other, "vendor", "lib")
		testutil.WriteFile(t, filepath.Join(lib, "values.yaml"), "a: 1\n")
		testutil.WriteFile(t, filepath.Join(lib, "child", "keep.yaml"), "b: 2\n")
		symlink(t, filepath.Join(lib, "child"), filepath.Join(fx.base, "vals", "link"))
		preflightRefuses(t, fx, libOff(t, fx.base, other), otherCalls)
	})
	t.Run("a link into the project", func(t *testing.T) {
		fx := submoduleEngine(t, "KubeOne", entry)
		fx.g.repos = pinnedRepos(fx.base)
		vals := filepath.Join(fx.base, "vals")
		testutil.WriteFile(t, filepath.Join(vals, "values.yaml"), "a: 1\n")
		testutil.WriteFile(t, filepath.Join(vals, "sub", "keep.yaml"), "b: 2\n")
		symlink(t, filepath.Join(vals, "sub"), filepath.Join(vals, "link"))
		preflightPasses(t, fx, fullCheck)
	})
}

// lo stacks the values of a chart entry itself: it opens each valueFiles
// element of chart.yaml, a relative path after the entry folder as text,
// an absolute path as it is, then as the system opens it. Such a file can
// be outside the entry folder, where the walk of the folder does not reach
// it. Here chart.yaml of the chart entry testcni lists the values.yaml of a
// submodule of another checkout: with a ../ path, with an absolute path,
// and through link/../ where link (in the folder vals of the project, in no
// root folder) leads to the folder child of that submodule. The last case
// also has a kustomization with chart.yaml as its generator: khelm cleans
// the path first (vals/values.yaml, not on disk), so only the read of lo
// reaches the submodule. The same list passes when the file is in the
// project.
func TestTheCheckTakesTheValueFilesThatChartYAMLLists(t *testing.T) {
	// chartLists writes chart.yaml of testcni with values.yaml and then
	// files in its valueFiles, and returns the physical folder of testcni.
	chartLists := func(t *testing.T, fx submoduleFixture, files ...string) string {
		t.Helper()
		var b strings.Builder
		b.WriteString("apiVersion: khelm.mgoltzsche.github.com/v2\nkind: ChartRenderer\nmetadata:\n  name: testcni\nvalueFiles:\n  - values.yaml\n")
		for _, f := range files {
			b.WriteString("  - " + f + "\n")
		}
		testutil.WriteFile(t, filepath.Join(fx.e.Paths.Lok8s, "addons", "testcni", "chart.yaml"), b.String())
		return filepath.Join(fx.base, ".lok8s", "addons", "testcni")
	}
	// offLib is the fixture with the other checkout, and the values.yaml
	// and child folder of its submodule vendor/lib.
	offLib := func(t *testing.T) (submoduleFixture, string, string) {
		t.Helper()
		fx := submoduleEngine(t, "KubeOne")
		fx.g.repos = pinnedRepos(fx.base)
		other := otherCheckout(t, fx.g)
		lib := filepath.Join(other, "vendor", "lib")
		testutil.WriteFile(t, filepath.Join(lib, "values.yaml"), "a: 1\n")
		testutil.WriteFile(t, filepath.Join(lib, "child", "keep.yaml"), "b: 2\n")
		return fx, other, lib
	}
	t.Run("a ../ path into a submodule of another checkout", func(t *testing.T) {
		fx, other, lib := offLib(t)
		dir := filepath.Join(fx.base, ".lok8s", "addons", "testcni")
		rel, err := filepath.Rel(dir, filepath.Join(lib, "values.yaml"))
		if err != nil || !strings.HasPrefix(rel, "../") {
			t.Fatalf("the path %q (%v) is not a ../ path", rel, err)
		}
		chartLists(t, fx, rel)
		preflightRefuses(t, fx, libOff(t, fx.base, other), otherCalls)
	})
	t.Run("an absolute path into a submodule of another checkout", func(t *testing.T) {
		fx, other, lib := offLib(t)
		chartLists(t, fx, filepath.Join(lib, "values.yaml"))
		preflightRefuses(t, fx, libOff(t, fx.base, other), otherCalls)
	})
	t.Run("a link before .. into a submodule of another checkout, chart.yaml a generator", func(t *testing.T) {
		fx, other, lib := offLib(t)
		symlink(t, filepath.Join(lib, "child"), filepath.Join(fx.base, "vals", "link"))
		dir := chartLists(t, fx, "../../../vals/link/../values.yaml")
		testutil.WriteFile(t, filepath.Join(dir, "kustomization.yaml"), "generators:\n  - chart.yaml\n")
		preflightRefuses(t, fx, libOff(t, fx.base, other), otherCalls)
	})
	t.Run("a file in the project", func(t *testing.T) {
		fx := submoduleEngine(t, "KubeOne")
		fx.g.repos = pinnedRepos(fx.base)
		vals := filepath.Join(fx.base, "vals")
		testutil.WriteFile(t, filepath.Join(vals, "values.yaml"), "a: 1\n")
		testutil.WriteFile(t, filepath.Join(vals, "sub", "keep.yaml"), "b: 2\n")
		symlink(t, filepath.Join(vals, "sub"), filepath.Join(vals, "link"))
		dir := chartLists(t, fx, "../../../vals/values.yaml", filepath.Join(vals, "values.yaml"), "../../../vals/link/../values.yaml")
		testutil.WriteFile(t, filepath.Join(dir, "kustomization.yaml"), "generators:\n  - chart.yaml\n")
		preflightPasses(t, fx, fullCheck)
	})
}

// The folder of an entry has two paths: the path cleaned first, and the
// path as the system opens it. The check reads chart.yaml in both folders.
// Here the entry ./dirlink/../app has a link before "..": dirlink, in the
// folder of the domain, leads to the folder vals/deep of the project.
// Cleaned first, the entry folder is app in the folder of the domain; as
// the system opens it, the entry folder is vals/app. In each case the
// chart.yaml of one of the two folders lists the values.yaml of a
// submodule of another checkout, and the chart.yaml of the other folder
// does not. The kustomization of each folder does not name chart.yaml, so
// only the read of chart.yaml by lo reaches the submodule. The bash twin is
// "bootstrap::preflight: the check reads chart.yaml in both paths of the
// entry folder".
func TestTheCheckReadsChartYAMLInBothPathsOfTheEntryFolder(t *testing.T) {
	for _, tc := range []struct {
		name     string
		physical bool
	}{
		{"the entry folder cleaned first", false},
		{"the entry folder as the system opens it", true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			fx := submoduleEngine(t, "KubeOne", "./dirlink/../app")
			fx.g.repos = pinnedRepos(fx.base)
			other := otherCheckout(t, fx.g)
			off := filepath.Join(other, "vendor", "lib", "values.yaml")
			testutil.WriteFile(t, off, "a: 1\n")
			domain := filepath.Join(fx.base, "clusters", "test.lok8s.dev")
			vals := filepath.Join(fx.base, "vals")
			testutil.WriteFile(t, filepath.Join(vals, "deep", "keep.yaml"), "b: 2\n")
			symlink(t, filepath.Join(vals, "deep"), filepath.Join(domain, "dirlink"))
			for _, dir := range []string{filepath.Join(domain, "app"), filepath.Join(vals, "app")} {
				chart := "apiVersion: khelm.mgoltzsche.github.com/v2\nkind: ChartRenderer\nmetadata:\n  name: app\nvalueFiles:\n  - values.yaml\n"
				if (dir == filepath.Join(vals, "app")) == tc.physical {
					chart += "  - " + off + "\n"
				}
				testutil.WriteFile(t, filepath.Join(dir, "chart.yaml"), chart)
				testutil.WriteFile(t, filepath.Join(dir, "values.yaml"), "a: 1\n")
				testutil.WriteFile(t, filepath.Join(dir, "kustomization.yaml"), "resources: []\n")
			}
			preflightRefuses(t, fx, libOff(t, fx.base, other), otherCalls)
		})
	}
}

// A chart.yaml with a form that the form check refuses stops the walk
// before it reads its valueFiles: the readers can read such a file in other
// ways. Here the flow mapping of chart.yaml has a byte order mark before
// the key valueFiles: yaml.v3 reads the key valueFiles (and the path in
// another folder), yq reads another key. The line names the entry,
// chart.yaml and the form, and the check makes no git call. The walk reads
// chart.yaml as a generator of the kustomization (the path as the system
// opens it), and as the chart.yaml of the entry folder (the path cleaned
// first). An explicit key (?valueFiles) in the flow mapping stops the walk
// too: the readers do not agree on that key (YAML that lo cannot read). The
// line is the same when khelm renders the chart in place (no own values
// file) and when lo stacks its values (a values.yaml in the entry folder):
// it says that lo cannot list the files that the chart reads, not that lo
// does not stack the file. The bash twin is "bootstrap::preflight: a
// chart.yaml with a form that the walk cannot read stops the check".
func TestAChartYAMLWithAFormThatTheWalkCannotReadStopsTheCheck(t *testing.T) {
	const chart = "{apiVersion: khelm.mgoltzsche.github.com/v2, kind: ChartRenderer,\n\xef\xbb\xbfvalueFiles: [/outside/vendor/lib/values.yaml]}\n"
	const explicit = "{apiVersion: khelm.mgoltzsche.github.com/v2, kind: ChartRenderer,\n?valueFiles: [/outside/vendor/lib/values.yaml]}\n"
	for _, form := range []struct{ name, chart, text string }{
		{"bom", chart, yqsem.FormBOM},
		{"explicit key", explicit, yqsem.FormUnreadable},
	} {
		for _, tc := range []struct {
			name, kustomization string
		}{
			{"chart.yaml a generator", "generators:\n  - chart.yaml\n"},
			{"chart.yaml of the entry folder", "resources: []\n"},
		} {
			for _, stacked := range []bool{false, true} {
				name := form.name + " " + tc.name + " in place"
				if stacked {
					name = form.name + " " + tc.name + " stacked"
				}
				t.Run(name, func(t *testing.T) {
					fx := submoduleEngine(t, "KubeOne")
					fx.g.repos = pinnedRepos(fx.base)
					app := appEntry(t, fx, tc.kustomization)
					testutil.WriteFile(t, filepath.Join(app, "chart.yaml"), form.chart)
					if stacked {
						testutil.WriteFile(t, filepath.Join(app, "values.yaml"), "a: 1\n")
					}
					file := filepath.Join(app, "chart.yaml")
					if tc.kustomization == "resources: []\n" {
						file = filepath.Join(fx.e.Paths.Clusters, "test.lok8s.dev", "targets", "app", "chart.yaml")
					}
					err := fx.e.Preflight(t.Context(), "test.lok8s.dev", fx.spec)
					if err == nil || driver.ExitCode(err) != 1 {
						t.Fatalf("Preflight = %v (rc %d), want the refusal (rc 1)", err, driver.ExitCode(err))
					}
					why := "the entry './targets/app' reads '" + file + "', and it holds " + form.text + ", so lo cannot list the files that the chart reads"
					want := "[error] bootstrap: lo cannot check the submodules (" + why + "), so it stops before the render. To render them as they are on disk, pass --allow-unpinned-submodules\n"
					if stderrOf(fx.e) != want {
						t.Errorf("stderr:\n%s\nwant:\n%s", stderrOf(fx.e), want)
					}
					assertNothingRendered(t, fx.g, 0)
				})
			}
		}
	}
}

// kustomize loads a file only from inside the root of the kustomization
// that names it, but that root can hold another checkout: here q, an
// independent repository in the folder of the entry (not a submodule of
// the project), whose submodule vendor/lib is not at its pinned commit. The
// walk of the root finds q and vendor/lib, and the check also takes the
// checkout of each file that kustomize loads. The same files in a folder of
// the project pass.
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
			preflightRefuses(t, fx, want, nestedCalls)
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
// and of the target of each link. Each chart here is outside the folder of
// the entry and of the domain (the chart home is ../../../../charts, the
// folder charts of the project), so only the walk of the chart reaches it.
// A link inside the checkout of the project passes. Core lo and the bash
// render pass --enable-alpha-plugins, which turns the helm generator on,
// as lo-full does in-process; these tests run the gate only.
func TestTheCheckFollowsTheChartsOfHelmChartsAndTheLinksInThem(t *testing.T) {
	const (
		chartYAML = "apiVersion: v2\nname: app\nversion: 1.0.0\n"
		home      = "helmGlobals:\n  chartHome: ../../../../charts\n"
	)
	for _, tc := range []struct {
		name, kustomization string
		// setup makes the chart in the project base; lib is the submodule
		// vendor/lib of the other checkout.
		setup func(t *testing.T, base, lib string)
	}{
		{"a chart folder that is a link into a submodule of another checkout", home + "helmCharts:\n  - name: app\n", func(t *testing.T, base, lib string) {
			testutil.WriteFile(t, filepath.Join(lib, "chart", "Chart.yaml"), chartYAML)
			symlink(t, filepath.Join(lib, "chart"), filepath.Join(base, "charts", "app"))
		}},
		{"the folder of a chart with a version and a repo", home + "helmCharts:\n  - name: app\n    version: 1.0.0\n    repo: https://charts.example.com\n", func(t *testing.T, base, lib string) {
			testutil.WriteFile(t, filepath.Join(lib, "chart", "Chart.yaml"), chartYAML)
			symlink(t, filepath.Join(lib, "chart"), filepath.Join(base, "charts", "app-1.0.0", "app"))
		}},
		{"a chart under the chartHome of a HelmChartInflationGenerator config", "generators:\n  - |\n    apiVersion: builtin\n    kind: HelmChartInflationGenerator\n    metadata:\n      name: app\n    chartHome: ../../../../vendored\n    name: app\n", func(t *testing.T, base, lib string) {
			testutil.WriteFile(t, filepath.Join(lib, "chart", "Chart.yaml"), chartYAML)
			symlink(t, filepath.Join(lib, "chart"), filepath.Join(base, "vendored", "app"))
		}},
		{"a link in a chart folder into a submodule of another checkout", home + "helmCharts:\n  - name: app\n", func(t *testing.T, base, lib string) {
			testutil.WriteFile(t, filepath.Join(base, "charts", "app", "Chart.yaml"), chartYAML)
			testutil.WriteFile(t, filepath.Join(lib, "deployment.yaml"), "kind: Deployment\n")
			symlink(t, filepath.Join(lib, "deployment.yaml"), filepath.Join(base, "charts", "app", "templates", "deployment.yaml"))
		}},
		{"a link in the local chart of a ChartRenderer", "generators:\n  - |\n    apiVersion: khelm.mgoltzsche.github.com/v2\n    kind: ChartRenderer\n    metadata:\n      name: app\n    chart: ../../../../local\n", func(t *testing.T, base, lib string) {
			testutil.WriteFile(t, filepath.Join(base, "local", "Chart.yaml"), chartYAML)
			testutil.WriteFile(t, filepath.Join(lib, "deployment.yaml"), "kind: Deployment\n")
			symlink(t, filepath.Join(lib, "deployment.yaml"), filepath.Join(base, "local", "templates", "deployment.yaml"))
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			fx := submoduleEngine(t, "KubeOne")
			fx.g.repos = pinnedRepos(fx.base)
			other := otherCheckout(t, fx.g)
			appEntry(t, fx, tc.kustomization)
			tc.setup(t, fx.base, filepath.Join(other, "vendor", "lib"))
			preflightRefuses(t, fx, libOff(t, fx.base, other), otherCalls)
		})
	}
	t.Run("a link in a chart folder into the project", func(t *testing.T) {
		fx := submoduleEngine(t, "KubeOne")
		fx.g.repos = pinnedRepos(fx.base)
		appEntry(t, fx, home+"helmCharts:\n  - name: app\n")
		charts := filepath.Join(fx.base, "charts")
		testutil.WriteFile(t, filepath.Join(charts, "app", "Chart.yaml"), chartYAML)
		shared := filepath.Join(fx.base, "shared", "deployment.yaml")
		testutil.WriteFile(t, shared, "kind: Deployment\n")
		symlink(t, shared, filepath.Join(charts, "app", "templates", "deployment.yaml"))
		// A link to a folder above it does not make the walk loop.
		symlink(t, charts, filepath.Join(charts, "app", "loop"))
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
	// The flag in both, the same submodules off and the same inputs (the
	// folder of other.lok8s.dev is a link to the folder of test.lok8s.dev),
	// but another domain: the apply prints its [warn] lines again.
	t.Run("another domain with the same inputs, both with the flag", func(t *testing.T) {
		fx := submoduleEngine(t, "KubeOne")
		fx.e.Options.AllowUnpinnedSubmodules = true
		symlink(t, filepath.Join(fx.e.Paths.Clusters, "test.lok8s.dev"), filepath.Join(fx.e.Paths.Clusters, "other.lok8s.dev"))
		otherSpec := filepath.Join(fx.e.Paths.Clusters, "other.lok8s.dev", "cluster.lok8s.yaml")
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

// walkFixture is a project with the one entry ../../apps/app (the folder
// apps/app of the project, outside the folder of the domain) on a cluster
// that is not a kind cluster, whose runner runs the real git. base is the
// physical path of the project, app the folder of the entry and spec the
// cluster spec.
type walkFixture struct {
	e               *Engine
	base, app, spec string
}

// realProject makes a walkFixture whose entry folder holds kustomization.
// The project is not a git checkout.
func realProject(t *testing.T, kustomization string) walkFixture {
	t.Helper()
	realGitEnv(t)
	e, _, _, _, p := testEngine(t)
	base, err := filepath.EvalSymlinks(p.Base)
	if err != nil {
		t.Fatal(err)
	}
	app := filepath.Join(base, "apps", "app")
	testutil.WriteFile(t, filepath.Join(app, "kustomization.yaml"), kustomization)
	spec := filepath.Join(p.Clusters, "test.lok8s.dev", "cluster.lok8s.yaml")
	testutil.WriteFile(t, spec, "apiVersion: cluster.lok8s.dev/v1beta1\nkind: KubeOne\nmetadata:\n  name: e2e-test\nspec:\n  provider:\n    name: hetzner\n  bootstrap:\n    - ../../apps/app\n")
	e.Runner = execx.NewRunner(&config.Paths{Base: base, Bin: filepath.Join(t.TempDir(), "bin")})
	return walkFixture{e: e, base: base, app: app, spec: spec}
}

// realWalk is realProject in a git checkout with one commit (its own files
// never count).
func realWalk(t *testing.T, kustomization string) walkFixture {
	t.Helper()
	fx := realProject(t, kustomization)
	gitRepo(t, fx.base, map[string]string{"README.md": "project\n"})
	return fx
}

// pinnedCheckout makes a git checkout at dir (not a submodule of the
// project) with the submodule vendor/lib at its pin. files are the files of
// the source of vendor/lib (a path and its text each). It returns the
// physical path of the checkout.
func pinnedCheckout(t *testing.T, dir string, files map[string]string) string {
	t.Helper()
	src := filepath.Join(t.TempDir(), "src")
	all := map[string]string{"README.md": "lib\n"}
	maps.Copy(all, files)
	gitRepo(t, src, all)
	gitRepo(t, dir, map[string]string{"README.md": "q\n"})
	runGit(t, dir, "-c", "protocol.file.allow=always", "submodule", "add", "-q", src, "vendor/lib")
	runGit(t, dir, "commit", "-q", "-m", "lib")
	q, err := filepath.EvalSymlinks(dir)
	if err != nil {
		t.Fatal(err)
	}
	return q
}

// moveLib makes a new commit in vendor/lib of the checkout q: vendor/lib is
// then not at the commit that q pins.
func moveLib(t *testing.T, q string) {
	t.Helper()
	lib := filepath.Join(q, "vendor", "lib")
	testutil.WriteFile(t, filepath.Join(lib, "next.yaml"), "next\n")
	runGit(t, lib, "add", "next.yaml")
	runGit(t, lib, "commit", "-q", "-m", "next")
}

// refuses runs the Preflight of fx: it must stop (rc 1) on vendor/lib of
// the checkout q.
func (fx walkFixture) refuses(t *testing.T, q string) {
	t.Helper()
	err := fx.e.Preflight(t.Context(), "test.lok8s.dev", fx.spec)
	if err == nil || driver.ExitCode(err) != 1 {
		t.Fatalf("Preflight = %v (rc %d), want the refusal (rc 1)\n%s", err, driver.ExitCode(err), stderrOf(fx.e))
	}
	if want := libOff(t, fx.base, q); !strings.HasSuffix(stderrOf(fx.e), want) {
		t.Errorf("stderr:\n%s\nwant it to end with:\n%s", stderrOf(fx.e), want)
	}
}

// passes runs the Preflight of fx: it must go on with no line.
func (fx walkFixture) passes(t *testing.T) {
	t.Helper()
	if err := fx.e.Preflight(t.Context(), "test.lok8s.dev", fx.spec); err != nil {
		t.Fatalf("Preflight: %v\n%s", err, stderrOf(fx.e))
	}
	if stderrOf(fx.e) != "" {
		t.Errorf("stderr:\n%s\nwant no line", stderrOf(fx.e))
	}
}

// Each root folder (the folder of the domain or of an entry, a local chart,
// a file:// dependency of a chart) is walked for nested checkouts: a
// checkout in such a folder counts, also when no reader names a file of
// it. Only a path that leaves its root is resolved as its reader opens it.
// The tests run the real git. The folder of the entry is outside the folder
// of the domain, and each other folder (charts, shared, x, vals, w) is in
// no root folder, so only the walk under test reaches it.
func TestTheWalkOfTheRootFoldersFindsNestedCheckoutsWithTheRealGit(t *testing.T) {
	const (
		chartYAML = "apiVersion: v2\nname: app\nversion: 1.0.0\n"
		depYAML   = "apiVersion: v2\nname: dep\nversion: 1.0.0\n"
		home      = "helmGlobals:\n  chartHome: ../../charts\nhelmCharts:\n  - name: app\n"
	)
	renderer := func(fields string) string {
		return "  - |\n    apiVersion: khelm.mgoltzsche.github.com/v2\n    kind: ChartRenderer\n    metadata:\n      name: app\n" + fields
	}
	t.Run("a checkout in the folder of an entry that no file names", func(t *testing.T) {
		fx := realWalk(t, "resources: []\n")
		q := pinnedCheckout(t, filepath.Join(fx.app, "q"), nil)
		moveLib(t, q)
		fx.refuses(t, q)
	})
	t.Run("a checkout in the folder of the domain that no entry reads", func(t *testing.T) {
		fx := realWalk(t, "resources: []\n")
		q := pinnedCheckout(t, filepath.Join(fx.base, "clusters", "test.lok8s.dev", "q"), nil)
		moveLib(t, q)
		fx.refuses(t, q)
	})
	t.Run("a checkout in the templates of a chart", func(t *testing.T) {
		fx := realWalk(t, home)
		chart := filepath.Join(fx.base, "charts", "app")
		testutil.WriteFile(t, filepath.Join(chart, "Chart.yaml"), chartYAML)
		q := pinnedCheckout(t, filepath.Join(chart, "templates", "q"), nil)
		moveLib(t, q)
		fx.refuses(t, q)
	})
	// khelm resolves a file:// dependency against the path that the chart
	// was reached by: x/a/chart and x/b/chart are links to one chart, and
	// only x/b/dep is in vendor/lib.
	t.Run("two links to one chart, each with its own file:// dependency", func(t *testing.T) {
		fx := realWalk(t, "generators:\n"+renderer("    chart: ../../x/a/chart\n")+renderer("    chart: ../../x/b/chart\n"))
		shared := filepath.Join(fx.base, "shared", "chart")
		testutil.WriteFile(t, filepath.Join(shared, "Chart.yaml"), chartYAML+"dependencies:\n  - name: dep\n    version: 1.0.0\n    repository: file://../dep\n")
		symlink(t, shared, filepath.Join(fx.base, "x", "a", "chart"))
		symlink(t, shared, filepath.Join(fx.base, "x", "b", "chart"))
		testutil.WriteFile(t, filepath.Join(fx.base, "x", "a", "dep", "Chart.yaml"), depYAML)
		q := pinnedCheckout(t, filepath.Join(fx.base, "w", "q"), map[string]string{"dep/Chart.yaml": depYAML})
		symlink(t, filepath.Join(q, "vendor", "lib", "dep"), filepath.Join(fx.base, "x", "b", "dep"))
		moveLib(t, q)
		fx.refuses(t, q)
	})
	// The Secret plugin of lok8s reads its files from inside its root: the
	// walk of the root covers them.
	t.Run("a file of the Secret generator of lok8s in a nested checkout", func(t *testing.T) {
		fx := realWalk(t, "generators:\n  - secret.yaml\n")
		testutil.WriteFile(t, filepath.Join(fx.app, "secret.yaml"), "apiVersion: secrets.lok8s.dev/v1\nkind: Secret\nmetadata: {name: s, namespace: default}\nfile:\n  KEY: {path: q/vendor/lib/key.txt}\n")
		q := pinnedCheckout(t, filepath.Join(fx.app, "q"), map[string]string{"key.txt": "key\n"})
		moveLib(t, q)
		fx.refuses(t, q)
	})
	// khelm gives helm an absolute value file as it is, and helm opens it
	// as the system does: vals/link/.. is the folder above the target of
	// link (vendor/lib), not vals.
	t.Run("an absolute value file of a ChartRenderer, as the system opens it", func(t *testing.T) {
		fx := realWalk(t, "resources: []\n")
		q := pinnedCheckout(t, filepath.Join(fx.base, "w", "q"), map[string]string{"values.yaml": "a: 1\n", "child/keep.yaml": "b: 2\n"})
		symlink(t, filepath.Join(q, "vendor", "lib", "child"), filepath.Join(fx.base, "vals", "link"))
		testutil.WriteFile(t, filepath.Join(fx.app, "kustomization.yaml"), "generators:\n"+renderer("    repository: https://charts.example.com\n    chart: app\n    valueFiles:\n      - "+fx.base+"/vals/link/../values.yaml\n"))
		moveLib(t, q)
		fx.refuses(t, q)
	})
	t.Run("a folder that lo cannot list", func(t *testing.T) {
		if os.Geteuid() == 0 {
			t.Skip("root can list every folder")
		}
		fx := realWalk(t, "resources: []\n")
		locked := filepath.Join(fx.app, "locked")
		if err := os.Mkdir(locked, 0o000); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = os.Chmod(locked, 0o755) })
		err := fx.e.Preflight(t.Context(), "test.lok8s.dev", fx.spec)
		if err == nil || driver.ExitCode(err) != 1 {
			t.Fatalf("Preflight = %v (rc %d), want the refusal (rc 1)\n%s", err, driver.ExitCode(err), stderrOf(fx.e))
		}
		want := "[error] bootstrap: lo cannot check the submodules (lo cannot list the folder '" + locked + "'), so it stops before the render. To render them as they are on disk, pass --allow-unpinned-submodules\n"
		if stderrOf(fx.e) != want {
			t.Errorf("stderr:\n%s\nwant:\n%s", stderrOf(fx.e), want)
		}
	})
	t.Run("a nested checkout at its pins", func(t *testing.T) {
		fx := realWalk(t, "resources: []\n")
		pinnedCheckout(t, filepath.Join(fx.app, "q"), nil)
		fx.passes(t)
	})
	// The own files of a checkout that the run reads never count.
	t.Run("a nested checkout with changes of its own", func(t *testing.T) {
		fx := realWalk(t, "resources: []\n")
		q := pinnedCheckout(t, filepath.Join(fx.app, "q"), nil)
		testutil.WriteFile(t, filepath.Join(q, "README.md"), "changed\n")
		testutil.WriteFile(t, filepath.Join(q, "new.txt"), "new\n")
		fx.passes(t)
	})
	t.Run("a link loop in a chart", func(t *testing.T) {
		fx := realWalk(t, home)
		charts := filepath.Join(fx.base, "charts")
		testutil.WriteFile(t, filepath.Join(charts, "app", "Chart.yaml"), chartYAML)
		symlink(t, charts, filepath.Join(charts, "app", "templates", "loop"))
		fx.passes(t)
	})
	// A project with no .git entry: the check reads the nested checkout
	// that the walk finds, and only it. The test needs a temp directory
	// outside a git checkout. In CI (CI is set) a temp directory inside one
	// fails the test: there a skip would hide that it did not run.
	t.Run("a project outside a git checkout", func(t *testing.T) {
		fx := realProject(t, "resources: []\n")
		for d := fx.base; ; d = filepath.Dir(d) {
			if _, err := os.Lstat(filepath.Join(d, ".git")); err == nil {
				if os.Getenv("CI") != "" {
					t.Fatalf("the temp directory is inside a git checkout (%s), and CI must run this test", d)
				}
				t.Skipf("the temp directory is inside a git checkout (%s)", d)
			}
			if filepath.Dir(d) == d {
				break
			}
		}
		pinnedCheckout(t, filepath.Join(fx.app, "q"), nil)
		fx.passes(t)
	})
}
