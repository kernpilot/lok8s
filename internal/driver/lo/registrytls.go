package lo

// registrytls.go — the registry TLS certificate. The Secret generator
// mints one leaf for the whole registry set; it lives in the set's docker
// volume `<project_network>-registry-tls` and every registry container
// mounts that volume at RegistryTLSMount. No project directory holds the
// material: the bash tree minted into $PATH_SECRETS (the flat store its
// entrypoint defaulted) and bind-mounted `<Base>/.secrets/tls/registries`
// (go-migration.md, D34).
//
// The volume is written and read through a throwaway container that
// mounts it (`docker container create` + `docker cp` + `docker rm`): the
// set's own containers may not exist yet (the first `lo up`, or after
// `lo registry down`), and one path for both directions keeps the code
// small. The private key never leaves the volume: `lo up` reads tls.crt
// (the config hash) and .sans (the re-mint key); nothing in the cluster
// consumes the key, the kind nodes trust the dev CA through certs.d.

import (
	"archive/tar"
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/rsa"
	"crypto/tls"
	"crypto/x509"
	"encoding/asn1"
	"encoding/base64"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"golang.org/x/sys/unix"
	"gopkg.in/yaml.v3"

	"github.com/kernpilot/lok8s/internal/build"
	"github.com/kernpilot/lok8s/internal/config"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/fsutil"
	"github.com/kernpilot/lok8s/internal/render"
	"github.com/kernpilot/lok8s/internal/toolchain"
	"github.com/kernpilot/lok8s/internal/ui"
	"github.com/kernpilot/lok8s/kustomize/pkg/plugin"
	"github.com/kernpilot/lok8s/kustomize/plugins/secret"
)

const (
	// registryTLSVolumeSuffix names the set's cert volume next to its data
	// volumes (`<project_network>-registry-<name>`).
	registryTLSVolumeSuffix = "-registry-tls"
	// registryTLSScratchPrefix is the scratch dir the mint hands the
	// generator as PATH_SECRETS, under the DOMAIN dir: never $TMPDIR (a
	// rename across filesystems fails, v0.3.1) and never a project store.
	registryTLSScratchPrefix = ".registry-tls-tmp."
	// registryTLSScratchMaxAge is the age from which the sweep of
	// registryTLSScratch removes a scratch dir: a younger one can be the
	// scratch dir of a run that is still on (bash: find -mmin +60).
	registryTLSScratchMaxAge = time.Hour
	// legacyRegistryTLSRel is where every release before v0.4.0 (and the
	// bash tree) extracted the cert, relative to the project root.
	legacyRegistryTLSRel = ".secrets/tls/registries"
	// registryTLSSecretName and registryTLSSecretNS name the Secret the
	// mint asks the generator for (file-local: the cache key only).
	// #nosec G101 -- the generator's cache key (a Secret NAME), not a credential.
	registryTLSSecretName = "registries-tls"
	registryTLSSecretNS   = "lok8s-system"
)

// registryTLSFiles are the volume's entries: the pair the registries
// serve, and the SAN set they were minted for (the re-mint key).
var registryTLSFiles = []string{"tls.crt", "tls.key", ".sans"}

// tlsVolume is the set's cert volume.
func (f *RegistryFile) tlsVolume() string { return f.ProjectNetwork + registryTLSVolumeSuffix }

// registryTLSSANs builds the SAN list (per entry its hostname, then its IP;
// deduplicated, order kept). The leaf names only the local registry hosts:
// the canonical hostname of each framework registry and the IP of each
// registry. A mirror adds its IP only: containerd reaches it at
// https://<IP>, from the certs.d entry of its upstream domain (writeCertsD).
// Bash twin: lo::registry_tls_sans.
func registryTLSSANs(rf *RegistryFile) []string {
	var sans []string
	for _, r := range rf.Registries {
		if r.Host != "" {
			sans = append(sans, r.Host)
		}
		if r.IP != "" {
			sans = append(sans, r.IP)
		}
	}
	seen := map[string]bool{}
	var uniq []string
	for _, s := range sans {
		if seen[s] {
			continue
		}
		seen[s] = true
		uniq = append(uniq, s)
	}
	return uniq
}

// mintEnv is the in-process generator's env lookup: PATH_SECRETS answers
// with the scratch store the mint chose and the keys-only setting with 0
// (the mint writes real material, never a keys-only run), every other
// key comes from the process environment (plugin.DefaultEnv), exactly
// what the exec'd child sees with mintChildEnv appended to its inherited
// env.
func mintEnv(pathSecrets string) func(string) (string, bool) {
	return func(key string) (string, bool) {
		switch key {
		case secret.PathSecretsEnv:
			return pathSecrets, true
		case secret.KeysOnlyEnv:
			return "0", true
		}
		return plugin.DefaultEnv(key)
	}
}

// mintChildEnv is the env overlay of the exec'd mint plugin: the scratch
// store and the keys-only setting pinned to 0.
func mintChildEnv(pathSecrets string) []string {
	return []string{
		secret.PathSecretsEnv + "=" + pathSecrets,
		secret.KeysOnlyEnv + "=0",
	}
}

// registriesTLSCert makes sure the set's volume holds a cert for the
// current SAN set (bash: lo::registries_tls_cert). No-op unless
// spec.registries.tls. Order: a missing volume is imported from the legacy
// directory when that holds a valid pair for the SAN set (one [warn]); an
// existing volume is up to date when its tls.key is the key of its tls.crt,
// the certificate names exactly the SAN set (registryTLSNamesMatch), and
// its .sans equals the SAN set; otherwise the generator mints a fresh leaf
// into the volume. When the volume holds a valid leaf, the legacy pair goes
// (registryTLSRetireLegacy): on each run, so a removal that failed before
// runs again.
func (d *Driver) registriesTLSCert(ctx context.Context, domain string, errOut io.Writer) error {
	rf, err := regFile()
	if err != nil {
		// bash: registry::each prints the raw "error: …" line, then returns 1.
		fmt.Fprintln(errOut, err)
		return ui.Handled(err)
	}
	if !rf.TLS {
		return nil
	}
	sans := registryTLSSANs(rf)
	if len(sans) == 0 {
		fmt.Fprintln(errOut, "error: no registry SANs resolved — cannot mint registry TLS cert")
		return ui.Handled(fmt.Errorf("no registry SANs"))
	}
	vol := rf.tlsVolume()

	exists := d.volumeExists(ctx, vol)
	if !exists {
		imported, err := d.registryTLSImport(ctx, domain, vol, sans, errOut)
		if err != nil {
			return err
		}
		exists = imported
	}
	if exists {
		crt, prev, pair, err := d.registryTLSReadPair(ctx, vol, errOut)
		if err != nil {
			return err
		}
		if pair && strings.TrimRight(string(prev), "\n") == strings.Join(sans, "\n") {
			if registryTLSNamesMatch(crt, sans) {
				d.tlsCrt = crt
				ui.DebugTo(errOut, "registry TLS cert up to date (%d SANs)", len(sans))
				return d.registryTLSRetireLegacy(errOut)
			}
			ui.WarnTo(errOut, "registry TLS: the certificate in volume %s does not name exactly the registry hosts. Minting a fresh certificate.", vol)
		}
	}
	_, err = d.registryTLSMint(ctx, domain, vol, exists, sans, errOut)
	return err
}

