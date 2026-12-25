package kubehz

// cluster.go — the cluster-level `lo kubehz` subcommand bodies from
// libs/kubehz/main: register, deregister, status, join (space ticket),
// assess (+ the pretty-printer), claim-code, claim (mode-3 nonce), and
// re-enroll (agent-identity contract R2).

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"net/http"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"github.com/kernpilot/lok8s/internal/execx"
)

// Register is `lo kubehz register`: read + validate the active domain's
// config, then announce the cluster.
func (c *Context) Register(ctx context.Context, domain string) error {
	cy, err := c.requireDomainSpec(domain)
	if err != nil {
		return err
	}
	cfg, err := c.ReadConfig(cy)
	if err != nil {
		return err
	}
	if err := c.Validate(cfg, cy); err != nil {
		return err
	}
	// A space IS its registration — creating it (lo provision) is the whole act.
	if cfg.Hosting == "shared" {
		c.errorf("hosting: shared has nothing to register separately — 'lo provision' creates the space")
		return ErrHandled
	}
	if cfg.Access == "none" {
		c.errorf("spec.kubehz.access is 'none' — nothing to register")
		return ErrHandled
	}
	return c.RegisterCluster(ctx, cfg, domain, cy)
}

// Deregister is `lo kubehz deregister`. Space-aware: a shared-hosting
// domain's deregistration removes the SPACE — same act as lo destroy.
func (c *Context) Deregister(ctx context.Context, domain string) error {
	cy, err := c.requireDomainSpec(domain)
	if err != nil {
		return err
	}
	cfg, err := c.ReadConfig(cy)
	if err != nil {
		return err
	}
	if cfg.Hosting == "shared" {
		return c.DestroyShared(ctx, cfg, domain, cy)
	}
	if cfg.Access == "none" {
		c.errorf("spec.kubehz.access is 'none' — nothing to deregister")
		return ErrHandled
	}
	return c.DeregisterCluster(ctx, cfg, domain, cy)
}

// Status is `lo kubehz status`.
func (c *Context) Status(ctx context.Context, domain string) error {
	cy, err := c.requireDomainSpec(domain)
	if err != nil {
		return err
	}
	cfg, err := c.ReadConfig(cy)
	if err != nil {
		return err
	}
	return c.statusReport(ctx, cfg, domain, cy)
}

