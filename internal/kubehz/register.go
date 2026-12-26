package kubehz

// register.go — the cluster-registration half of libs/kubehz/main:
// kubehz::ensure_claim_key, kubehz::direct_claim, kubehz::register_cluster,
// kubehz::deregister_cluster and kubehz::resolve_cluster_id.

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"strings"

	"github.com/kernpilot/lok8s/internal/ui"
)

// hcloudAPIBase is `${HCLOUD_API_BASE:-https://api.hetzner.cloud}`.
func (c *Context) hcloudAPIBase() string {
	if v := c.getenv("HCLOUD_API_BASE"); v != "" {
		return v
	}
	return "https://api.hetzner.cloud"
}

// claimKeyLabel is the Hetzner label on a claim key that lo made. Its value
// is claimKeyMark(domain). register replaces, and deregister deletes, only a
// key with this label and value: a Hetzner project can be shared, and a key
// of the same name that a person or another cluster made must stay.
const claimKeyLabel = "lok8s.dev/kubehz-claim"

// errClaimKeyNotOwn: a key with the claim key's name exists, and lo did not
// make it for this cluster (claimKeyLabel).
var errClaimKeyNotOwn = errors.New("kubehz: the hcloud SSH key of that name is not this cluster's claim key")

// claimKeyMark is the claimKeyLabel value of a domain: the first 32 hex
// characters of its SHA-256. A Hetzner label value has at most 63
// characters and starts and ends with a letter or a digit; a domain can
// break both rules, its hash cannot. The mark comes from the domain alone
// (the --domain flag, the active domain or the folder under clusters/), so
// a re-run of register on another machine finds its own key without local
// state. The domain counts exactly as given: another spelling (letter case,
// for example) gives another mark, and lo then leaves the key alone.
func claimKeyMark(domain string) string {
	sum := sha256.Sum256([]byte(domain))
	return hex.EncodeToString(sum[:])[:32]
}

// findOwnClaimKey reads the hcloud SSH key called name and judges the
// first key of the answer. Three results:
//   - our key (claimKeyLabel with the mark of domain): its id, foreign false;
//   - nothing to act on (no key, a key without an id, or a list that fails
//     or does not parse): "", foreign false;
//   - a key that lo did not make for this cluster: "", foreign true. Then
//     findOwnClaimKey says why lo leaves it alone (verb is what lo does not
//     do to it: "replace" or "delete").
func (c *Context) findOwnClaimKey(ctx context.Context, hcloudAPI string, auth bearer, name, domain, verb string) (id string, foreign bool, err error) {
	raw, err := c.hcloudFetch(ctx, "GET", hcloudAPI, "/v1/ssh_keys?name="+url.QueryEscape(name), auth, nil)
	// A redirect: hcloudFetch printed the refusal, and the caller sends no
	// next call to the Hetzner Cloud api.
	if errors.Is(err, errHcloudRedirect) {
		return "", false, err
	}
	if err != nil {
		return "", false, nil
	}
	lv, ok := parseJSON(raw)
	if !ok {
		return "", false, nil
	}
	keys, _ := jget(lv, "ssh_keys").([]any)
	if len(keys) == 0 {
		return "", false, nil
	}
	if id = jstrOr(keys[0], "", "id"); id == "" {
		return "", false, nil
	}
	head := fmt.Sprintf("kubehz: lo does not %s the SSH key '%s' in your Hetzner Cloud project: ", verb, name)
	switch jstrOr(keys[0], "", "labels", claimKeyLabel) {
	case claimKeyMark(domain):
		return id, false, nil
	case "":
		next := fmt.Sprintf("delete it (Hetzner Console -> Security -> SSH keys), then run 'lo kubehz register --domain %s' again", domain)
		if verb == "delete" {
			next = "delete it by hand (Hetzner Console -> Security -> SSH keys)"
		}
		c.warnf("%sit has no label %s, so a person or an older lo made it. If an older lo made it for %s, %s.", head, claimKeyLabel, domain, next)
	default:
		c.warnf("%sits label %s does not match %s, so another cluster made it.", head, claimKeyLabel, domain)
	}
	return "", true, nil
}