// registryTLSImport creates the volume from the legacy directory
// `<Base>/.secrets/tls/registries` when that holds a valid pair for the SAN
// set (a project that ran a release before v0.4.0 or the bash tree). Valid
// is what the volume check of registriesTLSCert requires of the pair:
// tls.key is the key of tls.crt, and the certificate names exactly the SAN
// set. An earlier release also named the upstream domain of each mirror,
// so its pair is not imported: one [warn], and the caller mints. The
// caller then removes the legacy files (registryTLSRetireLegacy). The
// running containers still bind-mount the directory until the operator
// recreates the set. Returns false when there is nothing to import.
//
// The import walks the legacy path as the removal does
// (registryTLSLegacyWalk). lo reads no legacy file through a link on that
// path: such a link is an error, before anything is written. lo reads each
// file once, through the directory that the walk checked, into a scratch
// dir under the domain dir (registryTLSLegacyCopy). The checks and the
// store use those bytes. lo opens each file through os.Root on the project
// root: a file whose links lead out of the project is not read (one [warn],
// and the caller mints). bash: lo::registry_tls_import.
func (d *Driver) registryTLSImport(ctx context.Context, domain, vol string, sans []string, errOut io.Writer) (bool, error) {
	l, found, err := d.registryTLSLegacyWalk(errOut)
	if err != nil || !found {
		return false, err
	}
	hasCrt := fsutil.IsRegular(filepath.Join(l.dir, "tls.crt"))
	hasKey := fsutil.IsRegular(filepath.Join(l.dir, "tls.key"))
	if !hasCrt && !hasKey {
		return false, nil
	}
	if l.link != "" {
		fmt.Fprintf(errOut, "error: registry TLS: lo does not read the legacy pair in %s through the symbolic link %s. Next: remove the legacy files by hand\n", l.dir, l.link)
		return false, ui.Handled(fmt.Errorf("the legacy pair %s is under the link %s", l.dir, l.link))
	}
	if hasCrt != hasKey {
		// Half a pair is no pair: say so once, then mint fresh.
		ui.WarnTo(errOut, "registry TLS: the legacy directory %s holds an incomplete pair (tls.crt or tls.key is missing). Minting a fresh certificate.", l.dir)
		return false, nil
	}
	scratch, err := d.registryTLSScratch(domain, errOut)
	if err != nil {
		return false, err
	}
	defer registryTLSRemoveScratch(scratch, errOut)
	return d.registryTLSImportInto(ctx, l, scratch, vol, sans, errOut)
}

// registryTLSImportInto is the import body, run with the scratch dir that
// registryTLSImport owns. The legacy directory must still be the one that
// the walk checked (registryTLSOpenLegacy). Then it copies each file
// through os.Root on the project root (registryTLSLegacyCopy).
func (d *Driver) registryTLSImportInto(ctx context.Context, l registryTLSLegacy, scratch, vol string, sans []string, errOut io.Writer) (bool, error) {
	legacy, err := d.registryTLSOpenLegacy(l.info)
	if err != nil {
		return false, registryTLSLegacyUnreadable(errOut, l.dir, err)
	}
	_ = legacy.Close()
	base, err := os.OpenRoot(d.deps.Paths.Base)
	if err != nil {
		return false, registryTLSLegacyUnreadable(errOut, l.dir, err)
	}
	defer func() { _ = base.Close() }()
	// The project root as a link to an absolute path can name it: as Base,
	// or as its path with no link (bash: realpath -e, pwd -P).
	roots := []string{filepath.Clean(d.deps.Paths.Base)}
	if real, err := filepath.EvalSymlinks(d.deps.Paths.Base); err == nil {
		roots = append(roots, real)
	}
	for _, name := range registryTLSFiles {
		path := filepath.Join(l.dir, name)
		rel := filepath.Join(filepath.FromSlash(legacyRegistryTLSRel), name)
		err := registryTLSLegacyCopy(base, roots, rel, path, name, filepath.Join(scratch, name))
		switch {
		case errors.Is(err, errRegistryTLSNoFile):
			continue // bash: [[ -f name ]] in the legacy directory
		case errors.Is(err, errRegistryTLSOutOfProject):
			ui.WarnTo(errOut, "registry TLS: the legacy file %s is a symbolic link out of the project, which lo does not read. Minting a fresh certificate.", path)
			return false, nil
		case err != nil:
			ui.WarnTo(errOut, "registry TLS: the legacy directory %s holds no valid pair for the registry hosts. Minting a fresh certificate.", l.dir)
			return false, nil
		}
	}
	crt, crtErr := os.ReadFile(filepath.Join(scratch, "tls.crt"))
	key, keyErr := os.ReadFile(filepath.Join(scratch, "tls.key"))
	valid := crtErr == nil && keyErr == nil && registryTLSPEMText(crt) && registryTLSPEMText(key) &&
		pemBlockIs(crt, "CERTIFICATE") && registryTLSPair(crt, key) && registryTLSNamesMatch(crt, sans)
	clear(key)
	if !valid {
		ui.WarnTo(errOut, "registry TLS: the legacy directory %s holds no valid pair for the registry hosts. Minting a fresh certificate.", l.dir)
		return false, nil
	}
	if err := d.registryTLSStore(ctx, vol, false, scratch, errOut); err != nil {
		return false, err
	}
	ui.WarnTo(errOut, "registry TLS cert imported from %s into volume %s. The running registry containers still mount %s. Next: lo registry down && lo registry up", l.dir, vol, l.dir)
	return true, nil
}

var (
	// errRegistryTLSOutOfProject is the error of registryTLSLegacyCopy for
	// a file whose links lead out of the project.
	errRegistryTLSOutOfProject = errors.New("the links of the legacy file lead out of the project")
	// errRegistryTLSNoFile is the error of registryTLSLegacyCopy for a
	// legacy entry that is no regular file (bash: [[ -f name ]] fails).
	errRegistryTLSNoFile = errors.New("the legacy entry is no regular file")
)

