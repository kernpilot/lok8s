package lo

// testutil_test.go — hermetic test infrastructure. ALL external tools run
// through the fake runner; no real docker/kind/kubectl/ssh is ever invoked
// (live kind clusters exist on dev machines — hermeticity here is a safety
// property, not just speed).
//
// The file-backed fake docker mirrors the bats fake in
// tests/unit/registry_lifecycle_test.bats: containers/<name> holds
// "status\nhash", networks/<net> holds "ip/prefix name" member lines,
// networks/<net>.meta holds "subnet\nrange" — enough state for the
// reconcile matrix to be exercised end-to-end without a daemon.

import (
	"archive/tar"
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"flag"

	"github.com/kernpilot/lok8s/internal/clock"
	"github.com/kernpilot/lok8s/internal/config"
	"github.com/kernpilot/lok8s/internal/driver"
	"github.com/kernpilot/lok8s/internal/execx"
	"github.com/kernpilot/lok8s/internal/fsutil"
	"github.com/kernpilot/lok8s/internal/testutil"
)

// update rewrites the golden files with the current output:
// go test ./internal/driver/lo/ -update
var update = flag.Bool("update", false, "rewrite the golden files")

type fakeRunner struct {
	t *testing.T
	// calls records every invocation as "name arg1 arg2 …".
	calls []string
	// handler answers an invocation; nil handler = success, no output.
	handler func(c execx.Cmd) error
}

func (r *fakeRunner) Run(ctx context.Context, c execx.Cmd) error {
	r.calls = append(r.calls, strings.Join(append([]string{c.Name}, c.Args...), " "))
	if r.handler != nil {
		return r.handler(c)
	}
	return nil
}

func (r *fakeRunner) callsMatching(sub string) []string {
	var out []string
	for _, c := range r.calls {
		if strings.Contains(c, sub) {
			out = append(out, c)
		}
	}
	return out
}

func writeOut(c execx.Cmd, s string) {
	if c.Stdout != nil {
		io.WriteString(c.Stdout, s)
	}
}

func writeErr(c execx.Cmd, s string) {
	if c.Stderr != nil {
		io.WriteString(c.Stderr, s)
	}
}

// testDriver builds a Driver over a temp project tree + fake runner. The
// sleep seam is a no-op (waits become instant).
func testDriver(t *testing.T) (*Driver, *fakeRunner, *bytes.Buffer, *config.Paths) {
	t.Helper()
	base := t.TempDir()
	p := &config.Paths{
		Base:     base,
		Bin:      filepath.Join(base, ".bin"),
		Lok8s:    filepath.Join(base, ".lok8s"),
		Clusters: filepath.Join(base, "clusters"),
	}
	runner := &fakeRunner{t: t}
	var errBuf bytes.Buffer
	d := New(&driver.Deps{Paths: p, Runner: runner, Stderr: &errBuf})
	d.sleep = clock.NoSleep
	d.SetOutput(io.Discard)

	// Env hygiene: the driver communicates through process env exactly like
	// the bash; scrub the cross-test bleed (t.Setenv restores on cleanup).
	for _, k := range []string{
		"LOK8S_REGISTRY_JSON", "LOK8S_NETWORK_BASE_IP", "LOK8S_NETWORK_SUBNET",
		"LOK8S_NETWORK_CIDR", "KIND_EXPERIMENTAL_DOCKER_NETWORK",
		"LOK8S_LB_POOL", "LOK8S_REMOTE", "LOK8S_REMOTE_IP", "LOK8S_REMOTE_USER",
		"LOK8S_REMOTE_MODE", "LOK8S_REMOTE_EXPOSE", "LOK8S_REMOTE_SYNC_PATH",
		"LOK8S_REMOTE_SYNC_DEST", "LOK8S_REMOTE_SYNC_EXCLUDE", "LOK8S_REMOTE_TILT",
		"LOK8S_CP_COUNT", "LOK8S_WORKER_COUNT", "LOK8S_HOST_PORTS",
		"LOK8S_EXTRA_MOUNTS_COUNT", "LOK8S_MAX_CONCURRENT_DOWNLOADS",
		"LOK8S_NETWORK_DNS_SEARCH",
		"LOK8S_SPEC_OIDC_ISSUER", "LOK8S_SPEC_OIDC_CLIENTID", "DOMAIN_NAME",
		"CAROOT", "PATH_SECRETS", "KUSTOMIZE_PLUGIN_HOME", "DEBUG", "KAPPLY_TTY",
	} {
		t.Setenv(k, "")
		os.Unsetenv(k)
	}
	t.Setenv("LO_REGISTRY_STATE_DIR", filepath.Join(base, "registry-state"))
	// kapply off-tty passthrough in tests (like the bats
	// LOK8S_NONINTERACTIVE=1).
	t.Setenv("LOK8S_NONINTERACTIVE", "1")

	return d, runner, &errBuf, p
}

