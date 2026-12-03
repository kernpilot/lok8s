package addons

// stack.go: the value stack of a chart addon (bash: addons::_own_value_files
// and addons::_value_stack in libs/addons). The render (stageBuildDir) and
// the cilium check of `lo audit` both read it here, so the order lives in
// one place.

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"strings"

	"gopkg.in/yaml.v3"

	"github.com/kernpilot/lok8s/internal/fsutil"
	"github.com/kernpilot/lok8s/internal/yqsem"
)

// OwnValueFiles returns lo's own value files of the addon in addonDir that
// exist, in stack order: values.yaml (the base) < values.<kind>.yaml (the
// driver) < values.<provider>.yaml (the provider). Facts (provider) beat
// preferences (driver) beat chart defaults (base).
func OwnValueFiles(addonDir, kind, provider string) []string {
	var files []string
	if f := filepath.Join(addonDir, "values.yaml"); fsutil.FileExists(f) {
		files = append(files, f)
	}
	if f := filepath.Join(addonDir, "values."+kind+".yaml"); kind != "" && fsutil.FileExists(f) {
		files = append(files, f)
	}
	if f := filepath.Join(addonDir, "values."+provider+".yaml"); provider != "" && fsutil.FileExists(f) {
		files = append(files, f)
	}
	return files
}

// StagedNameInUse returns the first name that lo writes into its copy of
// the addon folder when it stacks and that the folder holds already (bash:
// in addons::render): values.merged.yaml, then values.inline.yaml when
// inline is set. A link counts, also when its target is gone. "" when the
// folder holds neither.
func StagedNameInUse(addonDir string, inline bool) string {
	names := []string{"values.merged.yaml"}
	if inline {
		names = append(names, "values.inline.yaml")
	}
	for _, name := range names {
		if _, err := os.Lstat(filepath.Join(addonDir, name)); err == nil {
			return name
		}
	}
	return ""
}

// ValueLayer is one layer of a value stack: a values file (File), or the
// values: map of chart.yaml (Values).
type ValueLayer struct {
	File   string
	Values *yaml.Node
}

// urlScheme matches a valueFiles element that starts with a URL scheme
// (<scheme>://): lo merges local files only. A path with a colon and no
// :// in it (a:b.yaml) is a plain path.
var urlScheme = regexp.MustCompile(`^[A-Za-z][A-Za-z0-9+.-]*://`)

// ValueStack returns the value stack of the chart addon in addonDir under
// the inline values of the entry, lowest layer first:
//
//  1. the valueFiles that chart.yaml lists, in their order. A relative
//     path resolves against addonDir (the folder of chart.yaml, before any
//     copy), as khelm resolves it when it renders in place. An absolute
//     path stays as it is;
//  2. the values: map of chart.yaml, which khelm merges after the listed
//     files;
//  3. the files of own (OwnValueFiles) that chart.yaml does not list. A
//     file that it lists is merged once, at its listed place. The check is
//     for the same file (os.SameFile), so another spelling of the path or
//     a link to the file counts too.
//
// With no chart.yaml, the stack is own. The error names chart.yaml and what
// lo cannot stack: a valueFiles that is not a list, an element that is not
// a string or that is empty, a URL, a file that is not there or that is not
// a regular file, a values: that is not a map. The render prints it after
// "addons::render: ".
func ValueStack(addonDir string, own []string) ([]ValueLayer, error) {
	chart := addonDir + "/chart.yaml"
	raw, err := os.ReadFile(chart)
	if errors.Is(err, fs.ErrNotExist) {
		return fileLayers(own), nil
	}
	var root yaml.Node
	if err == nil {
		err = yaml.Unmarshal(raw, &root)
	}
	if err != nil {
		return nil, fmt.Errorf("failed to read %s", chart)
	}
	listed, err := listedValueFiles(chart, addonDir, yqsem.MapGet(&root, "valueFiles"))
	if err != nil {
		return nil, err
	}
	layers := fileLayers(listed)
	switch values := yqsem.MapGet(&root, "values"); tagOf(values) {
	case "!!null":
	case "!!map":
		layers = append(layers, ValueLayer{Values: values})
	default:
		return nil, fmt.Errorf("%s values: must be a map (got %s)", chart, strings.TrimPrefix(tagOf(values), "!!"))
	}
	for _, f := range own {
		if !sameAsAny(f, listed) {
			layers = append(layers, ValueLayer{File: f})
		}
	}
	return layers, nil
}

