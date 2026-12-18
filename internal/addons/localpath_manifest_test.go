package addons

// localpath_manifest_test.go: the local-path-provisioner addon vendors the
// upstream manifest byte for byte, and the comment of its kustomization.yaml
// names the release, the URL and the sha256 of that file. The test is
// offline: it hashes the vendored file and compares the sum with the
// comment. So it cannot see a comment whose sum is not the sum of the
// upstream file: on a bump, download the file of the tag from the URL and
// write the sum of that download, never the sum of the local file. The test
// also holds the kustomization to the keys and the one resource of today, so
// a new transformer or resource cannot change the render while the sum stays
// green. The .lok8s twin of the addon is byte-equal (the drift gate of
// internal/assets).

import (
	"crypto/sha256"
	"encoding/hex"
	"maps"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"testing"

	"github.com/kernpilot/lok8s/internal/testutil"
	"gopkg.in/yaml.v3"
)

const localPathAddon = "internal/assets/lok8s/addons/local-path-provisioner"

var (
	// localPathSum: the sha256 line of the comment.
	localPathSum = regexp.MustCompile(`(?m)^#[ \t]+sha256 ([0-9a-f]{64})[ \t]*$`)

	// localPathRelease: the line that names the upstream release.
	localPathRelease = regexp.MustCompile(`(?m)^# Vendored manifest is upstream (v\d+\.\d+\.\d+), byte-for-byte:[ \t]*$`)

	// localPathURL: the URL of the vendored file at that release.
	localPathURL = regexp.MustCompile(`(?m)^#[ \t]+https://raw\.githubusercontent\.com/rancher/local-path-provisioner/(v\d+\.\d+\.\d+)/deploy/local-path-storage\.yaml[ \t]*$`)

	// localPathImage: the provisioner image of the vendored file.
	localPathImage = regexp.MustCompile(`(?m)^[ \t]+image: docker\.io/rancher/local-path-provisioner:(v\d+\.\d+\.\d+)[ \t]*$`)
)

// TestLocalPathManifestSum: the sha256 in the comment of kustomization.yaml
// is the sha256 of the vendored local-path-storage.yaml, and the release
// that the comment names (in its text and in its URL) is the tag of the
// provisioner image in that file. The kustomization has the keys apiVersion,
// kind, labels and resources only, its one resource is that file, and each
// labels entry has includeSelectors: false.
func TestLocalPathManifestSum(t *testing.T) {
	dir := filepath.Join(testutil.RepoRoot(t), localPathAddon)
	kustomization, err := os.ReadFile(filepath.Join(dir, "kustomization.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	manifest, err := os.ReadFile(filepath.Join(dir, "local-path-storage.yaml"))
	if err != nil {
		t.Fatal(err)
	}

	// one returns the group of the one line of raw that re matches.
	one := func(re *regexp.Regexp, raw []byte, file string) string {
		t.Helper()
		m := re.FindAllSubmatch(raw, -1)
		if len(m) != 1 {
			t.Fatalf("%s: %d lines match %s, want 1", file, len(m), re)
		}
		return string(m[0][1])
	}

	want := one(localPathSum, kustomization, "kustomization.yaml")
	sum := sha256.Sum256(manifest)
	if got := hex.EncodeToString(sum[:]); got != want {
		t.Errorf("local-path-storage.yaml has the sha256 %s, and the comment of kustomization.yaml says %s: the vendored file or the comment changed alone. Download the manifest again from the URL of the comment and write the sum of that download; do not hash the local file", got, want)
	}

	release := one(localPathRelease, kustomization, "kustomization.yaml")
	inURL := one(localPathURL, kustomization, "kustomization.yaml")
	image := one(localPathImage, manifest, "local-path-storage.yaml")
	if inURL != release || image != release {
		t.Errorf("the release of the addon: %s in the comment, %s in the URL, %s in the image of local-path-storage.yaml, want one release", release, inURL, image)
	}

	// The render reads the vendored file through resources only, and the
	// labels transformer adds metadata labels only. Another key (images,
	// patches, replacements, ...), another resource or a label on the
	// selectors changes the render, and the sum above would not see it.
	var spec map[string]any
	if err := yaml.Unmarshal(kustomization, &spec); err != nil {
		t.Fatalf("kustomization.yaml: %v", err)
	}
	keys := slices.Sorted(maps.Keys(spec))
	if want := []string{"apiVersion", "kind", "labels", "resources"}; !slices.Equal(keys, want) {
		t.Errorf("kustomization.yaml has the keys %v, want %v: a new key can change the render of the vendored manifest", keys, want)
	}
	if resources, _ := spec["resources"].([]any); len(resources) != 1 || resources[0] != "local-path-storage.yaml" {
		t.Errorf("kustomization.yaml: resources %v, want [local-path-storage.yaml]", spec["resources"])
	}
	labels, _ := spec["labels"].([]any)
	for i, l := range labels {
		entry, _ := l.(map[string]any)
		if entry["includeSelectors"] != false {
			t.Errorf("kustomization.yaml: labels[%d] has includeSelectors %v, want false: a label on the selectors changes the immutable selector of the Deployment", i, entry["includeSelectors"])
		}
	}
}
