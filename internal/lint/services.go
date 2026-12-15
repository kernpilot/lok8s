package lint

// services.yaml + lok8s.yaml schema validation, plus the drift warnings.
//
// KEEP IN SYNC WITH .lok8s/tilt/Tiltfile  _validate_services_yaml / _validate_service
// -----------------------------------------------------------------------------
// The Tilt extension (.lok8s/tilt/Tiltfile, Starlark) validates the SAME two
// files at `tilt up` time via fail(). These allow-lists MUST mirror the
// Starlark ones so `lo lint` and `tilt up` agree on what is valid.
//
// Why duplicated and not a single shared file: a shared schema file only
// prevents drift if BOTH readers consume it. The Starlark extension hardcodes
// its allow-lists inline (and is owned/edited separately), so a YAML/JSON file
// read only by this side would be drift-theater — it would not keep the
// Starlark copy honest. Until the extension is changed to read the same file,
// the only truthful option is to duplicate the lists HERE, adjacent and
// clearly labelled, so a reviewer can diff the two by eye. The slices below
// are grouped to match the Starlark `_allowed`/`_*_allowed` locals
// one-for-one. (They also mirror the bash `_LINT_*` arrays in .lok8s/libs/lint
// while both implementations ship.)
//
// DELTA (intentional): `components` is a NEW per-service key for multi-image
// services. lint validates it now; the Starlark `_validate_service` does
// not yet iterate it. When the extension gains `components` support, this
// delta disappears — the allow-lists converge again.
// -----------------------------------------------------------------------------

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"gopkg.in/yaml.v3"

	lodriver "github.com/kernpilot/lok8s/internal/driver/lo"
	"github.com/kernpilot/lok8s/internal/fsutil"
	"github.com/kernpilot/lok8s/internal/ui"
	"github.com/kernpilot/lok8s/internal/yqsem"
)

// services.yaml — top-level + sub-block allow-lists.
var (
	lintServicesTop          = []string{"apiVersion", "kind", "metadata", "registry", "defaults", "services"}
	lintServicesRegistry     = []string{"endpoint", "branch", "tag", "prefix", "parallel"}
	lintServicesDefaults     = []string{"build", "dockerfile"}
	lintServiceEntry         = []string{"enabled", "build", "path", "namespace", "dockerfile", "watch", "registry", "image", "patches"}
	lintServiceEntryRegistry = []string{"endpoint", "branch", "tag", "prefix"}

	// per-service lok8s.yaml — top-level + components-entry allow-lists.
	lintLok8sTop       = []string{"build", "ports", "links", "workloads", "tilt", "components"}
	lintLok8sComponent = []string{"name", "build", "ports", "workloads", "links"}
)

// inList is a membership test (bash: _lint_in_list).
func inList(needle string, haystack []string) bool {
	return slices.Contains(haystack, needle)
}

// allowedHint formats an allow-list as a comma-separated hint string
// ("a, b, c"). Bash: _lint_allowed_hint.
func allowedHint(list []string) string {
	return strings.Join(list, ", ")
}

// servicesFile resolves the repo-root services catalog, "" when absent
// (legacy filename fallback mirrors env::services).
func (l *Linter) servicesFile() string {
	svcFile := l.Paths.Base + "/services.yaml"
	if fsutil.IsRegular(svcFile) {
		return svcFile
	}
	svcFile = l.Paths.Base + "/services.base.yaml"
	if fsutil.IsRegular(svcFile) {
		return svcFile
	}
	return ""
}

