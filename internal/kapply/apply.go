// apply.go — the Go port of kapply::apply and its healing half
// (.lok8s/utils/kapply.sh): server-side kubectl apply with bounded,
// interactive-or-opt-in self-healing.
//
// Two cluster states a plain `kubectl apply` can NEVER reconcile on its own,
// and which a naive retry/Tilt loop spins on forever:
//  1. an IMMUTABLE field changed (spec.selector, a Job's spec.template, a
//     Service's clusterIP, …). The object can only change by recreation.
//  2. an object is stuck TERMINATING — deletionTimestamp set but a finalizer
//     never clears. It blocks recreation until the finalizer goes.
//
// On either state Apply heals just the affected objects (recreate / clear
// finalizers) and re-applies ONCE. The decision is:
//   - ForceRecreate (--force-recreate / LOK8S_FORCE_RECREATE) → heal, no
//     questions asked;
//   - an interactive terminal → PROMPT [y/N];
//   - no tty / CI / LOK8S_NONINTERACTIVE → fail fast with a remediation hint.
//
// Force-finalizing a stuck-Terminating NAMESPACE is the one heal destructive
// enough to get a SECOND, pointed confirm in the interactive path;
// ForceRecreate still skips it. Every OTHER apply error is returned unchanged
// so existing retry logic (CRD-not-established, webhook-not-ready) keeps
// working.
//
// Display: the kubectl output stays private (private.go): it can quote a
// value of the manifest. A pass prints a summary line and, on a failure, a
// fixed line with the exit code — off a terminal byte-identical to bash. On
// a terminal the summary is the FINAL state, without the in-flight spinner
// of bash (the documented simplification of Run). LO_SHOW_SENSITIVE_OUTPUT=1
// prints the kubectl output as before: off a terminal the whole text, on a
// terminal the surfaced error lines.
package kapply

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"regexp"
	"slices"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/kernpilot/lok8s/internal/clock"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/ui"
	"github.com/kernpilot/lok8s/internal/yqsem"
	"gopkg.in/yaml.v3"
)

// HealObjectExpr is the expression of the object that an immutable-field
// error of kubectl names. kubectl phrases this two ways, both handled:
//
//	client-side : `The <Kind> "<name>" is invalid: <field>: ... immutable`
//	server-side : `Error from server (Invalid): <Kind>.<group> "<name>" is invalid: ...`
//
// (core resources have no `.<group>`). The heal (healImmutable) reads the
// kind and the name of each object with it. The server dry run of the
// bootstrap builds its expressions of an Invalid error from it, so the dry
// run says "the apply recreates the object" only for an error that the
// heal acts on. It is one expression for Go (RE2), grep -E and jq
// (Oniguruma); the bash twin is _KAPPLY_HEAL_OBJECT_RE, the same text (a
// test compares them).
const HealObjectExpr = `[A-Z][A-Za-z]+(\.[a-z0-9.-]+)? "[^"]+" is invalid`

// immutableObjRe extracts the objects of HealObjectExpr.
var immutableObjRe = regexp.MustCompile(HealObjectExpr)

