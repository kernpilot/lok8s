package addons

// autoscaler_image_test.go: the cluster-autoscaler image of the autoscaler
// addon has the Kubernetes minor of the kubeVersion that the addon renders
// for. Upstream recommends the latest cluster-autoscaler release of the
// minor that the cluster runs, and the image default of the chart follows
// the newest minor (chart 9.60.1 ships v1.37.0). So values.yaml pins the
// tag, and a bump of kubeVersion must move the tag with it. The test is
// offline: it does not ask the registry if the tag is the latest patch of
// its minor.

import (
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/testutil"
	"gopkg.in/yaml.v3"
)

const autoscalerAddon = "internal/assets/lok8s/addons/autoscaler"

// autoscalerKubeVersionRE is a kubeVersion (an optional v, then
// major.minor.patch), and autoscalerTagRE is a release tag of the image
// (always with the v). Group 1 of each is major.minor.
var (
	autoscalerKubeVersionRE = regexp.MustCompile(`^v?([0-9]+\.[0-9]+)\.[0-9]+$`)
	autoscalerTagRE         = regexp.MustCompile(`^v([0-9]+\.[0-9]+)\.[0-9]+$`)
)

// readYAMLFile decodes the YAML file at path into out.
func readYAMLFile(path string, out any) error {
	raw, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	if err := yaml.Unmarshal(raw, out); err != nil {
		return fmt.Errorf("%s: %w", filepath.Base(path), err)
	}
	return nil
}

// autoscalerImageProblems checks the autoscaler addon in dir: chart.yaml
// reads values.yaml only, values.yaml sets image.tag to a release of the
// minor of kubeVersion, and each other values*.yaml that sets image.tag
// sets one of the same minor. It returns one line for each problem. An error
// is a file that cannot be read or parsed.
func autoscalerImageProblems(dir string) ([]string, error) {
	var renderer struct {
		KubeVersion string         `yaml:"kubeVersion"`
		ValueFiles  []string       `yaml:"valueFiles"`
		Values      map[string]any `yaml:"values"`
	}
	if err := readYAMLFile(filepath.Join(dir, "chart.yaml"), &renderer); err != nil {
		return nil, err
	}
	kube := autoscalerKubeVersionRE.FindStringSubmatch(renderer.KubeVersion)
	if kube == nil {
		return []string{fmt.Sprintf("chart.yaml: kubeVersion %q, want <major>.<minor>.<patch>", renderer.KubeVersion)}, nil
	}
	var problems []string
	if !slices.Equal(renderer.ValueFiles, []string{"values.yaml"}) || renderer.Values != nil {
		problems = append(problems, fmt.Sprintf("chart.yaml: valueFiles %q, values %v, want values.yaml only (it holds the image pin)", renderer.ValueFiles, renderer.Values))
	}

	files, err := filepath.Glob(filepath.Join(dir, "values*.yaml"))
	if err != nil {
		return nil, err
	}
	if !slices.Contains(files, filepath.Join(dir, "values.yaml")) {
		problems = append(problems, "no values.yaml in the addon: nothing pins the image")
	}
	for _, f := range files {
		name := filepath.Base(f)
		var values struct {
			Image struct {
				Tag string `yaml:"tag"`
			} `yaml:"image"`
		}
		if err := readYAMLFile(f, &values); err != nil {
			return nil, err
		}
		if values.Image.Tag == "" {
			if name == "values.yaml" {
				problems = append(problems, fmt.Sprintf("values.yaml sets no image.tag: the chart default follows the newest cluster-autoscaler minor, not kubeVersion %s", renderer.KubeVersion))
			}
			continue
		}
		tag := autoscalerTagRE.FindStringSubmatch(values.Image.Tag)
		switch {
		case tag == nil:
			problems = append(problems, fmt.Sprintf("%s: image.tag %q, want v<major>.<minor>.<patch>", name, values.Image.Tag))
		case tag[1] != kube[1]:
			problems = append(problems, fmt.Sprintf("%s: image.tag %s is of the minor %s, but chart.yaml has kubeVersion %s: set the latest cluster-autoscaler release of %s", name, values.Image.Tag, tag[1], renderer.KubeVersion, kube[1]))
		}
	}
	return problems, nil
}