// registryTLSLegacyCopy copies the legacy file rel (relative to the project
// root base) to out, read once. path is the legacy path of the file, for
// the probe of a missing file and for the messages. lo follows the links
// of the file in base (registryTLSInRoot) and opens the file at their end
// through os.Root (O_NONBLOCK): os.Root refuses a path that leads out of the
// project at the open itself. Then it compares the open file with the file
// at the end of the links (os.SameFile): a link that changes after the open
// fails the check. errRegistryTLSNoFile when path is no regular file (lo
// checks it first, as bash does), and errRegistryTLSOutOfProject when the
// links lead out of the project. tls.key gets the mode 0600, as the mint
// writes it. bash: lo::registry_tls_legacy_copy.
func registryTLSLegacyCopy(base *os.Root, roots []string, rel, path, name, out string) error {
	if !fsutil.IsRegular(path) {
		return errRegistryTLSNoFile // bash: [[ -f name ]] in the legacy directory
	}
	var f *os.File
	end, err := registryTLSInRoot(base, roots, rel)
	if err == nil {
		registryTLSBeforeLegacyOpen(path)
		f, err = base.OpenFile(end, os.O_RDONLY|unix.O_NONBLOCK, 0)
	}
	if registryTLSEscapes(err) {
		return errRegistryTLSOutOfProject
	}
	if err != nil {
		return err
	}
	defer func() { _ = f.Close() }()
	registryTLSBeforeLegacyCheck(path)
	opened, err := f.Stat()
	if err != nil {
		return err
	}
	if end, err = registryTLSInRoot(base, roots, rel); err != nil {
		return err
	}
	at, err := base.Stat(end)
	if err != nil {
		return err
	}
	if !opened.Mode().IsRegular() || !os.SameFile(opened, at) {
		return fmt.Errorf("the legacy file %s changed after the open", path)
	}
	data, err := io.ReadAll(f)
	if err != nil {
		return err
	}
	defer clear(data)
	mode := fs.FileMode(0o644)
	if name == "tls.key" {
		mode = 0o600
	}
	return os.WriteFile(out, data, mode)
}

// registryTLSBeforeLegacyOpen runs after registryTLSLegacyCopy follows the
// links of the legacy file path and before it opens the file. It does
// nothing; a test changes a directory on the path in it.
var registryTLSBeforeLegacyOpen = func(string) {}

// registryTLSBeforeLegacyCheck runs after registryTLSLegacyCopy opens the
// legacy file path and before it compares the open file with the file at
// the path. It does nothing; a test changes the link in it.
var registryTLSBeforeLegacyCheck = func(string) {}

// registryTLSEscapes reports whether err is the error of os.Root for a path
// that leads out of the root (the os package keeps that error value to
// itself, so the check reads its text), or the same error of
// registryTLSInRoot.
func registryTLSEscapes(err error) bool {
	var pe *fs.PathError
	return errors.Is(err, errRegistryTLSEscapes) ||
		errors.As(err, &pe) && pe.Err != nil && pe.Err.Error() == "path escapes from parent"
}

// errRegistryTLSEscapes is the error of registryTLSInRoot for a link to an
// absolute path out of the project.
var errRegistryTLSEscapes = errors.New("the link leads out of the project")

// registryTLSInRoot follows the links of the last element of rel in base,
// 40 at most, and returns the path in base of the entry at their end, which
// is no link. A relative link resolves in base: os.Root refuses a path that
// leads out of it. os.Root follows no link to an absolute path, so lo maps
// such a link here: it counts when its target is under one of roots (the
// project root as Base names it, and its path with no link), as the path in
// base under that root. Another absolute target is errRegistryTLSEscapes.
func registryTLSInRoot(base *os.Root, roots []string, rel string) (string, error) {
	for range 40 {
		fi, err := base.Lstat(rel)
		if err != nil || fi.Mode()&fs.ModeSymlink == 0 {
			return rel, err
		}
		target, err := base.Readlink(rel)
		if err != nil {
			return "", err
		}
		if !filepath.IsAbs(target) {
			rel = filepath.Join(filepath.Dir(rel), target)
			continue
		}
		target, mapped := filepath.Clean(target), false
		for _, root := range roots {
			if r, ok := strings.CutPrefix(target, strings.TrimSuffix(root, string(filepath.Separator))+string(filepath.Separator)); ok {
				rel, mapped = r, true
				break
			}
		}
		if !mapped {
			return "", errRegistryTLSEscapes
		}
	}
	return "", fmt.Errorf("the links of %s: %w", rel, unix.ELOOP)
}

// registryTLSRemoveScratch removes a scratch dir of lo. A scratch dir can
// hold a private key, so a removal that fails is a [warn] that names it
// (bash: lo::registry_tls_remove_scratch).
func registryTLSRemoveScratch(dir string, errOut io.Writer) bool {
	if err := os.RemoveAll(dir); err != nil {
		ui.WarnTo(errOut, "registry TLS: lo cannot remove the scratch directory %s, which can hold a private key. Next: remove it by hand", dir)
		return false
	}
	return true
}