// services validates the repo-root services.yaml against the top-level
// allow-list, each services.<name> entry, then resolves each enabled
// service's path: and validates the per-service lok8s.yaml there (bash:
// lint::services). Each read goes through the merge keys (<<) as Tilt reads
// services.yaml with yaml.v2 (mergedKeys, mapValue, yqsem.LookupYAML11),
// after the checks of the keys (equalKeyProblem, complexKeyProblem) and of
// the merge keys (mergeKeyProblem). Returns false if
// any errors were found (true also when no services.yaml).
func (l *Linter) services() bool {
	svcFile := l.servicesFile()
	if svcFile == "" {
		return true
	}

	fmt.Fprintln(l.Out, "Validating: services.yaml")
	errs := 0
	root := servicesDoc(svcFile)

	// -- keys twice, keys that are maps or lists, merge keys -- before any
	// read through them: a map with a key twice, a key that is a map or a
	// list, a file that yaml.v2 refuses, whose merge keys cost the bash twin
	// too many map reads, or in which a merge list defines an anchor, is one
	// error, and lint checks nothing else in services.yaml.
	if problem := keyProblem(root, "services.yaml"); problem != "" {
		ui.ErrorTo(l.ErrOut, "  %s", problem)
		ui.ErrorTo(l.ErrOut, "  1 services.yaml/lok8s.yaml validation error(s)")
		return false
	}

	// -- anchors -- an anchor whose value holds an alias of itself: Tilt
	// stops on the file. Each such anchor is one error, and lint goes on:
	// yaml.v3 reads the file without a loop, and mergeKeyProblem
	// stopped lint on a merge key that reads itself.
	for _, a := range selfContainingAnchors(root) {
		ui.ErrorTo(l.ErrOut, "  services.yaml: "+selfAliasText, a)
		errs++
	}

	// -- top-level keys --
	topKeys := mergedKeys(root)
	for _, k := range topKeys {
		if k == "" {
			continue
		}
		if !inList(k, lintServicesTop) {
			ui.ErrorTo(l.ErrOut, "  services.yaml: unknown top-level key '%s' — allowed: %s", k, allowedHint(lintServicesTop))
			errs++
		}
	}

	// -- the blocks: registry, defaults and services must each be a map
	// (also through an alias), as the Tiltfile reads them. mergedKeys and
	// mapValue find no key in a block that is not a map, so lint checks no
	// key of it.
	for _, block := range []string{"registry", "defaults", "services"} {
		errs += l.kindCheck(root, block, "map", block, "a mapping")
	}

	// -- registry block --
	if inList("registry", topKeys) {
		regKeys := mergedKeys(yqsem.LookupYAML11(root, "registry"))
		for _, k := range regKeys {
			if k == "" {
				continue
			}
			if !inList(k, lintServicesRegistry) {
				ui.ErrorTo(l.ErrOut, "  services.yaml: unknown key 'registry.%s' — allowed: %s", k, allowedHint(lintServicesRegistry))
				errs++
			}
		}
		errs += l.kindCheck(yqsem.LookupYAML11(root, "registry"), "parallel", "count", "registry.parallel", "a non-negative integer in digits")
	}

	// -- defaults block --
	if inList("defaults", topKeys) {
		defKeys := mergedKeys(yqsem.LookupYAML11(root, "defaults"))
		for _, k := range defKeys {
			if k == "" {
				continue
			}
			if !inList(k, lintServicesDefaults) {
				ui.ErrorTo(l.ErrOut, "  services.yaml: unknown key 'defaults.%s' — allowed: %s", k, allowedHint(lintServicesDefaults))
				errs++
			}
		}
		errs += l.dockerfileText(yqsem.LookupYAML11(root, "defaults"), "defaults.dockerfile")
		errs += l.kindCheck(yqsem.LookupYAML11(root, "defaults"), "build", "bool", "defaults.build", "a bool")
	}

	// -- per-service entries --
	svcNames := mergedKeys(yqsem.LookupYAML11(root, "services"))
	for _, name := range svcNames {
		if name == "" {
			continue
		}
		// An entry must be a map (also through an alias), as the Tiltfile
		// checks. lint checks no key of an entry that is not a map, and not
		// the lok8s.yaml of its path.
		if l.kindCheck(yqsem.LookupYAML11(root, "services"), name, "map", "services."+name, "a mapping") > 0 {
			errs++
			continue
		}
		entry := yqsem.LookupYAML11(root, "services", name)
		entryKeys := mergedKeys(entry)
		for _, k := range entryKeys {
			if k == "" {
				continue
			}
			if !inList(k, lintServiceEntry) {
				ui.ErrorTo(l.ErrOut, "  services.yaml: unknown key 'services.%s.%s' — allowed: %s", name, k, allowedHint(lintServiceEntry))
				errs++
			}
		}

		// image XOR registry (a full pin bypasses registry config).
		hasImage := inList("image", entryKeys)
		hasRegistry := inList("registry", entryKeys)
		if hasImage && hasRegistry {
			ui.ErrorTo(l.ErrOut, "  services.yaml: services.%s: 'image' and 'registry' are mutually exclusive", name)
			errs++
		}

		// per-service registry: a map, as the Tiltfile checks, then its
		// sub-keys (mergedKeys finds none in a registry that is not a map).
		errs += l.kindCheck(entry, "registry", "map", "services."+name+".registry", "a mapping")
		if hasRegistry {
			sregKeys := mergedKeys(yqsem.LookupYAML11(entry, "registry"))
			for _, k := range sregKeys {
				if k == "" {
					continue
				}
				if !inList(k, lintServiceEntryRegistry) {
					ui.ErrorTo(l.ErrOut, "  services.yaml: unknown key 'services.%s.registry.%s' — allowed: %s", name, k, allowedHint(lintServiceEntryRegistry))
					errs++
				}
			}
		}

		errs += l.dockerfileText(entry, "services."+name+".dockerfile")
		// watch, build and image, when the key is there, as the Tiltfile
		// checks them: a list, a bool, and text. An empty image is an error
		// too: lo env reads it as no pin, but the Tiltfile reads it as a pin
		// and does not build the service.
		errs += l.kindCheck(entry, "watch", "list", "services."+name+".watch", "a list")
		errs += l.kindCheck(entry, "build", "bool", "services."+name+".build", "a bool")
		errs += l.kindCheck(entry, "image", "text", "services."+name+".image", "a non-empty string")
		errs += l.servicePathText(entry, name)

		// Resolve path: and validate the per-service lok8s.yaml.
		spath := servicePath(root, name)
		lok8sFile := l.Paths.Base + "/" + strings.TrimPrefix(spath, "./") + "/lok8s.yaml"
		if fsutil.IsRegular(lok8sFile) {
			errs += l.lok8sYAML(name, lok8sFile)
		}
	}

	if errs == 0 {
		fmt.Fprintln(l.Out, "  OK")
		return true
	}
	ui.ErrorTo(l.ErrOut, "  %d services.yaml/lok8s.yaml validation error(s)", errs)
	return false
}

// mergeValueText is the problem line of a merge value that yaml.v2
// refuses (mergeKeyProblem).
const mergeValueText = "a merge key (<<) in %s has a value that is not a map, an alias of a map or a list of maps, so lo lint does not check %s. Correct the merge key."

// mergeAnchorText is the problem line of an anchor that a merge list
// defines (mergeKeyProblem): the file, the anchor, the file.
const mergeAnchorText = "a merge list (<<: [...]) in %s defines the anchor &%s, so lo lint does not check %s. Define the anchor outside the merge list."

// equalKeyText is the problem line of a map with a key twice
// (equalKeyProblem): the map, the file, the key, the line of its second
// entry, the file, and the fix (equalKeyFix or equalMergeKeyFix).
const equalKeyText = "%s in %s has the key '%s' twice (the second one at line %d), so lo lint does not check %s. %s"

// equalKeyFix is the fix of equalKeyText for each key but the merge key.
const equalKeyFix = "Write each key once."

// equalMergeKeyFix is the fix of equalKeyText for two plain merge keys
// (<<, the tag !!merge): one merge list with the later map first. In Tilt
// (yaml.v2), of two merge keys the later one wins, but in a merge list the
// first map wins.
const equalMergeKeyFix = "Write one merge key with a list that puts the later map first: '<<: *a' and '<<: *b' become '<<: [*b, *a]'."

// equalKeyNULText is the problem line of a map with a key twice when the
// key or the path of the map holds a NUL character (equalKeyProblem): the
// file, the line of the second entry, the file. yq -0 cannot give such a
// value, so the bash twin names the line only.
const equalKeyNULText = "a map in %s has a key twice (the second one at line %d). The key or the path of the map holds a NUL character, so lo lint does not check %s. Write each key once."

// keyProblem is the first problem of the keys of a services.yaml, in the
// order that services and drift check them: a key twice (equalKeyProblem),
// a key that is a map or a list (complexKeyProblem), then the merge keys
// (mergeKeyProblem). It is "" when the keys read as Tilt reads them.
func keyProblem(root *yaml.Node, file string) string {
	if problem := equalKeyProblem(root, file); problem != "" {
		return problem
	}
	if problem := complexKeyProblem(root, file); problem != "" {
		return problem
	}
	return mergeKeyProblem(root, file)
}