// Applier is the configured apply/heal pipeline. The zero value is not
// usable — construct with NewApplier (which reads the same env the bash
// implementation did) or fill the fields explicitly in tests.
type Applier struct {
	Runner execx.Runner
	// Stdout receives the summary line of a pass ("✓ <label> · N
	// resources"), and the kubectl output under ShowSensitive.
	Stdout io.Writer
	// Stderr receives the warn/error lines (the fixed line of a failed
	// pass), and the surfaced kubectl errors under ShowSensitive.
	Stderr io.Writer

	// Private, when set, receives the kubectl output of each pass (stdout
	// and stderr together), which lo never prints: the bootstrap scheduler
	// reads it to park an entry on a conflict and to count its objects. With
	// Private set, a pass prints no summary line: the scheduler prints one
	// block per entry (bash: KAPPLY_PRIVATE_LOG).
	Private io.Writer
	// ShowSensitive is LO_SHOW_SENSITIVE_OUTPUT=1: print the kubectl output
	// of each pass as lo did before it kept the output private (off a
	// terminal the whole text, on a terminal the error lines of a failed
	// pass), after a [warn] line.
	ShowSensitive bool

	// ForceRecreate is LOK8S_FORCE_RECREATE: heal without prompting.
	ForceRecreate bool
	// HealScope, when not nil, holds the only manifest objects that the
	// immutable heal can recreate (also when it is empty): the bootstrap
	// sets it to the objects whose new copy passed a server dry run before
	// the delete of a Helm hook. The heal leaves each other object with the
	// kind and the name of the error alone. When the scope holds no object
	// with that kind and name, one fixed line (UncheckedImmutableText) says
	// so. nil: the heal recreates each manifest object
	// with the kind and the name of the error, in any namespace (lo deploy,
	// the lifecycle hooks, and an entry of the bootstrap that deletes no
	// Helm hook). bash: the --heal-only argument of kapply::apply.
	HealScope HealScope
	// NonInteractive is LOK8S_NONINTERACTIVE/CI: never prompt, never draw.
	NonInteractive bool

	// Interactive overrides the tty detection (bash: kapply::_interactive —
	// tests stub it, since the harness has no /dev/tty to type into).
	Interactive func() bool
	// Ask asks one [y/N] question on the terminal (bash: kapply::_ask).
	Ask func(prompt string) bool

	// NsWait bounds the post-finalize disappearance poll (KAPPLY_NS_WAIT,
	// default 20 iterations).
	NsWait int
	// PollInterval is the poll sleep (KAPPLY_POLL_INTERVAL, default 1s).
	PollInterval time.Duration
	// Sleep is the sleep seam (tests install clock.NoSleep). nil =
	// clock.Sleep, which ends with the context.
	Sleep clock.SleepFunc
}

// NewApplier builds an Applier over the runner, reading the decision env
// exactly like the bash implementation (LOK8S_FORCE_RECREATE,
// LOK8S_NONINTERACTIVE, CI, KAPPLY_NS_WAIT, KAPPLY_POLL_INTERVAL,
// LO_SHOW_SENSITIVE_OUTPUT).
func NewApplier(r execx.Runner, stdout, stderr io.Writer) *Applier {
	return &Applier{
		Runner:         r,
		Stdout:         stdout,
		Stderr:         stderr,
		ForceRecreate:  os.Getenv("LOK8S_FORCE_RECREATE") != "",
		NonInteractive: os.Getenv("LOK8S_NONINTERACTIVE") != "" || os.Getenv("CI") != "",
		NsWait:         envInt("KAPPLY_NS_WAIT", 20),
		PollInterval:   envInterval(),
		ShowSensitive:  ShowSensitive(),
	}
}

func envInt(name string, def int) int {
	v := os.Getenv(name)
	if v == "" {
		return def
	}
	n, err := strconv.Atoi(v)
	if err != nil || n < 0 {
		return def
	}
	return n
}

func envInterval() time.Duration {
	v := os.Getenv("KAPPLY_POLL_INTERVAL")
	if v == "" {
		return time.Second
	}
	f, err := strconv.ParseFloat(v, 64)
	if err != nil || f < 0 {
		return time.Second
	}
	return time.Duration(f * float64(time.Second))
}

func (a *Applier) sleep(ctx context.Context, d time.Duration) error {
	if a.Sleep != nil {
		return a.Sleep(ctx, d)
	}
	return clock.Sleep(ctx, d)
}

func (a *Applier) pollInterval() time.Duration {
	if a.PollInterval > 0 {
		return a.PollInterval
	}
	return time.Second
}

// kubectl runs one kubectl apply with combined stdout+stderr captured
// (bash: `kubectl … 2>&1`), returning the output and the exit code. Its
// only caller is applyPass, so it runs with the kubectl user defaults off
// (execx.KubeRCOff; bash: `KUBERC=off kubectl …`). The Env is set here,
// not guessed from args: the extra flags of the caller (--server <url>)
// come before the subcommand.
func (a *Applier) kubectl(ctx context.Context, stdin string, args ...string) (string, int) {
	var buf strings.Builder
	c := execx.Cmd{Name: "kubectl", Args: args, Env: []string{execx.KubeRCOff}, Stdout: &buf, Stderr: &buf}
	if stdin != "" {
		c.Stdin = strings.NewReader(stdin)
	}
	err := a.Runner.Run(ctx, c)
	return buf.String(), execx.ExitCode(err)
}

