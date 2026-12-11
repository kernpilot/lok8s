# kubehz Platform

lok8s can optionally connect a cluster to [kubehz](https://kubehz.cloud), a
managed-Kubernetes platform for Hetzner. lok8s supports two ways to use it:

- **Self-hosted clusters.** You run the whole cluster on your own Hetzner
  account. The integration gives you dashboard visibility (node status,
  control-plane health, certificate expiry).
- **Hosted control planes.** kubehz runs the control plane. You run only the
  workers, on your own Hetzner account. This needs a kubehz account and an
  [API token](#kubehz-token-claim-at-provision-time) in `KUBEHZ_TOKEN`.
  The quickest start is `lo init cluster <domain> --driver kubehz-hosted`,
  which writes a hosted cluster spec (see [`lo init`](../reference/cli.md#lo-init)).

Sign-up, prices and terms are on [kubehz.cloud](https://kubehz.cloud). For now
kubehz caps the number of open sign-ups. When the cap is full, an invite code
still admits a new account. At sign-up you confirm that kubehz is still in
development. Features and limits can change or break, and there is no service
guarantee (SLA) yet.

::: tip No lock-in
The integration is strictly opt-in. lok8s works fully without kubehz: the
default is no platform contact at all, every kubehz call during provisioning
is non-fatal (a failed registration warns and continues), and
[deregistering](#status-and-deregistration) removes everything. Nothing in
the provisioning or deployment path depends on the platform being reachable.
:::

## `spec.kubehz`

Platform integration is configured per cluster in `cluster.lok8s.yaml`:

```yaml
spec:
  kubehz:
    hosting: self                        # self | hosted | shared
    access: registered                   # none | registered | managed
    agent: cronjob                       # cronjob | operator — which agent beats
    apiUrl: https://api.kubehz.cloud     # required when hosted/shared, or access != none
    connectHcloudToken: false            # opt-in: hand kubehz your HCLOUD_TOKEN (see below)
```

Two independent axes:

| Axis | Values | Meaning |
|------|--------|---------|
| `hosting` | `self` (default) | You provision and own the control plane: the normal lok8s flow. |
| | `hosted` | kubehz runs the control plane in its infrastructure; you run only workers. Requires `apiUrl` and a kubehz account: `lo provision` creates the cluster with your `KUBEHZ_TOKEN`. With `kind: Lo` it additionally requires `spec.runner`. |
| | `shared` | kubehz runs a shared control plane and you get namespaces on it, with nodes you register yourself. In the preview, no other customer uses the control plane that your Spaces run on. Requires `apiUrl` and `kind: Kubehz`. See [Spaces](#spaces). |
| `access` | `none` (default) | No platform contact whatsoever. |
| | `registered` | The in-cluster agent registers the cluster and sends authenticated heartbeats: read-only dashboard visibility. |
| | `managed` | Everything `registered` does, plus kubehz's management features (healing policies, capacity watches, desired-state management) driven from the dashboard. **Subscription-gated (Supporter+)**: the platform enforces the tier once you claim the cluster. Acting is pull-based: the in-cluster agent fetches desired state and applies it locally with the cluster's own credentials; the platform never pushes into your cluster, and per-feature execution switches let you keep acting off. **Acting also needs `agent: operator`**: the default CronJob agent reports, it does not act. Today the platform switches on worker scaling only. It does not switch on self-healing and worker upgrades yet. |

Plus two more keys:

| Key | Default | Meaning |
|-----|---------|---------|
| `agent` | `cronjob` | Which in-cluster agent sends the heartbeats: the bash **CronJob** or the Go **live agent**. Exactly one of them beats. See [Choosing an agent](#choosing-an-agent). |
| `connectHcloudToken` | `false` | When `true` **and** a `KUBEHZ_TOKEN` is set, `lo provision` also stores your `HCLOUD_TOKEN` with the platform (encrypted at rest, used only to manage your clusters) so the dashboard can drive provisioning (worker pools, SSH keys). Without it `lo` uses the token only locally and never sends it. A read-only token gets stored for account-exact pricing but leaves provisioning locked. |

`apiUrl` is required when `hosting` is `hosted` or `shared`, **or** when
`access != none`, and it
must be **HTTPS**: the agent's bearer token travels on this URL, so `lo`
refuses plain-HTTP endpoints outright.

### The hosted control-plane shape

A hosted control plane has no plan and no tier. Its **shape** describes it:

| Value | Range | Default | Meaning |
|-------|-------|---------|---------|
| `spec.controlPlane.replicas` | 1 to 3 | 1 | apiserver replicas. `lo provision` sends this count to the platform. |
| state limit | 1 to 6 GB | 2 GB | How much cluster state the control plane holds. |
| auto-grow step and cap | 1 GB steps, up to 6 GB | 1 GB, 6 GB | The platform raises the limit by one step at 80% use, until the cap. |

The presets in the dashboard (`dev`: one apiserver, `ha`: three) are defaults
only. The platform bills every started hour of what runs. Each unit is capped
at 730 hours a month, so the monthly price on the
[price page](https://kubehz.io/pricing) is the most a unit costs. The state
limit, the step and the cap live in the dashboard.

No usage charge applies to an hour that starts before the later of two dates.
The first date is the billing start that the platform announces: until then,
the launch trial runs. The second date is the end of the first 14 days of your
account. The platform announces the billing start by e-mail to every account
at least 30 days ahead. Until then, the dashboard shows your current use and
what it would cost, but kubehz invoices no usage.

The platform admits a hosted cluster by the shape it asks for. When the pool
cannot hold one more control plane of that shape, `lo provision` stops with
the api's `503 AT_CAPACITY`. The message names what is full and counts it
the way that gate counts: slots in use and free for a shape or for the free
pool, and nodes present against nodes required when a cluster asks for
dedicated hardware. Then it gives the ways out: retry later (with a
suggested wait), pick a smaller shape with fewer apiserver replicas or drop
the option, watch the live capacity, run a self-hosted cluster meanwhile, or
contact support.
`GET <apiUrl>/api/capacity` lists the live capacity per shape without a
token.

### One hosted cluster for one domain

`lo provision` does not create a second hosted cluster for a domain. Before
the create, it reads your cluster list (the list of `lo kubehz cluster
list`) for the domain of `spec.cluster.domain`. lo sends the domain filter
of the api and also compares the domain of each cluster itself.

- **No cluster:** lo creates the cluster.
- **One hosted cluster that lo can use:** lo creates no cluster. It
  downloads the kubeconfig of that cluster to `.kubeconfig/<domain>.yaml`,
  as after a create. So you can run `lo provision` again to get the
  kubeconfig again. lo reads the live status of the cluster first, because
  the list keeps the status of the create. lo uses the cluster when its
  status is `Running`, `Paused` or `Updating`:
  - `Paused`: when `KUBEHZ_TOKEN` has the `clusters:write` scope, the
    download asks kubehz to resume a cluster that it paused because nobody
    used it. A read-only token gets the same file, but the cluster stays
    paused: kubehz does not count that download as activity. kubehz also
    does not resume the cluster of a suspended account, after the lease
    ended or after the contract ended. The status does not show which
    pause it is, so lo names `lo kubehz cluster get <id>`.
  - `Updating`: the kubeconfig stays the same across an update, but
    `kubectl` can fail for a short time until the update ends.
- **One other cluster:** lo stops. It names the id, the hosting and the
  status of the cluster, and the next step. This is a cluster that is not
  hosted, a cluster whose create kubehz still checks, or a cluster with
  one of these statuses:

  | Status | Next step |
  |---|---|
  | `Creating`, `Pending-Capacity` | Run the command again when the status is `Running`. |
  | `Deleting` | After the cluster leaves your cluster list, run the command again. lo then creates a new cluster. |
  | `Failed`, `Error` | Contact support with the cluster id. |
  | status not read | lo could not read the status. Run the command again. |

  Read the cluster with `lo kubehz cluster get <id>` (the command reads
  `KUBEHZ_API_URL`, see [The environment](#the-environment)).
- **More than one cluster:** lo stops and names them. It uses a cluster only
  when the account has one cluster for the domain.

To apply `spec.bootstrap` again on a cluster that you provisioned, run
`lo provision --bootstrap`.

When lo cannot read the list, it stops too and creates no cluster: the api
did not answer, refused the request, sent no list, or sent a part of a
longer list. `KUBEHZ_TOKEN` needs the `read` scope and the `clusters:write`
scope.

A create can get no answer after the request left your machine: the
connection ends, or a gateway in front of the api answers `502`, `503` or
`504`. lo takes such a reply as the answer of a gateway when the first JSON
value of the reply has no problem code. Then kubehz can have made the
cluster. lo reads the list again and names what it shows. If kubehz is
still checking the create, it usually keeps or removes the cluster in about
3 minutes. When its check fails, kubehz tries again about 15 minutes later.
Do not run `lo provision` again before kubehz keeps or removes the cluster.
Then run it again: lo downloads the kubeconfig of a kept cluster, or
creates a new one.

When the api refuses the create, lo prints the HTTP status, the code only in
the form of a problem code, the message of the reply and, on a second line,
its help.

lo prints the message and the help only when the reply is JSON and each is
a string. Each prints on one line, without the characters that a terminal
does not show, and at most 256 characters of it. lo reads only the first
JSON value of the reply.

When the api accepts the create, lo takes the id of the new cluster only
from the first JSON value of the reply, and only in the form of a cluster
id: `cl-` and 1 to 64 ASCII letters, digits or hyphens. Any other reply
stops lo with `kubehz API did not return a cluster ID`, before the wait
and the download.

While kubehz checks a create, it refuses each change of that cluster with
`409 CLUSTER_CREATE_UNCONFIRMED`. A command that changes the cluster (for
example `lo kubehz node join`) then says to wait, not to create the cluster
again, and to run the command again.

## Upgrades and maintenance windows

Two more optional blocks under `spec.kubehz` tell the platform how far it may
upgrade your cluster without being asked, and when that work is allowed to
run:

```yaml
spec:
  kubehz:
    upgrades:
      channel: patch            # none | patch | minor — absent = patch
      defer: window             # window | immediate — absent = window
    maintenanceWindow:
      enabled: true
      daysOfWeek: [Sat]
      startTime: "02:00"        # HH:MM, in the window's timezone
      durationMinutes: 240
      timezone: Europe/Berlin
      exclusions:               # absolute freezes — a date, or a from/to range
        - "2026-12-20/2027-01-06"
```

- **`channel`** is consent, not a schedule: `patch` (the default) allows
  patch releases; `minor` allows minor releases too. `none` disables
  automatic upgrades entirely. **Not recommended**: you forgo automatic
  security patches, and it does not exempt the cluster from the
  end-of-support floor. The platform still upgrades clusters that run
  releases too far behind, regardless of channel.

> **Changed default.** An absent `channel` previously meant "no automatic
> upgrades"; it now means `patch`. A spec without a `channel` receives
> automatic patch upgrades once the platform switches upgrade execution on. Set
> `channel: none` explicitly if you want the old behavior.
- **`defer`** decides when an allowed upgrade starts: `window` (the default)
  waits for the next maintenance window; `immediate` starts as soon as the
  upgrade is available.
- **`maintenanceWindow`** bounds platform-driven work generally, not just
  upgrades. `exclusions` are absolute freezes: nothing platform-driven runs
  inside one, except forced security/EOL upgrades.

How an upgrade lands depends on who owns the machines:

- **Nodes you own** (self-hosted clusters, and machines you registered
  yourself) get upgraded **in place**: the upgrade swaps the kubelet
  underneath the running workloads, and the swap itself does not restart
  them. On the managed tier, the live agent will walk the nodes one at a
  time once the platform switches upgrade execution on.
- **Hosted worker pools** get **replaced, surge-first**: new nodes join on
  the target version before old ones drain and leave. Per-pool tuning (surge
  size and the like) rides the pool definition on the platform side, not this
  file. The platform has the code for this replacement, but no live upgrade
  shows that it works yet.

`lo` checks the shape: the two enums, and that every exclusion is a
`YYYY-MM-DD` date or `from/to` range. Full semantic validation happens where
each block is consumed: for **hosted** clusters and pools, the platform API
validates its own payloads; for **self-hosted** clusters the block is the
declared input for the managed-tier agent's upgrade walk. The agent will
read it locally once the platform switches upgrade execution on. Then the
upgrade behavior of your cluster does not depend on the platform being
reachable. Until then the block is declarative only. `lo` does not catch calendar validity beyond
the shape (a February 30th) today.

## Spaces

`hosting: shared` is the third shape: kubehz runs a shared control plane, you
get namespaces on it, and **you register your own machines** as the nodes your
workloads run on. There is no control plane to provision, so the driver is
thin: `kind: Kubehz`.

Spaces are in **preview**. A rule that starts with "in the preview" on this
page holds while Spaces are in preview, and it can change after that. One of
them: no other customer uses the control plane that your Spaces run on (see
below).

```yaml
# clusters/acme.example.org/cluster.lok8s.yaml
apiVersion: cluster.lok8s.dev/v1beta1
kind: Kubehz
metadata:
  name: acme
spec:
  cluster:
    domain: acme.example.org
  kubehz:
    hosting: shared
    apiUrl: https://api.kubehz.cloud
    space:
      slug: acme          # optional — defaults to the domain's first label
      name: Acme Prod     # optional — defaults to the slug
      nodes:              # optional — one join ticket minted per name
        - worker-1
        - worker-2
      limits:             # optional — omit a number to take the platform's
        nodes: 2          # the node ceiling
        namespaces: 1     # the namespace ceiling
        objectCapKiB: 256 # KiB per Secret/ConfigMap
```

A space is three numbers, and they live under `space.limits`. `nodes` is how
many machines the space takes, `namespaces` is how many namespaces it holds,
and `objectCapKiB` is the size cap for one Secret or ConfigMap in those
namespaces. There is no plan to pick.

**The ceiling on each number belongs to your account, not to `lo`.** It
differs per account: an account without a payment method gets a smaller free
allowance. So the platform is the only place that knows it. `lo` checks
that a value is a whole number of 1 or more and sends it; the platform answers with your account's real ceiling if
you asked for more. A number you leave out is not sent at all, and the
platform applies its own default. Your current ceiling is in the kubehz
dashboard.

`space.limits.nodes` is a count; `space.nodes` is the list of machine names to
mint a ticket for. They are different fields, and a list under
`space.limits.nodes` is refused with both names.

`lo provision` creates the space (or adopts it, if it already exists) and
mints a single-use join ticket for every machine listed under
`space.nodes`. `lo destroy` removes the space.

```bash
lo provision                  # create/adopt the space + mint join tickets
lo kubehz join worker-3       # mint another ticket, any time
lo kubehz status              # space phase, the three numbers, the nodes
lo kubehz node drain --name worker-3   # cordon a node and evict its pods
lo kubehz deregister          # remove the space
```

A few things worth knowing before you reach for it:

- **In the preview, a control plane belongs to one account.** The first Space
  of your account claims a shared control plane for your account for good. No
  other customer gets a Space on it, and a delete of the Space does not free
  it. An account holds at most two of these control planes. While this rule is
  on, no Space moves to another control plane.
- **`KUBEHZ_TOKEN` is required**, not optional as it is elsewhere: a space
  belongs to your account from the moment it exists, so there is no anonymous
  path and no claim step.
- **The join script comes with the ticket.** The platform ships the recipe
  the docs describe (containerd, kubelet, the cluster CA verified against the
  ticket, bootstrap config) and `lo` writes it to a fresh private directory,
  `$TMPDIR/kubehz-join-<random>/kubehz-join-<node>.sh` (0700 over 0600), and
  prints the `scp`/`ssh` line — it runs nothing itself. The file carries the
  ticket: read it, copy it to the machine, run it there as root, delete it
  (and its directory) once the node has joined. The terminal does not repeat
  the ticket; `lo kubehz join <node> --print-token` shows it when you need it
  in the open. Older platforms without the script get the ticket alone, in a
  file of the same private kind,
  `$TMPDIR/kubehz-join-<random>/kubehz-join-<node>.token` (0700 over 0600):
  `lo` prints its path and a pointer to the node-join guide, not the
  ticket. Delete the file and its directory once the node has joined. With
  `--print-token`, `lo` prints the ticket instead and writes no ticket
  file.
- **The three numbers apply when the space is created.** A later
  `lo provision` adopts the space and changes nothing on the platform. An
  edit under `space.limits` therefore gets a note in the output instead of a
  silent no-op. Change the numbers of a live space in the dashboard.
- **A join ticket is minted once**, is bound to one node name, and expires
  quickly. Nothing stores the plaintext outside that one private file: a
  lost ticket gets re-minted, never recovered.
- **The kubeconfig holds no credential.** The control plane is
  platform-operated and is not handed out. `lo provision` writes
  `.kubeconfig/<domain>.yaml`, the kubelogin file the api serves for the
  space: `kubectl --context kubehz-<slug>` signs you in with your kubehz
  account (OIDC) on first use. `lo kubeconfig` prints that path.
- **`spec.bootstrap` does not apply.** The platform baseline (CNI and
  in-cluster DNS) is already running on the shared plane. Not available yet:
  inbound traffic to your apps (no ingress, no LoadBalancer Service, no
  NodePort, no hostPort), certificates for your apps and persistent volumes.
  A space cannot install cluster-scoped things, with one exception: the
  platform API can allow the space CRDs of its own.
- **Machines are yours.** lok8s does not provision them and kubehz does not
  bill for them.
- **A deregistered node can come back.** Deregistering removes the node from
  the space and revokes the open join tickets for its name. It does not revoke
  the client certificate of the node, and the join script makes the kubelet
  start at boot. Thus a machine that keeps
  its kubelet registers again. To remove a node for good, first delete the
  machine. If you keep the machine, run `systemctl disable --now kubelet` on
  it and delete `/etc/kubernetes/bootstrap-kubelet.conf` and
  `/etc/kubernetes/kubelet.conf`. Then deregister the node. Hetzner bills a
  stopped server too: only a deleted server stops the bill.
- **The shard is the upgrade unit.** The platform upgrades the shared
  control plane as a whole, on its own schedule, and retires old versions on
  that schedule too. Your space gets the upgrades of its control plane, and
  there is no opting out. Here `upgrades.channel` is a preference, not
  consent. In the preview no space moves to another control plane, so the
  channel changes nothing yet.

### Cordon, uncordon and drain a node

A space gives you no rights on the nodes of the shared control plane, so
the shared control plane refuses `kubectl cordon` and `kubectl drain`. The
platform does these three operations for you, one node at a time. The
commands need `lo` v0.13.0 or later:

```bash
lo kubehz node cordon --name worker-1     # the scheduler puts no new pods on it
lo kubehz node drain --name worker-1      # cordon it, then evict its pods
lo kubehz node uncordon --name worker-1   # schedulable again
```

| Flag | Command | What it does |
|------|---------|--------------|
| `--name`, `-n` | all three | The node, by the name the space knows. Required. |
| `--space-id` | all three | The space (`sp-…`). Without it, `lo` finds the space of the domain by its slug in your space list. |
| `--domain` | all three | The domain whose space to use. Default: the active domain. |
| `--timeout` | `drain` | How many seconds the platform tries, a whole number from 60 to 3600. Without it, the platform default applies. |
| `--evict-unmanaged` | `drain` | Also evict the pods that no controller recreates (`kubectl drain --force`). Nothing recreates them. The global `--force`/`-f` of `lo` is not this flag: `drain` refuses it. |

- **The change is asynchronous.** The command ends when the platform accepts
  the request, not when the node changes. `lo kubehz status`
  shows each node with `cordoned` while it is unschedulable, then the last
  request and its phase, and the reason when the platform gives one:

  ```
  Nodes:   2/3
    worker-1  Ready  metal  cordoned  drain Blocked: 2 pods have no controller
    worker-2  Ready  hcloud  uncordon Done
  ```

- **One request per node, and the latest wins.** A cordon, an uncordon or a
  drain replaces the pending request of the same node, and the output says
  what it replaced. A cordon or an uncordon cancels a pending drain: the pods
  that the drain did not evict stay on the node. A second drain of the same
  machine keeps the deadline of the first one and its timeout: a new
  `--timeout` has no effect then, and the output says so.
- **A pod that no controller recreates stops a drain.** Without
  `--evict-unmanaged`, the pod stays and the drain waits with the phase
  `Blocked`. Uncordon the node to cancel, or drain again with
  `--evict-unmanaged`.
- **An uncordon removes your cordon only.** A cordon that the platform holds
  (a migration, a node retirement) stays, and the node line still shows
  `cordoned`.
- **A drain does not remove the node.** The node stays in the space and
  holds its slot. Uncordon it to put it back into service. To deregister
  the node, use the dashboard or the api route
  `DELETE /api/spaces/{id}/nodes/{name}`: `lo` has no command for it. First
  delete the machine, or disable its kubelet and delete its kubeconfigs (see
  "A deregistered node can come back" above).
- **The token.** The calls need a `KUBEHZ_TOKEN` with the `clusters:write`
  scope. The slug lookup also reads your space list, which needs the `read`
  scope: with `--space-id`, `lo` sends no list request. From a browser
  session, the platform asks for a fresh two-factor sign-in before a drain.
  An API token is the approval already, so `lo` gets no such prompt. A
  token with a control character (often a CR from a file with CRLF line
  ends) is refused before any request.
- **Spaces only.** A `hosting: hosted` or `self` cluster has its own API
  server, and `lo` refuses the three commands there: use `kubectl cordon`,
  `kubectl uncordon` or `kubectl drain` against that API server.
- **In `lo mcp`, the tier follows the platform's own gate.** A drain evicts
  pods, so `lo_kubehz_node_drain` is a destructive tool: a server offers it
  only with `--allow-destructive`. A cordon and an uncordon move no pod and
  undo each other, so `lo_kubehz_node_cordon` and `lo_kubehz_node_uncordon`
  are idempotent tools in the `--allow-mutating` tier.

Every refusal says whether something changed:

| Refusal | What it means |
|---------|---------------|
| The node has not joined | The space knows the node name, but the platform has not seen the node in the control plane yet. Nothing changed. Wait until `lo kubehz status` shows it `Ready`. |
| The request did not reach the control plane | Nothing changed. Try again shortly. |
| The platform cannot record the request | The platform sends no request it cannot audit. Nothing changed. Try again shortly. |
| The result is unknown | Possibly, the request got to the control plane. Read the phase with `lo kubehz status` before you try again: a drain that you send again can start a new deadline. `lo` also gives this answer, with the cause in brackets, when the answer of the api does not arrive: a gateway answers for the api (HTTP 502, HTTP 504, or HTTP 503 with no code), the connection ends after `lo` sends the request, or a 2xx answer is not the answer of the route. |
| The platform knows no such node | The node name or the space is wrong. Check both with `lo kubehz status`. |

### Limits, and whose problem each one is

A space runs inside four independent budgets. Two of them answer with the
same code (`403 QUOTA_EXCEEDED`), and the message tells them apart:

- **Your space's own three numbers**: `limits.nodes`, `limits.namespaces`
  and `limits.objectCapKiB`. Exceeding one answers `403 QUOTA_EXCEEDED` and
  names the limit. Fix: remove something, or raise the limit in the
  dashboard. The numbers in the spec apply when the space is created, so
  raising one there does nothing to a space that already exists.
- **What your account allows**: the ceiling on each of the three numbers.
  Without a payment method it is a free allowance, and a request above it
  answers `403 SPACE_LIMITS_ABOVE_FREE` (add a payment method, or lower the
  values). With one, it is the shared maximum, and a request above it answers
  `400 SPACE_LIMITS_ABOVE_SHARED`: such a cluster needs its own control plane
  (`hosting: hosted`). A request that still carries a plan answers `400
  SPACE_PLAN_RETIRED`: remove `spec.kubehz.space.plan` and use
  `spec.kubehz.space.limits`. Each refusal names the account's real ceiling,
  and `lo` prints that message together with the values it sent. The current
  ceiling is in the kubehz dashboard.
- **The control planes your account holds** (preview): at most two. A new
  Space goes on a control plane that your account holds, or claims a new one.
  When that would be a third one, the create answers `403 QUOTA_EXCEEDED` with
  the count. A delete does not give a control plane back, but a Space that you
  delete frees room on its control plane for your next Space. Retry when one
  of yours has room again, or contact support.
- **The platform's capacity**: how much a shared control plane can carry.
  When the platform is the limit you get `409 SHARD_AT_CAPACITY` (a node
  join the current plane genuinely cannot take) or `409 NO_SHARD_AVAILABLE`
  (a space create with nowhere to land). Both say so explicitly: *"this is a
  platform capacity limit, not an account limit"*. A larger account does not
  change them, and nothing you delete will either.

The platform manages its own headroom (it adds shared planes as they fill),
so the 409s are expected to be rare and transient. Retry later, and if one
persists, that is a support ticket, not a configuration hunt.

The platform docs cover joining a node (requirements, the recommended host
firewall, the bare-metal lane):
[kubehz docs → Spaces](https://kubehz.io/docs/spaces/).

::: tip Still no lock-in
A space is the one shape where the control plane is not yours. Everything
else in lok8s keeps working without kubehz. To leave a space, copy your
manifests and data to a cluster of your own (`hosting: hosted` or `self`).
There is no automatic move.
:::

## Bootstrap addons on hosted clusters

Your spec's `bootstrap` section applies to a **hosted** cluster too: after
`lo provision` has the control plane running and the kubeconfig downloaded,
lok8s applies the same bootstrap DAG a self-hosted cluster gets: your
gateway, sso-gate, cert-manager, whatever you declared. A few
hosted-specific rules:

- **`cilium` and `ccm` are platform-owned** and always skipped (matched on
  the addon directory, so a `name:`-renamed entry skips too): the hosting
  platform manages the CNI as a system application and runs the cloud
  integration on its side (kubehz, for one, ships its hosted CNI with
  WireGuard encryption on by default: a platform property, not something
  this skip configures). Declaring them is harmless; bootstrapping your
  own copy would fight the platform for the datapath, so `lo` refuses on
  your behalf.
- **You need working kubectl access**: the default hosted kubeconfig is
  OIDC (kubelogin + a browser sign-in). Headless/CI runs without it get a
  clear notice and a skipped bootstrap. Install the kubelogin
  plugin and re-run `lo provision` or `lo bootstrap` interactively.
- **Workers first**: a control plane with no Ready workers can't run addon
  workloads, and `wait:`-gated entries would hang, so `lo` skips the
  bootstrap with a notice and you re-run once workers have joined. The
  apply is idempotent.

## Nodes you bring (static pools)

On a `hosting: hosted` cluster, kubehz normally provisions the workers for
you on your own Hetzner account. A **static pool** is the other option: a
worker pool whose machines are yours (bare metal, a second cloud, a virtual
machine that already runs). Nothing provisions them and nothing rotates them.
You install a kubelet, run one join command, and the node appears in your
cluster next to the pools kubehz manages. One cluster can hold both kinds.

Declare the pool with `kind: static` in the dashboard, then work from the
machine itself:

```bash
lo kubehz node join --pool metal      # mint a ticket and join THIS machine
lo kubehz node status                 # the nodes you brought, and the slot count
lo kubehz node remove --name box-1    # take a node out and free its slot
```

::: tip Cluster-level commands are unchanged
`lo kubehz join` mints a join ticket for a **Space** (`hosting: shared`), and
`lo kubehz deregister` removes a whole cluster. The `node` group is the
node-level surface, so a verb never touches more than its name says.
:::

### `lo kubehz node join`

Run it **as root on the machine you are adding**. It mints a join ticket from
the platform, then joins with the `kubeadm join` line the platform composes.
The platform composes that line because the join address and the CA
fingerprints are properties of a control plane you do not run.

| Flag | Default | Meaning |
|------|---------|---------|
| `--pool` | the one pool this cluster's nodes share | The `kind: static` pool to join. Name it for the first node of a pool, or when the cluster holds more than one. |
| `--name` | this machine's short hostname, lowercased | The node name. A DNS label: lowercase letters, digits and dashes. |
| `--cluster-id` | the active domain's cluster | The platform cluster id (`cl-…`). Set it to reach a cluster your local specs do not describe. Set it also when your account has more than one cluster for the domain. |
| `--node-ip` | (none) | The address other nodes reach this machine on. Add it when the machine's default-route address is not the one the cluster can dial. |
| `--kubelet-version` | read from this machine | The kubelet version to declare. The platform refuses a version more than two minors behind the control plane. |
| `--print-only` | off | Mint the ticket, print the command, and run nothing. |

The command refuses before it mints anything, so a refusal costs no ticket,
when:

- `--node-ip` is not one IP address, or an IPv4 and an IPv6 address with a
  comma between them.
- `--print-only` and `--node-ip` are both set. `kubeadm join` has no
  `--node-ip` flag. Without `--print-only`, the join configuration sets the
  node IP of the kubelet.
- `kubeadm` is absent, or the shell is not root (not checked with
  `--print-only`).
- `kubeadm version -o short` reports a version older than 1.22, or an answer
  the command cannot read (not checked with `--print-only`).
- A part of the temp dir path fails the owner check (not checked with
  `--print-only`). The path is `TMPDIR` (else `/tmp`) with each symlink
  resolved. Each part, from `/` down, must belong to root or to you, and
  must not be writable by its group or by others unless it has the sticky
  bit. Thus `/tmp` (root, mode 1777) passes, and so does a directory of
  yours of mode 0755 or 0700. A directory of yours of mode 0775 fails, and
  so does a directory of another user. In a user namespace that does not
  map your uid, a part of yours fails too: the command cannot prove that
  it is yours.

Use `--print-only` to mint on one machine and join on another.

**The bootstrap token stays off argv.** The command reads the line into a
kubeadm join configuration (`v1beta3` for kubeadm 1.22 to 1.30, `v1beta4`
from 1.31). It writes the configuration to a file of mode 0600 in a new
directory of mode 0700 under `TMPDIR`, and runs
`kubeadm join --config <file>`. It removes the file and the directory after the join, after a
failure, and after Ctrl-C, SIGTERM or SIGHUP. On a signal it stops
`kubeadm` first: it signals `kubeadm`, waits at most 10 seconds, then
kills it. A second Ctrl-C, SIGTERM or SIGHUP does not end the command
sooner: the stop and the removal finish first. Only SIGKILL ends the
command at once, and then the file and the directory stay. If the removal
fails, the command names the directory. Delete that directory: it holds
the token until the ticket expires.

After a signal, the command exits with 128 plus the signal number (130 for
Ctrl-C). If `kubeadm join` ended with 0 all the same, the command says
that the node joined. Otherwise it says that the ticket holds a node slot
for about ten minutes, and prints the command that frees it. A signal
during the mint gets the same note: the platform may have minted the
ticket. The mint request ends within 150 seconds (30 seconds for the
connect), also when the platform does not answer.

After the mint, the command joins only with a line it can read:
`kubeadm join <host>:<port>`, exactly one `--token`, at least one
`--discovery-token-ca-cert-hash sha256:<64 hex digits>`, and an optional
`--node-name`. Any other word, flag or control character stops the join,
with or without `--print-only`. The error names the position of the word,
never the word, because a word can hold a token. A refusal after the mint
holds a node slot, and the error prints the command that frees it.

::: warning `--print-only` prints the bootstrap token
The printed `kubeadm join` line holds the token. When you run it, the token
is on the argv of `kubeadm`, where other users of that machine can read it.
The token is valid for ten minutes and for one join.
:::

::: warning Re-run with `sudo -E`, not plain `sudo`
`kubeadm join` must run as root, but the join reads `KUBEHZ_TOKEN` and the
`PATH_*` lo environment first. Plain `sudo` starts a clean environment and
drops both, so the mint would fail to authenticate. Use `sudo -E lo kubehz node
join …` to carry your environment through, or mint with `--print-only` as your
own user and run the printed `kubeadm join` line under root separately.
:::

**Requirements on the machine:** a container runtime, plus `kubelet`,
`kubeadm` and `kubectl` from a supported Kubernetes release. The machine must
reach the join endpoint on TCP 6443 and the node tunnel on TCP 8088. A machine
behind NAT or CGNAT cannot join: the other nodes must reach it on its own
address. When the default route of the machine has another address than its
public one, set `--node-ip` to the public address.

**The ticket is a credential.** It is bound to one node name and to ten
minutes, it works once, and its plaintext exists only in that one response:
a lost ticket gets minted again, never recovered. A second mint for the same
name revokes the first.

### `lo kubehz node status`

Lists the nodes you brought, with the slot count against the cluster's
static-node limit:

```
Cluster: cl-1234abcd (acme.example.org)
Nodes:   2/20

  NAME                     POOL             STATUS     JOINED
  box-1                    metal            Ready      2026-08-30T10:00:00Z
  box-2                    metal            Joining    -
```

This does not list nodes in kubehz-provisioned pools: those appear as pool
counts on the cluster itself. A warning appears while the control plane has
published no join address: the platform refuses a mint until it does.

### `lo kubehz node remove`

Removes one node from the cluster and frees its slot at once. The platform
cordons the node, then deletes it from your cluster.

Removal takes the **membership**, never the hardware. The removal does not
evict pods on the machine first, because the machine is yours and asking for it back is not
a reason for the platform to move your workloads. Drain the node yourself when
you want a clean handover. (`lo kubehz node drain` is for the nodes of a Space;
on a hosted cluster, use `kubectl drain`). Run `kubeadm reset` on the machine before you join
it anywhere again.

::: warning A dark node still holds its slot
A node that stops reporting keeps its slot until you remove it. The platform
notifies you, and removes an unacknowledged dark node after 30 days. Use
`lo kubehz node remove` when you already know the machine is gone.
:::

When the platform cannot finish a removal, the command fails with `HTTP 503`
and tells you when to run it again: in seconds, when the platform sends a
wait. When the platform does not know if the removal happened, the command
tells you to read the node list first. Run `lo kubehz node status`, and
remove the node again only when it is still there.

A join or a removal can also fail with `HTTP 503` while the platform is
busy with other join changes: of your account, or of all accounts together.
The command then tells you when to run it again.

### When a join is refused

Every refusal names what to do next. The four you are most likely to meet:

| Refusal | What it means |
|---------|---------------|
| Static pools not enabled | The feature rolls out account by account. Ask kubehz support to enable it. |
| The kubelet is too old | A node must run a kubelet no more than two minor versions below the control plane. Upgrade the kubelet. |
| No free slot | The cluster is at its static-node limit. Remove a node you no longer use, or ask support to raise the limit. |
| No join address yet | The control plane publishes its join address and CA fingerprints after the cluster declares its first `kind: static` pool. Check `lo kubehz node status`, then try again. |

A join can also fail with `HTTP 503` when the platform did not mint the
join ticket, or when it does not know if it kept the ticket. In the second
case, a ticket for the node can exist, but the command did not get it. That
ticket holds a node slot for about ten minutes. The next join with the same
node name revokes it, and `lo kubehz node remove` frees the slot at once.
In both cases the command tells you when to run it again.

## Registration

When `access` is `registered` or `managed`, the cluster registers itself
**from inside the cluster**: the heartbeat agent
([below](#the-heartbeat-agent)) owns this. On its first run the agent generates
two 256-bit secrets locally and announces only their SHA-256 hashes to
`POST /api/clusters/agent-register`:

| Secret | Key in `kubehz-agent` | Role |
|--------|-----------------------|------|
| **agent-token** `A` | `agent-token` | The live credential every heartbeat authenticates with (`Authorization: Bearer A`). It **never** leaves the cluster and is **never** printed by any command. |
| **claim-code** `C`  | `claim-code`  | A one-time proof you paste into the dashboard to claim the cluster. |

The platform stores only `sha256(A)` and `sha256(C)`: it can never push a
credential into your cluster, and a database leak yields no usable secret. The
deploy creates the Secret empty, and the agent generates the secrets **once**
and never rotates them. Re-applying the manifests is a no-op: the manifest of
the Secret has no data, so `kubectl apply` keeps the values. Registration is
**provider-agnostic**: no SSH key, no hcloud token, nothing Hetzner-specific.

::: details `lo kubehz register`: the claim key
`lo provision` also registers the cluster from your machine, before the agent
is deployed. `lo kubehz register` does the same on its own. Both post to
`/api/clusters/register`. What lo sends depends on the tokens in your shell:

- **`HCLOUD_TOKEN` (the usual path for a self-hosted cluster at Hetzner).**
  lo uploads the claim key `kubehz-claim-<domain>` to your Hetzner Cloud
  project. The fingerprint of that key is the one-time claim ticket: paste it
  on the **SSH fingerprint** tab of the dashboard **Claim** page. From CI,
  claim with the claim code instead, because the runner does not keep the bind
  secret. See
  [Claiming a registered cluster](./deployment.md#claiming-a-registered-cluster).
- **`KUBEHZ_TOKEN`.** lo registers the cluster directly in your account. See
  [claim at provision time](#kubehz-token-claim-at-provision-time). When both
  tokens are set, lo tries this one first.
- **No token, or both other ways failed (`KubeOne` and `Capi`).** lo announces
  the cluster domain and the MD5 fingerprint of an SSH public key. Anyone can
  compute that fingerprint, so it proves nothing, and the dashboard does not
  accept it as a claim ticket. Claim such a cluster with the claim code
  ([below](#claiming)).

If the API is unreachable, lo prints a warning and the provisioning continues.
:::

::: details When the platform is busy: 503 or 429
The platform can refuse a registration for a short time. Then it answers
`503` or `429` with a `Retry-After` header and a code, for example
`REGISTRATION_UNAVAILABLE` or `RATE_LIMITED`. This applies to all three
register modes: the direct claim with `KUBEHZ_TOKEN`, the claim key with
`HCLOUD_TOKEN`, and the fingerprint announce.

- lo waits for the time in `Retry-After` and tries again. One register call
  tries at most 3 times, and one wait is at most 60 seconds. So one call
  waits at most 2 minutes.
- Ctrl-C stops the wait at once.
- If the platform still refuses after the third try, lo stops with an
  error. The error names the code and the command to run when the platform
  is available again. lo does not try the next register mode, because the
  platform gives the same answer to all of them.
- The command in the error depends on where the registration ran:
  - After `lo kubehz register`, run `lo kubehz register` again.
  - After `lo provision`, run `lo provision --bootstrap`. The error stops
    the provision after the infrastructure is up and before the bootstrap,
    and the provision exits with status 1. The cluster runs, but it has no
    `spec.bootstrap` addons and no platform registration. `lo provision
    --bootstrap` registers the cluster and then applies the bootstrap. It
    does not provision the infrastructure again.
- lo does not try a `503` without `Retry-After` again, because the answer
  gives no time to wait. The registration then continues the same way as
  when the API does not answer. The warning names the status, for example
  `(HTTP 503)`.
- The 2-minute limit applies to each register call. If a call gets two
  refusals with `Retry-After` and then a different refusal, lo tries the
  next mode, and that mode can wait again. In that rare case, the waits of
  the three modes add up to at most 6 minutes.
:::

::: details The claim key in a shared Hetzner project
With `HCLOUD_TOKEN`, the claim key mode uploads the public key that the
platform mints into your Hetzner Cloud project as `kubehz-claim-<domain>`.
lo gives the key the label `lok8s.dev/kubehz-claim`. Its value is the first
32 hex characters of the SHA-256 of the domain. The value comes from the
domain exactly as you give it, so another spelling of the domain (letter
case, for example) gives another value. lo then refuses the key; it never
deletes the wrong one.

- The next `lo kubehz register` replaces the key in Hetzner, because the
  platform mints a new one each time. The ticket of the earlier key stops
  working only when that register sends the current bind secret of the
  earlier registration while it is still pending (see the next section).
  `lo kubehz deregister` deletes the key.
- Both commands act only on a key with this label and this value. A Hetzner
  project can be shared, so a key of the same name that a person or another
  cluster made stays. lo prints a warning that names the key. The register
  then continues with the fingerprint announce.
- An older lo uploaded the key without the label. lo cannot tell that key
  from a key that a person made, so it does not replace or delete it. If an
  older lo made the key for this cluster, delete it in the Hetzner Console
  (**Security → SSH keys**), then run `lo kubehz register` again. That
  register uploads a new key. The fingerprint of the old key stops working
  only when that register sends the current bind secret of the old
  registration while it is still pending (see the next section).
:::

::: details The claim ticket on a terminal and on a pipe
The fingerprint of the claim key is the one-time claim ticket. lo prints it
only with `--print-token`, or when stdout is a terminal and the run is not a
CI run. A CI run is a nonempty `LOK8S_NONINTERACTIVE` (any value, `false`
too), or a nonempty `CI` that is not exactly `false` (so `CI=0` and
`CI=FALSE` make a CI run too). This applies to `lo kubehz register` and
to the register step of `lo provision` and `lo up`. `lo recover` passes no
`--print-token` to its register step, so the same rule applies there. When
lo prints the ticket, the last lines of the claim key mode are:

```text
  curl -X POST <api>/api/claims/verify -H 'Authorization: Bearer <khzt_ token (clusters:write)>' \
       -H 'Content-Type: application/json' -d '{"fingerprint":"<ticket>"}'
  fingerprint: <ticket>   (also visible in Hetzner Console -> Security -> SSH keys)
```

In all other cases (a pipe, a file, the log of a CI job, or a terminal in
a CI run), lo prints a placeholder in place of the ticket:

```text
  curl -X POST <api>/api/claims/verify -H 'Authorization: Bearer <khzt_ token (clusters:write)>' \
       -H 'Content-Type: application/json' -d '{"fingerprint":"<hidden: one-time claim ticket>"}'
  fingerprint: <hidden: one-time claim ticket>   (in Hetzner Console -> Security -> SSH keys, key 'kubehz-claim-<domain>'; 'lo kubehz register --domain <domain> --print-token' registers again and shows a new ticket)
```

- Read the ticket in the Hetzner Console (**Security → SSH keys**, the key
  `kubehz-claim-<domain>`).
- Or run `lo kubehz register --domain <domain> --print-token`. Then lo
  prints the ticket on any stdout, also in a CI run. Use the flag only where
  the output stays private: not in a CI job and not in a shared log. The
  re-run registers again, so it replaces the claim key and prints a new
  ticket. The ticket of the earlier key stops working only when that
  register sends the current bind secret of the earlier registration while
  it is still pending (see the next section).
- A terminal is not a private place: a terminal recording, the scrollback
  and a program that reads the pty keep what lo prints.
- In the bash implementation, these functions stop a shell trace
  (`set -x`), `set -a` and a DEBUG, RETURN or ERR trap of the caller until
  they return: `kubehz::register_cluster`, `kubehz::deregister_cluster`,
  `kubehz::ensure_claim_key`, `kubehz::direct_claim`,
  `kubehz::claim_key_own` and `kubehz::re-enroll`. So the trace does not
  show the ticket, the tokens or the answers of the platform in them. A
  trace of other code, before or after these functions, is not covered.
- These functions and their helpers `kubehz::register_post` and
  `kubehz::persist_bind_secret` declare the locals that hold the ticket,
  a token, the bind secret or an answer of the platform with `local +x`.
  So a child process (`curl`, `jq`, `mkdir`, `rm`) does not get these
  values in its environment, also when the caller exported a name with
  the same spelling. Other names and other functions are not covered.
- `lo kubehz re-enroll` prints the code and the message of a refusal.
  lo prints a code only in the form of a problem code. It prints the
  message on one line: each line break becomes a space. It removes the
  characters that a terminal does not show from the message, and it keeps
  at most 256 characters of it. The other text is as the platform sent it.
- The Go `lo mcp` does not offer `--print-token` to an agent. The bash
  `lo mcp` (argsh) offers it, because argsh cannot remove one flag from
  its MCP tools. So an MCP client of the bash server can get the live
  ticket in its tool result.
:::

::: details Claim before you deploy: the bind secret
The pre-agent announce also hands back a one-time **bind secret**.
`lo kubehz register` stores it at `clusters/<domain>/.kubehz-bind` (mode
0600). `lo kubehz deploy` stages it into the cluster, and the agent presents
it on its first `agent-register`. The platform then adopts the announced row
(the row that `lo kubehz register` created), wherever it sits by then. The
row can still be pending, or already claimed in the dashboard. Either way
the agent binds there instead of making a second row, so a cluster you
claim before the agent deploys still shows its own heartbeats.

The secret proves only that the operator who deploys is the operator who
announced. It rotates on each re-announce that sends the current secret, and
is spent on the first adoption. It is a credential: keep `.kubehz-bind` out
of version control.

A re-run of `lo kubehz register` sends the stored secret. It counts only when
it is the current secret of the record: an older secret counts as no secret.
With the fingerprint announce and the current secret, the platform keeps the
same cluster record and sends a new secret, which lo stores. With a claim key,
the current secret keeps the same record only when that record can still
rotate: it is a pending claim-key record that is not deleted and not claimed,
that the heartbeat agent has not taken over, and that still shows the cluster
as being created. Then the re-run rotates the claim ticket: the record gets
the fingerprint of the new key and a new secret, and the earlier ticket stops
working. Otherwise the re-run counts as a re-run without the current secret
(see below). The file holds the bind secret as lo received it: 64 lowercase
hex characters, or `khzb_` and 64 lowercase hex characters. lo accepts both
forms, and only from a readable file with nothing else in it. It never puts
the value on a command line. lo checks the value in a register answer by the
same rule. It does not store a value of another form: it warns, and the file
stays as it is.

A re-run without the current secret (on another machine, in CI, where the
runner does not keep the file, or with an older file) does not change the
earlier record. With a claim key, a re-run that registers with success adds
a new pending record with its own ticket and bind secret. At registration,
the platform refuses a new pending record when the domain already has five;
that is a check at registration time, not a hard limit. The earlier ticket
keeps working until someone claims it, or until the cleanup removes its
record: by default when the record is older than about 14 days and has had
no heartbeat for that time (the kubehz deployment can change this). The
cleanup can run late; it is not a promised time at which the ticket stops
working. With the fingerprint announce, the platform returns the same record
and no new secret.

The platform does not adopt the announced row by its domain alone. An agent
that has no binding yet and registers without the secret gets a separate
pending row, and the announced row gets no heartbeats. So no agent pod may
run between the CronJob apply and the Secret apply. `lo kubehz deploy` does
these steps in this order, in both modes:

1. In the operator mode only, the preflight: the deploy applies the
   namespace `kubehz-system` and does a server-side dry run of the Secret
   apply. If the preflight fails, the deploy stops before the CronJob apply.
2. The deploy applies the agent CronJob with `spec.suspend: true`. A
   suspended CronJob starts no new Jobs.
3. The deploy deletes the Jobs of the CronJob
   (`-l app=kubehz-heartbeat,app.kubernetes.io/name=kubehz-agent`).
4. The deploy waits until the pods with these labels have ended
   (`KUBEHZ_AGENT_JOBS_DRAIN_SECONDS`, default 130 s). After the Job delete,
   a pod ends within about 30 s (its grace period), unless its node does not
   answer.
5. The deploy stages the secret: it applies the namespace, then the Secret
   `kubehz-agent-bind` with a server-side apply. It reads `.kubehz-bind` once
   and stages the bytes that it checked.
6. The deploy sets `spec.suspend` to `false`. If a schedule time went by
   while the CronJob was suspended, the CronJob starts a Job at once (it has
   no `startingDeadlineSeconds`), in the operator mode at the same time as
   the identity bootstrap Job of step 7.
7. In the operator mode, the deploy then runs the identity bootstrap Job and
   applies the live agent.

The kubeconfig needs `list` and `delete` on Jobs (a delete by label lists the
Jobs first), `list` on Pods and `patch` on CronJobs in `kubehz-system`. For
the Secret it needs `patch` on Secrets in `kubehz-system`, and `create` when
the Secret is new. It does not need `delete` on Secrets.

- If a step from 2 to 6 fails, the deploy stops. The CronJob can stay
  suspended, so heartbeats can stop until the deploy runs again. The error
  says what the step can have changed.
- An interrupt (Ctrl-C, or a TERM signal) from step 2 to 6 stops the deploy
  with exit code 130 (143 for a TERM). The deploy prints one line: the
  CronJob can stay suspended. Run `lo kubehz deploy` again to end the
  suspend.
- If the pods do not end in time, the deploy stops with exit code 1 and does
  not delete them. The error names the pods. The CronJob stays suspended,
  which is the safe state: a suspended CronJob starts no Job. A pod on a node
  that does not answer stays `Terminating`. Find the node of each pod with
  `kubectl -n kubehz-system get pods -l app=kubehz-heartbeat,app.kubernetes.io/name=kubehz-agent -o wide`.
  If the node is gone, delete the pod with
  `kubectl -n kubehz-system delete pod <name> --force --grace-period=0`.
  Then run `lo kubehz deploy` again.
- If `.kubehz-bind` is missing (for example, `lo kubehz register` ran on
  another machine) or holds no valid secret, the deploy warns and continues
  without the secret: it skips step 5 only. A Secret `kubehz-agent-bind` from
  an earlier deploy stays as it is. The agent can then register a separate
  pending row if it has no binding and no staged value yet.
- The deploy owns `spec.suspend`. If you suspended the CronJob by hand, the
  next deploy sets it back to `false`.
- An apply of the agent manifests without `lo kubehz deploy` leaves the
  CronJob suspended.

To deploy without the secret on purpose, remove `.kubehz-bind` and the
Secret:

```bash
kubectl -n kubehz-system delete secret kubehz-agent-bind --ignore-not-found
```

A pod that runs at that time keeps the value in its environment until it
ends. An agent that has no binding yet then registers a separate pending
row. Claim that row with the code from `lo kubehz claim-code`. The announced
row gets no heartbeats.

**Upgrade order for the `khzb_` form.** The platform can hand out the bind
secret as `khzb_` and 64 lowercase hex characters. An older lo and an older
agent CronJob accept only 64 lowercase hex characters, so they do not send a
value of the new form. An older `lo kubehz register` does not send it, an
older `lo kubehz deploy` warns and does not stage it, and an older CronJob
leaves it out of its register. An agent that is not bound yet then registers
a separate pending row. Claim that row with the code from
`lo kubehz claim-code`. So, before the platform hands out the new form:

1. Upgrade lok8s: the `lo` binary and, for a bash install, the synced tree.
2. Run `lo kubehz deploy` again on each cluster. The deploy applies the new
   agent CronJob, which accepts both forms.

A deploy that does not stage the secret keeps an existing Secret
`kubehz-agent-bind` as it is.

If the deploy stopped with the CronJob suspended, fix the cause that the
error names, then run `lo kubehz deploy` again. The next deploy deletes the
Jobs, waits for their pods, stages the secret and ends the suspend. To see
the state:

```bash
kubectl -n kubehz-system get cronjob kubehz-heartbeat   # SUSPEND
```

An agent that registered a separate pending row before the upgrade stays on
that row: lo has no command that moves it to the announced row. Claim that
row with the code from `lo kubehz claim-code`.
:::

## Claiming

Claiming attaches a registered cluster to your account. It is
**provider-agnostic and needs no hcloud token**: you prove ownership when you
read a one-time code out of the cluster (which only its operator can do) and
paste it into the dashboard while signed in.

1. **Deploy the heartbeat agent** ([below](#the-heartbeat-agent)). On its first
   run it registers the cluster and generates the claim code.

2. **Read the claim code** with your kubeconfig pointed at the cluster:

   ```bash
   lo kubehz claim-code
   ```

   It prints the code (`khzc_…`) plus a paste hint. The equivalent raw command
   is:

   ```bash
   kubectl -n kubehz-system get secret kubehz-agent \
     -o jsonpath='{.data.claim-code}' | base64 -d
   ```

3. **Paste it** on the **One-time code** tab of the dashboard **Claim** page
   while signed in. The platform attributes the cluster to your account and
   consumes the code (single-use).

In this flow, the claim code is the *only* secret that transits your browser,
and only once. The **agent-token** (the credential that authenticates
heartbeats) never leaves the cluster, and no command prints it, `lo kubehz
claim-code` included.

The dashboard can also start the claim. Then it mints a claim nonce
(`khzn_…`), and the nonce is the secret that transits your browser. The
agent-token stays in the cluster in this flow too. `lo kubehz claim` places
the nonce for the agent, and the next heartbeat (within 5 minutes) echoes it
to the platform. Give the nonce on stdin, so that it is not on the command
line or in the shell history:

```bash
lo kubehz claim --nonce - < nonce.txt
```

`--nonce -` reads one line. `lo` removes the white space at its start and at
its end (also the CR of a file with CRLF line ends), then checks its shape.

## Choosing an agent

Dashboard visibility comes from an in-cluster agent. lok8s ships two, and
`spec.kubehz.agent` picks which one sends the heartbeats:

| | `cronjob` (default) | `operator` |
|---|---|---|
| Workload | CronJob `kubehz-heartbeat` | Deployment `kubehz-live-agent` |
| What it is | A shell script in a stock `alpine/k8s` image | The Go agent from the public [kubehz-agent](https://github.com/kernpilot/kubehz-agent) repo |
| Cadence | Every 5 minutes | Within seconds of a change, and at least every minute |
| Reports | Node status, control-plane component health, certificate expiry, the 24 h [assessment](#assessment-and-handover) | Node status with capacity and instance type, control-plane component health, certificate expiry, pod counts by phase, warning events, machine-controller failures, your addon inventory |
| Can act | No | Yes: worker scaling, when the platform authorizes it. The platform does not switch on self-healing and worker upgrades yet |
| Costs | ~50 m CPU for a few seconds every 5 minutes | ~25 m CPU and 64 Mi resident, always on |

Deploy either one with:

```bash
lo use my-cluster.example.com   # point the kubeconfig at the cluster
lo kubehz deploy                # applies the agent your spec names
lo kubehz deploy --dry-run      # print the manifests instead
```

Change `spec.kubehz.agent` and re-run `lo kubehz deploy` to switch. The command
applies the agent you named and stops the other one, differently in each
direction. Switching to `operator` **keeps** the CronJob and silences it: it
still bootstraps and enrolls the identity Secret, and it reads the
`KUBEHZ_HEARTBEAT_OWNER` marker before every beat. Switching to `cronjob`
**deletes** the live agent's Deployment, because the Go agent reads no marker
and beats whenever it runs.

::: warning Exactly one agent may beat
The platform keeps the **latest** heartbeat and nothing older. The two agents
report different fields, so if both beat, each one erases what the other
reported: your live view would empty itself every five minutes.

You do not have to police this as long as you switch with `lo kubehz deploy`.
`spec.kubehz.agent` holds one value, so a spec cannot ask for both; the command
applies, silences and deletes in an order that leaves no gap in either
direction, and it stops rather than continues if any step fails; and the
cluster itself carries the decision as `KUBEHZ_HEARTBEAT_OWNER` in the
`kubehz-agent-config` ConfigMap, which the CronJob reads before every beat.

That marker is a **one-way** interlock, and it is worth knowing which way. It
can silence the CronJob lok8s ships: that manifest reads the marker before
every beat, so applying it by hand while the live agent owns the heartbeat
starts no second producer. A CronJob you write yourself reads nothing and
beats. It cannot silence the live agent either: the Go agent has no
equivalent switch and beats whenever it runs, so what stops it is removing its
Deployment, which is exactly what `lo kubehz deploy` does before it re-arms
the CronJob. Apply the live agent's Deployment by hand while the marker says
`cronjob` and you *will* have two producers. Let the command do the switching.
:::

### What the live agent gives you

With `agent: operator`, and once you [claim](#claiming) the cluster:

- **Live view.** Node capacity and instance type, pod counts by phase, recent
  warning events, and machine-controller provisioning failures, pushed within
  seconds of a change. Pod *names* and namespaces stay in your cluster unless
  you opt in.
- **Addon updates in `kubectl`.** The agent reports your lok8s
  [ClusterInventory](./inventory.md) and writes the platform's answer back onto
  it, so `kubectl get clusterinventory cluster -o yaml` shows which addons have
  a newer version. No dashboard needed.
- **Worker scaling, self-healing and worker upgrades**, when **all** of these
  hold: your `access` is `managed`, your tenant tier allows acting
  (Supporter+), and the platform has the feature switched on. Today the
  platform switches on worker scaling only. The agent asks
  the platform what it should do and obeys the answer. Nothing local turns
  acting on (there is no flag for it), and without `access: managed` the
  platform grants no acting permission at all.

Acting always runs with **your** cluster's own credentials. kubehz holds no
credential for your cluster and cannot connect into it; the agent pulls, and
`kubectl delete namespace kubehz-system` ends it.

::: tip What you give up for now
While the live agent owns the heartbeat, the platform does not receive the
24 h assessment: the live agent does not collect it yet, so `lo kubehz assess`
goes stale. The live agent does not echo a claim nonce either: claim with the
claim code, or claim before you switch. Set `agent: cronjob` and re-run
`lo kubehz deploy` to get both back.
:::

### Permissions the live agent holds

The base install is read-only. It can `get`, `list` and `watch` nodes, pods and
events, and read your `ClusterInventory`. It can `list`
CertificateSigningRequests (for the certificate-expiry field) and `get` the
`/readyz` and `/version` API paths (for component health). It can `get` one
Secret by name: its own identity Secret. It has one write: `patch` on
`clusterinventories/status`, which is where the addon-update answer lands. It
cannot read pod logs, exec into a pod, or read any other Secret.

The base install has no grant on the acting Lease (see below). So at
`access: registered`, the agent writes one warning to its log when it starts:
the apiserver refuses it a read of the acting Lease, so it does not act. It
reads the Lease again every 5 minutes. The warning is expected, because the
registered tier does not act.

With `access: managed` it also gets:

- In `kube-system`, `list` and `patch` on `machinedeployments.cluster.k8s.io`.
  The patch changes two fields of the spec: the replica count (scaling) and
  the kubelet version (worker upgrades). It also writes one annotation,
  `kubehz.dev/heal-ledger`, which holds the state of self-healing for that
  pool. An annotation is metadata, so it starts no roll. No `create`, no
  `delete`.
- In `kube-system`, `list` **and `delete`** on `machines.cluster.k8s.io`. The
  `delete` verb exists for one reason: self-healing removes an unhealthy worker
  Machine so your MachineSet rebuilds it. It is the sharpest permission the
  agent holds. Remove that one verb and self-healing fails closed with a
  reported error, while everything else keeps working.
- `delete` on pods, cluster-wide. This one exists only to finish a deletion the
  cluster cannot finish itself: when a healed node is truly dead, the pods stuck
  `Terminating` on it can never confirm their eviction, so the machine sits in
  deletion and the server keeps billing you. The agent force-deletes exactly
  those pods, once per machine, and only while the node is still unreachable.
- In `kubehz-system`, the acting Lease: `create` on Leases, and `get` and
  `update` on the one Lease `kubehz-live-agent`. The agent acts only while it
  holds this Lease, so one replica at most acts. Without this grant, the agent
  reports, but it does not act.

The agent reads MachineDeployments and Machines with one `list` per pass, so
it holds no `get` and no `watch` on them.

To upgrade a cluster that runs the live agent of an older lok8s, upgrade lok8s,
then run `lo kubehz deploy` again. At `access: managed`, that deploy applies
the new image together with the Lease Role and its binding, so the new agent
can act.

Every one of these is documented at the rule in
[`rbac-managed.yaml`](https://github.com/kernpilot/kubehz-agent/blob/v0.3.0/deploy/managed/rbac-managed.yaml),
and lok8s ships that file byte-identical to the agent's own repo: the
permissions you grant are the ones the public source documents. That link
points at the exact release tag lok8s vendored, which is what makes
"byte-identical" checkable: the SHA-256 of both vendored files is recorded in
`.lok8s/libs/kubehz/manifests/live-agent/UPSTREAM.sha256`, and
`sha256sum --check UPSTREAM.sha256` from that directory verifies it.

The image is `ghcr.io/kernpilot/kubehz-agent`, pinned by digest and signed. To
check what you are about to run:

```bash
cosign verify \
  --certificate-identity-regexp '^https://github\.com/kernpilot/kubehz-agent/\.github/workflows/release\.yaml@' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  ghcr.io/kernpilot/kubehz-agent@sha256:<the digest in the manifest>
```

## The heartbeat agent

The default agent is a CronJob `kubehz-heartbeat` in the `kubehz-system`
namespace that runs **every five minutes** and POSTs a status snapshot to
`/api/clusters/<domain>/heartbeat`. It also owns the cluster's identity, which
is why it stays deployed even when the live agent takes over the heartbeat: it
fills the identity Secret and enrolls it, and the live agent only reads that
Secret. Both agents tolerate the control-plane taint, so a cluster with no
worker yet, or one that is control-plane-only by design, runs them on the
control plane. A first `lo kubehz deploy` with `agent: operator` runs the
CronJob's bootstrap once as a one-off Job and waits for it. The live agent
then finds its identity Secret at once, not at the CronJob's next tick.
Properties worth knowing:

- **Self-bootstrapping identity.** The deploy creates one Secret,
  `kubehz-agent` in `kubehz-system`, empty. On its first run the agent fills
  it with a self-generated agent-token `A` (`khz_agt_…`) and claim-code `C`
  (`khzc_…`), in one patch. A tick writes the Secret only when it has no
  entry at all, whatever the values, so the agent **never rotates** them and
  never writes over a key that is there. When two ticks fill it at the same
  time, the apiserver refuses the second patch (it carries the
  `resourceVersion` of its read), and both ticks use the values of the first.
  A Secret with entries, but not both keys with a value (one of the keys, an
  empty value, or another key), stays as it is. The tick logs
  `kubehz: Secret kubehz-agent in kubehz-system has data, but not both an agent-token and a claim-code with a value; the agent does not write it`
  and uses the values that are there: a heartbeat needs `A`, the register
  `A` and `C`. To give the agent a new identity, delete the Secret and run
  `lo kubehz deploy` (see the reset of the Secret below).
  The platform only ever receives `sha256(A)`/`sha256(C)`.
- **Authenticated.** Every heartbeat carries `Authorization: Bearer A`. Once a
  cluster has enrolled a token, the platform rejects anonymous heartbeats for
  it: the identity is proven from the first beat.
- **Outbound-only.** The agent pushes; the platform never connects into your
  cluster and holds no credentials for it (only verifier hashes).
- **Least-privilege RBAC.** The `kubehz-agent` ServiceAccount can read cluster
  state: `list` on nodes and CSRs, `list` pods in `kube-system` only
  (control-plane health), and `get` on the `/readyz` + `/version` API paths.
  On top of that it holds `get` and `patch` on its identity Secret, by name,
  in its own `kubehz-system` namespace, and no other grant on Secrets: no
  `create` (RBAC cannot limit a `create` to one name, so the grant would let
  a holder of the agent's token create any Secret in that namespace), no
  `update`, no `delete`. It reads no other Secret. The `patch` grant could
  change the values; the agent's script never does that. The
  [assessment](#assessment-and-handover) adds read-only probe grants
  (`list` on storageclasses, persistentvolumes, services and webhook
  configurations, `get` on the one CAPI CRD, kube-system daemonset `list` +
  the `kubeadm-config` ConfigMap). The agent keeps its markers (the
  assessment send gate, the claim nonce and the desired-state validator) as
  annotations on one ConfigMap, `kubehz-agent-state`. `patch` on that
  ConfigMap and on the identity Secret are its only write grants: it can
  create no object. It has no access to
  `kubehz-agent-config`, its configuration: the pod gets it through
  `envFrom`, so the agent cannot change its own API URL.
- **Domain-keyed.** The payload's `clusterId` is the cluster domain, the same
  identity it registers under.
- **Hardened.** Stock `alpine/k8s` image (pinned by digest), non-root, read-only
  root filesystem, all capabilities dropped.

The snapshot contains the Kubernetes version, node list (name/readiness/
role/instance type), certificate expiry, and control-plane component health.
The agent reads all nodes with one API call, so the number of calls does not
grow with the cluster. It sends at most 500 nodes, the limit of the platform's
heartbeat API. A larger cluster sends its first 500 nodes, and the agent
writes the total to its log:

```json
{
  "clusterId": "my-cluster.example.com",
  "timestamp": "2026-07-04T12:00:00Z",
  "kubernetes": { "version": "v1.31.8" },
  "nodes": [{ "name": "cp-1", "status": "Ready", "roles": "control-plane", "instanceType": "cx32" }],
  "components": [
    { "name": "apiserver", "status": "Healthy" },
    { "name": "etcd", "status": "Healthy" },
    { "name": "scheduler", "status": "Healthy" },
    { "name": "controller-manager", "status": "Healthy" }
  ],
  "certificates": { "expiresAt": "2027-06-15T00:00:00Z" }
}
```

Each node's `instanceType` mirrors the well-known
`node.kubernetes.io/instance-type` label (set by the cloud provider, e.g.
`cx32` on Hetzner). This is what lets the dashboard show a price overview
for self-hosted clusters. Nodes without the label (bare metal, kind, no
CCM) report an empty string; like every other probe, it never breaks the
heartbeat.

Component health is honestly derived (`apiserver` and `etcd` from the
apiserver's `/readyz?verbose` checks, `scheduler` and `controller-manager`
from the `kube-system` static pods) and **fail-soft**: a probe that errors
omits its component instead of guessing, a control plane without static
pods (managed/external) simply reports fewer components, and the heartbeat
itself never fails because a probe did.

Deploy it with `lo kubehz deploy`, which reads `spec.kubehz.agent`, substitutes
your `apiUrl` and cluster domain, and applies the result with your current
kubeconfig:

```bash
lo use my-cluster.example.com
lo kubehz deploy
```

On its first run the agent fills its identity Secret (the deploy created it
empty), self-registers, and starts beating. Then read the claim code with
`lo kubehz claim-code` and paste it into the dashboard to [claim](#claiming)
the cluster.

The manifests ship with lok8s as kustomize directories:
`.lok8s/libs/kubehz/manifests/agent/` (CronJob) and
`.lok8s/libs/kubehz/manifests/live-agent/` (live agent, base and managed). So
you can read exactly what `deploy` applies, or render it first with
`lo kubehz deploy --dry-run`.

### An agent that an older lo deployed

An older lo kept the agent's markers as annotations on `kubehz-agent-config`,
and the agent could patch that ConfigMap. lo now keeps them on
`kubehz-agent-state`. After you update lo, run `lo kubehz deploy` again. It
adds `kubehz-agent-state` and the new RBAC, and the CronJob reads its markers
there from the next tick.

- Until you deploy again, the agent in the cluster keeps the old script and
  beats as before. `lo kubehz claim` stops with
  `configmap/kubehz-agent-state not found`.
- The first tick after the deploy finds no markers. It sends one assessment,
  and the desired-state poll gets one full answer. Then the 24-hour gate holds
  again.
- The agent does not echo a claim nonce that you placed before the deploy.
  Place a new one with `lo kubehz claim`.
- The old annotations stay on `kubehz-agent-config`. Nothing reads them.
- Deploy and claim with one lo version. `lo kubehz claim` only checks that
  `kubehz-agent-state` exists, and that does not prove that the agent in the
  cluster reads it. A `lo kubehz deploy` with an older lo puts back the old
  agent, which reads its markers from `kubehz-agent-config`, and leaves
  `kubehz-agent-state` behind with nothing reading it. An older lo's
  `lo kubehz claim` places the nonce on `kubehz-agent-config`, which the
  current agent does not read. In both cases the claim never verifies: run
  `lo kubehz deploy` with the current lo, then place a new nonce with
  `lo kubehz claim`.

Each later `lo kubehz deploy` keeps the markers on `kubehz-agent-state`:
`kubectl apply` removes only what an earlier apply set.

An older lo also gave the agent `create` on Secrets, and the agent created
its identity Secret itself. lo now creates the Secret in the deploy, and the
agent's Role holds only `get` and `patch` on it. A `lo kubehz deploy` after
you update lo keeps the Secret that the old agent created, with its values:
the manifest has no data, and `kubectl apply` adds only the labels. The
agent keeps its identity, and you do not re-enroll. A heartbeat pod that
started before the deploy runs the old script against the new Role. It
cannot create the Secret, but it does not have to: the deploy created it.
If that Secret is still empty, the pod has no identity and skips its beat,
and the next tick fills the Secret.

Do not deploy with an older lo after this one. A `lo kubehz deploy` with an
older lo has two effects:

- It puts back the older Role, which gives the agent `create` on every
  Secret in `kubehz-system`. Each deploy replaces the Role, so the next
  deploy with the current lo removes that grant again.
- If it comes before the first fill, the Secret stays empty. The older agent
  creates its Secret only when there is none, and it does not fill one that
  is there. The agent has no identity: it does not register, and it skips
  each beat.

To recover, run `lo kubehz deploy` with the current lo: the next tick fills
the empty Secret. You can also delete the empty Secret first, and then run
`lo kubehz deploy` with the current lo.

If a GitOps controller applies the agent manifests, make sure that it does
not reset `kubehz-agent-state` or the Secret `kubehz-agent`: let it create
them only. For Flux, add the annotation
`kustomize.toolkit.fluxcd.io/ssa: IfNotPresent` to both in your overlay.

A reset of the Secret deletes `A` and `C`. The next tick fills the Secret
with new values, and the platform refuses the beats of the new token until
you run `lo kubehz re-enroll`. Read the new claim code with
`lo kubehz claim-code` if the cluster is not claimed yet.

`lo kubehz re-enroll` reads the new token in the cluster and sends only its
hash. It needs `KUBEHZ_TOKEN`: an API token of the owning tenant with the
`read` scope and the `clusters:write` scope.

The lookup of the cluster uses the `read` scope, and the rotation uses the
`clusters:write` scope. The platform does not accept an agent key for the
rotation.

When the platform refuses the lookup or the rotation, lo prints the HTTP
status, and the code only in the form of a problem code (an upper-case
letter, then at most 63 upper-case letters, digits or `_`).

lo prints the message only when the reply is JSON with a string message.
lo reads only the first JSON value of the reply, for the code too.
It prints the message on one line, without the characters that a terminal
does not show, and keeps at most 256 characters of it.

The shipped manifest of the ConfigMap has no annotations. A reset deletes
all the markers:

- The time of the last assessment and a pending platform request go. The
  next tick sends an assessment and writes the time again. A controller that
  resets the ConfigMap again and again thus causes at most one assessment
  per reset, and at most one per 5-minute tick.
- A pending claim nonce goes. That claim never verifies: place a new one
  with `lo kubehz claim`.
- The desired-state validator goes. The next poll gets one full answer.

## Status and deregistration

```bash
lo kubehz status        # local spec + live platform status for the domain
lo kubehz deregister    # remove the cluster from the platform
```

`status` prints the configured hosting/access/apiUrl, then reads your
registry row on the platform: the cluster's live status, its id, and the
last heartbeat. `deregister` deletes the platform registration: it resolves
the cluster id from your registry and sends `DELETE /api/clusters/<id>`
(and runs automatically during `lo destroy` when `access != none`). Both
look the cluster up through the tenant registry, so both need
`KUBEHZ_TOKEN` set to an API token of the owning tenant with the `read`
scope. `deregister` also needs the `clusters:write` scope for the delete.
Without the token, `status` reports the HTTP refusal and `deregister`
refuses without deleting anything.

When the platform refuses the delete, `deregister` and `lo destroy` print
the HTTP status, and the code only in the form of a problem code. This is
the same for a registered cluster, where `lo destroy` runs `deregister`,
and for a hosted cluster. They print the message only when the reply is
JSON with a string message: on one line, without the characters that a
terminal does not show, and at most 256 characters of it.

lo finds the cluster by its domain. It sends the domain filter of the api
and also compares the domain of each cluster itself. When your account has
more than one cluster for the domain:

- `deregister`, and `lo destroy` of a hosted cluster, stop and delete
  nothing. They name the clusters. Delete the cluster that you want to
  remove in the dashboard.
- The `lo kubehz node` commands stop and name the clusters. Select one with
  `--cluster-id`.
- `assess` and `re-enroll` warn, name the clusters and use the oldest. The
  server binds the agent to the oldest active cluster of a domain.
- `status` shows the oldest cluster and a note with the number of clusters.

For a hosted cluster, `status` reads the live status of the cluster,
because the list keeps the status of the create. When lo cannot read the
live status, it shows the status of the list and says so.

### `KUBEHZ_TOKEN`: claim at provision time

`KUBEHZ_TOKEN` is an API token of your tenant that you mint in the dashboard
(**Access → API Tokens**). When you set it during `lo provision`, the platform
**claims the cluster directly to your tenant at registration**: no claim code
to paste, no fingerprint step. It shows up in your dashboard already owned.
This claim needs the `clusters:write` scope of the token. Pair it with
`spec.kubehz.connectHcloudToken: true` to also wire dashboard-driven
provisioning in the same run. Without `KUBEHZ_TOKEN`, `lo provision` registers
a self-hosted cluster anonymously and you [claim](#claiming) the cluster
afterwards. A hosted cluster always needs the token: the platform creates it
for your tenant.

Deregistering deletes the platform cluster record and, when `HCLOUD_TOKEN`
is set, the `kubehz-claim-<domain>` SSH key that lo made for the cluster
from your Hetzner Cloud project (see
[the claim key in a shared Hetzner project](#registration)). The in-cluster
agents survive. To remove them as well:

```bash
kubectl delete namespace kubehz-system
kubectl delete clusterrole,clusterrolebinding -l app.kubernetes.io/part-of=kubehz
kubectl -n kube-system delete role,rolebinding -l app.kubernetes.io/part-of=kubehz
```

All three are needed. Both agents run in `kubehz-system`, but neither keeps all
of its RBAC there. The cluster-scoped roles go in the second command. Both
agents also hold a namespaced `Role`/`RoleBinding` in **`kube-system`**: the
CronJob's pod-list and assessment reads (`kubehz-agent`), and, at
`access: managed`, the MachineDeployment and Machine grants
(`kubehz-live-agent-machinedeployments`). Those survive the first two commands.

After the three, nothing labelled `app.kubernetes.io/part-of=kubehz` is left:

```bash
kubectl get clusterrole,clusterrolebinding -l app.kubernetes.io/part-of=kubehz
kubectl get role,rolebinding -A -l app.kubernetes.io/part-of=kubehz
```

Both should print `No resources found`. If you moved the worker pools out of
`kube-system` with `KUBEHZ_MD_NAMESPACE`, the managed `Role` moved with them.
The `-A` query above finds it wherever it is.

## Agent keys

An agent key is a machine identity for an AI agent or a pipeline. A tenant
owner or admin creates it in the dashboard or with `POST /api/agent-keys`.
Both need a dashboard session with a fresh second-factor check. An API token or another
agent key cannot create one (`403 TOKEN_NOT_ALLOWED`). The answer shows the
client id and the client secret once, the token endpoint, and the scope to
request.

`lo kubehz token` turns the key into an access token. kubectl runs it as an
exec credential plugin:

```yaml
users:
- name: agent
  user:
    exec:
      apiVersion: client.authentication.k8s.io/v1
      command: lo
      args: [kubehz, token, --token-url, "https://id.kubehz.cloud/oauth/v2/token", --scope, "<tokenScope>"]
      interactiveMode: Never
```

Set `KUBEHZ_AGENT_CLIENT_ID` and `KUBEHZ_AGENT_CLIENT_SECRET` in the agent's
environment, or keep the secret in a file and pass `--secret-file`. The file
can be a pipe, for example `--secret-file <(pass show kubehz/agent)`. The
secret is never a flag, because every user on the machine can read a command
line.

The same token works against the platform api:

```bash
export KUBEHZ_TOKEN=$(lo kubehz token --format token)
lo kubehz status
```

The command caches the access token in
`${XDG_CACHE_HOME:-~/.cache}/lok8s/kubehz-token/` (mode 0600). It asks the
token endpoint again five minutes before the token expires. `--no-cache`
always asks and writes nothing. When an owner revokes the key, the api refuses
it at once. A token that was already issued stays valid at the apiservers
until it expires (at most 1 hour).

A key that was created a moment ago can be refused for a short time, until
the identity provider knows it. Thus the command tries again after 0.25, 0.5
and 1 second when the connection fails, the endpoint answers with a 5xx
status, or it answers `invalid_client`. It prints only the last failure and
never caches one. An attempt ends after 30 seconds and is not tried again,
so a stalled endpoint holds kubectl for 30 seconds at most.

The output of this command is a bearer token. Thus the command is hidden
from `lo kubehz --help`, no `lo mcp` server offers it as a tool, and `lo chat`
denies it to the model.

## Agent tools

`lo kubehz space` and `lo kubehz cluster` call the kubehz api with an
[agent key](#agent-keys). They need no project and no cluster spec. `lo mcp`
turns them into tools, so an AI agent that runs `lo mcp` on your machine can
create a space for a task, extend its lease, and delete it when the task is
done.

In the preview, the first space of an account claims a control plane for the
account for good (see [Spaces](#spaces)). The end of a lease and a delete
remove the space, not the claim. The account keeps that control plane, and it
counts against the limit of two.

### The environment

The commands read five values from the environment, never from a flag:

| Variable | Value |
|----------|-------|
| `KUBEHZ_API_URL` | The kubehz api, for example `https://api.kubehz.cloud`. HTTPS only. |
| `KUBEHZ_AGENT_CLIENT_ID` | `clientId` of the key |
| `KUBEHZ_AGENT_CLIENT_SECRET` | `clientSecret` of the key |
| `KUBEHZ_AGENT_TOKEN_URL` | `tokenEndpoint` of the key |
| `KUBEHZ_AGENT_SCOPE` | `tokenScope` of the key |

The answer that created the key holds the last four values. `lo` gets the
access token the same way `lo kubehz token` does, and uses the same cache.
Without an agent key, the commands send `KUBEHZ_TOKEN` (an API token from the
dashboard). When both are set, `lo` uses the agent key.

No flag sets the api URL or the credential. A model that could set the URL
could send the token to another host.

### Commands

```bash
lo kubehz space list                          # the spaces the key reaches
lo kubehz space get sp-1a2b3c4d               # one space: limits, nodes, endpoint, lease
lo kubehz space create --name "CI run" --slug ci-1234 --lease-hours 3
lo kubehz space lease sp-1a2b3c4d --hours 6   # the platform deletes the space 6 hours from now
lo kubehz space delete sp-1a2b3c4d
lo kubehz space kubeconfig sp-1a2b3c4d --file agent.yaml

lo kubehz cluster list                        # the clusters the key reaches
lo kubehz cluster get cl-1a2b3c4d
lo kubehz cluster lease cl-1a2b3c4d --hours 4 # hosted clusters only
lo kubehz cluster kubeconfig cl-1a2b3c4d --file agent.yaml
```

`space create` also takes `--nodes`, `--namespaces` and `--object-cap-kib`
(the [three numbers](#spaces)) and `--region`. A number you leave out is not
sent, and the platform applies its default.

Every command takes `-o text|json|yaml`. `text` prints a table for a list and
one line per field for one record. `json` and `yaml` print fixed fields (see
[Output formats](../reference/cli.md#output-formats)). In `-o yaml`, a string
that a YAML 1.1 reader reads as a bool, a null, a number or a time (such as
`yes`, `off`, `0777`, `1:20` or `2026-11-20`) is in double quotes, so that
reader keeps it a string. A field that the api leaves out is `null`. Before
`lo` prints a string from the api, it removes these characters: C0, DEL, C1
(U+0080 to U+009F), the line and paragraph
separators (U+2028, U+2029), these bidi, zero-width and invisible format
characters (U+00AD, U+061C, U+200B to U+200F, U+202A to U+202E, U+2060 to
U+2064, U+2066 to U+2069, U+206A to U+206F, U+FEFF), the Hangul fillers
(U+115F, U+1160, U+3164, U+FFA0), the variation selectors (U+180B to U+180F,
U+FE00 to U+FE0F, U+E0100 to U+E01EF) and the tag characters (U+E0000 to
U+E007F). The list is explicit: other invisible characters stay. The destroy
plan shows the same characters as `?`, and a backslash too, which these
records keep.

`kubeconfig` writes the agent kubeconfig to the file you name (mode 0600) and
prints the path. The file holds no secret: its exec stanza runs
`lo kubehz token`, so kubectl uses the agent key from the environment.

```bash
lo kubehz space kubeconfig sp-1a2b3c4d --file agent.yaml
KUBECONFIG=agent.yaml kubectl get pods
```

The command does not replace a file that exists, so `--file ~/.kube/config`
cannot remove your other contexts by accident. A file that appears while
`lo` downloads stays too. `lo` publishes a new file with a hard link. When
the link fails and no file is at the path, for example on a file system
with no hard links (vfat, exFAT, some FUSE and SMB mounts), `lo` writes the
new file with an exclusive create. A program that reads the file during
that write can see a part of it. When the write fails, `lo` removes the
part that it wrote and names the cause. When `lo` cannot remove the part,
it names the file to remove before the next run. A SIGKILL during the
write can leave a part of the file. Add `--force` (or `-f`) to replace
the file. The new file belongs to you and has mode 0600. On vfat and exFAT,
the mount options (`uid=`, `gid=`, `fmask=`, `umask=`) set the owner and
the mode of every file, often 0644: then `lo` writes the file and prints a
warning that names the mode. A hard link to the old file keeps the old
content.

`lo` first writes the kubeconfig to a temporary file (mode 0600) in the
directory of the file. With `--force`, a rename puts the temporary file at
the path. Without `--force`, the hard link publishes it, and the exclusive
create above is the fallback. `lo` opens that directory one time. After a successful open,
each step of the publish and of the cleanup works relative to the open
directory: the create of the temporary file, the rename, the hard link, the
exclusive create, each check and each remove. Thus when a directory of the
path changes after the open (another directory, or a link put in its
place), no step goes to another directory. This is for the builds of `lo`
for Linux and macOS (amd64 and arm64). The tests run on Linux.

The exclusive create checks that the name still names the new file before
it writes to the file, and before it removes a part of the file. Each check
is a separate step before the write or the remove. At the end, `lo` makes
one attempt to remove the temporary file, and removes it only while its
name still names that file. When the `Stat` of the open temporary file
fails, `lo` removes the name with no check, because a temporary file that
stays holds the kubeconfig. A process that can change the entries of the
directory can still interfere. It can put another file in place of the
temporary file before the link or the rename. It can also put a file at a
name between a check and the remove after it.

To open the directory, `lo` needs the read right on it. A directory with
only the write and the search rights (mode 0300) is refused with
`cannot write` and a hint that names the read right. The bash
implementation (`lok8s.yaml` `spec.implementation`) does each step by path,
needs no read right on the directory, and removes the temporary file by
path with no check. There, a change of a directory of the path during the
write can still send a step to another directory.

When the path is a link, `--force` replaces the file that the link points
to, and the link stays. `lo` does this only when the owners and the mode
bits on the way let no other user send the write to another file:

- `lo` follows each link on the way itself, one at a time, and at most 8. A
  loop or a longer chain is refused.
- Each link must belong to root or to you.
- Each directory that holds a link, and each directory above it up to `/`,
  must belong to root or to you. It must not be writable by its group or by
  others, unless it has the sticky bit (as `/tmp` has).
- The directory of the target gets the same check, and the target must be a
  regular file of yours. A FIFO, a socket, a device or a directory is
  refused.

Thus a link that another user puts in a shared directory such as `/tmp`, or
a link in a directory that another user can write, cannot make `lo` replace
one of your files. The refusal names the part of the path that failed, and
why: "writable by its group" or "writable by others" names the class that
has the write bit. A directory, a link to one, and a link to nothing are
refused. A plain file and a new file do not get these checks. But a path
that exists must be a regular file: `lo` refuses a FIFO, a socket or a
device there too.

The check reads the owners and the mode bits only. A POSIX ACL entry that
lets another user write a directory shows in the group bits of its mode
(the ACL mask), so the check refuses such a directory unless it has the
sticky bit. The check does not see a right that the mode bits do not show,
for example the rights of root or of a process with a capability such as
`CAP_DAC_OVERRIDE`. `lo` does not read who is in a group, so a directory with
mode 775 is refused, also when the group is your own (umask 002 makes such
directories). `chmod g-w <dir>` removes the group write bit.

Each name of the path that a `/` follows must be a directory that exists,
as the kernel requires. Thus `real/`, `real/.`, `missing/../real` and
`file/../real` are refused before `lo` calls the api, in the path that you
name and in the target of a link. A `..` after a link to a directory goes
up from where the link points, as in the kernel. A relative path starts at
the working directory that the kernel knows, not at `$PWD`, also when
`$PWD` names that directory through a link. The temporary file of the
write goes to the directory that the kernel resolves for the path, so for
`alias/../config` it goes where `alias` points, one level up.

A path in `/proc` or `/dev` is refused, also when a link in the path points
there. Some of these paths change with the process that opens them: for
`lo`, `/proc/self/exe` is the `lo` binary, and `/dev/stdout` is the file
that its output goes to. `lo` checks the path before it calls the api, and
again just before it writes.

### What the api enforces

`lo` adds no authority. It checks the shape of an id (`sp-…`, `cl-…`) and of
a number, then sends the request. The api decides:

- **The role of the key.** A viewer key can read. A create, a lease or a
  delete answers `403 TOKEN_SCOPE_MISSING`. Use a key with the role editor or
  admin. With `KUBEHZ_TOKEN`, the same code names the scope that the token
  does not hold.
- **The scope of the key.** A key with the scope `resources` reaches only the
  clusters and spaces it names and the ones it creates. Another space answers
  `404`, the same as a space that does not exist.
- **The spend cap.** When the spend of this month on what the key created
  reaches its cap, a create or a lease extension answers
  `409 AGENT_KEY_SPEND_CAP`. What already runs keeps running until its lease
  ends.
- **The lease.** A space or a hosted cluster that an agent key creates gets a
  lease: 2 hours, or the hours that `--lease-hours` names (1 to 720). When the
  lease ends, the platform deletes the resource. `lease --hours N` sets the
  end to N hours from now. An agent key cannot remove a lease.

A refusal prints the HTTP status, the code and message of the api, and the
next step.

### As MCP tools

`lo mcp` puts each command in the tier its marker names:

| Tool | Tier |
|------|------|
| `lo_kubehz_space_list`, `lo_kubehz_space_get`, `lo_kubehz_cluster_list`, `lo_kubehz_cluster_get` | default (read only) |
| `lo_kubehz_space_create` | `--allow-mutating` |
| `lo_kubehz_space_delete`, `lo_kubehz_space_lease`, `lo_kubehz_cluster_lease` | `--allow-destructive` |
| `lo kubehz space kubeconfig`, `lo kubehz cluster kubeconfig` | never a tool |

`lease` is in the destructive tier because a shorter lease brings the delete
closer. The two `kubeconfig` commands count as credential output, as
`lo kubeconfig` does, so no tier offers them. The agent kubeconfig holds no
secret, but run these two commands yourself, outside the MCP server.

Start the server with the agent key in its environment, not with your own
credentials:

```json
{
  "mcpServers": {
    "lok8s": {
      "type": "stdio",
      "command": "lo",
      "args": ["mcp", "start"],
      "env": {
        "LO_MCP_ALLOW": "mutating",
        "KUBEHZ_API_URL": "https://api.kubehz.cloud",
        "KUBEHZ_AGENT_CLIENT_ID": "<clientId>",
        "KUBEHZ_AGENT_CLIENT_SECRET": "<clientSecret>",
        "KUBEHZ_AGENT_TOKEN_URL": "<tokenEndpoint>",
        "KUBEHZ_AGENT_SCOPE": "<tokenScope>"
      }
    }
  }
}
```

This file holds the client secret: keep it out of version control. With
`mutating`, the agent can create spaces. Each space ends when its lease
ends: after two hours, or after the hours that the create names (720 at
most). With `destructive`, the agent can also change leases and delete.

`lo mcp` refuses a call when a positional argument starts with a dash, and
nothing runs. Thus an argument such as `--force` from the model cannot set a
flag that the tool does not offer. `lo mcp` never offers `lo chat`: it passes
its arguments on unread, and `--lo <path>` would run any file with the agent
key in its environment.

`lo chat` cannot run these tools yet. It drives the bash variant of
`lo mcp` (the argsh builtin), which names a command three levels deep by its
last two words (`lo_space_list`) and then cannot run it
([#245](https://github.com/kernpilot/lok8s/issues/245)). The `lo chat`
defaults deny `lo_space_kubeconfig` and `lo_cluster_kubeconfig`.

## Assessment and handover

The heartbeat agent also collects a compact **assessment** of the cluster:
Kubernetes version, datastore (`etcd`/`kine`/`unknown`), CNI, pod/service
CIDRs, StorageClasses, a PV summary grouped by provisioner, LoadBalancer and
webhook counts, node/control-plane counts. It is kubectl-only, read-only,
fail-soft, and sent **at most once per 24 h** (or when the platform requests
a refresh through the heartbeat response). The platform turns it into a
handover **feasibility** verdict.

The agent keeps the time of the last send on `kubehz-agent-state`, and it
sends an assessment only when it has stored that time. Before the probes, it
writes the new time, and the same call removes a pending platform request
(one `kubectl annotate`, one patch). The write comes first, so the agent
never sends an assessment whose time it has not stored: an agent that cannot
store the time sends no assessment, and thus cannot send one on every tick.
What the agent writes for each outcome of the send:

| Outcome | Before the send | After the send |
|---|---|---|
| Delivered: the beat with the assessment lands | the new time; a pending request removed | nothing |
| Rejected: that beat fails, the plain retry lands | the new time; a pending request removed | nothing (the next assessment comes after 24 h) |
| Failed: both beats fail | the new time; a pending request removed | the old time (or none) and the request put back, in one call (the next tick sends again) |

A tick that writes the time and then sends no assessment (a probe has no
answer, the probes run out of the tick budget, or the beat is skipped) puts
back the old values the same way.

The table shows what the agent saw, not what the api or the apiserver
stored. A beat whose answer does not come back (the api stored it, but curl
stopped at its bound) counts as failed, so the next tick can send the same
assessment again. A write whose answer does not come back counts as refused.

If the agent cannot write the ConfigMap (its RBAC lacks the `patch`, or an
admission webhook refuses it), the tick sends no assessment, keeps the
request, and logs
`kubehz: assessment not sent: the agent cannot write configmap/kubehz-agent-state in kubehz-system; run 'lo kubehz deploy'`.
If the agent cannot read the ConfigMap, the tick logs
`kubehz: assessment and desired-state poll skipped: …`. In both cases the
plain heartbeat still goes out. `lo kubehz deploy` puts back the ConfigMap
and the agent's RBAC. An admission webhook that refuses the write is yours
to change.

The write of the new time can reach the apiserver and be stored while its
answer comes after the 5 s bound: `timeout` stops kubectl. The agent cannot
tell this from a refusal. The tick sends no assessment, logs the line of a
refused write (above), and puts nothing back. The stored time holds and a
pending request is used up, so the next assessment comes after the 24-hour
window or on a new platform request: one lost window.

If the write that puts back the old values fails too, the tick logs
`kubehz: could not put back the assessment marker on configmap/kubehz-agent-state in kubehz-system; the next assessment comes after the 24h window or on a platform request`.
That assessment is lost. The agent does not send it again on each tick.

Each tick has a time budget, so that it ends before the Job's
`activeDeadlineSeconds` (120 s) stops the pod and leaves the new time in
place. Every kubectl call runs under `timeout -k 2 5` (the node list under
`timeout -k 2 30`), the register POST and the desired-state poll under
`timeout -k 2 10`, and each heartbeat POST under `timeout -k 2 15`. Each
`jq` and `awk` step on an answer runs under `timeout -k 2 5` too (the `jq`
of the node list under the bound of its call), so the local work on a large
answer counts, and a step that hangs stops. Those bounds sum to more than
the deadline. So a call or a step starts only if it ends before the budget:

| Calls and steps | Budget ends after the start of the tick |
|---|---|
| The reads before the assessment | 73 s |
| The send gate and the probes | 56 s |
| The heartbeat POSTs and the calls after them | 90 s |

The budget counts the seconds since the node started (`/proc/uptime`), so a
step of the wall clock does not make it longer or shorter. If
`/proc/uptime` gives no number, the budget uses the wall clock, and the tick
logs
`kubehz: /proc/uptime gives no seconds; the tick budget uses the wall clock, which a clock step can move`.

The write that puts back the old values runs outside the budget. So the
calls and the steps of a tick end 97 s after its start at the latest. That
bound does not include:

- less than 1 s more, because the budget counts whole seconds;
- the pod start and the image pull, before the tick starts;
- the local work between two budget checks: shell builtins and short text
  filters such as `sed`, `sort` and `base64`;
- a second pod when the Job runs again (`backoffLimit: 1`). The deadline
  counts from the start of the Job, not of the pod, so it can stop that pod
  during its tick. A time that its send gate wrote then stays: one lost
  window, as above.

A call or a step that does not start logs
`kubehz: tick budget: … not started: …`. When the probes run out of the
budget, the tick logs
`kubehz: assessment deferred: the tick budget ran out during the probes; the next tick probes again`
and puts back the old values. When the reads run out of the budget, the
tick logs `kubehz: assessment and desired-state poll skipped: the tick budget is spent; the next tick tries again`.
In both cases the plain heartbeat still goes out.

```bash
lo kubehz assess    # pretty-print the stored assessment + feasibility
```

`assess` authenticates like `lo kubehz status` (`KUBEHZ_TOKEN` against
`spec.kubehz.apiUrl`).

### Receiving an ejected control plane

::: warning Not available yet
kubehz cannot start an eject yet. The commands in this section wait for that.
:::

When you move a **hosted** control plane onto your own machine, the platform
exports a bundle (cluster CA, service-account keys, front-proxy CA, the
secrets-at-rest encryption key, an etcd snapshot location, and the endpoint
DNS name). Two target-side commands consume it:

```bash
# kubeadm path — run ON the fresh target node (writes /etc/kubernetes and
# /var/lib/etcd, runs kubeadm):
lo kubehz handover receive --bundle ./export-bundle [--snapshot ./snap.db] [--single-node]

# kubeone path — pre-seed only the PKI on node0, then provision as usual;
# kubeadm reuses existing CA files, preserving cluster identity:
lo kubehz handover preseed --bundle ./export-bundle --node <node0-ip>
lo provision
```

`receive` refuses a node that already carries Kubernetes state (use
`kubeadm reset` first, or `--force` if you really mean it), restores the etcd
snapshot (`--snapshot` for a pre-downloaded file; `s3://` locations need an
`aws` CLI on the node), seeds the exported PKI, runs `kubeadm init` with the
pre-seeded state, and **verifies the resulting cluster CA is byte-identical
to the bundle's** before telling you to cut DNS over. If that verify fails,
do not cut over: the restored cluster did not keep its identity.

Both commands accept a bundle that holds only regular files and directories.
A bundle with a link (a symlink or a hardlink entry in a `.tar.gz`, or a key
file that is a link in a bundle directory) is refused before anything reads
it.

`preseed` sends the cluster's CA keys over SSH, so it checks the node's host
key on every call. An unknown or a changed key fails before a key leaves your
machine. Before the first `preseed` to a new node, put the node's host key in
your known_hosts file (or in the file that you give with `--known-hosts`).
Compare its fingerprint with `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub`
on the node's console first. `--accept-new-host-key` trusts the key that the
node shows on the first contact instead: the handover then checks that ssh
recorded it, and every later call checks against that record.

Every call sets the host key options itself. `StrictHostKeyChecking=yes`
turns the check on, `NoHostAuthenticationForLocalhost=no` checks a node behind
a forwarded port on localhost too, `VerifyHostKeyDNS=no` takes no key from
DNS, and `UpdateHostKeys=no` keeps the node from changing your known_hosts
file. No call opens a shared connection.

With `--known-hosts`, that file is the only known_hosts file: every call also
sets `GlobalKnownHostsFile=/dev/null`. ssh expands `%`, `$` and `~` in that
path and splits it at whitespace, quotes and backslashes, so `preseed`
refuses a path with one of these characters or with a control character. A
relative path starts at the working directory. The check still assumes that
you trust your ssh config, because the config controls other sources of
trust:

- a `KnownHostsCommand`
- a `HostName` or a `HostKeyAlias` (each one changes the name that ssh checks)
- a `Match exec` block
- without `--known-hosts`, the known_hosts files that it names (`UserKnownHostsFile`, `GlobalKnownHostsFile`, by default `/etc/ssh/ssh_known_hosts`)

On the node, `preseed` stops before a key leaves your machine unless each
directory on the path to `/etc/kubernetes/pki` is safe. `/` and `/etc` must be
directories (not links) that root owns. `/etc/kubernetes` and
`/etc/kubernetes/pki` must be directories (not links) that root or the ssh
user owns. None of them can have a write bit for the group or others. The
message names the directory and what `stat` shows (owner, mode, type).

These checks have limits:

- `preseed` trusts the mounts that root made on the node. It does not check
  the type of a file system, so a mount that another user controls (a network
  or a FUSE file system, for example) can still show the keys to that user.
- A node that is fully hostile and holds a host key that you accepted is out
  of scope. Such a node can change what each command prints, and no check
  that runs on the node can find that.

Each file then goes to a new private file in `/etc/kubernetes/pki` first, and
a rename puts it in place. A link that is already at a destination is
replaced, and its target never gets a key.

`preseed` keeps the output of the node off your terminal. On success, it
shows only the stderr of the first call (ssh's error lines). On a failure,
it shows the lines of the call that failed, escaped, and at most 20 lines
for each stream.

The node needs GNU coreutils and findutils: `mv -T`, `stat -c` and
`find -perm /MODE`.

If a step fails, `preseed` names it and removes the new files. If a rename
fails, the files before it are already in place, and the message names
them. If the install
call fails and its output names no step, the state of the install is unknown:
`preseed` lists the six destination files to check on the node. If the ssh
connection of the install call fails (exit 255), the state is unknown too,
also when the output names a step: the node can run more steps after the last
line that came back.

## Troubleshooting

**No heartbeats arriving?** Check the CronJob is present, not suspended,
and actually firing, then read the last run's logs. A `lo kubehz deploy`
that stopped can leave the CronJob suspended: fix the cause that its error
names, then run `lo kubehz deploy` again. Read the logs before that run:
each deploy deletes the Jobs of the CronJob, also the failed ones, and
their pods and logs go with them.

```bash
kubectl -n kubehz-system get cronjob kubehz-heartbeat   # SUSPEND + LAST SCHEDULE
kubectl -n kubehz-system logs -l app=kubehz-heartbeat
```

A `4xx` from the API in those logs usually means the agent could not register
or authenticate: a `401` is a missing or rejected agent-token, a `404` means the
cluster is not registered yet. The agent self-registers on its first run and
retries every tick, so a transient API outage clears itself.

**No heartbeats, and you set `agent: operator`?** Read the live agent instead:

```bash
kubectl -n kubehz-system get deploy kubehz-live-agent
kubectl -n kubehz-system logs deploy/kubehz-live-agent
```

An `ImagePullBackOff` means the node cannot reach `ghcr.io`. Mirror the image
and override the registry in the manifest, keeping the digest. A `401` means the
agent-token was rejected: run `lo kubehz re-enroll`. If the Deployment is missing
entirely, run `lo kubehz deploy` again.

A pod that stays in `ContainerCreating` with a `Pulling` event and no `Pulled`
event has an image pull that hangs. On a dual-stack node, a broken IPv6 path to
the registry can cause this. The connection opens but carries no data, and the
container runtime does not try IPv4. When the Ready wait times out,
`lo kubehz deploy` reads the pods. It names the first pod with an image pull
that failed (`ErrImagePull` or `ImagePullBackOff`) or that hangs, and prints
the checks below.

To check, run these commands on the node. `<registry>` is the registry host of
the agent image (`ghcr.io` by default):

```bash
curl -6 -sS -o /dev/null --max-time 15 https://<registry>/v2/
curl -4 -sS -o /dev/null --max-time 15 https://<registry>/v2/
```

The image layers can come from a different host. `ghcr.io` sends them from
`pkg-containers.githubusercontent.com`, so run the same two commands against
`https://pkg-containers.githubusercontent.com/` too.

If only the IPv6 command times out, make the node reach the registry over IPv4.
Repair its IPv6 route, or run the node without IPv6. Then delete the pod, so
that a new pod pulls the image again.

To confirm the CronJob really has stood down:

```bash
kubectl -n kubehz-system get configmap kubehz-agent-config \
  -o jsonpath='{.data.KUBEHZ_HEARTBEAT_OWNER}'   # must print: operator
```

If that prints `cronjob` while the live agent is running, both are beating. Run
`lo kubehz deploy` to settle it.

**Registration failed during provisioning?** Provisioning no longer depends on
it: a self-hosted cluster registers from inside, once the agent is deployed.
Deploy the agent (above); it registers and starts beating on its own.

**No claim code yet?** `lo kubehz claim-code` reads it from the `kubehz-agent`
Secret. If the Secret or its `claim-code` key is missing, the agent has not run
yet. Confirm the CronJob fired at least once, then retry. Make sure your
kubeconfig points at the cluster you mean to claim.

**`spec.kubehz.apiUrl is required` / HTTPS errors?** Set `apiUrl` whenever
`hosting` is `hosted` or `shared`, or `access != none`, and use an `https://`
URL: `lo` rejects plain HTTP.
