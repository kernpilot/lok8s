package build

// The build stamp (bash: utils/stamp.sh). `lo build` writes it next to the
// artifact, clusters/<domain>/artifacts.yaml.stamp, and `lo deploy` reads
// it before it applies the artifact (CheckStamp). It records which
// checkout, which secret store and which lo made the artifact, so that
// `lo deploy` refuses an artifact that the checkout of today did not
// build: an artifact from an older commit, from other uncommitted changes,
// from another lo, or one that changed after the build.
//
// The stamp is a text file with one field on each line, mode 0600:
//
//	# lo build stamp. lo deploy compares it with the checkout before it applies artifacts.yaml. Do not edit it: run lo build.
//	stamp 1
//	domain <domain>
//	artifact sha256:<hex of the artifact bytes> <document count>
//	built <UTC time of the build>
//	lo <lo version, without a leading v>
//	secrets <store path> hmac-sha256:<keyed digest of the store>   (or: secrets none)
//	project <path of the project in its checkout>       (".", or "none" in no checkout)
//	source <path> <head> <changes>                      (one line or more)
//
// The project line and the source lines are the source identity
// (submodules.ReadIdentity): the folder of the project in its checkout,
// then the checkout of the project first, then each other repository in
// the byte order of its path. Without the project line, the stamp of one
// project would also pass in another project of the same checkout.
//
// The secrets line has one keyed digest of the whole store (storeMAC),
// never a digest of each file, and lo prints no digest of a store. The key
// is 32 random bytes, as 64 hex digits, in the file
// clusters/<domain>/.artifacts.stamp.key (mode 0600; StampKeyPath). The
// first lo build of the domain that reads a store makes it. Without the
// key, the digest does not let a person test a guess of a secret. lo
// deploy refuses an artifact whose stamp records a store when the key is
// gone.

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"

	"gopkg.in/yaml.v3"

	"github.com/kernpilot/lok8s/internal/config"
	"github.com/kernpilot/lok8s/internal/domain"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/submodules"
	"github.com/kernpilot/lok8s/internal/ui"
	"github.com/kernpilot/lok8s/internal/yqsem"
)

// stampComment is the first line of each stamp.
const stampComment = "# lo build stamp. lo deploy compares it with the checkout before it applies artifacts.yaml. Do not edit it: run lo build."

// stampTimeFormat is the form of the built line and of the time of an
// artifact in a message: UTC, to the second.
const stampTimeFormat = "2006-01-02T15:04:05Z"

// StampPath is the path of the build stamp of the artifact at artifact.
func StampPath(artifact string) string { return artifact + ".stamp" }

// stampKeyName is the name of the stamp key in a domain folder.
const stampKeyName = ".artifacts.stamp.key"

// StampKeyPath is the path of the key of the build stamps of the domain
// domainName: clusters/<domain>/.artifacts.stamp.key.
func StampKeyPath(p *config.Paths, domainName string) string {
	return filepath.Join(p.Clusters, domainName, stampKeyName)
}

// Stamp is the content of a build stamp.
type Stamp struct {
	Domain string
	// Artifact is the hex SHA-256 of the artifact bytes, Docs the number
	// of its documents (for a person who reads the stamp; lo deploy does
	// not compare it).
	Artifact string
	Docs     int
	// Built is the UTC time of the build (stampTimeFormat).
	Built string
	// Lo is the lo version (StampVersion of Options.LoVersion).
	Lo string
	// Store is the path of the secret store that the build read ("" for a
	// build that read no store: secrets none), StoreSum its keyed digest
	// (storeMAC).
	Store, StoreSum string
	// Project is the path of the project in its checkout
	// (submodules.Identity.Project).
	Project string
	Sources []submodules.Source
}

// Bytes is the text of the stamp.
func (s Stamp) Bytes() []byte {
	var b strings.Builder
	b.WriteString(stampComment + "\nstamp 1\n")
	fmt.Fprintf(&b, "domain %s\nartifact sha256:%s %d\nbuilt %s\nlo %s\n", s.Domain, s.Artifact, s.Docs, s.Built, s.Lo)
	if s.Store == "" {
		b.WriteString("secrets none\n")
	} else {
		fmt.Fprintf(&b, "secrets %s hmac-sha256:%s\n", s.Store, s.StoreSum)
	}
	fmt.Fprintf(&b, "project %s\n", s.Project)
	for _, src := range s.Sources {
		fmt.Fprintf(&b, "source %s %s %s\n", src.Path, src.Head, src.Changes)
	}
	return []byte(b.String())
}