func (c *Context) statusReport(ctx context.Context, cfg *Config, domain, cy string) error {
	c.echo("Domain:  %s", domain)
	c.echo("Hosting: %s", cfg.Hosting)
	c.echo("Access:  %s", cfg.Access)
	// Which agent the SPEC says owns the heartbeat — intent, not a live probe.
	if cfg.Hosting != "shared" && cfg.Access != "none" {
		agent := cfg.Agent
		if agent == "" {
			agent = "cronjob"
		}
		if agent == "operator" {
			c.echo("Agent:   operator (deployment/kubehz-live-agent — live view + desired state)")
		} else {
			c.echo("Agent:   cronjob (cronjob/kubehz-heartbeat — every 5 minutes)")
		}
	}
	apiURL := cfg.APIURL
	if apiURL == "" {
		c.echo("API URL: <not set>")
	} else {
		c.echo("API URL: %s", apiURL)
	}

	// Space-aware: a shared-hosting domain's status IS its space's status.
	if cfg.Hosting == "shared" {
		return c.SpaceStatus(ctx, cfg, domain, cy)
	}
	if cfg.Access == "none" {
		c.echo("Status:  not registered (access: none)")
		return nil
	}

	// Query the tenant registry for the live row: send the ?domain= filter
	// (clusterListURL), filter the rows client-side too and read the ROW's
	// fields (status, lastHeartbeat, connected), never the pagination
	// envelope's.
	if err := c.requireHTTPS(apiURL, "spec.kubehz.apiUrl"); err != nil {
		return err
	}
	if !c.credentialOK("KUBEHZ_TOKEN") {
		return ErrHandled
	}
	// A redirect is refused (lo follows none), and the status says the
	// HTTP status with no advice about the token.
	res, err := c.requestNoRedirect(ctx, "GET", clusterListURL(apiURL, domain), withBearer(c.getenv("KUBEHZ_TOKEN")), nil)
	if err != nil {
		c.echo("Status:  unknown (API unreachable: %s)", apiURL)
		return nil
	}
	if res.Status/100 == 3 {
		c.redirectRefused("GET", "/api/clusters", res)
		c.echo("Status:  unknown (HTTP %d)", res.Status)
		return nil
	}
	if !is2xx(res.Status) {
		c.echo("Status:  unknown (HTTP %d: set KUBEHZ_TOKEN to a token of the owning tenant with the read scope)", res.Status)
		return nil
	}

	// Oldest-first: the server binds agent identity to the OLDEST active row.
	v, ok := parseJSON(res.Body)
	var rs []any
	if ok {
		rs = domainRows(v, domain)
	}
	if len(rs) == 0 {
		// A part of the list does not show that the domain has no cluster.
		if total, n := jnum(jget(v, "meta", "pagination", "total")), len(rows(v)); ok && total > n {
			c.echo("Status:  unknown (the cluster list shows %d of %d clusters)", n, total)
			return nil
		}
		c.echo("Status:  not registered (no cluster for %s in this tenant's registry)", domain)
		return nil
	}
	row := rs[0]

	statusVal := jstrOr(row, "unknown", "status")
	clusterID := jstrOr(row, "-", "id")
	lastBeat := jstrOr(row, "", "lastHeartbeat")
	connected := jstrOr(row, "", "connected")
	// The list holds the status that kubehz stored for a hosted cluster
	// (Creating, also for a cluster that runs). The detail route has the
	// live status, as in lo provision (liveStatus). After a redirect
	// (liveStatus printed the refusal), the status of the list stays.
	fromList := ""
	if hr := readHostedRow(row); hr.hosting == "hosted" && hr.id != "" {
		if live, read, _ := c.liveStatus(ctx, apiURL, hr.id); read {
			statusVal = live
			if !hostedWordRe.MatchString(live) {
				statusVal = "unknown"
			}
		} else {
			fromList = ", from the list: lo could not read the live status"
		}
	}
	c.echo("Status:  %s (id: %s%s)", statusVal, clusterID, fromList)
	if lastBeat != "" {
		switch connected {
		case "true":
			c.echo("Beat:    %s (connected)", lastBeat)
		case "false":
			c.echo("Beat:    %s (stale — outside the reporting window)", lastBeat)
		default:
			c.echo("Beat:    %s", lastBeat)
		}
	} else {
		c.echo("Beat:    none yet — deploy the heartbeat agent (see docs/guide/kubehz.md)")
	}
	if len(rs) > 1 {
		c.echo("Note:    your account has %d clusters for %s. lo shows the oldest. See them with:  lo kubehz cluster list", len(rs), domain)
	}
	return nil
}

// Join is `lo kubehz join <node>`: mint a node join ticket for the active
// domain's space (hosting: shared). The ticket is single-node, single-use
// and short-lived; it is kept nowhere but a private file under TMPDIR
// (owner-only, see writeJoinFile): the api-shipped join script, or the
// ticket alone when no script came. It never goes into the project tree,
// and it is echoed to the terminal only on --print-token.
func (c *Context) Join(ctx context.Context, domain, node string, printToken bool) error {
	if domain == "" {
		c.errorf("No active domain. Use: lo use <domain>")
		return ErrHandled
	}
	if node == "" {
		c.errorf("Node name required: lo kubehz join <node-name>")
		return ErrHandled
	}
	cy, err := c.requireDomainSpec(domain)
	if err != nil {
		return err
	}
	cfg, err := c.ReadConfig(cy)
	if err != nil {
		return err
	}
	if cfg.Hosting != "shared" {
		c.errorf("join tickets are for hosting: shared (this domain is hosting: %s)", cfg.Hosting)
		return ErrHandled
	}
	if err := c.Validate(cfg, cy); err != nil {
		return err
	}
	if c.getenv("KUBEHZ_TOKEN") == "" {
		c.errorf("KUBEHZ_TOKEN is required to mint a join ticket")
		return ErrHandled
	}

	sp, err := c.SpaceConfig(domain, cy)
	if err != nil {
		return err
	}
	row, err := c.spaceLookup(ctx, cfg, sp.Slug)
	if err != nil {
		return err
	}
	if row == nil {
		c.errorf("No space '%s' found — run 'lo provision' first", sp.Slug)
		return ErrHandled
	}
	spaceID := jstrOr(row, "", "id")
	if spaceID == "" {
		c.errorf("space row carries no id — refusing to mint a ticket")
		return ErrHandled
	}
	return c.spaceMintJoin(ctx, cfg, spaceID, node, printToken)
}

