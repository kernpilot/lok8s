package bootstrap

// helmhooks.go: the Helm hooks of an entry (bash: bootstrap::_hooks_plan,
// bootstrap::_hooks_recreate and the helpers next to them).
//
// The render of a chart (khelm) puts the hooks of the chart into the
// manifest, next to its other objects: each object with the annotation
// helm.sh/hook. Helm creates a hook only at its events, and first deletes
// the copy of the run before (the delete policy before-hook-creation is the
// default). A server-side apply of the render does neither. It applies a
// hook Job in place: the apply fails (the template of a Job is immutable),
// or the Job does not run again. It also applies the hooks of events that
// an install or an upgrade never runs: a test Pod, or a pre-delete Job that
// then runs at each apply.
//
// lo reads the events of each hook: a list separated by commas, each event
// trimmed and in lower case, as Helm reads it.
//
//   - An event of an install or an upgrade (pre-install, post-install,
//     pre-upgrade, post-upgrade): lo creates the hook again at each apply,
//     whatever its delete policy. Before the apply it reads the live copies
//     and deletes each copy that has the annotation helm.sh/hook. A live
//     object with the same name and without the annotation is not deleted:
//     a [warn] line names it, and the apply takes it in place.
//   - Only events of a test, a delete or a rollback: lo leaves the hook out
//     of the apply. lo never runs these events.
//   - An event that lo does not know (crd-install, an event of Helm 2): lo
//     applies the object as an object without a hook, with a [warn] line.
//
// lo never deletes an object of the kinds CustomResourceDefinition,
// Namespace, PersistentVolumeClaim and PersistentVolume: a hook of such a
// kind is applied in place, with a [warn] line. A dry run reads and deletes
// nothing: it diffs the render without the hooks that the real run creates
// again or leaves out, and counts them on the line of the entry. lo does
// not keep the order of the hooks (their events and helm.sh/hook-weight).
// An entry with no hook runs as before: no read, no line.

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"strings"

	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/ui"
	"gopkg.in/yaml.v3"
)

// hookAnnotation is the annotation of a Helm hook. Its value is the list of
// the events of the hook, separated by commas.
const hookAnnotation = "helm.sh/hook"

var (
	// hookRunEvents are the events of an install or an upgrade: lo creates
	// a hook with one of them again at each apply.
	hookRunEvents = map[string]bool{"pre-install": true, "post-install": true, "pre-upgrade": true, "post-upgrade": true}
	// hookSkipEvents are the events of a test, a delete or a rollback: lo
	// never runs them, and leaves out a hook that has only these.
	hookSkipEvents = map[string]bool{
		"test": true, "test-success": true, "test-failure": true,
		"pre-delete": true, "post-delete": true, "pre-rollback": true, "post-rollback": true,
	}
	// hookKeptKinds are the kinds that lo never deletes. The delete of
	// such an object deletes more than the object: the data of a volume,
	// each object in a Namespace, each object of a CustomResourceDefinition.
	hookKeptKinds = map[string]bool{"CustomResourceDefinition": true, "Namespace": true, "PersistentVolumeClaim": true, "PersistentVolume": true}
)

// hookSpace is the white space that lo trims from an event: ASCII only, as
// the bash twin trims it.
const hookSpace = "\t\n\v\f\r "

// hookClass is what lo does with a hook. The bash twin prints the same
// words.
type hookClass string

const (
	// hookRun: lo creates the hook again at each apply.
	hookRun hookClass = "run"
	// hookSkip: lo leaves the hook out.
	hookSkip hookClass = "skip"
	// hookUnknown: an event that lo does not know. lo applies the object as
	// an object without a hook.
	hookUnknown hookClass = "unknown"
	// hookKept: a hook of a kind that lo never deletes. lo applies it in
	// place.
	hookKept hookClass = "kept"
)

