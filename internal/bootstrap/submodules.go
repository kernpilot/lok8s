package bootstrap

// submodules.go: the check of the submodules that the render reads (bash:
// bootstrap::_check_submodules, bootstrap::_render_reads).

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"

	"github.com/kernpilot/lok8s/internal/submodules"
	"github.com/kernpilot/lok8s/internal/ui"
	"gopkg.in/yaml.v3"
)

// kindClusterDriver is the driver kind of a local kind cluster (a spec of
// kind Lo). Its dev loop renders the submodules as they are on disk on
// purpose, so the check only warns there.
const kindClusterDriver = "lo"

// Preflight checks the submodules that the selected entries read, before
// the driver step: `lo provision` and `lo up` call it before the gate and
// the driver (provision.Hooks.Preflight), and `lo bootstrap` calls it before
// the export of the driver. It plans the entries as apply does, without a
// line. A planning error (the entry list, an entry that does not parse or
// whose directory is not there, an --only value that names no entry) stops
// the run here, before the driver step: Preflight plans again with the
// lines, so the run prints the error as the apply prints it (rc 1, and rc 2
// in a dry run), and
// --allow-unpinned-submodules does not change that. The checks of the graph
// (names, dependsOn, cycles) stay with the apply: they do not change which
// entries the check reads. After a Preflight, Apply of the same Engine does
// not check the submodules again.
func (e *Engine) Preflight(ctx context.Context, domain, clusterYAML string) error {
	return e.remapDryRunExit(e.preflight(ctx, domain, clusterYAML))
}

func (e *Engine) preflight(ctx context.Context, domain, clusterYAML string) error {
	kind := specDriverOrEmpty(clusterYAML)
	nodes, err := e.plan(io.Discard, domain, kind, clusterYAML)
	if err != nil {
		if _, again := e.plan(e.stderr(), domain, kind, clusterYAML); again != nil {
			return again
		}
		// The second plan passed, and the first printed nothing.
		return e.errorf("bootstrap: the plan of the entries failed, so lo stops before the driver step")
	}
	e.submodulesChecked = true
	if len(nodes) == 0 {
		return nil
	}
	return e.checkSubmodules(ctx, e.stderr(), kind, nodes)
}

// plan parses the entries and applies --only, as apply does, with its
// lines to w and no write: a framework addon is read where the project
// holds it, or in the temporary copy of the binary, and is not ejected. An
// entry whose directory is not there is an error, as in apply.
func (e *Engine) plan(w io.Writer, domain, kind, clusterYAML string) ([]*node, error) {
	entries, err := ResolveEntries(clusterYAML, kind)
	if err != nil {
		return nil, err
	}
	var nodes []*node
	for _, entry := range entries {
		if entry == "" {
			continue
		}
		parsed, err := ParseEntry(e.Paths, w, domain, entry)
		if err != nil {
			return nil, err
		}
		if info, err := os.Stat(parsed.Dir); err != nil || !info.IsDir() {
			ui.ErrorTo(w, "bootstrap: addon not found: %s (resolved to %s)", entry, parsed.Dir)
			return nil, ui.Handled(fmt.Errorf("bootstrap: addon not found: %s (resolved to %s)", entry, parsed.Dir))
		}
		nodes = append(nodes, &node{entry: parsed, deps: map[int]bool{}})
	}
	if len(e.Options.Only) > 0 && len(nodes) > 0 {
		if nodes, err = selectOnly(w, nodes, e.Options.Only); err != nil {
			return nil, err
		}
	}
	return nodes, nil
}

