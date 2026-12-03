package bootstrap

// submodules.go: the check of the submodules that the render reads (bash:
// bootstrap::_check_submodules, bootstrap::_render_reads).

import (
	"bytes"
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"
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
// the export of the driver. It plans the entries without a line (a
// planning error is the apply's to report: then the apply checks the
// submodules after its own plan). After a Preflight, Apply of the same
// Engine does not check the submodules again.
func (e *Engine) Preflight(ctx context.Context, domain, clusterYAML string) error {
	return e.remapDryRunExit(e.preflight(ctx, domain, clusterYAML))
}

func (e *Engine) preflight(ctx context.Context, domain, clusterYAML string) error {
	kind := specDriverOrEmpty(clusterYAML)
	nodes, ok := e.planQuietly(domain, kind, clusterYAML)
	if !ok {
		return nil
	}
	e.submodulesChecked = true
	if len(nodes) == 0 {
		return nil
	}
	return e.checkSubmodules(ctx, e.stderr(), kind, nodes)
}

// planQuietly parses the entries and applies --only, as apply does, with
// no line and no write: a framework addon is read where the project holds
// it, and is not ejected. ok is false on a planning error.
func (e *Engine) planQuietly(domain, kind, clusterYAML string) (nodes []*node, ok bool) {
	entries, err := ResolveEntries(clusterYAML, kind)
	if err != nil {
		return nil, false
	}
	for _, entry := range entries {
		if entry == "" {
			continue
		}
		parsed, err := ParseEntry(e.Paths, io.Discard, domain, entry)
		if err != nil {
			return nil, false
		}
		nodes = append(nodes, &node{entry: parsed, deps: map[int]bool{}})
	}
	if len(e.Options.Only) > 0 && len(nodes) > 0 {
		if nodes, err = selectOnly(io.Discard, nodes, e.Options.Only); err != nil {
			return nil, false
		}
	}
	return nodes, true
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
// is not in a git checkout, or has no .gitmodules, gets no check and no
// line.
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
	offs := submodules.InScope(res.Off, res.Dir, renderReads(res.Dir, nodes))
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

// renderReads lists what the render of nodes reads inside the project
// directory project (a physical path). It reads only, and only YAML:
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
func renderReads(project string, nodes []*node) submodules.Reads {
	w := &readWalker{project: project, seen: map[string]bool{}}
	for _, nd := range nodes {
		if dir, info := w.resolve(nd.entry.Dir); dir != "" && info.IsDir() {
			w.reads.Dirs = append(w.reads.Dirs, dir)
			w.enqueue(dir)
		}
		for _, f := range nd.entry.ValueFiles {
			if p, _ := w.resolve(f); p != "" {
				w.reads.Paths = append(w.reads.Paths, p)
			}
		}
	}
	for len(w.queue) > 0 {
		d := w.queue[0]
		w.queue = w.queue[1:]
		w.visit(d)
	}
	return w.reads
}

type readWalker struct {
	project string
	reads   submodules.Reads
	seen    map[string]bool
	queue   []string
}

// resolve returns the physical path of p and its file info: "" when p does
// not exist or is outside the project. A relative p is relative to the
// current directory.
func (w *readWalker) resolve(p string) (string, os.FileInfo) {
	abs, err := filepath.Abs(p)
	if err != nil {
		return "", nil
	}
	real, err := filepath.EvalSymlinks(abs)
	if err != nil || !(real == w.project || strings.HasPrefix(real, w.project+"/")) {
		return "", nil
	}
	info, err := os.Stat(real)
	if err != nil {
		return "", nil
	}
	return real, info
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
	docs := yamlDocs(raw)
	for _, s := range yamlStrings(docs) {
		w.add(d, s)
	}
	for _, s := range configRefs(docs) {
		for _, c := range candidates(s) {
			cfg := lexical(d, c)
			if p, info := w.resolve(cfg); p != "" && info.Mode().IsRegular() {
				w.scanConfig(p, filepath.Dir(cfg), d)
			}
		}
	}
}

// scanConfig reads the generator configuration file (physical path) and
// adds each path that one of its string values names, relative to base (the
// directory of the file as the kustomization names it) or to the
// kustomization directory kdir.
func (w *readWalker) scanConfig(file, base, kdir string) {
	raw, err := os.ReadFile(file)
	if err != nil {
		return
	}
	for _, s := range yamlStrings(yamlDocs(raw)) {
		w.add(base, s)
		w.add(kdir, s)
	}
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

// yamlDocs parses each YAML document of raw; nil when one does not parse
// (yq reads no value of such a file).
func yamlDocs(raw []byte) []*yaml.Node {
	dec := yaml.NewDecoder(bytes.NewReader(raw))
	var docs []*yaml.Node
	for {
		var doc yaml.Node
		err := dec.Decode(&doc)
		if errors.Is(err, io.EOF) {
			return docs
		}
		if err != nil {
			return nil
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

// configRefs are the string items of the generators, transformers and
// validators lists of a kustomization (each one names a configuration file,
// or holds one inline).
func configRefs(docs []*yaml.Node) []string {
	var out []string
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
					if item.Kind == yaml.ScalarNode && item.ShortTag() == "!!str" && item.Value != "" && !strings.Contains(item.Value, "\n") {
						out = append(out, item.Value)
					}
				}
			}
		}
	}
	return out
}