// Assess is `lo kubehz assess`: GET /api/clusters/<id>/assessment with the
// same tenant-token source `lo kubehz status` uses.
func (c *Context) Assess(ctx context.Context, domain string) error {
	cy, err := c.requireDomainSpec(domain)
	if err != nil {
		return err
	}
	cfg, err := c.ReadConfig(cy)
	if err != nil {
		return err
	}
	// A space has no control plane to assess.
	if cfg.Hosting == "shared" {
		c.echo("Assessment does not apply to hosting: shared — a space has no control")
		c.echo("plane of its own. Use 'lo kubehz status' for the space + node view.")
		return nil
	}
	apiURL := cfg.APIURL
	if apiURL == "" {
		c.errorf("spec.kubehz.apiUrl is not set for %s", domain)
		return ErrHandled
	}
	if err := c.requireHTTPS(apiURL, "spec.kubehz.apiUrl"); err != nil {
		return err
	}
	if !c.credentialOK("KUBEHZ_TOKEN") {
		return ErrHandled
	}
	clusterID, err := c.resolveOldest(ctx, domain, apiURL)
	// ErrHandled: a redirect, and the lookup printed the refusal.
	if errors.Is(err, ErrHandled) {
		return err
	}
	if err != nil {
		c.errorf("kubehz: no cluster found for %s — is it registered + claimed, and is KUBEHZ_TOKEN set?", domain)
		return ErrHandled
	}
	// A redirect is refused (lo follows none), with no line of its own.
	path := "/api/clusters/" + clusterID + "/assessment"
	res, err := c.requestNoRedirect(ctx, "GET", apiURL+path, withBearer(c.getenv("KUBEHZ_TOKEN")), nil)
	if err == nil && res.Status/100 == 3 {
		c.redirectRefused("GET", path, res)
		return ErrHandled
	}
	if err != nil || !is2xx(res.Status) {
		c.errorf("kubehz: could not fetch the assessment for %s (%s)", domain, clusterID)
		return ErrHandled
	}
	return c.RenderAssessment(domain, res.Body)
}