// writeEnv is the Env of a kubectlQuiet call that writes (the replace of
// the heal, the replace of the namespace finalize, each finalizer patch of
// the heal and of the preflight): the kubectl user defaults are off (bash:
// `KUBERC=off kubectl …`), also for a patch from the argv. A kuberc default
// such as --dry-run=client would make a write report success and change
// nothing. A read passes nil.
var writeEnv = []string{execx.KubeRCOff}

// kubectlQuiet runs kubectl with all output discarded (bash: &>/dev/null).
// env is the Env of the child: writeEnv for a write, nil for a read (each
// caller says which).
func (a *Applier) kubectlQuiet(ctx context.Context, env []string, stdin string, args ...string) int {
	c := execx.Cmd{Name: "kubectl", Args: args, Env: env, Stdout: io.Discard, Stderr: io.Discard}
	if stdin != "" {
		c.Stdin = strings.NewReader(stdin)
	}
	return execx.ExitCode(a.Runner.Run(ctx, c))
}

// applyPass is one server-side apply (bash: kapply::_apply_pass). kubectl
// writes its stdout and stderr into one private buffer, which lo never
// prints: the output can quote a value of the manifest. The pass returns
// (the kubectl output, kubectl's exit) for the classification of the
// caller (conflict, race), copies the output to Private, and prints fixed
// lines: a [debug] line with the exit code and the count, the summary
// "✓ <label> · N resources" (not with Private), and on a failure the line
// of ApplyFailedText. Used for BOTH the initial apply and the post-heal
// re-apply, so the re-apply prints the same lines. Under ShowSensitive the
// pass prints the kubectl output as before: off a terminal the whole text,
// on a terminal the summary and the error lines of a failed pass.
func (a *Applier) applyPass(ctx context.Context, label, manifest string, kubectlFlags []string) (string, int) {
	args := append(append([]string{}, kubectlFlags...),
		"apply", "--server-side", "--force-conflicts", "-f", "-")
	out, rc := a.kubectl(ctx, manifest, args...)
	if a.Private != nil && out != "" {
		_, _ = io.WriteString(a.Private, strings.TrimRight(out, "\n")+"\n")
	}

	okCount := 0
	var rest []string
	for _, l := range splitLines(out) {
		if OKRe.MatchString(l) {
			okCount++
		} else if l != "" {
			rest = append(rest, l)
		}
	}
	ui.DebugTo(a.Stderr, "kapply: kubectl apply for %s exited %d (%d resources)", label, rc, okCount)
	tty := ttyUI()

	if a.ShowSensitive {
		ui.WarnTo(a.Stderr, "kapply: %s", ShowSensitiveText("the kubectl output for "+label))
		if !tty {
			// bash: out=$(kubectl … 2>&1); printf '%s\n' "${out}" — the
			// command substitution strips trailing newlines, so exactly ONE
			// follows.
			fmt.Fprintf(a.Stdout, "%s\n", strings.TrimRight(out, "\n"))
			return out, rc
		}
		// tty: the FINAL collapsed state (documented simplification — no
		// in-flight spinner; the summary/aggregated errors match bash's end
		// state).
		a.summary(label, okCount, tty)
		if rc != 0 {
			for _, l := range Aggregate(rest) {
				fmt.Fprintln(a.Stderr, l)
			}
		}
		return out, rc
	}

	a.summary(label, okCount, tty)
	if rc != 0 {
		ui.ErrorTo(a.Stderr, "%s", ApplyFailedText(label, rc))
	}
	return out, rc
}

// summary prints "✓ <label> · N resources" for a pass that reported N
// objects (green on a terminal, plain off it; bash: the last line of
// kapply::_progress, and the plain line of kapply::_apply_pass). Nothing
// with Private set (the bootstrap scheduler prints the block of the entry)
// or for N 0.
func (a *Applier) summary(label string, n int, tty bool) {
	if a.Private != nil || n == 0 {
		return
	}
	noun := "resources"
	if n == 1 {
		noun = "resource"
	}
	if tty {
		fmt.Fprintf(a.Stdout, "\033[32m✓\033[0m %s · %d %s\n", label, n, noun)
		return
	}
	fmt.Fprintf(a.Stdout, "✓ %s · %d %s\n", label, n, noun)
}

