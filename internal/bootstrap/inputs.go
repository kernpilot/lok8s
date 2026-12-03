package bootstrap

// inputs.go: the paths that the render of an entry reads, for the check of
// the submodules (bash: bootstrap::_entry_inputs and the functions after
// it).
//
// lo's kustomize build runs with the load restrictor
// LoadRestrictionsRootOnly, in-process and in the exec pipeline alike
// (internal/render; the bash render passes no --load-restrictor, and that is
// the default of kustomize). Under it, kustomize loads a file only when the
// file, after kustomize resolves its links, is inside the root of the
// kustomization that names it. A directory reference opens a new root, and
// that root can be anywhere: the folders in resources, bases and
// components, and a folder in generators, transformers or validators. Helm
// reads without the restrictor: the local chart of a khelm ChartRenderer
// config, its valueFiles and its file:// dependencies, and the chart home of
// the helm generator of kustomize (helmCharts with helmGlobals.chartHome, or
// a HelmChartInflationGenerator config).
//
// The walk follows these references with the path rules of kustomize and
// khelm: a relative reference is relative to the physical root that names
// it, the path is cleaned lexically first (a/link/.. is a), and then its
// links are resolved. A file reference is a path of the result too, so the
// result also holds when nothing restricts the loads. A reference that is
// not on disk (a remote base, or a path that the render does not find) adds
// nothing. A kustomization or a config that the walk cannot parse stops the
// walk with an error: lo does not pass what it could not read.

import (
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"

	"github.com/kernpilot/lok8s/internal/submodules"
	"github.com/kernpilot/lok8s/internal/yqsem"
	"gopkg.in/yaml.v3"
)

// kustomizationLists are the fields of a kustomization that hold
// references, in the order of the walk. The first three are kustomization
// references; the others are plugin configs (a file, a folder or an inline
// config).
var kustomizationLists = []string{"resources", "bases", "components", "generators", "transformers", "validators"}

// entryInputs returns the paths that the render of entry reads, besides the
// project directory and the folder of the domain (bash:
// bootstrap::_entry_inputs): the folder of the entry and each folder and
// file that its kustomizations reach (inputWalk.root), the files of the
// entry folder that lo reads itself (chart.yaml, values.yaml and each
// values.<name>.yaml of a chart entry), then the valueFiles of the entry. An
// entry that lo serves from its temporary copy of the files of the binary
// (Embedded) is in no checkout: only its valueFiles count.
func entryInputs(entry *Entry) ([]string, error) {
	w := &inputWalk{key: entry.Key, seen: map[string]bool{}}
	if !entry.Embedded {
		if err := w.root(entry.Dir, ""); err != nil {
			return nil, err
		}
		w.ownFiles(entry.Dir)
	}
	return append(w.paths, entry.ValueFiles...), nil
}

// inputWalk collects the inputs of one entry.
type inputWalk struct {
	key   string
	paths []string
	seen  map[string]bool
}

// inputError is a file that the walk of the entry key cannot parse: the
// whole file, or the field field of it.
type inputError struct {
	key, file, field string
}

func (e *inputError) Error() string {
	if e.field == "" {
		return fmt.Sprintf("the entry %s reads %s, and lo cannot parse it", shQuote(submodules.Printable(e.key)), shQuote(submodules.Printable(e.file)))
	}
	return fmt.Sprintf("the entry %s reads %s, and lo cannot parse its field %s", shQuote(submodules.Printable(e.key)), shQuote(submodules.Printable(e.file)), e.field)
}

func (w *inputWalk) fail(file, field string) error {
	return &inputError{key: w.key, file: file, field: field}
}