// TestAutoscalerImageFollowsKubeVersion runs the check on the addon.
func TestAutoscalerImageFollowsKubeVersion(t *testing.T) {
	problems, err := autoscalerImageProblems(filepath.Join(testutil.RepoRoot(t), autoscalerAddon))
	if err != nil {
		t.Fatal(err)
	}
	for _, p := range problems {
		t.Error(p)
	}
}

// TestAutoscalerImageCheckFixtures: the check passes a good addon and finds
// each break, with the text of its problem.
func TestAutoscalerImageCheckFixtures(t *testing.T) {
	const chart = "kubeVersion: \"1.35.5\"\nchart: cluster-autoscaler\nversion: 9.60.1\nvalueFiles:\n  - values.yaml\n"
	const good = "image:\n  tag: v1.35.3\n"
	cases := []struct {
		name  string
		files map[string]string
		want  []string // a part of each problem, in order; none for a pass
	}{
		{"pinned", map[string]string{"chart.yaml": chart, "values.yaml": good}, nil},
		{"pinned, an overlay of the same minor", map[string]string{"chart.yaml": chart, "values.yaml": good, "values.kubeone.yaml": "image:\n  tag: v1.35.0\n"}, nil},
		{"an overlay without an image", map[string]string{"chart.yaml": chart, "values.yaml": good, "values.kubeone.yaml": "extraArgs: {}\n"}, nil},
		{"the chart default minor", map[string]string{"chart.yaml": chart, "values.yaml": "image:\n  tag: v1.37.0\n"}, []string{"values.yaml: image.tag v1.37.0 is of the minor 1.37"}},
		{"no tag", map[string]string{"chart.yaml": chart, "values.yaml": "cloudProvider: clusterapi\n"}, []string{"values.yaml sets no image.tag"}},
		{"a tag without the v", map[string]string{"chart.yaml": chart, "values.yaml": "image:\n  tag: 1.35.3\n"}, []string{`image.tag "1.35.3", want v<major>`}},
		{"a kubeVersion bump without the tag", map[string]string{"chart.yaml": strings.Replace(chart, "1.35.5", "1.36.1", 1), "values.yaml": good}, []string{"is of the minor 1.35, but chart.yaml has kubeVersion 1.36.1"}},
		{"an overlay of another minor", map[string]string{"chart.yaml": chart, "values.yaml": good, "values.kubeone.yaml": "image:\n  tag: v1.36.0\n"}, []string{"values.kubeone.yaml: image.tag v1.36.0"}},
		{"inline values in chart.yaml", map[string]string{"chart.yaml": chart + "values:\n  image:\n    tag: v1.37.0\n", "values.yaml": good}, []string{"want values.yaml only"}},
		{"no values.yaml", map[string]string{"chart.yaml": chart}, []string{"no values.yaml in the addon"}},
		{"no kubeVersion", map[string]string{"chart.yaml": strings.Replace(chart, "kubeVersion: \"1.35.5\"\n", "", 1), "values.yaml": good}, []string{`kubeVersion "", want`}},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			dir := t.TempDir()
			for name, content := range c.files {
				testutil.WriteFile(t, filepath.Join(dir, name), content)
			}
			got, err := autoscalerImageProblems(dir)
			if err != nil {
				t.Fatal(err)
			}
			if len(got) != len(c.want) {
				t.Fatalf("problems %q, want %d of them: %q", got, len(c.want), c.want)
			}
			for i, w := range c.want {
				if !strings.Contains(got[i], w) {
					t.Errorf("problem %d is %q, want a part %q", i, got[i], w)
				}
			}
		})
	}
}