// Apply reads a manifest and applies it server-side with the bounded heal
// (bash: kapply::apply). label names the progress block; kubectlFlags (e.g.
// --kubeconfig <path>) thread through every kubectl call. Returns the raw
// kubectl output of the LAST pass (bash: KAPPLY_LAST_OUTPUT) and its exit
// status.
func (a *Applier) Apply(ctx context.Context, label, manifest string, kubectlFlags ...string) (string, int) {
	if label == "" {
		label = "resources"
	}
	out, rc := a.applyPass(ctx, label, manifest, kubectlFlags)
	if rc == 0 {
		return out, 0
	}

	immutable := ImmutableRe.MatchString(out)
	terminating := TerminatingRe.MatchString(out)
	if !immutable && !terminating {
		return out, rc
	}

	if !a.confirmHeal() {
		return out, rc
	}

	ui.WarnTo(a.Stderr, "healing blocked objects, then re-applying once")
	if immutable {
		a.healImmutable(ctx, manifest, out, kubectlFlags)
	}
	if terminating {
		a.healTerminating(ctx, manifest, out, kubectlFlags)
	}

	// Re-apply through the SAME display pass — collapses like the first apply.
	return a.applyPass(ctx, label, manifest, kubectlFlags)
}

// interactive reports whether a REAL interactive terminal is available for
// the prompt (bash: kapply::_interactive). Its stdin must be a usable tty —
// with no controlling terminal, opening /dev/tty fails in background jobs /
// CI; treat that as non-interactive.
func (a *Applier) interactive() bool {
	if a.Interactive != nil {
		return a.Interactive()
	}
	if a.NonInteractive {
		return false
	}
	if !writerIsTTY(os.Stdout) || !fileIsTTY(os.Stdin) {
		return false
	}
	f, err := os.OpenFile("/dev/tty", os.O_RDWR, 0)
	if err != nil {
		return false
	}
	_ = f.Close()
	return true
}

func fileIsTTY(f *os.File) bool {
	fi, err := f.Stat()
	if err != nil {
		return false
	}
	return fi.Mode()&os.ModeCharDevice != 0
}

// ask prints the (pre-formatted) question on /dev/tty and reads the answer
// from it (bash: kapply::_ask). Returns true on y/Y.
func (a *Applier) ask(prompt string) bool {
	if a.Ask != nil {
		return a.Ask(prompt)
	}
	tty, err := os.OpenFile("/dev/tty", os.O_RDWR, 0)
	if err != nil {
		return false
	}
	defer func() { _ = tty.Close() }()
	fmt.Fprint(tty, prompt)
	buf := make([]byte, 64)
	n, err := tty.Read(buf)
	if err != nil || n == 0 {
		return false
	}
	ans := strings.TrimSpace(string(buf[:n]))
	return strings.HasPrefix(ans, "y") || strings.HasPrefix(ans, "Y")
}

// confirmHeal decides whether to heal: explicit flag → yes; interactive →
// prompt; else no (bash: kapply::_confirm_heal).
func (a *Applier) confirmHeal() bool {
	if a.ForceRecreate {
		return true
	}
	if !a.interactive() {
		ui.ErrorTo(a.Stderr, "apply blocked by an unrecoverable state (immutable field / stuck Terminating).")
		ui.ErrorTo(a.Stderr, "  re-run with --force-recreate to recreate the affected objects (restarts their pods),")
		ui.ErrorTo(a.Stderr, "  or resolve the conflict by hand. Not retrying — that would loop.")
		return false
	}
	return a.ask("\033[33m?\033[0m kapply: recreate the blocked object(s) above to recover? this deletes + recreates them (restarts their pods); a one-time fix. [y/N] ")
}

// confirmSecretRecreate is the SECOND, pointed confirm just for recreating a
// SEALED Secret (bash: kapply::_confirm_secret_recreate). Recreating it is a
// RE-KEY: exactly the event the seal exists to make deliberate.
// ForceRecreate still proceeds (it IS the documented rotation path) but logs
// a pointed warning per Secret instead of recreating silently.
func (a *Applier) confirmSecretRecreate(name string) bool {
	if a.ForceRecreate {
		ui.WarnTo(a.Stderr, "  RE-KEYING sealed Secret/%s (--force-recreate): pods keep the old value until restarted; state encrypted under it may be orphaned", name)
		return true
	}
	if !a.interactive() {
		return false
	}
	return a.ask(fmt.Sprintf("\033[31m!\033[0m kapply: Secret/%s is SEALED (immutable). Recreating it RE-KEYS the credential — pods keep the old value until restarted, and state encrypted under it may be orphaned. Really re-key? [y/N] ", name))
}

