package addons

// suc_rbac_test.go — the gate for the system-upgrade-controller addon: the
// RBAC that replaces the chart's ClusterRoleBinding to cluster-admin, and
// the digest pins of the two images.
//
// The RBAC check is static. sucCalls is an inventory of the Kubernetes API
// requests of the controller (system-upgrade-controller v0.21.1 and the
// libraries it calls) and of the cordon and drain containers of a Plan's
// Job (kubectl pkg/drain). It is written by hand from that source, each
// entry with its file:line. It is not a runtime proof: a request that the
// inventory misses is missed here too. A bump of the controller starts
// with a new read of the source.
//
// The inventory leaves out API discovery (wrangler apply.go:174,
// ServerResourcesForGroupVersion). The addon grants no rule for it: the
// default ClusterRoleBinding system:discovery gives it to every
// authenticated user. A cluster that removes that binding breaks the
// controller.
//
// The test evaluates the roles in rbac.yaml against the inventory in both
// directions: every request must be allowed, and every rule (each group,
// resource, verb and resource name) must serve a request at the scope that
// the rule's binding grants. A ClusterRole rule must serve a request on a
// cluster-scoped resource or across namespaces; a request in one known
// namespace goes through a Role there. A rule that grants more fails, and
// so does a request that loses its grant.
//
// TestSystemUpgradeControllerRBAC is offline: it reads the ServiceAccount,
// the namespace, the Lease name and the chart's binding from a committed
// fixture of the chart render, and renders the addon's patch over that
// fixture through internal/render. It also asserts that every namespaced
// object of that render is in cattle-system, except the events Role and
// RoleBinding in default: the addon has no `namespace:` transformer, and a
// fixture refresh takes whatever the chart renders, so the fixture alone
// proves nothing. TestSystemUpgradeControllerFixtureMatchesChart renders the
// chart itself (khelm) and reads the upstream manifests (both online) and
// diffs the fixtures against them; it runs on CI and with
// LOK8S_ONLINE_TESTS=1.

import (
	"archive/tar"
	"compress/gzip"
	"context"
	"errors"
	"io"
	"maps"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"regexp"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/kernpilot/lok8s/internal/config"
	"github.com/kernpilot/lok8s/internal/render"
	"github.com/kernpilot/lok8s/internal/testutil"
	"gopkg.in/yaml.v3"
)

const (
	sucAddon         = "internal/assets/lok8s/addons/system-upgrade-controller"
	sucAdminAddon    = "internal/assets/lok8s/addons/system-upgrade-controller-cluster-admin"
	sucFixture       = "testdata/system-upgrade-controller/chart-render.yaml"
	sucUpstreamNames = "testdata/system-upgrade-controller/upstream-rbac-names.yaml"

	// The names rbac.yaml defines; each binding has the name of its role.
	sucRole        = "lok8s-system-upgrade-controller"
	sucEventsRole  = "lok8s-system-upgrade-controller-events"
	sucDrainerRole = "lok8s-system-upgrade-controller-drainer"
	// sucNamespace is the controller's namespace: the chart hardcodes it in
	// every template, and namespace.yaml creates it.
	sucNamespace = "cattle-system"
	// sucEventsNS is where the recorder writes the events on a Node.
	sucEventsNS = "default"
	// sucChartBinding is the chart's ClusterRoleBinding to cluster-admin.
	sucChartBinding = "system-upgrade-controller"
	// sucNameLabel is the pod label the chart turns into
	// SYSTEM_UPGRADE_CONTROLLER_NAME, the name of the Lease.
	sucNameLabel = "upgrade.cattle.io/controller"
)

// The callers in sucCalls: the controller, and the Plan features whose Job
// containers call the API as the Plan's ServiceAccount.
const (
	sucByController   = "controller"
	sucByCordon       = "spec.cordon"
	sucByDrain        = "spec.drain"
	sucByDrainDS      = "spec.drain.ignoreDaemonSets"
	sucByDrainNoEvict = "spec.drain.disableEviction"
)

