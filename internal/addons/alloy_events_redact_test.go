package addons

// alloy_events_redact_test.go: the gate for the stages of loki.process
// "events" of the alloy-events addon, which change an Event message before
// the line goes to Loki. An Event message can hold a value, not only a
// name: the kubelet puts the output of a failed probe into the message, and
// the message of a container that does not start can quote its command
// line.
//
// Two layers. The first is an allow-list: only an Event of an alert family
// (the reasons, types and kinds of the counters) and a probe Event keep
// their message. The message of each other Event becomes allowMark. The
// second layer runs on a kept message: a message with a credential key
// word, a character that is not ASCII, an escape, an encoding or a long
// token loses all of its text. Then a JSON Web Token, the user info of a
// URL, a long value after a key word, an authority that is not host:port
// and the path after a port become "<redacted>".
//
// The test reads the stages from values.yaml (no second copy of an
// expression or a selector) and runs them in their order, as loki.process
// of Alloy does: stage.replace, stage.regex, stage.logfmt, stage.labels,
// stage.static_labels, stage.label_drop, stage.label_keep, and stage.match
// with the stages in it. It refuses each other kind of stage: a stage that
// the test does not run can change what Loki gets. It also refuses each
// attribute of a stage that it does not read (alloyStageAttributes: a
// source makes a stage read an extracted value, not the line). It finds the
// attributes with the comments and the strings masked, and reads each from
// its own text, so the text of a comment does not count. An expression is
// a Go regexp. A selector is a LogQL stream selector: a label that is not
// there has the value "", and a regexp matches the whole value.
// stage.logfmt decodes the line as the decoder of Alloy does
// (logfmtFields). A case is a line in the logfmt form of
// loki.source.kubernetes_events: the fields before msg have no quotes and
// no escapes (Alloy writes them with %s), and the message is quoted (Go's
// %q): a quote, a backslash, a tab, a newline and a character that does not
// print are escapes in it.
//
// TestAlloyEventsStageOrder pins the list of the stages of each
// loki.process block: a new, removed or moved stage fails it.
// TestAlloyEventsStageAttributes adds a source and comments to a stage.

import (
	"fmt"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"testing"
	"unicode/utf16"
	"unicode/utf8"

	"github.com/kernpilot/lok8s/internal/testutil"
)

// alloyStage is one stage of a loki.process block, as the test runs it.
type alloyStage struct {
	// kind is the name after "stage.": replace, regex, logfmt, labels,
	// static_labels, match, label_drop or label_keep.
	kind string
	// text is the text of the block.
	text string
	// expr is the expression of a stage.replace or a stage.regex.
	expr *regexp.Regexp
	// repl is the replace text of a stage.replace.
	repl string
	// pairs are the mapping of a stage.logfmt, or the values of a
	// stage.labels or a stage.static_labels, in their order.
	pairs [][2]string
	// names are the labels of a stage.label_drop or a stage.label_keep.
	names []string
	// matchers and stages are the selector of a stage.match and the stages
	// in it.
	matchers []labelMatcher
	stages   []alloyStage
}

// labelMatcher is one matcher of a LogQL stream selector.
type labelMatcher struct {
	name, op, value string
	// re is the value of a matcher =~ or !~, anchored at its two ends.
	re *regexp.Regexp
}

var (
	// Each of these reads one attribute from its own text (alloyBody), from
	// its name to its end: an expression in a raw string (backticks), a
	// replace text with no escape, a selector in quotes, a list of strings
	// (the labels of a stage.label_drop or a stage.label_keep), and an
	// object of pairs of strings (the mapping of a stage.logfmt, the values
	// of a stage.labels or a stage.static_labels).
	attrExpression = regexp.MustCompile(`\Aexpression\s*=\s*` + "`([^`]*)`" + `\s*\z`)
	attrReplace    = regexp.MustCompile(`\Areplace\s*=\s*"([^"\\]*)"\s*\z`)
	attrSelector   = regexp.MustCompile(`\Aselector\s*=\s*("(?:[^"\\]|\\.)*")\s*\z`)
	attrList       = regexp.MustCompile(`\Avalues\s*=\s*\[((?:\s*"[^"\\]*"\s*,?)*)\s*\]\s*\z`)
	attrObject     = regexp.MustCompile(`\A(?:mapping|values)\s*=\s*\{((?:\s*"[^"\\]*"\s*=\s*"[^"\\]*"\s*,?)*)\s*\}\s*\z`)
	// alloyPair reads a pair "key" = "value" of an object of the config.
	alloyPair = regexp.MustCompile(`"([^"]*)"\s*=\s*"([^"]*)"`)
	// selectorMatcher reads the first matcher of a selector, and the comma
	// after it.
	selectorMatcher = regexp.MustCompile(`^\s*([A-Za-z_][A-Za-z0-9_]*)\s*(=~|!~|!=|=)\s*("(?:[^"\\]|\\.)*")\s*(?:,|$)`)
	// labelName reads each name of a list of labels.
	labelName = regexp.MustCompile(`"([^"]*)"`)
	// alloyAttrHead reads the name of an attribute and its "=" at the
	// start of masked text. The "=" of "==" does not count.
	alloyAttrHead = regexp.MustCompile(`\A([A-Za-z_][A-Za-z0-9_]*)\s*=(?:[^=]|\z)`)
	// alloyBlockHead reads the head of a block at the start of masked
	// text: a name of words with dots, a label in quotes or none, and the
	// opening brace.
	alloyBlockHead = regexp.MustCompile(`\A([A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*)\s*(?:"[^"\n]*"\s*)?\{`)
)

// alloyStageAttributes are the attributes that the run of the stages
// reads, for each kind of stage that it runs. Alloy knows more attributes
// (source, action, drop_counter_reason, pipeline_name). A stage with an
// attribute that is not on this list fails the run, because the run cannot
// tell what Alloy does with it: a source makes a stage read an extracted
// value, not the line.
var alloyStageAttributes = map[string][]string{
	"replace":       {"expression", "replace"},
	"regex":         {"expression"},
	"logfmt":        {"mapping"},
	"labels":        {"values"},
	"static_labels": {"values"},
	"match":         {"selector"},
	"label_drop":    {"values"},
	"label_keep":    {"values"},
}

// alloyOnlyBlock returns the block of the Alloy config text that starts
// with head. It fails when the head is not once outside comments and
// strings (alloyHeadStarts: Alloy runs each block it finds, and skips a
// copy in a comment or a string), or when the block has no closing brace.
func alloyOnlyBlock(text, head string) (string, error) {
	if n := len(alloyHeadStarts(text, head)); n != 1 {
		return "", fmt.Errorf("the Alloy config has the block %q %d times outside comments and strings, want 1", head, n)
	}
	block := alloyBlock(text, head)
	if block == "" {
		return "", fmt.Errorf("the block %q of the Alloy config has no closing brace", head)
	}
	return block, nil
}

// alloyStages returns the stages of the block of the Alloy config text that
// starts with head, in their order.
func alloyStages(t *testing.T, text, head string) []alloyStage {
	t.Helper()
	block, err := alloyOnlyBlock(text, head)
	if err != nil {
		t.Fatal(err)
	}
	heads, problems := alloyHeads(block)
	if len(problems) != 0 || len(heads) == 0 {
		t.Fatalf("cannot read the blocks of %q: %v", head, problems)
	}
	return stagesIn(t, block, heads, 0)
}

// stagesIn returns the stages in the block heads[p] of text, in their
// order.
func stagesIn(t *testing.T, text string, heads []alloyHead, p int) []alloyStage {
	t.Helper()
	var out []alloyStage
	for i := p + 1; i < len(heads) && heads[i].start < heads[p].end; i++ {
		h := heads[i]
		if h.depth != heads[p].depth+1 {
			continue
		}
		kind, ok := strings.CutPrefix(h.kind, "stage.")
		if !ok {
			t.Fatalf("a block %s among the stages of a loki.process: the test runs stages only", h.kind)
		}
		s := alloyStage{kind: kind, text: text[h.start : h.end+1]}
		attrs, problems := alloyStageAttrs(kind, s.text)
		if len(problems) != 0 {
			t.Fatalf("the test cannot run this stage.%s:\n%s\n%s", kind, strings.Join(problems, "\n"), s.text)
		}
		switch kind {
		case "replace", "regex":
			e := attrExpression.FindStringSubmatch(attrs["expression"])
			if e == nil {
				t.Fatalf("a stage.%s with no raw-string expression:\n%s", kind, s.text)
			}
			re, err := regexp.Compile(e[1])
			if err != nil {
				t.Fatalf("the expression %q does not compile: %v", e[1], err)
			}
			s.expr = re
			if kind == "replace" {
				r := attrReplace.FindStringSubmatch(attrs["replace"])
				if r == nil {
					t.Fatalf("a stage.replace with no replace text:\n%s", s.text)
				}
				s.repl = r[1]
			}
		case "logfmt", "labels", "static_labels":
			name := "values"
			if kind == "logfmt" {
				name = "mapping"
			}
			o := attrObject.FindStringSubmatch(attrs[name])
			if o == nil {
				t.Fatalf("a stage.%s with no %s of pairs of strings:\n%s", kind, name, s.text)
			}
			for _, m := range alloyPair.FindAllStringSubmatch(o[1], -1) {
				s.pairs = append(s.pairs, [2]string{m[1], m[2]})
			}
		case "match":
			q := attrSelector.FindStringSubmatch(attrs["selector"])
			if q == nil {
				t.Fatalf("a stage.match with no selector in quotes:\n%s", s.text)
			}
			sel, err := strconv.Unquote(q[1])
			if err != nil {
				t.Fatalf("the selector %s: %v", q[1], err)
			}
			ms, err := parseSelector(sel)
			if err != nil {
				t.Fatal(err)
			}
			s.matchers, s.stages = ms, stagesIn(t, text, heads, i)
		case "label_drop", "label_keep":
			l := attrList.FindStringSubmatch(attrs["values"])
			if l == nil {
				t.Fatalf("a stage.%s with no list of labels:\n%s", kind, s.text)
			}
			for _, m := range labelName.FindAllStringSubmatch(l[1], -1) {
				s.names = append(s.names, m[1])
			}
		}
		out = append(out, s)
	}
	return out
}

// alloyItem is an attribute or a block in the body of an Alloy block. name
// is the name of the attribute, or the kind of the block. text is the text
// of the item with each comment masked (alloyCode), from its name up to
// the next item or the closing brace of the body.
type alloyItem struct {
	name, text string
	block      bool
}

// alloyBody returns the attributes and the blocks in the body of the Alloy
// block (from its head to its closing brace), in their order, and the
// problems of the body. It finds them in the mask of the block
// (alloyMask), so a name, an "=" or a brace in a comment or in a string
// does not count. A problem is text that is not in an item (before the
// first item, or after a block), and a bracket that closes nothing.
func alloyBody(block string) ([]alloyItem, []string) {
	m, code := alloyMask(block), alloyCode(block)
	open, end := strings.IndexByte(m, '{'), strings.LastIndexByte(m, '}')
	if open < 0 || end < open {
		return nil, []string{"the block has no body in braces"}
	}
	var (
		items    []alloyItem
		starts   []int
		problems []string
		depth    int
		// inBlock is true while the body of a block of the body is open.
		inBlock bool
		// free is true at depth 0 out of the value of an attribute: there,
		// only a new item can start.
		free = true
	)
	word := func(c byte) bool {
		return c == '_' || c == '.' || '0' <= c && c <= '9' || 'A' <= c && c <= 'Z' || 'a' <= c && c <= 'z'
	}
	for i := open + 1; i < end; i++ {
		c := m[i]
		if depth == 0 && !word(m[i-1]) {
			if a := alloyAttrHead.FindStringSubmatchIndex(m[i:end]); a != nil {
				items, starts, free = append(items, alloyItem{name: m[i : i+a[3]]}), append(starts, i), false
				i += a[3] - 1
				continue
			}
			if b := alloyBlockHead.FindStringSubmatchIndex(m[i:end]); b != nil {
				items, starts = append(items, alloyItem{name: m[i : i+b[3]], block: true}), append(starts, i)
				depth, inBlock, free = 1, true, false
				i += b[1] - 1
				continue
			}
		}
		switch c {
		case '{', '[', '(':
			depth++
		case '}', ']', ')':
			if depth == 0 {
				problems = append(problems, fmt.Sprintf("a %q at offset %d closes nothing", c, i))
				continue
			}
			depth--
			if depth == 0 && inBlock {
				inBlock, free = false, true
				continue
			}
		}
		if free && c > ' ' {
			problems = append(problems, fmt.Sprintf("text that is not an attribute or a block at offset %d: %q", i, strings.TrimSpace(m[i:min(i+20, end)])))
			free = false
		}
	}
	for k := range items {
		next := end
		if k+1 < len(starts) {
			next = starts[k+1]
		}
		items[k].text = code[starts[k]:next]
	}
	return items, problems
}

// alloyStageAttrs returns the text of each attribute of the stage block of
// the kind (the name after "stage."), and the problems of the stage: a kind
// that the run does not run, an attribute that the run does not read, an
// attribute twice, a block in a stage that is not a stage.match, and the
// problems of alloyBody.
func alloyStageAttrs(kind, block string) (map[string]string, []string) {
	allowed, ok := alloyStageAttributes[kind]
	if !ok {
		return nil, []string{fmt.Sprintf("stage.%s: the test does not run this kind of stage, so it cannot tell what Loki gets", kind)}
	}
	items, problems := alloyBody(block)
	attrs := map[string]string{}
	for _, it := range items {
		_, twice := attrs[it.name]
		switch {
		case it.block && kind != "match":
			problems = append(problems, fmt.Sprintf("stage.%s holds a block %s", kind, it.name))
		case it.block:
		case !slices.Contains(allowed, it.name):
			problems = append(problems, fmt.Sprintf("stage.%s has the attribute %s: the test does not run it", kind, it.name))
		case twice:
			problems = append(problems, fmt.Sprintf("stage.%s has the attribute %s twice", kind, it.name))
		default:
			attrs[it.name] = it.text
		}
	}
	return attrs, problems
}

// alloyAttrTexts returns the text of each attribute of the block (the
// first one of each name), with no check: the list of the stages reads the
// selector and the mark with it.
func alloyAttrTexts(block string) map[string]string {
	items, _ := alloyBody(block)
	attrs := map[string]string{}
	for _, it := range items {
		if _, seen := attrs[it.name]; !it.block && !seen {
			attrs[it.name] = it.text
		}
	}
	return attrs
}

