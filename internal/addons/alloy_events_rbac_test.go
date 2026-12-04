package addons

// alloy_events_rbac_test.go: the gate for the RBAC of the alloy-events
// addon. The ClusterRole of the Alloy chart grants get, list and watch on
// secrets and configmaps in each namespace (for its remote.kubernetes.*
// components), and on many other resources. The addon reads the Events
// only: values.yaml turns the RBAC of the chart off, and rbac.yaml grants
// list and watch on the core Events to the ServiceAccount of the chart.
//
// It also checks the namespace label of the counters. The ServiceMonitor of
// the chart has honorLabels: true, so a counter keeps the namespace of the
// Event as Alloy sets it, and no relabel rule may change it. An Event of an
// object with no namespace gets the namespace _cluster in Alloy, else the
// scrape adds the namespace of the target.
//
// TestAlloyEventsRBAC is offline: it reads rbac.yaml, values.yaml,
// chart.yaml and kustomization.yaml of the addon.
// TestAlloyEventsRenderGrantsOnlyTheEvents renders the addon (khelm
// downloads the pinned chart): it runs on CI, and with LOK8S_ONLINE_TESTS=1.
// alloy_events_redact_test.go checks the replace stages of the messages.

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/config"
	"github.com/kernpilot/lok8s/internal/render"
	"github.com/kernpilot/lok8s/internal/testutil"
	"gopkg.in/yaml.v3"
)

const (
	alloyEventsAddon = "internal/assets/lok8s/addons/alloy-events"
	// alloyEventsName is the name of the ChartRenderer: the release name,
	// so the fullname of the chart. It names the ServiceAccount and the
	// Deployment of the chart, and the ClusterRole and the
	// ClusterRoleBinding of rbac.yaml.
	alloyEventsName = "alloy-events"
	alloyEventsNS   = "monitoring"
)

// alloyEventsRules is the one rule of the addon's ClusterRole: the informer
// of loki.source.kubernetes_events lists and watches the core Events.
var alloyEventsRules = []map[string]any{
	rule([]string{""}, []string{"events"}, []string{"list", "watch"}),
}

// alloyEventsValues are the values that the RBAC of the addon depends on,
// and the values that make one reader of the Events.
var alloyEventsValues = []struct {
	path []string
	want any
	why  string
}{
	{[]string{"rbac", "create"}, false, "the chart must not make its ClusterRole (secrets, configmaps and more)"},
	{[]string{"crds", "create"}, false, "the addon installs no CRD"},
	{[]string{"serviceAccount", "create"}, true, "rbac.yaml binds the ServiceAccount that the chart makes"},
	{[]string{"alloy", "enableReporting"}, false, "Alloy must send no usage data to Grafana Labs"},
	{[]string{"controller", "type"}, "deployment", "one reader of the Events, not one on each node"},
	{[]string{"controller", "replicas"}, 1, "two readers send each Event twice"},
	{[]string{"controller", "updateStrategy", "type"}, "Recreate", "the old reader stops before the new one starts"},
}

// alloyEventsNameValues are the values that give the ServiceAccount of the
// chart another name than the fullname of the release. None may be set.
var alloyEventsNameValues = [][]string{{"serviceAccount", "name"}, {"fullnameOverride"}, {"nameOverride"}}

// olderThan5m is the attribute of the drop stage of the counters.
var olderThan5m = regexp.MustCompile(`older_than\s*=\s*"5m"`)

// alloyForwards is the forward_to list of each component of the Alloy
// config, as a sorted set. The source sends each Event to the two branches.
// Only the events branch writes to Loki, after its replace stages, and the
// counters branch sends nothing on. Each other forward_to of the config is
// a problem: a list that adds loki.write.loki.receiver sends lines to Loki
// with no redaction.
var alloyForwards = []struct {
	head string
	want []string
}{
	{`loki.source.kubernetes_events "events" {`, []string{"loki.process.counters.receiver", "loki.process.events.receiver"}},
	{`loki.process "events" {`, []string{"loki.write.loki.receiver"}},
	{`loki.process "counters" {`, nil},
}