// root walks the kustomization root dir: it adds the physical path of dir,
// and follows the references of its kustomization file. base is the root
// that the plugin configs in the resources of dir resolve against: "" for a
// kustomization, the root that names dir for a folder in generators,
// transformers or validators (kustomize reads the configs of such a folder
// with the loader of that root).
func (w *inputWalk) root(dir, base string) error {
	phys, ok := physical(dir)
	if !ok || !isDir(phys) {
		return nil
	}
	key := "root\x00" + phys + "\x00" + base
	if w.seen[key] {
		return nil
	}
	w.seen[key] = true
	w.paths = append(w.paths, phys)
	file := kustomizationFile(phys)
	if file == "" {
		return nil
	}
	doc, err := firstDoc(file)
	if err != nil {
		return w.fail(file, "")
	}
	if doc == nil {
		return nil
	}
	lists := make([][]string, len(kustomizationLists))
	for i, f := range kustomizationLists {
		v, err := mapGet(doc, f)
		if err != nil {
			return w.fail(file, "")
		}
		items, ok := pathList(v)
		if !ok {
			return w.fail(file, f)
		}
		lists[i] = items
	}
	home, field, err := helmHome(doc)
	if err != nil {
		return w.fail(file, "")
	}
	if field != "" {
		return w.fail(file, field)
	}
	for i, f := range kustomizationLists {
		for _, item := range lists[i] {
			var err error
			if i < 3 {
				err = w.reference(phys, item, base)
			} else {
				err = w.plugin(phys, item, file, f)
			}
			if err != nil {
				return err
			}
		}
	}
	if home != "" {
		w.paths = append(w.paths, join(phys, home))
	}
	return nil
}

// reference follows one item of resources, bases or components of the root
// phys: a folder is a new root (kustomize opens no root at an absolute
// path), a file is a path of the result, and in a folder of plugin configs
// (base set) the file is a config too.
func (w *inputWalk) reference(phys, item, base string) error {
	target, ok := physical(join(phys, item))
	if !ok {
		return nil
	}
	if isDir(target) {
		if filepath.IsAbs(item) {
			return nil
		}
		return w.root(target, base)
	}
	w.paths = append(w.paths, target)
	if base == "" || !isFile(target) {
		return nil
	}
	return w.configFile(target, base)
}

// plugin follows one item of generators, transformers or validators of the
// root phys, whose kustomization file is file: a folder is a root whose
// configs resolve against phys, a file is a config, and an item that is not
// on disk is an inline config when it parses as YAML.
func (w *inputWalk) plugin(phys, item, file, field string) error {
	if target, ok := physical(join(phys, item)); ok {
		if isDir(target) {
			if filepath.IsAbs(item) {
				return nil
			}
			return w.root(target, phys)
		}
		w.paths = append(w.paths, target)
		if !isFile(target) {
			return nil
		}
		return w.configFile(target, phys)
	}
	docs, err := parseDocs(item)
	if err != nil {
		return nil
	}
	return w.configs(docs, phys, file, field+"[].")
}

// configFile reads the plugin configs of file, which resolve against base.
func (w *inputWalk) configFile(file, base string) error {
	docs, err := yqsem.LoadDocs(file)
	if err != nil {
		return w.fail(file, "")
	}
	return w.configs(docs, base, file, "")
}

// configs follows the plugin configs in docs, whose paths resolve against
// base (file and prefix name the place of a refusal): the local chart of a
// ChartRenderer (no repository, a chart path that is on disk) with its
// valueFiles (each one that is not a URL), and the chart home of a
// HelmChartInflationGenerator ("charts" when none is set). Each document is
// checked before the walk goes on.
func (w *inputWalk) configs(docs []*yaml.Node, base, file, prefix string) error {
	type step struct {
		chart bool
		path  string
	}
	var steps []step
	for _, doc := range docs {
		d := yqsem.Deref(doc)
		if d == nil || d.Kind != yaml.MappingNode {
			continue
		}
		kind, err := mapGet(d, "kind")
		if err != nil {
			return w.fail(file, "")
		}
		k, ok := optText(kind)
		if !ok {
			continue
		}
		switch k {
		case "ChartRenderer":
			var vals [3]*yaml.Node
			for i, f := range []string{"repository", "chart", "valueFiles"} {
				if vals[i], err = mapGet(d, f); err != nil {
					return w.fail(file, "")
				}
			}
			repo, ok := optText(vals[0])
			if !ok {
				return w.fail(file, prefix+"repository")
			}
			chart, ok := optText(vals[1])
			if !ok {
				return w.fail(file, prefix+"chart")
			}
			files, ok := pathList(vals[2])
			if !ok {
				return w.fail(file, prefix+"valueFiles")
			}
			if repo == "" && chart != "" {
				steps = append(steps, step{chart: true, path: join(base, chart)})
			}
			for _, f := range files {
				if !strings.Contains(f, "://") {
					steps = append(steps, step{path: join(base, f)})
				}
			}
		case "HelmChartInflationGenerator":
			v, err := mapGet(d, "chartHome")
			if err != nil {
				return w.fail(file, "")
			}
			home, ok := optText(v)
			if !ok {
				return w.fail(file, prefix+"chartHome")
			}
			if home == "" {
				home = "charts"
			}
			steps = append(steps, step{path: join(base, home)})
		}
	}
	for _, s := range steps {
		if !s.chart {
			w.paths = append(w.paths, s.path)
			continue
		}
		if err := w.chart(s.path); err != nil {
			return err
		}
	}
	return nil
}