// confirmNsFinalize is the SECOND, pointed confirm just for force-finalizing
// a namespace — the most destructive heal (bash:
// kapply::_confirm_ns_finalize). ForceRecreate skips it (the override must
// stay usable non-interactively); no flag + no tty → refuse (don't nuke a
// namespace unattended).
func (a *Applier) confirmNsFinalize(name string) bool {
	if a.ForceRecreate {
		return true
	}
	if !a.interactive() {
		return false
	}
	return a.ask(fmt.Sprintf("\033[31m!\033[0m kapply: namespace/%s is stuck Terminating. Force-remove its finalizers via the API? this COMPLETES its deletion — every object still in it is destroyed, irreversibly. [y/N] ", name))
}

// manifestDoc is one parsed document of the applied manifest.
type manifestDoc struct {
	node      *yaml.Node
	kind      string
	name      string
	namespace string
	key       HealKey
	keyOK     bool // healKey: lo can use key
}

func parseManifestDocs(manifest string) []manifestDoc {
	var docs []manifestDoc
	dec := yaml.NewDecoder(strings.NewReader(manifest))
	for {
		var n yaml.Node
		if err := dec.Decode(&n); err != nil {
			break
		}
		d := manifestDoc{node: &n}
		d.kind = yqsem.Scalar(yqsem.Lookup(&n, "kind"))
		d.name = yqsem.Scalar(yqsem.Lookup(&n, "metadata", "name"))
		d.namespace = yqsem.Scalar(yqsem.Lookup(&n, "metadata", "namespace"))
		d.key, d.keyOK = healKey(&n)
		docs = append(docs, d)
	}
	return docs
}

// HealKey is the identity of a manifest object for HealScope: its
// apiVersion, kind, metadata.namespace and metadata.name (healKey). bash:
// the yq expression _KAPPLY_HEAL_KEY_YQ.
type HealKey struct{ APIVersion, Kind, Namespace, Name string }

// HealScope is a set of HealKey (Applier.HealScope).
type HealScope map[HealKey]bool

// NewHealScope is the HealScope of the objects of the manifests (each
// document of each). A document without a key that lo can use (healKey)
// is not in it. It is not nil, also with no object.
func NewHealScope(manifests ...string) HealScope {
	s := HealScope{}
	for _, m := range manifests {
		for _, d := range parseManifestDocs(m) {
			if d.keyOK {
				s[d.key] = true
			}
		}
	}
	return s
}

// NonScalarKey reports whether a document of manifest has a key that is
// not a scalar (plainKeys), or whether manifest does not parse. bash:
// kapply::non_scalar_key.
func NonScalarKey(manifest string) bool {
	dec := yaml.NewDecoder(strings.NewReader(manifest))
	for {
		var n yaml.Node
		if err := dec.Decode(&n); err != nil {
			return !errors.Is(err, io.EOF)
		}
		if !plainKeys(&n) {
			return true
		}
	}
}

// plainKeys reports whether each key of each map in n is a scalar: not an
// alias, a map or a list. It does not follow an alias: the node of an
// anchor is in n once, where the anchor is. yqsem.LookupMerged (and a path
// read of yq) matches an alias key by the name of its anchor, and kubectl
// reads it by its value, so lo cannot know which object such a document
// is. bash: _KAPPLY_NON_SCALAR_KEY_YQ.
func plainKeys(n *yaml.Node) bool {
	if n == nil {
		return true
	}
	if n.Kind == yaml.MappingNode {
		for i := 0; i+1 < len(n.Content); i += 2 {
			if n.Content[i].Kind != yaml.ScalarNode {
				return false
			}
		}
	}
	// An alias node has no Content: the walk does not follow it.
	for _, c := range n.Content {
		if !plainKeys(c) {
			return false
		}
	}
	return true
}