// forwardTo reads a forward_to list of the Alloy config.
var forwardTo = regexp.MustCompile(`\bforward_to\s*=\s*\[([^\]]*)\]`)

// alloyForwardProblems lists each component of alloyForwards whose
// forward_to is not its list (as a set), and a count of forward_to lists in
// the config that is not one for each component of alloyForwards.
func alloyForwardProblems(text string) []string {
	var out []string
	for _, f := range alloyForwards {
		lists := forwardTo.FindAllStringSubmatch(alloyBlock(text, f.head), -1)
		if len(lists) != 1 {
			out = append(out, fmt.Sprintf("%s has %d forward_to lists, want one", f.head, len(lists)))
			continue
		}
		var got []string
		for _, s := range strings.Split(lists[0][1], ",") {
			if s = strings.TrimSpace(s); s != "" {
				got = append(got, s)
			}
		}
		slices.Sort(got)
		if !slices.Equal(got, f.want) {
			out = append(out, fmt.Sprintf("%s forwards to %v, want %v", f.head, got, f.want))
		}
	}
	if n := len(forwardTo.FindAllStringIndex(text, -1)); n != len(alloyForwards) {
		out = append(out, fmt.Sprintf("the Alloy config has %d forward_to lists, want %d (one for each component of the list)", n, len(alloyForwards)))
	}
	return out
}

// alloyCounterReasons are the selectors of the stage.match blocks of
// loki.process "counters" that keep the reason of an Event, in their order.
// Each selects a reason of an alert family with the type and the kind of
// object that the source of the reason writes (values.yaml names the files
// of Kubernetes). Each other Event is counted with the reason other: a
// client that can create Events sets their reason as free text, so a
// reason that is not on the list must not make a new series.
var alloyCounterReasons = []string{
	`{event_reason=~"FailedScheduling|Evicted|FailedMount|FailedMapVolume|FailedAttachVolume|FailedCreatePodSandBox|FailedKillPod", type="Warning", event_kind="Pod"}`,
	`{event_reason="Preempted", type="Normal", event_kind="Pod"}`,
	`{event_reason="ProvisioningFailed", type="Warning", event_kind="PersistentVolumeClaim"}`,
	`{event_reason="VolumeResizeFailed", type="Warning", event_kind=~"PersistentVolumeClaim|Pod"}`,
}

// alloyTypeBound is the selector of the stage.match that gives the type
// other to an Event whose type is not Normal or Warning (the type is free
// text too).
const alloyTypeBound = `{job=~".+", type!~"Normal|Warning"}`

var (
	// alloySelector reads the selector of a stage.match: an Alloy string.
	alloySelector = regexp.MustCompile(`selector\s*=\s*("(?:[^"\\]|\\.)*")`)
	// setsReason finds a stage that sets the label reason.
	setsReason  = regexp.MustCompile(`"reason"\s*=`)
	counterName = regexp.MustCompile(`name\s*=\s*"kube_events_read_total"`)
)

// The values of the label stages of the counters, as values.yaml writes
// them.
const (
	typeOther      = `"type" = "other"`
	reasonOther    = `"reason" = "other"`
	reasonFromLine = `"reason" = ""`
)

// matchSelector returns the selector of a stage.match block, or "".
func matchSelector(b string) string {
	m := alloySelector.FindStringSubmatch(b)
	if m == nil {
		return ""
	}
	s, err := strconv.Unquote(m[1])
	if err != nil {
		return ""
	}
	return s
}