// chart follows the local chart at path (the path as khelm gives it to
// helm): the chart, then its file:// dependencies of Chart.yaml and of
// requirements.yaml, which helm resolves against path.
func (w *inputWalk) chart(path string) error {
	phys, ok := physical(path)
	if !ok {
		return nil
	}
	key := "chart\x00" + phys
	if w.seen[key] {
		return nil
	}
	w.seen[key] = true
	w.paths = append(w.paths, phys)
	if !isDir(phys) {
		return nil
	}
	var deps []string
	for _, name := range []string{"Chart.yaml", "requirements.yaml"} {
		file := filepath.Join(phys, name)
		if !isFile(file) {
			continue
		}
		doc, err := firstDoc(file)
		if err != nil {
			return w.fail(file, "")
		}
		if doc == nil {
			continue
		}
		list, err := mapGet(doc, "dependencies")
		if err != nil {
			return w.fail(file, "")
		}
		if list == nil || list.Tag == "!!null" {
			continue
		}
		if list.Kind != yaml.SequenceNode {
			return w.fail(file, "dependencies")
		}
		for _, item := range list.Content {
			item = yqsem.Deref(item)
			if item == nil || item.Kind != yaml.MappingNode {
				return w.fail(file, "dependencies")
			}
			v, err := mapGet(item, "repository")
			if err != nil {
				return w.fail(file, "")
			}
			repo, ok := optText(v)
			if !ok {
				return w.fail(file, "dependencies")
			}
			if rest, found := strings.CutPrefix(repo, "file://"); found {
				deps = append(deps, join(filepath.Clean(path), rest))
			}
		}
	}
	for _, d := range deps {
		if err := w.chart(d); err != nil {
			return err
		}
	}
	return nil
}

// ownFiles adds the files of the entry folder dir that lo reads itself when
// dir holds a chart (addons.Render): chart.yaml, values.yaml and each
// values.<name>.yaml, in the order of their names. dir is cleaned
// lexically first, as the walk reads it.
func (w *inputWalk) ownFiles(dir string) {
	dir = filepath.Clean(dir)
	if !isFile(filepath.Join(dir, "chart.yaml")) {
		return
	}
	w.paths = append(w.paths, filepath.Join(dir, "chart.yaml"), filepath.Join(dir, "values.yaml"))
	names, err := os.ReadDir(dir)
	if err != nil {
		return
	}
	for _, n := range names {
		name := n.Name()
		if len(name) >= len("values..yaml") && strings.HasPrefix(name, "values.") && strings.HasSuffix(name, ".yaml") {
			w.paths = append(w.paths, filepath.Join(dir, name))
		}
	}
}

// helmHome is the chart home of the helmCharts of a kustomization: "" when
// it has no chart, else helmGlobals.chartHome ("charts" when it is not
// set). field names a field that has the wrong type.
func helmHome(doc *yaml.Node) (home, field string, err error) {
	globals, err := mapGet(doc, "helmGlobals")
	if err != nil {
		return "", "", err
	}
	var chartHome *yaml.Node
	switch {
	case globals == nil || globals.Tag == "!!null":
	case globals.Kind != yaml.MappingNode:
		return "", "helmGlobals", nil
	default:
		if chartHome, err = mapGet(globals, "chartHome"); err != nil {
			return "", "", err
		}
	}
	h, ok := optText(chartHome)
	if !ok {
		return "", "helmGlobals.chartHome", nil
	}
	charts, err := mapGet(doc, "helmCharts")
	if err != nil {
		return "", "", err
	}
	switch {
	case charts == nil || charts.Tag == "!!null":
		return "", "", nil
	case charts.Kind != yaml.SequenceNode:
		return "", "helmCharts", nil
	case len(charts.Content) == 0:
		return "", "", nil
	case h == "":
		return "charts", "", nil
	}
	return h, "", nil
}