// registryTLSMint drives the Secret generator for the SAN set and stores
// the result in the volume (created when exists is false). The generator
// gets a scratch PATH_SECRETS under the domain dir (its leaf cache and the
// extracted files), removed on every exit. Returns the cert PEM.
//
// The generator is the ONE cert: implementation (leaf cache, CA handling)
// — kustomize/plugins/secret, imported as a package (WP3): the manifest
// below is handed to secret.Run in-process exactly as it used to go to the
// plugin binary's stdin, and the Secret it emits is parsed the same way.
// Under LO_RENDER=exec the binary at KUSTOMIZE_PLUGIN_HOME is exec'd as
// before (built on demand through the KustomizeBuild hook). Do not inline a
// second cert mint path.
func (d *Driver) registryTLSMint(ctx context.Context, domain, vol string, exists bool, sans []string, errOut io.Writer) ([]byte, error) {
	// The mode is validated (an unknown LO_RENDER fails closed here as it
	// does in the render); which path mints is SecretInProcess: the
	// imported generator on both builds unless LO_RENDER=exec asks for the
	// plugin binary explicitly.
	if _, err := render.CurrentMode(); err != nil {
		fmt.Fprintf(errOut, "error: %v\n", err)
		return nil, ui.Handled(err)
	}
	execPlugin := !render.SecretInProcess()
	var pluginBin string
	if execPlugin {
		pluginHome := config.KustomizePluginHome(d.deps.Paths)
		pluginBin = filepath.Join(pluginHome, filepath.FromSlash(toolchain.SecretPluginRel))
		// The Secret plugin mints the cert. It's needed across the lok8s
		// flow anyway, so build it on demand if it's missing and we can
		// (bash probed `declare -F kustomize::build`; the Go seam is the
		// injectable hook); otherwise fail with guidance.
		if !fsutil.IsExecutable(pluginBin) && d.Hooks.KustomizeBuild != nil {
			ui.DebugTo(errOut, "registry TLS: Secret plugin missing — building it (lo kustomize build)")
			_ = d.Hooks.KustomizeBuild(ctx)
		}
		if !fsutil.IsExecutable(pluginBin) {
			fmt.Fprintln(errOut, "error: spec.registries.tls is true (default) but the Secret plugin is not built at")
			fmt.Fprintf(errOut, "       %s. Build it with 'lo kustomize build' (needs go), or set\n", pluginBin)
			fmt.Fprintln(errOut, "       spec.registries.tls: false for plain-HTTP registries. Then retry.")
			return nil, ui.Handled(fmt.Errorf("secret plugin not built at %s", pluginBin))
		}
		// With LOK8S_SECRETS_NO_MINT set, the plugin must have the no-mint
		// run, as the in-process generator has: an older plugin ignores the
		// switch and mints (the leaf, and a CA in CAROOT when there is
		// none). The mint runs the plugin from the home that the check
		// probed (bash: build::_no_mint_capable in lo::registry_tls_mint).
		home, err := build.CheckNoMintPlugin(ctx, d.deps.Paths, d.deps.Runner, errOut, "registry TLS")
		if err != nil {
			return nil, err
		}
		if home != "" {
			pluginBin = filepath.Join(home, filepath.FromSlash(toolchain.SecretPluginRel))
		}
	}

	scratch, err := d.registryTLSScratch(domain, errOut)
	if err != nil {
		return nil, err
	}
	defer registryTLSRemoveScratch(scratch, errOut)

	// JSON array of SANs (compact, jq -c shape); YAML accepts it inline.
	var hostsJSON strings.Builder
	hostsJSON.WriteByte('[')
	for i, s := range sans {
		if i > 0 {
			hostsJSON.WriteByte(',')
		}
		fmt.Fprintf(&hostsJSON, "%q", s)
	}
	hostsJSON.WriteByte(']')

	manifest := fmt.Sprintf(`apiVersion: secrets.lok8s.dev/v1
kind: Secret
metadata:
  name: %s
  namespace: %s
type: kubernetes.io/tls
cert:
  hosts: %s
`, registryTLSSecretName, registryTLSSecretNS, hostsJSON.String())

	var out strings.Builder
	if execPlugin {
		// The scratch store and the keys-only pin ride on the child's env
		// (appended after the inherited environment, so they win over an
		// inherited value); CAROOT and the rest are inherited as before.
		err = d.deps.Runner.Run(ctx, execx.Cmd{
			Name:   pluginBin, // absolute path — used as-is by the runner
			Env:    mintChildEnv(scratch),
			Stdin:  strings.NewReader(manifest),
			Stdout: &out,
			Stderr: d.stderr(),
		})
	} else {
		// In-process: no argv config path, so the generator reads the
		// manifest from stdin — the same protocol the exec above uses. A
		// failure is reported the way the plugin binary's main does
		// (plugin.Fail, through plugin.WriteFailure) on the same stream.
		err = secret.Run([]string{"Secret"}, strings.NewReader(manifest), &out, mintEnv(scratch))
		if err != nil {
			plugin.WriteFailure(d.stderr(), err)
		}
	}
	if err != nil {
		fmt.Fprintln(errOut, "error: the Secret plugin failed to mint the registry TLS cert")
		return nil, ui.Handled(fmt.Errorf("secret plugin failed: %w", err))
	}

	var secretOut struct {
		Data map[string]string `yaml:"data"`
	}
	_ = yaml.Unmarshal([]byte(out.String()), &secretOut)
	crtRaw, crtErr := base64.StdEncoding.DecodeString(secretOut.Data["tls.crt"])
	keyRaw, keyErr := base64.StdEncoding.DecodeString(secretOut.Data["tls.key"])
	if crtErr != nil || keyErr != nil || len(crtRaw) == 0 || len(keyRaw) == 0 {
		fmt.Fprintln(errOut, "error: registry TLS cert extraction failed (plugin output had no tls.crt/tls.key)")
		return nil, ui.Handled(fmt.Errorf("secret plugin output missing tls.crt/tls.key"))
	}
	if err := os.WriteFile(filepath.Join(scratch, "tls.crt"), crtRaw, 0o644); err != nil {
		return nil, err
	}
	if err := os.WriteFile(filepath.Join(scratch, "tls.key"), keyRaw, 0o600); err != nil {
		return nil, err
	}
	if err := os.WriteFile(filepath.Join(scratch, ".sans"), []byte(strings.Join(sans, "\n")+"\n"), 0o644); err != nil {
		return nil, err
	}
	if err := d.registryTLSStore(ctx, vol, exists, scratch, errOut); err != nil {
		return nil, err
	}
	d.tlsCrt = crtRaw
	ui.DebugTo(errOut, "minted registry TLS cert with SANs: %s", strings.Join(sans, " "))
	if err := d.registryTLSRetireLegacy(errOut); err != nil {
		return nil, err
	}
	return crtRaw, nil
}

// registryTLSScratch makes a new scratch dir (0700) under the domain dir,
// after a sweep of the old ones: a run killed mid-way leaves its scratch
// (and the key in it) behind. The sweep removes the directories with the
// prefix that are older than registryTLSScratchMaxAge, and follows no
// link. The path to the domain dir is walked first
// (registryTLSDomainDir), and the scratch dir is made through os.Root. The
// mint and the import use it, and remove it on every exit
// (registryTLSRemoveScratch). bash: lo::registry_tls_scratch.
func (d *Driver) registryTLSScratch(domain string, errOut io.Writer) (string, error) {
	root, rel, err := d.registryTLSDomainDir(domain, errOut)
	if err != nil {
		return "", err
	}
	defer func() { _ = root.Close() }()
	domainDir := filepath.Join(root.Name(), rel)
	var entries []fs.DirEntry
	if dir, err := root.Open(rel); err == nil {
		entries, _ = dir.ReadDir(-1)
		_ = dir.Close()
	}
	removed := 0
	for _, e := range entries {
		if !e.IsDir() || !strings.HasPrefix(e.Name(), registryTLSScratchPrefix) {
			continue // directories only, and no link, as the bash sweep
		}
		info, err := e.Info()
		if err != nil || time.Since(info.ModTime()) <= registryTLSScratchMaxAge {
			continue
		}
		if registryTLSRemoveScratch(filepath.Join(domainDir, e.Name()), errOut) {
			removed++
		}
	}
	if removed > 0 {
		ui.DebugTo(errOut, "registry TLS: removed %d stale scratch dir(s) under %s", removed, domainDir)
	}
	for {
		name := registryTLSScratchPrefix + rand.Text()
		err := root.Mkdir(filepath.Join(rel, name), 0o700)
		if errors.Is(err, fs.ErrExist) {
			continue
		}
		if err != nil {
			return "", err
		}
		return filepath.Join(domainDir, name), nil
	}
}

// registryTLSDomainDir opens an os.Root on the project root (or on the
// clusters dir, when that is not under the project root) and walks the
// path from there to the domain dir with Lstat. It makes a missing
// directory (0755). A symbolic link or a file on the path is an error after
// its line on errOut: lo writes no scratch dir through a link. It returns
// the root and the path of the domain dir in it. bash:
// lo::registry_tls_domain_dir.
func (d *Driver) registryTLSDomainDir(domain string, errOut io.Writer) (*os.Root, string, error) {
	at, rel := d.deps.Paths.Base, ""
	if r, err := filepath.Rel(at, d.deps.Paths.Clusters); err == nil && r != ".." && !strings.HasPrefix(r, ".."+string(filepath.Separator)) {
		rel = r
	} else {
		at = d.deps.Paths.Clusters
	}
	domainDir := filepath.Join(d.deps.Paths.Clusters, domain)
	root, err := os.OpenRoot(at)
	if err != nil {
		fmt.Fprintf(errOut, "error: registry TLS: lo cannot make its scratch directory in %s. Next: check %s\n", domainDir, at)
		return nil, "", ui.Handled(err)
	}
	cur := ""
	for part := range strings.SplitSeq(filepath.ToSlash(filepath.Join(rel, domain)), "/") {
		if part == "" || part == "." {
			continue
		}
		cur = filepath.Join(cur, part)
		fi, err := root.Lstat(cur)
		switch {
		case errors.Is(err, fs.ErrNotExist):
			err = root.Mkdir(cur, 0o755)
		case err != nil:
		case fi.Mode()&fs.ModeSymlink != 0:
			_ = root.Close()
			link := filepath.Join(at, cur)
			fmt.Fprintf(errOut, "error: registry TLS: lo does not make its scratch directory in %s through the symbolic link %s. Next: replace the link with a directory\n", domainDir, link)
			return nil, "", ui.Handled(fmt.Errorf("the domain dir %s is under the link %s", domainDir, link))
		case !fi.IsDir():
			err = fmt.Errorf("%s is no directory", filepath.Join(at, cur))
		}
		if err != nil {
			_ = root.Close()
			fmt.Fprintf(errOut, "error: registry TLS: lo cannot make its scratch directory in %s. Next: check %s\n", domainDir, filepath.Join(at, cur))
			return nil, "", ui.Handled(err)
		}
	}
	return root, cur, nil
}