// healKey returns the HealKey of the document n. It reads aliases and
// merge keys (<<) the way yq reads a path with
// --yaml-fix-merge-anchor-to-spec (yqsem.LookupMerged). A part that is
// missing or null is "". It returns false (lo cannot use the key) when the
// document has a key that is not a scalar (plainKeys), when the document
// or its metadata is not a map, when a merge key of the metadata or on a
// path is not valid, or when a part is not a string: two objects then
// cannot share one key because lo read a part as "".
func healKey(n *yaml.Node) (HealKey, bool) {
	if !plainKeys(n) {
		return HealKey{}, false
	}
	root := yqsem.Deref(n)
	if root == nil || root.Kind != yaml.MappingNode {
		return HealKey{}, false
	}
	meta, err := yqsem.LookupMerged(root, "metadata")
	if err != nil || meta == nil || meta.Kind != yaml.MappingNode || yqsem.CheckMerges(meta) != nil {
		return HealKey{}, false
	}
	var parts [4]string
	for i, path := range [4][]string{{"apiVersion"}, {"kind"}, {"metadata", "namespace"}, {"metadata", "name"}} {
		v, err := yqsem.LookupMerged(root, path...)
		if err != nil {
			return HealKey{}, false
		}
		// LookupMerged gives the node of an alias, not the alias.
		switch {
		case v == nil || v.Kind == yaml.ScalarNode && v.ShortTag() == "!!null":
		case v.Kind == yaml.ScalarNode && v.ShortTag() == "!!str":
			parts[i] = v.Value
		default:
			return HealKey{}, false
		}
	}
	return HealKey{APIVersion: parts[0], Kind: parts[1], Namespace: parts[2], Name: parts[3]}, true
}

func marshalDoc(d manifestDoc) string {
	var buf strings.Builder
	enc := yaml.NewEncoder(&buf)
	enc.SetIndent(2)
	if err := enc.Encode(d.node); err != nil {
		return ""
	}
	_ = enc.Close()
	return buf.String()
}

// UnmatchedImmutableText is the fixed line for an immutable-field error
// that names no object of the manifest: the name comes from the error
// text only (an admission webhook can write it), so lo prints no part of
// it and heals nothing for it (bash: kapply::_heal_immutable).
const UnmatchedImmutableText = "kapply: an immutable-field error named no object of this manifest"

// UncheckedImmutableText is the fixed line for an immutable-field error
// whose kind and name match no object of Applier.HealScope: no server dry
// run checked a new copy of such an object, so lo does not recreate it
// (bash: kapply::_heal_immutable).
const UncheckedImmutableText = "kapply: an immutable-field error named an object whose new copy no server dry run checked, so lo does not recreate it"

// immutableObject is a kind and a name that an immutable-field error of
// kubectl names.
type immutableObject struct{ kind, name string }

// immutableObjects returns the kind and the name of each object that the
// immutable-field errors in out name, once each, sorted (bash: `sort -u`).
// The error text gives no namespace.
func immutableObjects(out string) []immutableObject {
	seen := map[immutableObject]bool{}
	var objs []immutableObject
	for _, m := range immutableObjRe.FindAllString(out, -1) {
		// `<Kind>[.<group>] "<name>" is invalid` → kind, name.
		head, rest, _ := strings.Cut(m, ` "`)
		name := strings.TrimSuffix(rest, `" is invalid`)
		kind, _, _ := strings.Cut(head, ".")
		if kind == "" || name == "" {
			continue
		}
		o := immutableObject{kind, name}
		if !seen[o] {
			seen[o] = true
			objs = append(objs, o)
		}
	}
	sort.Slice(objs, func(i, j int) bool {
		if objs[i].kind != objs[j].kind {
			return objs[i].kind < objs[j].kind
		}
		return objs[i].name < objs[j].name
	})
	return objs
}

// Heals reports whether an immutable-field error of the kubectl output
// out names an object with the kind kind and the name name, as the heal
// reads it (HealObjectExpr): only then can the heal recreate that object
// (with a HealScope, only when the scope holds it too). bash:
// kapply::heals.
func Heals(out, kind, name string) bool {
	return slices.Contains(immutableObjects(out), immutableObject{kind, name})
}

// manifestObjects returns the documents of the manifest with the kind and
// the name of o, in any namespace.
func manifestObjects(docs []manifestDoc, o immutableObject) []manifestDoc {
	var sel []manifestDoc
	for _, d := range docs {
		if d.kind == o.kind && d.name == o.name {
			sel = append(sel, d)
		}
	}
	return sel
}