func readFileT(t *testing.T, path string) string {
	t.Helper()
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read %s: %v", path, err)
	}
	return string(raw)
}

// specShared is the registry_lifecycle_test.bats spec: plain-HTTP, one
// shared pull-through mirror, slot-free explicit network.
const specShared = `apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: test-lifecycle
spec:
  cluster:
    domain: test.lok8s.dev
  network:
    name: lok8s
    cidr: "10.125.50.0/24"
  registries:
    tls: false
    shared:
      enabled: true
      network:
        name: lok8s-registries
        cidr: "10.125.200.0/24"
    mirrors:
      - name: io-docker
        url: https://registry-1.docker.io
  runtime: kind
  bootstrap: []
`

// writeLifecycleFixture writes the spec + the driver's registry config
// templates into the temp tree (the bats vendored these the same way).
func writeLifecycleFixture(t *testing.T, p *config.Paths) string {
	t.Helper()
	cy := filepath.Join(p.Clusters, "test.lok8s.dev", "cluster.lok8s.yaml")
	testutil.WriteFile(t, cy, specShared)
	regDir := filepath.Join(p.Lok8s, "drivers", "lo", "cluster", "registry")
	testutil.WriteFile(t, filepath.Join(regDir, "build.yaml"), "version: 0.1\n")
	testutil.WriteFile(t, filepath.Join(regDir, "cache.yaml"), "version: 0.1\n")
	// The real mirror template (no per-mirror io-docker.yaml, matching the
	// shipped config dir) so the ${REMOTE_URL} substitution is exercised
	// via fallback.
	testutil.WriteFile(t, filepath.Join(regDir, "mirror.yaml"), realMirrorTemplate(t))
	return cy
}

// realMirrorTemplate reads the SHIPPED mirror.yaml from the repo — the
// render tests must exercise the real http:/proxy: stanzas, not stubs.
func realMirrorTemplate(t *testing.T) string {
	t.Helper()
	root := testutil.RepoRoot(t)
	return readFileT(t, filepath.Join(root, ".lok8s", "drivers", "lo", "cluster", "registry", "mirror.yaml"))
}

func realRegistryTemplate(t *testing.T, name string) string {
	t.Helper()
	root := testutil.RepoRoot(t)
	return readFileT(t, filepath.Join(root, ".lok8s", "drivers", "lo", "cluster", "registry", name))
}

// ── file-backed fake docker ──────────────────────────────

type fakeDocker struct {
	t   *testing.T
	dir string
	// log records every docker invocation, "docker <argv…>" (like the bats
	// DOCKER_LOG).
	log []string
	// wrap intercepts a call before the fake handles it; return handled=true
	// to override (the bats `eval _real_docker` pattern).
	wrap func(c execx.Cmd) (handled bool, err error)
	// failCpEntry makes `docker cp -` fail at the tar entry of that name,
	// after it wrote the entries before it (the bats FAIL_CP_INTO).
	failCpEntry string
	// cpEntries records each entry of each `docker cp -` stream as
	// "<name> <mode> <uid>:<gid>".
	cpEntries []string
}