// sucCalls: SUC = rancher/system-upgrade-controller v0.21.1 (c7c1846),
// wrangler = rancher/wrangler v3.8.0-rc.3, client-go = k8s.io/client-go
// v0.37.2, kubectl = k8s.io/kubectl v0.36.2. The kubectl image bundles
// kubectl 1.35 to 1.37 (since rancher/kuberlr-kubectl v9.0.6). The drain and
// cordon code of k8s.io/kubectl v0.35.12 and v0.37.4 (pkg/drain,
// pkg/cmd/drain) makes the same API requests as v0.36.2. v0.35.12 differs
// in a message, a color helper and the context of the DaemonSet get only;
// v0.37.4 in its output and its server dry run only. SUC v0.21.1 makes the
// same API requests as v0.20.1:
// each entry below was checked against the new tags. A cache (informer)
// makes a list and a watch request. Against an apiserver that serves watch-list
// (1.35 does) it makes one watch with sendInitialEvents and falls back to
// list and watch when that fails, so the rules keep both verbs. A read from
// the cache makes no request.
var sucCalls = []rbacCall{
	// The Plan CRD, on every start (SUC pkg/upgrade/controller.go:147,194).
	{sucByController, "apiextensions.k8s.io", "customresourcedefinitions", "list", rbacAtCluster, rbacAnyName, "wrangler pkg/crd/crd.go:64"},
	{sucByController, "apiextensions.k8s.io", "customresourcedefinitions", "create", rbacAtCluster, rbacAnyName, "wrangler pkg/crd/crd.go:83"},
	{sucByController, "apiextensions.k8s.io", "customresourcedefinitions", "get", rbacAtCluster, "plans.upgrade.cattle.io", "wrangler pkg/crd/crd.go:91,114"},
	{sucByController, "apiextensions.k8s.io", "customresourcedefinitions", "update", rbacAtCluster, "plans.upgrade.cattle.io", "wrangler pkg/crd/crd.go:101"},
	// The cluster ID.
	{sucByController, "", "namespaces", "get", rbacAtCluster, "kube-system", "SUC pkg/upgrade/controller.go:141"},
	// The node cache, and the Plan label written after a completed Job.
	{sucByController, "", "nodes", "list", rbacAtCluster, rbacAnyName, "SUC pkg/upgrade/handle_core.go:16"},
	{sucByController, "", "nodes", "watch", rbacAtCluster, rbacAnyName, "SUC pkg/upgrade/handle_core.go:16"},
	{sucByController, "", "nodes", "update", rbacAtCluster, rbacAnyName, "SUC pkg/upgrade/handle_batch.go:143"},
	// The Plan's Jobs. wrangler apply lists them in all namespaces: an
	// owner and no lister namespace (SUC handle_upgrade.go:118).
	{sucByController, "batch", "jobs", "list", rbacAtCluster, rbacAnyName, "wrangler pkg/apply/desiredset_process.go:362,461"},
	{sucByController, "batch", "jobs", "list", rbacAtCtrlNS, rbacAnyName, "SUC pkg/upgrade/handle_batch.go:34 (cache, controller.go:103)"},
	{sucByController, "batch", "jobs", "watch", rbacAtCtrlNS, rbacAnyName, "SUC pkg/upgrade/handle_batch.go:34 (cache, controller.go:103)"},
	{sucByController, "batch", "jobs", "create", rbacAtCtrlNS, rbacAnyName, "wrangler pkg/apply/desiredset_crud.go:43"},
	{sucByController, "batch", "jobs", "get", rbacAtCtrlNS, rbacAnyName, "wrangler pkg/apply/desiredset_crud.go:50"},
	{sucByController, "batch", "jobs", "patch", rbacAtCtrlNS, rbacAnyName, "wrangler pkg/apply/desiredset_process.go:189"},
	{sucByController, "batch", "jobs", "delete", rbacAtCtrlNS, rbacAnyName, "SUC pkg/upgrade/handle_batch.go:183; wrangler pkg/apply/desiredset_crud.go:68"},
	// The Plans and their status.
	{sucByController, "upgrade.cattle.io", "plans", "list", rbacAtCtrlNS, rbacAnyName, "SUC pkg/upgrade/controller.go:110 (cache)"},
	{sucByController, "upgrade.cattle.io", "plans", "watch", rbacAtCtrlNS, rbacAnyName, "SUC pkg/upgrade/controller.go:110 (cache)"},
	{sucByController, "upgrade.cattle.io", "plans", "get", rbacAtCtrlNS, rbacAnyName, "SUC pkg/upgrade/handle_batch.go:58"},
	{sucByController, "upgrade.cattle.io", "plans/status", "update", rbacAtCtrlNS, rbacAnyName, "SUC pkg/upgrade/handle_batch.go:102; generated controllers/upgrade.cattle.io/v1/plan.go:121"},
	// The Secret cache. Reads go to the cache only (SUC pkg/upgrade/plan/plan.go:65,259).
	{sucByController, "", "secrets", "list", rbacAtCtrlNS, rbacAnyName, "SUC pkg/upgrade/handle_core.go:42, handle_upgrade.go:32"},
	{sucByController, "", "secrets", "watch", rbacAtCtrlNS, rbacAnyName, "SUC pkg/upgrade/handle_core.go:42, handle_upgrade.go:32"},
	// Events: on Plans in the controller's namespace, on the node in default.
	{sucByController, "", "events", "create", rbacAtCtrlNS, rbacAnyName, "SUC controller.go:124; client-go tools/record/event.go:346"},
	{sucByController, "", "events", "patch", rbacAtCtrlNS, rbacAnyName, "SUC controller.go:124; client-go tools/record/event.go:340"},
	{sucByController, "", "events", "create", sucEventsNS, rbacAnyName, "SUC controller.go:171; client-go tools/record/event.go:346,497"},
	{sucByController, "", "events", "patch", sucEventsNS, rbacAnyName, "SUC controller.go:171; client-go tools/record/event.go:340,497"},
	// Leader election (SUC controller.go:176; wrangler pkg/leader/leader.go:47).
	{sucByController, "coordination.k8s.io", "leases", "create", rbacAtCtrlNS, rbacAnyName, "client-go tools/leaderelection/resourcelock/leaselock.go:68"},
	{sucByController, "coordination.k8s.io", "leases", "get", rbacAtCtrlNS, rbacLease, "client-go tools/leaderelection/resourcelock/leaselock.go:43"},
	{sucByController, "coordination.k8s.io", "leases", "update", rbacAtCtrlNS, rbacLease, "client-go tools/leaderelection/resourcelock/leaselock.go:89"},

	// kubectl cordon (SUC pkg/upgrade/job/job.go:423).
	{sucByCordon, "", "nodes", "get", rbacAtCluster, rbacAnyName, "kubectl pkg/cmd/drain/drain.go:292-305"},
	{sucByCordon, "", "nodes", "patch", rbacAtCluster, rbacAnyName, "kubectl pkg/drain/cordon.go:104"},
	// kubectl drain (SUC pkg/upgrade/job/job.go:367).
	{sucByDrain, "", "nodes", "get", rbacAtCluster, rbacAnyName, "kubectl pkg/cmd/drain/drain.go:292-305"},
	{sucByDrain, "", "nodes", "patch", rbacAtCluster, rbacAnyName, "kubectl pkg/drain/cordon.go:104"},
	{sucByDrain, "", "pods", "list", rbacAtCluster, rbacAnyName, "kubectl pkg/drain/drain.go:198"},
	{sucByDrain, "", "pods", "get", rbacAtAnyNS, rbacAnyName, "kubectl pkg/drain/drain.go:254"},
	{sucByDrain, "", "pods/eviction", "create", rbacAtAnyNS, rbacAnyName, "kubectl pkg/drain/drain.go:165"},
	// --ignore-daemonsets, on unless the Plan turns it off (job.go:368).
	{sucByDrainDS, "apps", "daemonsets", "get", rbacAtAnyNS, rbacAnyName, "kubectl pkg/drain/filters.go:195"},
	// --disable-eviction (job.go:391).
	{sucByDrainNoEvict, "", "pods", "delete", rbacAtAnyNS, rbacAnyName, "kubectl pkg/drain/drain.go:148,257"},
}