// checkSubmodules runs the check of internal/submodules once per run, before
// anything renders or writes, for the submodules that the render of nodes
// reads (renderReads). A submodule that is not at the commit that the
// project pins, or that has changes, gets one line. On a cluster that is
// not a kind cluster the lines are [error] lines and the run stops before
// the render (an error: rc 1, and rc 2 in a dry run, never the "differs"
// rc 1 of a dry run), unless --allow-unpinned-submodules is given: then,
// and on a kind cluster, they are [warn] lines and the run goes on. A git
// that fails or is not found stops the run in the same way. A project that
// is not in a git checkout, or that has no .gitmodules on a host without
// git, gets no check and no line. When renderReads cannot read the scope
// fully, every submodule counts, and one [warn] line names the reason.
func (e *Engine) checkSubmodules(ctx context.Context, stderr io.Writer, kind string, nodes []*node) error {
	res := submodules.Check(ctx, e.Runner, e.Paths.Base)
	if err := ctx.Err(); err != nil {
		return err
	}
	if !res.Checked {
		return nil
	}
	stop := kind != kindClusterDriver && !e.Options.AllowUnpinnedSubmodules
	if res.GitRC != 0 {
		why := gitFailure(res)
		if stop {
			return e.errorf("bootstrap: lo cannot check the submodules (%s), so it stops before the render. To render them as they are on disk, pass --allow-unpinned-submodules", why)
		}
		ui.WarnTo(stderr, "bootstrap: lo cannot check the submodules (%s)", why)
		return nil
	}
	if len(res.Off) == 0 {
		return nil
	}
	offs := res.Off
	if reads, why := renderReads(res.Dir, e.Paths.Base, nodes); why != "" {
		ui.WarnTo(stderr, "bootstrap: lo cannot tell which submodules the render reads (%s), so it checks every submodule", why)
	} else {
		offs = submodules.InScope(res.Off, res.Dir, reads)
	}
	if len(offs) == 0 {
		return nil
	}
	for _, o := range offs {
		if stop {
			ui.ErrorTo(stderr, "bootstrap: submodule %s: %s", submodules.Printable(o.Path), o.States())
		} else {
			ui.WarnTo(stderr, "bootstrap: submodule %s: %s", submodules.Printable(o.Path), o.States())
		}
	}
	if stop {
		return e.errorf("bootstrap: %d submodule(s) that the render reads are not at the commit that the project pins, or have changes, so lo stops before the render. Check out the pinned commits (git submodule update --init --recursive; for a staged gitlink, git restore --staged <path> first), or pass --allow-unpinned-submodules", len(offs))
	}
	why := "--allow-unpinned-submodules"
	if kind == kindClusterDriver {
		why = "a kind cluster"
	}
	ui.WarnTo(stderr, "bootstrap: lo renders these submodules as they are on disk (%s)", why)
	return nil
}

// gitFailure is the text of a failed git call: "git exited <rc>", and the
// first line of its stderr when it printed one.
func gitFailure(res submodules.Result) string {
	if res.GitErr == "" {
		return "git exited " + strconv.Itoa(res.GitRC)
	}
	return "git exited " + strconv.Itoa(res.GitRC) + ": " + res.GitErr
}

// The reasons of renderReads: the forms of the render that the walk does
// not read fully (bash: the same texts in bootstrap::_read_reason calls).
const (
	reasonLink    = "a symbolic link"
	reasonYAML    = "a YAML anchor, alias or custom tag"
	reasonFileURL = "a file:// reference"
	reasonInline  = "an inline generator, transformer or validator"
	reasonCfgDir  = "a generator, transformer or validator folder"
	reasonCharts  = "a Helm chart in the default charts folder"
	reasonParse   = "a YAML file that lo cannot parse"
)

// renderReads lists what the render of nodes reads inside the project
// directory project (a physical path). base is the project directory as lo
// got it, the base of the paths of the entries. It reads only, and only
// YAML:
//
//   - the directory of each entry, whole, and its valueFiles;
//   - for each directory on the way: when it has a kustomization file
//     (kustomization.yaml, kustomization.yml or Kustomization), the
//     directory and each path that a string value of that file names
//     (relative to the directory, or absolute; for "key=path", the part
//     after the first "=" too). A directory that a value names is read in
//     the same way. A directory without a kustomization file is read whole;
//   - each file that the generators, transformers or validators of a
//     kustomization name (a generator configuration, such as the chart.yaml
//     of a chart): each path that a string value of that file names,
//     relative to the file's directory or to the kustomization directory.
//
// A remote reference (a URL, a git or GitHub reference), a path that does
// not exist and a path outside the project are left out. A string value
// that only looks like a path (a name that is also a directory) adds a read
// too: the scope errs on the side of the check.
//
// This is a model of what kustomize and khelm read, not the render. For
// each form that the model does not read fully, the walk records a reason,
// and why is the first reason in byte order of "<file><TAB><form>"
// ("<form> in <file>", the file relative to project): then the caller
// checks every submodule. The forms:
//
//   - a path through a symbolic link inside the project: an entry
//     directory, a valueFiles file, a kustomization file, a generator
//     configuration, or a path that a value names (reasonLink);
//   - a YAML anchor, an alias or a custom tag ("!name") in a kustomization
//     or a generator configuration (reasonYAML);
//   - a kustomization or a generator configuration that does not parse as
//     YAML (reasonParse);
//   - the text "file://" in a kustomization, a generator configuration, or
//     a Chart.yaml or requirements.yaml in a directory that the render
//     reads whole: a local chart dependency (reasonFileURL);
//   - an item of generators, transformers or validators that is not a
//     one-line string: an inline configuration (reasonInline);
//   - an item of those lists that names a directory (reasonCfgDir);
//   - helmCharts with no helmGlobals.chartHome, or a
//     HelmChartInflationGenerator configuration with no chartHome: the
//     chart is in the default charts folder (reasonCharts).
func renderReads(project, base string, nodes []*node) (reads submodules.Reads, why string) {
	w := &readWalker{project: project, seen: map[string]bool{}}
	if abs, err := filepath.Abs(base); err == nil {
		w.base = abs
	}
	for _, nd := range nodes {
		if dir, info := w.resolve(w.start(nd.entry.Dir)); dir != "" && info.IsDir() {
			w.reads.Dirs = append(w.reads.Dirs, dir)
			w.enqueue(dir)
		}
	}
	for _, nd := range nodes {
		for _, f := range nd.entry.ValueFiles {
			if p, _ := w.resolve(w.start(f)); p != "" {
				w.reads.Paths = append(w.reads.Paths, p)
			}
		}
	}
	for len(w.queue) > 0 {
		d := w.queue[0]
		w.queue = w.queue[1:]
		w.visit(d)
	}
	for _, f := range chartFiles(w.reads.Dirs) {
		if raw, err := os.ReadFile(f); err == nil && bytes.Contains(raw, []byte("file://")) {
			w.reason(reasonFileURL, f)
		}
	}
	if len(w.why) == 0 {
		return w.reads, ""
	}
	slices.Sort(w.why)
	i := strings.LastIndex(w.why[0], "\t")
	return w.reads, w.why[0][i+1:] + " in " + submodules.Printable(w.why[0][:i])
}

