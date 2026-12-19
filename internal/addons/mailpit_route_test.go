package addons

// mailpit_route_test.go: the UI route of the mailpit addon is opt-in. lok8s
// ships no Gateway, so the values of the addon keep the route off and name
// no Gateway. TestMailpitRouteOptIn renders the addon as the bootstrap does
// (the chart is local, so the render is offline), with the inline values of
// an entry:
//
//   - no values, a host only, or a gateway name only: no HTTPRoute and no
//     ReferenceGrant (an entry that sets a host but not route.enabled gets
//     no route, with no error);
//   - route.enabled with a gateway name: the HTTPRoute in `default` with
//     that parent, and the ReferenceGrant in the namespace of the release;
//   - route.enabled with no gateway name: the required() of the chart
//     stops the render.

import (
	"context"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"

	"github.com/kernpilot/lok8s/internal/testutil"
)

// renderMailpit renders the addon with these inline values ("" = none). On
// a failed render it returns the error text and the stderr of the render.
func renderMailpit(t *testing.T, root, inline string) (map[string]object, string, error) {
	t.Helper()
	var stderr strings.Builder
	out, err := Render(context.Background(), projectPaths(root), nil, &stderr, filepath.Join(root, mailpitAddon), "", "", inline, nil)
	if err != nil {
		return nil, err.Error() + "\n" + stderr.String(), err
	}
	return decodeObjects(t, []byte(out)), "", nil
}

// mailpitRouteObjects returns the keys of the HTTPRoutes and the
// ReferenceGrants of a render, in any namespace.
func mailpitRouteObjects(objs map[string]object) []string {
	var keys []string
	for _, k := range sortedKeys(objs) {
		if kind := objs[k].Kind; kind == "HTTPRoute" || kind == "ReferenceGrant" {
			keys = append(keys, k)
		}
	}
	return keys
}

func TestMailpitRouteOptIn(t *testing.T) {
	t.Parallel()
	root := testutil.RepoRoot(t)
	requireKhelmRender(t, root, "the mailpit route render gate")

	for _, inline := range []string{"", "route: {host: mail.example.dev}", "route: {gateway: {name: gw}}"} {
		objs, msg, err := renderMailpit(t, root, inline)
		if err != nil {
			t.Fatalf("%q: the render failed: %v\n%s", inline, err, msg)
		}
		if _, ok := objs[mailpitDeployment]; !ok {
			t.Errorf("%q: the render has no %s", inline, mailpitDeployment)
		}
		if keys := mailpitRouteObjects(objs); len(keys) > 0 {
			t.Errorf("%q: the render has %v, want no route (the route is opt-in)", inline, keys)
		}
	}

	const optIn = "route: {enabled: true, host: mail.example.dev, gateway: {name: gw}}"
	objs, msg, err := renderMailpit(t, root, optIn)
	if err != nil {
		t.Fatalf("%q: the render failed: %v\n%s", optIn, err, msg)
	}
	routeKey := objKey("HTTPRoute", "default", "mailpit")
	grantKey := objKey("ReferenceGrant", "mailpit", "allow-default-to-mailpit")
	if keys := mailpitRouteObjects(objs); !slices.Equal(keys, []string{routeKey, grantKey}) {
		t.Fatalf("%q: the render has %v, want [%s %s]", optIn, keys, routeKey, grantKey)
	}
	spec := nestedMap(objs[routeKey].Doc, "spec")
	parents, _ := spec["parentRefs"].([]any)
	wantParent := map[string]any{"name": "gw", "namespace": "default", "sectionName": "https"}
	if len(parents) != 1 || !reflect.DeepEqual(parents[0], wantParent) {
		t.Errorf("%q: %s has the parentRefs %v, want [%v]", optIn, routeKey, parents, wantParent)
	}
	if hosts, _ := spec["hostnames"].([]any); !slices.Equal(hosts, []any{"mail.example.dev"}) {
		t.Errorf("%q: %s has the hostnames %v, want [mail.example.dev]", optIn, routeKey, hosts)
	}

	const noName = "route: {enabled: true}"
	const required = "route.gateway.name is required when route.enabled"
	if objs, msg, err := renderMailpit(t, root, noName); err == nil {
		t.Errorf("%q rendered %v, want an error", noName, sortedKeys(objs))
	} else if !strings.Contains(msg, required) {
		t.Errorf("%q: the error lacks %q:\n%s", noName, required, msg)
	}
}