var (
	stampDomainRe   = regexp.MustCompile(`^domain ([!-~]+)$`)
	stampArtifactRe = regexp.MustCompile(`^artifact sha256:([0-9a-f]{64}) (0|[1-9][0-9]{0,8})$`)
	stampBuiltRe    = regexp.MustCompile(`^built ([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z)$`)
	stampLoRe       = regexp.MustCompile(`^lo ([!-~]+)$`)
	stampSecretsRe  = regexp.MustCompile(`^secrets (.+) hmac-sha256:([0-9a-f]{64})$`)
	stampProjectRe  = regexp.MustCompile(`^project (.+)$`)
	stampSourceRe   = regexp.MustCompile(`^source (.+) (none|[0-9a-f]{40}|[0-9a-f]{64}) (clean|none|uninitialized|sha256:[0-9a-f]{64})$`)
)

// stampKeys are the keys of the fixed lines, in their order.
var stampKeys = []string{"comment", "stamp", "domain", "artifact", "built", "lo", "secrets", "project"}

// ParseStamp reads the text of a stamp. The reason ("" when the stamp
// parses) is the text of the refusal of lo deploy (bash: stamp::parse):
// no NUL byte; each line must end with a line end; the comment line, then the fixed
// lines in their order, then one source line or more, in the byte order of
// their paths after the first one; nothing else.
func ParseStamp(raw []byte) (Stamp, string) {
	// bash cannot hold a NUL byte in a variable: the two implementations
	// read such a stamp in the same way only when it is refused first.
	if slices.Contains(raw, 0) {
		return Stamp{}, "it holds a NUL byte"
	}
	lines := strings.Split(string(raw), "\n")
	if lines[len(lines)-1] != "" {
		return Stamp{}, "the last line has no line end"
	}
	lines = lines[:len(lines)-1]
	var s Stamp
	for i, key := range slices.Concat(stampKeys, []string{"source"}) {
		if i >= len(lines) {
			return Stamp{}, "it ends before the " + key + " line"
		}
		if i == 0 {
			if lines[0] != stampComment {
				return Stamp{}, "line 1 is not the comment of a build stamp"
			}
			continue
		}
		if i == len(stampKeys) {
			break
		}
		line := lines[i]
		if k, _, _ := strings.Cut(line, " "); k != key {
			return Stamp{}, fmt.Sprintf("line %d: expected the %s line", i+1, key)
		}
		bad := fmt.Sprintf("line %d: the %s value is not valid", i+1, key)
		switch key {
		case "stamp":
			if line != "stamp 1" {
				return Stamp{}, bad
			}
		case "domain":
			m := stampDomainRe.FindStringSubmatch(line)
			if m == nil {
				return Stamp{}, bad
			}
			s.Domain = m[1]
		case "artifact":
			m := stampArtifactRe.FindStringSubmatch(line)
			if m == nil {
				return Stamp{}, bad
			}
			s.Artifact = m[1]
			s.Docs, _ = strconv.Atoi(m[2])
		case "built":
			m := stampBuiltRe.FindStringSubmatch(line)
			if m == nil {
				return Stamp{}, bad
			}
			s.Built = m[1]
		case "lo":
			m := stampLoRe.FindStringSubmatch(line)
			if m == nil {
				return Stamp{}, bad
			}
			s.Lo = m[1]
		case "secrets":
			if line == "secrets none" {
				continue
			}
			m := stampSecretsRe.FindStringSubmatch(line)
			if m == nil || submodules.Printable(m[1]) != m[1] {
				return Stamp{}, bad
			}
			s.Store, s.StoreSum = m[1], m[2]
		case "project":
			m := stampProjectRe.FindStringSubmatch(line)
			if m == nil || submodules.Printable(m[1]) != m[1] {
				return Stamp{}, bad
			}
			s.Project = m[1]
		}
	}
	for i := len(stampKeys); i < len(lines); i++ {
		line := lines[i]
		if k, _, _ := strings.Cut(line, " "); k != "source" {
			return Stamp{}, fmt.Sprintf("line %d: expected the source line", i+1)
		}
		m := stampSourceRe.FindStringSubmatch(line)
		if m == nil || submodules.Printable(m[1]) != m[1] {
			return Stamp{}, fmt.Sprintf("line %d: the source value is not valid", i+1)
		}
		if n := len(s.Sources); n > 1 && s.Sources[n-1].Path >= m[1] {
			return Stamp{}, fmt.Sprintf("line %d: the source lines are not in the order of their paths", i+1)
		}
		s.Sources = append(s.Sources, submodules.Source{Path: m[1], Head: m[2], Changes: m[3]})
	}
	return s, ""
}