// ensureClaimKey ports kubehz::ensure_claim_key — the PRIMARY registration
// for hcloud-backed clusters: the api mints the claim key SERVER-SIDE
// ({domain, claimKey: true}) and we upload the returned PUBLIC key into the
// owner's Hetzner Cloud account under kubehz-claim-<domain>, with the
// claimKeyLabel of the domain. Re-runs ROTATE server-side, so a re-run
// replaces the key, but only a key with that label (findOwnClaimKey).
// Fail-soft: any failure returns an error and the caller falls back.
func (c *Context) ensureClaimKey(ctx context.Context, domain, apiURL string) error {
	hcloudAPI := c.hcloudAPIBase()
	// HCLOUD_TOKEN travels on this base below — never over plain HTTP.
	if err := c.requireHTTPS(hcloudAPI, "HCLOUD_API_BASE"); err != nil {
		return err
	}
	// Before the register: it makes the platform mint a claim key, and
	// that key needs the hcloud token for its upload.
	if !c.credentialOK("HCLOUD_TOKEN") {
		return ErrHandled
	}

	body, err := c.registerPost(ctx, apiURL, bearer{},
		c.registerBody(domain, jsonPair{"domain", domain}, jsonPair{"claimKey", true}))
	if err != nil {
		return err
	}
	v, _ := parseJSON(body)
	clusterID := jstrOr(v, "", "id")
	publicKey := jstrOr(v, "", "claimKey", "publicKey")
	fingerprint := jstrOr(v, "", "claimKey", "fingerprint")
	keyName := jstrOr(v, "", "claimKey", "name")
	if clusterID == "" || publicKey == "" || fingerprint == "" || keyName == "" {
		return errors.New("kubehz: incomplete claim-key response")
	}
	// The announce hands out a one-time bind secret; keep it for the deploy.
	// The agent sends it on its register, so the api adopts this row.
	c.persistResponseBindSecret(domain, v)

	hcloudAuth := withBearer(c.getenv("HCLOUD_TOKEN"))
	// Replace by name, but only our own key: a stale claim key of this
	// cluster must not linger, and a key that someone else made stays.
	// Each call to the Hetzner Cloud api follows no redirect (hcloudFetch):
	// after a refused redirect no next call goes to that api.
	existingID, foreign, err := c.findOwnClaimKey(ctx, hcloudAPI, hcloudAuth, keyName, domain, "replace")
	if err != nil {
		return err
	}
	if foreign {
		return errClaimKeyNotOwn
	}
	if existingID != "" {
		if _, err := c.hcloudFetch(ctx, "DELETE", hcloudAPI, "/v1/ssh_keys/"+existingID, hcloudAuth, nil); errors.Is(err, errHcloudRedirect) {
			return err
		}
	}
	if _, err := c.hcloudFetch(ctx, "POST", hcloudAPI, "/v1/ssh_keys", hcloudAuth,
		compactJSON(jsonPair{"name", keyName}, jsonPair{"public_key", publicKey},
			jsonPair{"labels", map[string]string{claimKeyLabel: claimKeyMark(domain)}})); err != nil {
		return err
	}

	c.debugf("Cluster registered with kubehz claim key (pending claim): %s", clusterID)
	c.echo("kubehz: cluster '%s' registered (pending). Claim key '%s' uploaded to your Hetzner Cloud account.", domain, keyName)
	c.echo("kubehz: claim it with the fingerprint ALONE — dashboard /claim (SSH fingerprint tab), or:")
	c.echo("  curl -X POST %s/api/claims/verify -H 'Authorization: Bearer <khzt_ token (clusters:write)>' \\", apiURL)
	if !c.claimTicketShown() {
		c.echo("       -H 'Content-Type: application/json' -d '{\"fingerprint\":\"%s\"}'", claimTicketHidden)
		c.echo("  fingerprint: %s   (in Hetzner Console -> Security -> SSH keys, key '%s'; 'lo kubehz register --domain %s --print-token' registers again and shows a new ticket)", claimTicketHidden, keyName, domain)
		return nil
	}
	c.echo("       -H 'Content-Type: application/json' -d '{\"fingerprint\":\"%s\"}'", fingerprint)
	c.echo("  fingerprint: %s   (also visible in Hetzner Console -> Security -> SSH keys)", fingerprint)
	return nil
}