// parseSelector reads a LogQL stream selector: matchers in braces, with no
// line filter.
func parseSelector(sel string) ([]labelMatcher, error) {
	s := strings.TrimSpace(sel)
	if len(s) < 2 || s[0] != '{' || s[len(s)-1] != '}' {
		return nil, fmt.Errorf("the selector %q is not one stream selector in braces (the test reads no line filter)", sel)
	}
	s = s[1 : len(s)-1]
	var out []labelMatcher
	for strings.TrimSpace(s) != "" {
		m := selectorMatcher.FindStringSubmatch(s)
		if m == nil {
			return nil, fmt.Errorf("the selector %q: cannot read the matcher at %q", sel, s)
		}
		v, err := strconv.Unquote(m[3])
		if err != nil {
			return nil, fmt.Errorf("the selector %q: %w", sel, err)
		}
		lm := labelMatcher{name: m[1], op: m[2], value: v}
		if lm.op == "=~" || lm.op == "!~" {
			if lm.re, err = regexp.Compile("^(?:" + v + ")$"); err != nil {
				return nil, fmt.Errorf("the selector %q: %w", sel, err)
			}
		}
		out = append(out, lm)
		s = s[len(m[0]):]
	}
	if len(out) == 0 {
		return nil, fmt.Errorf("the selector %q has no matcher", sel)
	}
	return out, nil
}

// matches tells if labels has the value of the matcher. A label that is
// not there has the value "".
func (m labelMatcher) matches(labels map[string]string) bool {
	v := labels[m.name]
	switch m.op {
	case "=":
		return v == m.value
	case "!=":
		return v != m.value
	case "=~":
		return m.re.MatchString(v)
	default:
		return !m.re.MatchString(v)
	}
}

// matches tells if labels has each matcher of the selector of the
// stage.match.
func (s alloyStage) matches(labels map[string]string) bool {
	for _, m := range s.matchers {
		if !m.matches(labels) {
			return false
		}
	}
	return true
}

// apply runs the stage.replace on line as Alloy does
// (loki/process/stages/replace.go): from left to right, the text of each
// capture group of each match becomes repl. A group that is not in the
// match, or that starts in text already replaced, stays.
func (s alloyStage) apply(line string) string {
	return s.applyBut(line, 0)
}

// applyBut runs the stage.replace as apply does, but the text of the
// capture group skip (1 for the first group; 0: none) stays: a mutant of
// the stage.
func (s alloyStage) applyBut(line string, skip int) string {
	var b strings.Builder
	prev := 0
	for _, m := range s.expr.FindAllStringSubmatchIndex(line, -1) {
		for i := 2; i+1 < len(m); i += 2 {
			if m[i] < 0 || m[i] < prev || i/2 == skip {
				continue
			}
			b.WriteString(line[prev:m[i]])
			b.WriteString(s.repl)
			prev = m[i+1]
		}
	}
	b.WriteString(line[prev:])
	return b.String()
}

// replaceStages returns each stage.replace of stages, also those in a
// stage.match, in the order of the config.
func replaceStages(stages []alloyStage) []alloyStage {
	var out []alloyStage
	for _, s := range stages {
		switch s.kind {
		case "replace":
			out = append(out, s)
		case "match":
			out = append(out, replaceStages(s.stages)...)
		}
	}
	return out
}

// alloyMutant changes one stage.replace in a run. stage is its number in
// replaceStages (from 0; -1: none). group 0 skips the stage. Another group
// keeps the text of that capture group.
type alloyMutant struct{ stage, group int }

// noMutant changes no stage.
var noMutant = alloyMutant{stage: -1}

// alloyRun is a line in the stages: its text, the values that the stages
// extracted, and the labels of its entry.
type alloyRun struct {
	line              string
	extracted, labels map[string]string
}

// redactEventLine runs the stages on line, with the labels of
// loki.source.kubernetes_events, and returns the line that goes to Loki.
func redactEventLine(stages []alloyStage, mut alloyMutant, line string) string {
	r := &alloyRun{
		line:      line,
		extracted: map[string]string{},
		labels:    map[string]string{"job": "kubernetes-events", "namespace": "default", "instance": "loki.source.kubernetes_events.events"},
	}
	n := 0
	r.run(stages, mut, &n)
	return r.line
}

// run runs stages on r in their order. n is the number of the next
// stage.replace: it also counts the stages of a stage.match that does not
// match.
func (r *alloyRun) run(stages []alloyStage, mut alloyMutant, n *int) {
	for _, s := range stages {
		switch s.kind {
		case "replace":
			switch {
			case *n == mut.stage && mut.group == 0:
			case *n == mut.stage:
				r.line = s.applyBut(r.line, mut.group)
			default:
				r.line = s.apply(r.line)
			}
			*n++
		case "regex":
			if m := s.expr.FindStringSubmatch(r.line); m != nil {
				for i, name := range s.expr.SubexpNames() {
					if name != "" {
						r.extracted[name] = m[i]
					}
				}
			}
		case "logfmt":
			fields := logfmtFields(r.line)
			for _, p := range s.pairs {
				key := p[1]
				if key == "" {
					key = p[0]
				}
				if v, ok := fields[key]; ok {
					r.extracted[p[0]] = v
				}
			}
		case "labels":
			for _, p := range s.pairs {
				from := p[1]
				if from == "" {
					from = p[0]
				}
				if v := r.extracted[from]; v != "" {
					r.labels[p[0]] = v
				}
			}
		case "static_labels":
			for _, p := range s.pairs {
				r.labels[p[0]] = p[1]
			}
		case "label_drop":
			for _, name := range s.names {
				delete(r.labels, name)
			}
		case "label_keep":
			for name := range r.labels {
				if !slices.Contains(s.names, name) {
					delete(r.labels, name)
				}
			}
		case "match":
			if s.matches(r.labels) {
				r.run(s.stages, mut, n)
			} else {
				*n += len(replaceStages(s.stages))
			}
		}
	}
}

// logfmtFields reads the pairs of a line as stage.logfmt of Alloy does. The
// stage decodes the line with github.com/go-logfmt/logfmt (decode.go and
// jsonstring.go), and writes each pair to its values as it reads it:
//   - A record is a line (a "\n" splits two records, and a "\r" at the end
//     of a record goes).
//   - A byte up to 0x20 (a space, a tab, a control character) separates
//     two pairs.
//   - A key ends at "=" or at such a byte. A key with no "=" has the value
//     "".
//   - A value in quotes ends at the first quote with no backslash before it,
//     and loses its quotes and its escapes. A value with no quotes ends at
//     such a byte.
//   - When a key is in the line twice, the last pair wins.
//   - At a syntax error (a quote or an "=" in a key or in a value with no
//     quotes, a value in quotes with no end, or an escape that the decoder
//     does not know), the decoder stops. The pairs before the error stay.
func logfmtFields(line string) map[string]string {
	out := map[string]string{}
	for rec := range strings.SplitSeq(line, "\x0a") {
		if !logfmtRecord(strings.TrimSuffix(rec, "\x0d"), out) {
			break
		}
	}
	return out
}

// logfmtRecord reads the pairs of one record into out. It tells false at a
// syntax error.
func logfmtRecord(rec string, out map[string]string) bool {
	for p := 0; ; {
		for p < len(rec) && rec[p] <= ' ' {
			p++
		}
		if p == len(rec) {
			return true
		}
		start := p
		for p < len(rec) && rec[p] > ' ' && rec[p] != '=' && rec[p] != '"' {
			p++
		}
		key := rec[start:p]
		switch {
		case strings.ContainsRune(key, utf8.RuneError):
			return false
		case p == len(rec) || rec[p] <= ' ':
			out[key] = ""
			continue
		case rec[p] == '"' || p == start:
			return false
		}
		// rec[p] is the "=" after the key.
		p++
		switch {
		case p == len(rec) || rec[p] <= ' ':
			out[key] = ""
		case rec[p] == '"':
			v, n, ok := logfmtQuoted(rec[p:])
			if !ok {
				return false
			}
			out[key] = v
			p += n
		default:
			start = p
			for p < len(rec) && rec[p] > ' ' {
				if rec[p] == '=' || rec[p] == '"' {
					return false
				}
				p++
			}
			out[key] = rec[start:p]
		}
	}
}

// logfmtQuoted reads the value in quotes at the start of s: the value, the
// number of bytes from its first quote to its last, and false at a syntax
// error.
func logfmtQuoted(s string) (string, int, bool) {
	esc, hasEsc := false, false
	for i := 1; i < len(s); i++ {
		switch {
		case esc:
			esc = false
		case s[i] == '\x5c':
			esc, hasEsc = true, true
		case s[i] == '"':
			if !hasEsc {
				return s[1:i], i + 1, true
			}
			v, ok := logfmtUnquote(s[1:i])
			return v, i + 1, ok
		}
	}
	return "", 0, false
}

// logfmtUnquote reads the escapes of the text of a value in quotes as the
// decoder does: a backslash and one of " \ / ' b f n r t, or u and four hex
// digits (two such escapes of a UTF-16 surrogate pair make one character).
// Another escape, a quote or a control character is a syntax error.
func logfmtUnquote(s string) (string, bool) {
	var b strings.Builder
	for r := 0; r < len(s); {
		c := s[r]
		switch {
		case c == '\x5c':
			if r+1 >= len(s) {
				return "", false
			}
			if e, ok := logfmtEscapes[s[r+1]]; ok {
				b.WriteByte(e)
				r += 2
				continue
			}
			if s[r+1] != 'u' {
				return "", false
			}
			rr := logfmtHex4(s[r:])
			if rr < 0 {
				return "", false
			}
			r += 6
			if utf16.IsSurrogate(rr) {
				if d := utf16.DecodeRune(rr, logfmtHex4(s[r:])); d != utf8.RuneError {
					rr = d
					r += 6
				} else {
					rr = utf8.RuneError
				}
			}
			b.WriteRune(rr)
		case c == '"' || c < ' ':
			return "", false
		case c < utf8.RuneSelf:
			b.WriteByte(c)
			r++
		default:
			rr, size := utf8.DecodeRuneInString(s[r:])
			b.WriteRune(rr)
			r += size
		}
	}
	return b.String(), true
}

// logfmtEscapes are the escapes of one character that the decoder knows,
// and the byte of each.
var logfmtEscapes = map[byte]byte{
	'"': '"', '\x5c': '\x5c', '/': '/', '\x27': '\x27',
	'b': '\x08', 'f': '\x0c', 'n': '\x0a', 'r': '\x0d', 't': '\x09',
}

// logfmtHex4 reads the escape \u and four hex digits at the start of s, and
// returns its value, or -1.
func logfmtHex4(s string) rune {
	if len(s) < 6 || s[0] != '\x5c' || s[1] != 'u' {
		return -1
	}
	v, err := strconv.ParseUint(s[2:6], 16, 64)
	if err != nil {
		return -1
	}
	return rune(v)
}

// eventLine is a line of loki.source.kubernetes_events (log_format logfmt)
// for an Event of an object of the kind, with the type and the reason.
// strconv.Quote escapes the message as Alloy does (it writes msg with %q): a
// quote, a backslash, a newline, a tab, a carriage return, and a character
// that does not print (\x7f, or a u escape with four hex digits).
func eventLine(kind, typ, reason, msg string) string {
	return "name=web-0 kind=" + kind + " objectAPIversion=v1 objectRV=100 eventRV=200 reportingcontroller=kubelet " +
		"sourcecomponent=kubelet sourcehost=node-1 reason=" + reason + " type=" + typ + " count=1 msg=" + strconv.Quote(msg)
}

// resizerLine is the line of a VolumeResizeFailed Event of a claim from the
// CSI external-resizer of the driver topolvm.io, with the message msg.
func resizerLine(msg string) string {
	const c = "external-resizer topolvm.io"
	return "name=data-web-0 kind=PersistentVolumeClaim objectAPIversion=v1 objectRV=100 eventRV=200 reportingcontroller=" + c +
		" sourcecomponent=" + c + " reason=VolumeResizeFailed type=Warning count=1 msg=" + strconv.Quote(msg)
}

// eventLogLine is the line of a Warning Event of a Pod.
func eventLogLine(reason, msg string) string {
	return eventLine("Pod", "Warning", reason, msg)
}

// The marks of the stages that drop all of a message.
const (
	credentialMark = "<redacted: credential key word>"
	// escapeMark is the message of an Event with a character that is not
	// ASCII, with an escape other than \", \t, \n and \r, or with an
	// encoding (% and two hex digits, an HTML entity).
	escapeMark = "<redacted: escape or non-ASCII character>"
	// tokenMark is the message of an Event with a run of 20 or more
	// characters of [A-Za-z0-9+/_=] with a letter and a digit in it.
	tokenMark = "<redacted: long token>"
	// allowMark is the message of an Event that is not on the allow-list.
	allowMark = "<dropped: reason not on the allow-list>"
)

// offListReason is a reason that is in no alert family: the Failed Event
// of the kubelet (a container that does not start).
const offListReason = "Failed"

// offListMsg is a message that no stage of the second layer changes: only
// the gate of the allow-list removes its value offListLeak.
const (
	offListMsg  = "Error: exec: /app --login admin --pin Pin81x: permission denied"
	offListLeak = "Pin81x"
)

// probeMsg is a message of a probe Event that no stage of the second layer
// changes: only the stage of the probe Events or the gate removes its value
// probeLeak.
const (
	probeMsg  = "Liveness probe failed: exec: check --pin Pin96x"
	probeLeak = "Pin96x"
)

// probeReasons are the reasons of the probe Events: their stage keeps the
// kind of the probe, and the allow-list keeps that text.
var probeReasons = []string{"Unhealthy", "ProbeWarning"}

// credentialKeyWords are the words of the stage of the credential key words
// (api key, access key and private key with no character between the two
// words), and credentialKeyParts the words of the stage of the keys with a
// word of a credential: only sig, as each other word is a key word. The
// comments of the two stages in values.yaml name the same words.
var (
	credentialKeyWords = []string{"passw", "passphrase", "pwd", "secret", "token", "bearer", "auth", "cred", "cookie", "session", "signature", "apikey", "accesskey", "privatekey"}
	credentialKeyParts = []string{"sig"}
)

// The cases build the lines of a PEM block and the parts of a token from
// pieces, so that a secret scanner does not read their fake values as real
// ones. bigMessage is about 9 KiB: its value is at the start, and its key
// word at the end.
var (
	fakePEMBeginRSA = "-----BEGIN RSA " + "PRIVATE KEY-----"
	fakePEMEndRSA   = "-----END RSA " + "PRIVATE KEY-----"
	fakePEMBegin    = "-----BEGIN " + "PRIVATE KEY-----"
	// fakeJWT has runs of 20 characters with a letter and a digit, so the
	// long-token decision drops all of its message.
	fakeJWT = "eyJhbGciOiJSUzI1NiJ9" + "." + "eyJzdWIiOiJzeXN0ZW06c2EifQ" + "." + "SigJwt7xyz"
	// fakeJWTShort has a "-" in its header and in its payload: each run of
	// [A-Za-z0-9+/_=] has fewer than 20 characters, so only the stage of
	// the JSON Web Tokens finds it.
	fakeJWTShort = "eyJhbGci-OiJSUzI1" + "." + "eyJzdWIi-OiJzeXN0" + "." + "SigJwt8xyz"
	// fakeJWTSpace is a JSON Web Token whose JSON header has spaces
	// ({ "alg": "HS256" }), so it starts with eyAi, not with eyJ.
	fakeJWTSpace = "eyAiYWxnIjogIkhTMjU2IiB9" + "." + "eyAic3ViIjogImFwcCIsICJuIjogNzcgfQ" + "." + "SigSpace9xyz"
	// fakeBase64 has 24 characters (17 bytes), fakeHex 40.
	fakeBase64 = "QmFzZTY0VmFs" + "dWUyNExlYWs="
	fakeHex    = "3f9a1c2b4d5e6f7a8b9c" + "0d1e2f3a4b5c6d7e8f90"
	// fakeUUID has runs of 12 characters or fewer: no stage of the long
	// tokens finds it.
	fakeUUID   = "123e4567-e89b-" + "42d3-a456-426614174000"
	bigMessage = "Error: Big48 comes first, " + strings.Repeat("filler ", 1317) + "and the token comes last"
)