// registryTLSRetireLegacy removes the legacy pair of
// `<Base>/.secrets/tls/registries`: tls.key first, then tls.crt (bash:
// lo::registry_tls_retire_legacy). The callers run it when the volume holds
// a valid leaf: after a mint, and on each up-to-date run, so a removal that
// failed runs again. The volume holds the certificate since v0.4.0. A
// container that still bind-mounts the directory serves the certificate
// that it read at its start: lo up recreates it when the certificate
// changes (its config hash), and lo registry tls renew does not restart it.
//
// The walk is registryTLSLegacyWalk. lo does not remove a file through a
// link on the path: a link there could point the removal out of the
// project. A link as the file itself goes, not its target. A file that lo
// cannot remove, or a directory in its place, fails. The removal goes
// through the directory that the walk checked (registryTLSOpenLegacy), not
// through the path again.
func (d *Driver) registryTLSRetireLegacy(errOut io.Writer) error {
	l, found, err := d.registryTLSLegacyWalk(errOut)
	if err != nil || !found {
		return err // no legacy directory, or the error of the walk
	}
	dir, link := l.dir, l.link
	var legacy *os.Root
	defer func() {
		if legacy != nil {
			_ = legacy.Close()
		}
	}()
	for _, name := range []string{"tls.key", "tls.crt"} {
		path := filepath.Join(dir, name)
		fi, err := os.Lstat(path)
		if errors.Is(err, fs.ErrNotExist) {
			continue
		}
		if err != nil {
			return registryTLSLegacyUnreadable(errOut, dir, err)
		}
		if link != "" {
			fmt.Fprintf(errOut, "error: registry TLS: lo does not remove the legacy file %s through the symbolic link %s. Next: remove the file by hand\n", path, link)
			return ui.Handled(fmt.Errorf("the legacy file %s is under the link %s", path, link))
		}
		switch {
		case fi.IsDir():
			// Remove would remove an empty directory; bash's rm -f refuses it.
			err = fmt.Errorf("%s is a directory", path)
		case legacy == nil:
			if legacy, err = d.registryTLSOpenLegacy(l.info); err == nil {
				err = legacy.Remove(name)
			}
		default:
			err = legacy.Remove(name)
		}
		if err != nil {
			fmt.Fprintf(errOut, "error: registry TLS: lo cannot remove the legacy file %s. Next: remove it by hand\n", path)
			return ui.Handled(fmt.Errorf("remove the legacy file %s: %w", path, err))
		}
		ui.DebugTo(errOut, "registry TLS: removed the legacy file %s", path)
	}
	return nil
}

// registryTLSLegacy is a legacy directory that registryTLSLegacyWalk
// found: its path, its FileInfo from the walk (of the target, for a link),
// and the first symbolic link on the path, or "".
type registryTLSLegacy struct {
	dir  string
	info fs.FileInfo
	link string
}

// registryTLSLegacyWalk walks the legacy path below Base (.secrets, tls,
// registries) with os.Lstat, and follows a link with os.Stat. found is
// false when there is no legacy directory (a missing entry, or a file on
// the path). Only a missing entry is "not there": a directory that lo
// cannot search, another error of Lstat, or a link on the path that leads
// to nothing, is an error after its line on errOut. bash:
// lo::registry_tls_legacy_walk.
func (d *Driver) registryTLSLegacyWalk(errOut io.Writer) (registryTLSLegacy, bool, error) {
	l := registryTLSLegacy{dir: d.deps.Paths.Base}
	for part := range strings.SplitSeq(legacyRegistryTLSRel, "/") {
		path := filepath.Join(l.dir, part)
		fi, err := os.Lstat(path)
		if errors.Is(err, fs.ErrNotExist) {
			return registryTLSLegacy{}, false, nil
		}
		if err != nil {
			return registryTLSLegacy{}, false, registryTLSLegacyUnreadable(errOut, l.dir, err)
		}
		if fi.Mode()&fs.ModeSymlink != 0 {
			if l.link == "" {
				l.link = path
			}
			if fi, err = os.Stat(path); err != nil {
				// bash: stat -L fails. It cannot tell a missing target
				// from one that it cannot reach, so neither counts as
				// "not there".
				fmt.Fprintf(errOut, "error: registry TLS: the symbolic link %s leads to no directory that lo can read. Next: fix the link, or remove it\n", path)
				return registryTLSLegacy{}, false, ui.Handled(fmt.Errorf("follow the link %s: %w", path, err))
			}
		}
		if !fi.IsDir() {
			return registryTLSLegacy{}, false, nil // a file: no legacy pair under it
		}
		l.dir = path
		l.info = fi
	}
	return l, true, nil
}

// registryTLSOpenLegacy opens the legacy directory for the removal and the
// import: os.OpenRoot on Base, then OpenRoot of the relative legacy path in
// it, which fails when the path leaves Base through a link. Then the
// removal and the import act on that directory and read no path to it
// again. The directory must be the one that the walk checked (want): a
// link that took the place of a directory on the path since the walk opens
// another directory, also one inside Base. bash:
// lo::registry_tls_legacy_enter.
func (d *Driver) registryTLSOpenLegacy(want fs.FileInfo) (*os.Root, error) {
	registryTLSBeforeOpenLegacy()
	base, err := os.OpenRoot(d.deps.Paths.Base)
	if err != nil {
		return nil, err
	}
	defer func() { _ = base.Close() }()
	legacy, err := base.OpenRoot(filepath.FromSlash(legacyRegistryTLSRel))
	if err != nil {
		return nil, err
	}
	got, err := legacy.Stat(".")
	if err == nil && !os.SameFile(got, want) {
		err = errors.New("the legacy directory changed after the walk")
	}
	if err != nil {
		_ = legacy.Close()
		return nil, err
	}
	return legacy, nil
}

// registryTLSBeforeOpenLegacy runs before registryTLSOpenLegacy opens the
// legacy directory. It does nothing; a test changes the path in it.
var registryTLSBeforeOpenLegacy = func() {}