// claimTicketHidden is what the register prints in place of the claim
// ticket, in the curl hint and on the fingerprint line. The log filter of
// the provision workflows writes the same text in place of a ticket.
const claimTicketHidden = "<hidden: one-time claim ticket>"

// claimTicketShown reports whether the register prints the one-time claim
// ticket: with --print-token (PrintToken), or when stdout is a terminal
// and the environment is not a CI run (ui.NonInteractive: a runner can
// give a pty). Only the stdout writer counts, not stderr. Any signed-in
// user who has the ticket can claim the cluster. A pipe or a file (a CI
// log, a captured output) is a copy that nobody asked for, and the ticket
// stays in the Hetzner Console, where the next line points. The bash twin
// checks `[[ -t 1 ]]`, verbose::noninteractive and its show_ticket
// argument.
func (c *Context) claimTicketShown() bool {
	return c.PrintToken || (ui.For(c.out()).TTY && !ui.NonInteractive(c.getenv))
}

// directClaim ports kubehz::direct_claim — register a cluster ATTRIBUTED
// DIRECTLY to the caller's tenant with a KUBEHZ_TOKEN (clusters:write).
// When spec.kubehz.connectHcloudToken is true AND HCLOUD_TOKEN is present,
// it then hands the platform the hcloud token (sent ONLY on the HTTPS api
// URL, never printed). Fail-soft: an error means "fall back".
func (c *Context) directClaim(ctx context.Context, cfg *Config, domain, clusterYAML, apiURL string) error {
	if !c.credentialOK("KUBEHZ_TOKEN") {
		return ErrHandled
	}
	fingerprint, err := c.SSHFingerprint(ctx, clusterYAML)
	if err != nil {
		c.warnf("Could not extract SSH fingerprint for %s", domain)
		return ErrHandled
	}

	auth := withBearer(c.getenv("KUBEHZ_TOKEN"))
	body, err := c.registerPost(ctx, apiURL, auth,
		c.registerBody(domain, jsonPair{"domain", domain}, jsonPair{"fingerprint", fingerprint}))
	if err != nil {
		return err
	}
	v, _ := parseJSON(body)
	clusterID := jstrOr(v, "", "id")
	claimed := jstrOr(v, "false", "claimed")
	if clusterID == "" {
		return errors.New("kubehz: register returned no id")
	}
	if claimed != "true" {
		c.warnf("kubehz register did not attribute %s to your tenant (is KUBEHZ_TOKEN a clusters:write token?)", domain)
		return ErrHandled
	}
	// The announce hands out a one-time bind secret; keep it for the deploy.
	// The agent sends it on its register, so the api adopts this row.
	c.persistResponseBindSecret(domain, v)
	c.echo("kubehz: cluster '%s' registered and claimed to your account (%s).", domain, clusterID)

	// Optionally connect the hcloud token for dashboard-driven provisioning.
	connect := cfg.ConnectToken
	if connect == "" {
		connect = "false"
	}
	if connect == "true" {
		hcloudToken := c.getenv("HCLOUD_TOKEN")
		if hcloudToken == "" {
			c.warnf("spec.kubehz.connectHcloudToken is true but HCLOUD_TOKEN is unset — skipping token connect.")
			return nil
		}
		// The token goes in the JSON body, where a control character is
		// escaped and sent. The register above did not carry the token.
		if !c.credentialOK("HCLOUD_TOKEN") {
			c.warnf("kubehz: could not connect the hcloud token (provisioning stays locked until you add it in the dashboard).")
			return nil
		}
		res, err := c.requestNoRedirect(ctx, "POST", apiURL+"/api/credentials", auth,
			compactJSON(jsonPair{"type", "hcloud_token"}, jsonPair{"value", hcloudToken},
				jsonPair{"validate", true}, jsonPair{"clusterId", clusterID}))
		// A redirect: lo follows none (the refusal says why), and the
		// warning below follows it.
		if err == nil && res.Status/100 == 3 {
			c.redirectRefused("POST", "/api/credentials", res)
		}
		if err != nil || !is2xx(res.Status) {
			c.warnf("kubehz: could not connect the hcloud token (provisioning stays locked until you add it in the dashboard).")
			return nil
		}
		cv, _ := parseJSON(res.Body)
		// `.data.validation.writable // "unknown"` — jq's `//` also fires on
		// a JSON false, so only the STRING "false" reaches this branch (a
		// bash quirk kept as-is; see the package report).
		if jstrOr(cv, "unknown", "data", "validation", "writable") == "false" {
			c.echo("kubehz: hcloud token connected, but it is READ-ONLY — dashboard provisioning stays locked. Use a Read & Write token for worker pools.")
		} else {
			c.echo("kubehz: hcloud token connected — dashboard provisioning is enabled.")
		}
	}
	return nil
}