// equalKeyProblem checks the keys of the maps of services.yaml, or of a
// per-service lok8s.yaml (lok8sRead), and returns the problem line of the
// first map, in the order of the file, that has two keys with the same
// text, or "". The text of a key is its Value: the text of a scalar (`x`
// and 'x' are the same key, and so are `1` and "1", and two merge keys <<),
// the name of an alias, and no text for a map or a list. That is how yq
// holds a key: it keeps one entry of the text, and `...` and a path read do
// not see the entries before the last one. lo lint compares the text only,
// so `1` and "1" are one key here, although YAML reads two keys. The walk
// visits a map before the maps in it, and each key before its value, as
// `...` of yq does. It does not follow an alias. The path of the map joins
// the keys and the list indexes on the way to it with ".", as `path` of yq
// gives them: a key that is a map or a list adds "". The top level has no
// path and is "the top-level map". A map with the path "" is a key of the
// top-level map, "the map in a key of the top-level map", or the value of
// the empty key "" of the top-level map,
// "the map under the empty key of the top-level map" (yq: is_key). Two
// plain merge keys (the tag !!merge) get equalMergeKeyFix. A key "<<" in
// quotes or with a tag is a text key for Tilt, so a pair with such a key
// gets equalKeyFix. A NUL character in the key or the path gives
// equalKeyNULText, as the bash twin cannot read such a value from yq. A map
// or a list with the tag !!null is a leaf: yq reads such a node as a null
// scalar, and `...` does not walk into it, so the bash twin does not check
// the keys in it. The root of the document is not such a leaf: yq reads a
// root map or list with the tag !!null as a list of the nodes in it (the
// keys and the values of a map, each with the path that it has in a map
// with no tag). So the walk checks no key of such a root map, and walks the
// nodes in such a root as in a root with no tag. file names the file in the
// line: "services.yaml", or "lok8s.yaml (<service>)". Bash twin:
// lint::_equal_keys.
func equalKeyProblem(root *yaml.Node, file string) string {
	var problem string
	var walk func(n *yaml.Node, path []string, isKey bool) bool
	walk = func(n *yaml.Node, path []string, isKey bool) bool {
		if n == nil || (n.ShortTag() == "!!null" && n != root) {
			return false
		}
		next := func(step string) []string { return append(slices.Clip(path), step) }
		switch n.Kind {
		case yaml.MappingNode:
			seen := map[string]*yaml.Node{}
			for i := 0; i+1 < len(n.Content) && n.ShortTag() != "!!null"; i += 2 {
				k := n.Content[i]
				first, twice := seen[k.Value]
				if !twice {
					seen[k.Value] = k
					continue
				}
				pathText := strings.Join(path, ".")
				if strings.ContainsRune(pathText, 0) || strings.ContainsRune(k.Value, 0) {
					problem = fmt.Sprintf(equalKeyNULText, file, k.Line, file)
					return true
				}
				where := "the map " + pathText
				switch {
				case len(path) == 0:
					where = "the top-level map"
				case pathText == "" && isKey:
					where = "the map in a key of the top-level map"
				case pathText == "":
					where = "the map under the empty key of the top-level map"
				}
				fix := equalKeyFix
				if first.ShortTag() == "!!merge" && k.ShortTag() == "!!merge" {
					fix = equalMergeKeyFix
				}
				problem = fmt.Sprintf(equalKeyText, where, file, k.Value, k.Line, file, fix)
				return true
			}
			for i := 0; i+1 < len(n.Content); i += 2 {
				p := next(n.Content[i].Value)
				if walk(n.Content[i], p, true) || walk(n.Content[i+1], p, false) {
					return true
				}
			}
		case yaml.SequenceNode:
			for i, c := range n.Content {
				if walk(c, next(strconv.Itoa(i)), false) {
					return true
				}
			}
		}
		return false
	}
	walk(root, nil, false)
	return problem
}

// complexKeyText is the problem line of a key that is a map or a list
// (complexKeyProblem): the file, the line of the key, the file. The text in
// the parentheses is the error of yaml.v2.
const complexKeyText = "a key in %s at line %d is a map or a list, and Tilt stops on such a key (invalid map key), so lo lint does not check %s. Write the key as text."

// complexKeyProblem checks the keys of services.yaml, or of a document of a
// per-service lok8s.yaml (lok8sRead), and returns the problem line of the
// first key that is a map or a list, in the order of the file, or "". Tilt
// reads both files with yaml.v2, which stops on such a key: "invalid map
// key". yaml.v3 and yq read the key. Its Value has no text, so without
// this check mergedKeys gives "" for it and lint skips it, and the bash twin
// names it with its YAML text, one "unknown key" line for each line of a
// block key. The walk
// is that of equalKeyProblem: each node before the nodes in it, each key
// before its value, into a key, and no alias followed. A map or a list with
// the tag !!null is a leaf, as yq reads it as a null scalar, but the root
// of the document is not. So a key with the tag !!null passes, and so does
// an alias key: yq gives no map or list for them. The caller checks the
// keys twice first (equalKeyProblem): two such keys in one map have the
// same text "". file names the file in the line, as in equalKeyProblem.
// Bash twin: lint::_complex_keys.
func complexKeyProblem(root *yaml.Node, file string) string {
	line := 0
	var walk func(n *yaml.Node) bool
	walk = func(n *yaml.Node) bool {
		if n == nil || (n.ShortTag() == "!!null" && n != root) {
			return false
		}
		if n.Kind != yaml.MappingNode && n.Kind != yaml.SequenceNode {
			return false
		}
		for i, c := range n.Content {
			isKey := n.Kind == yaml.MappingNode && i%2 == 0
			if isKey && c.ShortTag() != "!!null" && (c.Kind == yaml.MappingNode || c.Kind == yaml.SequenceNode) {
				line = c.Line
				return true
			}
			if walk(c) {
				return true
			}
		}
		return false
	}
	if !walk(root) {
		return ""
	}
	return fmt.Sprintf(complexKeyText, file, line, file)
}