// RenderAssessment ports kubehz::render_assessment: one aligned line per
// probe with kapply-style markers (the `lo registry status` idiom).
func (c *Context) RenderAssessment(domain string, response []byte) error {
	cOK, cWarn, cDim, cOff := "", "", "", ""
	if c.isTTY() {
		cOK, cWarn, cDim, cOff = "\033[32m", "\033[33m", "\033[2m", "\033[0m"
	}
	v, ok := parseJSON(response)
	if !ok {
		c.errorf("kubehz: unexpected assessment response (not JSON)")
		return ErrHandled
	}
	body := envelope(v)
	a := jget(body, "assessment")
	if a == nil {
		c.echo("No assessment recorded for %s yet.", domain)
		c.echo("The in-cluster agent sends one at most every 24h — request a refresh in the dashboard, or wait for the next heartbeat.")
		return nil
	}
	assessed := jstrOr(body, "", "assessedAt")
	collected := jstrOr(a, "", "collectedAt")
	c.echo("kubehz assessment — %s%s%s", domain, optSuffix(" · collected ", collected), optSuffix(" · stored ", assessed))
	c.echo("")

	line := func(marker, name, note string) {
		fmt.Fprintf(c.out(), "%s %-14s %s\n", marker, name, note)
	}
	okMark := cOK + "✓" + cOff
	warnMark := cWarn + "⚠" + cOff

	line(okMark, "kubernetes", jstrOr(a, "unknown", "k8sVersion"))

	// datastore — the restore/graft hinge.
	datastore := jstrOr(a, "unknown", "datastore")
	reachable := jstrOr(a, "false", "etcdReachable")
	switch {
	case datastore == "etcd" && reachable == "true":
		line(okMark, "datastore", "etcd · reachable")
	case datastore == "etcd":
		line(warnMark, "datastore", "etcd · NOT reachable")
	default:
		line(warnMark, "datastore", datastore)
	}

	if jstrOr(a, "false", "capiManaged") == "true" {
		line(warnMark, "capi", "Cluster API CRDs present — pause the CAPI controllers before handover")
	} else {
		line(okMark, "capi", "not CAPI-managed")
	}

	line(okMark, "cni", jstrOr(a, "unknown", "cni"))
	line(okMark, "networks", "pods "+jstrOr(a, "?", "podCidr")+" · services "+jstrOr(a, "?", "serviceCidr"))

	scCount := 0
	if sc, ok := jget(a, "storageClasses").([]any); ok {
		scCount = len(sc)
	}
	line(okMark, "storage", strconv.Itoa(scCount)+" classes · "+jstrOr(a, "0", "pvSummary", "count")+" PVs · "+jstrOr(a, "0", "pvSummary", "totalGi")+"Gi")
	// Per-provisioner detail (dimmed) — this drives the data-move plan.
	if by, ok := jget(a, "pvSummary", "byProvisioner").(map[string]any); ok {
		// Sorted keys mirror jq's to_entries order over an object (jq keeps
		// insertion order for objects it parsed, but Go maps do not).
		for _, prov := range slices.Sorted(maps.Keys(by)) {
			entry := by[prov]
			fmt.Fprintf(c.out(), "      %s%s — %s PVs · %sGi%s\n", cDim, prov,
				jstr(jget(entry, "count")), jstr(jget(entry, "totalGi")), cOff)
		}
	}

	line(okMark, "loadbalancers", jstrOr(a, "0", "loadBalancers")+" LoadBalancer service(s)")
	line(okMark, "webhooks", jstrOr(a, "0", "webhooks", "validating")+" validating · "+jstrOr(a, "0", "webhooks", "mutating")+" mutating")
	line(okMark, "nodes", jstrOr(a, "0", "cpUsage", "nodes")+" total · "+jstrOr(a, "0", "cpUsage", "cpNodes")+" control-plane")

	if path := jstrOr(body, "", "feasibility", "path"); path != "" {
		c.echo("")
		c.echo("Feasibility: %s", path)
		for _, r := range jstrings(jget(body, "feasibility", "reasons")) {
			if r == "" {
				continue
			}
			fmt.Fprintf(c.out(), "  %s·%s %s\n", cDim, cOff, r)
		}
		for _, w := range jstrings(jget(body, "feasibility", "warnings")) {
			if w == "" {
				continue
			}
			fmt.Fprintf(c.out(), "  %s⚠%s %s\n", cWarn, cOff, w)
		}
	}
	return nil
}

// jstrings is `<path> // [] | .[]` rendered -r.
func jstrings(v any) []string {
	arr, ok := v.([]any)
	if !ok {
		return nil
	}
	out := make([]string, 0, len(arr))
	for _, e := range arr {
		out = append(out, jstr(e))
	}
	return out
}

// ── claim-code / claim / re-enroll (against the AMBIENT kubeconfig) ──

const (
	agentNamespace = "kubehz-system"
	agentSecret    = "kubehz-agent" // #nosec G101 -- the Secret's NAME; its content never leaves the cluster
	// agentStateName is the ConfigMap of the agent's markers (the claim nonce
	// among them). It is apart from kubehz-agent-config, the agent's
	// configuration, which the agent cannot read or change through the API.
	agentStateName = "kubehz-agent-state"
)