// alloyCounterProblems lists what is wrong with the labels of the counter
// in the Alloy config text: the reason is other, but for the selectors of
// alloyCounterReasons; the type is Normal, Warning or other; the labels
// event_reason and event_kind go before the counter; and there is one
// counter, kube_events_read_total.
func alloyCounterProblems(text string) []string {
	var out []string
	counters := alloyBlock(text, `loki.process "counters" {`)
	metrics := strings.Index(counters, "stage.metrics {")
	if metrics < 0 {
		return []string{"loki.process \"counters\" has no stage.metrics"}
	}
	matches := alloyBlocks(counters, "stage.match {")
	matchAt := func(at int) (alloyBlockAt, bool) {
		for _, m := range matches {
			if at > m.at && at < m.at+len(m.text) {
				return m, true
			}
		}
		return alloyBlockAt{}, false
	}
	other := -1
	for _, b := range alloyBlocks(counters, "stage.static_labels {") {
		if _, in := matchAt(b.at); !in && strings.Contains(b.text, reasonOther) && b.at < metrics {
			other = b.at
		}
	}
	if other < 0 {
		out = append(out, "no stage.static_labels out of a stage.match sets the reason other before the counter")
	}
	var kept []string
	for _, head := range []string{"stage.labels {", "stage.static_labels {"} {
		for _, b := range alloyBlocks(counters, head) {
			if !setsReason.MatchString(b.text) || b.at == other {
				continue
			}
			m, in := matchAt(b.at)
			sel := matchSelector(m.text)
			switch {
			case !in || head != "stage.labels {" || !strings.Contains(b.text, reasonFromLine):
				out = append(out, fmt.Sprintf("a stage sets the reason other than from the Event in a stage.match of the list: %s", b.text))
			case !slices.Contains(alloyCounterReasons, sel):
				out = append(out, fmt.Sprintf("the stage.match %s keeps the reason, but it is not on the list", sel))
			case b.at < other || b.at > metrics:
				out = append(out, fmt.Sprintf("the stage.match %s keeps the reason before the reason other is set, or after the counter", sel))
			}
		}
	}
	for _, m := range matches {
		if l := alloyBlock(m.text, "stage.labels {"); strings.Contains(l, reasonFromLine) {
			kept = append(kept, matchSelector(m.text))
		}
	}
	if !slices.Equal(kept, alloyCounterReasons) {
		out = append(out, fmt.Sprintf("the stage.match blocks that keep the reason are\n %q\nwant\n %q", kept, alloyCounterReasons))
	}
	bound := false
	for _, m := range matches {
		if m.at < metrics && matchSelector(m.text) == alloyTypeBound && strings.Contains(alloyBlock(m.text, "stage.static_labels {"), typeOther) {
			bound = true
		}
	}
	if !bound {
		out = append(out, fmt.Sprintf("no stage.match %s sets the type other before the counter", alloyTypeBound))
	}
	drop := alloyBlock(counters, "stage.label_drop {")
	for _, l := range []string{"job", "instance", "event_reason", "event_kind"} {
		if !strings.Contains(drop, `"`+l+`"`) || strings.Index(counters, "stage.label_drop {") > metrics {
			out = append(out, fmt.Sprintf("the label %s does not go before the counter: stage.label_drop is\n%s", l, drop))
		}
	}
	if n := strings.Count(counters, "metric.counter {"); n != 1 || !counterName.MatchString(alloyBlock(counters, "metric.counter {")) {
		out = append(out, fmt.Sprintf("loki.process \"counters\" has %d metric.counter blocks, want one: kube_events_read_total", n))
	}
	events := alloyBlock(text, `loki.process "events" {`)
	keep := strings.Index(events, "stage.label_keep {")
	bound = false
	for _, m := range alloyBlocks(events, "stage.match {") {
		if m.at < keep && matchSelector(m.text) == alloyTypeBound && strings.Contains(alloyBlock(m.text, "stage.static_labels {"), typeOther) {
			bound = true
		}
	}
	if keep < 0 || !bound {
		out = append(out, fmt.Sprintf("loki.process \"events\": no stage.match %s sets the type other before stage.label_keep: each type makes a stream", alloyTypeBound))
	}
	return out
}