// registryTLSLegacyUnreadable prints and returns the error for a directory
// on the legacy path that lo cannot read: an error of Lstat other than "not
// there" (bash: lo::registry_tls_legacy_unreadable).
func registryTLSLegacyUnreadable(errOut io.Writer, dir string, err error) error {
	fmt.Fprintf(errOut, "error: registry TLS: lo cannot read the legacy directory %s. Next: fix its permissions, or remove it by hand\n", dir)
	return ui.Handled(fmt.Errorf("read the legacy directory %s: %w", dir, err))
}

// registryTLSStore copies the registryTLSFiles present in dir into the
// volume, creating it first when exists is false. Populated through a
// throwaway container that mounts the volume: no image of our own, no
// running registry needed. dir is a scratch dir of lo
// (registryTLSScratch) that holds plain files: the mint writes them, and
// the import copies the bytes that it checked into it.
func (d *Driver) registryTLSStore(ctx context.Context, vol string, exists bool, dir string, errOut io.Writer) error {
	if !exists {
		if errText, err := d.errOutput(ctx, "docker", "volume", "create", vol); err != nil {
			fmt.Fprintf(errOut, "error: docker volume create %s failed: %s\n", vol, dockerErrSummary(errText))
			return ui.Handled(fmt.Errorf("docker volume create %s: %w", vol, err))
		}
	}
	return d.withTLSVolume(ctx, vol, errOut, func(ctr string) error {
		for _, name := range registryTLSFiles {
			src := filepath.Join(dir, name)
			if !fsutil.FileExists(src) {
				continue
			}
			if errText, err := d.errOutput(ctx, "docker", "cp", src, ctr+":"+RegistryTLSMount+"/"+name); err != nil {
				fmt.Fprintf(errOut, "error: docker cp %s into volume %s failed: %s\n", name, vol, dockerErrSummary(errText))
				return ui.Handled(fmt.Errorf("docker cp %s into %s: %w", name, vol, err))
			}
		}
		return nil
	})
}

// registryTLSRead returns tls.crt and .sans from the volume. ok is false
// when the volume holds no complete pair: tls.crt must decode to a PEM
// CERTIFICATE block and tls.key to a PEM block (its bytes are checked and
// discarded, never kept), so an empty, truncated or non-PEM file (a crash
// mid `docker cp`) counts as missing and the caller mints again. err is a
// docker failure (the registry image could not be pulled, or the throwaway
// container could not be created; the error line is already on errOut) or
// a cancelled context.
func (d *Driver) registryTLSRead(ctx context.Context, vol string, errOut io.Writer) (crt, sans []byte, ok bool, err error) {
	return d.registryTLSReadFiles(ctx, vol, false, errOut)
}

// registryTLSReadPair is registryTLSRead that also requires tls.key to be
// the private key of tls.crt (registryTLSPair): a store that failed after
// tls.crt leaves the old key next to the new certificate (bash:
// lo::registry_tls_read with the pair check).
func (d *Driver) registryTLSReadPair(ctx context.Context, vol string, errOut io.Writer) (crt, sans []byte, ok bool, err error) {
	return d.registryTLSReadFiles(ctx, vol, true, errOut)
}

func (d *Driver) registryTLSReadFiles(ctx context.Context, vol string, pair bool, errOut io.Writer) (crt, sans []byte, ok bool, err error) {
	err = d.withTLSVolume(ctx, vol, errOut, func(ctr string) error {
		var hasCrt bool
		crt, hasCrt = d.volumeRead(ctx, ctr, "tls.crt")
		key, hasKey := d.volumeRead(ctx, ctr, "tls.key")
		sans, _ = d.volumeRead(ctx, ctr, ".sans")
		ok = hasCrt && hasKey && pemBlockIs(crt, "CERTIFICATE") && pemBlockIs(key, "")
		if ok && pair {
			ok = registryTLSPair(crt, key)
		}
		clear(key)
		return nil
	})
	if err != nil {
		return nil, nil, false, err
	}
	if !ok {
		crt = nil
	}
	return crt, sans, ok, nil
}

// pemBlockIs reports whether data starts with a PEM block, of the given
// type when typ is not empty.
func pemBlockIs(data []byte, typ string) bool {
	block, _ := pem.Decode(data)
	return block != nil && (typ == "" || block.Type == typ)
}

// registryTLSPair reports whether key is the private key of the first
// certificate of crt (bash: lo::registry_tls_pair, through openssl). The
// key must have the form of registryTLSKeyForm, and the key of the
// certificate a type of registryTLSKeyType. crypto/x509 makes the public
// half of an EC key from its private half, and validates an RSA key; bash
// checks the key with openssl pkey -check.
func registryTLSPair(crt, key []byte) bool {
	k := registryTLSKeyForm(key)
	if k == nil {
		return false
	}
	defer clear(k)
	pair, err := tls.X509KeyPair(crt, k)
	if err != nil {
		return false
	}
	leaf, err := x509.ParseCertificate(pair.Certificate[0])
	return err == nil && registryTLSKeyType(leaf.PublicKey)
}

// registryTLSKeyType reports whether pub has a type that lo takes: RSA,
// ECDSA on P-256, P-384 or P-521, or Ed25519 (bash: the asn1parse case of
// lo::registry_tls_pair). These are the types that tls.X509KeyPair loads,
// without P-224: crypto/x509 reads P-224, and the bash check refuses it.
// openssl also reads Ed448, which Go cannot load: both trees refuse it.
func registryTLSKeyType(pub any) bool {
	switch k := pub.(type) {
	case *rsa.PublicKey, ed25519.PublicKey:
		return true
	case *ecdsa.PublicKey:
		return k.Curve == elliptic.P256() || k.Curve == elliptic.P384() || k.Curve == elliptic.P521()
	}
	return false
}

// registryTLSPEMText reports whether b holds PEM text only: the letters,
// digits, + / and = of base64, the - and the space of the BEGIN and END
// lines, and line feeds (bash: lo::registry_tls_pem_text). The import
// refuses a legacy file with another byte (a 0x01, a CR, a NUL): the key
// check takes off the 0x01 bytes for the read of the volume, and the
// import must check the same bytes that it stores.
func registryTLSPEMText(b []byte) bool {
	for _, c := range b {
		switch {
		case 'A' <= c && c <= 'Z', 'a' <= c && c <= 'z', '0' <= c && c <= '9':
		case c == '+', c == '/', c == '=', c == '-', c == ' ', c == '\n':
		default:
			return false
		}
	}
	return true
}

var (
	registryTLSKeyBegin = regexp.MustCompile("^-----BEGIN ((EC|RSA) )?PRIVATE KEY-----$")
	registryTLSKeyLine  = regexp.MustCompile("^[A-Za-z0-9+/=]+$")
)