// alloyRedactCases are messages of Warning Events of a Pod, with a reason of
// an alert family or of a probe Event: the allow-list keeps them, and the
// second layer reads them. want is the message that Loki gets ("": the
// message passes unchanged). leak is a value that must not reach Loki.
// Each stage.replace must be the only stage that removes the leak of at
// least one case. With the reason Failed (in no family), each case but a
// probe case gets allowMark.
var alloyRedactCases = []struct {
	name, reason, msg, want, leak string
}{
	// The three forms of a probe Event (pkg/kubelet/prober/prober.go of the
	// Kubernetes v1.36.0 source): "%s probe failed: %s" (line 123), "%s probe
	// errored and resulted in %s state: %s" (line 107), both Unhealthy, and
	// "%s probe warning: %s" (line 117, ProbeWarning).
	{"a failed exec probe that prints a password", "Unhealthy",
		"Liveness probe failed: psql: error: connection to server at \"db\" (10.0.0.5), port 5432 failed: FATAL:  password authentication failed for user \"app\"\n(pw ProbePass1)\nretry",
		"Liveness probe <message dropped>", "ProbePass1"},
	{"a failed HTTP probe", "Unhealthy",
		`Readiness probe failed: Get "http://10.244.1.7:8080/ready?session=ProbeUrl2": dial tcp 10.244.1.7:8080: connect: connection refused`,
		"Readiness probe <message dropped>", "ProbeUrl2"},
	{"a probe warning", "ProbeWarning",
		`Startup probe warning: Probe terminated redirects, Response body: {"session":"ProbeWarn3"}`,
		"Startup probe <message dropped>", "ProbeWarn3"},
	{"a probe that errored, with a password argument", "Unhealthy",
		`Liveness probe errored and resulted in unknown state: rpc error: code = Unknown desc = failed to exec in container: command ["check","--password","ProbeErr4"] failed`,
		"Liveness probe <message dropped>", "ProbeErr4"},
	{"a probe that errored, with a value and no key", "Unhealthy",
		`Startup probe errored and resulted in failure state: command "check --user admin ProbeArg5" exited with 2`,
		"Startup probe <message dropped>", "ProbeArg5"},
	{"a probe Event in another form", "Unhealthy",
		"probe output: the session is ProbeForm6",
		"<message dropped>", "ProbeForm6"},
	{"a probe output of two lines with no key word", "Unhealthy",
		"Readiness probe failed: HTTP probe failed with statuscode: 503\nstate: ProbeTwo53",
		"Readiness probe <message dropped>", "ProbeTwo53"},
	// A credential key word anywhere: all of the message goes.
	{"a PEM private key", "FailedMount",
		"Error: invalid config: " + fakePEMBeginRSA + "\n\tMIIEpAIBAAKCAQEA\n\tpemBody5Secret0123456789abcdef==\n" + fakePEMEndRSA,
		credentialMark, "pemBody5Secret"},
	{"a PEM block that the message cuts", "FailedMount",
		"Error: bad key: " + fakePEMBegin + "\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASCPemCut6",
		credentialMark, "PemCut6"},
	{"a bearer token in an Authorization header", "FailedMount",
		`Error: probe script: wget --header="Authorization: Bearer AuthTok8value" https://api.example`,
		credentialMark, "AuthTok8"},
	{"basic credentials in an Authorization header", "FailedMount",
		"Error: proxy: Authorization: Basic dXNlcjpCYXNpYzk=",
		credentialMark, "dXNlcjpCYXNpYzk"},
	{"an Authorization header in JSON", "FailedMount",
		`Error: webhook call failed: headers {"Authorization":"Bearer AuthJson33"}`,
		credentialMark, "AuthJson33"},
	{"a bearer token with no header", "FailedMount",
		"Error: webhook replied: Bearer BearerTok49 is not valid",
		credentialMark, "BearerTok49"},
	{"a password flag with =", "FailedMount",
		`Error: exec: "/app --db-password=FlagPass11 --mode=prod": permission denied`,
		credentialMark, "FlagPass11"},
	{"an environment variable", "FailedMount",
		"Error: exec: sh -c PGPASSWORD=EnvPass12 psql -h db",
		credentialMark, "EnvPass12"},
	{"a key in JSON", "FailedCreatePodSandBox",
		`admission webhook denied the request: {"api_key":"JsonKey13","user":"app"}`,
		credentialMark, "JsonKey13"},
	{"a token in a query", "FailedMount",
		`Get "https://hook.example/x?access_token=QueryTok14&v=1": EOF`,
		credentialMark, "QueryTok14"},
	{"a password after a colon and a space", "FailedMount",
		"Error: init: password: ColonPass15\nretry in 5s",
		credentialMark, "ColonPass15"},
	{"a password flag and its next argument", "FailedMount",
		"Error: exec: /app --api-token FlagTok17 --mode=prod: permission denied",
		credentialMark, "FlagTok17"},
	{"a password flag in a list of arguments", "FailedMount",
		`Error: failed to start container "app": exec: ["/bin/check","--password","ListPass18"]: permission denied`,
		credentialMark, "ListPass18"},
	{"a password flag in a Go list", "FailedMount",
		"Error: exec: [/bin/check --db-password GoList19]: permission denied",
		credentialMark, "GoList19"},
	{"a password flag with a value in single quotes", "FailedMount",
		`Error: exec: sh -c "check --password 'SqFlag24 x'": permission denied`,
		credentialMark, "SqFlag24"},
	{"a flag with one dash", "FailedMount",
		"Error: exec: /app -password OneDash30 -mode prod",
		credentialMark, "OneDash30"},
	{"a password flag, a tab and a newline", "FailedMount",
		"Error: exec: /app --password\tTabPass29\n--mode=prod",
		credentialMark, "TabPass29"},
	{"a quoted value with a space", "FailedMount",
		`Error: config: password="alpha QuoteBeta20" user=app`,
		credentialMark, "QuoteBeta20"},
	{"a quoted value with an escaped quote", "FailedMount",
		`Error: config: password="al\"pha EscBeta21" user=app`,
		credentialMark, "EscBeta21"},
	{"a value in single quotes with an escaped quote", "FailedMount",
		`Error: config: password='al\'pha EscSq25 tail' user=app`,
		credentialMark, "EscSq25"},
	{"a quoted value with no closing quote", "FailedMount",
		`Error: config: password="alpha NoClose28`,
		credentialMark, "NoClose28"},
	{"a value in single quotes", "FailedMount",
		"Error: init: secret='sq SqPass22' mode=prod",
		credentialMark, "SqPass22"},
	{"a key in JSON, a space and a quoted value", "FailedCreatePodSandBox",
		`admission webhook denied the request: {"token": "two JsonTok23", "user": "app"}`,
		credentialMark, "JsonTok23"},
	{"a key in JSON and its value on the next line", "FailedCreatePodSandBox",
		"admission webhook denied the request: {\"token\":\n  \"NlTok27\",\n  \"user\": \"app\"}",
		credentialMark, "NlTok27"},
	{"a key in a Python dict", "FailedMount",
		`Error: bad config {'secret': 'Py Dict31', 'user': 'app'}`,
		credentialMark, "Dict31"},
	// The line holds the backslashes of the message doubled: the key is
	// \\\"password\\\" there.
	{"a key in escaped quotes", "FailedMount",
		`Error: bad config {\"password\":\"EscKey40\"}`,
		credentialMark, "EscKey40"},
	{"a tab before the =", "FailedMount",
		"Error: config: password\t=TabSep41",
		credentialMark, "TabSep41"},
	{"a space before the colon", "FailedMount",
		"Error: config: password : SpaceColon42",
		credentialMark, "SpaceColon42"},
	{"a value before the key word", "FailedMount",
		"Error: ValFirst45 is the password of the admin",
		credentialMark, "ValFirst45"},
	{"a key word in upper case", "FailedMount",
		"Error: DB_PASSWORD=Upper46 is not valid",
		credentialMark, "Upper46"},
	{"api and key split by an escaped quote", "FailedCreatePodSandBox",
		`admission webhook denied the request: {"api\"_key": "Split47"}`,
		credentialMark, "Split47"},
	{"a message of about 9 KiB, the value first and the key word last", "FailedMount",
		bigMessage, credentialMark, "Big48"},
	{"a client secret", "FailedMount",
		"Error: oidc: client_secret ClientSec50 was rejected",
		credentialMark, "ClientSec50"},
	{"a short value after passphrase", "FailedMount",
		"Error: gpg: bad passphrase Pp60, try again",
		credentialMark, "Pp60"},
	{"a short value after credential", "FailedMount",
		"Error: registry credential Cred61 was rejected",
		credentialMark, "Cred61"},
	{"a short value after cookie", "FailedMount",
		"Error: upstream set cookie sid=Ck62 and failed",
		credentialMark, "Ck62"},
	{"a short value after session", "FailedMount",
		"Error: session Ss63 has expired",
		credentialMark, "Ss63"},
	{"a short value after signature", "FailedCreatePodSandBox",
		"admission webhook denied the request: image signature Sig64 does not verify",
		credentialMark, "Sig64"},
	{"a short value after oauth", "FailedMount",
		"Error: mount: oauth=Demo48 was rejected",
		credentialMark, "Demo48"},
	// The word auth in oauth: this case has no "=" or ":" after the word,
	// so only the stage of the key words finds it.
	{"a short value after oauth and a space", "FailedMount",
		"Error: mount: oauth Oa97xyz was rejected",
		credentialMark, "Oa97xyz"},
	// A key that holds a word of a credential, and then "=" or ":": all of
	// the message goes, also with a value that no other stage finds.
	{"a UUID after auth=", "FailedMount",
		"mount rejected auth=" + fakeUUID,
		credentialMark, fakeUUID[24:]},
	{"a token with a dot and a dash after token: and a space", "FailedMount",
		"Error: token: abc.def-ghi",
		credentialMark, "def-ghi"},
	{"a short value after Password=", "FailedMount",
		"Error: config: Password=x",
		credentialMark, ""},
	{"a header X-Auth-Token=", "FailedMount",
		"Error: proxy: X-Auth-Token=Hdr91x rejected",
		credentialMark, "Hdr91x"},
	{"a key in JSON with auth in it", "FailedCreatePodSandBox",
		`admission webhook denied the request: {"auth":"` + fakeUUID + `"}`,
		credentialMark, fakeUUID[24:]},
	{"a key in upper case, spaces and =", "FailedMount",
		"Error: AUTH = Up92xyz",
		credentialMark, "Up92xyz"},
	{"a key creds and a colon", "FailedMount",
		"Error: registry creds: Rc93xyz",
		credentialMark, "Rc93xyz"},
	{"a key sig= in a query", "FailedMount",
		`Get "https://hook.example/x?sig=Sg94xyz&v=1": EOF`,
		credentialMark, "Sg94xyz"},
	{"a key in single quotes with a tab before the colon", "FailedMount",
		"Error: bad config {'db_auth'\t: 'Sq95xyz'}",
		credentialMark, "Sq95xyz"},
	// The stage of the keys: after sig, the key goes on up to a space, "=",
	// ":" or a backslash that starts no escape of the line. Only that stage
	// finds these keys: sig is no key word.
	{"a key with brackets after sig", "FailedMount",
		"mount rejected sig[primary]=Short7",
		credentialMark, "Short7"},
	{"a key with a plus after sig", "FailedMount",
		"mount rejected sig+value=Short7",
		credentialMark, "Short7"},
	{"a key sig-id", "FailedMount",
		"mount rejected sig-id=Short7",
		credentialMark, "Short7"},
	{"a key sig in upper case, spaces and =", "FailedMount",
		"Error: SIG = Sp90xyz",
		credentialMark, "Sp90xyz"},
	{"a key sig and a colon", "FailedMount",
		"Error: webhook sig: Sc89xyz",
		credentialMark, "Sc89xyz"},
	{"a key sig, a space and a tab before =", "FailedMount",
		"mount rejected sig \x09=Es91xyz",
		credentialMark, "Es91xyz"},
	// A tab, a newline or a carriage return of the message between two
	// letters of a word: the line holds \t, \n or \r there (\x09 is a tab,
	// \x0a a newline). The two stages of the credentials find such a word.
	{"a tab in the word token, and =", "FailedMount",
		"mount rejected to\x09ken=Short7",
		credentialMark, "Short7"},
	{"a newline in the word password, and a colon", "FailedMount",
		"Error: config: pass\x0aword: x",
		credentialMark, ""},
	// Only the stage of the keys finds this word (sig), and only the stage
	// of the key words finds a word with no "=" or ":" after it.
	{"a tab in the word sig, and =", "FailedMount",
		"mount rejected s\x09ig=Short7",
		credentialMark, "Short7"},
	{"a tab in the word token, with no = or :", "FailedMount",
		"mount rejected to\x09ken Short7",
		credentialMark, "Short7"},
	// A quote of the message between two letters of a word: the line holds
	// \" there, and the escape filter lets \" through.
	{"a quote in the word token, and =", "FailedMount",
		`mount rejected to"ken=Short7`,
		credentialMark, "Short7"},
	{"a quote in the word password, and a colon", "FailedMount",
		`Error: config: pass"word: QtPw86`,
		credentialMark, "QtPw86"},
	{"a quote in the word token, with no = or :", "FailedMount",
		`mount rejected to"ken QtTok87`,
		credentialMark, "QtTok87"},
	// Two escapes between two letters of a word.
	{"a tab and a quote in the word token, and =", "FailedMount",
		"mount rejected to\x09\"ken=TwoEsc88",
		credentialMark, "TwoEsc88"},
	// A carriage return, not a newline: the case with the newlines of the
	// message unescaped (below) would split the word at a raw newline, which
	// Alloy never writes. The generated gap cases hold a newline pair.
	{"a carriage return and a tab in the word secret, with no = or :", "FailedMount",
		"Error: config: sec\x0d\x09ret TwoEsc89",
		credentialMark, "TwoEsc89"},
	{"the word Unauthorized and a colon (the cost)", "FailedCreatePodSandBox",
		"Error creating: Unauthorized: the request has no valid identity",
		credentialMark, ""},
	{"a URL with a key word in its host before the port (the cost)", "FailedMount",
		`Get "https://auth.example:443/healthz": dial tcp: i/o timeout`,
		credentialMark, ""},
	{"a URL with a key word in its path and a later = (the cost)", "FailedMount",
		`Get "https://svc.example/auth?retry=3": dial tcp: i/o timeout`,
		credentialMark, ""},
	{"a path with a key word before a colon (the cost)", "FailedCreatePodSandBox",
		`Failed to create pod sandbox: failed to pull image "registry.example/sig-storage/pause:v1": not found`,
		credentialMark, ""},
	{"quoted arguments after sig and before a colon (the cost)", "FailedMount",
		`mount "sig" "" : invalid target`,
		credentialMark, ""},
	{"sig, a newline and the next field (the cost of the key)", "FailedMount",
		"volume=sig\x0astatus=ready",
		credentialMark, ""},
	{"the word incredible (the cost of cred)", "FailedMount",
		"Error: incredible volume count",
		credentialMark, ""},
	// The words auth, cred and passw anywhere: each key and path that holds
	// one goes, also with quotes, brackets, a space or a tab in the key.
	{"auth and a quoted key after a dot", "FailedMount",
		`mount rejected auth."primary"=Short71`,
		credentialMark, "Short71"},
	{"auth and a quoted key in brackets", "FailedMount",
		`mount rejected auth["primary"]=Short72`,
		credentialMark, "Short72"},
	{"auth and a key with a space in brackets", "FailedMount",
		"mount rejected auth[primary key]=Short73",
		credentialMark, "Short73"},
	{"auth, a tab and a name", "FailedMount",
		"mount rejected auth\x09name=Short74",
		credentialMark, "Short74"},
	{"cred and a key with a space in brackets", "FailedMount",
		"mount rejected cred[primary key]=Short83",
		credentialMark, "Short83"},
	{"passw and a key with a space", "FailedMount",
		"mount rejected passw name=Short84",
		credentialMark, "Short84"},
	{"auth as a part of a path", "FailedMount",
		"mount rejected /auth/Short77",
		credentialMark, "Short77"},
	{"authentication failed, with no = or : after the word (the cost of auth)", "FailedMount",
		`MountVolume.SetUp failed: authentication failed for volume "data"`,
		credentialMark, ""},
	{"auth and then another word before the colon (the cost of auth)", "FailedMount",
		"Error: auth failed: retry in 5s",
		credentialMark, ""},
	{"the word author (the cost of auth)", "FailedMount",
		"Error: author unknown",
		credentialMark, ""},
	// Escapes mixed with spaces between two letters of a word.
	{"a tab and a space in the word token", "FailedMount",
		"mount rejected to\x09 ken=Short75",
		credentialMark, "Short75"},
	{"a space and a tab in the word token", "FailedMount",
		"mount rejected to \x09ken=Short76",
		credentialMark, "Short76"},
	// The key of the stage of the keys goes on over quotes, dots, brackets
	// and the escapes of the line, up to a space.
	{"sig and a quoted key after a dot", "FailedMount",
		`mount rejected sig."primary"=Short78`,
		credentialMark, "Short78"},
	{"sig and a quoted key in brackets", "FailedMount",
		`mount rejected sig["primary"]=Short79`,
		credentialMark, "Short79"},
	{"sig, a tab and a name", "FailedMount",
		"mount rejected sig\x09name=Short80",
		credentialMark, "Short80"},
	// A double quote of the message is always \" in the line, so only a
	// single quote tests the quotes of the key class.
	{"sig and a key in single quotes in brackets", "FailedMount",
		"mount rejected sig['primary']=Short82",
		credentialMark, "Short82"},
	{"an upper-case key of the stage of the keys", "FailedMount",
		"mount rejected AZURE_SIG=Short81",
		credentialMark, "Short81"},
	// logfmt writes a tab, a newline and a carriage return as \t, \n and
	// \r: two characters, the second a letter.
	{"a tab between api and key", "FailedMount",
		"Error: config: api\tkey=TabKey65",
		credentialMark, "TabKey65"},
	{"a newline between access and key", "FailedMount",
		"Error: config: access\nkey: NlKey66",
		credentialMark, "NlKey66"},
	{"a carriage return between private and key", "FailedMount",
		"Error: config: private\rkey CrKey67",
		credentialMark, "CrKey67"},
	// A character that is not ASCII, an escape other than \", \t, \n and
	// \r, or an encoding: all of the message goes. Such a character can
	// hide a key word or a part of a URL. The source holds no character
	// that is not ASCII: \x5c is a backslash, and the other \x escapes are
	// the UTF-8 bytes of a letter.
	{"a key word that holds the text of an escape", "FailedMount",
		"Error: config: pass\x5cu0077ord=Lit68",
		escapeMark, "Lit68"},
	{"a backslash in a key word", "FailedMount",
		`Error: config: pass\word=Dbl69`,
		escapeMark, "Dbl69"},
	{"a zero-width space (U+200B) in a key word", "FailedMount",
		"Error: config: pass\xe2\x80\x8bword=Zw70",
		escapeMark, "Zw70"},
	{"a Cyrillic a (U+0430) in a key word", "FailedMount",
		"Error: config: p\xd0\xb0ssword=Cyr71",
		escapeMark, "Cyr71"},
	{"a message of two lines with letters that are not ASCII (U+00FC, U+00DF)", "FailedKillPod",
		"Back-off restarting failed container app\nlast log: Gr\xc3\xbc\xc3\x9fe Uml72",
		escapeMark, "Uml72"},
	{"a control character in a message", "FailedMount",
		"Error: config: user=app\x7fDel73",
		escapeMark, "Del73"},
	{"an encoded %, : and @ in a URL (%253A, %2540)", "FailedMount",
		"Error: fetch https://user%253ADemo49%2540host/ failed",
		escapeMark, "Demo49"},
	{"an encoded @ in a URL", "FailedMount",
		"Error: dial https://app:Pct44%40db.example/app: connection refused",
		escapeMark, "Pct44"},
	{"an encoded @ in a URL with no scheme", "FailedMount",
		"Error: fetch //deploy:PctNs54%40git.example/app: denied",
		escapeMark, "PctNs54"},
	{"an encoded : and @ in a URL", "FailedMount",
		"Error: dial https://user%3APct74%40db.example/app: connection refused",
		escapeMark, "Pct74"},
	{"an encoded : in lower case, in a URL with no scheme", "FailedMount",
		"Error: fetch //deploy%3aPct75/app: denied",
		escapeMark, "Pct75"},
	{"a password that starts with a digit before an encoded @", "FailedMount",
		"Error: dial //user:1234Pct76%40db.example/app: denied",
		escapeMark, "Pct76"},
	{"a numeric HTML entity for @ in a URL", "FailedMount",
		"Error: clone https://ghp_xxx&#64;host/app.git failed",
		escapeMark, "ghp_xxx"},
	{"a named HTML entity", "FailedMount",
		"Error: config: user=app&amp;pin=Ent84",
		escapeMark, "Ent84"},
	// An ordinary message with a key word or an encoding goes too: the
	// cost of the drop.
	{"a Secret that is not there", "FailedMount",
		`MountVolume.SetUp failed for volume "db-creds" : secret "db-creds" not found`,
		credentialMark, ""},
	{"a quoted Secret name that is not there", "FailedMount",
		`MountVolume.SetUp failed for volume "db" : secret "db" not found`,
		credentialMark, ""},
	{"the token of a service account", "FailedMount",
		`MountVolume.SetUp failed for volume "kube-api-access-x7k2p" : failed to fetch token: serviceaccounts "default" not found`,
		credentialMark, ""},
	{"a key that a Secret does not have", "FailedMount", "Error: couldn't find key password in Secret default/db-creds",
		credentialMark, ""},
	{"a URL with a port and an encoded path", "FailedMount",
		`Get "https://api.example:6443/apis/a%2Fb%3Ac": EOF`, escapeMark, ""},
	// A long token: a run of 20 or more characters of [A-Za-z0-9+/_=] with
	// a letter and a digit in it. All of the message goes.
	{"a base64 value of 24 characters with no key word", "FailedMount",
		"Error: mount -o user=app,pin=" + fakeBase64 + " failed",
		tokenMark, fakeBase64[8:23]},
	{"a hex value of 40 characters with no key word", "FailedMount",
		"Error: rbd: image " + fakeHex + " is locked",
		tokenMark, fakeHex[20:32]},
	{"a JSON Web Token whose header has a space (eyAi)", "FailedCreatePodSandBox",
		"Error: webhook: rejected: " + fakeJWTSpace,
		tokenMark, "SigSpace9"},
	{"a token after sha256: that is not a digest", "FailedCreatePodSandBox",
		`Error: image "registry.example/app@sha256:` + "Q2FzZVRva2VuMTIz" + "NDU2Nzg5MGFiY2RlZg" + `" not found`,
		tokenMark, "NDU2Nzg5"},
	{"the sandbox ID of 64 hex characters (the cost)", "FailedCreatePodSandBox",
		`Failed to create pod sandbox: rpc error: code = Unknown desc = failed to setup network for sandbox "` + strings.Repeat("3f9a1c2b", 8) + `": plugin type="cilium-cni" failed (add): unable to connect to Cilium daemon`,
		tokenMark, ""},
	// The long-token decision comes before each stage that replaces a
	// part of a message: a JSON Web Token, a user info or a long value
	// after a key word with a long run drops all of its message, also a
	// short value beside it.
	{"a JSON Web Token", "FailedCreatePodSandBox",
		"Error creating: rejected: " + fakeJWT,
		tokenMark, "SigJwt7"},
	{"a JSON Web Token and a short value after it", "FailedMount",
		"mount failed: " + fakeJWT + " pin=Short7",
		tokenMark, "Short7"},
	{"a user info with a long password and a short value after it", "FailedMount",
		"mount failed: postgres://user:Abcdef0123456789Ghijk@db pin=Short7",
		tokenMark, "Short7"},
	{"a long key after a key word and a short value after it", "FailedMount",
		"mount failed: signing key AbCdEfGhIjKlMnOpQrStUvWxYz0123456789RunKey16 pin=Short7",
		tokenMark, "Short7"},
	// The value with no long run: only the value goes.
	{"a JSON Web Token with no run of 20 characters", "FailedCreatePodSandBox",
		"Error creating: rejected: " + fakeJWTShort,
		"Error creating: rejected: <redacted>", "SigJwt8"},
	{"the user info of a URL", "FailedMount",
		"Error: failed to start: dial postgres://app:UriPass10@db.example:5432/app",
		"Error: failed to start: dial postgres://<redacted>@db.example:5432/app", "UriPass10"},
	{"a token as the user of a URL", "FailedMount",
		"Error: clone https://UserTok26@git.example/app.git: login required",
		"Error: clone https://<redacted>@git.example/app.git: login required", "UserTok26"},
	{"an @ in the password of a URL", "FailedMount",
		"Error: dial postgres://app:AtPass@Tail31@db.example/app",
		"Error: dial postgres://<redacted>@db.example/app", "Tail31"},
	{"user and password in a URL with no scheme", "FailedMount",
		"Error: fetch //deploy:NoScheme43@git.example/app: denied",
		"Error: fetch //<redacted>@git.example/app: denied", "NoScheme43"},
	{"a token as the user of a URL with no scheme", "FailedMount",
		"Error: fetch //UserTok52@git.example/app: denied",
		"Error: fetch //<redacted>@git.example/app: denied", "UserTok52"},
	{"an empty user and a password in a URL", "FailedMount",
		"Error: dial postgres://:Short7@db/app: denied",
		"Error: dial postgres://<redacted>@db/app: denied", "Short7"},
	{"a URL that the message cuts after the password", "FailedMount",
		"Error: dial https://app:CutUrl51",
		"Error: dial https://<redacted>", "CutUrl51"},
	{"a URL with no scheme that the message cuts after the password", "FailedMount",
		"Error: fetch //deploy:CutNs77",
		"Error: fetch //<redacted>", "CutNs77"},
	// A cut URL whose authority is not host:port or an IPv6 address in
	// brackets with a port of digits.
	{"a cut URL with an empty user", "FailedMount",
		"Error: dial postgres://:Short7",
		"Error: dial postgres://<redacted>", "Short7"},
	{"a cut URL with a password that starts with a digit", "FailedMount",
		"Error: dial postgres://app:7Cut90",
		"Error: dial postgres://<redacted>", "Cut90"},
	{"a cut URL with a password of punctuation and digits only", "FailedMount",
		"Error: dial postgres://app:!-91",
		"Error: dial postgres://<redacted>", "!-91"},
	{"a cut URL whose user starts with a bracket", "FailedMount",
		"Error: dial postgres://[app:Cut92",
		"Error: dial postgres://<redacted>", "Cut92"},
	{"a cut URL in a bracket with no end, of hex digits only", "FailedMount",
		"Error: dial postgres://[dead:beef",
		"Error: dial postgres://<redacted>", "beef"},
	{"an IPv6 address with a port that is not a number", "FailedMount",
		"Error: dial https://[fd00::1]:6x43/healthz: refused",
		"Error: dial https://<redacted> refused", "6x43"},
	{"an IPv6 address and then a letter", "FailedMount",
		"Error: dial https://[fd00::1]Hex97:1/healthz: refused",
		"Error: dial https://<redacted> refused", "Hex97"},
	// Each authority that starts with "[" goes whole, with its port: the
	// stage cannot tell an IPv6 address from a cut user:password in
	// brackets.
	{"a bracket with one colon", "FailedMount",
		"Error: dial postgres://[dead:beef]",
		"Error: dial postgres://<redacted>", "beef"},
	{"a bracket with one colon and a port", "FailedMount",
		"Error: dial postgres://[dead:beef]:5432/app: refused",
		"Error: dial postgres://<redacted> refused", "beef"},
	{"a bracket with no colon", "FailedMount",
		"Error: dial postgres://[a]",
		"Error: dial postgres://<redacted>", "[a]"},
	{"a bracket with a run of nine hex digits", "FailedMount",
		"Error: dial postgres://[deadbeef1:1:1]",
		"Error: dial postgres://<redacted>", "deadbeef1"},
	{"a bracket with a run of five hex digits", "FailedMount",
		"Error: dial postgres://[abcde:1:1]",
		"Error: dial postgres://<redacted>", "abcde"},
	{"a valid IPv6 shape that is a cut user:password", "FailedMount",
		"Error: dial postgres://[dead::beef]",
		"Error: dial postgres://<redacted>", "beef"},
	{"a bracket of hex groups with two colons", "FailedMount",
		"Error: dial postgres://[dead:beef:1]",
		"Error: dial postgres://<redacted>", "beef"},
	{"a scoped IPv6 address with a zone of one hex letter", "FailedMount",
		"Error: dial postgres://[fe80::1%a]",
		"Error: dial postgres://<redacted>", "%a"},
	// The cost: each IPv6 address in a URL goes too.
	{"a scoped IPv6 address with a port (the cost)", "FailedMount",
		`Get "https://[fe80::1%eth0]:443/healthz": context deadline exceeded`,
		`Get "https://<redacted>": context deadline exceeded`, "healthz"},
	{"an IPv6 URL with a port (the cost)", "FailedMount",
		`Get "https://[fd00::1]:6443/healthz": context deadline exceeded`,
		`Get "https://<redacted>": context deadline exceeded`, "fd00"},
	{"an IPv6 URL with no port (the cost)", "FailedMount",
		`Get "https://[fd00::1]/healthz": context deadline exceeded`,
		`Get "https://<redacted>": context deadline exceeded`, "fd00"},
	{"an IPv6 loopback URL with a port (the cost)", "FailedMount",
		"Error: dial postgres://[::1]:5432/app: connection refused",
		"Error: dial postgres://<redacted> connection refused", "[::1]"},
	{"an IPv6 URL with no port at the end of the message (the cost)", "FailedMount",
		"Error: dial postgres://[2001:db8::1]",
		"Error: dial postgres://<redacted>", "2001"},
	{"an IPv4-mapped IPv6 URL with a port (the cost)", "FailedMount",
		`Get "https://[::ffff:192.0.2.1]:443/healthz": context deadline exceeded`,
		`Get "https://<redacted>": context deadline exceeded`, "ffff"},
	{"an IPv6 URL with a port and no path, in quotes (the cost)", "FailedMount",
		`Get "https://[fd00::1]:6443": context deadline exceeded`,
		`Get "https://<redacted>": context deadline exceeded`, "fd00"},
	// A long token in an authority drops all of the message: the authority
	// stage runs after the decision, so its "<redacted>" cannot hide the
	// token, and the short value after the URL goes with it.
	{"a long token in brackets and a short value after the URL", "FailedMount",
		"mount failed: dsn=postgres://[1234567890abcdef12345:1:1] pin=Short7",
		tokenMark, "Short7"},
	{"a cut user:password with a long password and a short value after it", "FailedMount",
		"mount failed: dsn=postgres://user:Abcdef0123456789Ghijk pin=Short7",
		tokenMark, "Short7"},
	// A cut password with a "/", "?", "#" or an escape \t, \n or \r in it:
	// the rest of the URL goes. After host:port (a password of digits
	// first) only the part after the digits goes.
	{"a cut password of digits and then a slash", "FailedMount",
		"mount failed: dsn=postgres://user:123/Short7",
		"mount failed: dsn=postgres://user:123<redacted>", "Short7"},
	{"a cut password of digits and then a question mark", "FailedMount",
		"mount failed: dsn=postgres://user:123?Short7",
		"mount failed: dsn=postgres://user:123<redacted>", "Short7"},
	{"a cut password of digits and then a hash", "FailedMount",
		"mount failed: dsn=postgres://user:123#Short7",
		"mount failed: dsn=postgres://user:123<redacted>", "Short7"},
	{"a cut password of digits and then a tab", "FailedMount",
		"mount failed: dsn=postgres://user:123\tShort7 x",
		"mount failed: dsn=postgres://user:123<redacted> x", "Short7"},
	{"a cut password of letters with a slash", "FailedMount",
		"mount failed: dsn=postgres://user:abc/Short7",
		"mount failed: dsn=postgres://<redacted>", "Short7"},
	{"a cut password in brackets with a slash", "FailedMount",
		"mount failed: dsn=postgres://[user:123/Short7] x",
		"mount failed: dsn=postgres://<redacted> x", "Short7"},
	{"an empty password and then a slash", "FailedMount",
		"mount failed: dial //user:/Short7 x",
		"mount failed: dial //user:<redacted> x", "Short7"},
	// The escapes \t, \n and \r go on the URL like other characters: in
	// the tail of an authority, of an authority in brackets, after the
	// digits of a port, and in the path after a port.
	{"a cut password of letters and then a tab", "FailedMount",
		"mount failed: dsn=postgres://user:abc\tShort7 x",
		"mount failed: dsn=postgres://<redacted> x", "Short7"},
	{"a cut password in brackets and then a tab", "FailedMount",
		"mount failed: dsn=postgres://[user:abc\tShort7] x",
		"mount failed: dsn=postgres://<redacted> x", "Short7"},
	{"a cut password of letters and then a newline", "FailedMount",
		"mount failed: dsn=postgres://user:abc\nShort7 x",
		"mount failed: dsn=postgres://<redacted> x", "Short7"},
	{"a cut password of letters and then a carriage return", "FailedMount",
		"mount failed: dsn=postgres://user:abc\rShort7 x",
		"mount failed: dsn=postgres://<redacted> x", "Short7"},
	{"a cut password in brackets and then a carriage return", "FailedMount",
		"mount failed: dsn=postgres://[user:abc\rShort7] x",
		"mount failed: dsn=postgres://<redacted> x", "Short7"},
	{"a cut password in brackets and then a newline", "FailedMount",
		"mount failed: dsn=postgres://[user:abc\nShort7] x",
		"mount failed: dsn=postgres://<redacted> x", "Short7"},
	{"a cut password of digits and then a newline", "FailedMount",
		"mount failed: dsn=postgres://user:123\nShort7 x",
		"mount failed: dsn=postgres://user:123<redacted> x", "Short7"},
	{"a cut password of digits and then a carriage return", "FailedMount",
		"mount failed: dsn=postgres://user:123\rShort7 x",
		"mount failed: dsn=postgres://user:123<redacted> x", "Short7"},
	{"a cut password of digits, a slash and a tab", "FailedMount",
		"mount failed: dsn=postgres://user:123/a\tShort7 x",
		"mount failed: dsn=postgres://user:123<redacted> x", "Short7"},
	{"a cut password of digits, a slash and a newline", "FailedMount",
		"mount failed: dsn=postgres://user:123/a\nShort7 x",
		"mount failed: dsn=postgres://user:123<redacted> x", "Short7"},
	{"a cut password of digits, a slash and a carriage return", "FailedMount",
		"mount failed: dsn=postgres://user:123/a\rShort7 x",
		"mount failed: dsn=postgres://user:123<redacted> x", "Short7"},
	// An escape \t, \n or \r before the "//" of an authority: the path
	// after the port still goes.
	{"a URL with no scheme after a tab", "FailedMount",
		"mount failed:\t//user:123/Short7 x",
		"mount failed:\t//user:123<redacted> x", "Short7"},
	{"a long token in the path after a port and a short value after it", "FailedMount",
		"mount failed: dsn=postgres://user:123/Abcdef0123456789Ghijk pin=Short7",
		tokenMark, "Short7"},
	{"a long key after a key word", "FailedMount",
		"Error: signing key AbCdEfGhIjKlMnOpQrStUvWxYz0123456789RunKey16 was rejected",
		tokenMark, "RunKey16"},
	{"a long key of letters only after a key word", "FailedMount",
		"Error: signing key AbCdEfGhIjKlMnOpQrStUvWxYzAbCdEfGhRunKeyQ was rejected",
		"Error: signing key <redacted> was rejected", "RunKeyQ"},
	// These pass unchanged: an ordinary message of a family, with no key
	// word, no encoding and no long token.
	{"an ordinary FailedScheduling message", "FailedScheduling",
		"0/7 nodes are available: 1 node(s) had untolerated taint {node-role.kubernetes.io/control-plane: }, 6 Insufficient memory. preemption: 0/7 nodes are available: 1 Preemption is not helpful for scheduling, 6 No preemption victims found for incoming pod.",
		"", ""},
	{"a FailedScheduling message with a long word and no digit", "FailedScheduling",
		"0/3 nodes are available: pod has unbound immediate PersistentVolumeClaims. preemption: 0/3 nodes are available: 3 Preemption is not helpful for scheduling.",
		"", ""},
	{"an ordinary FailedMount message", "FailedMount",
		"Unable to attach or mount volumes: unmounted volumes=[data], unattached volumes=[data kube-api-access-x7k2p]: timed out waiting for the condition",
		"", ""},
	{"a pod name with a hash suffix", "FailedMount",
		`MountVolume.SetUp failed for volume "config" : configmap "web-7d9f8c6b5d-x7k2p" not found`, "", ""},
	// The digest is made at run time, so the source holds no digest.
	{"an image by digest", "FailedCreatePodSandBox",
		`Failed to create pod sandbox: rpc error: code = Unknown desc = failed to get sandbox image "registry.example/pause@sha256:` + strings.Repeat("0123456789abcdef", 4) + `": not found`,
		"", ""},
	// The path after a port goes: the cost of the cut password of digits.
	{"a URL with a port and a path (the cost)", "FailedMount",
		`Get "https://api.example:6443/healthz": dial tcp: lookup api.example: no such host`,
		`Get "https://api.example:6443<redacted>": dial tcp: lookup api.example: no such host`, "healthz"},
	{"a URL with no scheme, a port and a path (the cost)", "FailedMount",
		"Error: dial //registry.example:5000/v2/: i/o timeout",
		"Error: dial //registry.example:5000<redacted> i/o timeout", "v2"},
	{"a URL with no port keeps its path", "FailedMount",
		"Error: dial //registry.example/v2/: i/o timeout", "", ""},
	// The escape \" of the quote after the port ends the authority.
	{"a URL with a port and no path, in quotes", "FailedMount",
		`Get "https://api.example:6443": dial tcp: lookup api.example: no such host`, "", ""},
	// Each "//" counts as the start of an authority, also a "//" after a
	// letter, a digit, a slash or another path character: a cut password
	// of digits can follow any of them.
	{"a cut password of digits after a // that follows a letter", "FailedMount",
		"mount failed: dsn=x//user:123/Short7",
		"mount failed: dsn=x//user:123<redacted>", "Short7"},
	{"a cut password of digits after three slashes", "FailedMount",
		"mount failed: dsn=postgres:///user:123/Short7",
		"mount failed: dsn=postgres:///user:123<redacted>", "Short7"},
	{"a cut password of digits after a // that follows other path characters", "FailedMount",
		"mount failed: a.//u:1/Short7 b9//u:2/Short7 c_//u:3/Short7 d~//u:4/Short7 e-//u:5/Short7 f%//u:6/Short7 x",
		"mount failed: a.//u:1<redacted> b9//u:2<redacted> c_//u:3<redacted> d~//u:4<redacted> e-//u:5<redacted> f%//u:6<redacted> x",
		"Short7"},
	// The cost: the rest of a path with a "//" and then host:port in it goes.
	{"a URL with no port and a // and host:port in its path (the cost)", "FailedMount",
		`Get "https://api.example/a//v:1/detail": EOF`,
		`Get "https://api.example/a//v:1<redacted>": EOF`, "detail"},
	// A single quote does not end the URL: the text after it up to the
	// next space goes with the path (the cost).
	{"a URL with a port in single quotes (the cost)", "FailedMount",
		"Error: Get 'https://api.example:443/x';status=failed now",
		"Error: Get 'https://api.example:443<redacted> now", "status"},
	{"a message of three lines with no key word", "FailedKillPod",
		"Back-off restarting failed container app in pod web-0\nexit code 1\nlast state: Terminated", "", ""},
	// The escapes \n of the lines of the output stand between two letters:
	// with no key word, the message keeps its text.
	{"the output of a mount of many lines with no key word", "FailedMount",
		"MountVolume.SetUp failed for volume \"data\" : mount failed: exit status 32\x0aMounting command: mount\x0aMounting arguments: -t nfs nfs.example:/export /mnt/data\x0aOutput: mount.nfs: Connection timed out",
		"", ""},
	// A short value after a word that is not a key word stays in a kept
	// message: the allow-list is the only layer for it.
	{"a short value after a word that is not a key word", "FailedMount",
		"Error: exec: /app --login admin --pin Pin83x: permission denied", "", ""},
	// The word of the stage of the keys with no "=" or ":" after its key
	// stays.
	{"sig with no = or : after the word", "FailedMount",
		`MountVolume.SetUp failed: sig expired for volume "data"`, "", ""},
	// Spaces alone do not join two words: "to kennel" is no token, and
	// "pods ignored:" no key sig.
	{"spaces alone between to and ken", "FailedMount",
		"Error: volume moved to kennel by node-1", "", ""},
	{"spaces alone between s and ig, and a colon", "FailedCreatePodSandBox",
		"Error: 3 pods ignored: retry in 5s", "", ""},
}