// alloyEventsRBACProblems lists what is wrong with the RBAC objects of
// objs: their keys must be exactly want (objKey), the ClusterRole must have
// alloyEventsRules, and the ClusterRoleBinding must bind the ServiceAccount
// of the chart to it.
func alloyEventsRBACProblems(t *testing.T, objs map[string]object, want []string) []string {
	t.Helper()
	var out, got []string
	for _, k := range sortedKeys(objs) {
		if slices.Contains(rbacKinds, objs[k].Kind) {
			got = append(got, k)
		}
	}
	if !slices.Equal(got, want) {
		out = append(out, fmt.Sprintf("the RBAC objects are %v, want %v", got, want))
	}
	cr, ok := objs[objKey("ClusterRole", "", alloyEventsName)]
	if !ok {
		return append(out, fmt.Sprintf("no ClusterRole/%s", alloyEventsName))
	}
	if g, w := canon(t, cr.Rules()), canon(t, alloyEventsRules); g != w {
		out = append(out, fmt.Sprintf("ClusterRole/%s rules:\n got: %swant: %s", alloyEventsName, g, w))
	}
	b, ok := objs[objKey("ClusterRoleBinding", "", alloyEventsName)]
	if !ok {
		return append(out, fmt.Sprintf("no ClusterRoleBinding/%s", alloyEventsName))
	}
	wantRef := map[string]any{"apiGroup": "rbac.authorization.k8s.io", "kind": "ClusterRole", "name": alloyEventsName}
	if !reflect.DeepEqual(b.Doc["roleRef"], wantRef) {
		out = append(out, fmt.Sprintf("ClusterRoleBinding/%s roleRef %v, want %v", alloyEventsName, b.Doc["roleRef"], wantRef))
	}
	wantSubjects := []any{map[string]any{"kind": "ServiceAccount", "name": alloyEventsName, "namespace": alloyEventsNS}}
	if !reflect.DeepEqual(b.Doc["subjects"], wantSubjects) {
		out = append(out, fmt.Sprintf("ClusterRoleBinding/%s subjects %v, want %v", alloyEventsName, b.Doc["subjects"], wantSubjects))
	}
	return out
}

// valueAt returns the value at the key path of a decoded YAML document, and
// whether the path is there. nestedMap walks the maps before the last key.
func valueAt(doc map[string]any, keys ...string) (any, bool) {
	if len(keys) == 0 {
		return doc, true
	}
	v, ok := nestedMap(doc, keys[:len(keys)-1]...)[keys[len(keys)-1]]
	return v, ok
}

// readYAMLMap decodes a YAML file with one mapping.
func readYAMLMap(t *testing.T, path string) map[string]any {
	t.Helper()
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var m map[string]any
	if err := yaml.Unmarshal(raw, &m); err != nil {
		t.Fatalf("%s: %v", path, err)
	}
	return m
}

// alloyBlock returns the text of the Alloy block that starts with head, up
// to its closing brace, or "" when text has no such block. A brace in a
// string counts too, so each string of the block must hold balanced braces.
func alloyBlock(text, head string) string {
	start := strings.Index(text, head)
	if start < 0 {
		return ""
	}
	depth := 0
	for i := start; i < len(text); i++ {
		switch text[i] {
		case '{':
			depth++
		case '}':
			depth--
			if depth == 0 {
				return text[start : i+1]
			}
		}
	}
	return ""
}

// alloyBlockAt is a block of Alloy config and its offset in the text that
// holds it.
type alloyBlockAt struct {
	at   int
	text string
}

// alloyBlocks returns each block of text that starts with head, in their
// order, with its offset. The search goes on after the end of each block,
// so a block in a block is not in the list. It stops at a block with no
// closing brace.
func alloyBlocks(text, head string) []alloyBlockAt {
	var out []alloyBlockAt
	for at := 0; ; {
		i := strings.Index(text[at:], head)
		if i < 0 {
			return out
		}
		b := alloyBlock(text[at+i:], head)
		if b == "" {
			return out
		}
		out = append(out, alloyBlockAt{at: at + i, text: b})
		at += i + len(b)
	}
}