// checkSUCNamespaces asserts that every namespaced object of a render is in
// the controller's namespace, except the events Role and RoleBinding in
// default, and that a cluster-scoped object has no namespace. It also
// asserts that the render carries the namespaced kinds the addon ships, so
// the check cannot pass on a render without them.
func checkSUCNamespaces(t *testing.T, objs map[string]object) {
	t.Helper()
	seen := map[string]bool{}
	for _, k := range sortedKeys(objs) {
		o := objs[k]
		if slices.Contains(rbacClusterScoped, o.Kind) {
			if o.Namespace != "" {
				t.Errorf("%s is cluster-scoped but carries namespace %q", k, o.Namespace)
			}
			continue
		}
		seen[o.Kind] = true
		want := sucNamespace
		if (o.Kind == "Role" || o.Kind == "RoleBinding") && o.Name == sucEventsRole {
			want = sucEventsNS
		}
		if o.Namespace != want {
			t.Errorf("%s is in namespace %q, want %q (the addon has no namespace: transformer)", k, o.Namespace, want)
		}
	}
	for _, kind := range []string{"ServiceAccount", "ConfigMap", "Deployment", "Role", "RoleBinding"} {
		if !seen[kind] {
			t.Errorf("the render has no %s: the namespace check did not see it", kind)
		}
	}
}

// sucNames holds what the test reads from the fixture: the ServiceAccount
// (and the Lease) and the chart's binding to cluster-admin.
type sucNames struct {
	rbacSubject
	chartBinding object
}

// sucCallsBy returns the resolved calls of the given callers.
func sucCallsBy(n sucNames, by ...string) []rbacCall {
	var out []rbacCall
	for _, c := range sucCalls {
		if slices.Contains(by, c.by) {
			out = append(out, n.resolve(c))
		}
	}
	return out
}

