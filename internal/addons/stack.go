package addons

// stack.go: the value stack of a chart addon (bash: addons::_own_value_files
// and addons::_value_stack in libs/addons). The render (stageBuildDir) and
// the cilium check of `lo audit` both read it here, so the order lives in
// one place.

import (
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"slices"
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
// lo cannot stack: more than one YAML document, a YAML anchor, alias or
// merge key (<<) anywhere in the document, a YAML tag that lo does not
// stack (TagProblem), a key twice in one mapping, a valueFiles that is not
// a list, an element that is not a string, that holds a control character
// or that is empty, a URL, a file that is not there or that is not a
// regular file, a values: that is not a map. lo does not model what khelm
// makes of a second document, of a merge key or of such a tag: it refuses
// them. With a key twice, the two implementations of lo and khelm can each
// read another values: or valueFiles: key. The render prints the error
// after "addons::render: ".
// The values files of the stack are not checked here: StackTagError does
// that.
func ValueStack(addonDir string, own []string) ([]ValueLayer, error) {
	chart := addonDir + "/chart.yaml"
	docs, err := yqsem.LoadDocs(chart)
	if errors.Is(err, fs.ErrNotExist) {
		return fileLayers(own), nil
	}
	if err != nil {
		return nil, fmt.Errorf("failed to read %s", chart)
	}
	if len(docs) > 1 {
		return nil, fmt.Errorf("%s holds more than one YAML document (lo stacks a chart.yaml with one document only)", chart)
	}
	var root *yaml.Node
	if len(docs) == 1 {
		root = docs[0]
	}
	if usesAnchors(root) {
		return nil, fmt.Errorf("%s holds a YAML anchor, alias or merge key (lo stacks a chart.yaml without them)", chart)
	}
	forms := yamlFormsOf(docs)
	if p := forms.tagProblem(); p != "" {
		return nil, fmt.Errorf("%s holds %s (lo stacks a chart.yaml without them)", chart, p)
	}
	if forms.repeatedKey {
		return nil, fmt.Errorf("%s holds a key twice in one mapping (lo stacks a chart.yaml with each key once)", chart)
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

// usesAnchors reports whether n, or a node under it, has an anchor (&a), is
// an alias (*a) or is a merge key (<<, tag !!merge). It follows no alias.
// bash: yq '[... | select(kind == "alias" or anchor != "" or tag ==
// "!!merge")] | length'.
func usesAnchors(n *yaml.Node) bool {
	if n == nil {
		return false
	}
	if n.Kind == yaml.AliasNode || n.Anchor != "" || n.Tag == "!!merge" {
		return true
	}
	return slices.ContainsFunc(n.Content, usesAnchors)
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

// coreTags are the explicit YAML tags that lo stacks: the tags of the YAML
// core schema. lo's merge keeps a value with such a tag as it is, in both
// implementations, and Helm reads the value as the tag says.
var coreTags = map[string]bool{
	"!!str": true, "!!int": true, "!!bool": true, "!!float": true,
	"!!null": true, "!!map": true, "!!seq": true,
}

// yamlForms is what yamlFormsOf finds in YAML documents.
type yamlForms struct {
	taggedKey   bool // a mapping key with an explicit tag
	otherTag    bool // an explicit tag that is not a core tag, on a node that is not a key
	repeatedKey bool // a mapping with two scalar keys of the same text
}

// yamlFormsOf walks docs as yq's `..` walks them (bash: the yq queries of
// addons::_tag_problem and addons::_value_stack). The walk does not follow
// an alias. Of the entries of a mapping with the same key text, it walks
// the value of the last one only: yq, Helm and lo's merge keep that one.
// It looks at each key of each mapping that it walks, but it does not walk
// into a key. An explicit tag is a tag that the file gives
// (yaml.TaggedStyle). A tag that YAML resolves is not one: a plain 1 is
// !!int, a plain 2001-12-14 is !!timestamp, a plain << is !!merge.
func yamlFormsOf(docs []*yaml.Node) yamlForms {
	var f yamlForms
	var walk func(n *yaml.Node)
	walk = func(n *yaml.Node) {
		if n == nil || n.Kind == yaml.AliasNode {
			return
		}
		if n.Style&yaml.TaggedStyle != 0 && !coreTags[n.Tag] {
			f.otherTag = true
		}
		if n.Kind != yaml.MappingNode {
			for _, c := range n.Content {
				walk(c)
			}
			return
		}
		last := map[string]int{}
		scalars := map[string]bool{}
		for i := 0; i+1 < len(n.Content); i += 2 {
			key := n.Content[i]
			last[key.Value] = i
			if key.Kind == yaml.ScalarNode {
				if scalars[key.Value] {
					f.repeatedKey = true
				}
				scalars[key.Value] = true
			}
		}
		for i := 0; i+1 < len(n.Content); i += 2 {
			if n.Content[i].Style&yaml.TaggedStyle != 0 {
				f.taggedKey = true
			}
			if last[n.Content[i].Value] == i {
				walk(n.Content[i+1])
			}
		}
	}
	for _, d := range docs {
		walk(d)
	}
	return f
}

// tagProblem is TagProblem over the forms that yamlFormsOf found.
func (f yamlForms) tagProblem() string {
	switch {
	case f.taggedKey:
		return "a mapping key with a YAML tag"
	case f.otherTag:
		return "a YAML tag other than !!str, !!int, !!bool, !!float, !!null, !!map and !!seq"
	}
	return ""
}

// TagProblem returns what docs hold that lo does not stack, or "" (bash:
// addons::_tag_problem): a mapping key with an explicit YAML tag, else an
// explicit tag that is not a core tag (coreTags), such as !!binary,
// !!merge, !!set, !!timestamp, a local tag (!x) or a URI tag. Helm reads
// such a key or value in another way than lo's merge and lo audit: it
// decodes a !!binary key or value, and it applies a key with the tag
// !!merge. The walk is the one of yamlFormsOf. A merge key written as a
// plain << has no explicit tag: lo stacks it as today.
func TagProblem(docs []*yaml.Node) string {
	return yamlFormsOf(docs).tagProblem()
}

// StackTagError returns the error for the first values file of layers that
// holds a YAML tag that lo does not stack (TagProblem), or nil (bash: the
// loop after addons::_value_stack in addons::render). A file that does not
// parse is no error here: the merge reports it.
func StackTagError(layers []ValueLayer) error {
	for _, l := range layers {
		if l.File == "" {
			continue
		}
		docs, err := yqsem.LoadDocs(l.File)
		if err != nil {
			continue
		}
		if p := TagProblem(docs); p != "" {
			return fmt.Errorf("%s holds %s (lo stacks a values file without them)", l.File, p)
		}
	}
	return nil
}

// inlineTagError returns the error when the inline values of the render of
// addonDir hold a YAML tag that lo does not stack (TagProblem), or nil
// (bash: the same check in addons::render). Inline values that do not
// parse are no error here: the merge reports them.
func inlineTagError(addonDir, inline string) error {
	if inline == "" {
		return nil
	}
	dec := yaml.NewDecoder(strings.NewReader(inline + "\n"))
	var docs []*yaml.Node
	for {
		doc := new(yaml.Node)
		err := dec.Decode(doc)
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return nil
		}
		docs = append(docs, doc)
	}
	if p := TagProblem(docs); p != "" {
		return fmt.Errorf("the inline values for %s hold %s (lo stacks values without them)", addonDir, p)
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