// namespaceRelabelProblems lists each relabel rule of rules (the
// metricRelabelings of a ServiceMonitor endpoint) that writes the label
// namespace, drops it or does not keep it. Prometheus anchors the regex of
// a rule, and its default is (.*).
func namespaceRelabelProblems(rules any) []string {
	list, _ := rules.([]any)
	var out []string
	for _, r := range list {
		m, _ := r.(map[string]any)
		action, _ := m["action"].(string)
		expr, _ := m["regex"].(string)
		if expr == "" {
			expr = "(.*)"
		}
		matched, err := regexp.MatchString("^(?:"+expr+")$", "namespace")
		matches := err == nil && matched
		switch {
		case m["targetLabel"] == "namespace" && action != "labeldrop" && action != "labelkeep":
			out = append(out, fmt.Sprintf("the relabel rule %v writes namespace", m))
		case action == "labeldrop" && matches:
			out = append(out, fmt.Sprintf("the relabel rule %v drops namespace", m))
		case action == "labelkeep" && !matches:
			out = append(out, fmt.Sprintf("the relabel rule %v does not keep namespace", m))
		}
	}
	return out
}

// containerArgs returns the args of the container name in a Deployment
// document.
func containerArgs(doc map[string]any, name string) []string {
	cs, _ := valueAt(doc, "spec", "template", "spec", "containers")
	list, _ := cs.([]any)
	for _, c := range list {
		m, _ := c.(map[string]any)
		if m["name"] == name {
			return stringsOf(m["args"])
		}
	}
	return nil
}