// readSUCFixture decodes the fixture and reads the names the RBAC depends on.
func readSUCFixture(t *testing.T) (map[string]object, sucNames) {
	t.Helper()
	objs := readObjects(t, sucFixture)
	var n sucNames
	for _, o := range objs {
		if o.Kind == "ServiceAccount" {
			if n.serviceAccount != "" {
				t.Fatalf("%s: more than one ServiceAccount", sucFixture)
			}
			n.serviceAccount, n.namespace = o.Name, o.Namespace
		}
	}
	if n.namespace != sucNamespace {
		t.Fatalf("%s: the ServiceAccount %q is in namespace %q, want %q", sucFixture, n.serviceAccount, n.namespace, sucNamespace)
	}
	dep, ok := objs[objKey("Deployment", n.namespace, "system-upgrade-controller")]
	if !ok || n.serviceAccount == "" {
		t.Fatalf("%s: no Deployment %s/system-upgrade-controller or no ServiceAccount: %v", sucFixture, n.namespace, sortedKeys(objs))
	}
	podSpec := nestedMap(dep.Doc, "spec", "template", "spec")
	if sa, _ := podSpec["serviceAccountName"].(string); sa != n.serviceAccount || dep.Namespace != n.namespace {
		t.Fatalf("the Deployment runs as %s/%s, the fixture's ServiceAccount is %s/%s", dep.Namespace, sa, n.namespace, n.serviceAccount)
	}
	// The controller names its Lease after SYSTEM_UPGRADE_CONTROLLER_NAME
	// (SUC main.go:59-63, controller.go:176) in its own namespace
	// (SYSTEM_UPGRADE_CONTROLLER_NAMESPACE); the chart fills both from the pod.
	env := map[string]string{}
	containers, _ := podSpec["containers"].([]any)
	for _, c := range containers {
		cm, _ := c.(map[string]any)
		vars, _ := cm["env"].([]any)
		for _, e := range vars {
			em, _ := e.(map[string]any)
			name, _ := em["name"].(string)
			path, _ := nestedMap(em, "valueFrom", "fieldRef")["fieldPath"].(string)
			env[name] = path
		}
	}
	if got, want := env["SYSTEM_UPGRADE_CONTROLLER_NAME"], "metadata.labels['"+sucNameLabel+"']"; got != want {
		t.Fatalf("SYSTEM_UPGRADE_CONTROLLER_NAME comes from %q, want %q", got, want)
	}
	if got := env["SYSTEM_UPGRADE_CONTROLLER_NAMESPACE"]; got != "metadata.namespace" {
		t.Fatalf("SYSTEM_UPGRADE_CONTROLLER_NAMESPACE comes from %q, want metadata.namespace", got)
	}
	n.lease, _ = nestedMap(dep.Doc, "spec", "template", "metadata", "labels")[sucNameLabel].(string)
	if n.lease == "" {
		t.Fatalf("the Deployment's pod template has no %s label", sucNameLabel)
	}
	n.chartBinding, ok = objs[objKey("ClusterRoleBinding", "", sucChartBinding)]
	if !ok {
		t.Fatalf("%s: no ClusterRoleBinding/%s", sucFixture, sucChartBinding)
	}
	return objs, n
}

// checkSUCBindings asserts that exactly the four bindings of rbac.yaml
// bind the controller's ServiceAccount, each with that one subject and in
// its namespace (the key carries it), and that the chart's binding to
// cluster-admin is gone.
func checkSUCBindings(t *testing.T, objs map[string]object, n sucNames) {
	t.Helper()
	// binding -> roleRef
	want := map[string]string{
		objKey("ClusterRoleBinding", "", sucRole):         "ClusterRole/" + sucRole,
		objKey("RoleBinding", n.namespace, sucRole):       "Role/" + sucRole,
		objKey("RoleBinding", sucEventsNS, sucEventsRole): "Role/" + sucEventsRole,
		objKey("ClusterRoleBinding", "", sucDrainerRole):  "ClusterRole/" + sucDrainerRole,
	}
	got := map[string]string{}
	for _, k := range sortedKeys(objs) {
		o := objs[k]
		if o.Kind != "ClusterRoleBinding" && o.Kind != "RoleBinding" || !rbacBindsSA(o, n.rbacSubject) {
			continue
		}
		ref, _ := o.Doc["roleRef"].(map[string]any)
		kind, _ := ref["kind"].(string)
		name, _ := ref["name"].(string)
		got[k] = kind + "/" + name
		if subjects, _ := o.Doc["subjects"].([]any); len(subjects) != 1 {
			t.Errorf("%s has %d subjects, want only %s/%s", k, len(subjects), n.namespace, n.serviceAccount)
		}
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("bindings of %s/%s (binding: roleRef):\n got: %v\nwant: %v", n.namespace, n.serviceAccount, got, want)
	}
	if _, ok := objs[objKey("ClusterRoleBinding", "", sucChartBinding)]; ok {
		t.Errorf("ClusterRoleBinding/%s (the chart's binding to cluster-admin) is still in the render", sucChartBinding)
	}
}

