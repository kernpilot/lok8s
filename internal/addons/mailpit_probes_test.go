package addons

// mailpit_probes_test.go: the probes of the mailpit addon run in the pod
// (exec), not over the pod network. A network policy that denies the node
// on every port of the pod then keeps the pod Ready, because the kubelet
// sends no probe request over the network. TestMailpitProbes renders the
// addon as the bootstrap does (the chart is local, so the render is
// offline) and checks each probe of each container of each pod template.
// TestMailpitProbeProblemsFlagsEachChange holds the check against each
// change that it must find.

import (
	"context"
	"fmt"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/testutil"
)

// mailpitDeployment is the key of the Deployment of the addon in a render.
var mailpitDeployment = objKey("Deployment", "mailpit", "mailpit")

// mailpitProbeTimeout is the timeoutSeconds of each probe of the mailpit
// container. It is above the 3 s timeout of wget (-T 3), so the kubelet
// does not stop the command before wget gives its answer.
const mailpitProbeTimeout = 5

// mailpitProbes is the command of each probe of the mailpit container: the
// wget of the image, against the loopback address of the pod. A probe kind
// that is not here must not be set.
var mailpitProbes = map[string][]any{
	"readinessProbe": {"wget", "-q", "-T", "3", "-O", "/dev/null", "http://127.0.0.1:8025/readyz"},
	"livenessProbe":  {"wget", "-q", "-T", "3", "-O", "/dev/null", "http://127.0.0.1:8025/livez"},
}

// probeKinds are the probe fields of a container.
var probeKinds = []string{"readinessProbe", "livenessProbe", "startupProbe"}

// networkHandlers are the probe handlers that send the probe over the pod
// network.
var networkHandlers = []string{"httpGet", "tcpSocket", "grpc"}

// podSpecOf returns the pod spec of a workload object: spec of a Pod,
// spec.jobTemplate.spec.template.spec of a CronJob, and
// spec.template.spec of each other kind (Deployment, StatefulSet,
// DaemonSet, ReplicaSet, Job). It is nil for an object with no pod spec.
func podSpecOf(o object) map[string]any {
	switch o.Kind {
	case "Pod":
		return nestedMap(o.Doc, "spec")
	case "CronJob":
		return nestedMap(o.Doc, "spec", "jobTemplate", "spec", "template", "spec")
	default:
		return nestedMap(o.Doc, "spec", "template", "spec")
	}
}

// mailpitProbeProblems lists each container of a pod template in the
// render with a probe that goes over the pod network, and each way the
// probes of the mailpit container differ from mailpitProbes and
// mailpitProbeTimeout.
func mailpitProbeProblems(objs map[string]object) []string {
	var problems []string
	for _, k := range sortedKeys(objs) {
		spec := podSpecOf(objs[k])
		for _, field := range []string{"initContainers", "containers"} {
			list, _ := spec[field].([]any)
			for _, item := range list {
				c, _ := item.(map[string]any)
				for _, kind := range probeKinds {
					probe := nestedMap(c, kind)
					for _, h := range networkHandlers {
						if _, ok := probe[h]; ok {
							problems = append(problems, fmt.Sprintf("%s: %s %v: %s.%s sends the probe over the pod network", k, field, c["name"], kind, h))
						}
					}
				}
			}
		}
	}

	dep, ok := objs[mailpitDeployment]
	if !ok {
		return append(problems, "the render has no "+mailpitDeployment)
	}
	containers, _ := nestedMap(dep.Doc, "spec", "template", "spec")["containers"].([]any)
	if len(containers) != 1 {
		return append(problems, fmt.Sprintf("%s has %d containers, want 1 (mailpit)", mailpitDeployment, len(containers)))
	}
	c, _ := containers[0].(map[string]any)
	if c["name"] != "mailpit" {
		problems = append(problems, fmt.Sprintf("%s: the container is %v, want mailpit", mailpitDeployment, c["name"]))
	}
	for _, kind := range probeKinds {
		raw, set := c[kind]
		want, pinned := mailpitProbes[kind]
		if !pinned {
			if set {
				problems = append(problems, fmt.Sprintf("%s: the container has a %s, which mailpitProbes does not pin", mailpitDeployment, kind))
			}
			continue
		}
		probe, _ := raw.(map[string]any)
		if probe == nil {
			problems = append(problems, fmt.Sprintf("%s: the container has no %s", mailpitDeployment, kind))
			continue
		}
		if got, _ := nestedMap(probe, "exec")["command"].([]any); !reflect.DeepEqual(got, want) {
			problems = append(problems, fmt.Sprintf("%s: the %s runs %v, want %v", mailpitDeployment, kind, got, want))
		}
		if got := probe["timeoutSeconds"]; got != mailpitProbeTimeout {
			problems = append(problems, fmt.Sprintf("%s: the %s has timeoutSeconds %v, want %d (the default of 1 s is below the 3 s of wget)", mailpitDeployment, kind, got, mailpitProbeTimeout))
		}
	}
	return problems
}