func TestAlloyEventsRBAC(t *testing.T) {
	t.Parallel()
	root := testutil.RepoRoot(t)
	addon := filepath.Join(root, alloyEventsAddon)

	t.Run("rbac.yaml grants list and watch on the Events to the ServiceAccount of the chart", func(t *testing.T) {
		objs := readObjects(t, filepath.Join(addon, "rbac.yaml"))
		errorAll(t, alloyEventsRBACProblems(t, objs, []string{
			objKey("ClusterRole", "", alloyEventsName),
			objKey("ClusterRoleBinding", "", alloyEventsName),
		}))
		if got := sortedKeys(objs); len(got) != 2 {
			t.Errorf("rbac.yaml holds %v, want the ClusterRole and the ClusterRoleBinding only", got)
		}
	})

	t.Run("the kustomization renders rbac.yaml", func(t *testing.T) {
		if res := kustomizationResources(t, addon); !slices.Contains(res, "rbac.yaml") {
			t.Errorf("kustomization.yaml resources %v, want rbac.yaml in them", res)
		}
	})

	t.Run("the release name is the name of the ServiceAccount that rbac.yaml binds", func(t *testing.T) {
		chartPinVersion(t, addon, "alloy")
		spec := readYAMLMap(t, filepath.Join(addon, "chart.yaml"))
		name, _ := valueAt(spec, "metadata", "name")
		ns, _ := valueAt(spec, "metadata", "namespace")
		if name != alloyEventsName || ns != alloyEventsNS {
			t.Errorf("chart.yaml metadata %v/%v, want %s/%s: the chart names its ServiceAccount after the release", ns, name, alloyEventsNS, alloyEventsName)
		}
	})

	values := readYAMLMap(t, filepath.Join(addon, "values.yaml"))

	t.Run("the values turn the RBAC of the chart off and run one reader", func(t *testing.T) {
		for _, v := range alloyEventsValues {
			if got, ok := valueAt(values, v.path...); !ok || !reflect.DeepEqual(got, v.want) {
				t.Errorf("values.yaml %s = %v, want %v: %s", strings.Join(v.path, "."), got, v.want, v.why)
			}
		}
		for _, p := range alloyEventsNameValues {
			if got, ok := valueAt(values, p...); ok && got != nil {
				t.Errorf("values.yaml sets %s = %v: the ServiceAccount of the chart then has another name than the subject of rbac.yaml", strings.Join(p, "."), got)
			}
		}
	})

	t.Run("the values hold no {{: the chart runs tpl on the Alloy config", func(t *testing.T) {
		raw, err := os.ReadFile(filepath.Join(addon, "values.yaml"))
		if err != nil {
			t.Fatal(err)
		}
		if i := strings.Index(string(raw), "{{"); i >= 0 {
			t.Errorf("values.yaml holds {{ at byte %d: the chart runs tpl on alloy.configMap.content, so a template action there changes the config or fails the render", i)
		}
	})

	t.Run("each component forwards to exactly its list", func(t *testing.T) {
		content, _ := valueAt(values, "alloy", "configMap", "content")
		text, _ := content.(string)
		errorAll(t, alloyForwardProblems(text))
	})

	t.Run("only the counters drop an Event older than 5 minutes, before they count it", func(t *testing.T) {
		content, _ := valueAt(values, "alloy", "configMap", "content")
		text, _ := content.(string)
		counters := alloyBlock(text, `loki.process "counters" {`)
		drop, metrics := strings.Index(counters, "stage.drop {"), strings.Index(counters, "stage.metrics {")
		if drop < 0 || metrics < 0 || drop > metrics || !olderThan5m.MatchString(alloyBlock(counters, "stage.drop {")) {
			t.Errorf("loki.process \"counters\" must drop an Event older than 5 minutes before its first stage.metrics: a new pod sends the last hour again:\n%s", counters)
		}
		events := alloyBlock(text, `loki.process "events" {`)
		if events == "" || strings.Contains(events, "stage.drop") {
			t.Errorf("loki.process \"events\" must exist and drop nothing: after a gap Loki gets the Events that the apiserver still holds:\n%s", events)
		}
	})

	t.Run("no relabel rule changes the namespace of the counters", func(t *testing.T) {
		rules, _ := valueAt(values, "serviceMonitor", "metricRelabelings")
		for _, p := range namespaceRelabelProblems(rules) {
			t.Errorf("values.yaml serviceMonitor.metricRelabelings: %s. The ServiceMonitor has honorLabels: true, so namespace is the namespace of the Event", p)
		}
	})

	t.Run("an Event with no namespace is counted in the namespace _cluster", func(t *testing.T) {
		content, _ := valueAt(values, "alloy", "configMap", "content")
		text, _ := content.(string)
		counters := alloyBlock(text, `loki.process "counters" {`)
		metrics := strings.Index(counters, "stage.metrics {")
		found := false
		for _, b := range alloyBlocks(counters, "stage.match {") {
			if b.at < metrics && strings.Contains(b.text, `namespace=\"\"`) &&
				strings.Contains(alloyBlock(b.text, "stage.static_labels {"), `"namespace" = "_cluster"`) {
				found = true
			}
		}
		if metrics < 0 || !found {
			t.Errorf("loki.process \"counters\" must set the namespace _cluster on an Event with no namespace before its first stage.metrics: else the scrape adds the namespace of the target (honorLabels):\n%s", counters)
		}
	})

	t.Run("the counter keeps only known types and reasons", func(t *testing.T) {
		content, _ := valueAt(values, "alloy", "configMap", "content")
		text, _ := content.(string)
		errorAll(t, alloyCounterProblems(text))
	})
}