// healImmutable recreates the objects kubectl reported as having an
// immutable-field conflict — `replace --force` = delete + create, which
// bypasses immutability (bash: kapply::_heal_immutable). The kind and the
// name come from the error text, which a webhook can write: the heal acts
// only on the manifest objects with that kind and name. A name that
// matches none is not healed and not printed; one fixed line
// (UnmatchedImmutableText) says so. With a HealScope, the heal acts only
// on the objects of the scope; when the scope holds no object with the
// kind and the name of an error, one fixed line (UncheckedImmutableText)
// says so.
func (a *Applier) healImmutable(ctx context.Context, manifest, out string, kubectlFlags []string) {
	docs := parseManifestDocs(manifest)
	unmatched, unchecked := false, false
	for _, o := range immutableObjects(out) {
		sel := manifestObjects(docs, o)
		if len(sel) == 0 {
			unmatched = true
			continue
		}
		if a.HealScope != nil {
			sel = slices.DeleteFunc(sel, func(d manifestDoc) bool { return !d.keyOK || !a.HealScope[d.key] })
			if len(sel) == 0 {
				unchecked = true
				continue
			}
		}
		a.recreate(ctx, sel, kubectlFlags)
	}
	if unmatched {
		ui.WarnTo(a.Stderr, "%s", UnmatchedImmutableText)
	}
	if unchecked {
		ui.WarnTo(a.Stderr, "%s", UncheckedImmutableText)
	}
}

// recreate replaces the manifest objects sel (one kind and name) with
// `replace --force`. Each printed line names the object from the manifest
// values, escaped (EscapeText). The stdin has the separators of yq, as the
// bash twin sends the yq selection: a "---" line only between two
// documents, none before the first.
func (a *Applier) recreate(ctx context.Context, sel []manifestDoc, kubectlFlags []string) {
	kind, name := EscapeText(sel[0].kind), EscapeText(sel[0].name)
	// The crown-jewel confirm applies only to Secrets the manifest actually
	// SEALS (immutable: true) — a plain Secret can hit "field is immutable"
	// too (e.g. a type: change) and gets the generic heal.
	if sel[0].kind == "Secret" && sealedSecret(sel) && !a.confirmSecretRecreate(name) {
		ui.WarnTo(a.Stderr, "  keeping sealed Secret/%s (re-key declined)", name)
		return
	}
	ui.WarnTo(a.Stderr, "  recreating immutable %s/%s", kind, name)
	var b strings.Builder
	for i, d := range sel {
		if i > 0 {
			b.WriteString("---\n")
		}
		b.WriteString(marshalDoc(d))
	}
	args := append(append([]string{}, kubectlFlags...), "replace", "--force", "-f", "-")
	if rc := a.kubectlQuiet(ctx, writeEnv, b.String(), args...); rc != 0 {
		ui.WarnTo(a.Stderr, "  could not recreate %s/%s", kind, name)
	}
}

// sealedSecret reports whether a document of sel sets immutable: true.
func sealedSecret(sel []manifestDoc) bool {
	for _, d := range sel {
		if yqsem.Scalar(yqsem.Lookup(d.node, "immutable")) == "true" {
			return true
		}
	}
	return false
}

// finalizeNamespace force-completes a stuck-Terminating namespace by
// dropping its spec.finalizers via the /finalize subresource (bash:
// kapply::_finalize_namespace). No-op unless the namespace really is
// terminating. Then waits (bounded) for it to actually disappear.
func (a *Applier) finalizeNamespace(ctx context.Context, name string, kubectlFlags []string) {
	args := append(append([]string{}, kubectlFlags...),
		"get", "ns", name, "-o", "jsonpath={.metadata.deletionTimestamp}")
	var buf strings.Builder
	if err := a.Runner.Run(ctx, execx.Cmd{Name: "kubectl", Args: args, Stdout: &buf, Stderr: io.Discard}); err != nil {
		return
	}
	if strings.TrimSpace(buf.String()) == "" {
		return
	}
	if !a.confirmNsFinalize(name) {
		ui.WarnTo(a.Stderr, "  skipped namespace/%s — force-finalize declined (re-apply will retry)", name)
		return
	}
	ui.WarnTo(a.Stderr, "  force-finalizing stuck-terminating namespace/%s", name)
	getArgs := append(append([]string{}, kubectlFlags...), "get", "ns", name, "-o", "json")
	var nsJSON strings.Builder
	if err := a.Runner.Run(ctx, execx.Cmd{Name: "kubectl", Args: getArgs, Stdout: &nsJSON, Stderr: io.Discard}); err != nil {
		ui.WarnTo(a.Stderr, "  could not finalize namespace/%s", name)
		return
	}
	payload := deleteSpecFinalizers(nsJSON.String())
	repArgs := append(append([]string{}, kubectlFlags...),
		"replace", "--raw", "/api/v1/namespaces/"+name+"/finalize", "-f", "-")
	if rc := a.kubectlQuiet(ctx, writeEnv, payload, repArgs...); rc != 0 {
		ui.WarnTo(a.Stderr, "  could not finalize namespace/%s", name)
		return
	}
	waitN := a.NsWait
	for range waitN {
		probe := append(append([]string{}, kubectlFlags...), "get", "ns", name)
		if rc := a.kubectlQuiet(ctx, nil, "", probe...); rc != 0 {
			return
		}
		if a.sleep(ctx, a.pollInterval()) != nil {
			return
		}
	}
}