// mergeKeyProblem checks the merge keys (<<) of services.yaml, or of a
// per-service lok8s.yaml (lok8sRead), before the reads of services, drift
// and lok8sYAML go through them, and returns the problem line, or "" when
// the reads can go on. file names the file in the line, as in
// equalKeyProblem. The caller checks the keys first (equalKeyProblem): the
// bash twin reads one entry of a key that a map has twice with yq, so its
// checks here would not see the others. First the merge keys
// (yqsem.CheckYAML11Merges): a merge value that yaml.v2
// refuses and a merge cycle, which Tilt stops on, and a map whose merge
// keys cost more than lodriver.MaxMergeReads map reads. On a cycle, yq
// recurses until the memory runs out, and a doubling chain costs it
// minutes. Then an anchor that a merge list defines: the bash twin
// reverses each merge list in its copy of the file (lint::_merge_copy),
// and the reverse would move the anchor. Last, a merge key that reads
// itself (mergeReadsItself): Tilt stops on the alias that closes the loop,
// and explode(.) of yq recurses on it until the memory runs out. This is a
// merge cycle too. Bash twin: lint::_merges.
func mergeKeyProblem(root *yaml.Node, file string) string {
	err := yqsem.CheckYAML11Merges(root, lodriver.MaxMergeReads)
	if anchor, ok := errors.AsType[*yqsem.MergeAnchorError](err); ok {
		return fmt.Sprintf(mergeAnchorText, file, anchor.Anchor, file)
	}
	switch {
	case err == nil:
		if mergeReadsItself(root) {
			return fmt.Sprintf(mergeCycleText, file, file)
		}
		return ""
	case errors.Is(err, yqsem.ErrMergeValue):
		return fmt.Sprintf(mergeValueText, file, file)
	case errors.Is(err, yqsem.ErrMergeCycle):
		return fmt.Sprintf(mergeCycleText, file, file)
	default:
		return fmt.Sprintf(mergeReadsText, file, lodriver.MaxMergeReads, file)
	}
}

// selfAliasText is the problem of an anchor whose value holds an alias of
// itself (selfContainingAnchors), with the anchor as its argument. The
// text in the parentheses is the error of yaml.v2.
const selfAliasText = "the value of the anchor &%[1]s holds the alias *%[1]s, and Tilt stops on such a file (anchor '%[1]s' value contains itself). Remove the alias."

// selfContainingAnchors lists the anchor of each node of services.yaml, or
// of a per-service lok8s.yaml (lok8sRead), whose value holds an alias of
// that node, each name once, in the order of the document. Tilt reads both
// files with yaml.v2. yaml.v2 decodes the
// whole file, and an alias decodes the node that it names, so it stops on
// such a node: "anchor 'x' value contains itself". An alias names the node
// of the last anchor of its name before it (the Alias of yaml.v3), so an
// alias after an inner anchor of the same name names the inner node. The
// walk includes the keys: yaml.v2 also decodes a key that is an alias of
// its own map. In services.yaml, mergeKeyProblem stops lint before this
// check on a merge key that such an alias brings back to itself
// (mergeReadsItself). In a lok8s.yaml (lok8sRead), only equalKeyProblem
// runs before this check, and such a merge key gives an anchor of itself
// here.
// Bash twin: lint::_self_aliases (lint::_alias_walk self).
func selfContainingAnchors(root *yaml.Node) []string {
	if root == nil {
		return nil
	}
	open := map[*yaml.Node]bool{}
	cyclic := map[*yaml.Node]bool{}
	var mark func(n *yaml.Node)
	mark = func(n *yaml.Node) {
		if n.Kind == yaml.AliasNode {
			if open[n.Alias] {
				cyclic[n.Alias] = true
			}
			return
		}
		open[n] = true
		for _, c := range n.Content {
			mark(c)
		}
		delete(open, n)
	}
	mark(root)

	var names []string
	seen := map[string]bool{}
	var list func(n *yaml.Node)
	list = func(n *yaml.Node) {
		if cyclic[n] && !seen[n.Anchor] {
			seen[n.Anchor] = true
			names = append(names, n.Anchor)
		}
		if n.Kind == yaml.AliasNode {
			return
		}
		for _, c := range n.Content {
			list(c)
		}
	}
	list(root)
	return names
}

// mergeReadsItself reports whether a merge key of services.yaml reads
// itself. Here a merge key is a key << with an alias or a list of aliases
// as its value, also a key "<<" in quotes: Tilt reads that key as text,
// but explode(.) of yq merges it. A merge key reads itself when the node
// that its alias names holds the merge key, or holds an alias whose node
// holds it, through any number of aliases (readsFrom). explode(.) of yq
// then recurses until the memory runs out. Only an alias in its own
// anchor closes such a loop, so a document without one
// (selfContainingAnchors) passes at once. Else each merged node is read
// once. Bash twin: lint::_alias_walk (merge). Its last step,
// lint::_merge_cycle, finds such a merge key in one search of the graph
// of the aliases, with the same result: two bats tests compare it with a
// read of each merged node, as here.
func mergeReadsItself(root *yaml.Node) bool {
	if len(selfContainingAnchors(root)) == 0 {
		return false
	}
	merges := map[*yaml.Node][]*yaml.Node{}
	var merged []*yaml.Node
	var walk func(n *yaml.Node)
	walk = func(n *yaml.Node) {
		if n.Kind == yaml.AliasNode {
			return
		}
		for i := 0; n.Kind == yaml.MappingNode && i+1 < len(n.Content); i += 2 {
			if k := n.Content[i]; k.Kind != yaml.ScalarNode || k.Value != "<<" {
				continue
			}
			items := []*yaml.Node{n.Content[i+1]}
			if v := n.Content[i+1]; v.Kind == yaml.SequenceNode {
				items = v.Content
			}
			for _, a := range items {
				if a.Kind != yaml.AliasNode || a.Alias == nil {
					continue
				}
				if _, ok := merges[a.Alias]; !ok {
					merged = append(merged, a.Alias)
				}
				merges[a.Alias] = append(merges[a.Alias], a)
			}
		}
		for _, c := range n.Content {
			walk(c)
		}
	}
	walk(root)
	for _, t := range merged {
		read := readsFrom(t)
		for _, a := range merges[t] {
			if read[a] {
				return true
			}
		}
	}
	return false
}

// readsFrom lists the nodes that a read of n reads: n, each node in it,
// and through each alias the node that the alias names, and so on.
func readsFrom(n *yaml.Node) map[*yaml.Node]bool {
	read := map[*yaml.Node]bool{}
	todo := []*yaml.Node{n}
	for len(todo) > 0 {
		c := todo[len(todo)-1]
		todo = todo[:len(todo)-1]
		if c == nil || read[c] {
			continue
		}
		read[c] = true
		if c.Kind == yaml.AliasNode {
			todo = append(todo, c.Alias)
		} else {
			todo = append(todo, c.Content...)
		}
	}
	return read
}

// mergedKeys lists the keys of the map m as Tilt reads services.yaml: its
// own keys and the keys of the maps that its merge keys (<<) name, each key
// once, without the merge keys (yqsem.MapKeysYAML11). Thus a key that only
// a merge key gives is checked under the map that merges it. A value that
// is not a map has no keys. Bash twin: lint::_keys.
func mergedKeys(m *yaml.Node) []string {
	keys, _, _ := yqsem.MapKeysYAML11(m)
	return keys
}

