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
// It pins the component set of the Alloy config and the forward_to list of
// each component: another component or list can send lines to Loki with no
// redaction. It also checks that the allow-list of the messages (in
// loki.process "events") has the same reasons as the counter.
//
// TestAlloyEventsRBAC is offline: it reads rbac.yaml, values.yaml,
// chart.yaml and kustomization.yaml of the addon.
// TestAlloyEventsRenderGrantsOnlyTheEvents renders the addon (khelm
// downloads the pinned chart): it runs on CI, and with LOK8S_ONLINE_TESTS=1.
// alloy_events_redact_test.go runs the stages that change the messages.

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

// alloyComponents is the component set of the Alloy config: the kind and
// the label of each block at the top level, sorted. Each other component
// can send lines to Loki with no redaction: a second source, a second
// loki.write, a module (declare, import).
var alloyComponents = []string{
	`loki.process "counters"`,
	`loki.process "events"`,
	`loki.source.kubernetes_events "events"`,
	`loki.write "loki"`,
}

// alloyReceivers are the receivers that a forward_to list can name.
var alloyReceivers = []string{"loki.process.counters.receiver", "loki.process.events.receiver", "loki.write.loki.receiver"}

// alloyForwards is the forward_to list of each component of the Alloy
// config, as a sorted set. The source sends each Event to the two branches.
// Only the events branch writes to Loki, after its stages that change the
// message, and the counters branch sends nothing on. A list that adds
// loki.write.loki.receiver sends lines to Loki with no redaction.
var alloyForwards = []struct {
	component string
	want      []string
}{
	{`loki.source.kubernetes_events "events"`, []string{"loki.process.counters.receiver", "loki.process.events.receiver"}},
	{`loki.process "events"`, []string{"loki.write.loki.receiver"}},
	{`loki.process "counters"`, nil},
}

// forwardToAttr finds the attribute forward_to in the mask of the config.
var forwardToAttr = regexp.MustCompile(`\bforward_to\s*=\s*`)

// alloyForwardProblems lists what is wrong with the components of the Alloy
// config text and their forward_to: the component set must be
// alloyComponents; no block may be a module (declare, argument, import.*);
// the config must have one loki.write; each forward_to must be a literal
// list of alloyReceivers (not an expression such as array.concat or
// argument.receivers.value); and each component of alloyForwards must have
// one forward_to with exactly its list (as a set).
func alloyForwardProblems(text string) []string {
	heads, out := alloyHeads(text)
	var components []string
	writes := 0
	for _, h := range heads {
		if h.depth == 0 {
			components = append(components, h.name())
		}
		if h.kind == "declare" || h.kind == "argument" || strings.HasPrefix(h.kind, "import.") {
			out = append(out, fmt.Sprintf("the block %s: a module can send lines to Loki with no redaction", h.name()))
		}
		if h.kind == "loki.write" {
			writes++
		}
	}
	slices.Sort(components)
	if !slices.Equal(components, alloyComponents) {
		out = append(out, fmt.Sprintf("the components are %q, want %q", components, alloyComponents))
	}
	if writes != 1 {
		out = append(out, fmt.Sprintf("the config has %d loki.write blocks, want one", writes))
	}
	mask := alloyMask(text)
	lists := map[string][][]string{}
	for _, at := range forwardToAttr.FindAllStringIndex(mask, -1) {
		owner := "the top level"
		for _, h := range heads {
			if h.depth == 0 && h.start <= at[0] && at[0] < h.end {
				owner = h.name()
			}
		}
		items, ok := literalReceivers(mask[at[1]:])
		if !ok {
			line, _, _ := strings.Cut(text[at[0]:], "\n")
			out = append(out, fmt.Sprintf("%s: %q is not a literal list of the receivers %v", owner, strings.TrimSpace(line), alloyReceivers))
			continue
		}
		lists[owner] = append(lists[owner], items)
	}
	for _, f := range alloyForwards {
		l := lists[f.component]
		if len(l) != 1 {
			out = append(out, fmt.Sprintf("%s has %d forward_to lists, want one", f.component, len(l)))
			continue
		}
		got := slices.Clone(l[0])
		slices.Sort(got)
		if !slices.Equal(got, f.want) {
			out = append(out, fmt.Sprintf("%s forwards to %v, want %v", f.component, got, f.want))
		}
	}
	return out
}