type readWalker struct {
	project string
	base    string
	reads   submodules.Reads
	seen    map[string]bool
	queue   []string
	// why holds a "<file><TAB><form>" for each reason.
	why []string
}

// reason records the form form at the path path (absolute; relative to the
// project in the text).
func (w *readWalker) reason(form, path string) {
	rel := path
	if within(path, w.project) {
		rel = strings.TrimPrefix(strings.TrimPrefix(path, w.project), "/")
		if rel == "" {
			rel = "."
		}
	}
	w.why = append(w.why, rel+"\t"+form)
}

// start is p, a path of an entry, absolute and cleaned, with the physical
// project directory in place of base when p is under base: so that the
// part of p inside the project is what resolve compares.
func (w *readWalker) start(p string) string {
	if p == "" {
		return ""
	}
	abs, err := filepath.Abs(p)
	if err != nil {
		return ""
	}
	if w.base != "" && within(abs, w.base) {
		return w.project + strings.TrimPrefix(abs, w.base)
	}
	return abs
}

// resolve returns the physical path of lex (absolute, cleaned without a
// look at the disk) and its file info: "" when lex does not exist or its
// target is outside the project. When the physical path is not lex, a
// symbolic link is on the way: a reason.
func (w *readWalker) resolve(lex string) (string, os.FileInfo) {
	if lex == "" {
		return "", nil
	}
	real, err := filepath.EvalSymlinks(lex)
	if err != nil || !within(real, w.project) {
		return "", nil
	}
	info, err := os.Stat(real)
	if err != nil {
		return "", nil
	}
	if real != lex {
		w.reason(reasonLink, lex)
	}
	return real, info
}

// within reports whether path is dir or inside it.
func within(path, dir string) bool {
	return path == dir || strings.HasPrefix(path, strings.TrimSuffix(dir, "/")+"/")
}

// chartFiles are the regular files named Chart.yaml or requirements.yaml
// in the directories dirs and below, each once. A .git entry is not
// entered, and a symbolic link is not followed.
func chartFiles(dirs []string) []string {
	seen := map[string]bool{}
	var out []string
	for _, d := range dirs {
		_ = filepath.WalkDir(d, func(p string, de fs.DirEntry, err error) error {
			switch {
			case err != nil:
				return nil
			case de.Name() == ".git" && p != d:
				if de.IsDir() {
					return filepath.SkipDir
				}
			case de.Type().IsRegular() && (de.Name() == "Chart.yaml" || de.Name() == "requirements.yaml") && !seen[p]:
				seen[p] = true
				out = append(out, p)
			}
			return nil
		})
	}
	return out
}

func (w *readWalker) enqueue(dir string) {
	if !w.seen[dir] {
		w.seen[dir] = true
		w.queue = append(w.queue, dir)
	}
}