// ClaimCode is `lo kubehz claim-code`: print the one-time claim code (C)
// from the in-cluster kubehz-agent Secret via the ACTIVE kubeconfig.
// SECURITY: the agent-token (A) is never printed by any command — only
// `.data.claim-code` is read.
func (c *Context) ClaimCode(ctx context.Context) error {
	if err := c.runQuiet(ctx, "kubectl", "-n", agentNamespace, "get", "secret", agentSecret); err != nil {
		c.errorf("secret/%s not found in %s. Deploy the heartbeat agent first (see docs/guide/kubehz.md) and point your kubeconfig at the cluster.", agentSecret, agentNamespace)
		return ErrHandled
	}
	raw, _ := c.capture(ctx, true, "kubectl", "-n", agentNamespace, "get", "secret", agentSecret, "-o", "jsonpath={.data.claim-code}")
	code := base64Decode(raw)
	if code == "" {
		c.errorf("secret/%s has no claim-code yet — the agent mints it on its first run. Wait for one heartbeat, then retry.", agentSecret)
		return ErrHandled
	}
	// C on stdout (pipe-friendly); the human hint on stderr.
	c.echo("%s", code)
	c.echoErr("")
	c.echoErr("Paste this one-time claim code at the dashboard /claim page while signed in")
	c.echoErr("to attribute this cluster to your account. It is single-use — do not share it.")
	return nil
}

// base64Decode mirrors `| base64 -d` on a `$(…)` capture: trailing
// newlines stripped, a decode failure yields "".
func base64Decode(s string) string {
	s = strings.TrimSpace(s)
	if s == "" {
		return ""
	}
	out, err := base64.StdEncoding.DecodeString(s)
	if err != nil {
		return ""
	}
	return execx.TrimNewlines(string(out))
}

var claimNonceRe = regexp.MustCompile(`^khzn_[A-Za-z0-9_-]{15,195}$`)

// ClaimNonceEnv is the environment fallback for `lo kubehz claim`. The
// nonce is a claim ticket: a value on argv sits in shell history and in
// /proc/*/cmdline for its 15-minute life, where every local user can read
// it. `--nonce -` (stdin) and this variable keep it off the command line.
// The variable is Go-only (deviation D22); the bash twin reads the flag and
// `--nonce -`.
const ClaimNonceEnv = "KUBEHZ_CLAIM_NONCE"

// ClaimNonce resolves the nonce Claim gets, in order: the flag value as
// given; stdin when the flag is "-" (the first line, surrounding whitespace
// dropped); KUBEHZ_CLAIM_NONCE when the flag is empty. An empty result with
// a nil error means nothing was supplied — the caller keeps the argsh
// "missing required flag" refusal so the parity harness sees one message.
func (c *Context) ClaimNonce(flag string, stdin io.Reader) (string, error) {
	switch flag {
	case "-":
		if c.IsTTY != nil && c.IsTTY() {
			c.echoErr("reading the claim nonce from stdin (one line, then Enter)…")
		}
		// Bounded: a nonce is at most 200 bytes; nobody needs more of stdin.
		line, err := bufio.NewReader(io.LimitReader(stdin, 4096)).ReadString('\n')
		if err != nil && !errors.Is(err, io.EOF) {
			c.errorf("could not read the claim nonce from stdin: %v", err)
			return "", ErrHandled
		}
		nonce := strings.TrimSpace(line)
		if nonce == "" {
			c.errorf("no claim nonce on stdin (--nonce - reads one line)")
			return "", ErrHandled
		}
		return nonce, nil
	case "":
		// Trimmed like stdin: a trailing newline from `export X=$(…)` is
		// not a reason to refuse the nonce.
		return strings.TrimSpace(c.getenv(ClaimNonceEnv)), nil
	}
	return flag, nil
}

