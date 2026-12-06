package bootstrap

// inputs.go: the paths that a run reads, for the check of the submodules
// (bash: bootstrap::_domain_inputs, bootstrap::_entry_inputs and the
// functions after them). The check reads the checkout of each path of the
// result, and the outermost checkout that holds it (internal/submodules).
//
// Root folders are walked for nested checkouts. Only a path that leaves its
// root is resolved as its reader opens it.
//
// A root folder is a folder that a reader can read anything under: the
// folder of the domain, the folder of each entry, each kustomization root
// (a folder that holds a kustomization that the build loads, also a folder
// in generators, transformers or validators), each local chart (of the
// helm generator of kustomize and of a khelm ChartRenderer), and each
// file:// dependency of such a chart. The walk lists each root folder on
// disk, at any depth (inputWalk.tree). A .git entry (a folder, a file or a
// link) makes its folder a path of the result: a checkout in the root
// counts, also an independent repository that is not a submodule of the
// project, and also when no reader opens a file of it. The walk does not
// go into a .git folder. A link is a path that can leave the root: its
// target, as the system resolves it, is a path of the result, and the walk
// goes into a folder that a link leads to, once, so a link loop ends (the
// loader of helm follows links, sympath.Walk). A folder that lo cannot list
// stops the walk with an error.
//
// A path that a reader opens outside its root (with "..", as an absolute
// path, or through a link) is resolved as that reader opens it. A reader
// resolves a path in one of two ways:
//
//   - Cleaned first (physical): the path is cleaned lexically (a/link/.. is
//     a), then its links are resolved. kustomize opens each path of a
//     kustomization in this way: its file loader joins a relative path to
//     the root with filepath.Join, then resolves the links (CleanedAbs). The
//     helm generator of kustomize joins the chart home and the name of a
//     chart with filepath.Join (absChartHome), and the system then opens the
//     cleaned path.
//   - As the system opens it (physicalRaw): each link is resolved in the
//     order of the parts, so a ".." after a link goes up from the target of
//     the link.
//
// The reader of each input class:
//
//   - The folder of the domain (domainInputs) and the folder of an entry:
//     two readers, so the walk takes both resolutions and walks both
//     folders. lo joins the folder of the domain and an entry as text;
//     kustomize builds the entry folder (cleaned first), and the bash
//     render opens the files of the folder and copies it as the system
//     does. The cluster spec is cluster.lok8s.yaml in the folder of the
//     domain, and a kustomization file is in its root: when such a file is
//     a link, the walk of its folder takes its target.
//   - The files of the entry folder that lo reads itself (chart.yaml,
//     values.yaml, each values.<name>.yaml): the Go render joins them with
//     filepath.Join (cleaned first), the bash render opens them as the
//     system does. The walk takes both.
//   - The valueFiles of an entry: as the system opens them.
//   - A reference of a kustomization (resources, bases, components,
//     generators, transformers, validators): cleaned first, relative to the
//     physical root that names it. A folder is a new root, anywhere.
//   - A file that kustomize loads with the loader of a root (the file fields
//     of readKustomization, and of the builtin plugin configs): cleaned
//     first. lo's kustomize build runs with the load restrictor
//     LoadRestrictionsRootOnly, in-process and in the exec pipeline alike
//     (internal/render; the bash render passes no --load-restrictor, and
//     that is the default of kustomize). So such a file is inside its root
//     after its links resolve, and the walk of the root covers its
//     checkout. The walk adds the file all the same. The Secret plugin of
//     lok8s reads its file inputs from inside its root too
//     (fileio.SafeRead): the walk of the root covers them.
//   - A chart of the helm generator of kustomize (helmCharts, and a
//     HelmChartInflationGenerator item or config): its folder under the
//     chart home, cleaned first. The chart home can be outside the root.
//   - The local chart of a khelm ChartRenderer config, its valueFiles and
//     the file:// dependencies of the chart: as khelm gives them to helm
//     (khelmPath: an absolute path as it is, a relative one joined with
//     filepath.Join), then as the system opens that path.
//
// A path that is not on disk (a remote base, a URL, a chart that helm
// pulls, or a path that the render does not find) adds nothing. The walk
// does not test the text of a path for a URL: a URL is not on disk, and a
// path that is on disk counts, whatever its text. A kustomization or a
// config that the walk cannot parse, or a path field with the wrong type,
// stops the walk with an error: lo does not pass what it could not read.