// registryTLSKeyForm returns a copy of key without its 0x01 bytes (bash:
// tr -d '\001', which takes off the end mark of the volume read), or nil
// when the key does not have the one form that lo reads (bash: the awk of
// lo::registry_tls_pair). The form: a BEGIN line with the label PRIVATE
// KEY, EC PRIVATE KEY or RSA PRIVATE KEY, then one or more lines of base64
// characters only, then the END line of that label as the last line. The
// line break after the END line is optional. Thus a header line (an
// encrypted key, Proc-Type and DEK-Info in any spelling), a CR at a line
// end, a blank line, a block before the key (EC PARAMETERS) or text after
// the END line is not that form. The caller clears the copy.
func registryTLSKeyForm(key []byte) []byte {
	k := bytes.ReplaceAll(key, []byte{1}, nil)
	lines := bytes.Split(bytes.TrimSuffix(k, []byte("\n")), []byte("\n"))
	n := len(lines)
	ok := n >= 3 && registryTLSKeyBegin.Match(lines[0]) &&
		bytes.Equal(lines[n-1], bytes.Replace(lines[0], []byte("BEGIN"), []byte("END"), 1))
	for i := 1; ok && i < n-1; i++ {
		ok = registryTLSKeyLine.Match(lines[i])
	}
	if !ok {
		clear(k)
		return nil
	}
	return k
}

// registryTLSNamesMatch reports whether the first certificate of crt names
// exactly the hosts of sans, in any order: each of its DNS names and IP
// addresses is in sans, each entry of sans is one of them, and it has no
// name of another kind (bash: lo::registry_tls_names_match, through
// openssl, which lists each name). The host trusts the dev CA, so a name
// outside the set (the upstream domain of a mirror, from an earlier
// release) is a mismatch: the caller mints again, and lo never takes the
// .sans file on trust.
func registryTLSNamesMatch(crt []byte, sans []string) bool {
	leaf, err := parseLeaf(crt)
	if err != nil {
		return false
	}
	// crypto/x509 keeps no other name kind (an otherName, a directory
	// name), so count the names of the extension.
	if n, ok := subjectAltNameCount(leaf); !ok || n != len(leaf.DNSNames)+len(leaf.IPAddresses) {
		return false
	}
	got := map[string]bool{}
	for _, name := range leaf.DNSNames {
		got[name] = true
	}
	for _, ip := range leaf.IPAddresses {
		got[ip.String()] = true
	}
	want := map[string]bool{}
	for _, s := range sans {
		want[s] = true
	}
	return maps.Equal(got, want)
}

// oidSubjectAltName is the subjectAltName extension (RFC 5280, 4.2.1.6).
var oidSubjectAltName = asn1.ObjectIdentifier{2, 5, 29, 17}

// subjectAltNameCount returns the number of names in the subjectAltName
// extension of leaf, of any kind; 0 without the extension. ok is false
// when the extension does not parse. crypto/x509 refuses a certificate
// with the extension twice.
func subjectAltNameCount(leaf *x509.Certificate) (n int, ok bool) {
	for _, ext := range leaf.Extensions {
		if !ext.Id.Equal(oidSubjectAltName) {
			continue
		}
		var seq asn1.RawValue
		rest, err := asn1.Unmarshal(ext.Value, &seq)
		if err != nil || len(rest) > 0 {
			return 0, false
		}
		for in := seq.Bytes; len(in) > 0; n++ {
			var name asn1.RawValue
			if in, err = asn1.Unmarshal(in, &name); err != nil {
				return 0, false
			}
		}
	}
	return n, true
}

// withTLSVolume runs fn against a throwaway container that mounts vol at
// RegistryTLSMount (`docker cp` needs a container). The container is
// removed on every exit.
func (d *Driver) withTLSVolume(ctx context.Context, vol string, errOut io.Writer, fn func(ctr string) error) error {
	ctr := vol + "-io"
	_ = d.runQuiet(ctx, "docker", "rm", "-f", ctr)
	if err := d.ensureRegistryImage(ctx, errOut); err != nil {
		return err
	}
	if errText, err := d.errOutput(ctx, "docker", "container", "create", "--name", ctr,
		"--volume", vol+":"+RegistryTLSMount, RegistryImage); err != nil {
		fmt.Fprintf(errOut, "error: docker container create %s (volume %s) failed: %s\n", ctr, vol, dockerErrSummary(errText))
		return ui.Handled(fmt.Errorf("docker container create %s: %w", ctr, err))
	}
	defer func() { _ = d.runQuiet(ctx, "docker", "rm", "-f", ctr) }()
	return fn(ctr)
}

// volumeRead returns one file of the mounted volume through
// `docker cp <ctr>:<mount>/<name> -`, a tar stream with that one entry.
// ok is false when docker fails (no such file) or the stream is empty.
func (d *Driver) volumeRead(ctx context.Context, ctr, name string) ([]byte, bool) {
	var out bytes.Buffer
	err := d.deps.Runner.Run(ctx, execx.Cmd{
		Name: "docker", Args: []string{"cp", ctr + ":" + RegistryTLSMount + "/" + name, "-"},
		Stdout: &out, Stderr: io.Discard,
	})
	if err != nil {
		return nil, false
	}
	return tarFirstFile(out.Bytes())
}

// tarFileLimit bounds one volume entry (a PEM pair is a few KiB); an
// entry above it is refused, never truncated.
const tarFileLimit = 1 << 20

// tarFirstFile returns the first regular entry of a tar stream. ok is
// false for an empty entry (a crash mid `docker cp` leaves one), an entry
// above tarFileLimit, or a body shorter than its header says.
func tarFirstFile(stream []byte) ([]byte, bool) {
	tr := tar.NewReader(bytes.NewReader(stream))
	for {
		h, err := tr.Next()
		if err != nil {
			return nil, false
		}
		if h.Typeflag != tar.TypeReg {
			continue
		}
		if h.Size <= 0 || h.Size > tarFileLimit {
			return nil, false
		}
		data := make([]byte, h.Size)
		if _, err := io.ReadFull(tr, data); err != nil {
			return nil, false
		}
		return data, true
	}
}

// volumeExists is `docker volume inspect <name>`.
func (d *Driver) volumeExists(ctx context.Context, name string) bool {
	_, err := d.output(ctx, "docker", "volume", "inspect", "-f", "{{.Name}}", name)
	return err == nil
}

// registryMount is what one registry container mounts at RegistryTLSMount.
type registryMount struct {
	Container string
	// Kind is "volume", "bind", "none" (a container without the mount:
	// plain mode) or "absent" (no such container).
	Kind string
	// Source is the volume name or the bind-mount source directory.
	Source string
}

// registryCertMounts inspects every registry container of the set.
func (d *Driver) registryCertMounts(ctx context.Context, rf *RegistryFile) []registryMount {
	var mounts []registryMount
	for _, r := range rf.Registries {
		name, _ := rf.containerFor(r.Name)
		m := registryMount{Container: name, Kind: "absent"}
		out, err := d.output(ctx, "docker", "inspect", "-f",
			`{{range .Mounts}}{{.Destination}}|{{.Type}}|{{.Name}}|{{.Source}}{{"\n"}}{{end}}`, name)
		if err == nil {
			m.Kind = "none"
			for line := range strings.SplitSeq(out, "\n") {
				f := strings.Split(line, "|")
				if len(f) != 4 || f[0] != RegistryTLSMount {
					continue
				}
				m.Kind = f[1]
				m.Source = f[3]
				if f[1] == "volume" {
					m.Source = f[2]
				}
			}
		}
		mounts = append(mounts, m)
	}
	return mounts
}