// Claim is `lo kubehz claim --nonce <value>`: place a dashboard-minted
// claim-challenge nonce where the heartbeat agent can echo it (mode 3).
// SECURITY: the nonce is a claim ticket — never printed, not even on
// rejection; only its presence/shape is reported.
func (c *Context) Claim(ctx context.Context, nonce string) error {
	// Shape check BEFORE any cluster call: khzn_ + 43 base64url chars, whole
	// value bounded at 20..200 chars by the heartbeat schema.
	if !claimNonceRe.MatchString(nonce) {
		c.errorf("invalid claim nonce: expected a dashboard-minted khzn_… value (20-200 chars); nothing was placed")
		return ErrHandled
	}
	// An agent that an older lo deployed has no kubehz-agent-state: it keeps
	// its markers on kubehz-agent-config and does not read a nonce here.
	// `lo kubehz deploy` adds the ConfigMap.
	if err := c.runQuiet(ctx, "kubectl", "-n", agentNamespace, "get", "configmap", agentStateName); err != nil {
		c.errorf("configmap/%s not found in %s. Deploy the heartbeat agent first, or run 'lo kubehz deploy' again for an agent that an older lo deployed (see docs/guide/kubehz.md), and point your kubeconfig at the cluster.", agentStateName, agentNamespace)
		return ErrHandled
	}
	// One call, both annotations: the value and its placement stamp. The
	// nonce reaches kubectl in a merge patch on stdin, never on argv:
	// every local user can read argv (ps, /proc/<pid>/cmdline). The patch
	// is a write: it runs with the kubectl user defaults off, so a kuberc
	// default such as --dry-run=client cannot make it report success and
	// place nothing. The bash twin sends the same patch.
	stamp := strconv.FormatInt(c.now().Unix(), 10)
	patch, err := json.Marshal(map[string]any{"metadata": map[string]any{"annotations": map[string]string{
		"kubehz.cloud/claim-nonce": nonce, "kubehz.cloud/claim-nonce-placed": stamp,
	}}})
	if err != nil {
		return err
	}
	if err := c.Runner.Run(ctx, execx.Cmd{
		Name: "kubectl",
		Args: []string{"-n", agentNamespace, "patch", "configmap", agentStateName,
			"--type", "merge", "--patch-file", "/dev/stdin"},
		Env:   []string{execx.KubeRCOff},
		Stdin: bytes.NewReader(patch), Stdout: io.Discard, Stderr: c.errOut(),
	}); err != nil {
		c.errorf("could not annotate configmap/%s — check your kubeconfig permissions", agentStateName)
		return ErrHandled
	}
	c.echo("kubehz: claim nonce placed for the agent.")
	c.echo("The next heartbeat (within 5 minutes) echoes it to the platform; on success the")
	c.echo("dashboard shows the cluster claimed and the agent clears the nonce. The challenge")
	c.echo("expires 15 minutes after minting — mint and place a fresh one if it lapses.")
	return nil
}

// reEnrollScopeText is the help of re-enroll under a 403 of the lookup or
// of the rotation. The bash twin is kubehz::_re_enroll_scope_help.
const reEnrollScopeText = "  re-enroll needs an API token of the owning tenant in KUBEHZ_TOKEN: the read scope for the lookup and the clusters:write scope for the rotation. An agent key cannot rotate the agent token."

// reEnrollScopeHelp prints reEnrollScopeText after a 403.
func (c *Context) reEnrollScopeHelp(status int) {
	if status == http.StatusForbidden {
		c.echoErr(reEnrollScopeText)
	}
}

