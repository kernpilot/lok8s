package addons

// tempo_servicemonitor_test.go: the gate for the ServiceMonitor patch of the
// tempo addon. The ServiceMonitor of the chart (templates/servicemonitor.yaml)
// has two endpoints in every case: `tempo-prom-metrics` and
// `jaeger-metrics`. The Service has the port `jaeger-metrics` only with
// tempoQuery.enabled (templates/_ports.tpl), and values.yaml turns
// tempoQuery off. Prometheus then finds no target for the second endpoint:
// its scrape pool stays empty, and no target is down, so no alert shows it.
// The addon removes the endpoint with a JSON patch: a `test` op holds the
// port of the second endpoint, and a `remove` op drops it.
//
// TestTempoServiceMonitor is offline. It renders the addon's patches over a
// committed fixture of the chart's Service and ServiceMonitor through
// internal/render and checks (a) that each endpoint of the patched
// ServiceMonitor names a port of the Service, (b) that the check flags the
// unpatched fixture, and (c) that the render fails on the `test` op when
// the chart orders the endpoints in another way.
// TestTempoFixtureMatchesChart renders the chart itself (khelm, online),
// compares the port names of the Service and the endpoints of the
// ServiceMonitor with the fixture, and checks the addon as shipped. It runs
// on CI, and with LOK8S_ONLINE_TESTS=1.

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/config"
	"github.com/kernpilot/lok8s/internal/render"
	"github.com/kernpilot/lok8s/internal/testutil"
	"gopkg.in/yaml.v3"
)

const (
	tempoAddon   = "internal/assets/lok8s/addons/tempo"
	tempoFixture = "testdata/tempo/chart-render.yaml"
	// tempoName is the fullname of release tempo: the name of the chart's
	// Service and ServiceMonitor.
	tempoName = "tempo"
	// tempoNS is the namespace of the ChartRenderer and of the
	// kustomization's namespace transformer.
	tempoNS = "monitoring"
	// tempoTestFailed is the error text of a failed `test` op on the port of
	// the second endpoint (gopkg.in/evanphx/json-patch.v4, the JSON patch
	// library of the kustomize API).
	tempoTestFailed = "testing value /spec/endpoints/1/port failed: test failed"
)

var (
	// tempoChartEndpoints are the endpoint ports of the chart's
	// ServiceMonitor, in their order. The patch's `test` op holds the second.
	tempoChartEndpoints = []string{"tempo-prom-metrics", "jaeger-metrics"}
	// tempoEndpoints are the endpoint ports of the patched ServiceMonitor.
	tempoEndpoints = []string{"tempo-prom-metrics"}
)

// endpointPorts returns the port names of a ServiceMonitor's endpoints, in
// their order. An endpoint without a port name gives "".
func endpointPorts(o object) []string {
	eps, _ := valueAt(o.Doc, "spec", "endpoints")
	list, _ := eps.([]any)
	out := make([]string, 0, len(list))
	for _, e := range list {
		m, _ := e.(map[string]any)
		p, _ := m["port"].(string)
		out = append(out, p)
	}
	return out
}

// servicePorts returns the port names of a Service, in their order.
func servicePorts(o object) []string {
	ps, _ := valueAt(o.Doc, "spec", "ports")
	list, _ := ps.([]any)
	out := make([]string, 0, len(list))
	for _, p := range list {
		m, _ := p.(map[string]any)
		if n, ok := m["name"].(string); ok {
			out = append(out, n)
		}
	}
	return out
}

// tempoMonitorProblems checks that the render holds the Service and the
// ServiceMonitor of the chart, and that each endpoint of the ServiceMonitor
// names a port of the Service. An endpoint without such a port finds no
// target.
func tempoMonitorProblems(objs map[string]object) []string {
	svc, ok := objs[objKey("Service", tempoNS, tempoName)]
	if !ok {
		return []string{fmt.Sprintf("no Service %s/%s in the render", tempoNS, tempoName)}
	}
	sm, ok := objs[objKey("ServiceMonitor", tempoNS, tempoName)]
	if !ok {
		return []string{fmt.Sprintf("no ServiceMonitor %s/%s in the render", tempoNS, tempoName)}
	}
	have := servicePorts(svc)
	eps := endpointPorts(sm)
	var problems []string
	if len(eps) == 0 {
		problems = append(problems, fmt.Sprintf("ServiceMonitor %s has no endpoint", tempoName))
	}
	for _, p := range eps {
		if !slices.Contains(have, p) {
			problems = append(problems, fmt.Sprintf("ServiceMonitor %s: the endpoint port %q is not a port of the Service %s (its ports: %v): the endpoint finds no target", tempoName, p, tempoName, have))
		}
	}
	return problems
}