func newFakeDocker(t *testing.T) *fakeDocker {
	t.Helper()
	dir := t.TempDir()
	for _, sub := range []string{"containers", "networks", "volumes"} {
		if err := os.MkdirAll(filepath.Join(dir, sub), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	f := &fakeDocker{t: t, dir: dir}
	f.createNetwork("lok8s", "", "")
	f.createNetwork("lok8s-registries", "", "")
	return f
}

func (f *fakeDocker) containerPath(name string) string {
	return filepath.Join(f.dir, "containers", name)
}
func (f *fakeDocker) networkPath(name string) string {
	return filepath.Join(f.dir, "networks", name)
}

func (f *fakeDocker) setContainer(name, status, hash string) {
	os.WriteFile(f.containerPath(name), []byte(status+"\n"+hash+"\n"), 0o644)
}

func (f *fakeDocker) containerStatus(name string) (status, hash string, ok bool) {
	raw, err := os.ReadFile(f.containerPath(name))
	if err != nil {
		return "", "", false
	}
	lines := strings.SplitN(string(raw), "\n", 3)
	status = lines[0]
	if len(lines) > 1 {
		hash = lines[1]
	}
	return status, hash, true
}

func (f *fakeDocker) createNetwork(name, subnet, ipRange string) {
	os.WriteFile(f.networkPath(name), nil, 0o644)
	os.WriteFile(f.networkPath(name)+".meta", []byte(subnet+"\n"+ipRange+"\n"), 0o644)
}

func (f *fakeDocker) setNetworkMeta(name, subnet, ipRange string) {
	os.WriteFile(f.networkPath(name)+".meta", []byte(subnet+"\n"+ipRange+"\n"), 0o644)
}

func (f *fakeDocker) networkMeta(name string) (subnet, ipRange string) {
	raw, err := os.ReadFile(f.networkPath(name) + ".meta")
	if err != nil {
		return "", ""
	}
	lines := strings.SplitN(string(raw), "\n", 3)
	subnet = lines[0]
	if len(lines) > 1 {
		ipRange = lines[1]
	}
	return subnet, ipRange
}

func (f *fakeDocker) addMember(network, ipWithPrefix, name string) {
	fp, _ := os.OpenFile(f.networkPath(network), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o644)
	fmt.Fprintf(fp, "%s %s\n", ipWithPrefix, name)
	fp.Close()
}

func (f *fakeDocker) removeMember(network, name string) {
	raw, err := os.ReadFile(f.networkPath(network))
	if err != nil {
		return
	}
	var kept []string
	for line := range strings.SplitSeq(strings.TrimRight(string(raw), "\n"), "\n") {
		if line == "" || strings.HasSuffix(line, " "+name) {
			continue
		}
		kept = append(kept, line)
	}
	content := strings.Join(kept, "\n")
	if content != "" {
		content += "\n"
	}
	os.WriteFile(f.networkPath(network), []byte(content), 0o644)
}

func (f *fakeDocker) members(network string) []string {
	raw, err := os.ReadFile(f.networkPath(network))
	if err != nil {
		return nil
	}
	var out []string
	for line := range strings.SplitSeq(strings.TrimRight(string(raw), "\n"), "\n") {
		if line != "" {
			out = append(out, line)
		}
	}
	return out
}

func (f *fakeDocker) hasMemberIP(network, ipWithPrefix, name string) bool {
	return slices.Contains(f.members(network), ipWithPrefix+" "+name)
}

// dockerVerb answers one docker verb. rest holds the argv after the matched
// prefix.
type dockerVerb func(f *fakeDocker, c execx.Cmd, rest []string) error

// dockerVerbs routes a docker argv by its longest matching prefix (two
// words for the network subcommands, one otherwise). A verb absent from the
// table succeeds silently, like `docker volume …` does here.
var dockerVerbs = map[string]dockerVerb{
	"inspect":            (*fakeDocker).inspectContainer,
	"rm":                 (*fakeDocker).removeContainer,
	"run":                (*fakeDocker).runContainer,
	"restart":            (*fakeDocker).restartContainer,
	"cp":                 (*fakeDocker).copyFiles,
	"container create":   (*fakeDocker).createContainer,
	"volume inspect":     (*fakeDocker).inspectVolume,
	"volume create":      (*fakeDocker).createVolume,
	"volume rm":          (*fakeDocker).removeVolume,
	"network inspect":    (*fakeDocker).inspectNetwork,
	"network disconnect": (*fakeDocker).disconnectNetwork,
	"network connect":    (*fakeDocker).connectNetwork,
	"network create":     (*fakeDocker).createNetworkVerb,
	"network rm":         (*fakeDocker).removeNetwork,
}

// handle answers a docker execx.Cmd against the file-backed state.
func (f *fakeDocker) handle(c execx.Cmd) error {
	if c.Name != "docker" {
		return nil
	}
	f.log = append(f.log, strings.Join(append([]string{"docker"}, c.Args...), " "))
	if f.wrap != nil {
		if handled, err := f.wrap(c); handled {
			return err
		}
	}
	args := c.Args
	for n := min(2, len(args)); n > 0; n-- {
		if verb, ok := dockerVerbs[strings.Join(args[:n], " ")]; ok {
			return verb(f, c, args[n:])
		}
	}
	return nil
}

// inspectContainer answers `docker inspect [-f FORMAT] NAME`: the status
// for a State.Status template, the config hash for a config-hash one.
func (f *fakeDocker) inspectContainer(c execx.Cmd, rest []string) error {
	format := ""
	if len(rest) >= 2 && rest[0] == "-f" {
		format = rest[1]
		rest = rest[2:]
	}
	if len(rest) == 0 {
		return fmt.Errorf("no target")
	}
	status, hash, ok := f.containerStatus(rest[0])
	if !ok {
		return fmt.Errorf("no such container")
	}
	switch {
	case strings.Contains(format, "State.Status"):
		writeOut(c, status+"\n")
	case strings.Contains(format, "config-hash"):
		writeOut(c, hash+"\n")
	case strings.Contains(format, ".Mounts"):
		// Destination|Type|Name|Source, the driver's registryCertMounts
		// template; Name is set for a volume, Source for a bind.
		if kind, src, ok := strings.Cut(f.containerMount(rest[0]), "|"); ok {
			if kind == "volume" {
				writeOut(c, RegistryTLSMount+"|volume|"+src+"|/var/lib/docker/volumes/"+src+"/_data\n")
			} else {
				writeOut(c, RegistryTLSMount+"|bind||"+src+"\n")
			}
		}
	}
	return nil
}

// removeContainer answers `docker rm [-f] NAME`. docker rm -f releases the
// container's endpoints; the fake mirrors that.
func (f *fakeDocker) removeContainer(_ execx.Cmd, rest []string) error {
	if len(rest) == 0 {
		return nil
	}
	target := rest[len(rest)-1]
	os.Remove(f.containerPath(target))
	nets, _ := os.ReadDir(filepath.Join(f.dir, "networks"))
	for _, n := range nets {
		if strings.HasSuffix(n.Name(), ".meta") {
			continue
		}
		f.removeMember(n.Name(), target)
	}
	return nil
}

// runContainer answers `docker run … --name N --ip IP --net=NET --label
// lok8s.dev/config-hash=H …`. A taken address fails like the daemon does
// and leaves the container behind in Created state.
func (f *fakeDocker) runContainer(c execx.Cmd, rest []string) error {
	var name, ip, net, hash, certMount string
	for i := range rest {
		switch {
		case rest[i] == "--name" && i+1 < len(rest):
			name = rest[i+1]
		case rest[i] == "--ip" && i+1 < len(rest):
			ip = rest[i+1]
		case strings.HasPrefix(rest[i], "--net="):
			net = strings.TrimPrefix(rest[i], "--net=")
		case rest[i] == "--label" && i+1 < len(rest):
			hash = strings.TrimPrefix(rest[i+1], "lok8s.dev/config-hash=")
		case rest[i] == "--volume" && i+1 < len(rest):
			certMount = mountSpec(rest[i+1])
		}
	}
	for _, m := range f.members(net) {
		if strings.HasPrefix(m, ip+"/") {
			f.setContainer(name, "created", hash)
			writeErr(c, "docker: failed to set up container networking: Address already in use\n")
			return fmt.Errorf("exit 125")
		}
	}
	f.setContainer(name, "running", hash)
	f.setContainerMount(name, certMount)
	f.addMember(net, ip+"/24", name)
	writeOut(c, "cid-"+name+"\n")
	return nil
}

// mountSpec classifies a `--volume SRC:DST[:ro]` argument whose DST is the
// registry cert path: "volume|NAME" for a named volume, "bind|PATH" for a
// host directory, "" for any other mount.
func mountSpec(arg string) string {
	parts := strings.Split(arg, ":")
	if len(parts) < 2 || parts[1] != RegistryTLSMount {
		return ""
	}
	if strings.HasPrefix(parts[0], "/") {
		return "bind|" + parts[0]
	}
	return "volume|" + parts[0]
}

// The cert mount of a container lives beside its status file.
func (f *fakeDocker) setContainerMount(name, mount string) {
	if mount == "" {
		os.Remove(f.containerPath(name) + ".mount")
		return
	}
	os.WriteFile(f.containerPath(name)+".mount", []byte(mount), 0o644)
}

func (f *fakeDocker) containerMount(name string) string {
	raw, _ := os.ReadFile(f.containerPath(name) + ".mount")
	return string(raw)
}

// Volumes are directories; their files are what `docker cp` moves.
func (f *fakeDocker) volumePath(name string) string { return filepath.Join(f.dir, "volumes", name) }

func (f *fakeDocker) volumeExists(name string) bool { return fsutil.DirExists(f.volumePath(name)) }

func (f *fakeDocker) volumeFile(name, file string) (string, bool) {
	raw, err := os.ReadFile(filepath.Join(f.volumePath(name), file))
	return string(raw), err == nil
}

func (f *fakeDocker) inspectVolume(_ execx.Cmd, rest []string) error {
	if len(rest) == 0 || !f.volumeExists(rest[len(rest)-1]) {
		return fmt.Errorf("no such volume")
	}
	return nil
}

func (f *fakeDocker) createVolume(c execx.Cmd, rest []string) error {
	name := rest[len(rest)-1]
	os.MkdirAll(f.volumePath(name), 0o755)
	writeOut(c, name+"\n")
	return nil
}

func (f *fakeDocker) removeVolume(_ execx.Cmd, rest []string) error {
	os.RemoveAll(f.volumePath(rest[len(rest)-1]))
	return nil
}

// createContainer answers `docker container create --name N --volume
// VOL:/etc/registry/certs IMAGE`: a Created container bound to the volume
// (docker creates a missing named volume on the fly; so does the fake).
func (f *fakeDocker) createContainer(_ execx.Cmd, rest []string) error {
	var name, mount string
	for i := range rest {
		switch {
		case rest[i] == "--name" && i+1 < len(rest):
			name = rest[i+1]
		case rest[i] == "--volume" && i+1 < len(rest):
			mount = mountSpec(rest[i+1])
		}
	}
	if name == "" {
		return fmt.Errorf("no --name")
	}
	if vol, ok := strings.CutPrefix(mount, "volume|"); ok {
		os.MkdirAll(f.volumePath(vol), 0o755)
	}
	f.setContainer(name, "created", "")
	f.setContainerMount(name, mount)
	return nil
}

// copyFiles answers `docker cp SRC CTR:/etc/registry/certs/F` (into the
// container's cert volume) and `docker cp CTR:/etc/registry/certs/F -` (a
// tar stream with the one entry on stdout, like the daemon's).
func (f *fakeDocker) copyFiles(c execx.Cmd, rest []string) error {
	if len(rest) != 2 {
		return fmt.Errorf("cp: want SRC DST") // no -L
	}
	ctrOf := func(spec string) (ctr, file string, ok bool) {
		ctr, path, found := strings.Cut(spec, ":")
		if !found || !strings.HasPrefix(path, RegistryTLSMount+"/") {
			return "", "", false
		}
		return ctr, strings.TrimPrefix(path, RegistryTLSMount+"/"), true
	}
	volumeOf := func(ctr string) (string, bool) {
		if _, _, ok := f.containerStatus(ctr); !ok {
			return "", false
		}
		return strings.CutPrefix(f.containerMount(ctr), "volume|")
	}
	if rest[1] == "-" {
		ctr, file, ok := ctrOf(rest[0])
		if !ok {
			return fmt.Errorf("cp: bad source %s", rest[0])
		}
		vol, ok := volumeOf(ctr)
		if !ok {
			return fmt.Errorf("cp: no such container %s", ctr)
		}
		data, ok := f.volumeFile(vol, file)
		if !ok {
			return fmt.Errorf("cp: no such file %s", file)
		}
		var buf bytes.Buffer
		tw := tar.NewWriter(&buf)
		tw.WriteHeader(&tar.Header{Name: file, Mode: 0o644, Size: int64(len(data)), Typeflag: tar.TypeReg})
		tw.Write([]byte(data))
		tw.Close()
		if c.Stdout != nil {
			c.Stdout.Write(buf.Bytes())
		}
		return nil
	}
	// lo stores the files as one tar stream on stdin into the mount dir:
	// no copy from a path on the host.
	ctr, dir, found := strings.Cut(rest[1], ":")
	if rest[0] != "-" || !found || dir != RegistryTLSMount || c.Stdin == nil {
		return fmt.Errorf("cp: want - CTR:%s with a tar stream, got %v", RegistryTLSMount, rest)
	}
	vol, ok := volumeOf(ctr)
	if !ok {
		return fmt.Errorf("cp: no such container %s", ctr)
	}
	tr := tar.NewReader(c.Stdin)
	for {
		h, err := tr.Next()
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return err
		}
		if h.Typeflag != tar.TypeReg || h.Name == "" || strings.ContainsAny(h.Name, "/\\") {
			return fmt.Errorf("cp: entry %q is no plain file", h.Name)
		}
		f.cpEntries = append(f.cpEntries, fmt.Sprintf("%s %04o %d:%d", h.Name, h.Mode, h.Uid, h.Gid))
		if h.Name == f.failCpEntry {
			writeErr(c, "Error response from daemon: no space left on device\n")
			return fmt.Errorf("cp: no space left on device")
		}
		data, err := io.ReadAll(tr)
		if err != nil {
			return err
		}
		path := filepath.Join(f.volumePath(vol), h.Name)
		if err := os.WriteFile(path, data, 0o600); err != nil {
			return err
		}
		if err := os.Chmod(path, os.FileMode(h.Mode).Perm()); err != nil {
			return err
		}
	}
}

func (f *fakeDocker) restartContainer(_ execx.Cmd, rest []string) error {
	name := rest[len(rest)-1]
	status, hash, ok := f.containerStatus(name)
	if !ok {
		return fmt.Errorf("no such container")
	}
	_ = status
	f.setContainer(name, "running", hash)
	return nil
}

// inspectNetwork answers `docker network inspect [-f|--format FORMAT] NET`.
// The template decides the answer: Subnet, IPRange, the member lines for
// an IPv4Address template, the member names for a Containers/Name one.
func (f *fakeDocker) inspectNetwork(c execx.Cmd, rest []string) error {
	var format, netName string
	for i := 0; i < len(rest); i++ {
		switch {
		case rest[i] == "--format" || rest[i] == "-f":
			if i+1 < len(rest) {
				format = rest[i+1]
				i++
			}
		case netName == "":
			netName = rest[i]
		}
	}
	if _, err := os.Stat(f.networkPath(netName)); err != nil {
		return fmt.Errorf("no such network")
	}
	subnet, ipRange := f.networkMeta(netName)
	switch {
	case strings.Contains(format, "Subnet"):
		writeOut(c, subnet+"\n")
	case strings.Contains(format, "IPRange"):
		writeOut(c, ipRange+"\n")
	case strings.Contains(format, "IPv4Address"):
		// ORDER MATTERS (mirrors the bats fake): the holder lookup's
		// template contains IPv4Address AND Containers/Name. This branch
		// must win.
		for _, m := range f.members(netName) {
			writeOut(c, m+"\n")
		}
	case strings.Contains(format, "Containers") && strings.Contains(format, "Name"):
		for _, m := range f.members(netName) {
			fields := strings.Fields(m)
			if len(fields) >= 2 {
				writeOut(c, fields[1]+"\n")
			}
		}
	default:
		for _, m := range f.members(netName) {
			writeOut(c, m+"\n")
		}
	}
	return nil
}

// disconnectNetwork answers `docker network disconnect [-f] NET NAME`.
func (f *fakeDocker) disconnectNetwork(_ execx.Cmd, rest []string) error {
	if len(rest) > 0 && rest[0] == "-f" {
		rest = rest[1:]
	}
	if len(rest) >= 2 {
		f.removeMember(rest[0], rest[1])
	}
	return nil
}

// connectNetwork answers `docker network connect [--gw-priority N] NET NAME`
// with a fixed address in the dynamic range.
func (f *fakeDocker) connectNetwork(_ execx.Cmd, rest []string) error {
	if len(rest) >= 2 && rest[0] == "--gw-priority" {
		rest = rest[2:]
	}
	if len(rest) >= 2 {
		f.addMember(rest[0], "10.125.200.240/24", rest[1])
	}
	return nil
}

// createNetworkVerb answers `docker network create --subnet S --ip-range R
// … NET`.
func (f *fakeDocker) createNetworkVerb(_ execx.Cmd, rest []string) error {
	var subnet, ipRange string
	name := rest[len(rest)-1]
	for i := range rest {
		switch rest[i] {
		case "--subnet":
			subnet = rest[i+1]
		case "--ip-range":
			ipRange = rest[i+1]
		}
	}
	f.createNetwork(name, subnet, ipRange)
	return nil
}

// removeNetwork answers `docker network rm [-f] NET`. Real docker REFUSES a
// network with active endpoints; -f only suppresses the not-found error
// (verified live 2026-08-18).
func (f *fakeDocker) removeNetwork(c execx.Cmd, rest []string) error {
	if len(rest) > 0 && rest[0] == "-f" {
		rest = rest[1:]
	}
	if len(rest) == 0 {
		return nil
	}
	if len(f.members(rest[0])) > 0 {
		writeErr(c, fmt.Sprintf("Error response from daemon: error while removing network: network %s has active endpoints\n", rest[0]))
		return fmt.Errorf("exit 1")
	}
	os.Remove(f.networkPath(rest[0]))
	os.Remove(f.networkPath(rest[0]) + ".meta")
	return nil
}

// lifecycleDriver wires a test driver whose runner routes docker to the
// file-backed fake and reads the lifecycle network config.
func lifecycleDriver(t *testing.T) (*Driver, *fakeRunner, *fakeDocker, *bytes.Buffer, *config.Paths, string) {
	t.Helper()
	d, runner, errBuf, p := testDriver(t)
	fd := newFakeDocker(t)
	runner.handler = fd.handle
	cy := writeLifecycleFixture(t, p)
	if err := readNetworkConfig(cy, errBuf); err != nil {
		t.Fatalf("readNetworkConfig: %v\nstderr: %s", err, errBuf.String())
	}
	return d, runner, fd, errBuf, p, cy
}