// visit reads the directory d (physical, inside the project).
func (w *readWalker) visit(d string) {
	kfile := kustomizationFile(d)
	if kfile == "" {
		w.reads.Dirs = append(w.reads.Dirs, d)
		return
	}
	w.reads.Paths = append(w.reads.Paths, d)
	real, info := w.resolve(kfile)
	if real == "" || !info.Mode().IsRegular() {
		return
	}
	raw, err := os.ReadFile(real)
	if err != nil {
		return
	}
	docs := w.checkYAML(kfile, raw)
	if defaultChartHome(docs, "helmCharts") {
		w.reason(reasonCharts, kfile)
	}
	for _, s := range yamlStrings(docs) {
		w.add(d, s)
	}
	refs, inline := configRefs(docs)
	if inline {
		w.reason(reasonInline, kfile)
	}
	for _, s := range refs {
		for _, c := range candidates(s) {
			cfg := lexical(d, c)
			switch p, info := w.resolve(cfg); {
			case p == "":
			case info.IsDir():
				w.reason(reasonCfgDir, cfg)
			case info.Mode().IsRegular():
				w.scanConfig(p, cfg, d)
			}
		}
	}
}

// scanConfig reads the generator configuration file (physical path; lex is
// the path as the kustomization names it) and adds each path that one of
// its string values names, relative to the directory of lex or to the
// kustomization directory kdir.
func (w *readWalker) scanConfig(file, lex, kdir string) {
	raw, err := os.ReadFile(file)
	if err != nil {
		return
	}
	docs := w.checkYAML(lex, raw)
	if defaultChartHome(docs, "HelmChartInflationGenerator") {
		w.reason(reasonCharts, lex)
	}
	for _, s := range yamlStrings(docs) {
		w.add(filepath.Dir(lex), s)
		w.add(kdir, s)
	}
}

// checkYAML parses raw, the text of the YAML file file (as the walk names
// it), and returns its documents. It records the reasons of the file: the
// text "file://"; a text that does not parse; an anchor, an alias or a
// custom tag in its documents.
func (w *readWalker) checkYAML(file string, raw []byte) []*yaml.Node {
	if bytes.Contains(raw, []byte("file://")) {
		w.reason(reasonFileURL, file)
	}
	docs, ok := yamlDocs(raw)
	if !ok {
		w.reason(reasonParse, file)
	}
	if indirect(docs) {
		w.reason(reasonYAML, file)
	}
	return docs
}

// indirect reports whether a node of docs, a map key included (as yq
// '...' reads them), has an anchor, is an alias, or has a custom tag (a tag
// that starts with "!" but not with "!!").
func indirect(docs []*yaml.Node) bool {
	var walk func(n *yaml.Node) bool
	walk = func(n *yaml.Node) bool {
		if n.Anchor != "" || n.Kind == yaml.AliasNode ||
			(strings.HasPrefix(n.Tag, "!") && !strings.HasPrefix(n.Tag, "!!")) {
			return true
		}
		for _, c := range n.Content {
			if walk(c) {
				return true
			}
		}
		return false
	}
	for _, d := range docs {
		if walk(d) {
			return true
		}
	}
	return false
}

// defaultChartHome reports whether a document of docs uses the default
// charts folder of kustomize's Helm support. what is "helmCharts" for a
// kustomization (a non-empty helmCharts list and no helmGlobals.chartHome)
// or "HelmChartInflationGenerator" for a generator configuration (that
// kind and no chartHome). A chartHome counts when it is a string that is
// not empty. Only a document that is a map is read.
func defaultChartHome(docs []*yaml.Node, what string) bool {
	set := func(n *yaml.Node) bool {
		return n != nil && n.Kind == yaml.ScalarNode && n.ShortTag() == "!!str" && n.Value != ""
	}
	for _, d := range docs {
		if len(d.Content) == 0 || d.Content[0].Kind != yaml.MappingNode {
			continue
		}
		m := d.Content[0]
		if what == "helmCharts" {
			if l := mapValue(m, "helmCharts"); l != nil && l.Kind == yaml.SequenceNode && len(l.Content) > 0 &&
				!set(mapValue(mapValue(m, "helmGlobals"), "chartHome")) {
				return true
			}
			continue
		}
		if k := mapValue(m, "kind"); k != nil && k.Kind == yaml.ScalarNode && k.Value == what && !set(mapValue(m, "chartHome")) {
			return true
		}
	}
	return false
}

