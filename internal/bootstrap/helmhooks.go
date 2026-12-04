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
// lo reads the events of each hook as Helm v3.22.1 reads them
// (pkg/releaseutil/manifest_sorter.go): a list separated by commas, each
// event trimmed and in lower case. A value with a character that is not
// ASCII makes the entry fail: the bash twin cannot trim and lower such a
// value as Helm does.
//
//   - An event that Helm does not know (crd-install of Helm 2, test-failure,
//     a typo): Helm skips the whole hook, so lo leaves the hook out of the
//     apply, with a [warn] line. This holds also next to known events.
//   - An event of an install or an upgrade (pre-install, post-install,
//     pre-upgrade, post-upgrade): lo creates the hook again at each apply,
//     whatever its delete policy. Before the apply it deletes each live
//     copy that has the annotation helm.sh/hook (recreateHooks). A live
//     object with the same name and without the annotation is not deleted:
//     a [warn] line names it, and the apply takes it in place.
//   - Only events of a test, a delete or a rollback (test, test-success,
//     pre-delete, post-delete, pre-rollback, post-rollback): lo leaves the
//     hook out of the apply. lo never runs these events.
//
// lo deletes a live copy only for a hook of the kinds Pod, ServiceAccount,
// ConfigMap and Secret (the core group), Job (batch), and Role,
// RoleBinding, ClusterRole and ClusterRoleBinding
// (rbac.authorization.k8s.io), the kind in any case of the letters
// (hookDeletableKinds). The delete uses the propagation policy Background:
// the garbage collector then deletes the dependents of the copy (the Pods
// of a Job). A hook of another kind (a CustomResourceDefinition, a
// Namespace, a PersistentVolumeClaim, a Deployment) is applied in place,
// with a [warn] line that names it. The delete checks the kind again on
// the live copy, as the API server gave it.
//
// An entry with hooks fails before any read or delete when its manifest
// holds a List (an object with the key items), or two objects with the
// same group, kind (in any case) and name in one namespace. lo does not
// read the default namespace of the kubeconfig: an object with no
// namespace is the same object as one with a namespace. kubectl drops the
// namespace of an object of a kind with no namespace (clusterScopedKinds):
// lo drops it too before it compares two objects, so two
// ClusterRoleBindings with one name in two namespaces of the manifest are
// one object. A manifest that lo cannot read is applied as before, unless
// it holds the text helm.sh/hook: then the entry fails.
//
// The check of the field managers (clientside.go) runs before the first
// delete. Under --skip-client-side-owned it takes each object of a
// client-side writer out of the apply and out of the hooks that lo creates
// again: lo deletes no live copy of such a hook, and the delete of each
// other copy has the uid and the resourceVersion of that read (a copy
// that changed after it stops the entry). Before the first delete, a
// server dry run with the request of the apply (apply --server-side
// --force-conflicts --dry-run=server) checks what the apply sends after
// the deletes (hookDryRun): the other objects of the entry, and a new copy
// of each hook under a temporary name with the length of the name. When
// the other objects fail, each object gets a dry run alone, and lo excuses
// an object only when it excuses each cause of its error (dryClassify: a
// missing CRD, a missing namespace or a webhook Service that the entry
// creates; a field that is immutable only with force, and then a new copy
// gets a dry run too). When the dry run fails, lo deletes nothing and the
// entry fails with a line that names the object. What the dry run cannot
// see is in docs/guide/addons.md. A delete that the API server answers
// with NotFound found the copy gone: lo goes on, and the wait checks that
// it is gone. The wait finds a copy by its name, not by its uid: when
// another client creates the object again after the delete, the wait runs
// to its timeout and the entry fails.
//
// Before each delete, lo prints a line that names the copy on the stderr
// of the run (Job.Live): the scheduler does not buffer it, so a cancel
// does not drop it. When the entry fails after a delete (at a later
// delete, the wait, the apply or a cancel), the [error] line hookGoneText
// names each copy that is gone, and each copy that can be gone (lo sent
// its delete and did not get a success, a NotFound or a Conflict): a new
// run of the entry creates them again. When the apply fails, the apply can
// have created some of them again: the line names them all as copies that
// can be missing, with the path of each to read. lo prints the line of the
// counts only after the apply worked.
//
// A dry run reads and deletes nothing for the hooks: it diffs the render
// without the hooks that the real run creates again or leaves out, and
// counts them on the line of the entry (not on a line "rendered" of
// --no-diff). It cannot see a live object without the annotation, which
// the real run applies in place: so an entry with a hook that the real run
// creates again is never "unchanged". lo does not keep the order of the
// hooks (their events and helm.sh/hook-weight). An entry with no hook runs
// as before: no read, no line.

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"regexp"
	"slices"
	"strings"

	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/kapply"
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
	// hookSkipEvents are the other events that Helm v3.22.1 knows: a test
	// (test-success is the name of Helm 2), a delete or a rollback. lo
	// never runs them, and leaves out a hook that has only these.
	hookSkipEvents = map[string]bool{
		"test": true, "test-success": true,
		"pre-delete": true, "post-delete": true, "pre-rollback": true, "post-rollback": true,
	}
	// hookDeletableKinds are the kinds that lo deletes to create a hook
	// again: the group and the kind in lower case. lo deletes no other
	// kind: the delete (propagationPolicy Background) lets the garbage
	// collector delete the dependents of the object, and the delete of a
	// Namespace, a PersistentVolumeClaim or a CustomResourceDefinition
	// deletes data.
	hookDeletableKinds = map[[2]string]bool{
		{"", "pod"}: true, {"", "serviceaccount"}: true, {"", "configmap"}: true, {"", "secret"}: true,
		{"batch", "job"}:                      true,
		{"rbac.authorization.k8s.io", "role"}: true, {"rbac.authorization.k8s.io", "rolebinding"}: true,
		{"rbac.authorization.k8s.io", "clusterrole"}: true, {"rbac.authorization.k8s.io", "clusterrolebinding"}: true,
	}
	// clusterScopedKinds are the built-in kinds with no namespace: the
	// group and the kind in lower case (the bash twin: the jq function
	// clusterscoped). kubectl drops the namespace of such an object, so lo
	// drops it before it compares two objects (objectNamespace). A kind of
	// a CRD is not in the list.
	clusterScopedKinds = map[[2]string]bool{
		{"", "namespace"}:        true,
		{"", "node"}:             true,
		{"", "persistentvolume"}: true,
		{"rbac.authorization.k8s.io", "clusterrole"}:                         true,
		{"rbac.authorization.k8s.io", "clusterrolebinding"}:                  true,
		{"apiextensions.k8s.io", "customresourcedefinition"}:                 true,
		{"storage.k8s.io", "storageclass"}:                                   true,
		{"storage.k8s.io", "csidriver"}:                                      true,
		{"storage.k8s.io", "csinode"}:                                        true,
		{"storage.k8s.io", "volumeattachment"}:                               true,
		{"scheduling.k8s.io", "priorityclass"}:                               true,
		{"admissionregistration.k8s.io", "validatingwebhookconfiguration"}:   true,
		{"admissionregistration.k8s.io", "mutatingwebhookconfiguration"}:     true,
		{"admissionregistration.k8s.io", "validatingadmissionpolicy"}:        true,
		{"admissionregistration.k8s.io", "validatingadmissionpolicybinding"}: true,
		{"apiregistration.k8s.io", "apiservice"}:                             true,
		{"networking.k8s.io", "ingressclass"}:                                true,
		{"node.k8s.io", "runtimeclass"}:                                      true,
		{"certificates.k8s.io", "certificatesigningrequest"}:                 true,
		{"certificates.k8s.io", "clustertrustbundle"}:                        true,
		{"flowcontrol.apiserver.k8s.io", "flowschema"}:                       true,
		{"flowcontrol.apiserver.k8s.io", "prioritylevelconfiguration"}:       true,
		{"networking.k8s.io", "servicecidr"}:                                 true,
		{"networking.k8s.io", "ipaddress"}:                                   true,
		{"storage.k8s.io", "volumeattributesclass"}:                          true,
		{"resource.k8s.io", "deviceclass"}:                                   true,
		{"resource.k8s.io", "resourceslice"}:                                 true,
		{"admissionregistration.k8s.io", "mutatingadmissionpolicy"}:          true,
		{"admissionregistration.k8s.io", "mutatingadmissionpolicybinding"}:   true,
	}
)

// objectNamespace is the namespace of an object of the group group and the
// kind kind as kubectl sends it: "" for a kind of clusterScopedKinds (the
// kind in any case), else namespace.
func objectNamespace(group, kind, namespace string) string {
	if clusterScopedKinds[[2]string{group, asciiLower(kind)}] {
		return ""
	}
	return namespace
}

// hookSpace is the white space that lo trims from an event. For an ASCII
// value it is the white space of strings.TrimSpace, which Helm uses.
const hookSpace = "\t\n\v\f\r "

// hookClass is what lo does with a hook. The bash twin prints the same
// words.
type hookClass string

const (
	// hookRun: lo creates the hook again at each apply.
	hookRun hookClass = "run"
	// hookSkip: lo leaves the hook out.
	hookSkip hookClass = "skip"
	// hookUnknown: an event that Helm does not know. lo leaves the hook out,
	// with a [warn] line.
	hookUnknown hookClass = "unknown"
	// hookKept: a hook of a kind that lo does not delete (not in
	// hookDeletableKinds). lo applies it in place.
	hookKept hookClass = "kept"
	// hookInvalid: the value holds a character that is not ASCII. The entry
	// fails.
	hookInvalid hookClass = "invalid"
)

// deletableKind reports whether lo deletes an object of the group group
// and the kind kind (hookDeletableKinds). It compares the kind in lower
// case (ASCII): kubectl also maps the kind in lower case.
func deletableKind(group, kind string) bool {
	return hookDeletableKinds[[2]string{group, asciiLower(kind)}]
}