// checkTempoPatch asserts that the kustomization has one patch: a JSON
// patch on every ServiceMonitor (the target has the kind only, so that a
// fullnameOverride cannot skip it) that tests the port of the second
// endpoint and then removes that endpoint.
func checkTempoPatch(t *testing.T, entries []patchEntry) {
	t.Helper()
	if len(entries) != 1 {
		t.Fatalf("kustomization.yaml has %d patches, want the one JSON patch of the ServiceMonitor", len(entries))
	}
	e := entries[0]
	if e.Target.Kind != "ServiceMonitor" || e.Target.Name != "" {
		t.Errorf("patch target kind %q name %q, want the kind ServiceMonitor and no name", e.Target.Kind, e.Target.Name)
	}
	var ops []struct {
		Op    string `yaml:"op"`
		Path  string `yaml:"path"`
		Value any    `yaml:"value"`
	}
	if err := yaml.Unmarshal([]byte(e.Patch), &ops); err != nil {
		t.Fatalf("the patch is not a JSON patch: %v\n%s", err, e.Patch)
	}
	want := []struct {
		op, path string
		value    any
	}{
		{"test", "/spec/endpoints/1/port", tempoChartEndpoints[1]},
		{"remove", "/spec/endpoints/1", nil},
	}
	if len(ops) != len(want) {
		t.Fatalf("the patch has %d ops, want a test and a remove of /spec/endpoints/1:\n%s", len(ops), e.Patch)
	}
	for i, w := range want {
		if ops[i].Op != w.op || ops[i].Path != w.path || !reflect.DeepEqual(ops[i].Value, w.value) {
			t.Errorf("patch op %d: %s %s %v, want %s %s %v", i, ops[i].Op, ops[i].Path, ops[i].Value, w.op, w.path, w.value)
		}
	}
}

func TestTempoServiceMonitor(t *testing.T) {
	t.Parallel()
	root := testutil.RepoRoot(t)
	addon := filepath.Join(root, tempoAddon)
	if pin, fix := chartPinVersion(t, addon, "tempo"), fixtureChartVersion(t, tempoFixture, "tempo"); pin != fix {
		t.Fatalf("chart.yaml pins tempo %s but %s was written for %s: refresh it (see its header)", pin, tempoFixture, fix)
	}
	fixtureRaw, err := os.ReadFile(tempoFixture)
	if err != nil {
		t.Fatal(err)
	}
	fixture := decodeObjects(t, fixtureRaw)
	svcKey, smKey := objKey("Service", tempoNS, tempoName), objKey("ServiceMonitor", tempoNS, tempoName)
	if got, want := sortedKeys(fixture), []string{svcKey, smKey}; !reflect.DeepEqual(got, want) {
		t.Fatalf("%s holds %v, want %v", tempoFixture, got, want)
	}
	// The fixture holds the endpoints that the `test` op holds, and the check
	// flags them: a check that passes on the chart's endpoints proves nothing.
	if got := endpointPorts(fixture[smKey]); !reflect.DeepEqual(got, tempoChartEndpoints) {
		t.Fatalf("%s: ServiceMonitor/%s has the endpoints %v, want %v (tempoChartEndpoints)", tempoFixture, tempoName, got, tempoChartEndpoints)
	}
	if len(tempoMonitorProblems(fixture)) == 0 {
		t.Fatalf("tempoMonitorProblems does not flag the chart's ServiceMonitor in %s", tempoFixture)
	}

	t.Run("values.yaml turns tempoQuery off", func(t *testing.T) {
		raw, err := os.ReadFile(filepath.Join(addon, "values.yaml"))
		if err != nil {
			t.Fatal(err)
		}
		var values map[string]any
		if err := yaml.Unmarshal(raw, &values); err != nil {
			t.Fatal(err)
		}
		// The patch removes the endpoint because the Service has no such
		// port. With tempoQuery on, the Service has the port, and the patch
		// would remove an endpoint with a target.
		if got, _ := valueAt(values, "tempoQuery", "enabled"); got != false {
			t.Errorf("values.yaml sets tempoQuery.enabled %v, want false: the patch removes the endpoint jaeger-metrics", got)
		}
	})

	patches, entries := patchesNode(t, addon)
	t.Run("the patch tests the second endpoint and removes it", func(t *testing.T) {
		checkTempoPatch(t, entries)
	})

	requireRenderToolchain(t, root, "the tempo ServiceMonitor render gate")

	t.Run("the patched render keeps the endpoint that has a port", func(t *testing.T) {
		rendered := renderPatched(t, root, [][]byte{fixtureRaw}, patches)
		errorAll(t, tempoMonitorProblems(rendered))
		if got := endpointPorts(rendered[smKey]); !reflect.DeepEqual(got, tempoEndpoints) {
			t.Errorf("the patched ServiceMonitor has the endpoints %v, want %v", got, tempoEndpoints)
		}
		if got, want := servicePorts(rendered[svcKey]), servicePorts(fixture[svcKey]); !reflect.DeepEqual(got, want) {
			t.Errorf("the patch changes the ports of the Service: %v, want %v", got, want)
		}
	})

	t.Run("the render fails on the test op when the chart orders the endpoints in another way", func(t *testing.T) {
		swapped := strings.Replace(string(fixtureRaw),
			"    - port: tempo-prom-metrics\n    - port: jaeger-metrics\n",
			"    - port: jaeger-metrics\n    - port: tempo-prom-metrics\n", 1)
		if swapped == string(fixtureRaw) {
			t.Fatalf("%s has no endpoint list to swap", tempoFixture)
		}
		if _, err := renderPatchedErr(t, root, [][]byte{[]byte(swapped)}, patches); err == nil {
			t.Errorf("the render succeeds: the patch must fail on its test op")
		} else if !strings.Contains(err.Error(), tempoTestFailed) {
			t.Errorf("the render fails, but not on the test op (want %q):\n%v", tempoTestFailed, err)
		}
	})
}