// RegisterCluster ports kubehz::register_cluster: announce a PENDING cluster
// with the platform. Non-fatal: warns on failure and returns nil so
// provisioning continues without kubehz integration. Two failures stop it
// with an error instead (#312): an interrupted command, and a platform that
// still answers 503 or 429 with Retry-After after the retry bound
// (registerPost). The error names `lo kubehz register` as the recovery.
//
// Order: authenticated direct claim (KUBEHZ_TOKEN) → api-minted claim key
// (HCLOUD_TOKEN) → the legacy server-key fingerprint announce (no bearer).
func (c *Context) RegisterCluster(ctx context.Context, cfg *Config, domain, clusterYAML string) error {
	return c.registerCluster(ctx, cfg, domain, clusterYAML, "kubehz register --domain "+domain)
}

// registerStop decides whether a failed register step ends the
// registration (stop, with the error to return) or falls back to the next
// flow (no stop). The registration stops when the context ended (Ctrl-C),
// when a register call got a redirect (errRegisterRedirect), and when the
// platform stayed unavailable through the retry bound: the next flow
// posts to the same endpoint and gets the same reply, and a
// cluster without its registration must not look like a success. next is
// the recovery command without the leading `lo`.
func (c *Context) registerStop(ctx context.Context, err error, domain, next string) (stop bool, stopErr error) {
	if ctxErr := ctx.Err(); ctxErr != nil {
		return true, ctxErr
	}
	// A redirect: registerPost printed the refusal, and the next flow
	// posts to the same address.
	if errors.Is(err, errRegisterRedirect) {
		return true, ui.Handled(err)
	}
	var u *registerUnavailableError
	if !errors.As(err, &u) {
		return false, nil
	}
	msg := fmt.Sprintf("kubehz: the platform did not register %s (HTTP %d%s, %d tries).", domain, u.Status, optSuffix(" ", u.Code), u.Tries)
	// Piped, the [error] line names the command: the contract both
	// implementations print. On a terminal the command goes on a next:
	// line instead. ui.ErrorNext prints one text in both forms, so the
	// piped text, which carries the command, is chosen here.
	w := c.errOut()
	if ui.For(w).TTY {
		ui.ErrorNext(w, next, "when the platform is available again", "%s", msg)
	} else {
		ui.ErrorTo(w, "%s Run 'lo %s' when the platform is available again.", msg, next)
	}
	return true, ui.Handled(err)
}