import (
	"errors"
	"fmt"
	"io"
	"io/fs"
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

// domainInputs returns the paths that a run reads in the folder of the
// domain dir (bash: bootstrap::_domain_inputs): dir as it is given (the
// check resolves it cleaned first), the physical path of dir as the system
// opens it, then the paths that the walk of each of the two folders finds
// (inputWalk.tree). An error is a folder that the walk cannot list.
func domainInputs(dir string) ([]string, error) {
	w := &inputWalk{seen: map[string]bool{}}
	w.paths = append(w.paths, dir)
	var roots []string
	if phys, ok := physical(dir); ok && isDir(phys) {
		roots = append(roots, phys)
	}
	if raw, ok := physicalRaw(dir); ok {
		w.paths = append(w.paths, raw)
		if isDir(raw) {
			roots = append(roots, raw)
		}
	}
	for _, r := range roots {
		if err := w.tree(r); err != nil {
			return nil, err
		}
	}
	return w.paths, nil
}

// entryInputs returns the paths that the render of entry reads, besides the
// project directory and the folder of the domain (bash:
// bootstrap::_entry_inputs): the folder of the entry, the paths that its
// walk finds and each folder and file that its kustomizations reach
// (inputWalk.root), cleaned first and as the system opens it, the files of
// the entry folder that lo reads itself (chart.yaml, values.yaml and each
// values.<name>.yaml of a chart entry) and the valueFiles that its
// chart.yaml lists (inputWalk.chartValueFiles), in the same two ways, then
// the valueFiles of the entry, as the system opens them (entryValueFiles).
// An entry that lo serves from its temporary copy of the files of the
// binary (Embedded) is in no checkout: only its valueFiles count. An error
// is a file that the walk cannot parse, a folder that it cannot list, or a
// chart.yaml with a form that the readers of the walk can read in other
// ways (inputWalk.chartForm).
func entryInputs(entry *Entry) ([]string, error) {
	w := &inputWalk{key: entry.Key, seen: map[string]bool{}}
	if !entry.Embedded {
		raw, rawOK := physicalRaw(entry.Dir)
		if err := w.root(entry.Dir, ""); err != nil {
			return nil, err
		}
		if rawOK {
			if err := w.root(raw, ""); err != nil {
				return nil, err
			}
		}
		w.ownFiles(entry.Dir)
		if err := w.chartValueFiles(entry.Dir); err != nil {
			return nil, err
		}
		if rawOK {
			w.ownFiles(raw)
			if err := w.chartValueFiles(raw); err != nil {
				return nil, err
			}
		}
	}
	return append(w.paths, entryValueFiles(entry)...), nil
}

// entryValueFiles returns the valueFiles of entry, as the system opens
// them (a file that does not resolve is left out): the inputs of an entry
// that is Embedded.
func entryValueFiles(entry *Entry) []string {
	var paths []string
	for _, f := range entry.ValueFiles {
		if p, ok := physicalRaw(f); ok {
			paths = append(paths, p)
		}
	}
	return paths
}

// inputWalk collects the inputs of one entry (key), or of the folder of the
// domain (no key).
type inputWalk struct {
	key   string
	paths []string
	seen  map[string]bool
}

// inputError is a file that the walk of the entry key cannot parse: the
// whole file, or the field field of it; or a chart.yaml that holds the form
// form (inputWalk.chartForm).
type inputError struct {
	key, file, field, form string
}

func (e *inputError) Error() string {
	if e.form != "" {
		return fmt.Sprintf("the entry %s reads %s, and it holds %s, so lo cannot list the files that the chart reads", shQuote(submodules.Printable(e.key)), shQuote(submodules.Printable(e.file)), e.form)
	}
	if e.field == "" {
		return fmt.Sprintf("the entry %s reads %s, and lo cannot parse it", shQuote(submodules.Printable(e.key)), shQuote(submodules.Printable(e.file)))
	}
	return fmt.Sprintf("the entry %s reads %s, and lo cannot parse its field %s", shQuote(submodules.Printable(e.key)), shQuote(submodules.Printable(e.file)), e.field)
}

func (w *inputWalk) fail(file, field string) error {
	return &inputError{key: w.key, file: file, field: field}
}

// chartForm returns an error when the file file, a chart.yaml, holds a form
// that the form check of lo refuses (yqsem.CheckFile; bash: the same check
// in bootstrap::_in_config_file and bootstrap::_in_chart_values). The
// readers of the walk can read such a file in other ways (yaml.v3 reads a
// key <U+FEFF>valueFiles of a flow mapping as valueFiles, and yq does not),
// and the walk needs one reading of the file to list the files that the
// chart reads. So the walk stops before it reads the file. The check is for
// each chart.yaml that the walk reads: the chart.yaml of an entry whose
// values lo stacks (the render refuses the form too), the chart.yaml of an
// entry that khelm renders in place (the render does not check its form),
// and a chart.yaml that a kustomization names in another folder. One error
// text is true for each of them, so the walk does not decide which of them
// the file is: the text names the form and says that lo cannot list the
// files that the chart reads. It returns nil for a file with another name.
func (w *inputWalk) chartForm(file string) error {
	if filepath.Base(file) != "chart.yaml" {
		return nil
	}
	if p := yqsem.CheckFile(file); p != "" {
		return &inputError{key: w.key, file: file, form: p}
	}
	return nil
}

// listError is a folder that the walk of a root folder cannot list (bash:
// bootstrap::_in_tree, the same text).
type listError struct {
	dir string
}

func (e *listError) Error() string {
	return "lo cannot list the folder " + shQuote(submodules.Printable(e.dir))
}

// root walks the kustomization root dir: it adds the physical path of dir
// and the paths that the walk of the folder finds (tree), then follows the
// references of its kustomization file, the files that kustomize loads for
// it, and its helm charts. base is the root that the plugin configs in the
// resources of dir resolve against: "" for a kustomization, the root that
// names dir for a folder in generators, transformers or validators
// (kustomize reads the configs of such a folder with the loader of that
// root).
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
	if err := w.tree(phys); err != nil {
		return err
	}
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
	var r fieldReader
	refs := readKustomization(&r, doc)
	if r.err != nil {
		return w.fail(file, "")
	}
	if r.bad != "" {
		return w.fail(file, r.bad)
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
	for _, p := range refs.files {
		w.file(phys, p)
	}
	return w.helm(phys, refs.home, refs.charts)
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
// A chart.yaml must pass the form check first (chartForm).
func (w *inputWalk) configFile(file, base string) error {
	if err := w.chartForm(file); err != nil {
		return err
	}
	docs, err := yqsem.LoadDocs(file)
	if err != nil {
		return w.fail(file, "")
	}
	return w.configs(docs, base, file, "")
}

// configStep is one path of a plugin config: a file that the loader of the
// root opens, the local chart of a ChartRenderer (chart, the path as khelm
// gives it to helm), a value file of a ChartRenderer (value, as written in
// the config), or the chart home and the chart of a
// HelmChartInflationGenerator (helm).
type configStep struct {
	chart, value, helm bool
	path               string
	c                  helmChart
}

// configs follows the plugin configs in docs, whose paths resolve against
// base (file and prefix name the place of a refusal). Each document is
// checked before the walk goes on. The kinds and their path fields:
//
//   - ChartRenderer (khelm): the local chart (no repository, a chart path
//     that is on disk) and each of its valueFiles (khelmPath).
//   - The builtin plugins of kustomize that load files with the loader of
//     the root (sigs.k8s.io/kustomize/api v0.21.1, internal/builtins):
//     HelmChartInflationGenerator (chartHome, "charts" when none is set,
//     then the chart of name, version and repo, valuesFile and
//     additionalValuesFiles), ConfigMapGenerator and SecretGenerator (files,
//     envs, env), PatchTransformer and PatchJson6902Transformer (path),
//     PatchStrategicMergeTransformer (paths) and ReplacementTransformer
//     (replacements[].path).
func (w *inputWalk) configs(docs []*yaml.Node, base, file, prefix string) error {
	var r fieldReader
	var steps []configStep
	files := func(paths ...string) {
		for _, p := range paths {
			if p != "" {
				steps = append(steps, configStep{path: p})
			}
		}
	}
	for _, doc := range docs {
		if !r.ok() {
			break
		}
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
			repo := r.text(d, "repository", prefix+"repository")
			chart := r.text(d, "chart", prefix+"chart")
			values := r.list(d, "valueFiles", prefix+"valueFiles")
			if !r.ok() {
				break
			}
			if repo == "" && chart != "" {
				steps = append(steps, configStep{chart: true, path: khelmPath(base, chart)})
			}
			for _, v := range values {
				if v != "" {
					steps = append(steps, configStep{value: true, path: v})
				}
			}
		case "HelmChartInflationGenerator":
			home := r.text(d, "chartHome", prefix+"chartHome")
			c := readHelmChart(&r, d, prefix)
			if !r.ok() {
				break
			}
			if home == "" {
				home = "charts"
			}
			steps = append(steps, configStep{helm: true, path: home, c: c})
		case "ConfigMapGenerator", "SecretGenerator":
			files(generatorFiles(&r, d, prefix)...)
		case "PatchTransformer", "PatchJson6902Transformer":
			files(r.text(d, "path", prefix+"path"))
		case "PatchStrategicMergeTransformer":
			files(r.list(d, "paths", prefix+"paths")...)
		case "ReplacementTransformer":
			for _, item := range r.maps(d, "replacements", prefix+"replacements") {
				files(r.text(item, "path", prefix+"replacements[].path"))
			}
		}
	}
	if r.err != nil {
		return w.fail(file, "")
	}
	if r.bad != "" {
		return w.fail(file, r.bad)
	}
	for _, s := range steps {
		var err error
		switch {
		case s.chart:
			err = w.chart(s.path)
		case s.value:
			w.value(base, s.path)
		case s.helm:
			err = w.helm(base, s.path, []helmChart{s.c})
		default:
			w.file(base, s.path)
		}
		if err != nil {
			return err
		}
	}
	return nil
}

// file adds the file p that a loader with the root phys opens: cleaned
// first, then its links resolved. A file that is not on disk adds nothing.
func (w *inputWalk) file(phys, p string) {
	if p == "" {
		return
	}
	if target, ok := physical(join(phys, p)); ok {
		w.paths = append(w.paths, target)
	}
}

// value adds the value file p of a ChartRenderer config whose paths resolve
// against base: the path that khelm gives to helm (khelmPath), as the
// system opens it (helm reads it with os.ReadFile). A file that is not on
// disk adds nothing.
func (w *inputWalk) value(base, p string) {
	if target, ok := physicalRaw(khelmPath(base, p)); ok {
		w.paths = append(w.paths, target)
	}
}

// helm follows the charts of the helm generator of kustomize, whose root is
// phys (bash: the "helm" and "hchart" steps): the chart home home, then for
// each chart its folder, its valuesFile and its additionalValuesFiles.
// kustomize finds the folder of a chart as absChartHome does
// (internal/builtins/HelmChartInflationGenerator.go): the home, then
// <name>-<version> when the chart sets both version and repo, then the
// name, joined with filepath.Join. A chart with no name is an error of the
// render, and a folder that is not on disk (helm pulls the chart into the
// home) adds nothing but the home. Nothing is added when home is "" (no
// chart).
func (w *inputWalk) helm(phys, home string, charts []helmChart) error {
	if home == "" {
		return nil
	}
	abs := join(phys, home)
	w.paths = append(w.paths, abs)
	for _, c := range charts {
		if c.name != "" {
			dir := abs
			if c.version != "" && c.repo != "" {
				dir = filepath.Join(dir, c.name+"-"+c.version)
			}
			if err := w.chart(filepath.Join(dir, c.name)); err != nil {
				return err
			}
		}
		w.file(phys, c.valuesFile)
		for _, f := range c.values {
			w.file(phys, f)
		}
	}
	return nil
}

// chart follows the local chart at path (the path as khelm or kustomize
// gives it to helm, which opens it as the system does): the chart, the
// paths that the walk of its folder finds (tree), then its file://
// dependencies of Chart.yaml and of requirements.yaml. khelm resolves a
// dependency against path, the path that the chart was reached by
// (khelmPath), not against the folder that the links of path lead to. So
// two paths to one chart (two links) are two charts here: the key is the
// physical folder and path.
func (w *inputWalk) chart(path string) error {
	phys, ok := physicalRaw(path)
	if !ok {
		return nil
	}
	key := "chart\x00" + phys + "\x00" + path
	if w.seen[key] {
		return nil
	}
	w.seen[key] = true
	w.paths = append(w.paths, phys)
	if !isDir(phys) {
		return nil
	}
	if err := w.tree(phys); err != nil {
		return err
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
				deps = append(deps, khelmPath(path, rest))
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

// tree walks the root folder dir, a physical path (bash:
// bootstrap::_in_tree), in the order of the names of each folder. An entry
// named .git (a folder, a file or a link) makes dir a path of the result
// (a checkout), and the walk does not go into it. For each other entry the
// walk reads its type with lstat, as bash's -L and -d tests do (an entry
// that lstat cannot read adds nothing): a link adds its target, as the
// system resolves it (a link that does not resolve adds nothing), and the
// walk goes into the folder that it leads to; a folder that is not a link
// is walked too. The walk lists each physical folder once, so a link loop
// ends. A folder that lo cannot list stops the walk with an error.
func (w *inputWalk) tree(dir string) error {
	key := "tree\x00" + dir
	if w.seen[key] {
		return nil
	}
	w.seen[key] = true
	entries, err := os.ReadDir(dir)
	if err != nil {
		return &listError{dir: dir}
	}
	for _, e := range entries {
		p := filepath.Join(dir, e.Name())
		if e.Name() == ".git" {
			w.paths = append(w.paths, dir)
			continue
		}
		info, err := os.Lstat(p)
		if err != nil {
			continue
		}
		switch {
		case info.Mode()&fs.ModeSymlink != 0:
			target, ok := physical(p)
			if !ok {
				continue
			}
			w.paths = append(w.paths, target)
			if isDir(target) {
				if err := w.tree(target); err != nil {
					return err
				}
			}
		case info.IsDir():
			if err := w.tree(p); err != nil {
				return err
			}
		}
	}
	return nil
}

// ownFiles adds the files of the entry folder dir that lo reads itself when
// dir holds a chart (addons.Render): chart.yaml, values.yaml and each
// values.<name>.yaml, in the order of their names. dir is cleaned
// lexically first, as the Go render joins the names (entryInputs also
// passes the folder as the system opens it).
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

// chartValueFiles adds the valueFiles that chart.yaml of the entry folder
// dir lists, as lo opens them when it stacks the values of the chart
// (addons.ValueStack): a relative path joined to dir as text, an absolute
// path as it is, then as the system opens that path (physicalRaw). Such a
// path can leave the entry folder ("../x", an absolute path, or a link
// before ".."), so the walk of the folder does not cover it. dir is cleaned
// lexically first, as in ownFiles (entryInputs also passes the folder as
// the system opens it). A chart.yaml with a form that the form check
// refuses is an error (chartForm): the readers of the walk can read another
// list from it. An element that lo does not stack (not a string, empty, or
// with a control character) adds nothing: the render refuses it. A path
// that is not on disk adds nothing.
func (w *inputWalk) chartValueFiles(dir string) error {
	dir = filepath.Clean(dir)
	file := filepath.Join(dir, "chart.yaml")
	if !isFile(file) {
		return nil
	}
	if err := w.chartForm(file); err != nil {
		return err
	}
	raw, err := os.ReadFile(file)
	if err != nil {
		return nil
	}
	docs, err := yqsem.ParseDocs(raw)
	if err != nil || len(docs) != 1 {
		return nil
	}
	vf := yqsem.Deref(yqsem.MapGet(yqsem.Deref(docs[0]), "valueFiles"))
	if vf == nil || vf.Kind != yaml.SequenceNode {
		return nil
	}
	for _, el := range vf.Content {
		el = yqsem.Deref(el)
		if el == nil || el.Kind != yaml.ScalarNode || el.ShortTag() != "!!str" || el.Value == "" || strings.ContainsFunc(el.Value, isControl) {
			continue
		}
		p := el.Value
		if !filepath.IsAbs(p) {
			p = dir + string(filepath.Separator) + p
		}
		if target, ok := physicalRaw(p); ok {
			w.paths = append(w.paths, target)
		}
	}
	return nil
}

// isControl reports a control character: U+0000 to U+001F and U+007F to
// U+009F (the class that lo refuses in a valueFiles element of chart.yaml).
func isControl(r rune) bool {
	return r <= 0x1f || (r >= 0x7f && r <= 0x9f)
}

// kustomizationRefs are the paths of a kustomization besides its
// references (kustomizationLists): the files that the loader of the root
// loads, and the charts of the helm generator with their chart home ("" when
// there is no chart).
type kustomizationRefs struct {
	files  []string
	home   string
	charts []helmChart
}

// helmChart is one chart of the helm generator of kustomize: a helmCharts
// item, a helmChartInflationGenerator item, or a HelmChartInflationGenerator
// config. values are its additionalValuesFiles.
type helmChart struct {
	name, version, repo, valuesFile string
	values                          []string
}

// readKustomization reads the path fields of the kustomization doc (bash:
// _BS_IN_JQ_KUST), in this order. The fields and their types are those of
// sigs.k8s.io/kustomize/api v0.21.1 (the module that go.mod pins:
// types/kustomization.go, types/kvpairsources.go, types/patch.go,
// types/replacementfield.go and types/helmchartargs.go):
//
//   - The files that kustomize loads with the loader of the root
//     (ldr.Load): openapi.path; each item of crds, configurations and
//     patchesStrategicMerge (an item that is an inline patch is not on
//     disk, so it adds nothing); the path of each item of patches,
//     patchesJson6902 and replacements; and for each item of
//     configMapGenerator and secretGenerator its files (a [key=]path
//     source, fileSource), envs and env.
//   - The charts: helmCharts (name, version, repo, valuesFile,
//     additionalValuesFiles), then the deprecated helmChartInflationGenerator
//     (chartName, chartVersion, chartRepoUrl, chartHome, values), which
//     kustomize turns into helmCharts (FixKustomization, SplitHelmParameters).
//     The chart home is helmGlobals.chartHome when helmGlobals is set, else
//     the last chartHome of a helmChartInflationGenerator item that is not
//     empty, and "charts" when that is empty.
//
// A field with the wrong type sets r.bad to its name.
func readKustomization(r *fieldReader, doc *yaml.Node) kustomizationRefs {
	var k kustomizationRefs
	add := func(paths ...string) {
		for _, p := range paths {
			if p != "" {
				k.files = append(k.files, p)
			}
		}
	}
	if o := r.mapping(doc, "openapi", "openapi"); o != nil {
		add(r.text(o, "path", "openapi.path"))
	}
	for _, f := range []string{"crds", "configurations", "patchesStrategicMerge"} {
		add(r.list(doc, f, f)...)
	}
	for _, f := range []string{"patches", "patchesJson6902", "replacements"} {
		for _, item := range r.maps(doc, f, f) {
			add(r.text(item, "path", f+"[].path"))
		}
	}
	for _, f := range []string{"configMapGenerator", "secretGenerator"} {
		for _, item := range r.maps(doc, f, f) {
			add(generatorFiles(r, item, f+"[].")...)
		}
	}
	globals := r.mapping(doc, "helmGlobals", "helmGlobals")
	home := ""
	if globals != nil {
		home = r.text(globals, "chartHome", "helmGlobals.chartHome")
	}
	for _, item := range r.maps(doc, "helmCharts", "helmCharts") {
		k.charts = append(k.charts, readHelmChart(r, item, "helmCharts[]."))
	}
	old := ""
	for _, item := range r.maps(doc, "helmChartInflationGenerator", "helmChartInflationGenerator") {
		const p = "helmChartInflationGenerator[]."
		var c helmChart
		c.name = r.text(item, "chartName", p+"chartName")
		c.version = r.text(item, "chartVersion", p+"chartVersion")
		c.repo = r.text(item, "chartRepoUrl", p+"chartRepoUrl")
		if h := r.text(item, "chartHome", p+"chartHome"); h != "" {
			old = h
		}
		c.valuesFile = r.text(item, "values", p+"values")
		k.charts = append(k.charts, c)
	}
	if globals == nil {
		home = old
	}
	if len(k.charts) > 0 {
		if home == "" {
			home = "charts"
		}
		k.home = home
	}
	return k
}

// readHelmChart reads a chart of the helm generator from n (a helmCharts
// item or a HelmChartInflationGenerator config); prefix names the field in
// a refusal.
func readHelmChart(r *fieldReader, n *yaml.Node, prefix string) helmChart {
	var c helmChart
	c.name = r.text(n, "name", prefix+"name")
	c.version = r.text(n, "version", prefix+"version")
	c.repo = r.text(n, "repo", prefix+"repo")
	c.valuesFile = r.text(n, "valuesFile", prefix+"valuesFile")
	c.values = r.list(n, "additionalValuesFiles", prefix+"additionalValuesFiles")
	return c
}

// generatorFiles are the files of a ConfigMap or Secret generator n, in the
// order of kustomize's kv loader: the path of each files source
// (fileSource), each envs item, then env. prefix names the field in a
// refusal.
func generatorFiles(r *fieldReader, n *yaml.Node, prefix string) []string {
	var out []string
	for _, s := range r.list(n, "files", prefix+"files") {
		if p, ok := fileSource(s); ok {
			out = append(out, p)
		}
	}
	out = append(out, r.list(n, "envs", prefix+"envs")...)
	return append(out, r.text(n, "env", prefix+"env"))
}

// fileSource is the path of a files source of a generator, as kustomize
// parses it (internal/generators: ParseFileSource): the whole source when
// it has no "=", the part after the "=" when it has one "=" that is not
// its first or last character. ok is false for any other source: kustomize
// stops the render on it.
func fileSource(s string) (string, bool) {
	switch strings.Count(s, "=") {
	case 0:
		return s, true
	case 1:
		if strings.HasPrefix(s, "=") || strings.HasSuffix(s, "=") {
			return "", false
		}
		_, p, _ := strings.Cut(s, "=")
		return p, true
	}
	return "", false
}

// fieldReader reads the path fields of one YAML document. The first field
// with the wrong type (bad, its name) or the first read that fails (err)
// stops it: each later call returns nothing.
type fieldReader struct {
	bad string
	err error
}

func (r *fieldReader) ok() bool { return r.bad == "" && r.err == nil }

// get is the field key of the mapping n (nil when it is absent).
func (r *fieldReader) get(n *yaml.Node, key string) *yaml.Node {
	if !r.ok() {
		return nil
	}
	v, err := mapGet(n, key)
	if err != nil {
		r.err = err
		return nil
	}
	return v
}

// text is the text of the field key of n ("" when it is absent or null);
// name is the field in a refusal.
func (r *fieldReader) text(n *yaml.Node, key, name string) string {
	v := r.get(n, key)
	if !r.ok() {
		return ""
	}
	s, ok := optText(v)
	if !ok {
		r.bad = name
		return ""
	}
	return s
}

// list is the list of text items of the field key of n (none when it is
// absent or null).
func (r *fieldReader) list(n *yaml.Node, key, name string) []string {
	v := r.get(n, key)
	if !r.ok() {
		return nil
	}
	items, ok := pathList(v)
	if !ok {
		r.bad = name
		return nil
	}
	return items
}

// maps is the list of mappings of the field key of n (none when it is
// absent or null). An item that is not a mapping is the wrong type.
func (r *fieldReader) maps(n *yaml.Node, key, name string) []*yaml.Node {
	v := r.get(n, key)
	if !r.ok() || isNull(v) {
		return nil
	}
	if v.Kind != yaml.SequenceNode {
		r.bad = name
		return nil
	}
	out := make([]*yaml.Node, 0, len(v.Content))
	for _, item := range v.Content {
		item = yqsem.Deref(item)
		if item == nil || item.Kind != yaml.MappingNode {
			r.bad = name
			return nil
		}
		out = append(out, item)
	}
	return out
}

// mapping is the field key of n when it is a mapping (nil when it is absent
// or null).
func (r *fieldReader) mapping(n *yaml.Node, key, name string) *yaml.Node {
	v := r.get(n, key)
	if !r.ok() || isNull(v) {
		return nil
	}
	if v.Kind != yaml.MappingNode {
		r.bad = name
		return nil
	}
	return v
}

// isNull reports an absent value or a null.
func isNull(n *yaml.Node) bool {
	return n == nil || (n.Kind == yaml.ScalarNode && n.Tag == "!!null")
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

// join is path p of a reference, as kustomize and its helm generator
// resolve it: an absolute p cleaned, else p joined to base (filepath.Join
// cleans).
func join(base, p string) string {
	if filepath.IsAbs(p) {
		return filepath.Clean(p)
	}
	return filepath.Join(base, p)
}

// khelmPath is the path p of a ChartRenderer config (its chart, a value
// file, or a file:// dependency of the chart, whose base is the path of
// that chart) as khelm v2.9.0 gives it to helm (pkg/helm/paths.go,
// absPath): an absolute p as it is, not cleaned, else p joined to base
// with filepath.Join (which cleans). helm opens the result as the system
// does. (khelm first splits a value file at "://" and gives helm a URL; lo
// joins such a path to base as it is, where it is not on disk, or where the
// walk of the root covers it.)
func khelmPath(base, p string) string {
	if filepath.IsAbs(p) {
		return p
	}
	return filepath.Join(base, p)
}

// physical is the physical path of p, cleaned first: cleaned lexically
// (filepath.Abs), then each link resolved. ok is false when p does not
// resolve.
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

// physicalRaw is the physical path of p as the system opens it: a relative
// p gets the working directory in front, with no clean, and
// filepath.EvalSymlinks then resolves the parts in their order, so a ".."
// after a link goes up from the target of the link (link/../values.yaml is
// the values.yaml next to the target of link). ok is false when p does not
// resolve.
func physicalRaw(p string) (string, bool) {
	if !filepath.IsAbs(p) {
		wd, err := os.Getwd()
		if err != nil {
			return "", false
		}
		p = wd + string(filepath.Separator) + p
	}
	phys, err := filepath.EvalSymlinks(p)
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