// TestAlloyCounterProblemsMutants changes one block of the Alloy config of
// values.yaml in ways that must each give a problem.
func TestAlloyCounterProblemsMutants(t *testing.T) {
	t.Parallel()
	values := readYAMLMap(t, filepath.Join(testutil.RepoRoot(t), alloyEventsAddon, "values.yaml"))
	content, _ := valueAt(values, "alloy", "configMap", "content")
	text, _ := content.(string)
	if p := alloyCounterProblems(text); len(p) != 0 {
		t.Fatalf("values.yaml has problems: %v", p)
	}
	const counters, events = `loki.process "counters" {`, `loki.process "events" {`
	for _, m := range []struct{ name, head, old, new string }{
		{"no reason other", counters, `values = { "reason" = "other" }`, `values = { "kept" = "other" }`},
		{"the reason of each Event", counters, `"event_kind" = "kind" }`, `"event_kind" = "kind", "reason" = "" }`},
		{"Preempted as a Warning", counters, `type=\"Normal\"`, `type=\"Warning\"`},
		{"a family of any kind", counters, `FailedKillPod\", type=\"Warning\", event_kind=\"Pod\"`, `FailedKillPod\", type=\"Warning\"`},
		{"a match of any reason", counters, `event_reason=\"ProvisioningFailed\"`, `event_reason=~\".+\"`},
		{"no type bound", counters, `values = { "type" = "other" }`, `values = { "kind" = "other" }`},
		{"the kind stays", counters, `"event_reason", "event_kind"]`, `"event_reason"]`},
		{"a second counter", counters, `metric.counter {`, "metric.counter {\n      name = \"kube_events_warning_total\"\n    }\n    metric.counter {"},
		{"no type bound for the streams", events, `values = { "type" = "other" }`, `values = { "kind" = "other" }`},
	} {
		block := alloyBlock(text, m.head)
		if n := strings.Count(block, m.old); n != 1 {
			t.Errorf("mutant %q: the old text is %d times in %s, want once", m.name, n, m.head)
			continue
		}
		mutated := strings.Replace(text, block, strings.Replace(block, m.old, m.new, 1), 1)
		if p := alloyCounterProblems(mutated); len(p) == 0 {
			t.Errorf("mutant %q: alloyCounterProblems finds no problem", m.name)
		}
	}
}

// TestAlloyForwardProblemsMutants changes the forward_to lists of the Alloy
// config of values.yaml in ways that must each give a problem.
func TestAlloyForwardProblemsMutants(t *testing.T) {
	t.Parallel()
	values := readYAMLMap(t, filepath.Join(testutil.RepoRoot(t), alloyEventsAddon, "values.yaml"))
	content, _ := valueAt(values, "alloy", "configMap", "content")
	text, _ := content.(string)
	if p := alloyForwardProblems(text); len(p) != 0 {
		t.Fatalf("values.yaml has problems: %v", p)
	}
	const source, counters, write = `loki.source.kubernetes_events "events" {`, `loki.process "counters" {`, `loki.write "loki" {`
	for _, m := range []struct{ name, head, old, new string }{
		{"the source writes to Loki", source, `loki.process.counters.receiver]`, `loki.process.counters.receiver, loki.write.loki.receiver]`},
		{"the counters write to Loki", counters, `forward_to = []`, `forward_to = [loki.write.loki.receiver]`},
		{"the source skips the counters", source, `, loki.process.counters.receiver]`, `]`},
		{"a second source that writes to Loki", write, write, "loki.source.kubernetes_events \"raw\" {\n  forward_to = [loki.write.loki.receiver]\n}\n\n" + write},
	} {
		block := alloyBlock(text, m.head)
		if n := strings.Count(block, m.old); n != 1 {
			t.Errorf("mutant %q: the old text is %d times in %s, want once", m.name, n, m.head)
			continue
		}
		mutated := strings.Replace(text, block, strings.Replace(block, m.old, m.new, 1), 1)
		if p := alloyForwardProblems(mutated); len(p) == 0 {
			t.Errorf("mutant %q: alloyForwardProblems finds no problem", m.name)
		}
	}
}