// registerCluster is RegisterCluster with the recovery command that a
// stopped registration names: `lo kubehz register` for the command, `lo
// provision --bootstrap` for the provision hook (the provision stops before
// its bootstrap, and that command registers and then runs the bootstrap).
func (c *Context) registerCluster(ctx context.Context, cfg *Config, domain, clusterYAML, next string) error {
	apiURL := cfg.APIURL

	// Defense in depth: the fingerprint travels on this URL; never over plain
	// HTTP. register_cluster is also reachable standalone, so re-assert.
	if err := c.requireHTTPS(apiURL, "spec.kubehz.apiUrl"); err != nil {
		return nil
	}

	if cfg.Access == "managed" {
		c.echo("kubehz: access 'managed' — management features activate in the dashboard once the cluster is claimed by a Supporter+ tenant.")
	}

	if c.getenv("KUBEHZ_TOKEN") != "" {
		err := c.directClaim(ctx, cfg, domain, clusterYAML, apiURL)
		if err == nil {
			return nil
		}
		if stop, stopErr := c.registerStop(ctx, err, domain, next); stop {
			return stopErr
		}
		c.warnf("kubehz direct claim failed for %s%s; falling back to the anonymous registration flow", domain, refusedSuffix(err))
	}

	if c.getenv("HCLOUD_TOKEN") != "" {
		err := c.ensureClaimKey(ctx, domain, apiURL)
		if err == nil {
			return nil
		}
		if stop, stopErr := c.registerStop(ctx, err, domain, next); stop {
			return stopErr
		}
		c.warnf("kubehz claim-key registration failed for %s%s; falling back to the legacy fingerprint announce", domain, refusedSuffix(err))
	}

	fingerprint, err := c.SSHFingerprint(ctx, clusterYAML)
	if err != nil {
		c.warnf("Could not extract SSH fingerprint for %s, skipping registration", domain)
		return nil
	}

	body, err := c.registerPost(ctx, apiURL, bearer{},
		c.registerBody(domain, jsonPair{"domain", domain}, jsonPair{"fingerprint", fingerprint}))
	if err != nil {
		if stop, stopErr := c.registerStop(ctx, err, domain, next); stop {
			return stopErr
		}
		c.warnf("kubehz API request failed for %s%s, cluster will continue without kubehz integration", domain, refusedSuffix(err))
		return nil
	}
	v, _ := parseJSON(body)
	clusterID := jstrOr(v, "", "id")
	if clusterID == "" {
		c.warnf("kubehz registration returned no cluster id, cluster will continue without kubehz integration")
		return nil
	}
	// The announce hands out a one-time bind secret; keep it for the deploy.
	// The agent sends it on its register, so the api adopts this row.
	c.persistResponseBindSecret(domain, v)

	c.debugf("Cluster registered with kubehz (pending claim): %s", clusterID)
	// The fingerprint is public (not a secret), so it is safe to print; the
	// Hetzner token is NEVER printed or sent here.
	c.echo("kubehz: cluster '%s' registered (pending). Claim it in the dashboard:", domain)
	c.echo("  fingerprint: %s", fingerprint)
	c.echo("kubehz: preferred — deploy the heartbeat agent, then claim with:")
	c.echo("  lo kubehz claim-code   # prints the code to paste at the dashboard /claim page")
	return nil
}

// errNotRegistered is resolve_cluster_id's rc 2: the registry answered, but
// carries no row for the domain.
var errNotRegistered = errors.New("kubehz: no cluster registered for domain")

// manyClustersError is resolve_cluster_id's rc 3: the registry holds more
// than one cluster for the domain. ids holds the id of each cluster, the
// oldest first, and "" for an id that lo does not take (kindCluster.id).
type manyClustersError struct {
	domain string
	ids    []string
}

func (e *manyClustersError) Error() string {
	return fmt.Sprintf("kubehz: %d clusters registered for %s", len(e.ids), e.domain)
}

// ResolveClusterID ports kubehz::resolve_cluster_id: the platform cluster
// id (cl-<uuid8>) for a domain from the tenant's registry. lo sends the
// exact ?domain= filter of the list route (clusterListURL), and filters
// the rows CLIENT-SIDE too: an older api ignores the filter. The rows go
// oldest-first (the server binds agent identity to the OLDEST active row).
//   - A failed list request, a list that is not JSON, a list that is a
//     part of the clusters (the total of the answer is larger), and one
//     row whose id is not a cluster id: a plain error. The id goes into a
//     URL path (DELETE /api/clusters/<id>), so lo takes only the shape
//     kindCluster.id.
//   - No row for the domain: errNotRegistered.
//   - More than one row: the id of the oldest row (or "") and a
//     *manyClustersError. Deregister, destroy and the node commands stop;
//     assess and re-enroll use the oldest (resolveOldest).
//   - A redirect: ErrHandled. lo follows none (requestNoRedirect) and
//     prints the refusal; each caller stops with no line of its own.
//
// Deregister/destroy branch on the distinction so a lookup FAILURE is
// never reported as "not registered".
// errLookupRedirect is the cluster lookup that got a redirect: lo follows
// none, and ResolveClusterID printed the refusal. It is ErrHandled for
// each caller (errors.Is). Deregister reads it to send nothing more. The
// bash twin: rc 5 of kubehz::resolve_cluster_id.
var errLookupRedirect = fmt.Errorf("kubehz: the cluster lookup got a redirect: %w", ErrHandled)