// sucUpstreamName is one entry of upstream-rbac-names.yaml.
type sucUpstreamName struct {
	Kind   string `yaml:"kind"`
	Name   string `yaml:"name"`
	Source string `yaml:"source"`
}

func readSUCUpstreamNames(t *testing.T) []sucUpstreamName {
	t.Helper()
	raw, err := os.ReadFile(sucUpstreamNames)
	if err != nil {
		t.Fatal(err)
	}
	var f struct {
		Names []sucUpstreamName `yaml:"names"`
	}
	if err := yaml.Unmarshal(raw, &f); err != nil {
		t.Fatal(err)
	}
	if len(f.Names) == 0 {
		t.Fatalf("%s: no names", sucUpstreamNames)
	}
	return f.Names
}

// checkSUCNameCollisions asserts that no RBAC object of rbac.yaml uses a
// name that an upstream install uses for an RBAC object of any kind.
func checkSUCNameCollisions(t *testing.T, rbac map[string]object, upstream []sucUpstreamName) {
	t.Helper()
	for _, k := range sortedKeys(rbac) {
		o := rbac[k]
		for _, u := range upstream {
			if o.Name == u.Name {
				t.Errorf("%s uses the name of the upstream %s/%s (%s): pick a name no upstream install uses", k, u.Kind, u.Name, u.Source)
			}
		}
	}
}

// sucImage is one image pin in values.yaml.
type sucImage struct {
	Repository string `yaml:"repository"`
	Tag        string `yaml:"tag"`
}

// imageDigestTag is an image tag with a digest: the version, then the digest.
var imageDigestTag = regexp.MustCompile(`^(v[0-9]+\.[0-9]+\.[0-9]+)@sha256:[0-9a-f]{64}$`)

// readSUCImages reads the two image pins from values.yaml.
func readSUCImages(t *testing.T, root string) (ctrl, kubectl sucImage) {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join(root, sucAddon, "values.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	var values struct {
		Controller struct {
			Image sucImage `yaml:"image"`
		} `yaml:"systemUpgradeController"`
		Kubectl struct {
			Image sucImage `yaml:"image"`
		} `yaml:"kubectl"`
	}
	if err := yaml.Unmarshal(raw, &values); err != nil {
		t.Fatal(err)
	}
	return values.Controller.Image, values.Kubectl.Image
}

// checkSUCImages asserts that values.yaml pins both images by digest and
// that the chart render (objs) uses exactly those references.
func checkSUCImages(t *testing.T, root string, objs map[string]object, ns string) {
	t.Helper()
	ctrlImg, kubectlImg := readSUCImages(t, root)
	for _, img := range []sucImage{ctrlImg, kubectlImg} {
		if img.Repository == "" || !imageDigestTag.MatchString(img.Tag) {
			t.Errorf("values.yaml: image %q tag %q is not `<version>@sha256:<64 hex>`", img.Repository, img.Tag)
		}
	}
	ctrl := ctrlImg.Repository + ":" + ctrlImg.Tag
	kubectl := kubectlImg.Repository + ":" + kubectlImg.Tag

	dep := objs[objKey("Deployment", ns, "system-upgrade-controller")]
	var images []string
	for _, kind := range []string{"containers", "initContainers"} {
		seq, _ := nestedMap(dep.Doc, "spec", "template", "spec")[kind].([]any)
		for _, c := range seq {
			cm, _ := c.(map[string]any)
			img, _ := cm["image"].(string)
			images = append(images, img)
		}
	}
	if !reflect.DeepEqual(images, []string{ctrl}) {
		t.Errorf("Deployment images %v, want [%s]", images, ctrl)
	}
	data, _ := objs[objKey("ConfigMap", ns, "system-upgrade-controller-config")].Doc["data"].(map[string]any)
	for _, key := range []string{"SYSTEM_UPGRADE_JOB_KUBECTL_IMAGE", "SYSTEM_UPGRADE_JOB_KUBECTL_IMAGE_WINDOWS"} {
		if data[key] != kubectl {
			t.Errorf("ConfigMap %s = %v, want %s", key, data[key], kubectl)
		}
	}
}

// checkSUCPatch asserts the kustomization lists rbac.yaml and deletes the
// chart's binding with one anchored, targeted `$patch: delete`.
func checkSUCPatch(t *testing.T, addon string, entries []patchEntry) {
	t.Helper()
	if res := kustomizationResources(t, addon); !slices.Contains(res, "rbac.yaml") {
		t.Errorf("kustomization.yaml does not list rbac.yaml: %v", res)
	}
	if len(entries) != 1 {
		t.Fatalf("kustomization.yaml has %d patches, want the one delete of ClusterRoleBinding/%s", len(entries), sucChartBinding)
	}
	e := entries[0]
	var body struct {
		Kind     string `yaml:"kind"`
		Metadata struct {
			Name string `yaml:"name"`
		} `yaml:"metadata"`
	}
	if err := yaml.Unmarshal([]byte(e.Patch), &body); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(e.Patch, "$patch: delete") || body.Kind != "ClusterRoleBinding" || body.Metadata.Name != sucChartBinding ||
		e.Target.Kind != "ClusterRoleBinding" || e.Target.Name != "^"+sucChartBinding+"$" {
		t.Errorf("the patch is not an anchored, targeted delete of ClusterRoleBinding/%s: target %+v\n%s", sucChartBinding, e.Target, e.Patch)
	}
}