// alloyGateCases are Events with another type, kind or reason than the
// cases of alloyRedactCases. want is the message that Loki gets ("": the
// message passes unchanged), and leak a value that must not reach Loki.
var alloyGateCases = []struct {
	name, kind, typ, reason, msg, want, leak string
}{
	{"a Normal Event with the reason Pulled", "Pod", "Normal", "Pulled",
		`Successfully pulled image "registry.example/app:v1.2.3" in 1.2s (1.2s including waiting). Image size: 12345 bytes.`,
		allowMark, "registry.example"},
	{"a pod that was scheduled", "Pod", "Normal", "Scheduled",
		"Successfully assigned default/web-0 to node-1", allowMark, "Successfully assigned"},
	{"a container killed after its probe", "Pod", "Normal", "Killing",
		"Container app failed liveness probe, will be restarted", allowMark, "will be restarted"},
	{"FailedScheduling as a Normal Event", "Pod", "Normal", "FailedScheduling",
		"0/3 nodes are available: 3 Insufficient cpu.", allowMark, "Insufficient"},
	{"FailedMount of a Node", "Node", "Warning", "FailedMount",
		`MountVolume.SetUp failed for volume "data"`, allowMark, "MountVolume"},
	{"FailedMount with a type that is not Normal or Warning", "Pod", "Error", "FailedMount",
		`MountVolume.SetUp failed for volume "data"`, allowMark, "MountVolume"},
	{"ProvisioningFailed of a Pod", "Pod", "Warning", "ProvisioningFailed",
		`failed to provision volume with StorageClass "topolvm-nvme": no space`, allowMark, "topolvm-nvme"},
	{"ProvisioningFailed of a claim", "PersistentVolumeClaim", "Warning", "ProvisioningFailed",
		`failed to provision volume with StorageClass "topolvm-nvme": rpc error: code = ResourceExhausted desc = no enough space left on VG: free=1234, requested=5678`,
		"", ""},
	{"Preempted as a Normal Event of a Pod", "Pod", "Normal", "Preempted",
		"Preempted by pod 3f2a9c1e-4b5d-4e5f-8a9b-0c1d2e3f4a5b on node kubehz-node-0", "", ""},
	{"VolumeResizeFailed of a claim", "PersistentVolumeClaim", "Warning", "VolumeResizeFailed",
		`resize volume "pvc-1" by resizer "csi.example" failed: rpc error: code = Internal desc = no space`, "", ""},
	// The forms that no stage of the second layer finds: only the
	// allow-list removes them.
	{"a short value after a word that is not a key word, off the list", "Pod", "Warning", offListReason,
		offListMsg, allowMark, offListLeak},
	{"user:password with no // before it, off the list", "Pod", "Warning", offListReason,
		"Error: dial app:UserPw82@db.example: connection refused", allowMark, "UserPw82"},
	// The reason is the field of the line, not a text in the message.
	{"the text of a reason of a family in the message", "Pod", "Warning", offListReason,
		"x reason=FailedMount type=Warning kind=Pod msg=Txt85", allowMark, "Txt85"},
	{"the text of the reason of a probe Event in the message", "Pod", "Warning", offListReason,
		`reason=Unhealthy msg="Txt86"`, allowMark, "Txt86"},
	// A probe Event keeps the kind of the probe only when stage.logfmt
	// decodes the reason as exactly Unhealthy or ProbeWarning, and the line
	// is all as Alloy writes it for that reason: the fields before the
	// reason (no space in a value), "reason=Unhealthy type=Warning", the
	// count and the msg up to the end of the line. Alloy writes the reason
	// with %s, so a reason that a client wrote with quotes, a space, a
	// backslash or a control character is in the line as it is: such an
	// Event gets the mark of the gate. \x5c is a backslash. A reason that
	// holds the next fields of the writer ("Unhealthy type=Warning") on an
	// Event with no type of its own gives the line of the first case: the
	// one reason with a space that gets the mark of the probe Events.
	{"a probe Event", "Pod", "Warning", "Unhealthy",
		probeMsg, "Liveness probe <message dropped>", probeLeak},
	{"a probe reason, a space and a word", "Pod", "Warning", "Unhealthy x",
		probeMsg, allowMark, probeLeak},
	{"a probe reason, a space and a second reason in quotes", "Pod", "Warning", `Unhealthy reason="Unhealthy"`,
		probeMsg, allowMark, probeLeak},
	{"a probe reason, a space and a control character", "Pod", "Warning", "Unhealthy \x01",
		probeMsg, allowMark, probeLeak},
	{"a probe reason and the next field of the writer", "Pod", "Warning", "Unhealthy type=Warning",
		probeMsg, allowMark, probeLeak},
	{"a reason that ends with a probe reason", "Pod", "Warning", "x reason=Unhealthy",
		probeMsg, allowMark, probeLeak},
	{"a reason in quotes and then a probe reason", "Pod", "Warning", `"x" reason=Unhealthy`,
		probeMsg, allowMark, probeLeak},
	{"a probe reason as a Normal Event", "Pod", "Normal", "Unhealthy",
		probeMsg, allowMark, probeLeak},
	{"a probe reason in quotes", "Pod", "Warning", `"Unhealthy"`,
		probeMsg, allowMark, probeLeak},
	{"a probe reason in quotes, ProbeWarning", "Pod", "Warning", `"ProbeWarning"`,
		probeMsg, allowMark, probeLeak},
	{"a probe reason and a space", "Pod", "Warning", "Unhealthy ",
		probeMsg, allowMark, probeLeak},
	{"a probe reason and a space in quotes", "Pod", "Warning", `"Unhealthy "`,
		probeMsg, allowMark, probeLeak},
	{"a probe reason in lower case", "Pod", "Warning", "unhealthy",
		probeMsg, allowMark, probeLeak},
	{"a probe reason and a backslash", "Pod", "Warning", "Unhealthy\x5c",
		probeMsg, allowMark, probeLeak},
	{"a probe reason and a control character", "Pod", "Warning", "Unhealthy\x01",
		probeMsg, allowMark, probeLeak},
	{"a probe reason and a tab", "Pod", "Warning", "Unhealthy\x09",
		probeMsg, allowMark, probeLeak},
	// The decoder takes the last pair of a key: a type that holds a second
	// reason sets the decoded reason. The line is not the line of a probe
	// Event, so the message gets the mark of the gate.
	{"a second reason Unhealthy in the type", "Pod", "Warning reason=Unhealthy", offListReason,
		probeMsg, allowMark, probeLeak},
	{"a second reason in quotes in the type", "Pod", `Warning reason="Unhealthy"`, offListReason,
		probeMsg, allowMark, probeLeak},
	// The stage.regex reads the reason only up to the first quote of the
	// line, so the text of a reason in the message does not count.
	{"a probe reason in quotes, and the text of a probe reason in the message", "Pod", "Warning", `"Unhealthy"`,
		"Liveness probe failed: x reason=Unhealthy y --pin Pin98x", allowMark, "Pin98x"},
	// The label needs the decoded reason too: the text of a probe reason in
	// a field before the reason does not count.
	{"the text of a probe reason in the kind, before an off-list reason", "Pod reason=Unhealthy", "Warning", offListReason,
		probeMsg, allowMark, probeLeak},
	// The decoded fields of a kept reason must be the fields of the writer
	// (the stage.match alloyShape): a type that holds a second reason of a
	// family, a field with a space, and a field that starts with a quote
	// and has no end quote (the decoder then reads the pairs in the text of
	// the message). Each such line gets the reason other, and its message
	// the mark of the gate.
	{"a probe Event whose type holds a second reason of a family", "Pod", "Warning reason=FailedMount", "Unhealthy",
		"Liveness probe failed: exec: check --pin Inj87", allowMark, "Inj87"},
	{"a reason of a family and a kind with a space", "Pod x", "Warning", "FailedMount",
		`MountVolume.SetUp failed for volume "data" Spc88`, allowMark, "Spc88"},
	{"a kind that starts with a quote, and the fields of a family in the message", `"Pod`, "Warning", offListReason,
		" reason=FailedMount type=Warning kind=Pod Quo89 x", allowMark, "Quo89"},
}