// TestTempoFixtureMatchesChart renders the pinned chart through the addon's
// own generator (khelm, so it downloads the chart): the Service and the
// ServiceMonitor of the addon without its patch must have the port names and
// the endpoints of the fixture, and the addon as shipped must scrape only
// ports that the Service has.
func TestTempoFixtureMatchesChart(t *testing.T) {
	t.Parallel()
	if os.Getenv("CI") == "" && os.Getenv(onlineTestsEnv) == "" {
		t.Skipf("downloads the pinned chart: runs on CI, or with %s=1", onlineTestsEnv)
	}
	root := testutil.RepoRoot(t)
	requireRenderToolchain(t, root, "the tempo fixture gate")
	if !render.InProcessAvailable() {
		plugin := filepath.Join(config.KustomizePluginHome(projectPaths(root)), "khelm.mgoltzsche.github.com", "v2", "chartrenderer", "ChartRenderer")
		if _, err := os.Stat(plugin); err != nil {
			t.Fatalf("khelm exec plugin missing at %s (b install): the fixture gate cannot render the chart", plugin)
		}
	}
	addon := filepath.Join(root, tempoAddon)
	fixture := readObjects(t, tempoFixture)
	svcKey, smKey := objKey("Service", tempoNS, tempoName), objKey("ServiceMonitor", tempoNS, tempoName)

	renderDir := func(mutate func(dir string)) map[string]object {
		dir := t.TempDir()
		if err := copyTree(addon, dir); err != nil {
			t.Fatal(err)
		}
		mutate(dir)
		var stderr strings.Builder
		out, err := render.Build(context.Background(), dir, render.Options{
			Paths:      projectPaths(root),
			EnableExec: true,
			Env:        []string{"KHELM_TRUST_ANY_REPO=true"},
			Stderr:     &stderr,
		})
		if err != nil {
			t.Fatalf("render of %s failed: %v\n%s", addon, err, stderr.String())
		}
		return decodeObjects(t, out)
	}

	// The fixture recipe: the addon without its patch.
	chart := renderDir(func(dir string) { stripPatches(t, filepath.Join(dir, "kustomization.yaml")) })
	for _, k := range []string{svcKey, smKey} {
		if _, ok := chart[k]; !ok {
			t.Fatalf("no %s in the chart render: have %v", k, sortedKeys(chart))
		}
	}
	if got, want := servicePorts(chart[svcKey]), servicePorts(fixture[svcKey]); !reflect.DeepEqual(got, want) {
		t.Errorf("the chart's Service has the ports %v, %s has %v (refresh it)", got, tempoFixture, want)
	}
	if got, want := endpointPorts(chart[smKey]), endpointPorts(fixture[smKey]); !reflect.DeepEqual(got, want) {
		t.Errorf("the chart's ServiceMonitor has the endpoints %v, %s has %v (refresh it)", got, tempoFixture, want)
	}

	// The addon as shipped.
	shipped := renderDir(func(string) {})
	errorAll(t, tempoMonitorProblems(shipped))
	if got := endpointPorts(shipped[smKey]); !reflect.DeepEqual(got, tempoEndpoints) {
		t.Errorf("the shipped ServiceMonitor has the endpoints %v, want %v", got, tempoEndpoints)
	}
}