// classifyHook reads the value of the annotation helm.sh/hook of an object
// of the group group and the kind kind. A value with a byte that is not
// ASCII is a hookInvalid. An event that Helm does not know makes the hook
// a hookUnknown, also next to other events: Helm skips such a hook. Else
// an event of an install or an upgrade makes the hook a hookRun (or a
// hookKept for a kind that lo does not delete), and a hook with only the
// events of a test, a delete or a rollback is a hookSkip. An empty value
// is one empty event, which Helm does not know.
func classifyHook(value, group, kind string) hookClass {
	for i := range len(value) {
		if value[i] >= 0x80 {
			return hookInvalid
		}
	}
	run := false
	for ev := range strings.SplitSeq(value, ",") {
		ev = asciiLower(strings.Trim(ev, hookSpace))
		switch {
		case hookRunEvents[ev]:
			run = true
		case hookSkipEvents[ev]:
		default:
			return hookUnknown
		}
	}
	switch {
	case run && !deletableKind(group, kind):
		return hookKept
	case run:
		return hookRun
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

// mapField is the value of the key key in the map v. yaml.v3 decodes a map
// with a key that is not a string (1: x) as a map[any]any; kubectl and the
// bash twin read the key as a string, so the other keys count there too.
func mapField(v any, key string) (any, bool) {
	switch m := v.(type) {
	case map[string]any:
		f, ok := m[key]
		return f, ok
	case map[any]any:
		f, ok := m[key]
		return f, ok
	}
	return nil, false
}

// stringField is the value of the key key in the map v when it is a
// string, else "".
func stringField(v any, key string) string {
	f, _ := mapField(v, key)
	s, _ := f.(string)
	return s
}

// hookValue is the value of the annotation helm.sh/hook in the annotations
// of an object. isHook is false when the annotations are not a map, or the
// value is not a string.
func hookValue(annotations any) (value string, isHook bool) {
	f, _ := mapField(annotations, hookAnnotation)
	value, isHook = f.(string)
	return value, isHook
}

// hookInList reports whether the object v, or an item of its list items
// (also in a list inside an item), has the annotation helm.sh/hook, with
// any value. kubectl reads an object with the key items as a List and
// applies each item.
func hookInList(v any) bool {
	meta, _ := mapField(v, "metadata")
	annotations, _ := mapField(meta, "annotations")
	if _, ok := mapField(annotations, hookAnnotation); ok {
		return true
	}
	items, _ := mapField(v, "items")
	list, _ := items.([]any)
	return slices.ContainsFunc(list, hookInList)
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

// hookScan is what scanHooks finds in a manifest.
type hookScan struct {
	// hooks are the Helm hooks, in order.
	hooks []hookObject
	// list: an object has the key items (kubectl reads it as a List and
	// applies each item). listHook: such an object, or an item of it, has
	// the annotation helm.sh/hook.
	list, listHook bool
	// dup names the first object with the group, the kind (in lower case)
	// and the name of an earlier object, and the same namespace, or no
	// namespace on one of the two. Empty: none.
	dup string
}

// scanHooks reads the objects of a manifest, in order. A hook is an object
// whose annotation helm.sh/hook is a string. A document that is not a map
// with the plain map tag is not an object (decodeObject), as for
// splitObjects. ok is false when the manifest does not parse, or when a map
// does not decode. An object with no namespace has the same identity as
// one with a namespace: lo does not read the default namespace of the
// kubeconfig, which kubectl gives to an object of a namespaced kind with
// no namespace. The namespace of a kind with no namespace does not count
// (objectNamespace): kubectl drops it.
func scanHooks(stream string) (s hookScan, ok bool) {
	// seen: the namespaces of each group, kind (in lower case) and name.
	seen := map[[3]string][]string{}
	dec := yaml.NewDecoder(strings.NewReader(stream))
	for {
		var node yaml.Node
		if err := dec.Decode(&node); err != nil {
			if errors.Is(err, io.EOF) {
				return s, true
			}
			return hookScan{}, false
		}
		m, isObject, err := decodeObject(&node)
		if err != nil {
			return hookScan{}, false
		}
		if !isObject {
			continue
		}
		meta := m["metadata"]
		kind, ns, name := stringField(m, "kind"), stringField(meta, "namespace"), stringField(meta, "name")
		group := ""
		if g, _, named := strings.Cut(stringField(m, "apiVersion"), "/"); named {
			group = g
		}
		ns = objectNamespace(group, kind, ns)
		id := [3]string{group, asciiLower(kind), name}
		if s.dup == "" && slices.ContainsFunc(seen[id], func(n string) bool { return n == ns || n == "" || ns == "" }) {
			s.dup = objectName(liveObject{kind: kind, namespace: ns, name: name})
		}
		seen[id] = append(seen[id], ns)
		if _, isList := m["items"]; isList {
			s.list = true
			s.listHook = s.listHook || hookInList(m)
			continue
		}
		annotations, _ := mapField(meta, "annotations")
		value, isHook := hookValue(annotations)
		if !isHook {
			continue
		}
		s.hooks = append(s.hooks, hookObject{
			label:  objectLabel(m),
			object: objectName(liveObject{kind: kind, namespace: ns, name: name}),
			class:  classifyHook(value, group, kind),
		})
	}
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
// out for its events, a [warn] line for a hook with an event that Helm
// does not know (lo leaves it out) or of a kind that lo does not delete
// (lo applies it in place). ok is false when the entry must fail: a List
// in an entry with a hook (also a hook in a List), a hook value with a
// character that is not ASCII, two objects with one identity, a manifest
// that lo cannot read and that holds the text helm.sh/hook, or a manifest
// that lo cannot take the hooks out of. A manifest without that text that
// lo cannot read gets a [debug] line only, and lo applies it as before.
func planHooks(stderr io.Writer, entry, rendered string) (hookPlan, bool) {
	p := hookPlan{manifest: rendered}
	s, parsed := scanHooks(rendered)
	if !parsed {
		if strings.Contains(rendered, hookAnnotation) {
			ui.ErrorTo(stderr, "bootstrap: %s: lo cannot read the objects of the manifest, and the manifest holds the text %s, so lo does not apply the entry", entry, hookAnnotation)
			return p, false
		}
		ui.DebugTo(stderr, "bootstrap: %s: lo cannot read the objects of the manifest, so it does not look for Helm hooks", entry)
		return p, true
	}
	if s.listHook || (s.list && len(s.hooks) > 0) {
		ui.ErrorTo(stderr, "bootstrap: %s: the manifest holds a List and a Helm hook, so lo does not apply the entry", entry)
		return p, false
	}
	if len(s.hooks) == 0 {
		return p, true
	}
	for _, h := range s.hooks {
		if h.class == hookInvalid {
			ui.ErrorTo(stderr, "bootstrap: %s: Helm hook %s: the value of %s holds a character that is not ASCII, so lo does not apply the entry", entry, h.object, hookAnnotation)
			return p, false
		}
	}
	if s.dup != "" {
		ui.ErrorTo(stderr, "bootstrap: %s: the manifest holds %s two times, so lo does not apply the entry", entry, s.dup)
		return p, false
	}
	for _, h := range s.hooks {
		switch h.class {
		case hookRun:
			ui.DebugTo(stderr, "bootstrap: %s: Helm hook %s: lo creates it again at each apply", entry, h.object)
			p.recreate = append(p.recreate, h.label)
		case hookSkip:
			ui.DebugTo(stderr, "bootstrap: %s: Helm hook %s: left out (lo does not run test, delete and rollback hooks)", entry, h.object)
			p.leftOut = append(p.leftOut, h.label)
		case hookUnknown:
			ui.WarnTo(stderr, "bootstrap: %s: Helm hook %s: Helm does not know one of its events, so lo leaves the hook out, as Helm does", entry, h.object)
			p.leftOut = append(p.leftOut, h.label)
		case hookKept:
			ui.WarnTo(stderr, "bootstrap: %s: Helm hook %s: lo does not delete an object of this kind, so it applies the hook in place", entry, h.object)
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
// creates again or leaves out, after the apply worked (the dry run puts
// the counts on the line of the entry).
func hookCountsText(entry string, p hookPlan) string {
	return fmt.Sprintf("bootstrap: %s: Helm hooks: %d re-created, %d left out", entry, len(p.recreate), len(p.leftOut))
}

// hookLoss names the live copies of the hooks of an entry that are gone,
// or that can be gone, when the entry fails after its first delete.
type hookLoss struct {
	// gone: the delete worked, or the API server answered NotFound.
	gone []hookCopy
	// maybe: lo sent the delete and got another result (a cancel, an
	// error that the API server did not give, such as a connection that
	// closed, or an error of the server other than NotFound and
	// Conflict). The server can have deleted the copy.
	maybe []hookCopy
	// applied: the entry failed at or after its apply. kubectl goes on
	// after an object that the server refuses, so the apply can have
	// created the copies again: lo cannot tell.
	applied bool
}

// empty reports whether no copy is gone and no copy can be gone.
func (l hookLoss) empty() bool {
	return len(l.gone)+len(l.maybe) == 0
}

// hookNames joins the names of the copies with ", ".
func hookNames(copies []hookCopy) string {
	names := make([]string, 0, len(copies))
	for _, c := range copies {
		names = append(names, c.object())
	}
	return strings.Join(names, ", ")
}

// hookGoneText is the [error] line of an entry that fails after its first
// delete (bash: bootstrap::_hooks_gone): it names each copy that is gone
// and each copy that can be gone, and a new run of the entry creates them
// again. After the apply (applied) lo cannot tell which copies the apply
// created again: the line names them all as copies that can be missing,
// with the path of each to read.
func hookGoneText(entry string, l hookLoss) string {
	const again = "lo did not create them again: run the entry again to create them"
	const maybe = "can be gone (lo cannot tell from the result of the delete)"
	if l.applied {
		all := append(slices.Clone(l.gone), l.maybe...)
		paths := make([]string, 0, len(all))
		for _, c := range all {
			paths = append(paths, c.path)
		}
		return fmt.Sprintf("bootstrap: %s: lo deleted the live copies of the Helm hooks %s, and the apply that creates them again failed, so they can be missing: to check, read %s with kubectl get --raw, and run the entry again to create them",
			entry, hookNames(all), strings.Join(paths, ", "))
	}
	switch {
	case len(l.maybe) == 0:
		return fmt.Sprintf("bootstrap: %s: the live copies of the Helm hooks %s are gone and %s", entry, hookNames(l.gone), again)
	case len(l.gone) == 0:
		return fmt.Sprintf("bootstrap: %s: the live copies of the Helm hooks %s %s, and %s", entry, hookNames(l.maybe), maybe, again)
	}
	return fmt.Sprintf("bootstrap: %s: the live copies of the Helm hooks %s are gone, the live copies of %s %s, and %s",
		entry, hookNames(l.gone), hookNames(l.maybe), maybe, again)
}

// hookDeleteText is the line that lo prints before the delete of the live
// copy c (bash: bootstrap::_hooks_live). It goes to the stderr of the run
// at once (hookTarget.live), so that a cancel of the scheduler does not
// drop it.
func hookDeleteText(entry string, c hookCopy) string {
	return fmt.Sprintf("bootstrap: %s: Helm hook %s: lo deletes the live copy, so that the apply creates it again (when the run stops before the apply, run the entry again)", entry, c.object())
}

// hookTemplate is the go-template of the read of the live copies of the
// hooks (bash: _BOOTSTRAP_HOOK_TEMPLATE). For each object a line
// "H<TAB>apiVersion<TAB>kind<TAB>namespace<TAB>name<TAB>uid<TAB>
// resourceVersion<TAB>mark": the mark is "hook" when the live copy has
// the annotation helm.sh/hook (with any value), else empty. The read gets
// no value of the object. kubectl prints a List for the objects of a
// stdin: the template reads its items, else the one object. A List with
// no items gives a line with no name. Each field is read with `with`:
// kubectl prints a missing key as "<no value>".
const hookTemplate = `{{define "o"}}H{{"\t"}}{{with .apiVersion}}{{.}}{{end}}{{"\t"}}{{with .kind}}{{.}}{{end}}{{"\t"}}` +
	`{{with .metadata}}{{with .namespace}}{{.}}{{end}}{{"\t"}}{{with .name}}{{.}}{{end}}{{"\t"}}` +
	`{{with .uid}}{{.}}{{end}}{{"\t"}}{{with .resourceVersion}}{{.}}{{end}}{{"\t"}}` +
	`{{range $k, $v := .annotations}}{{if eq $k "helm.sh/hook"}}hook{{end}}{{end}}{{end}}{{"\n"}}{{end}}` +
	`{{if .items}}{{range .items}}{{template "o" .}}{{end}}{{else}}{{template "o" .}}{{end}}`

// hookCopy is the live copy of a hook.
type hookCopy struct {
	apiVersion, kind, namespace, name, uid, resourceVersion string
	// hook: the live copy has the annotation helm.sh/hook.
	hook bool
	// path is the path of the copy (hookDeleteRequest): its delete, and
	// the read that hookGoneText names.
	path string
}

// parseHookCopies reads the output of hookTemplate. ok is false for a line
// of another shape, and for a line with no name that is not the line of
// an empty List: lo then does not know what is live.
func parseHookCopies(out string) (copies []hookCopy, ok bool) {
	for line := range strings.SplitSeq(out, "\n") {
		if line == "" {
			continue
		}
		f := strings.Split(line, "\t")
		if len(f) != 8 || f[0] != "H" {
			return nil, false
		}
		if f[4] == "" {
			if f[2] == "List" && f[3]+f[5]+f[6]+f[7] == "" {
				continue
			}
			return nil, false
		}
		copies = append(copies, hookCopy{apiVersion: f[1], kind: f[2], namespace: f[3], name: f[4], uid: f[5], resourceVersion: f[6], hook: f[7] == "hook"})
	}
	return copies, true
}

func (c hookCopy) object() string {
	return objectName(liveObject{kind: c.kind, namespace: c.namespace, name: c.name})
}

// hookWaitManifest is the stdin of the wait for the deletes: one JSON
// document on each line for each deleted copy (its apiVersion, kind, name,
// and its namespace when it has one). No "---" line: kubectl reads a stdin
// that starts with JSON as a JSON stream, and a "---" line there is an
// error. The bash twin prints the same bytes with jq.
func hookWaitManifest(copies []hookCopy) string {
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
		docs = append(docs, compactJSON(doc{APIVersion: c.apiVersion, Kind: c.kind, Metadata: meta{Name: c.name, Namespace: c.namespace}}))
	}
	return strings.Join(docs, "\n") + "\n"
}

// compactJSON is v as JSON on one line, with no HTML escapes (the bytes of
// tojson of jq for the values that lo sends).
func compactJSON(v any) string {
	var b bytes.Buffer
	enc := json.NewEncoder(&b)
	enc.SetEscapeHTML(false)
	// A struct of strings always encodes.
	_ = enc.Encode(v)
	return strings.TrimSuffix(b.String(), "\n")
}

var (
	// apiGroupRe, apiVersionRe and pathSegmentRe are the words that lo puts
	// into a path of the API server: a group, a version, and a plural, a
	// namespace, a name, a uid or a resourceVersion. Another word makes the
	// entry fail: lo never sends a path that it did not check.
	apiGroupRe    = regexp.MustCompile(`^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$`)
	apiVersionRe  = regexp.MustCompile(`^[a-z0-9]+$`)
	pathSegmentRe = regexp.MustCompile(`^[A-Za-z0-9._:-]+$`)
	// apiStatusRe reads the reason of an error line of kubectl.
	apiStatusRe = regexp.MustCompile(`^Error from server \(([A-Za-z]+)\): `)
)

// pathSegment reports whether lo puts s into a path.
func pathSegment(s string) bool {
	return pathSegmentRe.MatchString(s) && s != "." && s != ".."
}

// splitAPIVersion is the group and the version of an apiVersion ("v1" is
// the core group, with the group ""). ok is false when a word does not
// match apiGroupRe or apiVersionRe.
func splitAPIVersion(apiVersion string) (group, version string, ok bool) {
	group, version, named := strings.Cut(apiVersion, "/")
	if !named {
		group, version = "", apiVersion
	}
	if (named && !apiGroupRe.MatchString(group)) || !apiVersionRe.MatchString(version) {
		return "", "", false
	}
	return group, version, true
}

// apiPath is the path of the resources of a group and a version:
// /api/<version> for the core group, else /apis/<group>/<version>.
func apiPath(group, version string) string {
	if group == "" {
		return "/api/" + version
	}
	return "/apis/" + group + "/" + version
}

// groupVersion is the groupVersion of a group and a version: <version>
// for the core group, else <group>/<version>.
func groupVersion(group, version string) string {
	if group == "" {
		return version
	}
	return group + "/" + version
}

// statusOnly reports whether each line of a kubectl stderr is a warning
// ("Warning: …"), empty, or an error of the API server with the reason
// reason, and one line is such an error.
func statusOnly(stderr, reason string) bool {
	found := false
	for line := range strings.SplitSeq(stderr, "\n") {
		switch m := apiStatusRe.FindStringSubmatch(line); {
		case line == "", strings.HasPrefix(line, "Warning: "):
		case m != nil && m[1] == reason:
			found = true
		default:
			return false
		}
	}
	return found
}

// apiResource is one kind of an API: its plural (the word in the path)
// and its scope.
type apiResource struct {
	kind, plural string
	namespaced   bool
}

// apiDoc is the answer of the API server for one path of discovery.
// served is false when the server answered NotFound.
type apiDoc struct {
	served    bool
	resources []apiResource
	versions  []string
}

// findKind is the resource of the kind kind: the kind itself, or the kind
// in lower case, as kubectl maps it.
func findKind(resources []apiResource, kind string) (apiResource, bool) {
	for _, r := range resources {
		if r.kind == kind || asciiLower(r.kind) == kind {
			return r, true
		}
	}
	return apiResource{}, false
}

// jsonObject reads raw as one JSON object. ok is false for another value
// (also null) and for a text that is not JSON.
func jsonObject(raw string) (map[string]any, bool) {
	var doc map[string]any
	if err := json.Unmarshal([]byte(raw), &doc); err != nil || doc == nil {
		return nil, false
	}
	return doc, true
}

// parseResourceList reads an APIResourceList (the answer for
// /api/<version> or /apis/<group>/<version>) of the groupVersion want. A
// subresource (a name with a slash) is not a kind. ok is false when the
// answer is not of this shape: an object with the groupVersion want and
// the list resources, each item an object with a name and a kind that are
// strings and not empty, and namespaced, a boolean. An answer such as {}
// is no list with no kind: lo cannot tell that no live copy exists.
func parseResourceList(raw, want string) ([]apiResource, bool) {
	doc, ok := jsonObject(raw)
	if !ok {
		return nil, false
	}
	gv, _ := doc["groupVersion"].(string)
	items, isList := doc["resources"].([]any)
	if gv != want || !isList {
		return nil, false
	}
	out := []apiResource{}
	for _, item := range items {
		r, isObject := item.(map[string]any)
		if !isObject {
			return nil, false
		}
		name, _ := r["name"].(string)
		kind, _ := r["kind"].(string)
		namespaced, isBool := r["namespaced"].(bool)
		if name == "" || kind == "" || !isBool {
			return nil, false
		}
		if !strings.Contains(name, "/") {
			out = append(out, apiResource{kind: kind, plural: name, namespaced: namespaced})
		}
	}
	return out, true
}

// parseGroup reads an APIGroup (the answer for /apis/<group>) of the group
// want: the versions that the server serves, in its order. ok is false
// when the answer is not of this shape: an object with the name want and
// a list versions that is not empty, each item an object with a version
// that matches apiVersionRe and the groupVersion <want>/<version>.
func parseGroup(raw, want string) ([]string, bool) {
	doc, ok := jsonObject(raw)
	if !ok {
		return nil, false
	}
	name, _ := doc["name"].(string)
	items, isList := doc["versions"].([]any)
	if name != want || !isList || len(items) == 0 {
		return nil, false
	}
	out := make([]string, 0, len(items))
	for _, item := range items {
		v, isObject := item.(map[string]any)
		if !isObject {
			return nil, false
		}
		version, _ := v["version"].(string)
		gv, _ := v["groupVersion"].(string)
		if !apiVersionRe.MatchString(version) || gv != want+"/"+version {
			return nil, false
		}
		out = append(out, version)
	}
	return out, true
}

// hookRequest is a hook that lo creates again, as the render names it.
type hookRequest struct {
	apiVersion, kind, namespace, name, label, object string
}

// hookRequests reads the hooks of the stream of onlyObjects.
func hookRequests(stream string) ([]hookRequest, bool) {
	var reqs []hookRequest
	dec := yaml.NewDecoder(strings.NewReader(stream))
	for {
		var node yaml.Node
		if err := dec.Decode(&node); err != nil {
			return reqs, errors.Is(err, io.EOF)
		}
		m, isObject, err := decodeObject(&node)
		if err != nil {
			return nil, false
		}
		if !isObject {
			continue
		}
		meta := m["metadata"]
		r := hookRequest{apiVersion: stringField(m, "apiVersion"), kind: stringField(m, "kind"),
			namespace: stringField(meta, "namespace"), name: stringField(meta, "name"), label: objectLabel(m)}
		r.namespace = objectNamespace(apiGroup(r.apiVersion), r.kind, r.namespace)
		r.object = objectName(liveObject{kind: r.kind, namespace: r.namespace, name: r.name})
		reqs = append(reqs, r)
	}
}

// hookReader reads the API of the server for recreateHooks: each path at
// most once.
type hookReader struct {
	e                 *Engine
	ctx               context.Context
	stderr            io.Writer
	entry, kubeconfig string
	docs              map[string]apiDoc
}

// get reads one path of discovery (KUBERC=off kubectl --kubeconfig <kc>
// get --raw <path>): an APIGroup of the group want when group is true,
// else an APIResourceList of the groupVersion want. An answer NotFound is
// a path that the server does not serve. ok is false when the read fails,
// when the answer has an unknown shape, or when a cancel stopped it; lo
// then printed the [error] line (none for a cancel).
func (r *hookReader) get(path, want string, group bool) (apiDoc, bool) {
	if d, seen := r.docs[path]; seen {
		return d, true
	}
	var out, errOut strings.Builder
	err := r.e.Runner.Run(r.ctx, execx.Cmd{
		Name:   "kubectl",
		Args:   []string{"--kubeconfig", r.kubeconfig, "get", "--raw", path},
		Env:    []string{execx.KubeRCOff},
		Stdout: &out, Stderr: &errOut,
	})
	if r.ctx.Err() != nil {
		return apiDoc{}, false
	}
	var d apiDoc
	switch {
	case err == nil:
		d.served = true
		var parsed bool
		if group {
			d.versions, parsed = parseGroup(out.String(), want)
		} else {
			d.resources, parsed = parseResourceList(out.String(), want)
		}
		if !parsed {
			ui.ErrorTo(r.stderr, "bootstrap: %s: lo cannot read the API %s (the answer has an unknown shape), so it does not apply the entry", r.entry, path)
			return apiDoc{}, false
		}
	case statusOnly(errOut.String(), "NotFound"):
	default:
		rc := execx.ExitCode(err)
		if execx.LaunchFailed(err) {
			rc = 127
		}
		ui.ErrorTo(r.stderr, "bootstrap: %s: lo cannot read the API %s (kubectl get --raw exited %d), so it does not apply the entry", r.entry, path, rc)
		return apiDoc{}, false
	}
	r.docs[path] = d
	return d, true
}

// resolve finds the resource of the kind of a hook. res is nil when the
// server does not serve the kind at any version: no live copy can exist.
// ok is false when the entry must fail: an apiVersion that lo does not
// put into a path, a read of the API that fails, or a kind that the
// server serves at another version only (kubectl cannot read such a live
// copy at the version of the render, so lo cannot tell if it exists).
func (r *hookReader) resolve(req hookRequest) (res *apiResource, ok bool) {
	group, version, valid := splitAPIVersion(req.apiVersion)
	if !valid {
		ui.ErrorTo(r.stderr, "bootstrap: %s: Helm hook %s: lo cannot read the API of its apiVersion, so it does not apply the entry", r.entry, req.object)
		return nil, false
	}
	path := apiPath(group, version)
	d, ok := r.get(path, groupVersion(group, version), false)
	if !ok {
		return nil, false
	}
	if a, found := findKind(d.resources, req.kind); found {
		return &a, true
	}
	// The kind is not served at this version. Look at each other version
	// of the group: the core group has only v1.
	versions := []string{"v1"}
	if group != "" {
		g, ok := r.get("/apis/"+group, group, true)
		if !ok {
			return nil, false
		}
		versions = g.versions
	}
	for _, v := range versions {
		if v == version {
			continue
		}
		other := apiPath(group, v)
		d, ok := r.get(other, groupVersion(group, v), false)
		if !ok {
			return nil, false
		}
		if !d.served {
			ui.ErrorTo(r.stderr, "bootstrap: %s: lo cannot read the API %s (the server does not serve it), so it does not apply the entry", r.entry, other)
			return nil, false
		}
		if _, found := findKind(d.resources, req.kind); found {
			ui.ErrorTo(r.stderr, "bootstrap: %s: Helm hook %s: the server serves its kind at another version only, so lo cannot tell if a live copy exists and does not apply the entry", r.entry, req.object)
			return nil, false
		}
	}
	ui.DebugTo(r.stderr, "bootstrap: %s: Helm hook %s: the server does not serve its kind, so no live copy exists", r.entry, req.object)
	return nil, true
}

// matchCopy is the index of the request that the live copy c answers, or
// -1. The copy has the apiVersion of the request, the kind that the API
// server gave for it, and its name. For a namespaced kind it has a
// namespace, the one of the request when the request has one (else the
// namespace of the kubeconfig). For a kind with no namespace it has none.
// Each request answers at most one copy.
func matchCopy(reqs []hookRequest, res []*apiResource, used []bool, c hookCopy) int {
	for i, req := range reqs {
		a := res[i]
		switch {
		case used[i], a == nil, c.apiVersion != req.apiVersion, c.kind != a.kind, c.name != req.name:
			continue
		case a.namespaced && (c.namespace == "" || (req.namespace != "" && req.namespace != c.namespace)):
			continue
		case !a.namespaced && c.namespace != "":
			continue
		}
		return i
	}
	return -1
}

// hookDelete is the delete of one live copy: the path of the copy, and the
// DeleteOptions with the preconditions uid and resourceVersion of the read.
// label is the label of the hook in the manifest (objectLabel).
type hookDelete struct {
	copy              hookCopy
	path, body, label string
}

// hookDeleteRequest builds the delete of the live copy c of the kind res.
// ok is false when a word of the path, the uid or the resourceVersion does
// not match pathSegmentRe (an empty one too).
func hookDeleteRequest(c hookCopy, res apiResource) (hookDelete, bool) {
	group, version, ok := splitAPIVersion(c.apiVersion)
	if !ok {
		return hookDelete{}, false
	}
	words := []string{res.plural, c.name, c.uid, c.resourceVersion}
	path := apiPath(group, version)
	if res.namespaced {
		words = append(words, c.namespace)
		path += "/namespaces/" + c.namespace
	}
	for _, w := range words {
		if !pathSegment(w) {
			return hookDelete{}, false
		}
	}
	type preconditions struct {
		UID             string `json:"uid"`
		ResourceVersion string `json:"resourceVersion"`
	}
	type options struct {
		Kind              string        `json:"kind"`
		APIVersion        string        `json:"apiVersion"`
		Preconditions     preconditions `json:"preconditions"`
		PropagationPolicy string        `json:"propagationPolicy"`
	}
	body := compactJSON(options{Kind: "DeleteOptions", APIVersion: "v1",
		Preconditions: preconditions{UID: c.uid, ResourceVersion: c.resourceVersion}, PropagationPolicy: "Background"})
	c.path = path + "/" + res.plural + "/" + c.name
	return hookDelete{copy: c, path: c.path, body: body + "\n"}, true
}

// hookTarget is the entry whose hooks recreateHooks deletes.
type hookTarget struct {
	entry, kubeconfig string
	// rendered is the render of the entry. manifest is what the entry
	// applies: the render without the hooks that lo leaves out and the
	// objects that --skip-client-side-owned leaves out.
	rendered, manifest string
	// stderr is the stderr of the entry. live is the stderr of the run
	// (Job.Live), which the scheduler does not buffer: the line of each
	// delete and the line of the copies that are gone go there. nil:
	// stderr.
	stderr, live io.Writer
	// checked: --skip-client-side-owned checked the field managers of the
	// live objects with the read snapshot (csaCheck.live). lo then deletes
	// a copy only when snapshot has it with the uid and the
	// resourceVersion of the read of the live copies, so the
	// preconditions of the delete are those of the read that decided its
	// owner: a client-side write after that read stops the entry.
	checked  bool
	snapshot []liveObject
	// force: the apply recreates an object with a field that is immutable
	// (kapply.Applier.ForceRecreate: --force-recreate,
	// LOK8S_FORCE_RECREATE, the re-apply of a parked entry). The dry run
	// excuses such a field only then (hookDryRun).
	force bool
	// gone: the live copies of the hooks of the entry that lo deleted
	// earlier in this bootstrap run, and whose end the wait saw
	// (Job.hooksGone). recreateHooks adds the copies that it deletes. A
	// live copy in the place of one of them, with another uid, came after
	// that delete: for example, the apply that failed before the entry
	// parked created it, and a hook Job of it can run. lo does not delete
	// such a copy again (afterDelete). nil: no memory.
	gone *[]hookCopy
}

// afterDelete reports whether lo deleted a copy of the same group, kind,
// namespace and name as c earlier in this run (t.gone), and c is another
// object (another uid): c came after that delete.
func (t hookTarget) afterDelete(c hookCopy) bool {
	if t.gone == nil {
		return false
	}
	return slices.ContainsFunc(*t.gone, func(g hookCopy) bool {
		return apiGroup(g.apiVersion) == apiGroup(c.apiVersion) && g.kind == c.kind && g.namespace == c.namespace && g.name == c.name && g.uid != c.uid
	})
}

// checkedCopy reports why lo does not delete the live copy c under
// --skip-client-side-owned: "" when the snapshot of the check of the
// field managers has c (its group, kind, namespace and name) with the same
// uid and resourceVersion.
func (t hookTarget) checkedCopy(c hookCopy) string {
	if !t.checked {
		return ""
	}
	i := slices.IndexFunc(t.snapshot, func(o liveObject) bool {
		return o.group == apiGroup(c.apiVersion) && o.kind == c.kind && o.namespace == c.namespace && o.name == c.name
	})
	switch {
	case i < 0:
		return "the check of the field managers did not read the live copy"
	case t.snapshot[i].uid != c.uid || t.snapshot[i].resourceVersion != c.resourceVersion:
		return "the live copy changed after the check of the field managers"
	}
	return ""
}

// liveOut is the writer of the lines of the deletes.
func (t hookTarget) liveOut() io.Writer {
	if t.live != nil {
		return t.live
	}
	return t.stderr
}

// recreateHooks deletes the live copies of the hooks that lo creates again,
// so that the apply creates them (bash: bootstrap::_hooks_recreate). All
// kubectl calls run with KUBERC=off and --kubeconfig <kc>:
//
//  1. For each hook, it reads the API of its apiVersion (get --raw
//     /api/v1 or /apis/<group>/<version>) and finds its kind there. A kind
//     that the server does not serve at any version (also the group, get
//     --raw /apis/<group>) has no live copy. A kind that it serves at
//     another version only makes the entry fail.
//  2. It reads the live copies of the other hooks (get -f -
//     --ignore-not-found -o go-template=<hookTemplate>, these hooks on
//     stdin). Each error of this read makes the entry fail.
//  3. Each live copy must answer one hook (matchCopy). A copy without the
//     annotation helm.sh/hook gets a [warn] line and stays, and so does a
//     copy that came after a delete of lo earlier in this run
//     (hookTarget.afterDelete). lo deletes no
//     copy of a kind that is not in hookDeletableKinds (the group of the
//     copy and the kind that the server gave). Under
//     --skip-client-side-owned, lo deletes no copy that the check of the
//     field managers did not read with the same uid and resourceVersion
//     (hookTarget.checkedCopy). It checks all copies before the first
//     delete.
//  4. The server dry run (hookDryRun) checks the other objects of the
//     entry and a new copy of each hook to delete. A dry run that fails
//     makes the entry fail before the first delete.
//  5. It deletes each copy with the annotation (delete --raw <path> -f -,
//     the DeleteOptions on stdin), after a line on the stderr of the run
//     that names the copy (hookDeleteText): the preconditions uid and
//     resourceVersion of the read make the API server refuse the delete
//     (409 Conflict) of a copy that changed or that another object took
//     the place of after the read. A delete that the server answers with
//     NotFound found the copy gone: lo goes on.
//  6. It waits until these copies are gone (wait --for=delete -f -
//     --timeout=120s).
//
// loss names the copies that are gone, and the copy that can be gone (a
// delete with another result than a success, a NotFound or a Conflict, or
// a cancel during the delete), also when a later step fails. heal is the
// scope of the heal of the apply that step 4 gives (hookDryRun), nil when
// lo deletes no copy (no dry run ran): the caller sets it on its
// kapply.Applier. ok is false when a step fails, or when a cancel stopped
// it: the entry then fails before its apply, and the caller names the
// copies of loss (hookGoneText). lo never prints the kubectl message: it
// can quote a value of the manifest.
func (e *Engine) recreateHooks(ctx context.Context, t hookTarget, p hookPlan) (loss hookLoss, heal kapply.HealScope, ok bool) {
	if len(p.recreate) == 0 {
		return loss, nil, true
	}
	stream, err := onlyObjects(t.rendered, p.recreate)
	var reqs []hookRequest
	ok = err == nil
	if ok {
		reqs, ok = hookRequests(stream)
	}
	if !ok {
		ui.ErrorTo(t.stderr, "bootstrap: %s: cannot take the Helm hooks out of the manifest", t.entry)
		return loss, nil, false
	}
	r := &hookReader{e: e, ctx: ctx, stderr: t.stderr, entry: t.entry, kubeconfig: t.kubeconfig, docs: map[string]apiDoc{}}
	res := make([]*apiResource, len(reqs))
	var labels []string
	for i, req := range reqs {
		a, ok := r.resolve(req)
		if !ok {
			return loss, nil, false
		}
		res[i] = a
		if a != nil {
			labels = append(labels, req.label)
		}
	}
	if len(labels) == 0 {
		return loss, nil, true
	}
	read, err := onlyObjects(t.rendered, labels)
	if err != nil {
		ui.ErrorTo(t.stderr, "bootstrap: %s: cannot take the Helm hooks out of the manifest", t.entry)
		return loss, nil, false
	}
	var out, errOut strings.Builder
	err = e.Runner.Run(ctx, execx.Cmd{
		Name:   "kubectl",
		Args:   []string{"--kubeconfig", t.kubeconfig, "get", "-f", "-", "--ignore-not-found", "-o", "go-template=" + hookTemplate},
		Env:    []string{execx.KubeRCOff},
		Stdin:  strings.NewReader(read),
		Stdout: &out, Stderr: &errOut,
	})
	if ctx.Err() != nil {
		// A cancel stopped the read: the run reports the cancel. bash has
		// no twin: the shell stops on the signal.
		return loss, nil, false
	}
	if err != nil {
		ui.ErrorTo(t.stderr, "bootstrap: %s: lo cannot read the live copies of the Helm hooks (kubectl get exited %d), so it does not apply the entry", t.entry, hookExitCode(err))
		return loss, nil, false
	}
	copies, ok := parseHookCopies(out.String())
	if !ok {
		ui.ErrorTo(t.stderr, "bootstrap: %s: lo cannot read the live copies of the Helm hooks (the answer has an unknown shape), so it does not apply the entry", t.entry)
		return loss, nil, false
	}
	used := make([]bool, len(reqs))
	var dels []hookDelete
	for _, c := range copies {
		i := matchCopy(reqs, res, used, c)
		if i < 0 {
			ui.ErrorTo(t.stderr, "bootstrap: %s: the read gave %s, which lo did not ask for, so it does not apply the entry", t.entry, c.object())
			return loss, nil, false
		}
		used[i] = true
		if !c.hook {
			ui.WarnTo(t.stderr, "bootstrap: %s: %s: the live object is not a Helm hook, so lo does not delete it before the apply", t.entry, c.object())
			continue
		}
		if t.afterDelete(c) {
			ui.WarnTo(t.stderr, "bootstrap: %s: %s: %s", t.entry, c.object(), hookAfterDeleteText)
			continue
		}
		// The kind that the API server gave: a kind that the render wrote
		// in another case, or as an alias, ends here.
		if !deletableKind(apiGroup(c.apiVersion), c.kind) {
			ui.ErrorTo(t.stderr, "bootstrap: %s: %s: lo does not delete an object of this kind, so it does not apply the entry", t.entry, c.object())
			return loss, nil, false
		}
		if why := t.checkedCopy(c); why != "" {
			ui.ErrorTo(t.stderr, "bootstrap: %s: %s: %s, so lo does not delete it and does not apply the entry", t.entry, c.object(), why)
			return loss, nil, false
		}
		d, ok := hookDeleteRequest(c, *res[i])
		if !ok {
			ui.ErrorTo(t.stderr, "bootstrap: %s: %s: lo cannot build the delete of the live copy, so it does not apply the entry", t.entry, c.object())
			return loss, nil, false
		}
		d.label = reqs[i].label
		dels = append(dels, d)
	}
	if len(dels) == 0 {
		return loss, nil, true
	}
	heal, ok = e.hookDryRun(ctx, t, dels)
	if !ok {
		return loss, nil, false
	}
	for _, d := range dels {
		fmt.Fprintln(t.liveOut(), hookDeleteText(t.entry, d.copy))
		var errOut strings.Builder
		err := e.Runner.Run(ctx, execx.Cmd{
			Name:   "kubectl",
			Args:   []string{"--kubeconfig", t.kubeconfig, "delete", "--raw", d.path, "-f", "-"},
			Env:    []string{execx.KubeRCOff},
			Stdin:  strings.NewReader(d.body),
			Stdout: io.Discard, Stderr: &errOut,
		})
		if ctx.Err() != nil {
			// The delete can have reached the API server before the
			// cancel: lo names the copy as one that can be gone.
			loss.maybe = append(loss.maybe, d.copy)
			return loss, nil, false
		}
		switch {
		case err == nil:
		case statusOnly(errOut.String(), "NotFound"):
			// The copy is gone (a controller or the TTL of a Job deleted
			// it after the read). The wait checks that it is gone.
			ui.DebugTo(t.stderr, "bootstrap: %s: Helm hook %s: the live copy was gone at the delete", t.entry, d.copy.object())
		case statusOnly(errOut.String(), "Conflict"):
			ui.ErrorTo(t.stderr, "bootstrap: %s: %s: the live copy changed after the read, so lo does not delete it and does not apply the entry", t.entry, d.copy.object())
			return loss, nil, false
		default:
			// The answer can be lost after the server deleted the copy
			// (a connection that closed, a timeout).
			loss.maybe = append(loss.maybe, d.copy)
			ui.ErrorTo(t.stderr, "bootstrap: %s: lo cannot delete the live copies of the Helm hooks (kubectl delete exited %d), so it does not apply the entry", t.entry, hookExitCode(err))
			return loss, nil, false
		}
		loss.gone = append(loss.gone, d.copy)
	}
	err = e.Runner.Run(ctx, execx.Cmd{
		Name:   "kubectl",
		Args:   []string{"--kubeconfig", t.kubeconfig, "wait", "--for=delete", "-f", "-", "--timeout=120s"},
		Env:    []string{execx.KubeRCOff},
		Stdin:  strings.NewReader(hookWaitManifest(loss.gone)),
		Stdout: io.Discard, Stderr: io.Discard,
	})
	if ctx.Err() != nil {
		return loss, nil, false
	}
	if err != nil {
		ui.ErrorTo(t.stderr, "bootstrap: %s: lo cannot wait until the live copies of the Helm hooks are gone (kubectl wait exited %d), so it does not apply the entry", t.entry, hookExitCode(err))
		return loss, nil, false
	}
	for _, c := range loss.gone {
		ui.DebugTo(t.stderr, "bootstrap: %s: Helm hook %s: gone, the apply creates it again", t.entry, c.object())
	}
	// The memory is a slice of the scheduler, so no write of it can fail
	// (the bash twin writes a file, and a write that fails makes the entry
	// fail before its apply).
	if t.gone != nil {
		*t.gone = append(*t.gone, loss.gone...)
	}
	return loss, heal, true
}

// hookAfterDeleteText ends the [warn] line of a live copy that came after
// the delete of a copy earlier in this run (hookTarget.afterDelete).
const hookAfterDeleteText = "lo deleted the live copy earlier in this run, and this copy came after that delete (for example from the apply that failed), so lo does not delete it again and the apply updates it in place"

// hookDrySuffix ends the temporary name of the dry run of a new copy
// (hookDryName).
const hookDrySuffix = "-lodry"

// dryNameRe is a name that lo gives a temporary name: ASCII, so that each
// character is one byte (bash: the name test of _BOOTSTRAP_DRY_NAME_YQ).
var dryNameRe = regexp.MustCompile(`^[A-Za-z0-9._:-]+$`)

// hookDryName is the temporary name of the dry run of a new copy of the
// object with the name name (bash: bootstrap::_dry_name). It has the
// length of the name, so that a check of the length (the 63 characters of
// the name of a Job, which goes into a label of its Pods) sees the same
// length: the end of the name becomes hookDrySuffix. A name of at most 6
// characters gets the suffix after it. A - or . before the suffix becomes
// x (a name with ".-" is not valid). When the result is the name itself
// (a name that ends with -lodry), its last character becomes x.
func hookDryName(name string) string {
	tmp := name + hookDrySuffix
	if n := len(name) - len(hookDrySuffix); n > 0 {
		head := name[:n]
		if strings.HasSuffix(head, "-") || strings.HasSuffix(head, ".") {
			head = head[:n-1] + "x"
		}
		tmp = head + hookDrySuffix
	}
	if tmp == name {
		tmp = tmp[:len(tmp)-1] + "x"
	}
	return tmp
}

// plainMap reports whether the map node n has no merge key (<<) and no
// key that is an alias (bash: the key tests of _BOOTSTRAP_DRY_NAME_YQ).
func plainMap(n *yaml.Node) bool {
	for i := 0; i+1 < len(n.Content); i += 2 {
		if k := n.Content[i]; k.Kind == yaml.AliasNode || k.ShortTag() == "!!merge" {
			return false
		}
	}
	return true
}

// oneValue is the value of the key key of the map node n, or nil when n
// holds the key not once (no time, or more than one time).
func oneValue(n *yaml.Node, key string) *yaml.Node {
	var v *yaml.Node
	for i := 0; i+1 < len(n.Content); i += 2 {
		if k := n.Content[i]; k.Kind == yaml.ScalarNode && k.Value == key {
			if v != nil {
				return nil
			}
			v = n.Content[i+1]
		}
	}
	return v
}

// dryCopyDoc is the object of the stream doc (one object, as onlyObjects
// gives it) with its temporary name (hookDryName), as YAML: lo changes only
// the value of metadata.name (in double quotes). The document stays YAML,
// as the apply sends it: each other value keeps its text and its style (an
// octal 0755 and a YAML 1.1 bool yes stay as they are, as kubectl reads
// them in the apply), and a comment stays; the encoder indents the items
// of a list again, as yq does (bash: bootstrap::_hooks_dry_copy, with yq).
// ok is false when doc does not hold exactly one object, or when
// lo cannot change the name alone: the object or its metadata holds a merge
// key (<<) or a key that is an alias; metadata or metadata.name is not
// there once; metadata is not a plain map (an alias, an anchor, a tag; a
// block or a flow map, with no other style); metadata.name is not a plain
// string (an alias, an anchor, a tag, a literal or folded block: a plain,
// single-quoted or double-quoted scalar only) of the characters of
// dryNameRe. An alias or an anchor on the name would change other values
// of the YAML too.
func dryCopyDoc(doc string) (obj, tmp string, ok bool) {
	dec := yaml.NewDecoder(strings.NewReader(doc))
	var top, root *yaml.Node
	for {
		var node yaml.Node
		if err := dec.Decode(&node); err != nil {
			if !errors.Is(err, io.EOF) {
				return "", "", false
			}
			break
		}
		r := &node
		if r.Kind == yaml.DocumentNode && len(r.Content) == 1 {
			r = r.Content[0]
		}
		if r.Kind != yaml.MappingNode || r.ShortTag() != "!!map" {
			continue
		}
		if root != nil {
			return "", "", false
		}
		top, root = &node, r
	}
	if root == nil || !plainMap(root) {
		return "", "", false
	}
	meta := oneValue(root, "metadata")
	if meta == nil || meta.Kind != yaml.MappingNode || meta.Anchor != "" || meta.ShortTag() != "!!map" ||
		(meta.Style != 0 && meta.Style != yaml.FlowStyle) || !plainMap(meta) {
		return "", "", false
	}
	n := oneValue(meta, "name")
	if n == nil || n.Kind != yaml.ScalarNode || n.Anchor != "" || n.ShortTag() != "!!str" ||
		(n.Style != 0 && n.Style != yaml.SingleQuotedStyle && n.Style != yaml.DoubleQuotedStyle) || !dryNameRe.MatchString(n.Value) {
		return "", "", false
	}
	tmp = hookDryName(n.Value)
	n.Value, n.Style = tmp, yaml.DoubleQuotedStyle
	out, err := marshalYAML(top)
	if err != nil {
		return "", "", false
	}
	return out, tmp, true
}

// The lines of the stderr of a server dry run of one object that
// dryClassify reads (bash: _BOOTSTRAP_DRY_*_RE, the same expressions; Go
// and jq read each of them the same way: no class such as \s, whose
// characters differ). dryHintRe is the second line of a missing CRD.
// kubectl prints an Invalid error of one object as "The <Kind> "<name>"
// is invalid: <cause>", or, with more than one cause, as that line with
// no cause (dryHeaderRe) and a line "* <cause>" for each cause
// (dryBulletRe); an error of more than one object as "Error from server
// (Invalid): <Kind> "<name>" is invalid: [<cause>, <cause>]" (dryInvalidRe
// reads both, dryCauseRe splits the list). The object of dryInvalidRe and
// dryHeaderRe is kapply.HealObjectExpr, the expression of the heal of the
// apply: an error that names its object in another form (a resource in
// lower case, as a ValidatingAdmissionPolicy writes it) is no Invalid
// error here. dryImmutableRe reads a field that is immutable, also the
// data of a sealed Secret or ConfigMap ("field is immutable when
// `immutable` is set", \x60 is the backquote).
var (
	dryCRDRe         = regexp.MustCompile(`\Aerror: (?:resource mapping not found for name: "[^"]*" namespace: "[^"]*" from "[^"]*"|unable to recognize "[^"]*"): no matches for kind "([^"]+)" in version "([^"]+)"\z`)
	dryHintRe        = regexp.MustCompile(`\Aensure CRDs are installed first\z`)
	dryNamespaceRe   = regexp.MustCompile(`\AError from server \(NotFound\): namespaces "([^"]+)" not found\z`)
	dryWebhookRe     = regexp.MustCompile(`\AError from server \(InternalError\): Internal error occurred: failed calling webhook "([^"]+)": failed to call webhook: Post "https://([a-z0-9](?:[-a-z0-9]*[a-z0-9])?)\.([a-z0-9](?:[-a-z0-9]*[a-z0-9])?)\.svc(?:\.cluster\.local)?(?::[0-9]+)?(?:/[^"]*)?": `)
	dryTerminatingRe = regexp.MustCompile(`object is being deleted|being deleted:|because it is being terminated`)
	dryInvalidRe     = regexp.MustCompile(`\A(?:Error from server \(Invalid\): |The )` + kapply.HealObjectExpr + `: (?<causes>.+)\z`)
	dryHeaderRe      = regexp.MustCompile(`\AThe ` + kapply.HealObjectExpr + `: ?\z`)
	dryBulletRe      = regexp.MustCompile(`\A\* (.+)\z`)
	dryCauseRe       = regexp.MustCompile(`, (?<c>[^\t\n\f\r ,:"]+: (?:Not found|Required value|Duplicate value|Invalid value|Unsupported value|Forbidden|Too long|Too many|Internal error|Type error))`)
	dryImmutableRe   = regexp.MustCompile(`: field is immutable(?: when \x60immutable\x60 is set)?\z`)
)

// dryContext is what the entry creates that a server dry run cannot see
// (bash: bootstrap::_dry_context): the group, the kind and each served
// version of each CustomResourceDefinition (spec.group, spec.names.kind,
// the name of each item of spec.versions with served: true), the name of
// each Namespace, and the namespace and the name of each Service. Each
// kind is the kind of the core group or of apiextensions.k8s.io, in this
// case of the letters.
type dryContext struct {
	crds       map[[3]string]bool
	services   map[[2]string]bool
	namespaces map[string]bool
}

// newDryContext reads the dryContext of the stream (what the entry
// applies). A document that does not decode ends the read.
func newDryContext(stream string) dryContext {
	c := dryContext{crds: map[[3]string]bool{}, services: map[[2]string]bool{}, namespaces: map[string]bool{}}
	dec := yaml.NewDecoder(strings.NewReader(stream))
	for {
		var node yaml.Node
		if dec.Decode(&node) != nil {
			return c
		}
		m, isObject, err := decodeObject(&node)
		if err != nil || !isObject {
			continue
		}
		meta, _ := mapField(m, "metadata")
		spec, _ := mapField(m, "spec")
		names, _ := mapField(spec, "names")
		switch group, kind := apiGroup(stringField(m, "apiVersion")), stringField(m, "kind"); {
		case group == "apiextensions.k8s.io" && kind == "CustomResourceDefinition":
			versions, _ := mapField(spec, "versions")
			list, _ := versions.([]any)
			for _, v := range list {
				if served, _ := mapField(v, "served"); served == true {
					c.crds[[3]string{stringField(spec, "group"), stringField(names, "kind"), stringField(v, "name")}] = true
				}
			}
		case group == "" && kind == "Namespace":
			c.namespaces[stringField(meta, "name")] = true
		case group == "" && kind == "Service":
			c.services[[2]string{stringField(meta, "namespace"), stringField(meta, "name")}] = true
		}
	}
}

// dryVerdict is what lo does with an object whose server dry run failed
// (dryClassify). The bash twin prints the same words.
type dryVerdict string

const (
	// dryExcused: each error is one that the apply waits for: a missing
	// CRD that the entry creates and that serves the version, a missing
	// Namespace that the entry creates, or a webhook whose Service the
	// entry creates (the retry of the apply, raceRe).
	dryExcused dryVerdict = "excused"
	// dryReplace: as dryExcused, and the server refuses a field that is
	// immutable, with force: the heal of the apply recreates the object, so
	// lo dry-runs a new copy of it under a temporary name (dryCopy).
	dryReplace dryVerdict = "replace"
	// dryTerminating: the object or its namespace is being deleted. The
	// entry does not park: a run with force does this dry run again and
	// gets the same verdict, so the finalizer heal of the apply never runs
	// for an entry with a hook to create again (docs/guide/addons.md).
	dryTerminating dryVerdict = "terminating"
	// dryWebhook: a webhook that the server cannot call, and the entry does
	// not create its Service.
	dryWebhook dryVerdict = "webhook"
	// dryImmutable: each cause of the error is a field that is immutable,
	// with no force: only a recreate can change the object.
	dryImmutable dryVerdict = "immutable"
	// dryFailed: another error, or an error with a cause of another kind.
	dryFailed dryVerdict = "failed"
)

// dryRank orders the verdicts of the causes of one error: the verdict of
// the object is the verdict of its cause with the highest rank (the first
// such cause).
var dryRank = map[dryVerdict]int{dryExcused: 1, dryReplace: 2, dryImmutable: 3, dryWebhook: 4, dryTerminating: 5, dryFailed: 6}

// dryClassify reads the stderr of a server dry run of one object that
// failed (bash: bootstrap::_dry_classify). Each line that is not empty, a
// warning of the API server ("Warning: "), dryHintRe or dryHeaderRe is a
// cause, with its verdict (dryLine); the object gets the verdict of the
// highest rank (dryRank: failed, terminating, webhook, immutable, replace,
// excused). So the object is excused only when each cause is (dryExcused,
// or dryReplace with force). A stderr with no cause is dryFailed. webhook
// is the name of the webhook of dryWebhook, escaped (kapply.EscapeText).
func dryClassify(stderr string, c dryContext, force bool) (v dryVerdict, webhook string) {
	v = dryFailed
	best := 0
	for line := range strings.SplitSeq(stderr, "\n") {
		if line == "" || strings.HasPrefix(line, "Warning: ") || dryHintRe.MatchString(line) || dryHeaderRe.MatchString(line) {
			continue
		}
		if lv, w := dryLine(line, c, force); dryRank[lv] > best {
			v, webhook, best = lv, w, dryRank[lv]
		}
	}
	return v, webhook
}

// dryLine is the verdict of one cause of dryClassify. A missing kind is
// dryExcused only when the entry holds its CRD, and the CRD serves the
// version of the error. A line of an Invalid error is dryReplace (with
// force) or dryImmutable only when each of its causes is a field that is
// immutable.
func dryLine(line string, c dryContext, force bool) (dryVerdict, string) {
	if m := dryCRDRe.FindStringSubmatch(line); m != nil {
		if c.crds[[3]string{apiGroup(m[2]), m[1], apiVersionName(m[2])}] {
			return dryExcused, ""
		}
		return dryFailed, ""
	}
	if m := dryNamespaceRe.FindStringSubmatch(line); m != nil {
		if c.namespaces[m[1]] {
			return dryExcused, ""
		}
		return dryFailed, ""
	}
	if m := dryWebhookRe.FindStringSubmatch(line); m != nil {
		if c.services[[2]string{m[3], m[2]}] {
			return dryExcused, ""
		}
		return dryWebhook, kapply.EscapeText(m[1])
	}
	if dryTerminatingRe.MatchString(line) {
		return dryTerminating, ""
	}
	var causes string
	if m := dryInvalidRe.FindStringSubmatch(line); m != nil {
		causes = m[dryInvalidRe.SubexpIndex("causes")]
		if strings.HasPrefix(causes, "[") && strings.HasSuffix(causes, "]") {
			causes = causes[1 : len(causes)-1]
		}
		causes = dryCauseRe.ReplaceAllString(causes, "\n${c}")
	} else if m := dryBulletRe.FindStringSubmatch(line); m != nil {
		causes = m[1]
	} else {
		return dryFailed, ""
	}
	for cause := range strings.SplitSeq(causes, "\n") {
		if !dryImmutableRe.MatchString(cause) {
			return dryFailed, ""
		}
	}
	if force {
		return dryReplace, ""
	}
	return dryImmutable, ""
}

// apiVersionName is the version of an apiVersion: the text after the
// first /, or the whole apiVersion of the core group (bash: the jq
// function version of _BOOTSTRAP_DRY_CLASSIFY_JQ).
func apiVersionName(apiVersion string) string {
	if _, version, ok := strings.Cut(apiVersion, "/"); ok {
		return version
	}
	return apiVersion
}

// hookDryRunFailed prints the [error] line of a dry run that failed on
// the stderr of the entry. lo does not print the kubectl message (it can
// quote a value of the manifest), unless LO_SHOW_SENSITIVE_OUTPUT=1
// (kapply.ShowSensitive): then a [warn] line that names the entry and the
// message come first, on the stderr of the run (hookTarget.liveOut). The
// scheduler parks an entry on the text of its stderr (reap): the message
// stays out of it, so the opt-in does not change the park. The verdict and
// the park come from the [error] line only.
func hookDryRunFailed(t hookTarget, line, msg string) {
	if !kapply.ShowSensitive() {
		ui.ErrorTo(t.stderr, "%s. lo does not show the kubectl message: it can quote a value of the manifest. To see it, run again with %s=1", line, kapply.ShowSensitiveEnv)
		return
	}
	ui.WarnTo(t.liveOut(), "bootstrap: %s: %s", t.entry, kapply.ShowSensitiveText("the kubectl message of the dry run"))
	if msg = strings.TrimRight(msg, "\n"); msg != "" {
		fmt.Fprintln(t.liveOut(), msg)
	}
	ui.ErrorTo(t.stderr, "%s", line)
}

// dryNoDelete ends each [error] line of the dry run.
const dryNoDelete = "lo deletes no live copy of a Helm hook and does not apply the entry"

// nonScalarKeyText is the cause of the [error] line of an entry with an
// object with a key that is not a scalar (kapply.NonScalarKey).
const nonScalarKeyText = "an object of the entry has a key that is an alias, a map or a list, so lo cannot know which object the heal of the apply recreates"

// dryApply runs one server dry run as the apply sends it: KUBERC=off
// kubectl --kubeconfig <kc> apply --server-side --force-conflicts
// --dry-run=server -f -, stdin on stdin. It returns the exit code (0 when
// it worked) and the stderr; ok is false at a cancel.
func (e *Engine) dryApply(ctx context.Context, t hookTarget, stdin string) (rc int, msg string, ok bool) {
	var errOut strings.Builder
	err := e.Runner.Run(ctx, execx.Cmd{
		Name:   "kubectl",
		Args:   []string{"--kubeconfig", t.kubeconfig, "apply", "--server-side", "--force-conflicts", "--dry-run=server", "-f", "-"},
		Env:    []string{execx.KubeRCOff},
		Stdin:  strings.NewReader(stdin),
		Stdout: io.Discard, Stderr: &errOut,
	})
	if ctx.Err() != nil {
		return 0, "", false
	}
	if err != nil {
		return hookExitCode(err), errOut.String(), true
	}
	return 0, "", true
}

// hookDryRun is the server dry run before the first delete (bash:
// bootstrap::_hooks_dry_run). The apply after the deletes creates each
// deleted hook again and applies the other objects of the entry: the dry
// run checks both before lo deletes a copy, with the request of the apply
// (dryApply). All calls run with KUBERC=off and --kubeconfig <kc>:
//
//  1. The other objects (t.manifest without the hooks of dels), in one dry
//     run (dryOther). When it fails, a dry run of each object alone finds
//     the objects that fail, and dryClassify reads the error of each.
//  2. A new copy of each object that the heal of the apply recreates (an
//     immutable field, with force) and of each hook of dels, under a
//     temporary name (dryCopy).
//
// heal is the scope of the heal of the apply (kapply.Applier.HealScope):
// the objects of step 2 that the heal recreates, the only objects whose
// new copy the dry run checked. It is not nil when ok. ok is false when a
// dry run fails (a cancel too): lo printed the [error] line (none for a
// cancel), and deletes nothing. Before step 1, an object of t.manifest
// with a key that is not a scalar (kapply.NonScalarKey) fails the entry:
// the heal cannot know which object it is. What the dry run cannot see is
// in docs/guide/addons.md (a check of the name, a check that needs the old
// copy, an object that the same apply creates first).
func (e *Engine) hookDryRun(ctx context.Context, t hookTarget, dels []hookDelete) (heal kapply.HealScope, ok bool) {
	// The heal of the apply reads the identity of each object of
	// t.manifest (kapply.NewHealScope). A key that is not a scalar hides
	// it: yq and kubectl can read another object than the heal. The line
	// holds no "field is immutable", so the scheduler does not park the
	// entry.
	if kapply.NonScalarKey(t.manifest) {
		ui.ErrorTo(t.stderr, "bootstrap: %s: %s; %s", t.entry, nonScalarKeyText, dryNoDelete)
		return nil, false
	}
	labels := make([]string, 0, len(dels))
	for _, d := range dels {
		labels = append(labels, d.label)
	}
	other, err := withoutObjects(t.manifest, labels)
	if err != nil {
		ui.ErrorTo(t.stderr, "bootstrap: %s: cannot take the Helm hooks out of the manifest", t.entry)
		return nil, false
	}
	replace, ok := e.dryOther(ctx, t, other)
	if !ok {
		return nil, false
	}
	for _, d := range dels {
		doc, err := onlyObjects(t.manifest, []string{d.label})
		if err != nil {
			ui.ErrorTo(t.stderr, "bootstrap: %s: cannot take the Helm hooks out of the manifest", t.entry)
			return nil, false
		}
		if !e.dryCopy(ctx, t, "Helm hook "+d.copy.object(), doc) {
			return nil, false
		}
	}
	docs := make([]string, 0, len(replace))
	for _, r := range replace {
		if !e.dryCopy(ctx, t, r.object, r.doc) {
			return nil, false
		}
		docs = append(docs, r.doc)
	}
	return kapply.NewHealScope(docs...), true
}

// dryObject is an object of the dry run: its name (objectName, escaped)
// and its document.
type dryObject struct{ object, doc string }

// dryOther is step 1 of hookDryRun: the dry run of the other objects. When
// the dry run of all of them fails, each object gets a dry run alone, in
// the order of the manifest (each label once). An object whose dry run
// fails gets the verdict of dryClassify (the dryContext of t.manifest):
// dryExcused gives a [warn] line and lo goes on; dryReplace a [warn] line,
// and the object goes into replace (a new copy for step 2). dryReplace and
// dryImmutable stay only when the error names the object as the heal of
// the apply reads it (kapply.Heals: its kind and its name): else the heal
// does not act on it, and the verdict is dryFailed. Each other verdict
// makes the entry fail with an [error] line that names the object (and
// the webhook), before any delete; the line of dryImmutable holds the
// text "field is immutable", so the scheduler parks the entry, and the
// prompt or --force-recreate re-applies it with force. When each object
// alone works, the entry fails too: lo cannot tell what failed. ok is
// false when the entry must fail, or at a cancel.
func (e *Engine) dryOther(ctx context.Context, t hookTarget, other string) (replace []dryObject, ok bool) {
	if strings.TrimSpace(other) == "" {
		return nil, true
	}
	rc, _, ok := e.dryApply(ctx, t, other)
	if !ok || rc == 0 {
		return nil, ok
	}
	docs, parsed := manifestObjects(other)
	if !parsed {
		ui.ErrorTo(t.stderr, "bootstrap: %s: the server dry run of the other objects of the entry failed (kubectl apply exited %d), and lo cannot read its objects, so %s", t.entry, rc, dryNoDelete)
		return nil, false
	}
	dc := newDryContext(t.manifest)
	seen, failed := map[string]bool{}, false
	for _, d := range docs {
		if seen[d.label] {
			continue
		}
		seen[d.label] = true
		doc, err := onlyObjects(other, []string{d.label})
		if err != nil {
			ui.ErrorTo(t.stderr, "bootstrap: %s: cannot take the Helm hooks out of the manifest", t.entry)
			return nil, false
		}
		one, msg, ok := e.dryApply(ctx, t, doc)
		if !ok {
			return nil, false
		}
		if one == 0 {
			continue
		}
		failed = true
		name := objectName(liveObject{kind: d.kind, namespace: d.namespace, name: d.name})
		head := fmt.Sprintf("bootstrap: %s: %s: ", t.entry, name)
		v, webhook := dryClassify(msg, dc, t.force)
		if (v == dryReplace || v == dryImmutable) && !kapply.Heals(msg, d.kind, d.name) {
			v = dryFailed
		}
		switch v {
		case dryExcused:
			ui.WarnTo(t.stderr, "%sthe server dry run found a missing CRD or namespace that the entry creates, or a webhook whose Service the entry creates: the apply waits for these, so lo goes on", head)
		case dryReplace:
			ui.WarnTo(t.stderr, "%sa field cannot change in place, and the apply recreates the object (--force-recreate): lo dry-runs a new copy under a temporary name", head)
			replace = append(replace, dryObject{object: name, doc: doc})
		case dryTerminating:
			hookDryRunFailed(t, head+"the object or its namespace is terminating (the server dry run): wait until it is gone, then run the entry again; "+dryNoDelete, msg)
			return nil, false
		case dryWebhook:
			hookDryRunFailed(t, fmt.Sprintf("%sthe server dry run cannot call the webhook %s, and the entry does not create its Service: wait until the webhook serves, then run the entry again; %s", head, webhook, dryNoDelete), msg)
			return nil, false
		case dryImmutable:
			hookDryRunFailed(t, head+"a field is immutable (the server dry run), so only a recreate can change the object: run again with --force-recreate, or answer yes at the prompt; "+dryNoDelete, msg)
			return nil, false
		default:
			hookDryRunFailed(t, fmt.Sprintf("%sthe server dry run failed (kubectl apply exited %d), so %s", head, one, dryNoDelete), msg)
			return nil, false
		}
	}
	if !failed {
		ui.ErrorTo(t.stderr, "bootstrap: %s: the server dry run of the other objects of the entry failed (kubectl apply exited %d), and the dry run of each object alone worked, so %s", t.entry, rc, dryNoDelete)
		return nil, false
	}
	return replace, true
}

// dryCopy is the dry run of a new copy of the object of doc (one object)
// under its temporary name (dryCopyDoc, the same namespace), as the apply
// after the delete sends it (dryApply). First a read of the temporary name
// (get -f - --ignore-not-found -o name): a live object with that name
// would make the dry run an update, so it makes the entry fail. what names
// the object in the lines. ok is false when the entry must fail (lo
// printed the [error] line), or at a cancel.
func (e *Engine) dryCopy(ctx context.Context, t hookTarget, what, doc string) bool {
	obj, tmp, ok := dryCopyDoc(doc)
	if !ok {
		ui.ErrorTo(t.stderr, "bootstrap: %s: %s: lo cannot build the dry run of a new copy (metadata.name must be one plain string, with no anchor, alias, tag or merge key), so %s", t.entry, what, dryNoDelete)
		return false
	}
	var out strings.Builder
	err := e.Runner.Run(ctx, execx.Cmd{
		Name:   "kubectl",
		Args:   []string{"--kubeconfig", t.kubeconfig, "get", "-f", "-", "--ignore-not-found", "-o", "name"},
		Env:    []string{execx.KubeRCOff},
		Stdin:  strings.NewReader(obj),
		Stdout: &out, Stderr: io.Discard,
	})
	if ctx.Err() != nil {
		return false
	}
	if err != nil {
		ui.ErrorTo(t.stderr, "bootstrap: %s: %s: lo cannot read the temporary name %s of the dry run (kubectl get exited %d), so %s", t.entry, what, tmp, hookExitCode(err), dryNoDelete)
		return false
	}
	if strings.TrimSpace(out.String()) != "" {
		ui.ErrorTo(t.stderr, "bootstrap: %s: %s: a live object has the temporary name %s of the dry run, so %s", t.entry, what, tmp, dryNoDelete)
		return false
	}
	rc, msg, ok := e.dryApply(ctx, t, obj)
	if !ok {
		return false
	}
	if rc != 0 {
		hookDryRunFailed(t, fmt.Sprintf("bootstrap: %s: %s: the server dry run of a new copy failed (kubectl apply exited %d), so %s", t.entry, what, rc, dryNoDelete), msg)
		return false
	}
	return true
}

// hookExitCode is the exit code of a kubectl call that failed: 127 when it
// did not start (bash: the shell's 127 of a command that is not found).
func hookExitCode(err error) int {
	if execx.LaunchFailed(err) {
		return 127
	}
	return execx.ExitCode(err)
}