func TestMailpitProbes(t *testing.T) {
	t.Parallel()
	root := testutil.RepoRoot(t)
	requireKhelmRender(t, root, "the mailpit probe render gate")
	var stderr strings.Builder
	out, err := Render(context.Background(), projectPaths(root), nil, &stderr, filepath.Join(root, mailpitAddon), "", "", "", nil)
	if err != nil {
		t.Fatalf("render of %s failed: %v\n%s", mailpitAddon, err, stderr.String())
	}
	for _, p := range mailpitProbeProblems(decodeObjects(t, []byte(out))) {
		t.Error(p)
	}
}

// mailpitObjects is a render with the mailpit Deployment only, its
// container with the probes of mailpitProbes and mailpitProbeTimeout.
func mailpitObjects() map[string]object {
	c := map[string]any{"name": "mailpit"}
	for kind, command := range mailpitProbes {
		c[kind] = map[string]any{
			"exec":           map[string]any{"command": slices.Clone(command)},
			"timeoutSeconds": mailpitProbeTimeout,
		}
	}
	return map[string]object{mailpitDeployment: {
		Kind: "Deployment", Name: "mailpit", Namespace: "mailpit",
		Doc: map[string]any{"spec": map[string]any{"template": map[string]any{"spec": map[string]any{"containers": []any{c}}}}},
	}}
}

// mailpitPodSpec and mailpitContainer return the pod spec and the first
// container of the mailpit Deployment of objs, to change in place.
func mailpitPodSpec(objs map[string]object) map[string]any {
	return nestedMap(objs[mailpitDeployment].Doc, "spec", "template", "spec")
}

func mailpitContainer(objs map[string]object) map[string]any {
	c, _ := mailpitPodSpec(objs)["containers"].([]any)[0].(map[string]any)
	return c
}