// StampVersion is the lo version v of the binary as a stamp records it
// (bash: stamp::version): without the spaces around it and without a
// leading "v" before a digit, each byte that is not a visible ASCII
// character replaced by "?"; "dev" when it is empty. The caller gives v
// (Options.LoVersion, StampCheck.LoVersion): this package does not import
// internal/assets, which imports it in its tests.
func StampVersion(v string) string {
	v = strings.Trim(v, " \t\n\r\v\f")
	if len(v) > 1 && v[0] == 'v' && v[1] >= '0' && v[1] <= '9' {
		v = v[1:]
	}
	if v == "" {
		return "dev"
	}
	b := []byte(v)
	for i, c := range b {
		if c < 0x21 || c > 0x7e {
			b[i] = '?'
		}
	}
	return string(b)
}

// stampStore is the secret store of the domain, as a build reads it (the
// store of the domain when it is a directory, else the flat store; bash:
// stamp::store), and its text for the secrets line: the path relative to
// the project when it is in the project, as Printable gives it.
func stampStore(p *config.Paths, domainName string) (store, text string) {
	store = filepath.Join(p.Clusters, domainName, "secrets")
	if info, err := os.Stat(store); err != nil || !info.IsDir() {
		store = config.FlatSecretsStore(p)
	}
	return store, baseText(p, store)
}

// baseText is the text of path in a message: the path relative to the
// project when it is in the project, as Printable gives it (bash:
// stamp::_base_text).
func baseText(p *config.Paths, path string) string {
	text := path
	if rel, ok := strings.CutPrefix(path, p.Base+"/"); ok && rel != "" {
		text = rel
	}
	return submodules.Printable(text)
}

// storeMAC is the keyed digest of the store at store (bash:
// stamp::store_mac): the hex HMAC-SHA256, with the text of the stamp key
// key as the key, of the records of each entry under the store that is not
// a directory (submodules.TreeRecords), sorted by their bytes, from its
// physical path when it is a directory. The key is 64 bytes, the block
// size of SHA-256, so HMAC uses it as it is.
func storeMAC(store, key string) string {
	root := physicalDir(store)
	if root == "" {
		root = store
	}
	recs := submodules.TreeRecords(root)
	slices.Sort(recs)
	mac := hmac.New(sha256.New, []byte(key))
	for _, r := range recs {
		_, _ = io.WriteString(mac, r)
	}
	return hex.EncodeToString(mac.Sum(nil))
}

// stampKeyRe is the text of a stamp key: 64 hex digits.
var stampKeyRe = regexp.MustCompile(`^[0-9a-f]{64}$`)

// readStampKey reads the stamp key at path (bash: stamp::_read_key): a
// regular file, not a link, with 64 hex digits and one optional line end.
func readStampKey(path string) (string, error) {
	b, err := readRegularFile(path, 65)
	if err != nil {
		return "", err
	}
	key := strings.TrimSuffix(string(b), "\n")
	if !stampKeyRe.MatchString(key) {
		return "", errors.New("the key is not 64 hex digits")
	}
	return key, nil
}

// ensureStampKey reads the stamp key at path, and makes it first when
// there is no entry at path (bash: stamp::_ensure_key): 32 random bytes as
// 64 hex digits and a line end, mode 0600, written to a temp file in the
// same folder and then linked to path. The link does not replace a key
// that another build made first; lo then reads that key. An entry at path
// that is not a valid key stays as it is, and is an error.
func ensureStampKey(path string) (string, error) {
	if _, err := os.Lstat(path); errors.Is(err, fs.ErrNotExist) {
		var raw [32]byte
		if _, err := rand.Read(raw[:]); err != nil {
			return "", err
		}
		tmp, err := os.CreateTemp(filepath.Dir(path), filepath.Base(path)+".")
		if err != nil {
			return "", err
		}
		cerr := os.Chmod(tmp.Name(), 0o600)
		_, werr := tmp.WriteString(hex.EncodeToString(raw[:]) + "\n")
		if err := firstErr(cerr, werr, tmp.Close()); err != nil {
			_ = os.Remove(tmp.Name())
			return "", err
		}
		lerr := os.Link(tmp.Name(), path)
		_ = os.Remove(tmp.Name())
		if lerr != nil && !errors.Is(lerr, fs.ErrExist) {
			return "", lerr
		}
	}
	return readStampKey(path)
}