func TestSystemUpgradeControllerRBAC(t *testing.T) {
	t.Parallel()
	root := testutil.RepoRoot(t)
	addon := filepath.Join(root, sucAddon)
	fixture, n := readSUCFixture(t)
	if pin, fix := chartPinVersion(t, filepath.Join(root, sucAddon), "system-upgrade-controller"), fixtureChartVersion(t, sucFixture, "system-upgrade-controller"); pin != fix {
		t.Fatalf("chart.yaml pins system-upgrade-controller %s but %s was rendered from %s: refresh it (see its header)", pin, sucFixture, fix)
	}
	// The fixture proves the unpatched chart binds the controller to
	// cluster-admin; the delete patch must remove exactly that object.
	if ref, _ := n.chartBinding.Doc["roleRef"].(map[string]any); ref["name"] != "cluster-admin" || !rbacBindsSA(n.chartBinding, n.rbacSubject) {
		t.Fatalf("%s: ClusterRoleBinding/%s is not the chart's binding of %s/%s to cluster-admin", sucFixture, sucChartBinding, n.namespace, n.serviceAccount)
	}

	rbac := readObjects(t, filepath.Join(addon, "rbac.yaml"))
	// The namespaces of the chart objects and of rbac.yaml, before any
	// lookup below can stop the test on a moved object.
	both := maps.Clone(fixture)
	for k, o := range rbac {
		if _, dup := both[k]; dup {
			t.Errorf("rbac.yaml redefines %s of the chart", k)
		}
		both[k] = o
	}
	checkSUCNamespaces(t, both)
	clusterRole, ok1 := rbac[objKey("ClusterRole", "", sucRole)]
	role, ok2 := rbac[objKey("Role", n.namespace, sucRole)]
	eventsRole, ok3 := rbac[objKey("Role", sucEventsNS, sucEventsRole)]
	drainer, ok4 := rbac[objKey("ClusterRole", "", sucDrainerRole)]
	if !ok1 || !ok2 || !ok3 || !ok4 {
		t.Fatalf("rbac.yaml: want ClusterRole/%s, Role %s/%s, Role %s/%s and ClusterRole/%s, have %v",
			sucRole, n.namespace, sucRole, sucEventsNS, sucEventsRole, sucDrainerRole, sortedKeys(rbac))
	}
	for _, o := range []object{clusterRole, role, eventsRole, drainer} {
		rbacCheckNoWildcards(t, o)
	}
	checkSUCBindings(t, rbac, n)

	// The fixture of upstream names must know the chart's own binding, and
	// rbac.yaml must reuse none of them.
	upstream := readSUCUpstreamNames(t)
	if !slices.ContainsFunc(upstream, func(u sucUpstreamName) bool {
		return u.Kind == "ClusterRoleBinding" && u.Name == n.chartBinding.Name
	}) {
		t.Errorf("%s lacks the chart's ClusterRoleBinding/%s", sucUpstreamNames, n.chartBinding.Name)
	}
	checkSUCNameCollisions(t, rbac, upstream)

	// Every call is allowed. The controller's calls by its three roles
	// alone; each Plan feature's calls by the drainer role alone, so that a
	// Plan ServiceAccount bound to it can cordon and drain.
	ctrlGrants := []rbacGrant{{clusterRole, ""}, {role, n.namespace}, {eventsRole, sucEventsNS}}
	for _, c := range sucCallsBy(n, sucByController) {
		if !slices.ContainsFunc(ctrlGrants, func(g rbacGrant) bool { return g.allows(c) }) {
			t.Errorf("the controller's roles do not allow %s %q/%s name %q in %q (%s)", c.verb, c.group, c.resource, c.name, c.ns, c.source)
		}
	}
	features := []string{sucByCordon, sucByDrain, sucByDrainDS, sucByDrainNoEvict}
	for _, c := range sucCallsBy(n, features...) {
		if !(rbacGrant{drainer, ""}).allows(c) {
			t.Errorf("ClusterRole/%s does not allow %s %q/%s in %q, which %s needs (%s)", sucDrainerRole, c.verb, c.group, c.resource, c.ns, c.by, c.source)
		}
	}
	// No rule grants more than the calls need, at the scope it is granted.
	for _, g := range ctrlGrants {
		rbacCheckRulesNeeded(t, g, sucCallsBy(n, sucByController))
	}
	rbacCheckRulesNeeded(t, rbacGrant{drainer, ""}, sucCallsBy(n, features...))
	// No namespaced rule repeats what the token holds cluster-wide (the
	// drainer included: the same ServiceAccount holds it).
	clusterGrants := []rbacGrant{{clusterRole, ""}, {drainer, ""}}
	for _, g := range []rbacGrant{{role, n.namespace}, {eventsRole, sucEventsNS}} {
		rbacCheckNoDuplicates(t, g, clusterGrants)
	}

	// The image pins, and the chart render that uses them.
	checkSUCImages(t, root, fixture, n.namespace)

	// The opt-in addon restores exactly the chart's binding.
	admin := readObjects(t, filepath.Join(root, sucAdminAddon, "clusterrolebinding.yaml"))
	if got, ok := admin[objKey("ClusterRoleBinding", "", sucChartBinding)]; !ok || len(admin) != 1 || !reflect.DeepEqual(got.Doc, n.chartBinding.Doc) {
		t.Errorf("%s/clusterrolebinding.yaml\n got: %s\nwant (the chart's binding): %s", sucAdminAddon, canon(t, admin), canon(t, n.chartBinding.Doc))
	}
	if res := kustomizationResources(t, filepath.Join(root, sucAdminAddon)); !reflect.DeepEqual(res, []string{"clusterrolebinding.yaml"}) {
		t.Errorf("%s/kustomization.yaml resources %v, want [clusterrolebinding.yaml]", sucAdminAddon, res)
	}

	patches, entries := patchesNode(t, addon)
	checkSUCPatch(t, addon, entries)
	if t.Failed() {
		t.FailNow()
	}

	// The addon's real patch over the chart render plus rbac.yaml.
	requireRenderToolchain(t, root, "the system-upgrade-controller RBAC render gate")
	fx, err := os.ReadFile(sucFixture)
	if err != nil {
		t.Fatal(err)
	}
	rbacRaw, err := os.ReadFile(filepath.Join(addon, "rbac.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	rendered := renderPatched(t, root, [][]byte{fx, rbacRaw}, patches)
	checkSUCBindings(t, rendered, n)
	checkSUCNamespaces(t, rendered)
	for k, o := range rbac {
		if !reflect.DeepEqual(rendered[k].Doc, o.Doc) {
			t.Errorf("%s changed in the render:\n got: %s\nwant: %s", k, canon(t, rendered[k].Doc), canon(t, o.Doc))
		}
	}
}

// sucManifestFile matches a file of manifests/ in the source tarball of a
// release tag (its entries start with a <repo>-<version>/ directory).
var sucManifestFile = regexp.MustCompile(`^[^/]+/manifests/[^/]+\.ya?ml$`)

// sucFetchUpstreamRBAC reads the RBAC objects of every file in upstream
// SUC's manifests/ at a release tag. It lists the directory from the tag's
// source tarball, so a new file is not missed; codeload has no API rate
// limit, unlike the contents API without a token. It returns the objects
// and the file names.
func sucFetchUpstreamRBAC(t *testing.T, tag string) (map[string]object, []string) {
	t.Helper()
	url := "https://codeload.github.com/rancher/system-upgrade-controller/tar.gz/refs/tags/" + tag
	client := &http.Client{Timeout: 60 * time.Second}
	resp, err := client.Get(url)
	if err != nil {
		t.Fatalf("GET %s: %v", url, err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("GET %s: status %d", url, resp.StatusCode)
	}
	gz, err := gzip.NewReader(resp.Body)
	if err != nil {
		t.Fatalf("GET %s: %v", url, err)
	}
	tr := tar.NewReader(gz)
	out := map[string]object{}
	var files []string
	for {
		h, err := tr.Next()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			t.Fatalf("reading %s: %v", url, err)
		}
		if h.Typeflag != tar.TypeReg || !sucManifestFile.MatchString(h.Name) {
			continue
		}
		body, err := io.ReadAll(tr)
		if err != nil {
			t.Fatalf("reading %s from %s: %v", h.Name, url, err)
		}
		files = append(files, h.Name)
		for k, o := range decodeObjects(t, body) {
			if strings.HasSuffix(o.Kind, "Role") || strings.HasSuffix(o.Kind, "RoleBinding") {
				out[k] = o
			}
		}
	}
	if len(files) == 0 || len(out) == 0 {
		t.Fatalf("no manifests/ files or no RBAC objects in %s (files %v)", url, files)
	}
	return out, files
}

// TestSystemUpgradeControllerFixtureMatchesChart renders the pinned chart
// through the addon's own generator (khelm, so it downloads the chart): the
// addon without its RBAC changes must equal the fixture, and the addon as
// shipped must carry the narrowed bindings and the pinned images. It also
// renders the opt-in addon, and checks that every RBAC name in the upstream
// manifests of the pinned controller version is in upstream-rbac-names.yaml.
func TestSystemUpgradeControllerFixtureMatchesChart(t *testing.T) {
	t.Parallel()
	if os.Getenv("CI") == "" && os.Getenv(onlineTestsEnv) == "" {
		t.Skipf("downloads the pinned chart and the upstream manifests: runs on CI, or with %s=1", onlineTestsEnv)
	}
	root := testutil.RepoRoot(t)
	requireRenderToolchain(t, root, "the system-upgrade-controller fixture gate")
	if !render.InProcessAvailable() {
		plugin := filepath.Join(config.KustomizePluginHome(projectPaths(root)), "khelm.mgoltzsche.github.com", "v2", "chartrenderer", "ChartRenderer")
		if _, err := os.Stat(plugin); err != nil {
			t.Fatalf("khelm exec plugin missing at %s (b install): the fixture gate cannot render the chart", plugin)
		}
	}
	addon := filepath.Join(root, sucAddon)
	fixture, n := readSUCFixture(t)

	renderDir := func(src string, mutate func(dir string)) map[string]object {
		dir := t.TempDir()
		if err := copyTree(src, dir); err != nil {
			t.Fatal(err)
		}
		mutate(dir)
		var stderr strings.Builder
		out, err := render.Build(context.Background(), dir, render.Options{
			Paths:      projectPaths(root),
			EnableExec: true,
			Env:        []string{"KHELM_TRUST_ANY_REPO=true"},
			Stderr:     &stderr,
		})
		if err != nil {
			t.Fatalf("render of %s failed: %v\n%s", src, err, stderr.String())
		}
		return decodeObjects(t, out)
	}

	// The fixture recipe: no patches, no rbac.yaml.
	chart := renderDir(addon, func(dir string) {
		stripPatches(t, filepath.Join(dir, "kustomization.yaml"))
		dropResource(t, filepath.Join(dir, "kustomization.yaml"), "rbac.yaml")
		if err := os.Remove(filepath.Join(dir, "rbac.yaml")); err != nil {
			t.Fatal(err)
		}
	})
	delete(chart, objKey("Namespace", "", n.namespace))
	if !reflect.DeepEqual(sortedKeys(chart), sortedKeys(fixture)) {
		t.Fatalf("the chart renders %v, the fixture has %v: refresh %s", sortedKeys(chart), sortedKeys(fixture), sucFixture)
	}
	for k, o := range chart {
		if !reflect.DeepEqual(o.Doc, fixture[k].Doc) {
			t.Errorf("%s: the chart renders\n%s\nbut the fixture has\n%s\nrefresh %s", k, canon(t, o.Doc), canon(t, fixture[k].Doc), sucFixture)
		}
	}

	// The addon as shipped.
	shipped := renderDir(addon, func(string) {})
	checkSUCBindings(t, shipped, n)
	checkSUCNamespaces(t, shipped)
	checkSUCImages(t, root, shipped, n.namespace)
	rbac := readObjects(t, filepath.Join(addon, "rbac.yaml"))
	for k, o := range rbac {
		if !reflect.DeepEqual(shipped[k].Doc, o.Doc) {
			t.Errorf("%s in the shipped render:\n got: %s\nwant: %s", k, canon(t, shipped[k].Doc), canon(t, o.Doc))
		}
	}

	// The opt-in addon renders the chart's binding, unchanged.
	admin := renderDir(filepath.Join(root, sucAdminAddon), func(string) {})
	if got := admin[objKey("ClusterRoleBinding", "", sucChartBinding)]; len(admin) != 1 || !reflect.DeepEqual(got.Doc, chart[objKey("ClusterRoleBinding", "", sucChartBinding)].Doc) {
		t.Errorf("the opt-in addon renders %s, want only the chart's ClusterRoleBinding/%s", canon(t, admin), sucChartBinding)
	}

	// The upstream manifests of the pinned controller version use no RBAC
	// name that upstream-rbac-names.yaml does not know.
	ctrlImg, _ := readSUCImages(t, root)
	m := imageDigestTag.FindStringSubmatch(ctrlImg.Tag)
	if m == nil {
		t.Fatalf("values.yaml: controller tag %q has no version", ctrlImg.Tag)
	}
	upstream := readSUCUpstreamNames(t)
	upstreamRBAC, files := sucFetchUpstreamRBAC(t, m[1])
	for k, o := range upstreamRBAC {
		if !slices.ContainsFunc(upstream, func(u sucUpstreamName) bool { return u.Kind == o.Kind && u.Name == o.Name }) {
			t.Errorf("upstream manifests %s (%v) carry %s, which %s does not list", m[1], files, k, sucUpstreamNames)
		}
	}
}