// TestAlloyEventsRenderGrantsOnlyTheEvents renders the pinned chart through
// the addon's own generator (khelm, so it downloads the chart). The render
// holds the RBAC of rbac.yaml and the ServiceAccount of the chart, and no
// other Role or binding, no CRD, one Deployment with one replica that sends
// no usage data, and the ServiceMonitor.
func TestAlloyEventsRenderGrantsOnlyTheEvents(t *testing.T) {
	t.Parallel()
	if os.Getenv("CI") == "" && os.Getenv(onlineTestsEnv) == "" {
		t.Skipf("downloads the pinned chart: runs on CI, or with %s=1", onlineTestsEnv)
	}
	root := testutil.RepoRoot(t)
	requireRenderToolchain(t, root, "the alloy-events render gate")
	if !render.InProcessAvailable() {
		plugin := filepath.Join(config.KustomizePluginHome(projectPaths(root)), "khelm.mgoltzsche.github.com", "v2", "chartrenderer", "ChartRenderer")
		if _, err := os.Stat(plugin); err != nil {
			t.Fatalf("khelm exec plugin missing at %s (b install): the render gate cannot render the chart", plugin)
		}
	}
	dir := t.TempDir()
	if err := copyTree(filepath.Join(root, alloyEventsAddon), dir); err != nil {
		t.Fatal(err)
	}
	var stderr strings.Builder
	out, err := render.Build(context.Background(), dir, render.Options{
		Paths:      projectPaths(root),
		EnableExec: true,
		Env:        []string{"KHELM_TRUST_ANY_REPO=true"},
		Stderr:     &stderr,
	})
	if err != nil {
		t.Fatalf("render of %s failed: %v\n%s", alloyEventsAddon, err, stderr.String())
	}
	objs := decodeObjects(t, out)
	errorAll(t, alloyEventsRBACProblems(t, objs, []string{
		objKey("ClusterRole", "", alloyEventsName),
		objKey("ClusterRoleBinding", "", alloyEventsName),
		objKey("ServiceAccount", alloyEventsNS, alloyEventsName),
	}))
	for _, k := range sortedKeys(objs) {
		if objs[k].Kind == "CustomResourceDefinition" {
			t.Errorf("the render holds %s: the addon installs no CRD", k)
		}
	}
	if sm, ok := objs[objKey("ServiceMonitor", alloyEventsNS, alloyEventsName)]; !ok {
		t.Errorf("no ServiceMonitor %s/%s in the render: have %v", alloyEventsNS, alloyEventsName, sortedKeys(objs))
	} else {
		// values.yaml depends on honorLabels: true. Without it the scrape
		// renames the namespace of a counter to exported_namespace.
		eps, _ := valueAt(sm.Doc, "spec", "endpoints")
		list, _ := eps.([]any)
		if len(list) == 0 {
			t.Errorf("ServiceMonitor %s has no endpoint", alloyEventsName)
		}
		for _, e := range list {
			m, _ := e.(map[string]any)
			if m["honorLabels"] != true {
				t.Errorf("ServiceMonitor %s: an endpoint has honorLabels %v, want true: the namespace of the counters (values.yaml) depends on it", alloyEventsName, m["honorLabels"])
			}
			for _, p := range namespaceRelabelProblems(m["metricRelabelings"]) {
				t.Errorf("ServiceMonitor %s: %s", alloyEventsName, p)
			}
		}
	}
	dep, ok := objs[objKey("Deployment", alloyEventsNS, alloyEventsName)]
	if !ok {
		t.Fatalf("no Deployment %s/%s in the render: have %v", alloyEventsNS, alloyEventsName, sortedKeys(objs))
	}
	for _, c := range []struct {
		path []string
		want any
	}{
		{[]string{"spec", "replicas"}, 1},
		{[]string{"spec", "strategy", "type"}, "Recreate"},
		{[]string{"spec", "template", "spec", "serviceAccountName"}, alloyEventsName},
	} {
		if got, _ := valueAt(dep.Doc, c.path...); !reflect.DeepEqual(got, c.want) {
			t.Errorf("Deployment %s: %s = %v, want %v", alloyEventsName, strings.Join(c.path, "."), got, c.want)
		}
	}
	if args := containerArgs(dep.Doc, "alloy"); !slices.Contains(args, "--disable-reporting") {
		t.Errorf("the container alloy of Deployment %s has no --disable-reporting: %v", alloyEventsName, args)
	}
}