// listedValueFiles checks the valueFiles of chart.yaml (vf) and returns each
// one resolved against addonDir. The checks and their order are the ones of
// the valueFiles of an entry (bootstrapspec), plus the URL check and the
// check for a regular file.
func listedValueFiles(chart, addonDir string, vf *yaml.Node) ([]string, error) {
	switch t := tagOf(vf); t {
	case "!!null":
		return nil, nil
	case "!!seq":
	default:
		return nil, fmt.Errorf("%s valueFiles: must be a list of file paths (got %s)", chart, strings.TrimPrefix(t, "!!"))
	}
	for _, el := range vf.Content {
		if t := tagOf(el); t != "!!str" {
			return nil, fmt.Errorf("%s valueFiles: each element must be a file path string (got %s)", chart, strings.TrimPrefix(t, "!!"))
		}
	}
	var files []string
	for _, el := range vf.Content {
		v := yqsem.Deref(el).Value
		if v == "" {
			return nil, fmt.Errorf("%s valueFiles: empty element, each element must be a file path", chart)
		}
		if urlScheme.MatchString(v) {
			return nil, fmt.Errorf("%s valueFiles: not a local file: %s (lo stacks local files only)", chart, v)
		}
		if !strings.HasPrefix(v, "/") {
			v = addonDir + "/" + v
		}
		fi, err := os.Stat(v)
		if err != nil {
			return nil, fmt.Errorf("%s valueFiles: file not found: %s", chart, v)
		}
		if !fi.Mode().IsRegular() {
			return nil, fmt.Errorf("%s valueFiles: not a regular file: %s", chart, v)
		}
		files = append(files, v)
	}
	return files, nil
}

// tagOf is the tag that yq's `tag` prints for n: !!null for an absent key.
func tagOf(n *yaml.Node) string {
	n = yqsem.Deref(n)
	if n == nil {
		return "!!null"
	}
	switch n.Kind {
	case yaml.MappingNode:
		return "!!map"
	case yaml.SequenceNode:
		return "!!seq"
	}
	if n.Tag == "" {
		return "!!str"
	}
	return n.Tag
}

// sameAsAny reports whether f is the same file as one of files (bash: -ef).
func sameAsAny(f string, files []string) bool {
	fi, err := os.Stat(f)
	if err != nil {
		return false
	}
	for _, g := range files {
		if gi, err := os.Stat(g); err == nil && os.SameFile(fi, gi) {
			return true
		}
	}
	return false
}

func fileLayers(files []string) []ValueLayer {
	layers := make([]ValueLayer, 0, len(files))
	for _, f := range files {
		layers = append(layers, ValueLayer{File: f})
	}
	return layers
}

// MergeLayers merges a value stack left to right (later wins) with the yq
// idiom of MergeValueFiles. Each document of a file takes part; the values:
// map of chart.yaml is one document.
func MergeLayers(layers []ValueLayer) ([]byte, error) {
	acc := emptyMap()
	for _, l := range layers {
		var err error
		if l.Values != nil {
			if acc, err = MergeDocument(acc, l.Values); err != nil {
				return nil, fmt.Errorf("chart.yaml values: %w", err)
			}
			continue
		}
		raw, err := os.ReadFile(l.File)
		if err != nil {
			return nil, err
		}
		if acc, err = mergeStream(acc, raw); err != nil {
			return nil, fmt.Errorf("%s: %w", l.File, err)
		}
	}
	return marshalNode(acc)
}