// classifyHook reads the value of the annotation helm.sh/hook of an object
// of the kind kind. An event of an install or an upgrade makes the hook a
// hookRun (or a hookKept for a kind that lo never deletes), also next to
// other events. Else an event that lo does not know makes it a
// hookUnknown, and a hook with only the events of a test, a delete or a
// rollback is a hookSkip. An empty value is one empty event: lo does not
// know it.
func classifyHook(value, kind string) hookClass {
	run, unknown := false, false
	for ev := range strings.SplitSeq(value, ",") {
		ev = asciiLower(strings.Trim(ev, hookSpace))
		switch {
		case hookRunEvents[ev]:
			run = true
		case !hookSkipEvents[ev]:
			unknown = true
		}
	}
	switch {
	case run && hookKeptKinds[kind]:
		return hookKept
	case run:
		return hookRun
	case unknown:
		return hookUnknown
	}
	return hookSkip
}

// asciiLower is s with each ASCII upper-case letter in lower case (the bash
// twin: ascii_downcase of jq).
func asciiLower(s string) string {
	b := []byte(s)
	for i, c := range b {
		if 'A' <= c && c <= 'Z' {
			b[i] = c + ('a' - 'A')
		}
	}
	return string(b)
}

// hookObject is one Helm hook of a manifest.
type hookObject struct {
	// label is the label of the object (objectLabel): what withoutObjects
	// drops and onlyObjects keeps.
	label string
	// object names it: "<Kind> <namespace>/<name>", or "<Kind> <name>",
	// escaped.
	object string
	class  hookClass
}

// hookObjects finds the Helm hooks of a manifest, in order: each object
// whose annotation helm.sh/hook is a string. A document that is not a map
// with the plain map tag is not an object (decodeObject), as for
// splitObjects. ok is false when the manifest does not parse, or when a map
// does not decode.
func hookObjects(stream string) (hooks []hookObject, ok bool) {
	str := func(v any) string {
		s, _ := v.(string)
		return s
	}
	dec := yaml.NewDecoder(strings.NewReader(stream))
	for {
		var node yaml.Node
		if err := dec.Decode(&node); err != nil {
			if errors.Is(err, io.EOF) {
				return hooks, true
			}
			return nil, false
		}
		m, isObject, err := decodeObject(&node)
		if err != nil {
			return nil, false
		}
		if !isObject {
			continue
		}
		meta, _ := m["metadata"].(map[string]any)
		value, isHook := hookValue(meta["annotations"])
		if !isHook {
			continue
		}
		kind := str(m["kind"])
		hooks = append(hooks, hookObject{
			label:  objectLabel(m),
			object: objectName(liveObject{kind: kind, namespace: str(meta["namespace"]), name: str(meta["name"])}),
			class:  classifyHook(value, kind),
		})
	}
}

// hookValue is the value of the annotation helm.sh/hook in the annotations
// of an object. isHook is false when the annotations are not a map, or the
// value is not a string. yaml.v3 decodes a map with a key that is not a
// string (1: x) as a map[any]any; kubectl and the bash twin read the key
// as a string, so the annotation counts there too.
func hookValue(annotations any) (value string, isHook bool) {
	switch a := annotations.(type) {
	case map[string]any:
		value, isHook = a[hookAnnotation].(string)
	case map[any]any:
		value, isHook = a[hookAnnotation].(string)
	}
	return value, isHook
}

// hookPlan is what lo does with the Helm hooks of an entry.
type hookPlan struct {
	// manifest is the render without the hooks that lo leaves out: what
	// the entry applies. It is the render itself when lo leaves out no
	// hook.
	manifest string
	// recreate are the labels of the hooks that lo creates again, leftOut
	// the labels of the hooks that it leaves out.
	recreate, leftOut []string
}