// ReEnroll is `lo kubehz re-enroll`: re-enroll a REGENERATED in-cluster
// agent token with the platform (POST /api/clusters/{id}/agent-token with
// the USER's bearer). The bearer is an API token of the tenant that owns the
// cluster: the cluster lookup needs the read scope and the POST needs the
// clusters:write scope. The platform refuses an agent key on this route. The
// token plaintext never leaves this machine and is never printed; only its
// sha256 is sent, HTTPS-only.
func (c *Context) ReEnroll(ctx context.Context, domain string) error {
	cy, err := c.requireDomainSpec(domain)
	if err != nil {
		return err
	}
	cfg, err := c.ReadConfig(cy)
	if err != nil {
		return err
	}
	if cfg.Hosting == "shared" {
		c.errorf("hosting: shared has no heartbeat agent to re-enroll (a Space has no agent)")
		return ErrHandled
	}
	if cfg.Access == "none" {
		c.errorf("spec.kubehz.access is 'none' — no agent identity to re-enroll")
		return ErrHandled
	}
	apiURL := cfg.APIURL
	if apiURL == "" {
		c.errorf("spec.kubehz.apiUrl is not set for %s", domain)
		return ErrHandled
	}
	if err := c.requireHTTPS(apiURL, "spec.kubehz.apiUrl"); err != nil {
		return err
	}
	// Before the kubectl read below: that read does not carry the token,
	// but the bash twin refuses first, and nothing else runs on a refusal.
	if !c.credentialOK("KUBEHZ_TOKEN") {
		return ErrHandled
	}
	token := c.getenv("KUBEHZ_TOKEN")
	if token == "" {
		c.errorf("KUBEHZ_TOKEN is required to re-enroll (an API token with the read scope and the clusters:write scope, from the dashboard's Access -> API Tokens)")
		return ErrHandled
	}

	// The CURRENT in-cluster token — read via the ambient kubeconfig. Never
	// printed.
	raw, _ := c.capture(ctx, true, "kubectl", "-n", agentNamespace, "get", "secret", agentSecret, "-o", "jsonpath={.data.agent-token}")
	agentToken := base64Decode(raw)
	if agentToken == "" {
		c.errorf("secret/kubehz-agent has no agent-token in kubehz-system — deploy the heartbeat agent and wait one tick (it mints the token on its first run)")
		return ErrHandled
	}
	// sha256, lowercase hex — the exact verifier shape the route stores.
	// Only the hash leaves this function; the token string is not reused.
	sum := sha256.Sum256([]byte(agentToken))
	tokenHash := hex.EncodeToString(sum[:])

	clusterID, err := c.resolveOldest(ctx, domain, apiURL)
	if errors.Is(err, ErrHandled) {
		// A redirect: the lookup printed the refusal.
		return err
	}
	if refused, ok := errors.AsType[*apiError](err); ok {
		// The api refused the list, for example a token without the read
		// scope: its status, its code and its message, not "no cluster".
		c.errorf("kubehz: the cluster lookup for %s was refused (HTTP %d%s)%s", domain, refused.Status, optSuffix(" ", refused.Code), optSuffix(": ", refused.Message))
		c.reEnrollScopeHelp(refused.Status)
		return ErrHandled
	}
	if err != nil {
		c.errorf("kubehz: no cluster found for %s. Is it registered and claimed, and does KUBEHZ_TOKEN belong to the owning tenant?", domain)
		return ErrHandled
	}

	res, err := c.requestNoRedirect(ctx, "POST", apiURL+"/api/clusters/"+clusterID+"/agent-token", withBearer(token),
		compactJSON(jsonPair{"agentTokenHash", tokenHash}))
	if err != nil {
		c.errorf("kubehz: agent-token request failed (network) — retry once %s is reachable", apiURL)
		return ErrHandled
	}
	// A redirect: lo follows none, and adds no line of its own.
	if res.Status/100 == 3 {
		c.redirectRefused("POST", "/api/clusters/"+clusterID+"/agent-token", res)
		return ErrHandled
	}
	if res.Status != 200 {
		// The code only in the shape of a problem code, the message on
		// one line, scrubbed and clipped: both come from the server
		// (newAPIError).
		refused := newAPIError(res)
		c.errorf("kubehz: re-enroll refused (HTTP %d%s)%s", refused.Status, optSuffix(" ", refused.Code), optSuffix(": ", refused.Message))
		c.reEnrollScopeHelp(refused.Status)
		return ErrHandled
	}
	v, _ := parseJSON(res.Body)
	if jstrOr(v, "false", "rotated") == "true" {
		c.echo("kubehz: agent token re-enrolled for %s (%s).", domain, clusterID)
		c.echo("The platform revoked the previous token and armed the in-cluster one;")
		c.echo("heartbeats resume on the agent's next tick (within 5 minutes).")
	} else {
		c.echo("kubehz: the in-cluster agent token is already the live one for %s (%s) — nothing rotated.", domain, clusterID)
		c.echo("If heartbeats still fail, check the agent's logs (kubehz-system, CronJob kubehz-heartbeat).")
	}
	return nil
}