func (c *Context) ResolveClusterID(ctx context.Context, domain, apiURL string) (string, error) {
	if !c.credentialOK("KUBEHZ_TOKEN") {
		return "", ErrHandled
	}
	res, err := c.requestNoRedirect(ctx, "GET", clusterListURL(apiURL, domain), withBearer(c.getenv("KUBEHZ_TOKEN")), nil)
	switch {
	case err != nil:
		return "", err
	case res.Status/100 == 3:
		c.redirectRefused("GET", "/api/clusters", res)
		return "", errLookupRedirect
	case res.Status >= 400:
		return "", newAPIError(res)
	}
	v, ok := parseJSON(res.Body)
	if !ok {
		return "", errors.New("kubehz: registry list is not JSON")
	}
	// A part of the list cannot tell how many clusters the domain has: an
	// api that ignores ?domain= sends 500 clusters at most.
	if total, n := jnum(jget(v, "meta", "pagination", "total")), len(rows(v)); total > n {
		c.warnf("kubehz: the cluster list shows %d of %d clusters, so lo cannot tell how many clusters %s has.", n, total, domain)
		return "", errors.New("kubehz: the registry list is a part of the clusters")
	}
	rs := domainRows(v, domain)
	ids := make([]string, len(rs))
	for i, r := range rs {
		if id, _ := jget(r, "id").(string); kindCluster.id.MatchString(id) {
			ids[i] = id
		}
	}
	switch {
	case len(ids) == 0:
		return "", errNotRegistered
	case len(ids) > 1:
		return ids[0], &manyClustersError{domain: domain, ids: ids}
	case ids[0] == "":
		c.warnf("kubehz: the cluster of %s in the registry has an id that lo does not take.", domain)
		return "", errors.New("kubehz: the registry row has no cluster id")
	}
	return ids[0], nil
}

// resolveOldest is ResolveClusterID for assess and re-enroll. With more
// than one cluster for the domain, lo warns, names the clusters and uses
// the oldest: the server binds the agent to it. Bash: kubehz::_resolve_oldest.
func (c *Context) resolveOldest(ctx context.Context, domain, apiURL string) (string, error) {
	id, err := c.ResolveClusterID(ctx, domain, apiURL)
	many, ok := errors.AsType[*manyClustersError](err)
	if !ok || id == "" {
		return id, err
	}
	c.warnf("kubehz: your account has %d clusters for %s. lo uses the oldest, %s.", len(many.ids), domain, id)
	c.echoErr("  The server binds the agent to the oldest active cluster of a domain.")
	c.echoClusterIDs(many.ids)
	return id, nil
}

// echoClusterIDs names the clusters of a domain on stderr, the oldest
// first, at most hostedManyShown of them. Bash: kubehz::_cluster_ids_print.
func (c *Context) echoClusterIDs(ids []string) {
	for i, id := range ids {
		if i == hostedManyShown {
			c.echoErr("  - and %d more", len(ids)-hostedManyShown)
			return
		}
		if id == "" {
			c.echoErr("  - a cluster")
			continue
		}
		c.echoErr("  - cluster %s", id)
	}
}

