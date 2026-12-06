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
	"reflect"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"gopkg.in/yaml.v3"

	"github.com/kernpilot/lok8s/internal/fsutil"
	"github.com/kernpilot/lok8s/internal/yqsem"
)

// OwnValueFiles returns lo's own value files of the addon in addonDir that
// exist, in stack order: values.yaml (the base) < values.<kind>.yaml (the
// driver) < values.<provider>.yaml (the provider). Facts (provider) beat
// preferences (driver) beat chart defaults (base).
//
// Each path is addonDir, a slash and the name, as bash writes it: an error
// that names the file names it in the same way in both implementations
// (filepath.Join would remove a ./ from addonDir).
func OwnValueFiles(addonDir, kind, provider string) []string {
	var files []string
	if f := addonDir + "/values.yaml"; fsutil.FileExists(f) {
		files = append(files, f)
	}
	if f := addonDir + "/values." + kind + ".yaml"; kind != "" && fsutil.FileExists(f) {
		files = append(files, f)
	}
	if f := addonDir + "/values." + provider + ".yaml"; provider != "" && fsutil.FileExists(f) {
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

// controlChar matches a control character: U+0000 to U+001F and U+007F to
// U+009F (bash: the same class in a yq test()).
var controlChar = regexp.MustCompile(`[\x00-\x1f\x7f-\x9f]`)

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
// lo cannot stack: a form that is not on the allow-list (yqsem.Check, also
// for the values: map in chart.yaml: FormError), a valueFiles that is not a
// list, an element that is not a string, that holds a control character or
// that is empty, a URL, a file that is not there or that is not a regular
// file, a values: that is not a map. The render prints the error after
// "addons::render: ". The values files of the stack are not checked here:
// StackFormError does that.
func ValueStack(addonDir string, own []string) ([]ValueLayer, error) {
	chart := addonDir + "/chart.yaml"
	raw, err := os.ReadFile(chart)
	if errors.Is(err, fs.ErrNotExist) {
		return fileLayers(own), nil
	}
	p := yqsem.FormUnreadable
	if err == nil {
		p = yqsem.Check(raw)
	}
	if p != "" {
		return nil, FormError(chart, p)
	}
	docs, err := yqsem.ParseDocs(raw)
	if err != nil {
		return nil, FormError(chart, yqsem.FormUnreadable)
	}
	var root *yaml.Node
	if len(docs) == 1 {
		root = docs[0]
	}
	listed, err := listedValueFiles(chart, addonDir, yqsem.MapGet(root, "valueFiles"))
	if err != nil {
		return nil, err
	}
	layers := fileLayers(listed)
	switch values := yqsem.MapGet(root, "values"); tagOf(values) {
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
// the valueFiles of an entry (bootstrapspec), plus the control character
// check, the URL check and the check for a regular file. The bash twin
// reads the list one line for each element, so a line break in a path
// would make two paths there: lo refuses each control character.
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
	for _, el := range vf.Content {
		if controlChar.MatchString(yqsem.Deref(el).Value) {
			return nil, fmt.Errorf("%s valueFiles: an element holds a line break or another control character (lo stacks a file path without them)", chart)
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
// It is the tag of the node as the file gives it: an explicit tag when the
// file has one (`!!str {a: 1}` is !!str), else the tag that YAML resolves.
// The kind gives the tag only for a node without one (a node that lo made).
func tagOf(n *yaml.Node) string {
	n = yqsem.Deref(n)
	switch {
	case n == nil:
		return "!!null"
	case n.Tag != "":
		return n.Tag
	case n.Kind == yaml.MappingNode:
		return "!!map"
	case n.Kind == yaml.SequenceNode:
		return "!!seq"
	}
	return "!!str"
}

// FormError is the error for a file that holds form, a form that is not on
// the allow-list of yqsem.Check (bash: the same text in addons::render,
// addons::_value_stack and bootstrap::_parse_entry). The docs list each
// form (docs/guide/addons.md, "The forms that lo does not stack").
func FormError(file, form string) error {
	return fmt.Errorf("%s holds %s, which lo does not stack", file, form)
}

// StackFormError returns the error for the first values file of layers
// that holds a form that is not on the allow-list (yqsem.CheckFile: a YAML
// anchor or alias, YAML that lo cannot read (also a key twice in one
// mapping and an explicit key), more than one document, a tag, a merge
// key, a key that is not a plain or quoted string or that YAML can read as
// another type, a document that is not a mapping), or nil (bash: the loop after
// addons::_value_stack in addons::render). A file that does not parse is
// refused too, before the first write.
func StackFormError(layers []ValueLayer) error {
	for _, l := range layers {
		if l.File == "" {
			continue
		}
		if p := yqsem.CheckFile(l.File); p != "" {
			return FormError(l.File, p)
		}
	}
	return nil
}

// inlineFormError returns the error when the inline values of the render of
// addonDir hold a form that is not on the allow-list (yqsem.Check), or nil
// (bash: the same check in addons::render). Inline values that do not
// parse are refused too.
func inlineFormError(addonDir, inline string) error {
	if inline == "" {
		return nil
	}
	if p := yqsem.Check([]byte(inline + "\n")); p != "" {
		return fmt.Errorf("the inline values for %s hold %s, which lo does not stack", addonDir, p)
	}
	return nil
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
	acc, err := mergeLayerNodes(layers)
	if err != nil {
		return nil, err
	}
	return marshalNode(acc)
}

// mergeLayerNodes is MergeLayers without the marshal: the merged tree.
func mergeLayerNodes(layers []ValueLayer) (*yaml.Node, error) {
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
	return acc, nil
}

// readsBack reports whether the staged file at path reads back as merged,
// the tree that lo merged and wrote there (bash: addons::_reads_back). Two
// checks:
//
//  1. yaml.v3 decodes the file and the tree to plain Go values (YAML 1.2),
//     and the two must be the same (sameValue);
//  2. the plain string values that YAML 1.1 reads as a bool
//     (yqsem.YAML11Bool) must be at the same places in both (plainBools).
//     Helm reads the values with YAML 1.1: a plain `on` is true there and
//     a quoted "on" is a string, and YAML 1.2 reads both as the string
//     "on", so the first check cannot see a quote that the write dropped
//     or added.
//
// A file that lo cannot read or parse does not read back.
func readsBack(path string, merged *yaml.Node) bool {
	raw, err := os.ReadFile(path)
	if err != nil {
		return false
	}
	var got, want any
	if err := yaml.Unmarshal(raw, &got); err != nil {
		return false
	}
	if err := merged.Decode(&want); err != nil {
		return false
	}
	var doc yaml.Node
	if err := yaml.Unmarshal(raw, &doc); err != nil {
		return false
	}
	return sameValue(got, want) && slices.Equal(plainBools(&doc), plainBools(merged))
}

// plainBools returns the path of each plain string value under n that YAML
// 1.1 reads as a bool, sorted (bash: the tag !!lok8s-yaml11-plain of
// _ADDONS_CANON). A value in quotes, in a block scalar or with a tag is a
// string for YAML 1.1 too. A key is not checked, as in bash (yq's ..): the
// form check refuses a plain key that YAML 1.1 reads as a bool in each
// layer of the stack.
func plainBools(n *yaml.Node) []string {
	var out []string
	var walk func(n *yaml.Node, path string)
	walk = func(n *yaml.Node, path string) {
		n = yqsem.Deref(n)
		if n == nil {
			return
		}
		switch n.Kind {
		case yaml.ScalarNode:
			const quoted = yaml.DoubleQuotedStyle | yaml.SingleQuotedStyle | yaml.LiteralStyle | yaml.FoldedStyle | yaml.TaggedStyle
			if n.ShortTag() == "!!str" && n.Style&quoted == 0 && yqsem.YAML11Bool(n.Value) {
				out = append(out, path)
			}
		case yaml.MappingNode:
			for i := 0; i+1 < len(n.Content); i += 2 {
				walk(n.Content[i+1], path+"."+strconv.Quote(n.Content[i].Value))
			}
		case yaml.SequenceNode:
			for i, c := range n.Content {
				walk(c, path+"["+strconv.Itoa(i)+"]")
			}
		}
	}
	walk(n, "")
	slices.Sort(out)
	return out
}

// sameValue reports whether a and b, two values that yaml.v3 decoded, are
// the same: reflect.DeepEqual over each map, list and value. A NaN is not
// the same as a NaN, but no merged tree holds one: the form check refuses
// a plain .nan (yqsem.FormNonFinite) before the merge.
func sameValue(a, b any) bool {
	switch x := a.(type) {
	case map[string]any:
		y, ok := b.(map[string]any)
		if !ok || len(x) != len(y) {
			return false
		}
		for k, v := range x {
			if w, ok := y[k]; !ok || !sameValue(v, w) {
				return false
			}
		}
		return true
	case map[any]any:
		y, ok := b.(map[any]any)
		if !ok || len(x) != len(y) {
			return false
		}
		for k, v := range x {
			if w, ok := y[k]; !ok || !sameValue(v, w) {
				return false
			}
		}
		return true
	case []any:
		y, ok := b.([]any)
		if !ok || len(x) != len(y) {
			return false
		}
		for i := range x {
			if !sameValue(x[i], y[i]) {
				return false
			}
		}
		return true
	}
	return reflect.DeepEqual(a, b)
}