// literalReceivers reads the value at the start of s (the mask after
// "forward_to ="): "[", names of alloyReceivers split by commas, "]", and
// nothing more on the line. It tells false for each other value.
func literalReceivers(s string) ([]string, bool) {
	if !strings.HasPrefix(s, "[") {
		return nil, false
	}
	end := strings.IndexByte(s, ']')
	if end < 0 {
		return nil, false
	}
	if rest, _, _ := strings.Cut(s[end+1:], "\n"); strings.TrimSpace(rest) != "" {
		return nil, false
	}
	out := []string{}
	for item := range strings.SplitSeq(s[1:end], ",") {
		item = strings.TrimSpace(item)
		if item == "" {
			continue
		}
		if !slices.Contains(alloyReceivers, item) {
			return nil, false
		}
		out = append(out, item)
	}
	return out, true
}

// The selectors of the stage.match blocks of loki.process "events" after
// the stage.match blocks that keep the reason:
//   - alloyShape gives the label writer_shape (its stage.regex reads all of
//     the line as the writer writes it) to an Event with a kept reason;
//   - alloyShapeReset gives the reason other to an Event with a kept reason
//     and no such label: its decoded fields are not the fields of the
//     writer;
//   - alloyProbeLabel gives the label probe_reason (its stage.regex reads
//     the reason in the line) to an Event whose decoded reason is exactly
//     a probe reason;
//   - alloyProbe drops the message of an Event with that label, but for the
//     kind of the probe;
//   - alloyGate drops the message of each other Event with the reason
//     other: the Events that are not on the allow-list.
//
// alloyProbe and alloyGate read the same label with the same regexp, so
// each Event with the reason other gets exactly one of them.
const (
	alloyShape      = `{job=~".+", reason!="other"}`
	alloyShapeReset = `{job=~".+", reason!="other", writer_shape!="msg"}`
	alloyProbeLabel = `{reason="other", event_reason=~"Unhealthy|ProbeWarning"}`
	alloyProbe      = `{reason="other", probe_reason=~"Unhealthy|ProbeWarning"}`
	alloyGate       = `{reason="other", probe_reason!~"Unhealthy|ProbeWarning"}`
)