// errNotRegular is the error of readRegularFile for an entry that is not a
// regular file.
var errNotRegular = errors.New("not a regular file")

// readRegularFile reads the file at path, at most limit bytes (0: no
// limit). It refuses a path that is a symbolic link (O_NOFOLLOW) or that
// is not a regular file, and it opens the file with O_NONBLOCK, so that a
// named pipe does not block lo.
func readRegularFile(path string, limit int64) ([]byte, error) {
	f, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NONBLOCK|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return nil, err
	}
	defer func() { _ = f.Close() }()
	info, err := f.Stat()
	if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() {
		return nil, errNotRegular
	}
	if limit <= 0 {
		return io.ReadAll(f)
	}
	b, err := io.ReadAll(io.LimitReader(f, limit+1))
	if err != nil {
		return nil, err
	}
	if int64(len(b)) > limit {
		return nil, fmt.Errorf("more than %d bytes", limit)
	}
	return b, nil
}

// physicalDir is the physical path of the directory dir, "" when dir is
// not a directory (bash: cd -P, then pwd -P).
func physicalDir(dir string) string {
	abs, err := filepath.Abs(dir)
	if err != nil {
		return ""
	}
	phys, err := filepath.EvalSymlinks(abs)
	if err != nil {
		return ""
	}
	if info, err := os.Stat(phys); err != nil || !info.IsDir() {
		return ""
	}
	return phys
}

// stampRoots are the input directories of a render whose checkout the
// source identity reads, when it is not the checkout of the project:
// PATH_CLUSTERS, PATH_LOK8S and each service directory.
func stampRoots(p *config.Paths) []string {
	return append([]string{p.Clusters, p.Lok8s}, serviceDirs(p.Base)...)
}

// serviceDirs are the directories of the services of the project (bash:
// stamp::service_dirs): for each file services.yaml and services.*.yaml
// in the project directory, in the byte order of the names, and each
// document of it, the directory ./<name> of each key of the services map,
// and the value of its path key when that is a string that is not empty.
// The list holds both for a service with a path: a superset is safe. A
// file that does not parse adds nothing. A relative directory is relative
// to the project directory.
func serviceDirs(base string) []string {
	files, _ := filepath.Glob(filepath.Join(base, "services.*.yaml"))
	files = append([]string{filepath.Join(base, "services.yaml")}, files...)
	slices.Sort(files)
	var dirs []string
	add := func(d string) {
		if !filepath.IsAbs(d) {
			d = filepath.Join(base, d)
		}
		if !slices.Contains(dirs, d) {
			dirs = append(dirs, d)
		}
	}
	for _, f := range files {
		docs, err := yqsem.LoadDocs(f)
		if err != nil {
			continue
		}
		for _, doc := range docs {
			svcs := yqsem.Lookup(doc, "services")
			if svcs == nil || svcs.Kind != yaml.MappingNode {
				continue
			}
			for i := 0; i+1 < len(svcs.Content); i += 2 {
				k := yqsem.Deref(svcs.Content[i])
				if k == nil || k.Kind != yaml.ScalarNode || k.Value == "<<" || k.Value == "" {
					continue
				}
				add("./" + k.Value)
				v := yqsem.Deref(svcs.Content[i+1])
				if path := yqsem.MapGet(v, "path"); path != nil && path.Kind == yaml.ScalarNode && path.Tag == "!!str" && path.Value != "" {
					add(path.Value)
				}
			}
		}
	}
	return dirs
}

