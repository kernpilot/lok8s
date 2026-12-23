package addons

// tempo_servicemonitor_test.go: the gate for the ServiceMonitor of the tempo
// addon. The chart's own ServiceMonitor (templates/servicemonitor.yaml) has
// two endpoints in every case: `tempo-prom-metrics` and `jaeger-metrics`.
// The Service has the port `jaeger-metrics` only with tempoQuery.enabled
// (templates/_ports.tpl). With tempoQuery off, Prometheus finds no target for
// the second endpoint: its scrape pool stays empty, and no target is down, so
// no alert shows it. The addon turns the chart's monitor off (values.yaml)
// and ships its own (servicemonitor.yaml) with the one endpoint whose port
// the shipped ClusterIP Service has in every case. It selects on the two
// selector labels of the chart, so it selects the Service of its own release
// only.
//
// TestTempoServiceMonitor is offline. It reads the addon's files and a
// committed fixture of the chart's Service and ServiceMonitor, and checks
// (a) that the port check flags the chart's monitor with tempoQuery off,
// (b) that the addon's monitor selects on the chart's selector labels of the
// release in chart.yaml, selects exactly the Service of that release (also
// next to a second release in the namespace) and names only its ports, with
// tempoQuery off and on, and (c) that the values and the kustomization turn
// the chart's monitor off and add the addon's. TestTempoFixtureMatchesChart
// renders the chart itself (khelm, online): the Service and the chart's
// monitor must match the fixture, and the addon as shipped must render
// exactly one ServiceMonitor that passes the check. It runs on CI (workflow
// CI, job go-tests, a required check), and with LOK8S_ONLINE_TESTS=1.

import (
	"context"
	"fmt"
	"maps"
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
	// Service and ServiceMonitor, and of the addon's ServiceMonitor.
	tempoName = "tempo"
	// tempoNS is the namespace of the ChartRenderer and of the
	// kustomization's namespace transformer.
	tempoNS = "monitoring"
)