// mapValue is the value of the key key of the mapping m (nil when m is not
// a mapping or has no such key).
func mapValue(m *yaml.Node, key string) *yaml.Node {
	if m == nil || m.Kind != yaml.MappingNode {
		return nil
	}
	for i := 0; i+1 < len(m.Content); i += 2 {
		if m.Content[i].Value == key {
			return m.Content[i+1]
		}
	}
	return nil
}

// add adds the path that the string value s names, relative to base.
func (w *readWalker) add(base, s string) {
	for _, c := range candidates(s) {
		p, info := w.resolve(lexical(base, c))
		switch {
		case p == "":
		case info.IsDir():
			w.enqueue(p)
		default:
			w.reads.Paths = append(w.reads.Paths, p)
		}
	}
}

// candidates are the paths that a string value can name: the value, and
// for "key=path" the part after the first "=". A remote reference is not
// one.
func candidates(s string) []string {
	var out []string
	add := func(c string) {
		if c != "" && !strings.Contains(c, "://") && !strings.HasPrefix(c, "git@") && !strings.HasPrefix(c, "github.com/") {
			out = append(out, c)
		}
	}
	add(s)
	if _, after, ok := strings.Cut(s, "="); ok {
		add(after)
	}
	return out
}

// lexical is c relative to base, cleaned without a look at the disk
// (link/../x is x next to link, as kustomize reads it); an absolute c is
// cleaned only.
func lexical(base, c string) string {
	if filepath.IsAbs(c) {
		return filepath.Clean(c)
	}
	return filepath.Join(base, c)
}

// kustomizationFile is dir's kustomization file: the first of
// kustomization.yaml, kustomization.yml and Kustomization that is a
// regular file, "" when there is none.
func kustomizationFile(dir string) string {
	for _, name := range []string{"kustomization.yaml", "kustomization.yml", "Kustomization"} {
		path := filepath.Join(dir, name)
		if info, err := os.Stat(path); err == nil && info.Mode().IsRegular() {
			return path
		}
	}
	return ""
}

// yamlDocs parses each YAML document of raw. ok is false, and docs nil,
// when one does not parse (yq reads no value of such a file).
func yamlDocs(raw []byte) (docs []*yaml.Node, ok bool) {
	dec := yaml.NewDecoder(bytes.NewReader(raw))
	for {
		var doc yaml.Node
		err := dec.Decode(&doc)
		if errors.Is(err, io.EOF) {
			return docs, true
		}
		if err != nil {
			return nil, false
		}
		docs = append(docs, &doc)
	}
}

// yamlStrings are the string values of docs, in document order: every
// scalar with the tag !!str that is not a key of a map, is not empty and
// has no line break (bash: yq -r -N '.. | select(tag == "!!str")').
func yamlStrings(docs []*yaml.Node) []string {
	var out []string
	var walk func(n *yaml.Node)
	walk = func(n *yaml.Node) {
		switch n.Kind {
		case yaml.DocumentNode, yaml.SequenceNode:
			for _, c := range n.Content {
				walk(c)
			}
		case yaml.MappingNode:
			for i := 1; i < len(n.Content); i += 2 {
				walk(n.Content[i])
			}
		case yaml.ScalarNode:
			if n.ShortTag() == "!!str" && n.Value != "" && !strings.Contains(n.Value, "\n") {
				out = append(out, n.Value)
			}
		}
	}
	for _, d := range docs {
		walk(d)
	}
	return out
}

// configRefs are the one-line string items of the generators, transformers
// and validators lists of a kustomization: each one names a configuration
// file or folder. inline is true when one of those lists has another item
// (a configuration inline, a multi-line string, a map, a list, an alias or
// a value of another type); an empty string and a null are left out.
func configRefs(docs []*yaml.Node) (refs []string, inline bool) {
	for _, d := range docs {
		if len(d.Content) == 0 || d.Content[0].Kind != yaml.MappingNode {
			continue
		}
		m := d.Content[0]
		for _, field := range []string{"generators", "transformers", "validators"} {
			for i := 0; i+1 < len(m.Content); i += 2 {
				if m.Content[i].Value != field || m.Content[i+1].Kind != yaml.SequenceNode {
					continue
				}
				for _, item := range m.Content[i+1].Content {
					switch {
					case item.Kind == yaml.ScalarNode && item.ShortTag() == "!!null",
						item.Kind == yaml.ScalarNode && item.ShortTag() == "!!str" && item.Value == "":
					case item.Kind == yaml.ScalarNode && item.ShortTag() == "!!str" && !strings.Contains(item.Value, "\n"):
						refs = append(refs, item.Value)
					default:
						inline = true
					}
				}
			}
		}
	}
	return refs, inline
}