func TestMailpitProbeProblemsFlagsEachChange(t *testing.T) {
	t.Parallel()
	if p := mailpitProbeProblems(mailpitObjects()); len(p) != 0 {
		t.Fatalf("the probes of mailpitProbes have problems: %v", p)
	}
	httpGet := func(path string) map[string]any {
		return map[string]any{"httpGet": map[string]any{"path": path, "port": 8025}, "timeoutSeconds": mailpitProbeTimeout}
	}
	for _, tc := range []struct {
		name   string
		change func(objs map[string]object)
		want   string
	}{
		{"the readiness probe is an httpGet", func(objs map[string]object) {
			mailpitContainer(objs)["readinessProbe"] = httpGet("/readyz")
		}, "containers mailpit: readinessProbe.httpGet sends the probe over the pod network"},
		{"the liveness probe also has a tcpSocket", func(objs map[string]object) {
			mailpitContainer(objs)["livenessProbe"].(map[string]any)["tcpSocket"] = map[string]any{"port": 8025}
		}, "containers mailpit: livenessProbe.tcpSocket sends the probe over the pod network"},
		{"a startup probe with grpc", func(objs map[string]object) {
			mailpitContainer(objs)["startupProbe"] = map[string]any{"grpc": map[string]any{"port": 8025}}
		}, "containers mailpit: startupProbe.grpc sends the probe over the pod network"},
		{"a startup probe with exec", func(objs map[string]object) {
			mailpitContainer(objs)["startupProbe"] = map[string]any{"exec": map[string]any{"command": []any{"true"}}}
		}, "the container has a startupProbe, which mailpitProbes does not pin"},
		{"the liveness probe asks /readyz", func(objs map[string]object) {
			mailpitContainer(objs)["livenessProbe"].(map[string]any)["exec"] = map[string]any{"command": slices.Clone(mailpitProbes["readinessProbe"])}
		}, "the livenessProbe runs"},
		{"the readiness probe has no timeoutSeconds", func(objs map[string]object) {
			delete(mailpitContainer(objs)["readinessProbe"].(map[string]any), "timeoutSeconds")
		}, "the readinessProbe has timeoutSeconds <nil>, want 5"},
		{"the liveness probe is gone", func(objs map[string]object) {
			delete(mailpitContainer(objs), "livenessProbe")
		}, "the container has no livenessProbe"},
		{"the container has another name", func(objs map[string]object) {
			mailpitContainer(objs)["name"] = "mail"
		}, "the container is mail, want mailpit"},
		{"a second container", func(objs map[string]object) {
			spec := mailpitPodSpec(objs)
			spec["containers"] = append(spec["containers"].([]any), map[string]any{"name": "sidecar"})
		}, "has 2 containers, want 1 (mailpit)"},
		{"an init container with an httpGet probe", func(objs map[string]object) {
			mailpitPodSpec(objs)["initContainers"] = []any{map[string]any{"name": "init", "readinessProbe": httpGet("/")}}
		}, "initContainers init: readinessProbe.httpGet sends the probe over the pod network"},
		{"another workload with a tcpSocket probe", func(objs map[string]object) {
			objs[objKey("StatefulSet", "mailpit", "other")] = object{Kind: "StatefulSet", Name: "other", Namespace: "mailpit", Doc: map[string]any{
				"spec": map[string]any{"template": map[string]any{"spec": map[string]any{"containers": []any{
					map[string]any{"name": "other", "livenessProbe": map[string]any{"tcpSocket": map[string]any{"port": 1025}}},
				}}}},
			}}
		}, "StatefulSet/mailpit/other: containers other: livenessProbe.tcpSocket sends the probe over the pod network"},
		{"a CronJob with an httpGet probe", func(objs map[string]object) {
			objs[objKey("CronJob", "mailpit", "job")] = object{Kind: "CronJob", Name: "job", Namespace: "mailpit", Doc: map[string]any{
				"spec": map[string]any{"jobTemplate": map[string]any{"spec": map[string]any{"template": map[string]any{"spec": map[string]any{
					"containers": []any{map[string]any{"name": "job", "readinessProbe": httpGet("/")}},
				}}}}},
			}}
		}, "CronJob/mailpit/job: containers job: readinessProbe.httpGet sends the probe over the pod network"},
		{"a Pod with a tcpSocket probe", func(objs map[string]object) {
			objs[objKey("Pod", "mailpit", "pod")] = object{Kind: "Pod", Name: "pod", Namespace: "mailpit", Doc: map[string]any{
				"spec": map[string]any{"containers": []any{
					map[string]any{"name": "pod", "livenessProbe": map[string]any{"tcpSocket": map[string]any{"port": 1025}}},
				}},
			}}
		}, "Pod/mailpit/pod: containers pod: livenessProbe.tcpSocket sends the probe over the pod network"},
		{"no mailpit Deployment", func(objs map[string]object) {
			delete(objs, mailpitDeployment)
		}, "the render has no Deployment/mailpit/mailpit"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			objs := mailpitObjects()
			tc.change(objs)
			if got := strings.Join(mailpitProbeProblems(objs), "\n"); !strings.Contains(got, tc.want) {
				t.Errorf("the problems do not name %q:\n%s", tc.want, got)
			}
		})
	}
}