// stampExclude reports the physical paths that do not count for the
// source identity (bash: stamp::_excluded). Each one is an exact path that
// lo writes, never a pattern: the secret store store and the flat store
// .secrets of the project, and below PATH_CLUSTERS the file .active (lo
// use) and, for each domain folder (a name that domain.NameRe allows), the
// outputs of lo build (excludedInDomain). Each domain is left out, so that
// a build of one domain does not change the identity of another.
//
// The temp files of a build need no exclusion. The build makes the
// artifact temp clusters/<domain>/tmp.* after the first identity read and
// removes it before the second one. It makes the temp file of the stamp
// and the split folders .artifacts-tmp.* and .artifacts-stage.* after the
// second one.
func stampExclude(p *config.Paths, store string) func(string) bool {
	clusters := physicalDir(p.Clusters)
	var stores []string
	for _, s := range []string{store, filepath.Join(p.Base, ".secrets")} {
		if d := physicalDir(s); d != "" {
			stores = append(stores, d)
		}
	}
	return func(path string) bool {
		for _, d := range stores {
			if path == d || strings.HasPrefix(path, d+"/") {
				return true
			}
		}
		if clusters == "" {
			return false
		}
		rel, ok := strings.CutPrefix(path, clusters+"/")
		return ok && excludedInClusters(strings.TrimSuffix(rel, "/"))
	}
}

// excludedInClusters reports whether the path rel, relative to
// PATH_CLUSTERS, is .active or an output of lo build in a domain folder.
func excludedInClusters(rel string) bool {
	if rel == ".active" {
		return true
	}
	name, rest, ok := strings.Cut(rel, "/")
	return ok && domain.NameRe.MatchString(name) && excludedInDomain(rest)
}

// excludedInDomain reports whether the path rest, relative to a domain
// folder, is an output of lo build: the artifact, its stamp, the stamp
// key, the split folder artifacts/ or the store secrets/ (and each path
// below the two).
func excludedInDomain(rest string) bool {
	switch rest {
	case "artifacts.yaml", "artifacts.yaml.stamp", stampKeyName:
		return true
	}
	first, _, _ := strings.Cut(rest, "/")
	return first == "artifacts" || first == "secrets"
}

// readIdentity reads the source identity of the project (Paths.Base).
func readIdentity(ctx context.Context, r execx.Runner, p *config.Paths, store string) (submodules.Identity, error) {
	return submodules.ReadIdentity(ctx, r, p.Base, submodules.IdentityOptions{
		Roots:   stampRoots(p),
		Exclude: stampExclude(p, store),
	})
}

// sha256Hex is the hex SHA-256 of b.
func sha256Hex(b []byte) string {
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}

// stampBuild is the stamp part of one `lo build`: the digest of the store
// and the identity before the render (begin), and after it (finish).
type stampBuild struct {
	o     *Options
	store string
	text  string
	// key is the stamp key, keyErr the error when lo cannot read or make
	// it. storeSum is the keyed digest of the store before the render. All
	// three are empty for a --no-secrets build, which reads no store.
	key      string
	keyErr   error
	storeSum string
	before   submodules.Identity
	err      error
}

// beginStamp reads the stamp key (it makes the key on the first build),
// the keyed digest of the store and the source identity before the render.
func beginStamp(ctx context.Context, o *Options) *stampBuild {
	sb := &stampBuild{o: o}
	sb.store, sb.text = stampStore(o.Paths, o.Domain)
	if !o.NoSecrets {
		sb.key, sb.keyErr = ensureStampKey(StampKeyPath(o.Paths, o.Domain))
		if sb.keyErr == nil {
			sb.storeSum = storeMAC(sb.store, sb.key)
		}
	}
	sb.before, sb.err = readIdentity(ctx, o.runner(), o.Paths, sb.store)
	return sb
}