// kustomizationFile is the kustomization file of dir: the first of
// kustomization.yaml, kustomization.yml and Kustomization that is a file,
// "" when there is none.
func kustomizationFile(dir string) string {
	for _, name := range []string{"kustomization.yaml", "kustomization.yml", "Kustomization"} {
		if path := filepath.Join(dir, name); isFile(path) {
			return path
		}
	}
	return ""
}

// firstDoc parses every document of file and returns the first one, nil
// when the file has none or it is null. Any document that does not parse,
// or a first one that is not a mapping, is an error.
func firstDoc(file string) (*yaml.Node, error) {
	docs, err := yqsem.LoadDocs(file)
	if err != nil || len(docs) == 0 {
		return nil, err
	}
	d := yqsem.Deref(docs[0])
	if d == nil || (d.Kind == yaml.ScalarNode && d.Tag == "!!null") {
		return nil, nil
	}
	if d.Kind != yaml.MappingNode {
		return nil, fmt.Errorf("%s: not a mapping", file)
	}
	return d, nil
}

// parseDocs parses every document of an inline config.
func parseDocs(raw string) ([]*yaml.Node, error) {
	var docs []*yaml.Node
	dec := yaml.NewDecoder(strings.NewReader(raw))
	for {
		doc := new(yaml.Node)
		if err := dec.Decode(doc); err != nil {
			if errors.Is(err, io.EOF) {
				return docs, nil
			}
			return nil, err
		}
		docs = append(docs, doc)
	}
}

// mapGet reads key from the mapping n as yq reads a path (merge keys too).
func mapGet(n *yaml.Node, key string) (*yaml.Node, error) {
	v, _, err := yqsem.MapGetMerged(n, key)
	return yqsem.Deref(v), err
}

// isText reports a scalar that yq prints as a JSON string: not null, a
// boolean or a number. A NUL byte is not a path.
func isText(n *yaml.Node) bool {
	n = yqsem.Deref(n)
	if n == nil || n.Kind != yaml.ScalarNode || strings.Contains(n.Value, "\x00") {
		return false
	}
	switch n.Tag {
	case "!!null", "!!bool", "!!int", "!!float":
		return false
	}
	return true
}

// optText is the text of n ("" when n is absent or null); ok is false for
// any other value that is not text.
func optText(n *yaml.Node) (string, bool) {
	n = yqsem.Deref(n)
	switch {
	case n == nil || (n.Kind == yaml.ScalarNode && n.Tag == "!!null"):
		return "", true
	case isText(n):
		return n.Value, true
	}
	return "", false
}

// pathList is the list of text items of n (none when n is absent or null);
// ok is false when n is not a list of text items.
func pathList(n *yaml.Node) ([]string, bool) {
	n = yqsem.Deref(n)
	if n == nil || (n.Kind == yaml.ScalarNode && n.Tag == "!!null") {
		return nil, true
	}
	if n.Kind != yaml.SequenceNode {
		return nil, false
	}
	items := make([]string, 0, len(n.Content))
	for _, item := range n.Content {
		if !isText(item) {
			return nil, false
		}
		items = append(items, yqsem.Deref(item).Value)
	}
	return items, true
}

// join is path p of a reference, as kustomize, khelm and helm resolve it:
// an absolute p cleaned, else p joined to base (filepath.Join cleans).
func join(base, p string) string {
	if filepath.IsAbs(p) {
		return filepath.Clean(p)
	}
	return filepath.Join(base, p)
}

// physical is the physical path of p: cleaned lexically first, then each
// link resolved. ok is false when p does not resolve.
func physical(p string) (string, bool) {
	abs, err := filepath.Abs(p)
	if err != nil {
		return "", false
	}
	phys, err := filepath.EvalSymlinks(abs)
	if err != nil {
		return "", false
	}
	return phys, true
}

func isDir(p string) bool {
	info, err := os.Stat(p)
	return err == nil && info.IsDir()
}

// isFile reports a regular file, after the links of p (bash: [[ -f ]]).
func isFile(p string) bool {
	info, err := os.Stat(p)
	return err == nil && info.Mode().IsRegular()
}