// RegistryTLSStatus prints the set's certificate and what each container
// mounts (`lo registry tls status`, Go-only).
func (d *Driver) RegistryTLSStatus(ctx context.Context, domain string, out, errOut io.Writer) error {
	if err := d.registryInit(domain, errOut); err != nil {
		return err
	}
	rf, err := regFile()
	if err != nil {
		fmt.Fprintln(errOut, err)
		return ui.Handled(err)
	}
	if !rf.TLS {
		fmt.Fprintf(out, "registry TLS  off (spec.registries.tls: false in %s)\n", domain)
		return nil
	}
	vol := rf.tlsVolume()
	fmt.Fprintf(out, "registry TLS  on\n")
	fmt.Fprintf(out, "volume        %s\n", vol)
	if !d.volumeExists(ctx, vol) {
		fmt.Fprintf(out, "certificate   none. The volume does not exist. Next: lo up\n")
	} else if crt, sans, ok, err := d.registryTLSRead(ctx, vol, errOut); err != nil {
		return err
	} else if !ok {
		fmt.Fprintf(out, "certificate   none. The volume holds no complete tls.crt + tls.key pair. Next: lo registry tls renew\n")
	} else {
		leaf, err := parseLeaf(crt)
		if err != nil {
			fmt.Fprintf(out, "certificate   unreadable: %v. Next: lo registry tls renew\n", err)
		} else {
			fmt.Fprintf(out, "not before    %s\n", leaf.NotBefore.UTC().Format("2006-01-02T15:04:05Z"))
			fmt.Fprintf(out, "not after     %s\n", leaf.NotAfter.UTC().Format("2006-01-02T15:04:05Z"))
			var names []string
			names = append(names, leaf.DNSNames...)
			for _, ip := range leaf.IPAddresses {
				names = append(names, ip.String())
			}
			fmt.Fprintf(out, "sans          %s\n", strings.Join(names, " "))
		}
		want := strings.Join(registryTLSSANs(rf), "\n")
		if strings.TrimRight(string(sans), "\n") != want {
			fmt.Fprintf(out, "san set       stale. The registries changed since the mint. Next: lo registry tls renew\n")
		}
	}
	fmt.Fprintln(out, "containers")
	for _, m := range d.registryCertMounts(ctx, rf) {
		switch m.Kind {
		case "volume":
			fmt.Fprintf(out, "  %-28s volume %s\n", m.Container, m.Source)
		case "bind":
			fmt.Fprintf(out, "  %-28s bind %s (legacy). Next: lo registry down && lo registry up\n", m.Container, m.Source)
		case "none":
			fmt.Fprintf(out, "  %-28s no certificate mount\n", m.Container)
		default:
			fmt.Fprintf(out, "  %-28s absent\n", m.Container)
		}
	}
	return nil
}

// RegistryTLSRenew mints a fresh certificate into the volume and restarts
// the set's containers (`lo registry tls renew`, Go-only). The containers
// keep their config-hash label, which carries the old cert signature, so
// the next `lo up` recreates them with the new one; the cluster nodes need
// nothing, they trust the dev CA. A container that bind-mounts the legacy
// directory is not restarted: the mint removed the legacy pair, and a
// restart would not find it. A [warn] names the recreate command.
func (d *Driver) RegistryTLSRenew(ctx context.Context, domain string, out, errOut io.Writer) error {
	if err := d.registryInit(domain, errOut); err != nil {
		return err
	}
	rf, err := regFile()
	if err != nil {
		fmt.Fprintln(errOut, err)
		return ui.Handled(err)
	}
	if !rf.TLS {
		fmt.Fprintf(errOut, "error: spec.registries.tls is false in %s. There is no certificate to renew.\n", domain)
		return ui.Handled(fmt.Errorf("registry TLS off for %s", domain))
	}
	sans := registryTLSSANs(rf)
	if len(sans) == 0 {
		fmt.Fprintln(errOut, "error: no registry SANs resolved — cannot mint registry TLS cert")
		return ui.Handled(fmt.Errorf("no registry SANs"))
	}
	vol := rf.tlsVolume()
	if _, err := d.registryTLSMint(ctx, domain, vol, d.volumeExists(ctx, vol), sans, errOut); err != nil {
		return err
	}
	fmt.Fprintf(out, "registry TLS renewed: volume %s, %d SANs\n", vol, len(sans))
	for _, m := range d.registryCertMounts(ctx, rf) {
		if m.Kind == "absent" {
			continue
		}
		if m.Kind == "bind" {
			ui.WarnTo(errOut, "registry TLS: %s mounts the legacy directory %s and keeps the old certificate. Next: lo registry down && lo registry up", m.Container, m.Source)
			continue
		}
		if err := d.runQuiet(ctx, "docker", "restart", m.Container); err != nil {
			fmt.Fprintf(errOut, "error: docker restart %s failed. Next: lo registry down && lo registry up\n", m.Container)
			return ui.Handled(fmt.Errorf("docker restart %s: %w", m.Container, err))
		}
		fmt.Fprintf(out, "restarted %s\n", m.Container)
	}
	fmt.Fprintln(out, "Next: run 'lo up' in each cluster that uses the set. It picks the certificate up there.")
	return nil
}

// RegistryTLSDoctor is the `lo doctor` line for the set's certificate
// mounts: "" when TLS is off, no set is configured or none of its
// containers exist (docker is not consulted for a domain without a
// registry JSON). warn is true for a legacy bind mount.
func (d *Driver) RegistryTLSDoctor(ctx context.Context, domain string) (line string, warn bool) {
	path := filepath.Join(d.deps.Paths.Clusters, domain, ".registries.json")
	if !fsutil.FileExists(path) {
		return "", false
	}
	rf, err := loadRegistryFile(path)
	if err != nil || !rf.TLS {
		return "", false
	}
	var volumes, binds, bindSrc []string
	for _, m := range d.registryCertMounts(ctx, rf) {
		switch m.Kind {
		case "volume":
			volumes = append(volumes, m.Container)
		case "bind":
			binds = append(binds, m.Container)
			bindSrc = append(bindSrc, m.Source)
		}
	}
	switch {
	case len(binds) > 0:
		return fmt.Sprintf("registry TLS: %d of %d containers mount the legacy directory %s. Next: lo registry down && lo registry up",
			len(binds), len(rf.Registries), bindSrc[0]), true
	case len(volumes) > 0:
		return fmt.Sprintf("registry TLS: %d containers mount volume %s", len(volumes), rf.tlsVolume()), false
	}
	return "", false
}

// parseLeaf parses the first certificate of a PEM bundle.
func parseLeaf(pemBytes []byte) (*x509.Certificate, error) {
	block, _ := pem.Decode(pemBytes)
	if block == nil {
		return nil, fmt.Errorf("no PEM block")
	}
	return x509.ParseCertificate(block.Bytes)
}