// mapValue reads key from the map m as Tilt reads services.yaml: through
// the merge keys (<<) in the order of yaml.v2 (yqsem.MapValueYAML11). v is
// the value as the file writes it (an alias stays an alias, as a yq path
// read gives it), and found reports a key that is there, also with a null
// value. Bash twin: the yq path reads of the copy of lint::_merge_copy, and
// lint::_has.
func mapValue(m *yaml.Node, key string) (v *yaml.Node, found bool) {
	v, found, _ = yqsem.MapValueYAML11(m, key)
	return v, found
}

// dockerfileText checks the dockerfile of m (the defaults or the entry of
// a service), when the key is there: it must be the text service or
// production. The Tiltfile refuses each other value, a null and a boolean
// false too. field is the name of the field in the error. It returns the
// number of errors it printed (0 or 1).
func (l *Linter) dockerfileText(m *yaml.Node, field string) int {
	if _, found := mapValue(m, "dockerfile"); !found {
		return 0
	}
	isKind := func(v string) bool { return v == "service" || v == "production" }
	ok, shown := textField(m, "dockerfile", isKind)
	if ok {
		return 0
	}
	ui.ErrorTo(l.ErrOut, "  services.yaml: %s must be 'service' or 'production', got %s", field, shown)
	return 1
}

// servicePathText checks the path of the service name, when the key is
// there: it must be text that is not empty. The Tiltfile reads each other
// value as text (false as False, a null as None, "" as the root), but
// servicePath takes a null, a boolean false and "" as ./<name>. It returns
// the number of errors it printed (0 or 1).
func (l *Linter) servicePathText(entry *yaml.Node, name string) int {
	if _, found := mapValue(entry, "path"); !found {
		return 0
	}
	ok, shown := textField(entry, "path", func(v string) bool { return v != "" })
	if ok {
		return 0
	}
	ui.ErrorTo(l.ErrOut, "  services.yaml: services.%s.path must be a non-empty string, got %s", name, shown)
	return 1
}

// textField checks a field of services.yaml that the Tiltfile reads as
// text (bash: lint::_text_field). ok is true when the field of m under key
// is a scalar that valid accepts, with the tag !!str or the non-specific
// tag ! (services marks it: yqsem.MarkNonSpecificTags), and that Tilt does
// not read as a boolean (yqsem.YAML11BoolValue: the plain `yes` and `Off`
// are booleans). yaml.v2, which Tilt reads services.yaml with, reads a
// scalar with the tag ! as text (`! 1` is the text 1). shown names the
// value as shownValue does.
func textField(m *yaml.Node, key string, valid func(string) bool) (ok bool, shown string) {
	v, _ := mapValue(m, key)
	_, isBool := yqsem.YAML11BoolValue(v)
	text := v != nil && v.Kind == yaml.ScalarNode && (v.Tag == "!!str" || v.Tag == "!") && !isBool
	return text && valid(v.Value), shownValue(v)
}

// countText is the text of a count: digits only.
var countText = regexp.MustCompile(`^[0-9]+$`)

// kindField checks a field of services.yaml that the Tiltfile checks by
// its type (bash: lint::_kind_field). ok is true when the field of m under
// key is of the kind:
//   - "map" or "list": a map or a list, also through an alias, which yq
//     and the Tiltfile follow.
//   - "bool": a scalar that Tilt reads as a boolean (yqsem.YAML11BoolValue):
//     Tilt reads YAML 1.1, so a plain `yes` or `off` is one, and `! true`
//     (the tag "!") is text.
//   - "count": a scalar with the tag !!int, in digits only (`! 5` has the
//     tag "!": it is text). The Tiltfile refuses an integer below 0, and lo
//     image refuses each value of registry.parallel that is not digits.
//   - "text": a string that is not empty (textField).
//
// yq -r prints an alias to a scalar as *name, so that alias is no bool, no
// count and no text. shown names the value as shownValue does.
func kindField(m *yaml.Node, key, kind string) (ok bool, shown string) {
	v, _ := mapValue(m, key)
	if kind == "text" {
		return textField(m, key, func(s string) bool { return s != "" })
	}
	if d := yqsem.Deref(v); d != nil {
		switch kind {
		case "map":
			ok = d.Kind == yaml.MappingNode
		case "list":
			ok = d.Kind == yaml.SequenceNode
		case "bool":
			_, ok = yqsem.YAML11BoolValue(v)
		case "count":
			ok = v.Kind == yaml.ScalarNode && v.Tag == "!!int" && countText.MatchString(v.Value)
		}
	}
	return ok, shownValue(v)
}

// kindCheck checks the value of key in the map m, when the key is there,
// with kindField (bash: lint::_kind_check). A value of another kind is the
// error "<field> must be <want>, got <value>". It returns the number of
// errors it printed (0 or 1).
func (l *Linter) kindCheck(m *yaml.Node, key, kind, field, want string) int {
	if _, found := mapValue(m, key); !found {
		return 0
	}
	ok, shown := kindField(m, key, kind)
	if ok {
		return 0
	}
	ui.ErrorTo(l.ErrOut, "  services.yaml: %s must be %s, got %s", field, want, shown)
	return 1
}

// shownValue names a value of services.yaml for an error of lint (bash:
// lint::_shown): "a map" or "a list" (also with a tag, as `! [a]`), else
// 'v', with v as yq -r prints it (an alias as *name, a null as the file
// writes it). No value shows as two single quotes.
func shownValue(v *yaml.Node) string {
	switch {
	case v == nil:
		return "''"
	case v.Kind == yaml.MappingNode:
		return "a map"
	case v.Kind == yaml.SequenceNode:
		return "a list"
	case v.Kind == yaml.AliasNode:
		return "'*" + v.Value + "'"
	}
	return "'" + v.Value + "'"
}

// servicePath resolves a service's path: (bash: lint::_service_path, yq -r
// '(.services."<n>".path | <the node that an alias names>) // "./<n>"' on
// the first document of the file of lint::_merge_copy, with the extra
// empty/"null" belt-and-braces re-default). The read goes through the merge keys (<<) in the order of
// yaml.v2 (yqsem.LookupYAML11), and an alias path reads as the value that it
// names, as Tilt reads it.
func servicePath(root *yaml.Node, name string) string {
	spath := valueOr(yqsem.LookupYAML11(root, "services", name, "path"), "./"+name)
	if spath == "" || spath == "null" {
		spath = "./" + name
	}
	return spath
}