// finish writes the stamp of the artifact artifact (its bytes are
// content, the bytes of the render), when the source identity and the
// digest of the store after the render are the ones before it. Else, and
// when lo cannot read the identity or write the stamp, it removes the old
// stamp and prints one [warn] line: lo deploy then refuses the artifact
// until the next build. An entry at the path of the stamp that is not a
// regular file (a link, a folder, a named pipe) stays as it is: finish
// writes no stamp and warns. It never fails the build: its one error is
// ctx.Err() after a cancel, as it is, with no warning and the old stamp
// kept. It also warns when git does not ignore the stamp or the stamp key.
func (sb *stampBuild) finish(ctx context.Context, artifact string, content []byte) error {
	stderr := sb.o.stderr()
	path := StampPath(artifact)
	// A rename over a link replaces the link, but lo build writes over a
	// regular file only: the entry can be the work of a person.
	if info, err := os.Lstat(path); err == nil && !info.Mode().IsRegular() {
		ui.WarnTo(stderr, "lo build: the build stamp %s is not a regular file, so lo build did not write over it. Remove it, then run lo build again. Until then, lo deploy refuses this artifact.", path)
		return nil
	}
	drop := func(format string, args ...any) {
		_ = os.Remove(path)
		ui.WarnTo(stderr, format, args...)
	}
	after, err := sb.before, sb.err
	if err == nil {
		after, err = readIdentity(ctx, sb.o.runner(), sb.o.Paths, sb.store)
	}
	// A cancel (Ctrl-C) makes the git calls fail: that is not a state of
	// the checkout, so no warning, and the old stamp stays.
	if cerr := ctx.Err(); cerr != nil {
		return cerr
	}
	if err != nil {
		drop("lo build: lo cannot read the state of the checkout (%s), so it wrote no build stamp. lo deploy refuses this artifact until the next lo build.", err)
		return nil
	}
	if sb.keyErr != nil {
		drop("lo build: lo cannot read or make the stamp key %s, so it wrote no build stamp. lo deploy refuses this artifact until the next lo build.", baseText(sb.o.Paths, StampKeyPath(sb.o.Paths, sb.o.Domain)))
		return nil
	}
	if after.Project != sb.before.Project || !slices.Equal(after.Sources, sb.before.Sources) {
		drop("lo build: the checkout changed while lo build ran, so it wrote no build stamp. lo deploy refuses this artifact until the next lo build.")
		return nil
	}
	// A store that changed during the render: the render can hold a value
	// that the store does not hold now.
	if !sb.o.NoSecrets && storeMAC(sb.store, sb.key) != sb.storeSum {
		drop("lo build: the secret store %s changed while lo build ran, so it wrote no build stamp. lo deploy refuses this artifact until the next lo build.", sb.text)
		return nil
	}
	s := Stamp{
		Domain:   sb.o.Domain,
		Artifact: sha256Hex(content),
		Docs:     countKindLines(content),
		Built:    time.Now().UTC().Format(stampTimeFormat),
		Lo:       StampVersion(sb.o.LoVersion),
		Project:  after.Project,
		Sources:  after.Sources,
	}
	if !sb.o.NoSecrets {
		s.Store, s.StoreSum = sb.text, sb.storeSum
	}
	if err := writeStamp(path, s.Bytes()); err != nil {
		drop("lo build: lo cannot write the build stamp %s, so lo deploy refuses this artifact until the next lo build.", path)
		return nil
	}
	if after.Git {
		sb.warnNotIgnored(ctx, path)
	}
	return nil
}

// writeStamp writes the stamp to a temp file in its folder (mode 0600),
// then renames it over path.
func writeStamp(path string, b []byte) error {
	tmp, err := os.CreateTemp(filepath.Dir(path), filepath.Base(path)+".")
	if err != nil {
		return err
	}
	_, werr := tmp.Write(b)
	cerr := tmp.Close()
	if err := firstErr(werr, cerr, os.Chmod(tmp.Name(), 0o600)); err != nil {
		_ = os.Remove(tmp.Name())
		return err
	}
	if err := os.Rename(tmp.Name(), path); err != nil {
		_ = os.Remove(tmp.Name())
		return err
	}
	return nil
}

func firstErr(errs ...error) error {
	for _, err := range errs {
		if err != nil {
			return err
		}
	}
	return nil
}

// warnNotIgnored prints one [warn] line when git does not ignore the stamp
// at path or the stamp key of the domain (git check-ignore exits 1), and
// names each of the two that git does not ignore: a stamp in a commit is
// the stamp of another checkout, and the key belongs to one checkout. lo
// checks the key only when it is there (a --no-secrets build makes no
// key). A git that fails prints nothing for that file.
func (sb *stampBuild) warnNotIgnored(ctx context.Context, path string) {
	files := [][2]string{{path, "**/clusters/*/artifacts.yaml.stamp"}}
	key := StampKeyPath(sb.o.Paths, sb.o.Domain)
	if _, err := os.Lstat(key); err == nil {
		files = append(files, [2]string{key, "**/clusters/*/.artifacts.stamp.key"})
	}
	var names, globs []string
	for _, f := range files {
		if ignored, err := submodules.Ignored(ctx, sb.o.runner(), f[0]); err == nil && !ignored {
			names = append(names, baseText(sb.o.Paths, f[0]))
			globs = append(globs, `"`+f[1]+`"`)
		}
	}
	if len(names) > 0 {
		ui.WarnTo(sb.o.stderr(), "lo build: git does not ignore %s. Add %s to .gitignore.", strings.Join(names, " and "), strings.Join(globs, " and "))
	}
}