// planHooks finds the Helm hooks of the render of an entry, and prints a
// line for each: a [debug] line for a hook that lo creates again or leaves
// out, a [warn] line for a hook with an event that lo does not know or of a
// kind that lo never deletes (lo applies both in place). A render that
// does not parse gets a [debug] line only, and lo applies it as before. ok
// is false when lo cannot take the hooks out of the manifest.
func planHooks(stderr io.Writer, entry, rendered string) (hookPlan, bool) {
	p := hookPlan{manifest: rendered}
	hooks, parsed := hookObjects(rendered)
	if !parsed {
		ui.DebugTo(stderr, "bootstrap: %s: lo cannot read the objects of the manifest, so it does not look for Helm hooks", entry)
		return p, true
	}
	for _, h := range hooks {
		switch h.class {
		case hookRun:
			ui.DebugTo(stderr, "bootstrap: %s: Helm hook %s: lo creates it again at each apply", entry, h.object)
			p.recreate = append(p.recreate, h.label)
		case hookSkip:
			ui.DebugTo(stderr, "bootstrap: %s: Helm hook %s: left out (lo does not run test, delete and rollback hooks)", entry, h.object)
			p.leftOut = append(p.leftOut, h.label)
		case hookUnknown:
			ui.WarnTo(stderr, "bootstrap: %s: Helm hook %s: lo does not know its event, so it applies the object as an object without a hook", entry, h.object)
		case hookKept:
			ui.WarnTo(stderr, "bootstrap: %s: Helm hook %s: lo never deletes an object of this kind, so it applies the object in place", entry, h.object)
		}
	}
	if len(p.leftOut) > 0 {
		rest, err := withoutObjects(rendered, p.leftOut)
		if err != nil {
			// The error of the YAML decoder can quote a value: fixed text.
			ui.ErrorTo(stderr, "bootstrap: %s: cannot take the Helm hooks out of the manifest", entry)
			return p, false
		}
		p.manifest = rest
	}
	return p, true
}

// hookCountsText is the line of a real run for an entry with hooks that lo
// creates again or leaves out (the dry run puts the counts on the line of
// the entry).
func hookCountsText(entry string, p hookPlan) string {
	return fmt.Sprintf("bootstrap: %s: Helm hooks: %d re-created, %d left out", entry, len(p.recreate), len(p.leftOut))
}

// hookTemplate is the go-template of the read of the live copies of the
// hooks (bash: _BOOTSTRAP_HOOK_TEMPLATE). For each object a line
// "H<TAB>apiVersion<TAB>kind<TAB>namespace<TAB>name<TAB>mark": the mark is
// "hook" when the live copy has the annotation helm.sh/hook (with any
// value), else empty. The read gets no value of the object. kubectl prints
// a List for the objects of a stdin: the template reads its items, else the
// one object. A List with no items gives a line with no name, which
// parseHookCopies skips. Each field is read with `with`: kubectl prints a
// missing key as "<no value>".
const hookTemplate = `{{define "o"}}H{{"\t"}}{{with .apiVersion}}{{.}}{{end}}{{"\t"}}{{with .kind}}{{.}}{{end}}{{"\t"}}` +
	`{{with .metadata}}{{with .namespace}}{{.}}{{end}}{{"\t"}}{{with .name}}{{.}}{{end}}{{"\t"}}` +
	`{{range $k, $v := .annotations}}{{if eq $k "helm.sh/hook"}}hook{{end}}{{end}}{{end}}{{"\n"}}{{end}}` +
	`{{if .items}}{{range .items}}{{template "o" .}}{{end}}{{else}}{{template "o" .}}{{end}}`

// hookCopy is the live copy of a hook.
type hookCopy struct {
	apiVersion, kind, namespace, name string
	// hook: the live copy has the annotation helm.sh/hook.
	hook bool
}

// parseHookCopies reads the output of hookTemplate. A line of another shape
// is ignored, a line with no name too.
func parseHookCopies(out string) []hookCopy {
	var copies []hookCopy
	for line := range strings.SplitSeq(out, "\n") {
		f := strings.Split(line, "\t")
		if len(f) != 6 || f[0] != "H" || f[4] == "" {
			continue
		}
		copies = append(copies, hookCopy{apiVersion: f[1], kind: f[2], namespace: f[3], name: f[4], hook: f[5] == "hook"})
	}
	return copies
}

func (c hookCopy) object() string {
	return objectName(liveObject{kind: c.kind, namespace: c.namespace, name: c.name})
}

// hookDeleteManifest is the stdin of the delete: one JSON document for each
// live copy (its apiVersion, kind, name, and its namespace when it has one),
// separated by "---" lines. The bash twin prints the same bytes with jq.
func hookDeleteManifest(copies []hookCopy) string {
	type meta struct {
		Name      string `json:"name"`
		Namespace string `json:"namespace,omitempty"`
	}
	type doc struct {
		APIVersion string `json:"apiVersion"`
		Kind       string `json:"kind"`
		Metadata   meta   `json:"metadata"`
	}
	docs := make([]string, 0, len(copies))
	for _, c := range copies {
		var b bytes.Buffer
		enc := json.NewEncoder(&b)
		enc.SetEscapeHTML(false)
		// A struct of strings always encodes.
		_ = enc.Encode(doc{APIVersion: c.apiVersion, Kind: c.kind, Metadata: meta{Name: c.name, Namespace: c.namespace}})
		docs = append(docs, strings.TrimSuffix(b.String(), "\n"))
	}
	return strings.Join(docs, "\n---\n") + "\n"
}