// alloyGateProblems lists what is wrong with the allow-list of the messages
// in the Alloy config text. loki.process "events" must set the label reason
// as the counters do: its first stage.logfmt and stage.labels are the ones
// of the counters, a stage.static_labels out of a stage.match sets the
// reason other, and then the stage.match blocks that keep the reason are
// alloyCounterReasons in their order (alloyCounterProblems checks the
// counters against the same list). After them come the stage.match
// alloyShape with the stage.regex of the label writer_shape and the
// stage.match alloyShapeReset that sets the reason other, then the
// stage.match alloyProbeLabel with the stage.regex of the label
// probe_reason, then alloyProbe with the mark of the probe Events and
// alloyGate with allowMark.
func alloyGateProblems(text string) []string {
	var out []string
	events := alloyBlock(text, `loki.process "events" {`)
	counters := alloyBlock(text, `loki.process "counters" {`)
	for _, head := range []string{"stage.logfmt {", "stage.labels {"} {
		if e, c := alloyBlock(events, head), alloyBlock(counters, head); e == "" || e != c {
			out = append(out, fmt.Sprintf("the first %s of the events is %q, want the one of the counters %q", strings.TrimSuffix(head, " {"), e, c))
		}
	}
	matches := alloyBlocks(events, "stage.match {")
	inMatch := func(at int) bool {
		for _, m := range matches {
			if at > m.at && at < m.at+len(m.text) {
				return true
			}
		}
		return false
	}
	other := -1
	for _, b := range alloyBlocks(events, "stage.static_labels {") {
		if other < 0 && !inMatch(b.at) && strings.Contains(b.text, reasonOther) {
			other = b.at
		}
	}
	if other < 0 {
		out = append(out, `no stage.static_labels out of a stage.match sets the reason other in loki.process "events"`)
	}
	var kept []string
	last := -1
	for _, m := range matches {
		if l := alloyBlock(m.text, "stage.labels {"); strings.Contains(l, reasonFromLine) {
			kept = append(kept, matchSelector(m.text))
			if m.at < other {
				out = append(out, fmt.Sprintf("the stage.match %s of the events keeps the reason before the reason other is set", matchSelector(m.text)))
			}
			last = m.at
		}
	}
	if !slices.Equal(kept, alloyCounterReasons) {
		out = append(out, fmt.Sprintf("the stage.match blocks of the events that keep the reason are\n %q\nwant the list of the counters\n %q", kept, alloyCounterReasons))
	}
	// at returns the offset of the first stage.match with the selector sel
	// whose block head holds the text in, or -1.
	at := func(sel, head, in string) int {
		for _, m := range matches {
			if matchSelector(m.text) == sel && strings.Contains(alloyBlock(m.text, head), in) {
				return m.at
			}
		}
		return -1
	}
	shape := at(alloyShape, "stage.regex {", "(?P<writer_shape>msg)")
	reset := at(alloyShapeReset, "stage.static_labels {", reasonOther)
	if last < 0 || shape < last || reset < shape {
		out = append(out, fmt.Sprintf("after the stage.match blocks that keep the reason, want the stage.match %s with the stage.regex of the label writer_shape, and after it %s that sets the reason other", alloyShape, alloyShapeReset))
	}
	label := at(alloyProbeLabel, "stage.regex {", "(?P<probe_reason>")
	probe := at(alloyProbe, "stage.replace {", `"<message dropped>"`)
	gate := at(alloyGate, "stage.replace {", `"`+allowMark+`"`)
	if last < 0 || label < reset || probe < label || gate < label {
		out = append(out, fmt.Sprintf("after the stage.match blocks that keep the reason, want the stage.match %s with the stage.regex of the label probe_reason, and after it %s that changes the message into the mark of the probe Events and %s that changes it into %s", alloyProbeLabel, alloyProbe, alloyGate, allowMark))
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

// alloyBlock returns the text of the first Alloy block that starts with
// head, up to its closing brace, or "" when text has no such block. The
// head is found as alloyHeadStarts finds it: a head in a comment or in a
// string is no block, so a copy of a block in a comment or a string cannot
// stand in for the block that Alloy runs. A brace in a string or a comment
// does not count.
func alloyBlock(text, head string) string {
	starts := alloyHeadStarts(text, head)
	if len(starts) == 0 {
		return ""
	}
	return alloyBlockFrom(text, alloyMask(text), starts[0])
}

// alloyHeadStarts returns the offset of each head of a block in text that
// reads as head, in their order. Between two words of head, the text can
// hold any spaces and line breaks, also none (loki.process "events" and a
// "{" on the next line). A head in a comment or in a string does not count:
// Alloy runs neither. The character before a head is no letter, digit, "_"
// or ".", so the head stage.match is not in xstage.match.
func alloyHeadStarts(text, head string) []int {
	words := strings.Fields(head)
	for i, w := range words {
		words[i] = regexp.QuoteMeta(w)
	}
	re := regexp.MustCompile(strings.Join(words, `\s*`))
	code, mask := alloyCode(text), alloyMask(text)
	var out []int
	for _, m := range re.FindAllStringIndex(code, -1) {
		at := m[0]
		// alloyMask changes the content of a string into spaces, and
		// alloyCode keeps it: a head whose first character differs in the
		// two is in a string.
		if code[at] != mask[at] {
			continue
		}
		if at > 0 {
			if c := code[at-1]; c == '_' || c == '.' || c >= '0' && c <= '9' || c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' {
				continue
			}
		}
		out = append(out, at)
	}
	return out
}

// alloyBlockFrom returns the text of the block that starts at the offset
// start of text, up to its closing brace, or "" when the brace is not
// closed. It counts the braces of mask, the alloyMask of text.
func alloyBlockFrom(text, mask string, start int) string {
	depth := 0
	for i := start; i < len(mask); i++ {
		switch mask[i] {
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
// order, with its offset. A head in a comment or in a string is no block, as
// in alloyBlock. The search goes on after the end of each block, so a block
// in a block is not in the list. It stops at a block with no closing brace.
func alloyBlocks(text, head string) []alloyBlockAt {
	mask := alloyMask(text)
	var out []alloyBlockAt
	end := 0
	for _, at := range alloyHeadStarts(text, head) {
		if at < end {
			continue
		}
		b := alloyBlockFrom(text, mask, at)
		if b == "" {
			return out
		}
		out = append(out, alloyBlockAt{at: at, text: b})
		end = at + len(b)
	}
	return out
}

// alloyMask returns text with the content of each string and each comment
// changed into spaces: a brace, a keyword or a "//" in them does not count.
// The length and the newlines stay, so an offset in the mask is the same
// offset in text. A string is in double quotes (with backslash escapes) or
// in backticks (raw). A comment starts with "//" or is in "/*" and "*/".
func alloyMask(text string) string {
	return alloyBlank(text, true)
}

// alloyCode returns text with each comment changed into spaces, as
// alloyMask does, but the content of each string stays.
func alloyCode(text string) string {
	return alloyBlank(text, false)
}

// alloyBlank changes each comment of text into spaces, and the content of
// each string too when strs is true.
func alloyBlank(text string, strs bool) string {
	b := []byte(text)
	blank := func(i int) {
		if b[i] != '\n' {
			b[i] = ' '
		}
	}
	str := func(i int) {
		if strs {
			blank(i)
		}
	}
	for i := 0; i < len(b); i++ {
		switch {
		case b[i] == '"':
			for i++; i < len(b) && b[i] != '"'; i++ {
				if b[i] == '\\' && i+1 < len(b) {
					str(i)
					i++
				}
				str(i)
			}
		case b[i] == '`':
			for i++; i < len(b) && b[i] != '`'; i++ {
				str(i)
			}
		case b[i] == '/' && i+1 < len(b) && b[i+1] == '/':
			for ; i < len(b) && b[i] != '\n'; i++ {
				blank(i)
			}
		case b[i] == '/' && i+1 < len(b) && b[i+1] == '*':
			for ; i < len(b) && (b[i] != '*' || i+1 >= len(b) || b[i+1] != '/'); i++ {
				blank(i)
			}
			if i+1 < len(b) {
				blank(i)
				blank(i + 1)
				i++
			}
		}
	}
	return string(b)
}

// alloyHead is a block of an Alloy config: its kind (the name before its
// label), its label ("" when it has none), its depth (0 for a component),
// and the offsets of the start of its head and of its closing brace.
type alloyHead struct {
	kind, label string
	depth       int
	start, end  int
}

// name is the kind and the quoted label of the block, as the config writes
// them.
func (h alloyHead) name() string {
	if h.label == "" {
		return h.kind
	}
	return h.kind + " " + strconv.Quote(h.label)
}

// alloyHeadRE reads the head of a block in the mask: a name of words with
// dots, and a label in quotes or none.
var alloyHeadRE = regexp.MustCompile(`^([A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*)(?:\s+("[^"\n]*"))?$`)

// alloyHeads returns each block of the Alloy config text, at each depth, in
// the order of their start. An opening brace after "=" starts an object
// value, not a block. It also returns a problem for a brace with a head
// that is not a name and a label, and for a brace that is not closed or
// that closes nothing.
func alloyHeads(text string) ([]alloyHead, []string) {
	m := alloyMask(text)
	var out []alloyHead
	var problems []string
	// open holds, for each open brace, the index of its block in out, or
	// -1 for an object value.
	var open []int
	for i := 0; i < len(m); i++ {
		switch m[i] {
		case '{':
			j := strings.LastIndexAny(m[:i], "\n{},") + 1
			raw := m[j:i]
			head := strings.TrimSpace(raw)
			if strings.HasSuffix(head, "=") {
				open = append(open, -1)
				continue
			}
			sub := alloyHeadRE.FindStringSubmatchIndex(head)
			if sub == nil {
				problems = append(problems, fmt.Sprintf("a block with a head that is not a name and a label: %q", strings.TrimSpace(text[j:i])))
				open = append(open, -1)
				continue
			}
			at := j + len(raw) - len(strings.TrimLeft(raw, " \t\r\n"))
			h := alloyHead{kind: head[sub[2]:sub[3]], start: at, end: -1}
			if sub[4] >= 0 {
				h.label = text[at+sub[4]+1 : at+sub[5]-1]
			}
			for _, o := range open {
				if o >= 0 {
					h.depth++
				}
			}
			out = append(out, h)
			open = append(open, len(out)-1)
		case '}':
			if len(open) == 0 {
				problems = append(problems, "a closing brace that closes no block")
				continue
			}
			if o := open[len(open)-1]; o >= 0 {
				out[o].end = i
			}
			open = open[:len(open)-1]
		}
	}
	if len(open) != 0 {
		problems = append(problems, fmt.Sprintf("%d blocks are not closed", len(open)))
	}
	return out, problems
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

	t.Run("the components are the list, and each forwards to exactly its list", func(t *testing.T) {
		content, _ := valueAt(values, "alloy", "configMap", "content")
		text, _ := content.(string)
		errorAll(t, alloyForwardProblems(text))
	})

	t.Run("the allow-list of the messages has the reasons of the counter", func(t *testing.T) {
		content, _ := valueAt(values, "alloy", "configMap", "content")
		text, _ := content.(string)
		errorAll(t, alloyGateProblems(text))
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

// TestAlloyForwardProblemsMutants changes the components and the forward_to
// lists of the Alloy config of values.yaml in ways that must each give a
// problem. want is a part of the text of that problem, so each check of
// alloyForwardProblems has a mutant that only it finds.
func TestAlloyForwardProblemsMutants(t *testing.T) {
	t.Parallel()
	values := readYAMLMap(t, filepath.Join(testutil.RepoRoot(t), alloyEventsAddon, "values.yaml"))
	content, _ := valueAt(values, "alloy", "configMap", "content")
	text, _ := content.(string)
	if p := alloyForwardProblems(text); len(p) != 0 {
		t.Fatalf("values.yaml has problems: %v", p)
	}
	const source, counters, write = `loki.source.kubernetes_events "events" {`, `loki.process "counters" {`, `loki.write "loki" {`
	for _, m := range []struct{ name, head, old, new, want string }{
		{"the source writes to Loki", source, `loki.process.counters.receiver]`, `loki.process.counters.receiver, loki.write.loki.receiver]`, "forwards to"},
		{"the counters write to Loki", counters, `forward_to = []`, `forward_to = [loki.write.loki.receiver]`, "forwards to"},
		{"the source skips the counters", source, `, loki.process.counters.receiver]`, `]`, "forwards to"},
		{"a second source that writes to Loki", write, write,
			"loki.source.kubernetes_events \"raw\" {\n  forward_to = [loki.write.loki.receiver]\n}\n\n" + write, "the components are"},
		{"a component that sends nothing", write, write,
			"prometheus.exporter.self \"alloy\" {\n}\n\n" + write, "the components are"},
		{"a new source that forwards through array.concat", write, write,
			"loki.source.kubernetes_events \"raw\" {\n  forward_to = array.concat([loki.write.loki.receiver], [])\n}\n\n" + write, "is not a literal list"},
		{"the source forwards through array.concat", source,
			`forward_to = [loki.process.events.receiver, loki.process.counters.receiver]`,
			`forward_to = array.concat([loki.process.events.receiver], [loki.process.counters.receiver])`, "is not a literal list"},
		{"a declare block with argument.receivers.value", write, write,
			"declare \"relay\" {\n  argument \"receivers\" {\n    optional = false\n  }\n\n  loki.source.kubernetes_events \"raw\" {\n    forward_to = argument.receivers.value\n  }\n}\n\n" + write, `the block declare "relay"`},
		{"an import block", write, write,
			"import.git \"mods\" {\n  repository = \"https://git.example/mods.git\"\n}\n\n" + write, `the block import.git "mods"`},
		{"a second loki.write", write, write,
			"loki.write \"raw\" {\n  endpoint {\n    url = \"http://loki.monitoring:3100/loki/api/v1/push\"\n  }\n}\n\n" + write, "loki.write blocks"},
	} {
		block := alloyBlock(text, m.head)
		if n := strings.Count(block, m.old); n != 1 {
			t.Errorf("mutant %q: the old text is %d times in %s, want once", m.name, n, m.head)
			continue
		}
		mutated := strings.Replace(text, block, strings.Replace(block, m.old, m.new, 1), 1)
		p := alloyForwardProblems(mutated)
		if !slices.ContainsFunc(p, func(s string) bool { return strings.Contains(s, m.want) }) {
			t.Errorf("mutant %q: alloyForwardProblems finds no problem with %q: %q", m.name, m.want, p)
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