// StampCheck is the input of CheckStamp.
type StampCheck struct {
	Paths  *config.Paths
	Runner execx.Runner
	Domain string
	// Artifact is the path of the artifact, Content the copy of it that
	// lo deploy applies.
	Artifact string
	Content  []byte
	// LoVersion is the version of the lo that runs (assets.Version()).
	// CheckStamp compares StampVersion(LoVersion) with the lo line.
	LoVersion string
	Stderr    io.Writer
	// SkipSources makes CheckStamp stop after the compare of the store: it
	// does not read the checkout, so it does not compare the folder of the
	// project, the sources and the repositories, and it does not check a
	// project in no git checkout. lo hooks recreate and lo hooks apply set
	// it: the Tilt hooks run after an edit that no lo build saw yet, and a
	// compare of the sources would refuse each of them.
	SkipSources bool
}

// CheckStamp is the check of lo deploy (bash: stamp::check): it compares
// the build stamp of the artifact with the artifact, the lo version, the
// secret store and the checkout of today, and refuses the artifact on the
// first difference (one [error] line, ErrHandled). The order: no stamp, a
// stamp that is not a regular file, a stamp that does not parse, another
// domain, another artifact, another lo, another store, the identity cannot
// be read, a stamp of a git build for a project in no checkout, another
// folder of the project in its checkout, another commit of the checkout of
// the project, other changes of it, another repository. A project in no
// checkout today gets one [warn] line in place of the compare of the folder
// and the sources, and the check passes, when lo build also ran in no
// checkout: lo cannot read a source there. A stamp of a git build refuses
// then (for example the copy of a checkout without its .git, or a copy of
// the artifact and its stamp): without a source to compare, the stamp
// proves nothing. A missing stamp refuses in each case. With SkipSources,
// the check stops after the store and passes: it reads no checkout. After
// a cancel of ctx, it returns ctx.Err() as it is and prints nothing.
func CheckStamp(ctx context.Context, c StampCheck) error {
	stderr := c.Stderr
	if stderr == nil {
		stderr = os.Stderr
	}
	d, a := c.Domain, c.Artifact
	refuse := func(format string, args ...any) error {
		ui.ErrorTo(stderr, "refusing to apply %s: "+format, append([]any{d}, args...)...)
		return ErrHandled
	}
	again := fmt.Sprintf("Run 'lo build --domain %s' again.", d)
	path := StampPath(a)
	entry, lerr := os.Lstat(path)
	if os.IsNotExist(lerr) {
		when := "an unknown time"
		if info, err := os.Stat(a); err == nil {
			when = info.ModTime().UTC().Format(stampTimeFormat)
		}
		return refuse("%s has no build stamp (%s), so lo cannot tell which checkout built it (the file is from %s). Run 'lo build --domain %s', then 'lo deploy --domain %s' again.", a, path, when, d, d)
	}
	// lo build writes a regular file. A read of a named pipe blocks, and
	// readRegularFile also refuses a link and a pipe that comes after the
	// Lstat.
	if lerr == nil && !entry.Mode().IsRegular() {
		return refuse("the build stamp %s is not a regular file. Remove it, then run 'lo build --domain %s' again.", path, d)
	}
	raw, err := readRegularFile(path, 0)
	reason := "lo cannot read it"
	var s Stamp
	if err == nil {
		s, reason = ParseStamp(raw)
	}
	switch {
	case reason != "":
		return refuse("the build stamp %s does not parse (%s). %s", path, reason, again)
	case s.Domain != d:
		return refuse("the build stamp of %s is for the domain %s. %s", a, s.Domain, again)
	}
	if now := sha256Hex(c.Content); now != s.Artifact {
		return refuse("%s changed after lo build wrote it (sha256 %s now, %s in the stamp). %s", a, now[:12], s.Artifact[:12], again)
	}
	if v := StampVersion(c.LoVersion); v != s.Lo {
		return refuse("lo %s built %s, and this is lo %s. %s", s.Lo, a, v, again)
	}
	store, text := stampStore(c.Paths, d)
	if s.Store != "" {
		keyPath := StampKeyPath(c.Paths, d)
		key, err := readStampKey(keyPath)
		if err != nil {
			return refuse("lo cannot read the stamp key %s, so it cannot compare the secret store %s with the build stamp of %s. %s", baseText(c.Paths, keyPath), text, a, again)
		}
		if storeMAC(store, key) != s.StoreSum {
			return refuse("the secret store %s changed after lo build made %s. %s", text, a, again)
		}
	}
	if c.SkipSources {
		return nil
	}
	r := c.Runner
	if r == nil {
		r = execx.NewRunner(c.Paths)
	}
	id, err := readIdentity(ctx, r, c.Paths, store)
	// A cancel (Ctrl-C) makes the git calls fail: return it as it is, not
	// as a refusal.
	if cerr := ctx.Err(); cerr != nil {
		return cerr
	}
	if err != nil {
		return refuse("lo cannot read the state of the checkout (%s), so it cannot compare it with the build stamp of %s.", err, a)
	}
	if !id.Git {
		if s.gitBuild() {
			return refuse("lo build made %s in a git checkout (at commit %s), and the project is in no git checkout now, so lo cannot compare the sources. Deploy from the checkout that built it, or run 'lo build --domain %s' again.", a, short(s.Sources[0].Head), d)
		}
		ui.WarnTo(stderr, "lo deploy: %s is not in a git checkout, so lo cannot tell which source built %s.", d, a)
		return nil
	}
	if s.Project != id.Project {
		return refuse("lo build made %s for the project in the folder %s of its checkout, and this project is in the folder %s. %s", a, s.Project, id.Project, again)
	}
	then, now := s.Sources[0], id.Sources[0]
	switch {
	case then.Head != now.Head:
		return refuse("lo build made %s at commit %s (%s), and the checkout is at %s now. %s", a, short(then.Head), s.Built, short(now.Head), again)
	case then.Changes != now.Changes || then.Path != now.Path:
		return refuse("the uncommitted changes of the checkout are not the ones lo build saw when it made %s (at commit %s). %s", a, short(then.Head), again)
	}
	if p, why := firstRepoDiff(s.Sources[1:], id.Sources[1:]); p != "" {
		return refuse("the repository %s changed after lo build made %s (%s). %s", p, a, why, again)
	}
	return nil
}