// lok8sYAML validates one lok8s.yaml against the bare schema (bash:
// lint::lok8s_yaml). `build` is required UNLESS `components` is present (the
// two are mutually exclusive). When `components` is present, each entry needs
// `name` + `build`. The reads go through the file as Tilt reads it with
// read_yaml (yaml.v2): the one document that is not null, the merge keys
// (<<) in the order of yaml.v2 (lok8sRead, mergedKeys,
// yqsem.LookupYAML11), and an alias. Returns the number of errors found.
func (l *Linter) lok8sYAML(name, file string) int {
	errs := 0

	// -- the read -- the keys twice, the keys that are maps or lists, the
	// aliases of other documents, the documents, the anchors and the merge
	// keys of the file, in this order (lok8sRead). Each problem there is an
	// error, and lint checks nothing else in this file.
	root, problems := lok8sRead(name, file)
	for _, p := range problems {
		ui.ErrorTo(l.ErrOut, "  %s", p)
	}
	if len(problems) > 0 {
		return len(problems)
	}

	keys := mergedKeys(root)
	for _, k := range keys {
		if k == "" {
			continue
		}
		if !inList(k, lintLok8sTop) {
			ui.ErrorTo(l.ErrOut, "  lok8s.yaml (%s): unknown key '%s' — allowed: %s", name, k, allowedHint(lintLok8sTop))
			errs++
		}
	}

	hasBuild := inList("build", keys)
	hasComponents := inList("components", keys)

	// build and components are mutually exclusive; exactly one must be present.
	if hasBuild && hasComponents {
		ui.ErrorTo(l.ErrOut, "  lok8s.yaml (%s): 'build' and 'components' are mutually exclusive", name)
		errs++
	} else if !hasBuild && !hasComponents {
		ui.ErrorTo(l.ErrOut, "  lok8s.yaml (%s): 'build' is required (or use 'components')", name)
		errs++
	}

	// Validate each components[] entry: name + build required.
	if hasComponents {
		comps := yqsem.LookupYAML11(root, "components")
		// mikefarah yq emits '!!seq' for lists; the bash tolerates a bare
		// 'seq' too — moot here, the tag reader always yields the !! form.
		if normTag(comps) != "!!seq" {
			ui.ErrorTo(l.ErrOut, "  lok8s.yaml (%s): 'components' must be a list", name)
			errs++
		} else {
			for i, comp := range yqsem.SeqItems(comps) {
				cname := valueOr(yqsem.LookupYAML11(comp, "name"), "")
				if cname == "" || cname == "null" {
					ui.ErrorTo(l.ErrOut, "  lok8s.yaml (%s): components[%d] is missing required 'name'", name, i)
					errs++
					cname = strconv.Itoa(i)
				}
				// build required on each component.
				cbuild := valueOr(yqsem.LookupYAML11(comp, "build"), "")
				if cbuild == "" || cbuild == "null" {
					ui.ErrorTo(l.ErrOut, "  lok8s.yaml (%s): components[%s] is missing required 'build'", name, cname)
					errs++
				}
				// component entry keys.
				ckeys := mergedKeys(comp)
				for _, k := range ckeys {
					if k == "" {
						continue
					}
					if !inList(k, lintLok8sComponent) {
						ui.ErrorTo(l.ErrOut, "  lok8s.yaml (%s): components[%s].%s unknown — allowed: %s", name, cname, k, allowedHint(lintLok8sComponent))
						errs++
					}
				}
			}
		}
	}

	return errs
}

// lok8sRead reads a per-service lok8s.yaml as Tilt reads it with read_yaml
// (yaml.v2), and returns the document that the reads of lok8sYAML and
// drift go to: the one document that is not null (lok8sDoc). Before that,
// the checks that stop the reads, each a problem line:
//
//   - a map with a key twice in a document (lok8sEqualKeys): the bash twin
//     reads the file with yq, which keeps one entry of the key, so its
//     walks of the aliases and the anchors and its reads would not see the
//     entries before it.
//   - a key that is a map or a list in a document (lok8sComplexKeys):
//     Tilt stops on such a file.
//   - an alias of an anchor in another document (foreignAliasText), one
//     line for each alias name: Tilt decodes each document alone, so it
//     stops on such a file. Also in a document that is null. Tilt decodes
//     each document before it counts them, so this check comes before the
//     count.
//   - more than one document that is not null (lok8sDocsText): Tilt stops
//     on such a file.
//   - an anchor whose value holds an alias of itself (selfAliasText), one
//     line for each: Tilt stops on such a file (read_yaml decodes it with
//     yaml.v2). The bash twin reads the file with yq path reads, and such a
//     read through a merge key that reads its own map recurses until the
//     memory runs out.
//   - a merge key that Tilt refuses or that costs too many reads
//     (mergeKeyProblem), as in services.yaml.
//
// With a problem the document is nil. Bash twin: lint::_lok8s_read.
func lok8sRead(name, file string) (*yaml.Node, []string) {
	label := "lok8s.yaml (" + name + ")"
	src, docs := lok8sDocs(file)
	if problem := lok8sEqualKeys(src, docs, label); problem != "" {
		return nil, []string{problem}
	}
	if problem := lok8sComplexKeys(docs, label); problem != "" {
		return nil, []string{problem}
	}
	var problems []string
	for _, a := range foreignAliases(docs) {
		problems = append(problems, label+": "+fmt.Sprintf(foreignAliasText, a))
	}
	if len(problems) > 0 {
		return nil, problems
	}
	root, many := lok8sDoc(file)
	if many {
		return nil, []string{label + ": " + lok8sDocsText}
	}
	for _, a := range selfContainingAnchors(root) {
		problems = append(problems, label+": "+fmt.Sprintf(selfAliasText, a))
	}
	if len(problems) > 0 {
		return nil, problems
	}
	if problem := mergeKeyProblem(root, label); problem != "" {
		return nil, []string{problem}
	}
	return root, nil
}

var driftTiltRe = regexp.MustCompile(`(docker_build|k8s_yaml)\(`)

// servicesDoc is the first document of services.yaml (firstDoc), with the
// mark of the non-specific tag !. Tilt reads services.yaml with yaml.v2,
// which reads a scalar with that tag as text (`build: ! true` is the text
// true, and `path: ! false` is the path false). yaml.v3 hides the tag, so
// set it from the source, as yq keeps it (bash: lint::_kind_tag, and the
// `//` of the path in lint::drift). services and drift read the file
// through it, so both read a value with the tag ! the same way.
func servicesDoc(svcFile string) *yaml.Node {
	root := firstDoc(svcFile)
	if src, err := os.ReadFile(svcFile); err == nil {
		yqsem.MarkNonSpecificTags(src, root)
	}
	return root
}