// DeregisterCluster ports kubehz::deregister_cluster: resolve the platform
// id for the domain, DELETE /api/clusters/<id>, then retire the hcloud claim
// key. Returns an error whenever REMOVAL FAILED (lookup error, refused
// delete); an already-absent row is idempotent success.
func (c *Context) DeregisterCluster(ctx context.Context, cfg *Config, domain, clusterYAML string) error {
	apiURL := cfg.APIURL
	var rc error

	// deregister skips validate_config (reachable standalone), so guard each
	// call by its own URL.
	if err := c.requireHTTPS(apiURL, "spec.kubehz.apiUrl"); err != nil || !c.credentialOK("KUBEHZ_TOKEN") {
		rc = ErrHandled
	} else {
		clusterID, err := c.ResolveClusterID(ctx, domain, apiURL)
		many, isMany := errors.AsType[*manyClustersError](err)
		switch {
		case errors.Is(err, errLookupRedirect):
			// The lookup printed the refusal, and nothing more goes out
			// (no delete, no call to the Hetzner Cloud api: the claim key
			// stays).
			return ErrHandled
		case errors.Is(err, ErrHandled):
			rc = ErrHandled
		case errors.Is(err, errNotRegistered):
			c.echo("kubehz: no cluster is registered for %s — nothing to remove on the platform.", domain)
		case isMany:
			c.errorf("kubehz: your account has %d clusters for %s, so lo removed none of the registrations.", len(many.ids), domain)
			c.echoErr("  lo removes a registration only when the account has one cluster for the domain.")
			c.echoClusterIDs(many.ids)
			c.echoErr("  Select the cluster in the dashboard and remove it there.")
			rc = ErrHandled
		case err != nil:
			c.errorf("kubehz: cannot read the cluster registry at %s, so the registration for %s was not removed. Set KUBEHZ_TOKEN to a token of the owning tenant with the read scope and the clusters:write scope, then retry.", apiURL, domain)
			rc = ErrHandled
		default:
			// Status + body captured: a refused delete must surface with the
			// api's own message, not vanish into `curl -f`.
			// A redirect is refused (lo follows none) and ends as a refused
			// delete with the status alone.
			res, err := c.requestNoRedirect(ctx, "DELETE", apiURL+"/api/clusters/"+clusterID, withBearer(c.getenv("KUBEHZ_TOKEN")), nil)
			if err == nil && res.Status/100 == 3 {
				c.redirectRefused("DELETE", "/api/clusters/"+clusterID, res)
			}
			switch {
			case err != nil:
				c.errorf("kubehz: DELETE /api/clusters/%s failed (network) — the registration for %s was not removed. Retry when %s is reachable.", clusterID, domain, apiURL)
				rc = ErrHandled
			case is2xx(res.Status):
				c.echo("kubehz: cluster %s (%s) removed from the platform.", domain, clusterID)
			default:
				// The code only in the shape of a problem code, the message
				// on one line, scrubbed and clipped: both come from the
				// server (newAPIError). One final dot of the message goes:
				// the line puts its own dot after it. A redirect: its body says
				// nothing (no code, no message).
				refused := &apiError{Status: res.Status}
				if res.Status/100 != 3 {
					refused = newAPIError(res)
				}
				c.errorf("kubehz: delete refused for %s (%s): HTTP %d%s%s. The registration was not removed.", domain, clusterID, refused.Status, optSuffix(" ", refused.Code), optSuffix(": ", strings.TrimSuffix(refused.Message, ".")))
				rc = ErrHandled
			}
		}
	}

	// Best-effort: retire the kubehz claim key from the hcloud account. The
	// name mirrors the api's minted convention (kubehz-claim-<domain>). Only
	// a key with this cluster's claimKeyLabel goes; a refused key leaves the
	// result as it is.
	if hcloudToken := c.getenv("HCLOUD_TOKEN"); hcloudToken != "" {
		hcloudAPI := c.hcloudAPIBase()
		if err := c.requireHTTPS(hcloudAPI, "HCLOUD_API_BASE"); err == nil && c.credentialOK("HCLOUD_TOKEN") {
			auth := withBearer(hcloudToken)
			keyID, _, _ := c.findOwnClaimKey(ctx, hcloudAPI, auth, "kubehz-claim-"+domain, domain, "delete")
			if keyID != "" {
				_, _ = c.hcloudFetch(ctx, "DELETE", hcloudAPI, "/v1/ssh_keys/"+keyID, auth, nil)
			}
		}
	}
	return rc
}

// apiMessage is `.data.message // .message // empty` over a body.
func apiMessage(body []byte) string {
	v, ok := parseJSON(body)
	if !ok {
		return ""
	}
	return jstr(jalt("", jget(v, "data", "message"), jget(v, "message")))
}

// apiHelp is `.data.help // .help // empty` over a body.
func apiHelp(body []byte) string {
	v, ok := parseJSON(body)
	if !ok {
		return ""
	}
	return jstr(jalt("", jget(v, "data", "help"), jget(v, "help")))
}

// apiCode is `.data.code // .code // empty` over a body.
func apiCode(body []byte) string {
	v, ok := parseJSON(body)
	if !ok {
		return ""
	}
	return jstr(jalt("", jget(v, "data", "code"), jget(v, "code")))
}

// optSuffix is bash's `${var:+<prefix>${var}}`.
func optSuffix(prefix, val string) string {
	if val == "" {
		return ""
	}
	return prefix + val
}

// jnum reads a JSON number as int (0 for anything else) — the
// `.meta.pagination.total // 0` shape.
func jnum(v any) int {
	if n, ok := v.(json.Number); ok {
		if i, err := n.Int64(); err == nil {
			return int(i)
		}
	}
	return 0
}