// gitBuild reports a stamp that lo build wrote in a git checkout (bash: the
// first test of stamp::check when the project is in no checkout). A build
// in no checkout writes "project none" and the one source line
// ". none none" (submodules.Identity). A project in a folder named "none"
// of its checkout also writes "project none", but not that source line.
// ParseStamp gives each stamp one source line or more.
func (s Stamp) gitBuild() bool {
	return s.Project != "none" || s.Sources[0] != (submodules.Source{Path: ".", Head: "none", Changes: "none"})
}

// short is the first 12 characters of a commit ("none" stays "none").
func short(head string) string {
	if len(head) > 12 {
		return head[:12]
	}
	return head
}

// firstRepoDiff is the first path, in byte order, whose Source differs
// between then (the stamp) and now, and the text of the difference.
func firstRepoDiff(then, now []submodules.Source) (path, why string) {
	byPath := func(srcs []submodules.Source) map[string]submodules.Source {
		m := map[string]submodules.Source{}
		for _, s := range srcs {
			m[s.Path] = s
		}
		return m
	}
	t, n := byPath(then), byPath(now)
	var paths []string
	for p := range t {
		paths = append(paths, p)
	}
	for p := range n {
		if _, ok := t[p]; !ok {
			paths = append(paths, p)
		}
	}
	slices.Sort(paths)
	for _, p := range paths {
		ts, inThen := t[p]
		ns, inNow := n[p]
		switch {
		case !inNow:
			return p, "lo build read it, and it is not there now"
		case !inThen:
			return p, "lo build did not read it"
		case ts.Head != ns.Head:
			return p, short(ts.Head) + " then, " + short(ns.Head) + " now"
		case ts.Changes != ns.Changes:
			return p, "other uncommitted changes"
		}
	}
	return "", ""
}