// redactLine is a line of a case: its name, the line, the line that Loki
// must get, and the value that must not reach Loki ("": none).
type redactLine struct{ name, line, want, leak string }

// alloyLineCases are cases whose line eventLine can build, but whose want
// it cannot: the reason holds a field msg in quotes. The stage that drops a
// message then drops all of the line after the first msg=". The line is not
// the line of a probe Event, so it gets the mark of the gate.
var alloyLineCases = []redactLine{
	// The CSI external-resizer reports VolumeResizeFailed on a claim with
	// the core/v1 recorder and the component "external-resizer <driver>",
	// and no host. Alloy writes a field with %s, so the space of the
	// component stands in the line with no quotes. That line
	// is not of the writer's form, so the gate drops its message: the named
	// cost. The counters decode the fields with stage.logfmt, so they still
	// count the reason.
	{"VolumeResizeFailed of the CSI external-resizer (the named cost)",
		resizerLine(`resize volume "pvc-1" by resizer "topolvm.io" failed: rpc error: code = Internal desc = no space`),
		resizerLine(allowMark), "no space"},
	{"a probe reason, the type and a message of its own",
		eventLine("Pod", "Warning", `Unhealthy type=Warning msg="x"`, probeMsg),
		`name=web-0 kind=Pod objectAPIversion=v1 objectRV=100 eventRV=200 reportingcontroller=kubelet sourcecomponent=kubelet sourcehost=node-1 reason=Unhealthy type=Warning msg="` + allowMark + `"`,
		probeLeak},
	// The writer leaves out an empty field, so a genuine probe Event can
	// come without a kind, a source host or a count. Each such line keeps
	// the mark of the probe Events.
	probeLineCase("a probe Event with no kind", "Unhealthy", "kind=Pod "),
	probeLineCase("a probe Event with no source host", "Unhealthy", "sourcehost=node-1 "),
	probeLineCase("a probe Event with no count", "Unhealthy", "count=1 "),
	probeLineCase("a probe warning with no count", "ProbeWarning", "count=1 "),
	probeLineCase("a probe Event with no kind, no source host and no count", "Unhealthy",
		"kind=Pod ", "sourcehost=node-1 ", "count=1 "),
	// The fields action and reportinginstance, which eventLine leaves out:
	// both, and each one alone.
	{"a probe Event with the fields action and reportinginstance",
		withInstance(withAction(eventLine("Pod", "Warning", "Unhealthy", probeMsg))),
		withInstance(withAction(eventLine("Pod", "Warning", "Unhealthy", "Liveness probe <message dropped>"))),
		probeLeak},
	{"a probe Event with the field action only",
		withAction(eventLine("Pod", "Warning", "Unhealthy", probeMsg)),
		withAction(eventLine("Pod", "Warning", "Unhealthy", "Liveness probe <message dropped>")),
		probeLeak},
	{"a probe Event with the field reportinginstance only",
		withInstance(eventLine("Pod", "Warning", "Unhealthy", probeMsg)),
		withInstance(eventLine("Pod", "Warning", "Unhealthy", "Liveness probe <message dropped>")),
		probeLeak},
	// The count of the writer is a number, also a negative one.
	{"a probe Event with a negative count",
		strings.Replace(eventLine("Pod", "Warning", "Unhealthy", probeMsg), " count=1 ", " count=-1 ", 1),
		strings.Replace(eventLine("Pod", "Warning", "Unhealthy", "Liveness probe <message dropped>"), " count=1 ", " count=-1 ", 1),
		probeLeak},
	// An Event of a family keeps its message on each line of the writer:
	// with the fields action and reportinginstance, with no source host and
	// no count, and with a negative count.
	{"a family Event with the fields action and reportinginstance",
		withInstance(withAction(eventLogLine("FailedMount", keptMsg))),
		withInstance(withAction(eventLogLine("FailedMount", keptMsg))), ""},
	{"a family Event with no source host and no count",
		cutFields(eventLogLine("FailedMount", keptMsg), "sourcehost=node-1 ", "count=1 "),
		cutFields(eventLogLine("FailedMount", keptMsg), "sourcehost=node-1 ", "count=1 "), ""},
	{"a family Event with a negative count",
		strings.Replace(eventLogLine("FailedMount", keptMsg), " count=1 ", " count=-1 ", 1),
		strings.Replace(eventLogLine("FailedMount", keptMsg), " count=1 ", " count=-1 ", 1), ""},
}