// lok8sDocsText is the problem line of a per-service lok8s.yaml with more
// than one YAML document that is not null (lok8sDoc). The text in the
// parentheses is the error of read_yaml in Tilt.
const lok8sDocsText = "the file has more than one YAML document that is not null, and Tilt stops on such a file (expected a yaml document but found a yaml stream). Keep one document."

// foreignAliasText is the problem of an alias of an anchor in another YAML
// document (foreignAliases), with the alias name as its argument. The text
// in the parentheses is the error of yaml.v2.
const foreignAliasText = "the alias *%[1]s names an anchor of another YAML document, and Tilt stops on such a file (unknown anchor '%[1]s' referenced). Put the anchor in the document of the alias."

// lok8sDocs decodes each document of a per-service lok8s.yaml, in the
// order of the file, and returns them with the text of the file. The read
// stops at the first document that does not parse and keeps the documents
// before it, as in lok8sDoc.
func lok8sDocs(file string) ([]byte, []*yaml.Node) {
	src, err := os.ReadFile(file)
	if err != nil {
		return nil, nil
	}
	var docs []*yaml.Node
	dec := yaml.NewDecoder(bytes.NewReader(src))
	for {
		doc := &yaml.Node{}
		if dec.Decode(doc) != nil {
			return src, docs
		}
		docs = append(docs, doc)
	}
}

// lok8sEqualKeys is the problem of the first map with a key twice in the
// documents of a per-service lok8s.yaml (lok8sDocs), in the order of the
// file, or "". It reads each document as lok8sDoc reads it, with the
// non-specific tags marked (equalKeyProblem). Bash twin: the step "keys
// twice" of lint::_lok8s_read.
// The root of each document is its docRoot: the check does not follow a
// root that is an alias into the document of its anchor.
func lok8sEqualKeys(src []byte, docs []*yaml.Node, label string) string {
	for _, doc := range docs {
		d := docRoot(doc)
		yqsem.MarkNonSpecificTags(src, d)
		if problem := equalKeyProblem(d, label); problem != "" {
			return problem
		}
	}
	return ""
}

// lok8sComplexKeys is the problem of the first key that is a map or a list
// in the documents of a per-service lok8s.yaml (lok8sDocs), in the order of
// the file, or "" (complexKeyProblem). The caller checks the keys twice
// first (lok8sEqualKeys). Bash twin: the step "keys that are maps or lists"
// of lint::_lok8s_read.
// The root of each document is its docRoot, as in lok8sEqualKeys.
func lok8sComplexKeys(docs []*yaml.Node, label string) string {
	for _, doc := range docs {
		if problem := complexKeyProblem(docRoot(doc), label); problem != "" {
			return problem
		}
	}
	return ""
}

// docRoot is the root node of a document of lok8sDocs as `...` of yq walks
// it: the node in the document node, and nil for a root that is an alias.
// `...` does not follow an alias, and the anchor of such a root is in
// another document (foreignAliases names it). yqsem.Deref follows the
// alias, so a check through it would read the node of the other document,
// also one that `...` reads as null there (a map with the tag !!null in a
// map).
func docRoot(doc *yaml.Node) *yaml.Node {
	if doc != nil && doc.Kind == yaml.DocumentNode {
		if len(doc.Content) == 0 {
			return nil
		}
		doc = doc.Content[0]
	}
	if doc == nil || doc.Kind == yaml.AliasNode {
		return nil
	}
	return doc
}

// foreignAliases lists the name of each alias of a per-service lok8s.yaml
// (the documents of lok8sDocs) whose anchor is in another document of the
// file, each name once, in the order of the file. Tilt splits the file into
// its documents and decodes each one alone (read_yaml: NewYAMLReader of
// k8s.io/apimachinery, then yaml.v2, whose anchors belong to one document),
// so such an alias stops it: "unknown anchor 'x' referenced". yaml.v3
// decodes the documents of one stream with one set of anchors, as yq does,
// so the alias gets the node of the other document. The walk includes the
// keys, and it does not go through an alias. Bash twin:
// lint::_foreign_aliases.
func foreignAliases(docs []*yaml.Node) []string {
	var names []string
	said := map[string]bool{}
	for _, doc := range docs {
		in := map[*yaml.Node]bool{}
		var mark func(n *yaml.Node)
		mark = func(n *yaml.Node) {
			in[n] = true
			if n.Kind == yaml.AliasNode {
				return
			}
			for _, c := range n.Content {
				mark(c)
			}
		}
		mark(doc)
		var walk func(n *yaml.Node)
		walk = func(n *yaml.Node) {
			if n.Kind == yaml.AliasNode {
				if !in[n.Alias] && !said[n.Value] {
					said[n.Value] = true
					names = append(names, n.Value)
				}
				return
			}
			for _, c := range n.Content {
				walk(c)
			}
		}
		walk(doc)
	}
	return names
}

// lok8sDoc reads a per-service lok8s.yaml as Tilt reads it with read_yaml:
// each document of the file, without the documents that are null (an
// empty document, a comment only, ~, and a map or a list with the tag
// !!null). It returns the one document that is left. With none left, it
// returns the first document that is not empty (emptyDoc), as the bash twin
// reads the document 0 of yq. The non-specific tags are marked as yq keeps
// them (yqsem.MarkNonSpecificTags): `! <<` is a key "<<", not a merge key.
// Tilt (yaml.v2) reads a map with the tag !!null as a map, so for a file
// whose only document is such a map, both twins read its keys, as Tilt
// does.
// many is true when more than one document is left: Tilt stops on such a
// file. The read stops at the first document that does not parse and
// keeps the documents before it, as yq gives them. yaml.v3 and yq split
// some files in other documents: `---` twice before the first document is
// an empty document for yaml.v3 only, and both give the same documents
// that are not null. But text after a document end marker (`...`) without
// `---` is a new document for yq and a parse error for yaml.v3, and Tilt
// splits at the lines `---` only. So the twins read other documents from
// such a file (a row of the deviations catalogue in
// docs/reference/go-migration.md). Bash twin: the documents step of
// lint::_lok8s_read.
func lok8sDoc(file string) (root *yaml.Node, many bool) {
	src, err := os.ReadFile(file)
	if err != nil {
		return nil, false
	}
	dec := yaml.NewDecoder(bytes.NewReader(src))
	var first *yaml.Node
	for {
		var doc yaml.Node
		if dec.Decode(&doc) != nil {
			if root == nil {
				return first, false
			}
			return root, false
		}
		d := yqsem.Deref(&doc)
		yqsem.MarkNonSpecificTags(src, d)
		if first == nil && !emptyDoc(d) {
			first = d
		}
		if d == nil || d.ShortTag() == "!!null" {
			continue
		}
		if root != nil {
			return nil, true
		}
		root = d
	}
}