var (
	// tempoChartEndpoints are the endpoint ports of the chart's own
	// ServiceMonitor, in their order.
	tempoChartEndpoints = []string{"tempo-prom-metrics", "jaeger-metrics"}
	// tempoEndpoints are the endpoint ports of the addon's ServiceMonitor.
	tempoEndpoints = []string{"tempo-prom-metrics"}
	// tempoSelectorLabels are the labels of the chart's Service that the
	// test compares with the render (tempo.selectorLabels, _helpers.tpl).
	tempoSelectorLabels = []string{"app.kubernetes.io/name", "app.kubernetes.io/instance"}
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

// portProblems checks that a ServiceMonitor has endpoints and that each
// endpoint names a port of the Service: an endpoint without such a port
// finds no target.
func portProblems(sm, svc object) []string {
	eps := endpointPorts(sm)
	if len(eps) == 0 {
		return []string{fmt.Sprintf("ServiceMonitor %s has no endpoint", sm.Name)}
	}
	have := servicePorts(svc)
	var problems []string
	for _, p := range eps {
		if !slices.Contains(have, p) {
			problems = append(problems, fmt.Sprintf("ServiceMonitor %s: the endpoint port %q is not a port of the Service %s (its ports: %v): the endpoint finds no target", sm.Name, p, svc.Name, have))
		}
	}
	return problems
}

// monitorProblems checks the addon's ServiceMonitor against the Services it
// can see. It must have no namespaceSelector, so that it selects the
// Services of its own namespace (a monitor with no namespace is the addon's
// file before the kustomization gives it tempoNS), and a selector of
// matchLabels only. It must select exactly one of the Services: a monitor
// that selects two Services scrapes a second release too. It must pass
// portProblems for the Service that it selects.
func monitorProblems(sm object, services []object) []string {
	where := fmt.Sprintf("ServiceMonitor %s", sm.Name)
	var problems []string
	if _, ok := valueAt(sm.Doc, "spec", "namespaceSelector"); ok {
		problems = append(problems, where+": has a namespaceSelector, want none (the Services of its own namespace)")
	}
	sel, _ := valueAt(sm.Doc, "spec", "selector")
	selMap, _ := sel.(map[string]any)
	labels, _ := selMap["matchLabels"].(map[string]any)
	if len(selMap) != 1 || len(labels) == 0 {
		return append(problems, where+": the selector must be a non-empty matchLabels and nothing else")
	}
	ns := sm.Namespace
	if ns == "" {
		ns = tempoNS
	}
	var selected []object
	for _, svc := range services {
		if svc.Namespace != ns {
			continue
		}
		match := true
		for k, v := range labels {
			if svc.Labels[k] != v {
				match = false
				break
			}
		}
		if match {
			selected = append(selected, svc)
		}
	}
	if len(selected) != 1 {
		names := make([]string, 0, len(selected))
		for _, svc := range selected {
			names = append(names, svc.Name)
		}
		return append(problems, fmt.Sprintf("%s: selects %d Services in %s %v, want exactly one (its matchLabels: %v)", where, len(selected), ns, names, labels))
	}
	for _, svc := range selected {
		problems = append(problems, portProblems(sm, svc)...)
	}
	return problems
}

// withPort returns a copy of a Service with one more port, for the case of
// tempoQuery on (the chart adds `jaeger-metrics`).
func withPort(t *testing.T, svc object, name string, port int) object {
	t.Helper()
	doc := map[string]any{}
	maps.Copy(doc, svc.Doc)
	spec, _ := svc.Doc["spec"].(map[string]any)
	newSpec := map[string]any{}
	maps.Copy(newSpec, spec)
	ports, _ := spec["ports"].([]any)
	newSpec["ports"] = append(slices.Clone(ports), map[string]any{"name": name, "port": port, "protocol": "TCP", "targetPort": port})
	doc["spec"] = newSpec
	out := svc
	out.Doc = doc
	return out
}

// withLabel returns a copy of a Service with one label changed.
func withLabel(svc object, key, value string) object {
	labels := map[string]string{}
	maps.Copy(labels, svc.Labels)
	labels[key] = value
	out := svc
	out.Labels = labels
	return out
}

// withName returns a copy of a Service with another name.
func withName(svc object, name string) object {
	out := svc
	out.Name = name
	return out
}

// chartRelease reads metadata.name of the ChartRenderer in chart.yaml: the
// release name, so the value of the label app.kubernetes.io/instance.
func chartRelease(t *testing.T, addon string) string {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join(addon, "chart.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	var spec struct {
		Kind     string `yaml:"kind"`
		Metadata struct {
			Name string `yaml:"name"`
		} `yaml:"metadata"`
	}
	if err := yaml.Unmarshal(raw, &spec); err != nil {
		t.Fatal(err)
	}
	if spec.Kind != "ChartRenderer" || spec.Metadata.Name == "" {
		t.Fatalf("chart.yaml: kind %q metadata.name %q, want a ChartRenderer with a name", spec.Kind, spec.Metadata.Name)
	}
	return spec.Metadata.Name
}

// kustomizationKeys returns the top-level keys of the addon's kustomization.
func kustomizationKeys(t *testing.T, addon string) map[string]any {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join(addon, "kustomization.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	var k map[string]any
	if err := yaml.Unmarshal(raw, &k); err != nil {
		t.Fatal(err)
	}
	return k
}

func TestTempoServiceMonitor(t *testing.T) {
	t.Parallel()
	root := testutil.RepoRoot(t)
	addon := filepath.Join(root, tempoAddon)
	if pin, fix := chartPinVersion(t, addon, "tempo"), fixtureChartVersion(t, tempoFixture, "tempo"); pin != fix {
		t.Fatalf("chart.yaml pins tempo %s but %s was written for %s: refresh it (see its header)", pin, tempoFixture, fix)
	}
	fixture := readObjects(t, tempoFixture)
	svcKey, smKey := objKey("Service", tempoNS, tempoName), objKey("ServiceMonitor", tempoNS, tempoName)
	if got, want := sortedKeys(fixture), []string{svcKey, smKey}; !reflect.DeepEqual(got, want) {
		t.Fatalf("%s holds %v, want %v", tempoFixture, got, want)
	}
	svc, chartSM := fixture[svcKey], fixture[smKey]
	svcOn := withPort(t, svc, "jaeger-metrics", 16687)
	// The release name is metadata.name of the ChartRenderer. A second
	// release in the namespace has its own Service, with the same name label.
	release := chartRelease(t, addon)
	if release != tempoName {
		t.Fatalf("chart.yaml names the release %q, want %q: the fixture and tempoName assume it", release, tempoName)
	}
	otherRelease := withLabel(withName(svc, "traces-tempo"), "app.kubernetes.io/instance", "traces")

	// The chart's monitor has the endpoint without a port, and the check
	// flags it: a check that passes on the chart's monitor proves nothing.
	if got := endpointPorts(chartSM); !reflect.DeepEqual(got, tempoChartEndpoints) {
		t.Fatalf("%s: the chart's ServiceMonitor has the endpoints %v, want %v (tempoChartEndpoints)", tempoFixture, got, tempoChartEndpoints)
	}
	if len(portProblems(chartSM, svc)) == 0 {
		t.Fatalf("portProblems does not flag the chart's ServiceMonitor with tempoQuery off (%s)", tempoFixture)
	}
	if p := portProblems(chartSM, svcOn); len(p) != 0 {
		t.Fatalf("portProblems flags the chart's ServiceMonitor with tempoQuery on: %v", p)
	}

	t.Run("values.yaml turns the chart's monitor and tempoQuery off", func(t *testing.T) {
		raw, err := os.ReadFile(filepath.Join(addon, "values.yaml"))
		if err != nil {
			t.Fatal(err)
		}
		var values map[string]any
		if err := yaml.Unmarshal(raw, &values); err != nil {
			t.Fatal(err)
		}
		if got, _ := valueAt(values, "serviceMonitor", "enabled"); got != false {
			t.Errorf("values.yaml sets serviceMonitor.enabled %v, want false: the chart's monitor scrapes a port that the Service does not have", got)
		}
		if got, _ := valueAt(values, "tempoQuery", "enabled"); got != false {
			t.Errorf("values.yaml sets tempoQuery.enabled %v, want false (the comment of servicemonitor.yaml says what to add with it on)", got)
		}
	})

	t.Run("the kustomization adds the addon's monitor and patches nothing", func(t *testing.T) {
		k := kustomizationKeys(t, addon)
		res, _ := k["resources"].([]any)
		if !slices.Contains(res, any("servicemonitor.yaml")) {
			t.Errorf("kustomization.yaml resources %v: want servicemonitor.yaml", res)
		}
		if _, ok := k["patches"]; ok {
			t.Errorf("kustomization.yaml has patches: the addon replaces the chart's monitor, it does not patch it")
		}
	})

	monitors := readObjects(t, filepath.Join(addon, "servicemonitor.yaml"))
	sm, ok := monitors[objKey("ServiceMonitor", "", tempoName)]
	if !ok || len(monitors) != 1 {
		t.Fatalf("servicemonitor.yaml holds %v, want only ServiceMonitor %s", sortedKeys(monitors), tempoName)
	}

	t.Run("the addon's monitor scrapes only the ports of the Service", func(t *testing.T) {
		if got := endpointPorts(sm); !reflect.DeepEqual(got, tempoEndpoints) {
			t.Errorf("the addon's ServiceMonitor has the endpoints %v, want %v", got, tempoEndpoints)
		}
		for _, c := range []struct {
			name     string
			services []object
		}{
			{"tempoQuery off", []object{svc}},
			{"tempoQuery on", []object{svcOn}},
			{"a second release in the namespace", []object{svc, otherRelease}},
		} {
			if p := monitorProblems(sm, c.services); len(p) != 0 {
				t.Errorf("%s: %v", c.name, p)
			}
		}
	})

	t.Run("the addon's monitor selects on the selector labels of its release", func(t *testing.T) {
		sel, _ := valueAt(sm.Doc, "spec", "selector", "matchLabels")
		want := map[string]any{"app.kubernetes.io/name": "tempo", "app.kubernetes.io/instance": release}
		if !reflect.DeepEqual(sel, want) {
			t.Errorf("the addon's ServiceMonitor selects %v, want %v (tempo.selectorLabels of release %q in chart.yaml)", sel, want, release)
		}
	})

	t.Run("the check flags a monitor that does not select exactly one Service", func(t *testing.T) {
		for _, c := range []struct {
			name     string
			services []object
		}{
			{"no Service", []object{withLabel(svc, "app.kubernetes.io/name", "other")}},
			{"only another release", []object{otherRelease}},
			{"two Services with the labels", []object{svc, withName(svc, "tempo-copy")}},
		} {
			if p := monitorProblems(sm, c.services); len(p) == 0 {
				t.Errorf("%s: monitorProblems passes", c.name)
			}
		}
	})
}

// TestTempoFixtureMatchesChart renders the pinned chart through the addon's
// own generator (khelm, so it downloads the chart). The addon as shipped
// must render exactly one ServiceMonitor, the addon's, and it must pass the
// check against the rendered Services. The chart's own monitor (rendered with
// serviceMonitor.enabled true and without the addon's file) and the Service
// must match the fixture, so that the reason in the fixture stays true.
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
	servicesOf := func(objs map[string]object) []object {
		var out []object
		for _, k := range sortedKeys(objs) {
			if objs[k].Kind == "Service" {
				out = append(out, objs[k])
			}
		}
		return out
	}

	// The addon as shipped: one ServiceMonitor, the addon's.
	shipped := renderDir(func(string) {})
	var monitors []string
	for _, k := range sortedKeys(shipped) {
		if shipped[k].Kind == "ServiceMonitor" {
			monitors = append(monitors, k)
		}
	}
	if !reflect.DeepEqual(monitors, []string{smKey}) {
		t.Fatalf("the shipped render has the ServiceMonitors %v, want only %s", monitors, smKey)
	}
	if got := endpointPorts(shipped[smKey]); !reflect.DeepEqual(got, tempoEndpoints) {
		t.Errorf("the shipped ServiceMonitor has the endpoints %v, want %v (the addon's, not the chart's)", got, tempoEndpoints)
	}
	errorAll(t, monitorProblems(shipped[smKey], servicesOf(shipped)))

	// The Service as the fixture holds it: the port names and the selector
	// labels.
	svc, ok := shipped[svcKey]
	if !ok {
		t.Fatalf("no %s in the render: have %v", svcKey, sortedKeys(shipped))
	}
	if got, want := servicePorts(svc), servicePorts(fixture[svcKey]); !reflect.DeepEqual(got, want) {
		t.Errorf("the chart's Service has the ports %v, %s has %v (refresh it)", got, tempoFixture, want)
	}
	for _, l := range tempoSelectorLabels {
		if got, want := svc.Labels[l], fixture[svcKey].Labels[l]; got != want {
			t.Errorf("the chart's Service has the label %s=%q, %s has %q (refresh it)", l, got, tempoFixture, want)
		}
	}

	// The chart's own monitor, as the fixture holds it.
	chart := renderDir(func(dir string) {
		p := filepath.Join(dir, "values.yaml")
		raw, err := os.ReadFile(p)
		if err != nil {
			t.Fatal(err)
		}
		on := strings.Replace(string(raw), "serviceMonitor:\n  enabled: false\n", "serviceMonitor:\n  enabled: true\n", 1)
		if on == string(raw) {
			t.Fatal("values.yaml has no `serviceMonitor:\\n  enabled: false` to turn on")
		}
		if err := os.WriteFile(p, []byte(on), 0o644); err != nil {
			t.Fatal(err)
		}
		stripKey(t, filepath.Join(dir, "kustomization.yaml"), "resources")
	})
	if _, ok := chart[smKey]; !ok {
		t.Fatalf("no %s in the render with the chart's monitor: have %v", smKey, sortedKeys(chart))
	}
	if got, want := endpointPorts(chart[smKey]), endpointPorts(fixture[smKey]); !reflect.DeepEqual(got, want) {
		t.Errorf("the chart's ServiceMonitor has the endpoints %v, %s has %v (refresh it)", got, tempoFixture, want)
	}
}