// probeLineCase is the case of a probe Event with the reason, and with no
// field of fields (each a "key=value " text of eventLine).
func probeLineCase(name, reason string, fields ...string) redactLine {
	cut := func(line string) string {
		for _, f := range fields {
			if strings.Count(line, f) != 1 {
				panic("eventLine has the field " + strconv.Quote(f) + " not once")
			}
			line = strings.Replace(line, f, "", 1)
		}
		return line
	}
	return redactLine{name,
		cut(eventLine("Pod", "Warning", reason, probeMsg)),
		cut(eventLine("Pod", "Warning", reason, "Liveness probe <message dropped>")),
		probeLeak}
}

// keptMsg is a message of a family with no credential form: it passes the
// stages unchanged.
const keptMsg = `MountVolume.SetUp failed for volume "data" : configmap Kept99 not found`

// cutFields returns line with no field of fields (each a "key=value " text
// of eventLine).
func cutFields(line string, fields ...string) string {
	for _, f := range fields {
		if strings.Count(line, f) != 1 {
			panic("the line has the field " + strconv.Quote(f) + " not once")
		}
		line = strings.Replace(line, f, "", 1)
	}
	return line
}

// withAction returns the line of eventLine with the field action after the
// kind, and withInstance the line with the field reportinginstance after
// eventRV: the places of the writer.
func withAction(line string) string {
	return strings.Replace(line, "kind=Pod ", "kind=Pod action=Killing ", 1)
}

func withInstance(line string) string {
	return strings.Replace(line, "eventRV=200 ", "eventRV=200 reportinginstance=node-1 ", 1)
}

// eventProducer holds the fields that a writer of Events sets in each of its
// Events. Alloy writes them between eventRV and the reason, and leaves out
// an empty field. client-go (v0.36) has two recorders. The core/v1 recorder
// (tools/record/event.go) sets the source (sourcecomponent and sourcehost),
// reportingcontroller to the component, reportinginstance to the host, and
// the count 1. The events/v1 recorder (tools/events) sets
// reportingcontroller to the name of the controller, reportinginstance to
// that name, "-" and the host name, and the action of each call. It sets no
// source. A core/v1 client reads its deprecated count, which is 0, so the
// line has no count (pkg/apis/events/v1/conversion.go of Kubernetes).
type eventProducer struct {
	// instance, controller, component and host are the fields
	// reportinginstance, reportingcontroller, sourcecomponent and
	// sourcehost.
	instance, controller, component, host string
	// count is true when the line has the field count=1.
	count bool
}

// The producers of the Events of the families. The file references are of
// the Kubernetes v1.36.0 source.
var (
	// The kubelet: the core/v1 recorder with the component kubelet and the
	// node name as the host (cmd/kubelet/app/server.go:592).
	kubeletProducer = eventProducer{instance: "node-1", controller: "kubelet", component: "kubelet", host: "node-1", count: true}
	// The scheduler: the events/v1 recorder when the apiserver serves
	// events.k8s.io/v1 (cmd/kube-scheduler/app/options/options.go:320). Its
	// name is the name of the profile, default-scheduler.
	schedulerProducer = eventProducer{instance: "default-scheduler-cp-0", controller: "default-scheduler"}
	// The scheduler when the apiserver does not serve events.k8s.io/v1: the
	// core/v1 recorder with the component default-scheduler and no host.
	schedulerCoreProducer = eventProducer{controller: "default-scheduler", component: "default-scheduler", count: true}
	// The attach-detach controller: the core/v1 recorder with no host
	// (pkg/controller/volume/attachdetach/attach_detach_controller.go:153).
	attachDetachProducer = eventProducer{controller: "attachdetach-controller", component: "attachdetach-controller", count: true}
	// The persistent volume controller: no host
	// (pkg/controller/volume/persistentvolume/pv_controller_base.go:78).
	persistentVolumeProducer = eventProducer{controller: "persistentvolume-controller", component: "persistentvolume-controller", count: true}
	// The expand controller of an in-tree volume: no host
	// (pkg/controller/volume/expand/expand_controller.go:127).
	expandProducer = eventProducer{controller: "volume_expand", component: "volume_expand", count: true}
	// A CSI external provisioner (sig-storage-lib-external-provisioner): the
	// core/v1 recorder with the component <provisioner>_<host name>_<UUID>
	// and no host.
	csiProvisionerProducer = eventProducer{controller: csiProvisionerComponent, component: csiProvisionerComponent, count: true}
)

const csiProvisionerComponent = "topolvm.io_topolvm-controller-7f9c8d6b5-x2k4p_3f2a9c1e-4b5d-4e5f-8a9b-0c1d2e3f4a5b"

// producerLine is the line that Alloy writes for an Event of the producer p
// with the action ("": none), about the object of the kind with the name.
// It leaves out each empty field, as Alloy does.
func producerLine(p eventProducer, action, kind, name, typ, reason, msg string) string {
	var b strings.Builder
	for _, f := range [][2]string{
		{"name", name}, {"kind", kind}, {"action", action},
		{"objectAPIversion", "v1"}, {"objectRV", "100"}, {"eventRV", "200"},
		{"reportinginstance", p.instance}, {"reportingcontroller", p.controller},
		{"sourcecomponent", p.component}, {"sourcehost", p.host},
		{"reason", reason}, {"type", typ},
	} {
		if f[1] != "" {
			b.WriteString(f[0] + "=" + f[1] + " ")
		}
	}
	if p.count {
		b.WriteString("count=1 ")
	}
	return b.String() + "msg=" + strconv.Quote(msg)
}