// deleteSpecFinalizers is jq's `del(.spec.finalizers)` over the namespace
// JSON. YAML is a JSON superset, so the yaml decoder handles it; the result
// is re-emitted as YAML (kubectl accepts either on -f -).
func deleteSpecFinalizers(nsJSON string) string {
	var n yaml.Node
	if err := yaml.Unmarshal([]byte(nsJSON), &n); err != nil {
		return nsJSON
	}
	root := yqsem.Deref(&n)
	if spec := yqsem.MapGet(root, "spec"); spec != nil && spec.Kind == yaml.MappingNode {
		for i := 0; i+1 < len(spec.Content); i += 2 {
			if spec.Content[i].Value == "finalizers" {
				spec.Content = append(spec.Content[:i], spec.Content[i+2:]...)
				break
			}
		}
	}
	out, err := yaml.Marshal(root)
	if err != nil {
		return nsJSON
	}
	return string(out)
}

// healTerminating heals objects stuck Terminating so the delete completes
// and the re-apply can recreate them (bash: kapply::_heal_terminating). The
// apiserver reports the block two ways:
//
//	(a) a 403 on writes INTO a terminating namespace — force-finalize it.
//	(b) a manifest object that is itself mid-delete (deletionTimestamp set,
//	    finalizer not clearing). Namespaces finalize via /finalize;
//	    everything else via metadata.finalizers.
//
// CRDs stuck mid-delete are deliberately NOT force-removed here — that would
// cascade-delete every CR of that kind cluster-wide; the CRD-settle retry in
// the caller handles that race instead.
func (a *Applier) healTerminating(ctx context.Context, manifest, out string, kubectlFlags []string) {
	// (a) namespaces named in "because it is being terminated" 403s
	for _, ns := range TerminatingNamespaces(out) {
		a.finalizeNamespace(ctx, ns, kubectlFlags)
	}

	// (b) manifest objects carrying their own stuck deletionTimestamp
	for _, d := range parseManifestDocs(manifest) {
		if d.kind == "" || d.name == "" {
			continue
		}
		lk := strings.ToLower(d.kind)
		if lk == "namespace" || lk == "ns" {
			a.finalizeNamespace(ctx, d.name, kubectlFlags)
			continue
		}
		args := append(append([]string{}, kubectlFlags...), "get", d.kind, d.name)
		if d.namespace != "" {
			args = append(args, "-n", d.namespace)
		}
		args = append(args, "-o", "jsonpath={.metadata.deletionTimestamp}")
		var buf strings.Builder
		if err := a.Runner.Run(ctx, execx.Cmd{Name: "kubectl", Args: args, Stdout: &buf, Stderr: io.Discard}); err != nil {
			continue
		}
		if strings.TrimSpace(buf.String()) == "" {
			continue
		}
		ui.WarnTo(a.Stderr, "  clearing finalizers on stuck-terminating %s/%s", d.kind, d.name)
		patch := append(append([]string{}, kubectlFlags...), "patch", d.kind, d.name)
		if d.namespace != "" {
			patch = append(patch, "-n", d.namespace)
		}
		patch = append(patch, "--type", "merge", "-p", `{"metadata":{"finalizers":null}}`)
		if rc := a.kubectlQuiet(ctx, writeEnv, "", patch...); rc != 0 {
			ui.WarnTo(a.Stderr, "  could not clear finalizers on %s/%s", d.kind, d.name)
		}
	}
}