// recreateHooks deletes the live copies of the hooks that lo creates again,
// so that the apply creates them (bash: bootstrap::_hooks_recreate). It
// reads the live copies (KUBERC=off kubectl --kubeconfig <kc> get -f -
// --ignore-not-found -o go-template=<hookTemplate>, with these hooks on
// stdin), and deletes each copy that has the annotation helm.sh/hook
// (KUBERC=off kubectl --kubeconfig <kc> delete -f - --ignore-not-found
// --wait --timeout=120s). A live object with the same name and without the
// annotation gets a [warn] line and stays. A read that fails only for a
// missing CRD (raceOnly) loses nothing: such an object cannot be live. ok
// is false when the read or the delete fails, or when a cancel stopped it:
// the entry then fails before its apply. lo never prints the kubectl
// message: it can quote a value of the manifest.
func (e *Engine) recreateHooks(ctx context.Context, stderr io.Writer, entry, kubeconfig, rendered string, p hookPlan) bool {
	if len(p.recreate) == 0 {
		return true
	}
	hooks, err := onlyObjects(rendered, p.recreate)
	if err != nil {
		ui.ErrorTo(stderr, "bootstrap: %s: cannot take the Helm hooks out of the manifest", entry)
		return false
	}
	var out, errOut strings.Builder
	err = e.Runner.Run(ctx, execx.Cmd{
		Name:   "kubectl",
		Args:   []string{"--kubeconfig", kubeconfig, "get", "-f", "-", "--ignore-not-found", "-o", "go-template=" + hookTemplate},
		Env:    []string{execx.KubeRCOff},
		Stdin:  strings.NewReader(hooks),
		Stdout: &out, Stderr: &errOut,
	})
	if ctx.Err() != nil {
		// A cancel stopped the read: the run reports the cancel. bash has
		// no twin: the shell stops on the signal.
		return false
	}
	rc := 0
	switch {
	case err == nil:
	case execx.LaunchFailed(err):
		// bash: the shell's 127 of a command that is not found.
		rc = 127
	case !raceOnly(errOut.String()):
		rc = execx.ExitCode(err)
	}
	if rc != 0 {
		ui.ErrorTo(stderr, "bootstrap: %s: lo cannot read the live copies of the Helm hooks (kubectl get exited %d), so it does not apply the entry", entry, rc)
		return false
	}
	var del []hookCopy
	for _, c := range parseHookCopies(out.String()) {
		if !c.hook {
			ui.WarnTo(stderr, "bootstrap: %s: %s: the live object is not a Helm hook, so lo does not delete it before the apply", entry, c.object())
			continue
		}
		del = append(del, c)
	}
	if len(del) == 0 {
		return true
	}
	err = e.Runner.Run(ctx, execx.Cmd{
		Name:   "kubectl",
		Args:   []string{"--kubeconfig", kubeconfig, "delete", "-f", "-", "--ignore-not-found", "--wait", "--timeout=120s"},
		Env:    []string{execx.KubeRCOff},
		Stdin:  strings.NewReader(hookDeleteManifest(del)),
		Stdout: io.Discard, Stderr: io.Discard,
	})
	if ctx.Err() != nil {
		return false
	}
	if err != nil {
		rc := execx.ExitCode(err)
		if execx.LaunchFailed(err) {
			rc = 127
		}
		ui.ErrorTo(stderr, "bootstrap: %s: lo cannot delete the live copies of the Helm hooks (kubectl delete exited %d), so it does not apply the entry", entry, rc)
		return false
	}
	for _, c := range del {
		ui.DebugTo(stderr, "bootstrap: %s: Helm hook %s: deleted, the apply creates it again", entry, c.object())
	}
	return true
}