// alloyProducerCases are Events of each family with the fields of each of
// its producers (eventProducer), and with the action of the call when the
// producer writes one. The allow-list keeps each message, and the second
// layer does not change it. eventLine writes the fields of the kubelet for
// each Event, so only these cases have the fields of another producer: a
// writer shape that knows only the fields of the kubelet drops their
// messages.
var alloyProducerCases = []struct {
	name                                string
	p                                   eventProducer
	action, kind, obj, typ, reason, msg string
}{
	// The action of the scheduler: pkg/scheduler/schedule_one.go:1289 and
	// pkg/scheduler/framework/preemption/executor.go:157.
	{"FailedScheduling of the scheduler", schedulerProducer, "Scheduling", "Pod", "web-0", "Warning", "FailedScheduling",
		"0/3 nodes are available: 3 Insufficient cpu. preemption: 0/3 nodes are available: 3 No preemption victims found for incoming pod."},
	{"FailedScheduling of the scheduler with the core/v1 recorder", schedulerCoreProducer, "", "Pod", "web-0", "Warning", "FailedScheduling",
		"0/3 nodes are available: 3 node(s) didn't match Pod's node affinity/selector. preemption: 0/3 nodes are available: 3 Preemption is not helpful for scheduling."},
	{"Preempted of the scheduler", schedulerProducer, "Preempting", "Pod", "web-0", "Normal", "Preempted",
		"Preempted by pod 3f2a9c1e-4b5d-4e5f-8a9b-0c1d2e3f4a5b on node node-2"},
	{"Evicted of the kubelet", kubeletProducer, "", "Pod", "web-0", "Warning", "Evicted",
		"The node was low on resource: memory. Threshold quantity: 100Mi, available: 91036Ki. Container app was using 1234567Ki, request is 0, has larger consumption of memory."},
	{"FailedMount of the kubelet", kubeletProducer, "", "Pod", "web-0", "Warning", "FailedMount", keptMsg},
	{"FailedMapVolume of the kubelet", kubeletProducer, "", "Pod", "web-0", "Warning", "FailedMapVolume",
		`MapVolume.MapPodDevice failed for volume "pvc-1" : rpc error: code = Internal desc = device not found`},
	{"FailedAttachVolume of the attach-detach controller", attachDetachProducer, "", "Pod", "web-0", "Warning", "FailedAttachVolume",
		`Multi-Attach error for volume "pvc-1" Volume is already exclusively attached to one node and can't be attached to another`},
	{"FailedAttachVolume of the kubelet", kubeletProducer, "", "Pod", "web-0", "Warning", "FailedAttachVolume",
		`AttachVolume.Attach failed for volume "pvc-1" : rpc error: code = DeadlineExceeded desc = context deadline exceeded`},
	{"FailedCreatePodSandBox of the kubelet", kubeletProducer, "", "Pod", "web-0", "Warning", "FailedCreatePodSandBox",
		"Failed to create pod sandbox: rpc error: code = Unknown desc = failed to create containerd task: context deadline exceeded"},
	{"FailedKillPod of the kubelet", kubeletProducer, "", "Pod", "web-0", "Warning", "FailedKillPod",
		`error killing pod: failed to "KillPodSandbox" for "web-0" with KillPodSandboxError: "rpc error: code = DeadlineExceeded desc = context deadline exceeded"`},
	{"ProvisioningFailed of the persistent volume controller", persistentVolumeProducer, "", "PersistentVolumeClaim", "data-web-0", "Warning", "ProvisioningFailed",
		`storageclass.storage.k8s.io "fast" not found`},
	{"ProvisioningFailed of a CSI external provisioner", csiProvisionerProducer, "", "PersistentVolumeClaim", "data-web-0", "Warning", "ProvisioningFailed",
		`failed to provision volume with StorageClass "topolvm-nvme": rpc error: code = ResourceExhausted desc = no enough space left on VG: free=1234, requested=5678`},
	// The kubelet writes VolumeResizeFailed on a Pod, the expand controller
	// on a claim (pkg/volume/util/operationexecutor/operation_generator.go
	// lines 1914, 1595 and 1640).
	{"VolumeResizeFailed of the kubelet", kubeletProducer, "", "Pod", "web-0", "Warning", "VolumeResizeFailed",
		`MountVolume.NodeExpandVolume failed for volume "pvc-1" : resize2fs: Device or resource busy`},
	{"VolumeResizeFailed of the expand controller", expandProducer, "", "PersistentVolumeClaim", "data-web-0", "Warning", "VolumeResizeFailed",
		`error expanding volume "default/data-web-0" of plugin "kubernetes.io/portworx-volume": rpc error: code = Unavailable`},
}

// redactLines returns the lines of alloyRedactCases, of each such case (but
// a probe case) with the reason offListReason, of alloyGateCases, of
// alloyProducerCases and of alloyLineCases.
func redactLines() []redactLine {
	var out []redactLine
	for _, c := range alloyRedactCases {
		want := c.want
		if want == "" {
			want = c.msg
		}
		out = append(out, redactLine{c.name, eventLogLine(c.reason, c.msg), eventLogLine(c.reason, want), c.leak})
		if !slices.Contains(probeReasons, c.reason) {
			out = append(out, redactLine{c.name + ", with the reason " + offListReason,
				eventLogLine(offListReason, c.msg), eventLogLine(offListReason, allowMark), c.leak})
		}
	}
	for _, c := range alloyGateCases {
		want := c.want
		if want == "" {
			want = c.msg
		}
		out = append(out, redactLine{c.name, eventLine(c.kind, c.typ, c.reason, c.msg), eventLine(c.kind, c.typ, c.reason, want), c.leak})
	}
	for _, c := range alloyProducerCases {
		line := producerLine(c.p, c.action, c.kind, c.obj, c.typ, c.reason, c.msg)
		out = append(out, redactLine{c.name, line, line, ""})
	}
	return append(out, alloyLineCases...)
}