// emptyDoc reports a document that yaml.v3 can give and yq does not give
// before the first other document: an empty document or a comment only
// (`---` twice before the first document). yaml.v3 gives it as a null
// scalar with no text and no tag. A document `!!null` has the tag, and yq
// gives it as the document 0.
// So does yq for an empty document with an anchor (`--- &a`).
func emptyDoc(d *yaml.Node) bool {
	return d == nil || (d.Kind == yaml.ScalarNode && d.Value == "" && d.Style == 0 && d.ShortTag() == "!!null" && d.Anchor == "")
}

// drift emits the drift warnings — never hard-fails (bash: lint::drift):
//
//	(a) project-root Tiltfile hand-rolls docker_build/k8s_yaml while
//	    services.yaml declares services → the catalog is dead/diverged.
//	    Suggest the 2-line form.
//	(b) a per-service path: contains its own Tiltfile (redundant — lok8s()
//	    reads each lok8s.yaml from its path).
//	(c) a service's deploy manifests carry no lok8s.dev/name=<service> label
//	    (lok8s() routes on that label and silently drops unmatched resources).
func (l *Linter) drift() {
	svcFile := l.servicesFile()
	if svcFile == "" {
		return
	}
	root := servicesDoc(svcFile)
	// The reads below go through the merge keys (<<) as Tilt reads them.
	// A file whose keys or merge keys services refuses gets no drift
	// warning: services printed the problem.
	if keyProblem(root, "services.yaml") != "" {
		return
	}

	// Does services.yaml actually declare any services? The services of a
	// merge key in the services block count (mergedKeys).
	svcNames := mergedKeys(yqsem.LookupYAML11(root, "services"))
	svcCount := len(svcNames)

	// (a) root Tiltfile hardcodes builds/manifests alongside a populated catalog.
	tiltfile := l.Paths.Base + "/Tiltfile"
	if svcCount > 0 && fsutil.IsRegular(tiltfile) {
		if raw, err := os.ReadFile(tiltfile); err == nil && driftTiltRe.Match(raw) {
			ui.WarnTo(l.ErrOut, "  Tiltfile: contains docker_build()/k8s_yaml() while services.yaml declares %d service(s) — prefer the 2-line form: load('./.lok8s/tilt/Tiltfile','lok8s'); lok8s()", svcCount)
		}
	}

	// Per-service drift: redundant Tiltfile + missing routing label.
	for _, name := range svcNames {
		if name == "" {
			continue
		}
		spath := servicePath(root, name)
		sdir := l.Paths.Base + "/" + strings.TrimPrefix(spath, "./")

		// (b) redundant per-submodule Tiltfile.
		if fsutil.IsRegular(sdir + "/Tiltfile") {
			ui.WarnTo(l.ErrOut, "  %s: %s/Tiltfile is redundant — lok8s() reads %s/lok8s.yaml directly (remove the per-service Tiltfile)", name, spath, spath)
		}

		// (c) deploy manifests missing the lok8s.dev/name routing label.
		// Best-effort: scan the service's deploy/ dir (if present). For a
		// `components` service each image is routed by its COMPONENT name
		// (one docker_build each), NOT the service name — so check every
		// component's label.
		ddir := sdir + "/deploy"
		if !fsutil.DirExists(ddir) {
			continue
		}
		routeNames := []string{name}
		lokfile := sdir + "/lok8s.yaml"
		if fsutil.IsRegular(lokfile) {
			// The reads go through the file as Tilt reads it (lok8sRead). A
			// file with a problem there counts as no components: services
			// printed the problem.
			root, _ := lok8sRead(name, lokfile)
			comps := yqsem.SeqItems(yqsem.LookupYAML11(root, "components"))
			if len(comps) > 0 {
				routeNames = componentRouteNames(comps)
			}
		}
		for _, rname := range routeNames {
			if rname == "" {
				continue
			}
			if !grepDirMatches(ddir, `lok8s\.dev/name:[[:space:]]*`+rname+`([[:space:]]|$|")`) {
				ui.WarnTo(l.ErrOut, "  %s: no 'lok8s.dev/name: %s' label found in %s/deploy — lok8s() will silently drop these manifests", name, rname, spath)
			}
		}
	}
}

// componentRouteNames returns the lines that the bash twin reads with
// yq -r '.components[].name' from the components comps:
//
//   - a scalar name: its text as the file writes it (also ~ and Null);
//   - a component without a name, and a null component: "null", which then
//     drives the label grep;
//   - a component that is another scalar: no line;
//   - a component that is a list: no line, and no line for each component
//     after it (yq stops with an error there).
//
// A name that is a map or a list gives "", which drift skips. The bash
// twin greps the YAML text of such a name.
func componentRouteNames(comps []*yaml.Node) []string {
	var names []string
	for _, comp := range comps {
		comp = yqsem.Deref(comp)
		switch {
		case comp == nil:
			continue
		case comp.Kind == yaml.SequenceNode:
			return names
		case comp.Kind == yaml.ScalarNode:
			if comp.ShortTag() == "!!null" {
				names = append(names, "null")
			}
			continue
		}
		switch n := yqsem.LookupYAML11(comp, "name"); {
		case n == nil:
			names = append(names, "null")
		case n.Kind == yaml.ScalarNode:
			names = append(names, n.Value)
		default:
			names = append(names, "")
		}
	}
	return names
}

// grepDirMatches mirrors `grep -rqsE <pattern> <dir>`: any line of any
// regular file under dir (recursively) matching the pattern. Errors are
// silent (-s); the service name is interpolated into the pattern verbatim,
// exactly like the bash (a dot in the name matches any char in both).
func grepDirMatches(dir, pattern string) bool {
	re, err := regexp.Compile(pattern)
	if err != nil {
		return false
	}
	found := false
	walk(dir, func(path string) bool {
		raw, err := os.ReadFile(path)
		if err != nil {
			return true
		}
		if slices.ContainsFunc(strings.Split(string(raw), "\n"), re.MatchString) {
			found = true
			return false
		}
		return true
	})
	return found
}

// walk visits every regular file under dir; fn returns false to stop.
func walk(dir string, fn func(path string) bool) bool {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return true
	}
	for _, e := range entries {
		path := dir + "/" + e.Name()
		if e.IsDir() {
			if !walk(path, fn) {
				return false
			}
			continue
		}
		if !fn(path) {
			return false
		}
	}
	return true
}