func TestAlloyEventsRedact(t *testing.T) {
	t.Parallel()
	values := readYAMLMap(t, filepath.Join(testutil.RepoRoot(t), alloyEventsAddon, "values.yaml"))
	content, _ := valueAt(values, "alloy", "configMap", "content")
	text, _ := content.(string)
	stages := alloyStages(t, text, `loki.process "events" {`)
	replaces := replaceStages(stages)
	if len(replaces) == 0 {
		t.Fatal(`loki.process "events" has no stage.replace: the Event messages go to Loki unchanged`)
	}
	lines := redactLines()

	t.Run("the replace text is a fixed mark", func(t *testing.T) {
		for _, s := range replaces {
			if s.repl == "" || strings.Contains(s.repl, "{{") {
				t.Errorf("stage.replace %s: the replace text %q must be a fixed mark that is not empty", s.expr, s.repl)
			}
		}
	})

	t.Run("each case gets its message", func(t *testing.T) {
		for _, l := range lines {
			got := redactEventLine(stages, noMutant, l.line)
			if got != l.want {
				t.Errorf("%s:\n got: %s\nwant: %s", l.name, got, l.want)
			}
			if l.leak != "" && strings.Contains(got, l.leak) {
				t.Errorf("%s: %q reaches Loki: %s", l.name, l.leak, got)
			}
		}
		for _, c := range alloyRedactCases {
			if strings.Contains(c.msg, `\`) && !strings.Contains(eventLogLine(c.reason, c.msg), `\\`) {
				t.Errorf("%s: the line must hold each backslash of the message doubled, as logfmt writes it", c.name)
			}
		}
		if len(bigMessage) < 9*1024 {
			t.Errorf("bigMessage has %d bytes, want 9 KiB or more", len(bigMessage))
		}
		// producerLine writes the fields in the order of eventLine.
		if got, want := producerLine(kubeletProducer, "", "Pod", "web-0", "Warning", "FailedMount", keptMsg), withInstance(eventLogLine("FailedMount", keptMsg)); got != want {
			t.Errorf("the line of the kubelet producer is\n %s\nwant the line of eventLine with the field reportinginstance\n %s", got, want)
		}
	})

	// A drop must not need the closing quote at the very end of the line. A
	// line that ends with a space or a newline gets the same message, and
	// its closing quote stays (stage.logfmt reads the line after the
	// replace stages). A message whose newlines have no escape gives away
	// no value either.
	t.Run("the drop holds at another end of the line", func(t *testing.T) {
		// A key word split by a newline with no escape (pass, a newline,
		// word) is a named residual: the writer escapes each newline, so
		// its lines never hold one. These cases keep the check of the leak.
		rawNewlineResidual := map[string]bool{
			"a newline in the word password, and a colon":             false,
			"sig, a newline and the next field (the cost of the key)": false,
		}
		for _, l := range lines {
			for _, end := range []string{" ", "\n"} {
				if got := redactEventLine(stages, noMutant, l.line+end); got != l.want+end {
					t.Errorf("%s, the line ends with %q:\n got: %q\nwant: %q", l.name, end, got, l.want+end)
				}
			}
			// A newline with no escape counts like its escape \n: the line
			// gets the same message, with each newline of it raw. A tail
			// that takes more text after a raw newline fails here too.
			v := strings.ReplaceAll(l.line, `\n`, "\n")
			if v == l.line {
				continue
			}
			got := redactEventLine(stages, noMutant, v)
			want := strings.ReplaceAll(l.want, `\n`, "\n")
			if _, ok := rawNewlineResidual[l.name]; ok {
				rawNewlineResidual[l.name] = true
			} else if got != want {
				t.Errorf("%s, the newlines have no escape:\n got: %q\nwant: %q", l.name, got, want)
			}
			if l.leak != "" && strings.Contains(got, l.leak) {
				t.Errorf("%s: %q reaches Loki when the newlines have no escape: %q", l.name, l.leak, got)
			}
		}
		for name, seen := range rawNewlineResidual {
			if !seen {
				t.Errorf("the residual %q names no case with a newline", name)
			}
		}
	})

	t.Run("each stage.replace is needed: without it, a case leaks", func(t *testing.T) {
		for i, s := range replaces {
			leaks := 0
			for _, l := range lines {
				if l.leak != "" && strings.Contains(redactEventLine(stages, alloyMutant{stage: i}, l.line), l.leak) {
					leaks++
				}
			}
			if leaks == 0 {
				t.Errorf("stage.replace %d (%s): no case leaks without it, so no case tests it", i+1, s.expr)
			}
		}
	})

	// A tab, a newline or a carriage return of the message between two
	// letters of a word: the line holds the escape \t, \n or \r there. Each
	// of the two stages of the credentials must find each word with such an
	// escape at each place in it, alone: the run skips the other stage.
	t.Run("an escape between two letters of a word of a credential", func(t *testing.T) {
		var cred []int
		for i, s := range replaces {
			if s.repl == credentialMark {
				cred = append(cred, i)
			}
		}
		if len(cred) != 2 {
			t.Fatalf("want two stage.replace with the mark %q (the key words, then the keys), got %d", credentialMark, len(cred))
		}
		want := eventLogLine("FailedMount", credentialMark)
		for _, c := range []struct {
			name        string
			stage, skip int
			words       []string
			after       string
		}{
			{"the stage of the key words", cred[0], cred[1], credentialKeyWords, " Gap5xyz"},
			{"the stage of the keys", cred[1], cred[0], credentialKeyParts, "=Gap5xyz"},
		} {
			for _, w := range c.words {
				for i := 1; i < len(w); i++ {
					for _, e := range []string{"\x09", "\x0a", "\x0d", `"`, "\x09\x0a", `"` + "\x0d", `""`, " \x09", "\x09 ", " \x0d ", "\x0a \x0d", "\x09 \x09 \x09", "  \x09"} {
						line := eventLogLine("FailedMount", "Error: config "+w[:i]+e+w[i:]+c.after)
						if got := redactEventLine(stages, alloyMutant{stage: c.skip}, line); got != want {
							t.Errorf("%s (stage.replace %d) does not find %q with %q after its letter %d:\n got: %s\nwant: %s", c.name, c.stage+1, w, e, i, got, want)
						}
					}
				}
			}
		}
	})

	// A mutant keeps the text of one capture group of one stage.
	t.Run("each capture group is needed: when it stays, a case leaks", func(t *testing.T) {
		for i, s := range replaces {
			for g := 1; g <= s.expr.NumSubexp(); g++ {
				leaks := 0
				for _, l := range lines {
					if l.leak != "" && strings.Contains(redactEventLine(stages, alloyMutant{stage: i, group: g}, l.line), l.leak) {
						leaks++
					}
				}
				if leaks == 0 {
					t.Errorf("stage.replace %d (%s), capture group %d: no case leaks when its text stays, so no case tests it", i+1, s.expr, g)
				}
			}
		}
	})
}

// alloyEventsStages is the list of the stages of loki.process "events" in
// their order (alloyStageList). Two stages of the same kind with the same
// selector or mark can change places and keep the list: the cases of
// TestAlloyEventsRedact read their effect.
var alloyEventsStages = []string{
	// Layer 1: the label reason as the counters set it.
	"stage.logfmt",
	"stage.labels",
	"stage.static_labels",
	"stage.match " + alloyCounterReasons[0], "  stage.labels",
	"stage.match " + alloyCounterReasons[1], "  stage.labels",
	"stage.match " + alloyCounterReasons[2], "  stage.labels",
	"stage.match " + alloyCounterReasons[3], "  stage.labels",
	// The line of a kept reason is the line of the writer, else the reason
	// other.
	"stage.match " + alloyShape, "  stage.regex", "  stage.labels",
	"stage.match " + alloyShapeReset, "  stage.static_labels",
	// The label probe_reason, the stage of the probe Events and the gate.
	"stage.match " + alloyProbeLabel, "  stage.regex", "  stage.labels",
	"stage.match " + alloyProbe, "  stage.replace <message dropped>",
	"stage.match " + alloyGate, "  stage.replace " + allowMark,
	// Layer 2: the key words, the keys with a word of a credential, the
	// characters that are not ASCII, the escapes and encodings.
	"stage.replace " + credentialMark,
	"stage.replace " + credentialMark,
	"stage.replace " + escapeMark,
	"stage.replace " + escapeMark,
	// The long tokens: the decision first, then the stages that replace a
	// part (the JSON Web Token, the user info, the long value after a key
	// word, the authority, the path after a port), so no "<redacted>" can
	// hide a long token from the decision; then the drop.
	"stage.regex",
	"stage.labels",
	"stage.replace <redacted>",
	"stage.replace <redacted>",
	"stage.replace <redacted>",
	"stage.replace <redacted>",
	"stage.replace <redacted>",
	"stage.match " + alloyTokenGate, "  stage.replace " + tokenMark,
	// The type other, and the labels that go to Loki.
	"stage.match " + alloyTypeBound, "  stage.static_labels",
	"stage.label_keep",
}

// alloyCountersStages is the list of the stages of loki.process "counters"
// in their order (alloyStageList).
var alloyCountersStages = []string{
	"stage.drop",
	"stage.logfmt",
	"stage.labels",
	"stage.static_labels",
	"stage.match " + alloyCounterReasons[0], "  stage.labels",
	"stage.match " + alloyCounterReasons[1], "  stage.labels",
	"stage.match " + alloyCounterReasons[2], "  stage.labels",
	"stage.match " + alloyCounterReasons[3], "  stage.labels",
	"stage.match " + alloyTypeBound, "  stage.static_labels",
	"stage.match " + alloyClusterNamespace, "  stage.static_labels",
	"stage.label_drop",
	"stage.metrics", "  metric.counter",
}

// The selectors of two more stage.match blocks: the drop of a message with
// a long token (loki.process "events"), and the namespace _cluster of an
// Event with no namespace (loki.process "counters").
const (
	alloyTokenGate        = `{job=~".+", token_free!="msg"}`
	alloyClusterNamespace = `{type=~".+", namespace=""}`
)

// alloyStageList returns each block in the block of the Alloy config text
// that starts with head, in their order: its kind, with two spaces before
// it for each block that holds it in the block of head, and then the
// selector of a stage.match or the mark of a stage.replace. It reads the
// selector and the mark from their attributes (alloyBody), so the text of
// a comment does not count.
func alloyStageList(t *testing.T, text, head string) []string {
	t.Helper()
	out, err := alloyStageListOf(text, head)
	if err != nil {
		t.Fatal(err)
	}
	return out
}

// alloyStageListOf returns the list of alloyStageList, or an error when the
// block is not once in text, when its blocks cannot be read, or when a stage
// holds an attribute that the run of the stages does not read.
func alloyStageListOf(text, head string) ([]string, error) {
	block, err := alloyOnlyBlock(text, head)
	if err != nil {
		return nil, err
	}
	heads, problems := alloyHeads(block)
	if len(problems) != 0 || len(heads) == 0 {
		return nil, fmt.Errorf("cannot read the blocks of %q: %v", head, problems)
	}
	var out []string
	for _, h := range heads[1:] {
		// A stage of a kind that the run of the stages reads holds only the
		// attributes that the run reads: a source changes what the stage
		// does, and the list does not show it.
		if kind, ok := strings.CutPrefix(h.kind, "stage."); ok {
			if _, known := alloyStageAttributes[kind]; known {
				if _, problems := alloyStageAttrs(kind, block[h.start:h.end+1]); len(problems) != 0 {
					return nil, fmt.Errorf("the list of the stages of %q cannot show this stage.%s: %s", head, kind, strings.Join(problems, "; "))
				}
			}
		}
		s := strings.Repeat("  ", h.depth-1) + h.kind
		attrs := alloyAttrTexts(block[h.start : h.end+1])
		switch h.kind {
		case "stage.match":
			if q := attrSelector.FindStringSubmatch(attrs["selector"]); q != nil {
				if sel, err := strconv.Unquote(q[1]); err == nil {
					s += " " + sel
				}
			}
		case "stage.replace":
			if r := attrReplace.FindStringSubmatch(attrs["replace"]); r != nil {
				s += " " + r[1]
			}
		}
		out = append(out, s)
	}
	return out, nil
}

// alloyEventsConfig returns the Alloy config of values.yaml.
func alloyEventsConfig(t *testing.T) string {
	t.Helper()
	values := readYAMLMap(t, filepath.Join(testutil.RepoRoot(t), alloyEventsAddon, "values.yaml"))
	content, _ := valueAt(values, "alloy", "configMap", "content")
	text, _ := content.(string)
	if text == "" {
		t.Fatal("values.yaml has no alloy.configMap.content")
	}
	return text
}

// TestAlloyEventsStageOrder pins the stages of each loki.process block: the
// kind of each stage in its order, the selector of each stage.match and the
// mark of each stage.replace. The other tests read stages by their kind and
// their selector: a new stage (a stage.label_drop of the label reason before
// the gate), a removed stage, or a stage in another place can change what
// Loki or the counter gets and still pass them.
func TestAlloyEventsStageOrder(t *testing.T) {
	t.Parallel()
	text := alloyEventsConfig(t)
	for _, c := range []struct {
		head string
		want []string
	}{
		{`loki.process "events" {`, alloyEventsStages},
		{`loki.process "counters" {`, alloyCountersStages},
	} {
		if got := alloyStageList(t, text, c.head); !slices.Equal(got, c.want) {
			t.Errorf("the stages of %s are\n %q\nwant\n %q\nChange the list with the stages, and the tests of the stages with it", c.head, got, c.want)
		}
	}
}

// TestAlloyEventsWriterShape checks that the stage.regex of the label
// writer_shape and the stage.regex of the label probe_reason read the same
// fields before the reason, in the same order, and the same count. Both
// are copies of the line that Alloy writes for an Event: a field that only
// one of them knows makes the other drop the message of each Event with
// that field.
func TestAlloyEventsWriterShape(t *testing.T) {
	t.Parallel()
	events := alloyBlock(alloyEventsConfig(t), `loki.process "events" {`)
	expr := regexp.MustCompile("expression\\s*=\\s*`([^`]*)`")
	field := regexp.MustCompile(`\(\?: ([A-Za-z]+)=`)
	fieldsOf := func(sel, group string) []string {
		for _, m := range alloyBlocks(events, "stage.match {") {
			if matchSelector(m.text) != sel {
				continue
			}
			e := expr.FindStringSubmatch(alloyBlock(m.text, "stage.regex {"))
			if e == nil || !strings.HasPrefix(e[1], `\Aname=`) || !strings.Contains(e[1], group) {
				t.Fatalf("the stage.match %s has no stage.regex that reads the line from name= with %s", sel, group)
			}
			var out []string
			for _, f := range field.FindAllStringSubmatch(e[1], -1) {
				out = append(out, f[1])
			}
			if !strings.Contains(e[1], `(?: count=-?[0-9]+)?`) {
				t.Errorf("the stage.regex of %s does not read a count of digits with an optional minus", sel)
			}
			return out
		}
		t.Fatalf("no stage.match %s", sel)
		return nil
	}
	shape, probe := fieldsOf(alloyShape, "(?P<writer_shape>msg)"), fieldsOf(alloyProbeLabel, "(?P<probe_reason>")
	if len(shape) < 9 || !slices.Equal(shape, probe) {
		t.Errorf("the fields of the writer shape are\n %q\nand of the probe label\n %q\nwant the same list", shape, probe)
	}
}

// TestAlloyEventsCommentedBlock puts an unchanged copy of loki.process
// "events" in a comment before the block, and a source on the stage.replace
// of the live gate. Alloy skips the copy and runs the live block: the gate
// then reads the extracted reason, and the message of an Event that is not
// on the allow-list reaches Loki. The stage tests must read the live block,
// so the gate that they find holds the source and the run of the stages
// refuses it. A second live copy of the block counts twice, and the stage
// tests then fail.
func TestAlloyEventsCommentedBlock(t *testing.T) {
	t.Parallel()
	text := alloyEventsConfig(t)
	const head, replace = `loki.process "events" {`, "stage.replace {"
	events := alloyBlock(text, head)
	gateOf := func(block string) string {
		for _, m := range alloyBlocks(block, "stage.match {") {
			if matchSelector(m.text) == alloyGate {
				return alloyBlock(m.text, replace)
			}
		}
		return ""
	}
	gate := gateOf(events)
	if gate == "" || strings.Count(events, gate) != 1 || strings.Contains(events, "*/") {
		t.Fatalf("%s has no single stage.replace in the stage.match %s, or holds */", head, alloyGate)
	}
	live := strings.Replace(events, gate, strings.Replace(gate, replace, replace+"\n  source = \"reason\"", 1), 1)
	for _, c := range []struct{ name, copy string }{
		{"a block comment", "/*\n" + events + "\n*/\n"},
		{"a line comment on each line", "// " + strings.ReplaceAll(events, "\n", "\n// ") + "\n"},
		// A raw string of another block that holds the head: no block.
		{"a raw string that holds the head", "local.file \"note\" {\n  filename = `" + head + " }`\n}\n"},
	} {
		mutated := strings.Replace(text, events, c.copy+live, 1)
		if n := len(alloyHeadStarts(mutated, head)); n != 1 {
			t.Errorf("%s: the head is %d times outside comments and strings, want 1", c.name, n)
		}
		if got, err := alloyOnlyBlock(mutated, head); err != nil || got != live {
			t.Errorf("%s: the stage tests do not read the live block (%v):\n%s", c.name, err, got)
		}
		if got := alloyBlock(mutated, head); got != live {
			t.Errorf("%s: alloyBlock reads the copy in the comment, not the live block:\n%s", c.name, got)
		}
		// The text of the block, not only the count: a search that starts in
		// the comment finds one block too, from the copy's head to the end
		// of the live block.
		if bs := alloyBlocks(mutated, head); len(bs) != 1 || bs[0].text != live {
			t.Errorf("%s: alloyBlocks finds %d blocks, want the live block only", c.name, len(bs))
		}
		if _, err := alloyStageListOf(mutated, head); err == nil {
			t.Errorf("%s: the list of the stages accepts the gate with a source", c.name)
		}
		found := gateOf(alloyBlock(mutated, head))
		if _, problems := alloyStageAttrs("replace", found); !strings.Contains(found, "source") || len(problems) == 0 {
			t.Errorf("%s: the run of the stages accepts the gate that it finds:\n%s", c.name, found)
		}
	}
	// A brace in a comment or in a string of a block does not count.
	const braces = "a {\n  // }\n  /* } */\n  b = \"}\"\n  c = `}`\n}"
	if got := alloyBlock(braces+"\nd {\n}", "a {"); got != braces {
		t.Errorf("alloyBlock counts a brace in a comment or a string:\n%s", got)
	}
	// A head with a line break before its brace is the head of the block.
	split := strings.Replace(events, head, `loki.process "events"`+"\n"+`{`, 1)
	if got, err := alloyOnlyBlock(strings.Replace(text, events, split, 1), head); err != nil || got != split {
		t.Errorf("a head with a line break before its brace: the stage tests do not read the block (%v)", err)
	}
	twice := strings.Replace(text, events, events+"\n"+events, 1)
	if _, err := alloyOnlyBlock(twice, head); err == nil {
		t.Error("a second live copy of the block: the stage tests read the first copy, want a failure")
	}
}

// TestAlloyEventsStageMutants changes the stages of loki.process "events"
// as a mutant of values.yaml can: a stage before the gate that drops the
// label reason or keeps only a label that is not there, and the stage that
// sets the reason other after the gate. In real Alloy, each such mutant lets
// the message of an Event that is not on the allow-list reach Loki. Each
// must change the list of TestAlloyEventsStageOrder, and the run of the
// stages must let the value of such an Event through too: else the run
// skips a stage that Alloy runs.
func TestAlloyEventsStageMutants(t *testing.T) {
	t.Parallel()
	text := alloyEventsConfig(t)
	const head = `loki.process "events" {`
	events := alloyBlock(text, head)
	gate := alloyBlockAt{at: -1}
	for _, m := range alloyBlocks(events, "stage.match {") {
		if matchSelector(m.text) == alloyGate {
			gate = m
		}
	}
	other := alloyBlock(events, "stage.static_labels {")
	if gate.at < 0 || !strings.Contains(other, reasonOther) || strings.Index(events, other) > gate.at {
		t.Fatalf("%s has no stage.match %s after a stage.static_labels of the reason other", head, alloyGate)
	}
	line := eventLine("Pod", "Warning", offListReason, offListMsg)
	if got := redactEventLine(alloyStages(t, text, head), noMutant, line); strings.Contains(got, offListLeak) {
		t.Fatalf("the config lets %q reach Loki: %s", offListLeak, got)
	}
	before, after := events[:gate.at], events[gate.at:]
	end := gate.at + len(gate.text)
	for _, m := range []struct{ name, events string }{
		{"a stage.label_drop of the label reason before the gate",
			before + "stage.label_drop {\n    values = [\"reason\"]\n  }\n  " + after},
		{"a stage.label_keep of the label msg only before the gate",
			before + "stage.label_keep {\n    values = [\"msg\"]\n  }\n  " + after},
		{"the stage.static_labels of the reason other after the gate",
			strings.Replace(events[:end], other, "", 1) + "\n  " + other + events[end:]},
	} {
		mutated := strings.Replace(text, events, m.events, 1)
		if slices.Equal(alloyStageList(t, mutated, head), alloyEventsStages) {
			t.Errorf("mutant %q: the list of the stages does not change", m.name)
		}
		if got := redactEventLine(alloyStages(t, mutated, head), noMutant, line); !strings.Contains(got, offListLeak) {
			t.Errorf("mutant %q: the run of the stages still drops the message, but Alloy lets it through:\n%s", m.name, got)
		}
	}
}

// TestAlloyEventsStageAttributes changes the attributes of the stage.replace
// of the gate as a mutant of values.yaml can. In real Alloy, a source makes
// that stage read the extracted reason, not the line: the gate then does
// not change the message of an Event that is not on the allow-list, and the
// message reaches Loki. The run of the stages does not read a source, so it
// must refuse the stage, also when a comment before the source holds the
// text "stage.". The text of a comment must not count as an attribute, and
// must not change the expression that the run reads.
func TestAlloyEventsStageAttributes(t *testing.T) {
	t.Parallel()
	events := alloyBlock(alloyEventsConfig(t), `loki.process "events" {`)
	const head = "stage.replace {"
	gate := ""
	for _, m := range alloyBlocks(events, "stage.match {") {
		if matchSelector(m.text) == alloyGate {
			gate = alloyBlock(m.text, head)
		}
	}
	attrs, problems := alloyStageAttrs("replace", gate)
	if gate == "" || len(problems) != 0 {
		t.Fatalf("no stage.replace in the stage.match %s that the run reads: %v\n%s", alloyGate, problems, gate)
	}
	for _, m := range []struct {
		name, insert string
		refused      bool
	}{
		{"a source after a line comment with the text stage.",
			"\n  // stage.replace reads an extracted field\n  source = \"reason\"", true},
		{"a source after a block comment with the text stage.",
			"\n  /* stage.x */\n  source = \"reason\"", true},
		{"a source", "\n  source = \"reason\"", true},
		{"a source on the line of a block comment", "\n  /* stage.x */ source = \"reason\"", true},
		{"an action", "\n  action = \"drop\"", true},
		{"a second expression", "\n  expression = `x`", true},
		{"a block in the stage", "\n  stage.labels {\n    values = { \"reason\" = \"\" }\n  }", true},
		{"a source in a line comment", "\n  // source = \"reason\"", false},
		{"a source and an expression in a block comment", "\n  /* source = \"reason\"\n  expression = `x` */", false},
	} {
		mutated := strings.Replace(gate, head, head+m.insert, 1)
		got, problems := alloyStageAttrs("replace", mutated)
		switch {
		case m.refused && len(problems) == 0:
			t.Errorf("mutant %q: the run of the stages accepts the stage:\n%s", m.name, mutated)
		case !m.refused && len(problems) != 0:
			t.Errorf("%q: the run of the stages refuses the stage: %v\n%s", m.name, problems, mutated)
		case !m.refused && strings.TrimSpace(got["expression"]) != strings.TrimSpace(attrs["expression"]):
			t.Errorf("%q: the run reads the expression %q, want %q", m.name, got["expression"], attrs["expression"])
		}
	}
}
