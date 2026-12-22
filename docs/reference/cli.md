# CLI Reference

The `lo` CLI is a single static Go binary. Every command below runs natively in it; the [argsh](https://github.com/arg-sh/argsh) implementation it was ported from stays in every project at `.lok8s/lo` as a frozen reference and runs the same command line when the project file routes a command to it (see [Choosing the implementation](#choosing-the-implementation), and [The Go `lo` binary](go-migration.md) for what still calls into that tree, and the catalogue of the few places the two deliberately differ: for example, argument-parse errors exit `1` in the binary where argsh exits `2`, with the same message).

`lo up` runs provision → framework bootstrap (applies the `spec.bootstrap` addons) → Tilt. `lo build` renders the domain kustomization into one `artifacts.yaml`; `lo deploy` applies that single artifact (CRDs first, then the rest). `lo lint` validates `spec.bootstrap` entries and target kustomizations. See [Concepts](../guide/concepts.md) and [Specs reference](specs.md) for the model.

The generated [CLI commands](./cli-commands) page lists every command with its flags and examples. `go run ./hack/gen-cli-docs` writes it from the command tree, and `go test ./internal/clidoc/` fails while the committed page is stale. This page explains the commands.

## A bare `lo`

`lo` with no arguments on a terminal prints where you stand. The block shows the project (`metadata.name` of `lok8s.yaml`, else the directory name), the active domain with its driver, the kubeconfig when `lo up` wrote one, the six everyday commands (`up`, `status`, `build`, `deploy`, `lint`, `down`) and the next step. It reads the project tree only, so it answers at once. Off a terminal (a pipe, a script, CI) a bare `lo` prints the full help. `lo --help` prints the full help everywhere.

## Shell completion

`lo completion <shell>` prints the completion script for bash, zsh, fish or PowerShell. The script completes command names and flags. It also asks the binary for the values that live in the project:

| Where | Values |
|---|---|
| `lo use`, `lo audit`, `lo recover`, every `--domain` and `--cluster-override`, `lo drivers <name> <op>` | the domains under `clusters/` |
| `lo addons` | the addon names (embedded and local) |
| `lo assets eject`, `diff`, `update` | the asset paths, and `bash` |
| `lo init service` | the entries of `services.yaml` and the directories that hold a service `lok8s.yaml` |

A completer only reads the tree. A Tab never writes into the project. A command routed to bash (see [Choosing the implementation](#choosing-the-implementation)) completes its name, its positional values, and `--domain` when the flag precedes the command (`lo --domain <Tab> down`). The request never runs the command; after the command name the shell completes no flag values there.

```bash
# bash: for the current shell, then permanently
source <(lo completion bash)
lo completion bash > /etc/bash_completion.d/lo               # or ~/.local/share/bash-completion/completions/lo

# zsh (needs compinit in ~/.zshrc)
lo completion zsh > "${fpath[1]}/_lo"

# fish
lo completion fish > ~/.config/fish/completions/lo.fish

# PowerShell
lo completion powershell | Out-String | Invoke-Expression
```

Every command's `--help` ends with an `Examples:` block. The same blocks are on the [CLI commands](./cli-commands) page.

## Global Flags

| Flag | Short | Description |
|------|-------|-------------|
| `--verbose` | `-v` | Enable verbose/debug logging (sets `DEBUG=1`) |
| `--force` | `-f` | Force operation without prompts (also recreates immutable/terminating conflicts, like `--force-recreate`) |
| `--force-recreate` | | On apply, recreate objects blocked by an immutable field or a stuck Terminating finalizer |
| `--remote` | `-r` | Provision on a remote VM (activates `spec.provider` + `spec.remote`) |
| `--kubernetes` | | Kubernetes version to use |
| `--cluster` | `-s` | Cluster name to manage (default: `local`) |
| `--config` | | Kind config file path |
| `--domain` | | Domain name override |
| `--domain-sans` | | Domain SANs override |
| `--no-eject` | | Never write embedded framework assets into the project; serve them from a temp dir (env form: `LO_ASSETS_EJECT=never`). See [`lo assets`](#lo-assets) |
| `--no-color` | | No ANSI colour on the terminal (env form: `NO_COLOR`). See [Output](#output) |
| `--quiet` | `-q` | Print errors and warnings only: no `[assets]` eject notices, no `DOMAIN_NAME` notice. Command output on stdout is unchanged. See [Levels](#levels) |
| `--debug` | | On a failure, print the external command line (docker, kind, kubectl, …) and its exit code on stderr. See [Levels](#levels) |

## Output

`lo` decides per stream. When stdout or stderr is not a terminal (a pipe,
a file, CI), the output is plain text. It has no colour and keeps the
`=== … ===` titles and `--- … ---` sections of the bash implementation.
The parity harnesses diff these bytes, and scripts can match on them.

When a stream is a terminal, `lo` renders one house style. Titles and
sections are bold. The `✓ ! ✗ ·` markers and the `[error]`/`[warn]`
prefixes have colour. Tables measure their columns. A command with an
obvious next step ends on a dim `next: lo <cmd>   # why` line. Set
`NO_COLOR` to a non-empty value (see [no-color.org](https://no-color.org)) or pass
`--no-color` to keep the terminal shape without colour. A bare `lo use`
on a terminal opens a select over the domains (see [`lo use`](#lo-use)).

### Levels

| Flag | What prints |
|---|---|
| `-q`, `--quiet` | errors and warnings only. The informational stderr lines (`[assets] ejected …`, `notice: using DOMAIN_NAME=…`) do not print |
| (none) | the command's output, warnings, errors, the notices |
| `-v`, `--verbose` | the above plus the `[debug]` lines (the flag sets `DEBUG=1` for the run, like the bash entrypoint) |
| `--debug` | the above. On a failure, one `[debug] exec: <command line>: exit <code>` line per failed external command |

`-v` and `--debug` combine. No environment variable selects a level. `DEBUG=1` only turns on the `[debug]` lines, as before.

### Output that can quote a value

The output of `kubectl apply` and the diff text of a bootstrap dry run can
quote a value of the manifest, also of a Secret (a field error prints
`Invalid value: <value>`). `lo` keeps this output out of the log at each
level:

- each `kubectl apply` that `lo` runs. These are the applies of the
  bootstrap entries (`lo up`, `lo provision`, `lo bootstrap`), of
  `lo deploy` and of the deploy of the kubehz agent (`lo kubehz deploy`).
  They are also the applies of the capi driver (the namespace, the
  credentials Secret, the CAPI resources and the operator), of the Lo
  driver (the CoreDNS setup and the registry ConfigMaps) and of the
  operator hooks (the CAPI resources and the kubeconfig Secrets). An apply
  prints `✓ <name> · N resources`, and a failed apply prints
  `[error] kapply: kubectl apply failed for <name> (rc=<code>)` with how to
  see the output. This holds for the stdout and the stderr of kubectl. The
  restore applies of a bootstrap entry and the ClusterInventory publish
  print no kubectl output at all;
- the diff of a bootstrap dry run. At debug, a dry run prints the objects
  of the manifest that differ and where the diff text is (see
  [the dry run](../guide/deployment.md)), not the text.

Set `LO_SHOW_SENSITIVE_OUTPUT=1` to print this output: the kubectl output
of an apply, and at debug the diff text. For the bootstrap entries and
`lo deploy`, the output prints in full off a terminal and as its error
lines on a terminal, as `lo` printed it before. `lo` prints a `[warn]` line
before it. Use it only where the log stays with you.

Each `kubectl apply` and `kubectl diff` that `lo` runs has the kubectl user
defaults off (`KUBERC=off` for that kubectl only), so a kuberc file (the
kubectl user preferences) cannot change these calls, for example turn on
`--show-secrets` for a diff. This also holds for the other writes of
kapply (the replace of an object with an immutable field, the finalize of
a namespace, the finalizer patches of the heals and of the preflight), for
the CoreDNS patch and rollout of the Lo driver and for the claim patch of
`lo kubehz claim`. `lo kubehz deploy` runs each of its kubectl calls with
`KUBERC=off`, the reads too, because each read decides the next step of the
deploy. kubectl
v1.33 and later read `KUBERC`; an older kubectl has no kuberc and ignores it.
Your own kubectl calls keep your kuberc.

### The error shape

On a terminal an error that has a next step prints as two lines:

```
error: No cluster.lok8s.yaml or deploy.lok8s.yaml found in clusters/prod.dev/
next: lo init project --cluster prod.dev --driver lo   # write the first spec for prod.dev
```

Off a terminal (a pipe, a script, CI) the same site prints the line it always printed (`[error] …`). Scripts and the parity harnesses match on that line. The shape reaches one site at a time. The first sites are `lo use` and the missing-spec refusals.

### Exit codes

The codes the binary uses today, documented, not renumbered:

| Code | Meaning |
|---|---|
| `0` | success |
| `1` | an error, a parse error, a declined confirmation. The argsh implementation exits `2` on a parse error, with the same message (see [the deviations catalogue](go-migration.md#deviations-catalogue)) |
| `3` | a declined consent gate, or a gate that refused off a terminal (the cloud drivers' infrastructure gate, `lo recover`). Nothing ran, nothing is orphaned |
| `100` | internal: a remote-mode driver signals "the remote handled everything" (see [Remote clusters](#remote-clusters)) |
| `128+n` | the run was interrupted by signal `n` (`130` on Ctrl-C) |
| other | a passthrough of a child's status: `tilt ci`, `tilt doctor`, `kubectl apply`, the image-list `curl`, a bash driver |

### Confirmations, `--yes` and `--force`

On a terminal the destructive commands list what they remove, then ask once. The commands: `lo down`, `lo clean`, `lo destroy` (local driver), `lo registry clean`, `lo image clean`.

```
lo destroy removes:
  kind cluster                     kubehz-dev
  kubeconfig                       .kubeconfig/kubehz-dev.yaml (the file stays, kind drops its context)
  registry containers and volumes  kubehz-registry-build, kubehz-registry-cache, kubehz-registry-io-docker
  TLS certificate volume           kubehz-registry-tls
  proxy container                  kubehz-dev-proxy
Continue? [y/N]
```

The list uses the names the teardown removes: the registry set of the domain, the driver's proxy and certificate volume. The registry names come from the file the last `lo up` recorded (`clusters/<domain>/.registries.json`); the teardown regenerates that file from the spec. A spec change since the last `lo up` shows in the next `lo up`, not in the prompt. Without the file the prompt says that the run names the set from the spec.

`y` or `yes` continues. Any other answer aborts with `aborted: nothing removed` and exit code `1`. Ctrl-C during the prompt exits `130` with nothing removed.

The prompt asks when stdin and stderr are both terminals: `lo down | cat` still asks, `lo down < /dev/null` and a script do not. No environment variable silences it. `--yes` is the only skip. Off a terminal there is no prompt and no new requirement. The command runs as before. A command that refuses (a malformed `.kind`, a non-Lo domain for `registry clean`) refuses before any prompt, and a cloud driver's own gate is the one question of that run.

`--yes` (`-y`) answers the prompt. `--force` (`-f`) overrides a precondition: the cloud drivers' infrastructure gate, the `lo recover` consent, a recreate of an immutable object. Neither flag implies the other. A cloud domain (`kubeone`, `capi`, `kkp`) keeps its own gate (a literal `yes`, or `--force`). `lo down` and `lo destroy` add no second prompt there.

### Output formats

`-o`, `--output text|json|yaml` on the commands that report state. `text` is the default and prints as before. `json` and `yaml` render one document with the same field names (lowerCamel). `yaml` re-encodes the `json` document, so the keys and their order are the same. In `yaml`, a string that a YAML 1.1 reader (PyYAML, or the go-yaml v2 of kubectl) reads as a bool, a null, a number or a time is in double quotes, a key too: `y`, `n`, `yes`, `no`, `on`, `off`, `true`, `false` and `null` in any case, `~`, `=` (PyYAML cannot load it), the empty string, the number forms (binary `0b`, octal `0o` and `0777`, hex `0x`, decimal, sexagesimal such as `1:20`, floats such as `1.5`, `.5` and `1e3`, `.inf`, `.nan`, also with `_` at each place where a YAML 1.1 reader accepts one, such as `1_000`, `-_1`, `0_x1f` or `1e_+3`), and the dates and times such as `2026-11-20`, `2026-11-20T10:00:00Z` and `2026-11-20 10:00:00 +01:00`. A real bool, null or number stays plain. The bash implementation of `lo kubehz space` and `lo kubehz cluster` quotes the same set.

| Command | Document | Example |
|---|---|---|
| `lo use -o json` | `{active, domains: [{name, kind, clusterRef?}]}` | `{"active":"kubehz.dev","domains":[{"name":"kubehz.dev","kind":"lo"},{"name":"kubehz.cloud","kind":"deploy","clusterRef":"kubehz.in.net"}]}` |
| `lo status -o json` | `{domain, driver, cluster: [lines], nodes: [{name, ready, roles, kubeletVersion, internalIP}], inventory, targets: [], artifactsBuilt, tilt: {running, pid?}}` | `{"domain":"kubehz.dev","driver":"lo","cluster":["kind cluster kubehz-dev: running"],"nodes":[{"name":"kubehz-dev-control-plane","ready":true,"roles":"control-plane","kubeletVersion":"v1.31.12","internalIP":"10.125.125.2"}],"inventory":null,"targets":["networking"],"artifactsBuilt":true,"tilt":{"running":true,"pid":"4242"}}` |
| `lo addons -o json` | `[{name, type, version, chart?, repository?, origin, path}]` | `[{"name":"cilium","type":"khelm","version":"1.16.5","chart":"cilium","repository":"https://helm.cilium.io","origin":"builtin","path":"/tmp/lo-assets-1/addons/cilium"}]` |
| `lo assets list -o yaml` | the `--json` document (`--json` is `-o json`. `--json` with `-o yaml` is an error) (`{lo, assets: [{rel, kind, origin, drifted, version, marker, files, path}]}`) as yaml | `lo: 0.5.0` / `assets:` / `  - rel: addons/cilium` … |
| `lo registry status -o json` | `{domain, registries: [{name, scope, container, endpoint, running, reachable, state}]}` | `{"domain":"kubehz.dev","registries":[{"name":"build","scope":"project","container":"kubehz-registry-build","endpoint":"https://10.125.125.101:5000","running":true,"reachable":true,"state":"3 repos"}]}` |
| `lo version -o json` | `{lok8s, build, tools: [{name, version, path}]}` | `{"lok8s":"0.5.0","build":"core","tools":[{"name":"kubectl","version":"v1.31.0","path":".bin/kubectl"}]}` |
| `lo doctor -o json` | `{domain, ok, sections: [{name, checks: [{status: ok\|warn\|bad\|info, message}]}]}` | `{"domain":"kubehz.dev","ok":false,"sections":[{"name":"tools","checks":[{"status":"bad","message":"kind: missing (b install)"}]}]}` |
| `lo kubehz space list -o json` | `{spaces: [{id, name, slug, status, maxNodes, maxNamespaces, maxObjectKiB, nodeCount, namespaces, leaseExpiresAt, createdAt}]}` (`space get`: one record plus `endpoint` and `nodes: [{name, status}]`. `space create`: one record.) | `{"spaces":[{"id":"sp-1a2b3c4d","name":"CI run","slug":"ci-1234","status":"Active","maxNodes":1,"maxNamespaces":1,"maxObjectKiB":256,"nodeCount":0,"namespaces":["ci-1234"],"leaseExpiresAt":"2026-10-04T14:00:00.000Z","createdAt":"2026-10-04T12:00:00.000Z"}]}` |
| `lo kubehz cluster list -o json` | `{clusters: [{id, domain, hosting, status, region, kubernetesVersion, controlPlaneReplicas, apiEndpoint, health, leaseExpiresAt, createdAt}]}` (`cluster get`: one record.) | `{"clusters":[{"id":"cl-1a2b3c4d","domain":"ci.example.org","hosting":"hosted","status":"Running","region":"fsn1","kubernetesVersion":"v1.34.1","controlPlaneReplicas":1,"apiEndpoint":"https://203.0.113.7:6443","health":"healthy","leaseExpiresAt":null,"createdAt":"2026-10-04T12:00:00.000Z"}]}` |
| `lo kubehz space\|cluster lease -o json` | `{id, leaseExpiresAt}`. `space delete`: `{id, status}`. `space\|cluster kubeconfig`: `{id, file}`. | `{"id":"sp-1a2b3c4d","leaseExpiresAt":"2026-10-04T18:00:00.000Z"}` |

Both implementations print the same `lo kubehz space` and `lo kubehz cluster` documents. A field that the api leaves out is `null`. Every string from the api loses the characters of an explicit list: the control characters (C0, DEL, C1), U+2028, U+2029, and the bidi, zero-width and invisible characters that [the agent tools guide](../guide/kubehz.md#agent-tools) names. In `yaml`, both implementations put the strings of the YAML 1.1 set above (such as `yes`, `off`, `0777`, `1:20` or `2026-11-20`) in double quotes.

`lo status -o json` runs `kubectl get nodes -o json` in place of the wide table. `inventory` is the `ClusterInventory/cluster` object, or `null`. `lo doctor -o json` keeps the exit code of the text form. `lo addons <name>` and `lo addons --detail` have no structured form.

## Commands

### lo up

Start a cluster with Tilt.

```bash
lo up [--open-tilt|-o] [--remote|-r]
lo up --ci [--timeout|-t <duration>]     # headless: build + deploy + wait, real exit status
```

Needs `clusters/<domain>/cluster.lok8s.yaml` (or a `deploy.lok8s.yaml` with a `clusterRef`): the provision dispatch reads the spec first and stops with `No cluster.lok8s.yaml or deploy.lok8s.yaml found` when neither exists. There is no spec-less fallback.

Steps: provision the cluster, apply the `spec.bootstrap` addons in order (the framework bootstrap), start Tilt.

With `spec.registries.tls: true` (the default), the first run of a registry set mints its TLS certificate into the docker volume `<network>-registry-tls`. Every later run reads the certificate from the volume. It mints again only when the registry set changed. See [`lo registry tls`](#lo-registry-tls).

With `--remote`: provisions a VM via `spec.provider`, then runs kind on the remote Docker host. See [Remote clusters](#remote-clusters) below.

| Flag | Description |
|------|-------------|
| `--open-tilt`, `-o` | Open the Tilt UI in a browser after startup |
| `--ci` | Headless: after provisioning, run `tilt ci` in the foreground (build + deploy + wait for Ready) instead of a backgrounded `tilt up`. No TTY, no browser. `lo up` exits with `tilt ci`'s status, so a non-zero exit means the stack did not converge |
| `--timeout`, `-t` | Readiness timeout for `--ci` (e.g. `300s`, `10m`); passed to `tilt ci --timeout` |
| `--print-token` | Also print the one-time claim ticket of a claim key registration when stdout is not a terminal, or in a CI run (`LOK8S_NONINTERACTIVE` nonempty, or `CI` nonempty and not `false`). That output then holds a secret: anyone who has the ticket can claim the cluster. See [the claim ticket](../guide/kubehz.md#registration) |

### lo down

Stop the cluster and Tilt.

```bash
lo down
```

Stops Tilt and deletes the kind cluster. The sharing mode decides what happens
to the registries. A **non-shared** setup (the default) is project-local with
nothing to reuse, so `lo down` tears down its registry containers (the named
volumes, and thus the build cache, stay). A **shared** setup (opt-in) stays
running: the pull-through mirrors get reused across clusters, and a warm
`build`/`cache` speeds up the next `lo up` (remove them with `lo registry down`,
or `lo registry clean --shared` to drop volumes too).

### lo clean

Clean up local volumes and optionally prune Docker.

```bash
lo clean [--all|-a]
```

Stops Tilt, deletes the kind cluster, removes cluster-prefixed Docker volumes, and cleans registries.

| Flag | Description |
|------|-------------|
| `--all`, `-a` | Also run `docker system prune -f` |

### lo provision

Provision a cluster through the full lifecycle.

```bash
lo provision [--domain <domain>] [--bootstrap|-b] [--force|-f] [--remote|-r]
```

Resolves the cluster spec, sources the driver contract, calls `driver::provision`, then runs `bootstrap::apply` to apply `spec.bootstrap` addons in order with health waits between stages.

With `--remote`: loads `spec.provider`, provisions the cloud VM, then either sets `DOCKER_HOST` to the remote Docker (docker mode) or syncs the repo and runs `lo provision` on the VM (CI mode). See [Remote clusters](#remote-clusters).

| Flag | Description |
|------|-------------|
| `--bootstrap`, `-b` | Re-apply `spec.bootstrap` only, on an existing cluster (skip the infra reconcile) |
| `--force`, `-f` | Global flag: skip the real-infrastructure confirmation prompt (cloud drivers) |
| `--print-token` | Also print the one-time claim ticket of a claim key registration when stdout is not a terminal, or in a CI run (`LOK8S_NONINTERACTIVE` nonempty, or `CI` nonempty and not `false`). That output then holds a secret: anyone who has the ticket can claim the cluster. See [the claim ticket](../guide/kubehz.md#registration) |
| `--trust-host-key <name>=SHA256:<fingerprint>` | KubeOne: take the ssh host key of a host with no pin in `host-keys.yaml` when its SHA256 fingerprint is the given one, and record it there. Another key stops the run. Repeatable. See [SSH host keys](../guide/security.md#ssh-host-keys) |
| `--accept-new-host-keys` | KubeOne: take the ssh host key of each host with no pin on first use, with no check, and record it. For the first provision of a new cluster. Refused when each host has a pin |

On KubeOne, each host needs a pinned ssh host key in
`clusters/<domain>/host-keys.yaml`. A host with no pin stops the run before
`kubeone apply`. See [SSH host keys](../guide/security.md#ssh-host-keys).

### lo bootstrap

Apply or re-apply bootstrap addons without full re-provisioning.

```bash
lo bootstrap [--domain <domain>]
```

Reads `spec.bootstrap` from the cluster spec and applies each addon in order. Useful after changing bootstrap entries or updating addon values. Addons resolve to `.lok8s/addons/<name>/` (framework) or `clusters/<domain>/targets/<path>` (cluster-specific). See [Bootstrap Addons](../guide/addons.md).

### lo build

Render the domain kustomization into one artifact.

```bash
lo build [--domain <domain>] [--cluster-override <domain>]
```

Runs `kustomize build --enable-alpha-plugins` on the domain's own kustomization (`clusters/<domain>/kustomization.yaml`) and writes ONE `clusters/<domain>/artifacts.yaml`. The domain kustomization composes the targets it wants, in order (local and shared):

```yaml
# clusters/<domain>/kustomization.yaml
resources:
  - ./targets/networking      # domain-local target
  - ../../.targets/monitoring  # shared target
```

A referenced target that does not exist is a clear `kustomize build` error. There is no per-target loop and no `artifacts/<target>/` output: target selection and ordering live in the kustomization you author.

### lo deploy

Deploy the domain artifact to a cluster.

```bash
lo deploy [--domain <domain>] [--cluster-override <domain>] [-l|--label key=value]
```

Applies the single `clusters/<domain>/artifacts.yaml`: CRDs first (server-side apply + wait for Established), then the rest (server-side apply + a scoped wait for the manifest's own workloads to become ready). Run `lo build` first.

Selective deploy is **opt-in**: pass `-l key=value` to apply only the objects carrying that label, e.g. `lo deploy -l lok8s.dev/name=zitadel`. It requires you to have labelled the targets you want to address (kustomize `labels:` or `metadata.labels`); without a match it is a graceful no-op. The key may be a bare key or a namespaced one (`lok8s.dev/name`).

| Flag | Description |
|------|-------------|
| `-l`, `--label` | Only deploy objects carrying this `key=value` label (opt-in selective deploy) |
| `--cluster-override` | Override the cluster domain used for kubeconfig resolution (deploy domains) |

### lo destroy

Destroy a cluster.

```bash
lo destroy [--domain <domain>] [--confirm-cluster <cluster_name>]
```

Calls `driver::destroy` from the appropriate driver contract.

With the `kubeone` driver, the destroy first runs `kubeone reset` on the
nodes. That call reads the pinned host keys of `host-keys.yaml` (see
[SSH host keys](../guide/security.md#ssh-host-keys)). Without pins, destroy
skips the node reset and deletes the infrastructure: the error names each
host without a pin and the capture command, and a warning says that the
destroy goes on.

With `--remote`, a provider that deletes by a cluster name (the hetzner
provider deletes each resource in the token's project that carries
`lok8s.dev/cluster=<cluster_name>` and the owner mark of the cluster, see
[the owner mark](../guide/deployment.md#hetzner-owner-mark)) gets a guard
before anything is deleted:

1. The provider finds its resources by the `cluster_name`, so a descriptor
   without `cluster_name` is refused. The destroy also stops before it
   shows anything when the plan of the provider has a NUL byte. It also
   stops when the plan names a `cluster_name` that a message cannot show as
   it is. Such a name has a control, separator, bidi or invisible character
   (a character that the plan shows as `?`, see
   [the owner mark](../guide/deployment.md#hetzner-owner-mark)), a
   backslash, U+FFFD or a byte that is not UTF-8. You type the
   `cluster_name` to confirm, so the destroy shows it only as it is.
2. When another domain under `clusters/` has the same `cluster_name`
   (`hetzner.json`, the `spec.provider.configRef` file or an inline
   `spec.provider.config`), the destroy stops. The resources of both
   domains carry the same cluster label. Only the owner mark keeps them
   apart: a resource of the other domain with a wrong mark (for example,
   from an `add-label` command that was run for the wrong domain) would be
   deleted. The destroy also stops when the provider config of another
   domain has a merge key (`<<`) or an alias as a key (`*name : value`) on
   the path to its `cluster_name`: the top of the file, or `spec`,
   `spec.provider` or `spec.provider.config` of `cluster.lok8s.yaml`. YAML
   readers give different names for a merged `cluster_name` or for an alias
   as a key, so `lo` cannot compare it. Write `cluster_name` as a literal
   key. A key with the tag `!!merge` is a merge key too. An alias as a key
   counts whatever it names, and an alias on the path counts with the
   mapping that it names. When a key name is twice in one mapping, `lo`
   reads the last entry, as yq does. An alias on the path in a file with a
   key name twice in one mapping also stops the destroy: yq skips the
   earlier entries of such a name, so the bash implementation cannot
   always find the mapping that the alias names. Remove that alias, or
   write each key of that file once. The destroy also stops
   when `lo` cannot list or search a directory that it must read:
   `clusters/`, the
   directory of a domain, or a directory on the way to a
   `spec.provider.configRef` file. The message names that directory.
3. The destroy lists the resources that the provider would delete. When a
   list fails, the destroy stops.
4. On a terminal, type the `cluster_name` to continue. Off a terminal, pass
   it with `--confirm-cluster <cluster_name>`. `--force` does not replace
   it. A refusal exits `3` and deletes nothing.
5. The provider then deletes only the listed resources that still carry the
   label and the mark. A resource that is new since the confirmation stays, with a
   warning. `LOK8S_DESTROY_PLAN` carries the list to the provider; only this
   guard sets it, and `lo` clears an inherited value.

This guard replaces the `yes` prompt for such a provider. It runs for the
`lo` driver and a KubeOne cluster that is not hosted (the drivers that
destroy through the provider). `--confirm-cluster` on a destroy without the
guard (no `-r`, a hosted or a `capi`/`kkp` cluster) is refused with exit
code `1`. The guard sees only the `clusters/` of this checkout.
`lo recover` refuses a shared `cluster_name` and such a merge key in the
same way, before its doctor and its consent.

`lo init cluster` refuses a domain whose cluster name (the first label of
the domain) another domain already uses as its `metadata.name` or its
`cluster_name`. A merge key (`<<`) or an alias as a key on the path to one
of these names in another domain stops it too, and so does an alias on
that path in a file with a key name twice in one mapping.

### lo recover

Rebuild a cluster **from bare metal** (disaster recovery). Orchestrates
`resolve → preflight → doctor → consent → rebuild → provision → verify`, reusing the provider's
`provider::rebuild` node reset and a fresh `lo provision` (incl. the bare-metal
`#wipe-devices` wipe). Requires a **cluster** domain whose provider implements
`provider::rebuild`. Restores the cluster, not application data. See
[Disaster Recovery](../guide/recover.md) and [Backups](../guide/backups.md).

```bash
lo recover <domain>                 # full recovery (prompts once to confirm)
lo recover <domain> --dry-run       # preview the rebuild plan; change nothing
lo recover <domain> --skip-rebuild  # re-provision + verify only
lo recover <domain> --force         # skip the confirmation prompt
```

Name the target: the positional `<domain>` is the documented form and outranks `--domain` and the active domain. A command that reimages a fleet must not inherit whatever `.active` points at mid-incident. Omitting both falls back to `--domain`, then the active domain.

| Flag | Description |
|------|-------------|
| `--dry-run` | Run doctor + the `provider::rebuild` plan under `CLOUD_DRY_RUN` (reimages nothing), then stop before provision. |
| `--skip-rebuild` | Skip the node rebuild: run `lo provision` + verify only. |
| `--allow-unpinned-submodules` | Warn, do not stop, when a submodule is not at its pinned commit or has changes. The check runs before the rebuild (the preflight) and in the provision. Default: stop before the rebuild (a kind cluster only warns). |
| `--trust-host-key <name>=SHA256:<fingerprint>` | KubeOne: in the provision phase, as for `lo provision`. Repeatable. The values are checked before the rebuild. |
| `--accept-new-host-keys` | KubeOne: in the provision phase, as for `lo provision`. |
| `--force`, `-f` | Global flag: skip the destructive-consent prompt (also honored via `LOK8S_NONINTERACTIVE=1`). |

The destructive-consent prompt is **the** guard and lives in the command;
`provider::doctor` only advises, and `provider::rebuild` enforces via its own
atomic preflight. `--dry-run` is genuinely safe (it reimages nothing).

### lo kubeone host-keys

Pin the ssh host keys of the hosts of a KubeOne cluster in
`clusters/<domain>/host-keys.yaml`. Go only. See
[SSH host keys](../guide/security.md#ssh-host-keys).

```bash
lo kubeone host-keys capture --domain <domain>                # each host that is a Ready Node
lo kubeone host-keys capture --domain <domain> --node <name>  # one host
lo kubeone host-keys forget <name> --domain <domain>          # remove a pin (after a rebuild)
```

`capture` reads the ECDSA host key of each host through the Kubernetes API:
one short read-only pod per Node in `kube-system`, and the key from the pod
status. It prints the name, the SHA256 fingerprint and `new` or `unchanged`
of each host, and writes the new pins. It never replaces a pin: a Node that
reports another key stops the run, and nothing is written.

| Flag | Description |
|------|-------------|
| `--node <name>` | `capture`: only this host (a server name of the descriptor that is a Ready Node). Repeatable. A host that is not a Ready Node stops the run. Without it, such a host is skipped with a warning |

### lo init

Scaffold lok8s config from a correct template, so nothing is hand-written from imagination.

```bash
lo init                                  # on a terminal: the screens; otherwise: this help
lo init --plan                           # what lo init sees here and offers, as text; writes nothing
lo init cluster [domain] [--driver lo|kubeone|capi|kkp|kubehz-hosted] [--no-active] [--force]
lo init service [name] [--path <dir>] [--force]
lo init test [--path <dir>] [--force]
lo init project [name] [--path <dir>] [--force] [--env mise|direnv|none] [--cluster <domain> --driver <driver>] [--implementation go|bash]
```

**Bare `lo init`** on a terminal (stdin and stdout are both a TTY, `CI` is unset, no `--yes`) has two modes. Where you stand selects the mode. Off a terminal, under `CI`, or with `--yes`, it prints this help and exits 0, as it always did.

**Without a project here** (an empty directory, a directory without a project, a place below a git root without a project), or **in a project without a git repository**, `lo init` prints one welcome line and then the bootstrap screen. Every value on the screen has a default: the project name (the directory's name, or the project's), the first cluster domain (`<name>.dev`; none when the project has clusters), the driver (`lo`), the environment file (`mise.toml`, or the one that exists), the toolchain (an install now, with the count of pinned tools; in a project only when a pin is missing) and `git init` (when git exists and there is no repository). In a project the scaffold keeps every existing file, and the screen lists only the files the project lacks. Under the values, the screen lists the files it writes (`writes`), the commands it runs (`runs`) and, dim, the equivalent commands (`equivalent`). Then it asks one thing: `Create`, `Change details` or `Cancel`. `Change details` turns the values into fields, one per row. A help line under each field says what the value is and gives an example. Then the screen appears again. `Create` runs the plan and continues in project mode, with the card refreshed and a result line under it. `lo init` writes nothing before `Create`. `Cancel` and `Esc` write nothing and exit 1; `Ctrl-C` writes nothing and exits 130. A failed step does not end the run: project mode shows `failed` and `not run` rows under the card.

**In a project**, `lo init` runs project mode: the card, then one choice from what the project state allows, until `Exit`. The card has the layout of the `lo up` header: one row per fact, the key on the left, the values joined with `·`. The first row is the project: its name, the implementation, the branch and the count of uncommitted paths. The next rows are the clusters (grouped by driver, the active domain first), the toolchain (`.bin/b.yaml` and the count of pinned tools, or the count of missing ones), the environment file (and the bash tree, when present), `services.yaml` and `tests/`. A row that starts with `!` needs an action; the command is in the list's `equivalent` row and in `--plan`. The card prints a path in two cases only: the working directory is not the project root (`directory`, relative to the root), or the repository root is not the project root (`repository`). On a terminal the keys are dim and the `!` is yellow. Off a terminal the card is plain text.

The list offers `Add a cluster`, `Add a service`, `Add the test suite` (when there is no `tests/`), `Install the toolchain` (when `.bin/b.yaml` is missing or unreadable, or a pinned tool is missing, with the count of missing tools), `Set the active domain` (with several clusters, or when `clusters/.active` is absent or names a cluster without a spec), `Eject the bash tree` (when `.lok8s/lo` is absent) or `Switch implementation` (when it is present), and `Exit`. A new cluster becomes the active domain when the project has no valid one. An entry opens its screen: the values (prefilled, or a question when the screen needs one), `writes`, `runs`, `equivalent`, then `Create`, `Change details`, `Cancel`. When the action is done, `lo init` reads the state again and prints the card again, with a one-line result under it (`added  clusters/staging.dev/cluster.lok8s.yaml · active`). `Cancel` returns to the list. `Exit` prints the `next` line and exits 0. The `next` line names the step the state calls for: `lo toolchain install`, `lo init cluster`, `lo use <domain>`, `lo assets diff`, `lo up`, or `lo status`. `Esc` on the list exits 0 too; `Ctrl-C` exits 130. An action writes only on its `Create`, so an exit never leaves a half-written state. Two `lo init` runs in the same project are not locked against each other: the last write to `clusters/.active` wins.

Every entry has a verb. A script runs the verb instead, and the dim `equivalent` row of the screen prints it: `lo init cluster`, `lo init service`, `lo init test`, `lo toolchain install`, `lo use`, `lo assets eject bash`, `lo init project --implementation`. The screens and the verbs run the same functions. No screen overwrites an existing file, and the screen lists a cluster spec that exists as kept. When a step fails, `lo init` prints the failed command and the commands not run, so you can continue by hand.

The project root is the nearest `clusters/` directory or `kind: Project` `lok8s.yaml` above the working directory (the same walk every command uses). An exported `PATH_BASE` does not move it: the screens act where you stand. Below the root (a subdirectory, a service directory, a submodule under the umbrella project) the card names the position, and project mode acts on the umbrella project.

| Flag | Description |
|------|-------------|
| `--plan` | Print the mode's screen as text: the welcome and the bootstrap screen, or the card with the list and the next step. Exits 0, writes nothing, works off a terminal. |
| `--yes`, `-y` | Never ask: print the help instead of the screens (scripts, CI). |
| `--dry-run`, `-n` | The same as `--plan`. |

The forms use the CLI's one huh theme (see [Output](#output)): the title, the selection cursor and the chosen options in the doctor green.

**`lo init cluster [domain]`** (Go-only) writes `clusters/<domain>/cluster.lok8s.yaml` for `--driver` (default `lo`, the same file `lo init project --cluster` writes, see below) and makes the domain the active one (`lo use`). `--no-active` keeps the active domain. On a terminal without `--yes` it opens its screen first. The screen asks for the domain and the driver when the command line does not give them, shows `active` as a row you can change in the details, and writes on `Create`. Off a terminal, the command needs the domain.

**`lo init project [name]`** writes the smallest project the binary needs, and nothing else: `clusters/` (one directory per domain goes here), a project-root `lok8s.yaml` (`kind: Project`, the marker `lo` resolves the root from; a service's `kind: Service` file is not one, so `lo` keeps walking up from inside a service directory), the `.gitignore` entries for the toolchain, kubeconfigs, built plugins and secret stores, and one shell environment file (`--env`). It uses no network and writes **no `.lok8s/` tree** (the framework assets a cluster references are embedded in the binary and ejected into `.lok8s/` on first use; see [`lo assets`](#lo-assets)) and no `.bin/`: the toolchain is the next step it prints, [`lo toolchain install`](#lo-toolchain). A re-run keeps every existing file (`--force` overwrites; `.gitignore` is only appended to). `name` defaults to the directory name. The target is the working directory (`--path` names another), never the ambient `PATH_BASE` of a direnv/mise shell.

`--env` selects the shell environment file: `mise` (default) writes a `mise.toml` whose `[env]` puts `.bin` on `PATH` via `mise activate` (and shows how to let mise bootstrap `b` itself); `direnv` writes an `.envrc` with `PATH_add .bin`; `none` writes neither (CI). One file per project: the old `both` is refused with an error that names the two valid values. The two files render one data structure, so they say the same thing, and neither pins any `PATH_*` variable: the binary resolves the project from `lok8s.yaml`, and an ambient `PATH_BASE` redirects runs into whatever project it points at. After `mise trust` / `direnv allow`, `lo` and the b-managed tools are on `PATH`.

`--cluster <domain>` also writes the first cluster spec, `clusters/<domain>/cluster.lok8s.yaml`: the minimal file the readers accept (`apiVersion`, `kind`, `metadata.name` from the domain's first label, `spec.cluster.domain`, `spec.bootstrap`), in the shape [Cluster specs](specs.md) documents. `--driver` selects the kind: `lo` (kind on local Docker, the default), `kubeone`, `capi`, `kkp`, or `kubehz-hosted`. The `lo` file makes the `cilium` default explicit, because kind ships no CNI. The `kubehz-hosted` file is a `KubeOne` spec with `spec.kubehz.hosting: hosted` and the platform API URL. The two `KubeOne` files carry `spec.kubernetes.version` and `spec.provider` as commented stubs with the documented example values, under a "fill in before `lo provision`" header. The domain must match the rule `lo use` applies. `lo lint` accepts every file this writes. On an existing project, `lo init project --env none --cluster <domain> --driver <driver>` adds a spec and keeps everything else.

`--implementation go|bash` sets `spec.implementation.default` in `lok8s.yaml` (see [Choosing the implementation](#choosing-the-implementation)). The file is created when it is missing; an existing file keeps its comments and its other keys. This is the verb behind project mode's `Switch implementation`; `lo assets eject bash` (project mode's `Eject the bash tree`) is the step before it when the project has no bash tree.

**`lo init service [name]`** scaffolds a bare per-service `lok8s.yaml` (shaped to pass the per-service validator), registers it in the project-root `services.yaml`, and ensures the project Tiltfile is the canonical 2-line loader. On a terminal without `--yes` it opens its screen first and asks for the name when the command line does not give it. Off a terminal it runs as before and needs the name.

**`lo init test`** scaffolds a domain-parameterized [Playwright](https://playwright.dev) integration suite into `tests/` (default; override with `--path`). The generated suite is project- and domain-agnostic: it runs the SAME specs against your dev cluster, staging, and production by changing only `LOK8S_TEST_DOMAIN`. See [Testing](../guide/testing.md). It refuses to overwrite a non-empty directory unless `--force` (and even then copies file-by-file, preserving local additions). On a terminal without `--yes` it opens its screen first. Off a terminal it runs as before.

| Flag | Description |
|------|-------------|
| `--path`, `-p` | Target directory (project dir / service dir / `tests/` dir) |
| `--force`, `-f` | Overwrite existing files / non-empty target |
| `--driver` | `cluster`, `project --cluster`: the driver of the spec |
| `--no-active` | `cluster`: write the spec only, keep the active domain |
| `--yes`, `-y`, `--plan`, `--dry-run`, `-n` | `cluster`, `service`, `test`: run with the values given and ask nothing; or print the screen as text and write nothing |
| `--env` | `project`: the environment file, `mise` (default), `direnv` or `none` |
| `--cluster`, `--driver` | `project`: also write `clusters/<domain>/cluster.lok8s.yaml` for that driver |
| `--implementation` | `project`: set `spec.implementation.default` (`go` or `bash`) in `lok8s.yaml` |

### lo toolchain

Install the pinned project toolchain with [`b`](https://github.com/fentas/b), and verify it. Go-only: the bash tree gets its toolchain from the b profile and has no such step.

```bash
lo toolchain install [--path <dir>] [--groups core,local[,cloud][,bash]] [--dry-run]
lo toolchain doctor
```

**`lo toolchain install`** runs four steps. The project is the nearest `kind: Project` `lok8s.yaml` (or `clusters/`) above the working directory, never the ambient `PATH_BASE` of a direnv/mise shell; `--path` names one explicitly.

1. `.bin/b.yaml` from a template whose pins are the releases this `lo` was built and byte-parity-tested against: `kustomize` v5.8.1 (the CLI built from the kustomize API `lo-full` links), `github.com/mgoltzsche/khelm` v2.9.0 installed as the `ChartRenderer` exec plugin under `.kustomize/`, and `github.com/kernpilot/lok8s`'s `kustomize-secret-*` asset at **this `lo`'s own version** installed as the `secrets.lok8s.dev` Secret plugin. The other entries are `kubectl` (group `core`), `kind`/`tilt`/`mkcert` (group `local`, on by default), `kubeone`/`hcloud` (group `cloud`, opt-in) and `argsh`/`yq`/`jq`/`envsubst`/`sops`/`ssh-to-age` (group `bash`, opt-in). The template writes entries outside the selected groups commented out. `go test` checks the pins against `go.mod` (`internal/toolchain`), so the template cannot lag the binary. `kubectl`, `kind` and `yq` are pinned too. The other entries float, and `internal/toolchain/pins.go` names each one with its reason. The contributor `.bin/b.yaml` of this repository pins `kubectl`, `kind` and `yq` the same way. The `bash` group is the runtime of the frozen bash implementation (a command routed to bash, see [Choosing the implementation](#choosing-the-implementation)) and of the provider plugins. The binary does not need those tools for its own paths. The bash tree itself ships inside the binary (see [`lo assets`](#lo-assets)). **An existing `.bin/b.yaml` is never overwritten**: a unified diff against the template is printed with the instructions (move it aside and re-run, or merge the pins by hand). Of the `b.yaml` entries, `lo toolchain doctor` checks only the render tools against their pins. It also checks that `.bin/b` is not older than the b this `lo` ships.
2. The `.gitignore` entries (`.bin/*` with `b.yaml`/`b.lock` kept, `.kustomize/`, …).
3. `b` itself into `.bin/b` when absent, from b's own release tarball (`b-<os>-<arch>.tar.gz`, the same asset b's installer and `b install b` resolve), pinned to a release whose SHA-256 sums are recorded in the binary from that release's published `checksums.txt`; downloaded over https to a temp file, verified, and only then extracted. A redirect off https and an oversized archive or `b` member are refused. Never `curl | sh`. An existing `.bin/b` stays, also when it is older than the pinned release: `lo toolchain doctor` warns about it, and `.bin/b update b` updates it. `GITHUB_TOKEN` is passed through when set (b works token-free for public sources). b publishes no darwin build: on macOS the command stops with the manual-install pointer ([binary.help](https://binary.help)); put `b` on `PATH` or at `.bin/b` and re-run.
4. `.bin/b install` in the project (`PATH_BIN=.bin`), so every binary lands in `.bin/` and the two plugins under `.kustomize/`.

`--dry-run` prints each step (the diff, the download URL and expected sum, the install command) and touches neither the tree nor the network.

**`lo toolchain doctor`** prints the toolchain section of [`lo doctor`](#lo-doctor) on its own: `.bin/b` with its version, then `kustomize`, the khelm `ChartRenderer` and the `secrets.lok8s.dev` Secret plugin, each against its pin. No marker and no flag gate it. It takes the project of the current shell (an exported `PATH_BASE` wins, else the nearest project above the working directory), like `lo doctor`; `install` resolves from the working directory only. The exit code is `1` when a tool this build execs is missing (`lo` core); `lo-full` only warns about the render tools.

`lo init toolchain` is the old name of `lo toolchain install`. It stays for one release as a hidden alias: same flags, same output, plus one hint line on stderr. Use the new name.
**A minimal project.** Two files are enough for `lo up`: the project file and one cluster spec. The Lo driver fills the rest from documented defaults (see [Cluster specs](specs.md#default-resolution)); `lo lint --notes` names the keys you can drop because they equal a default.

```
my-project/
  lok8s.yaml                          # kind: Project, metadata.name
  clusters/
    demo.dev/
      cluster.lok8s.yaml              # kind: Lo, metadata.name, spec.cluster.domain, spec.bootstrap
```

```bash
mkdir my-project && cd my-project
lo init project                       # the two directories above, .gitignore entries, mise.toml
lo toolchain install                  # .bin/b.yaml, b, the pinned toolchain (the one network step)
$EDITOR clusters/demo.dev/cluster.lok8s.yaml
lo use demo.dev && lo up
```

### lo use

Set or show the active domain.

```bash
lo use [domain]
```

Without arguments: shows the active domain and lists all available domains with their kind types. With a domain argument: validates the domain directory exists and writes it to `clusters/.active`.

On a terminal (stdin and stdout), a bare `lo use` opens a select instead of the listing. It lists every domain with its driver (or `Deploy -> <ref>`) and preselects the active one. Enter sets the choice, the same as `lo use <domain>`. Esc or Ctrl-C leaves the active domain as it is (exit 0, no output). Without a cluster it prints `no clusters yet` and points at `lo init` (exit 1). Piped, the listing is unchanged. For an unknown domain on a terminal, the error names the closest domain and lists the available ones.

### lo lint

Validate domain structure and specs.

```bash
lo lint [--domain <domain>] [--notes]
```

Checks:
- Each domain has `cluster.lok8s.yaml` or `deploy.lok8s.yaml`
- The spec file holds one YAML document: see [One YAML document per spec file](specs.md#one-document). Another layout is one error that names the lines to remove, and no other check runs on that domain. Every other command that reads the spec refuses it too
- The `kind` of the spec is a driver name as plain text: see the rules for `kind` in [Cluster specs](specs.md). Another shape is one error, and the checks of the driver (`spec.kubernetes.version`, `spec.network.dnsSearch` and `spec.bootstrap`) do not run on that domain. `lo provision` and `lo bootstrap` refuse such a spec too
- The required fields `kind`, `apiVersion` and `metadata.name`, and `spec.clusterRef` of a deploy spec. A cluster spec with neither `spec.kind` nor `kind` gets a warning. A field that is null or a boolean false (`false`, `False`, `FALSE`, or a tagged `!!bool` such as `!!bool no`) counts as missing, as with yq's `//`. A quoted `"false"` is text, so it counts as a value. lo reads these fields through merge keys (`<<`), as yq does: an own key wins over a merge key. On the path to these fields, the document, `metadata`, `spec` and `spec.clusterRef` must be maps or null. A list or a scalar there, also a boolean false, is one error of each check that reads through it. Then lint does not check these fields. Thus `spec.clusterRef: false` is this error, and not a missing `spec.clusterRef`. The required fields and `spec.clusterRef` are two checks. So a deploy spec whose document is a list or a scalar gets two errors. Merge keys on the path to these fields that form a cycle, or that need more than 10000 map reads, are one error too. The bash implementation reads each field with the limits of the version read (10 s, 256 MiB)
- A `Lo` cluster's `spec.kubernetes.version`, when set, is a kind node image tag (any OCI tag, with an optional `@sha256:<digest>`), and the spec can be read: see [Kubernetes version (Lo)](specs.md#kubernetes-version-lo). `lo provision` refuses a different value before it creates a docker network or a container
- Each `spec.bootstrap` entry resolves to an existing driver addon directory or user path
- Kustomization files under `targets/` reference existing resources
- A Lo spec's `spec.network.dnsSearch` passes the driver's own check: one error per bad entry, the same line `lo up` prints (see [Host DNS search domains](../guide/local-dev.md#host-dns-search-domains))
- Secrets: committed encrypted (`.enc` present and current), and no per-domain secret is shadowed in the deprecated flat `.secrets/` store (identical copy = stale duplicate; differing copy = active drift)

`--format text|editor|github` (Go-only) selects the shape of a finding line. `text` prints as before. `editor` prints `<file>:<line>: [error] <message>`, the shape Vim, Emacs and the IDEs jump to. `github` prints `::error file=<file>,line=<line>::<message>`, the workflow command GitHub Actions turns into an annotation. The file is the path the finding names, else the spec file of the domain. The line is the one the message names, else `1` (the checks work per file). Under `GITHUB_ACTIONS=true` with the process stdout off a terminal (a workflow step) the default is `github`. The environment selects a shape of the same findings, never a code path, and `--format text` overrides it. The auto-select reads the real stdout only: a caller that supplies its own writer (the MCP server, a test) gets `text`. The exit code is the same in every format.

```bash
lo lint --format editor        # file:line: [level] message
lo lint --format github        # ::error file=…,line=…::message (the default in a GitHub Actions job)
```

`--notes` (Go-only) adds an advisory per Lo cluster spec key whose value equals its documented default (see [Cluster specs](specs.md#default-resolution)): `spec.nodes.controlPlane: 1`, `spec.runtime: kind`, `spec.network.dnsSearch: []`, and `spec.registries.mirrors` when the list is exactly the four default mirrors on their standard URLs. Each prints as `[note] <file>: <key> equals the default (<value>); you can drop it` on stdout. It is advice only: no finding, the exit code is unchanged, and the spec is never edited. The flag is opt-in because the bash lint prints no such line and the parity harnesses diff every lint case byte for byte.

### lo status

Check cluster health and status.

```bash
lo status [--domain <domain>]
```

Delegates to the driver contract's `driver::status` function. For Lo clusters: checks if the kind cluster exists. For Capi clusters: queries the CAPI Cluster resource phase.

When the kubeconfig file exists, `lo status` (also with `-o json`) first sends one probe, `kubectl get --raw /readyz`, and then reads the nodes and the `ClusterInventory/cluster` object with kubectl. Each of these kubectl calls ends with `--request-timeout=5s`. That flag stops one request after 5 seconds, not the whole call: a `kubectl get` can make discovery requests before the read and retry them, and the flag does not bound an exec credential plugin of the kubeconfig (`users[].user.exec`). The probe makes no discovery request. So each call, the probe too, also has a bound of 10 seconds for the whole call. At the bound, kubectl and its children (a credential plugin too) get SIGTERM, and SIGKILL 2 seconds later. Each call gets an empty stdin, so a credential plugin that reads from the terminal gets end of file at once and does not wait until the bound. The bash implementation uses `timeout` for this bound. Without `timeout` on `PATH`, each call there has only the request timeout.

After `lo down` the kubeconfig can point to an API server that does not answer. When the probe gets no HTTP answer (a connection, DNS or TLS error, or a timeout), `lo status` skips the two reads: the Nodes section shows `(not reachable)`, and the report has no Inventory section (`-o json`: `nodes` is empty and `inventory` is `null`). An HTTP answer with an error status (for example 401, 403, 404 or 500) means that the API server answers, so the two reads run, each with its bound. A read that reaches its bound counts as a failed read: a node read that stops shows `(not reachable)`, and an inventory read that stops leaves out the Inventory section. For a Capi cluster, the read of the Cluster phase from the management cluster has the same bound of 10 seconds. A read that reaches it shows `NotFound`, as a read that fails.

### lo gitops

GitOps integration (Flux / Argo). **Deferred.** Both subcommands currently return a deferred-error stub: the integration is under redesign around the new `services.yaml` targets-map model.

```bash
lo gitops flux [--domain <domain>]    # (deferred)
lo gitops argo [--domain <domain>]    # (deferred)
```

### Cluster lifecycle (there is no `lo kind`)

The lifecycle commands manage the kind cluster: there is no `lo kind`
command. Use `lo up` / `lo down` / `lo clean` (create + teardown), `lo provision`
/ `lo destroy` (provision without starting Tilt), and `lo kubeconfig` (extract
the kubeconfig). The Docker bridge network is created automatically from
`spec.network`.

### lo tilt

Manage the Tilt environment.

```bash
lo tilt up        # Start Tilt in background
lo tilt down      # Stop Tilt
lo tilt status    # Run tilt doctor
lo tilt restart   # Stop + start
lo tilt ci [--timeout|-t <duration>]    # Headless build + deploy + wait-ready (tilt ci); exits with its status
lo tilt preflight [--age|-a <seconds>] [--crds|-c drain|skip|force] [--crd-allow <names>]
                  # Refuse a manifest (read from stdin) with a keys-only Secret, then
                  # force-clear its stuck-Terminating objects (what the Tiltfile runs
                  # before an apply; LOK8S_PREFLIGHT=0 disables the sweep, not the refusal)
```

### lo registry

Manage Docker registry mirrors.

```bash
lo registry up                    # start the mirrors for the active domain
lo registry down
lo registry status [--shared|-S]
lo registry clean [--shared|-S]   # --shared also clears the shared mirror network
```

Registries derive entirely from `spec.registries` (the `mirrors[]` plus the framework-private `build` and `cache` registries): there are no per-registry flags; the only flag is `--shared`/`-S`, which includes the shared `lok8s-registries` network for `status`/`clean`. Registries run on the configured Docker bridge network (default: `lok8s` at `10.125.125.0/24` for slot 125); the driver computes IPs automatically from `spec.network.cidr` and `spec.registries.shared.network.cidr`. See [Specs reference](specs#registries-configuration).

#### lo registry tls

The registry set's TLS certificate. Both implementations have the command; the output is the same.

```bash
lo registry tls status            # the certificate and what each container mounts
lo registry tls renew             # mint a new certificate into the volume, restart the set
```

`status` prints `registry TLS on` or `off`, the volume name, `not before` and `not after`, and the `sans` line. It adds a `san set stale` line when the registries changed since the mint. Then it prints one line per container: `volume <name>`, `bind <dir> (legacy)` for a container that still mounts the directory of a release before v0.4.0, `no certificate mount`, or `absent`. It exits 0 in every one of these cases. It exits 1 when the domain is not a Lo domain or when the registry JSON cannot be resolved.

`renew` mints a fresh certificate into the volume with the current SAN set. It restarts every existing container of the set and prints `registry TLS renewed: volume <name>, <n> SANs`. It exits 1 with `spec.registries.tls is false` when TLS is off. It exits 1 when the Secret plugin or docker fails, and the error names the step. The next `lo up` recreates the containers, because the certificate signature is part of their config hash.

The default 6-registry set:

| Name | Default IP | Hostname | Purpose |
|------|------------|----------|---------|
| `build` | `10.125.125.101` | `lok8s.local` | Tilt push target for locally-built images |
| `cache` | `10.125.125.102` | `lok8s.cache` | Pre-pull target for `build:false` services with a remote registry |
| `io-docker` | `10.125.125.103` | `docker.io` | Pull-through mirror |
| `io-quay` | `10.125.125.104` | `quay.io` | Pull-through mirror |
| `io-k8s` | `10.125.125.105` | `registry.k8s.io` | Pull-through mirror |
| `io-ghcr` | `10.125.125.106` | `ghcr.io` | Pull-through mirror |

`build` and `cache` always live on the project subnet (`.101`/`.102`),
and by default the mirrors do too (`.103`+). With
`spec.registries.shared.enabled: true` (opt-in) the mirrors move to the
shared `lok8s-registries` network (`10.125.200.2`+) so multiple projects
reuse one cache. See
[Shared registries](/guide/shared-registries) for the trade-off.

### lo image

Manage the local cache registry: pre-pull private/CI images so kind can fetch them without upstream credentials.

```bash
lo image cache <service> [--force|-f]   # Pre-pull a single service's image
lo image cache --all [--force|-f]       # Drain the pre-pull queue written at build time
lo image list                            # Show what's currently in the cache registry
lo image clean                           # Drop the cache registry volume
```

The cache flow runs automatically as part of `lo build` / `lo up` when any service has `build: false` and a resolved `registry.endpoint`. See [Services Configuration → Cache mode](/guide/services#cache-mode-the-lok8s-cache-registry) for the full pipeline. `registry.parallel` in `services.yaml` controls parallelism (`0` unlimited, `1` sequential default, `N≥2` bounded).

### lo secrets

Manage the secret cache (`$PATH_SECRETS`) and its optional SOPS/age encryption
(`lo secrets list` / `print` inspect it). See the [Secrets guide](/guide/secrets)
for the full workflow.

```bash
lo secrets init                                # set up SOPS/age from your SSH key
lo secrets set --name <n> --namespace <ns> <key> [value]   # write a value (omitted: tty prompt / piped stdin; `-`: read the value from stdin)
lo secrets set --name <n> <key> --encrypt      # write + SOPS-encrypt this one file (-e/--enc; needs .sops.yaml)
lo secrets allow                               # approve bash: generators after a change
lo secrets encrypt                             # write committable Secret.*.enc files
lo secrets decrypt                             # restore the plaintext cache from .enc
lo secrets add-key <ssh-pubkey-path|age1…>     # add an age recipient to .sops.yaml + re-key the store (--all: every domain)
lo secrets remove-key <ssh-pubkey-path|age1…>  # remove an age recipient from .sops.yaml + re-key (--all: every domain store); rotate what it could read
lo secrets env --name <n> [--namespace <ns>]   # emit injection-safe `export KEY=value` lines for a cached secret (for eval)
lo secrets list | print [pattern...] | path    # inspect the cache
```

**Encryption**: `init` derives an age recipient from the public key
`~/.ssh/id_ed25519.pub` (the `.pub` of `LOK8S_SSH_KEY`, via `ssh-to-age`,
ed25519 only, and never from a private key file) and writes `.sops.yaml`; `encrypt`/`decrypt`
round-trip the cache so secrets commit safely as `Secret.*.enc`. Needs `sops`
and `ssh-to-age` (`b install`).

### lo mcp

Serve the `lo` commands as MCP ([Model Context Protocol](https://modelcontextprotocol.io/)) tools. The guide [Connect an AI agent](/guide/mcp) shows how to register the server with an editor.

```bash
lo mcp start [--allow-mutating] [--allow-destructive] [--log-level <l>]   # stdio — what editors and agents launch
lo mcp serve [--host 127.0.0.1] [--port 8080] [...]                        # streamable HTTP (loopback; no auth)
lo mcp tools [--allow-mutating] [--allow-destructive]                      # print what a server would expose
lo mcp claude|vscode|cursor enable [--env LO_MCP_ALLOW=…]                  # write the editor's MCP config
```

Every user-facing leaf subcommand becomes a tool named `lo_<path…>` (`lo_status`, `lo_build`, `lo_secrets_encrypt`, `lo_kubehz_join`, …) — the same scheme the former argsh builtin used. Dispatchers (`tilt`, `gitops`, `kubehz`, …) are traversed, not exposed; framework-internal commands (hidden from `--help`) are never tools, and neither are the Go-only top-level commands `assets`, `mcp`, `operator` and `toolchain`.

**Exposure is structural**: a tool that is not exposed is not registered, so it cannot be called by name either. The tiers follow the usage markers:

| Marker | MCP hint | Exposed |
|-----------|----------|--------|
| `@readonly` | `readOnlyHint: true` | by default |
| _(none)_ | — | with `--allow-mutating` (a command without a marker counts as mutating — it is not known to be safe) |
| `@destructive` | `destructiveHint: true` | with `--allow-destructive` (implies `--allow-mutating`) |
| `@idempotent` | `idempotentHint: true` | informational |

A command whose output is a credential (`kubeconfig`, `secrets print`, `secrets env`, `kubehz token`, `kubehz claim-code`) is never a tool, in any tier: a tool result lands in the model's transcript. The agent kubeconfig writers `kubehz space kubeconfig` and `kubehz cluster kubeconfig` count as credential output too. A call whose positional argument starts with a dash is refused, and nothing runs: an argument such as `--force` cannot set a flag that the tool does not offer. `chat` is never a tool either, because it passes its arguments on unread. `--print-only` of `kubehz node join` is never exposed either, because it prints the bootstrap token. Flags that carry a credential (`token`, `secret`, `password`, `key`, `nonce`, …) are never exposed; `--force` / `--force-recreate` only with `--allow-destructive`. A flag that a command always refuses is not in that tool's schema. The `kubehz node` tools never offer the global `--cluster`, because those verbs refuse it (they take `--cluster-id` or `--space-id`). The `kubehz node drain` tool never offers `--force`, because a drain refuses it (its own flag for the pods that no controller recreates is `--evict-unmanaged`). `LO_MCP_ALLOW=mutating|destructive` is the environment form of the opt-in. It adds to the flags, so the higher of the two tiers applies. It is what `lo mcp <editor> enable --env LO_MCP_ALLOW=…` writes into the editor config.

#### MCP server

Point the editor at `lo mcp start`. The `.mcp.json` at the project root does this for a checkout:

```json
{
  "mcpServers": {
    "lok8s": {
      "type": "stdio",
      "command": "bin/lo",
      "args": ["mcp", "start"],
      "env": {
        "PATH_BASE": ".",
        "LO_MCP_ALLOW": "destructive"
      }
    }
  }
}
```

The server key stays `lok8s`, so the tool names (`lo_status`, `lo_build`, `lo_tilt_up`, ...) do not change.

`bin/lo` is the checkout build. Run `make build` in a fresh clone before you start the editor. Outside a checkout, run `lo mcp <editor> enable`: it writes the absolute path of the binary, the toolchain PATH and `PATH_BASE` into the editor config. You can also set `command` to the installed `lo` (from `lo-install.sh`, or `.bin/lo` from `b install`) when that binary is on the editor's PATH. Do not use a bare `lo` in a project with the `.envrc` active. The `.envrc` puts `.lok8s` first on PATH, so `lo` resolves to the bash entry. Then `.lok8s/lo mcp start` serves the bash variant without an error. A project whose `lok8s.yaml` routes commands to bash (see [Choosing the implementation](#choosing-the-implementation)) keeps the same tool list: the server projects the Go tree without the routing, and each tool call runs `lo <cmd> …` as a subprocess, which applies the routing itself.

The server needs no other environment. `PATH_BASE: "."` pins the project root to the directory the editor starts the server in, so a `PATH_BASE` inherited from another project's shell cannot redirect it. Without that line the server takes the root from an exported `PATH_BASE` when set, else from the working directory. For every tool call it prepends the toolchain (`.bin`) and framework (`.lok8s`) directories to PATH.

`LO_MCP_ALLOW=destructive` opens the full surface (99 tools). The count starts from the 85 tools of the argsh builtin. The Go server drops eight of them: the six commands whose output is a credential (`kubeconfig`, `secrets print`, `secrets env`, `kubehz claim-code`, `kubehz space kubeconfig`, `kubehz cluster kubeconfig`), `chat`, and the single `drivers` tool. It adds 22 leaves that only the Go tree has: `init project`, `init cluster`, and one tool for each of the 20 driver operations (`lo_drivers_lo_provision`, …). 85 − 8 + 22 = 99. The Go-only top-level commands (`assets`, `mcp`, `operator`, `toolchain`) are never tools: the server projects the command tree without them. Remove the `env` entry for the readonly default (29 tools), or set `mutating` for the middle tier (55 tools). The tiers follow the marker table above. The [agent tools](../guide/kubehz.md#agent-tools) (`lo_kubehz_space_*`, `lo_kubehz_cluster_*`) follow the same tiers. List and get are in the default tier. Create needs `mutating`. Delete and lease need `destructive`. Of the [node maintenance commands](../guide/kubehz.md#cordon-uncordon-and-drain-a-node), cordon and uncordon are `@idempotent` and need `mutating`; drain needs `destructive`.

#### Bash variant

The frozen argsh implementation serves the same protocol from the `mcp` builtin in `argsh.so` (`argsh builtins install`). argsh loads the first one that it finds, in this order: `ARGSH_BUILTIN_PATH`, `PATH_LIB/argsh.so`, `PATH_BIN/argsh.so`, the directories of `LD_LIBRARY_PATH`, then the directories of `BASH_LOADABLES_PATH`. The builtin has no tiers: every leaf is a tool (85 tools), and the editor's own approval prompt is the only gate. `lo chat` still drives this server.

The `lok8s.yaml` routing (`spec.implementation`, see [Choosing the implementation](#choosing-the-implementation)) does not select this server. `mcp` is a Go-only command, so no routing applies to it, and `lo mcp start` is always the Go server. In a project with `spec.implementation.default: bash`, each tool call of the Go server runs `lo <cmd> …`, and the routing sends that command to the bash tree.

To serve the builtin itself, start the frozen tree directly. The project must hold the tree (a checkout, or a project after `lo assets eject bash`):

```json
"lok8s": {
  "type": "stdio",
  "command": ".lok8s/lo",
  "args": ["mcp"],
  "env": {}
}
```

The entry point derives `PATH_BASE`, `PATH_BIN` and `PATH_LOK8S` from its own location. Set `PATH_LOK8S` only for a framework tree outside the project.

The two servers differ in four places. The builtin still serves `lo_kubeconfig`, `lo_secrets_print`, `lo_secrets_env`, `lo_kubehz_claim-code`, `lo_space_kubeconfig` and `lo_cluster_kubeconfig`; only the deny list of `lo chat` gates them there. The Go server withholds them. The builtin also serves `lo_chat`. Its tool call carries only the global flags, which the `lo` entry point reads, so `lochat` gets no argument from the model. The Go server withholds it. The builtin flattens a two-level dispatcher path (`lo_handover_receive`, `lo_node_join`, `lo_space_list`), and a call of such a tool fails ([#245](https://github.com/kernpilot/lok8s/issues/245)). The Go server keeps the full path (`lo_kubehz_handover_receive`, `lo_kubehz_node_join`, `lo_kubehz_space_list`). The builtin exposes `lo drivers` as one tool. The Go server spells out every driver and operation (`lo_drivers_lo_provision`, ...). The Go-only commands `lo init project`, `lo init cluster` and `lo toolchain` have no builtin tool.

### lo kubeconfig

Print a domain's kubeconfig on stdout.

```bash
lo kubeconfig [--domain <domain>]    # admin kubeconfig (alias: lo kc)
lo kubeconfig --oidc                 # kubelogin exec-plugin kubeconfig (browser OIDC login)
lo kubeconfig --cluster-override <domain>   # resolve against another cluster domain
```

A deploy domain follows its `spec.clusterRef` to the real cluster. The `--oidc` form reuses the same server + CA as the admin kubeconfig but authenticates the user through `spec.oidc`'s IdP via `kubectl oidc-login`: safe to hand to teammates.

### lo audit

Static security-posture audit: read-only and cluster-free.

```bash
lo audit [domain] [--json | --sarif]
```

Scans the domain's specs, secrets hygiene, and rendered targets for posture findings. `--json` emits machine-readable output for CI. `--sarif` emits SARIF 2.1.0 for GitHub code-scanning upload (see the [audit guide](/guide/audit)).

### lo doctor

Diagnose the local environment and toolchain.

```bash
lo doctor [--toolchain]
```

Checks required binaries, versions, Docker/kind state, and common misconfigurations, with a fix hint per finding.

The **`kind` line** (both implementations) reads `kind version`. kind is optional: without it, the line is a warning. A plain `kind` file on `PATH` (a file of this user, on a mount that allows exec) without the exec bit counts as no kind. For a file that only another user can run, or a file on a `noexec` mount, the two implementations print different warnings: bash finds no kind, and Go finds the file, cannot run it and prints `version unknown`. A kind older than v0.18.0 is a failure (`✗`, doctor exits 1) when the active domain uses the Lo driver, because the kind config that `lo up` renders sets `networking.dnsSearch`, and kind reads that field from v0.18.0. It is also a failure when there is no active domain: no `cluster.lok8s.yaml` and no `deploy.lok8s.yaml`, or a spec whose driver doctor cannot read. For a domain of another driver, a deploy domain included, it is a warning (`!`) with the same text, and the exit code does not change. Without `yq`, the bash implementation does not read the driver of a domain with a `cluster.lok8s.yaml`: the line is a warning, and a second line says `kind: the driver of <domain> not checked: yq not found`. The Go implementation reads the driver without `yq`. Doctor exits 1 in both, because `yq` is required. The line is `kind <version> — local clusters (Lo driver); lo up needs kind v0.18.0 or later for networking.dnsSearch (fix: b update kind)`. Only major.minor.patch counts, so a pre-release of a later release passes. A `kind version` that fails, or that does not print `kind vX.Y.Z` as its first two fields, is a warning (`version unknown`), and the exit code does not change.

The **`implementation` line** (Go-only) appears only when `lok8s.yaml` routes commands to bash (see [Choosing the implementation](#choosing-the-implementation)): the routed set, the tree and its source, then one `!` line per routed command whose state Go also writes (`registry`, `image`, `secrets`, `use`, `kustomize`). An invalid block, or a routing whose tree is missing, is one `!` line (doctor runs in Go on either). The **`bash mode` line** (Go-only) says whether a command routed to bash and the provider plugins can run: the bash tree in use (the project's own tree, or the copy the binary extracts into `${XDG_CACHE_HOME:-$HOME/.cache}/lok8s/<version>/`) and whether `argsh` is at `.bin/argsh`, where the tree sources it. Only the project's own `.bin/argsh` counts: an `argsh` elsewhere on `PATH` (the main checkout of a git worktree, for example) is not where the tree looks. When `argsh` is missing the line names the fix: `b install` when `.bin/b.yaml` lists argsh (an uncommented `argsh:` or `<path>/argsh:` key, or `alias: argsh`), else to add `github.com/arg-sh/argsh` to that `b.yaml` first (in a `lo toolchain install` file: uncomment the `bash` group). The line is a failure (`✗`, doctor exits 1) when the active domain names a provider (the provider plugins run on argsh) or `lok8s.yaml` routes commands to bash, else a warning. The provider section is then skipped with the same fix. The bash implementation stops before any command, `lo doctor` included, with `argsh is missing at <PATH_BIN>/argsh: lo runs on it (fix: …)` and the same fix, found the same way. The line is omitted when the project holds the tree and `argsh` is present, which keeps the output byte-identical to the bash implementation there.

The **toolchain section** (Go-only) verifies what [`lo toolchain install`](#lo-toolchain) installed against the pins: `.bin/b` (with its version, not older than the b this `lo` ships), `kustomize` (`.bin` first, then `PATH`) at the pinned release, the khelm `ChartRenderer` and the `secrets.lok8s.dev` `Secret` exec plugins at the paths the render resolves under `.kustomize/` (`KUSTOMIZE_PLUGIN_HOME`), each at its pin, the Secret plugin at this `lo`'s own version (`<plugin> --version`; a plugin built before that flag existed reports "version unknown"). A render tool at another version is a warning; a missing tool is a failure on `lo` (core, which execs them) and a warning on `lo-full` (in-process render; the binaries only serve `LO_RENDER=exec`). A missing `.bin/b` is a failure. The fix for each of these is `lo toolchain install`. A `.bin/b` older than the b this `lo` ships is a warning: `b <version> at .bin/b is older than <pin>, the b this lo ships — fix: .bin/b update b`. Both versions are bare (`1.2.3`, not `v1.2.3`), as a b release prints its own, and only major.minor.patch counts. `lo toolchain install` keeps an existing `.bin/b`, so the fix is `.bin/b update b`. A newer `b` passes, because b updates itself to its latest release. A `b --version` that fails, or that prints no version, is a warning: `b at .bin/b (version unknown: <reason>)`. A warning does not change the exit code. The section is printed when `.bin/b.yaml` carries the `lo toolchain install` marker line (the line an older `lo init toolchain` wrote also counts), or on `--toolchain`; a profile-synced or hand-written `b.yaml` is not checked unless asked, which keeps the default output byte-identical to the bash implementation. `lo toolchain doctor` prints this section alone, with no gate.

The **RBAC migration lines** come after the domain line (both implementations). The bootstrap applies without prune, so a cluster that ran an older `system-upgrade-controller` or `redis-operator` addon keeps the broad RBAC of the chart until you delete it. When the domain's `spec.bootstrap` has one of these addons as a bare entry name (a path entry does not count) and the domain has a kubeconfig (`.kubeconfig/<metadata.name>.yaml`; without `metadata.name`, `LOK8S_CLUSTER_NAME` or `local`), doctor reads the ClusterRoleBindings and ClusterRoles with `kubectl get … -o json --request-timeout=10s`. Doctor reads them with that kubeconfig, so its credential plugin (`users[].user.exec`) runs as kubectl runs it and can ask you to log in (lo does not limit what the plugin does); each read runs as its own process group and stops after 30 s (SIGTERM to the group, SIGKILL after 2 s), with the children of the plugin. Doctor prints one `! migration incomplete: …` line per old object, with its `kubectl --kubeconfig '<the kubeconfig that doctor read>' delete …` command as the rest of the line. Doctor sends only GET requests: you run the delete. It matches a binding by its subjects and its roleRef, not by its name. A binding counts in each form of the ServiceAccount: the ServiceAccount, the User name of its token (`system:serviceaccount:<namespace>:<name>`), or a group of its token (`system:serviceaccounts:<namespace>`, `system:serviceaccounts`, `system:authenticated`). A delete command removes the whole binding, so doctor prints one only for a binding of the ServiceAccount alone: for a grant through a group, the line says to review the binding; for a binding with other subjects, the line gives their count and says to remove the ServiceAccount from the subjects. The old ClusterRole `redis-operator` gets its delete command only when no ClusterRoleBinding gives it to other subjects; else the line names those bindings and has no command. Doctor does not read RoleBindings, so the role line says to check them first. Of the labels of that role, doctor prints only `rbac.authorization.k8s.io/aggregate-to-admin`, `-edit` and `-view`. It prints a binding name only when it is a DNS-1123 subdomain; for any other name, the line has no name and no command. For a binding that an opt-in addon applies (`system-upgrade-controller-cluster-admin`, `redis-operator-chart-rbac`), the line says "Keep it only on purpose, else delete it:" before the command, and a line without a command says to keep the grant only on purpose. When doctor finds a leftover and the narrowed binding is not there yet, it first says to apply the bootstrap. The [addons guide](../guide/addons.md#system-upgrade-controller) lists what each addon reports. One `ℹ RBAC migration check skipped: …` line says why the check does not run: no `cluster.lok8s.yaml`, a deploy domain (run the check on its cluster domain), a spec that cannot be read, neither addon in `spec.bootstrap`, a kubeconfig path with a control character, or no kubeconfig. With `system-upgrade-controller-cluster-admin` in `spec.bootstrap`, the line `ℹ RBAC migration check of system-upgrade-controller skipped: …` says that this opt-in addon owns the cluster-admin binding; the redis-operator check still runs. Without an active domain, the warning of the domain section is the only line. A failed read is one `! RBAC migration leftovers not checked: <reason>` line with a fixed reason: `kubectl not found`, the cluster API did not answer (unreachable or timed out), kubectl did not answer within 30 s, the kubeconfig user cannot list the objects (forbidden or unauthorized), or another failure (also a list of another shape: a list with a continue token, a field of the wrong type, a null item, a second JSON document, a leading byte-order mark, NaN, or a number out of the float64 range). The bash implementation can also print `yq not found` or `jq not found` (the Go binary needs neither). Doctor never prints the output of kubectl, because it can name the server and the user. These lines do not change the exit code.

The **rook-ceph-csi-kms lines** close the domain section (both implementations). The bootstrap applies without prune, so after a change of `values.kms` or `tenantNamespaces` the roles and bindings of the earlier apply stay in the cluster, and their grants with them. When `spec.bootstrap` has `rook-ceph-csi-kms` as a bare entry name, doctor renders each such entry as the bootstrap renders it: with the values and the env of the entry, and the driver and the provider of the spec. The chart of the addon is local, so the render downloads nothing, and it does not reach the cluster. Doctor then reads the ClusterRoles, ClusterRoleBindings, Roles and RoleBindings with the label `lok8s.dev/name=rook-ceph-csi-kms` in all namespaces (`kubectl get <kind> --all-namespaces --selector lok8s.dev/name=rook-ceph-csi-kms -o json --request-timeout=10s`), with the kubeconfig, the 30 s bound and the process group of the RBAC migration reads. Each object that the render does not hold (the same kind, namespace and name) is a candidate leftover: a label does not prove that the addon made it. Its line starts with `! rook-ceph-csi-kms: <kind> <name> [in namespace <namespace>] [(option <option>)] is a candidate leftover: it has the label lok8s.dev/name=rook-ceph-csi-kms, and the current values do not render it. It keeps its grant.` and goes on by kind:

- A binding: `If no other tool manages it, delete it: kubectl --kubeconfig '<the kubeconfig that doctor read>' delete <kind> <name> [--namespace <namespace>]`. A binding of a role that the render still holds gets its command too: the delete removes a grant, and the render does not hold the binding.
- A Role or a ClusterRole: doctor first reads all ClusterRoleBindings (only with a ClusterRole candidate) and all RoleBindings without the selector (`kubectl get <kind> --all-namespaces -o json --request-timeout=10s`). Of each binding it keeps only its kind, namespace and name, and the kind and the name of its role. A binding that is a candidate itself does not count. When another binding refers to the role, the line says `It is still bound by <kind>/[<namespace>/]<name>, …` (at most 3 names, then counts). With a ClusterRole candidate, doctor then reads all ClusterRoles without the selector (the same command; not after a failed reference read). Of each ClusterRole with an `aggregationRule` it keeps only its name and its `clusterRoleSelectors`, and it compares each selector with all labels of the candidate: `matchLabels`, and `matchExpressions` with the operators `In`, `NotIn`, `Exists` and `DoesNotExist`. Doctor prints no label value. When a selector of another ClusterRole selects the candidate, the line says `It is aggregated into ClusterRole/<name>, …` (at most 3 names, then counts). When a selector has a form that doctor cannot evaluate (another operator, `In` or `NotIn` without values, or `Exists` or `DoesNotExist` with values), or when the read fails, the line says `Aggregation not checked: <reason>`. When a ClusterRole has a label that starts with `rbac.authorization.k8s.io/aggregate-to-`, the line says that an aggregated ClusterRole takes its rules. When a reference read fails, the line says `References not checked: <reason>`. Each of these lines ends with `Doctor prints no delete command for it.` Else the line ends with `No binding outside the candidates refers to it. If no other tool manages it, delete it: <the command>`.

An equal set prints nothing. When `spec.bootstrap` has `rook-ceph` but not `rook-ceph-csi-kms`, doctor reads too, without a render: each object with the label is a candidate, and its line says that spec.bootstrap does not have the addon. Without either addon, doctor does not read (and does not run the credential plugin). Doctor does not render a path entry of `spec.bootstrap` (its kustomize plugins can read the secret store). A path entry can render the objects too, so with a path entry a candidate gives one `! rook-ceph-csi-kms RBAC leftovers not checked: spec.bootstrap has path entries (<entries>), which can render these objects too` line and no candidate line. An entry that does not parse gives one `! rook-ceph-csi-kms RBAC leftovers not checked: spec.bootstrap entry <N>: it does not parse (see: lo bootstrap --dry-run)` line before any read, and a `spec.bootstrap` that doctor cannot read gives one `! rook-ceph-csi-kms RBAC leftovers not checked: spec.bootstrap: doctor cannot read the list of entries (see: lo bootstrap --dry-run)` line. The first of these lines names the position of the entry, not its text, because an entry holds values. Doctor prints a name only when it is a DNS-1123 subdomain, a namespace only when it is a DNS-1123 label, and the option label only when it is a DNS-1123 label. It counts the objects with another name or namespace in one line, with the `kubectl get` command that lists all objects of the addon. A render that fails is one `! rook-ceph-csi-kms RBAC leftovers not checked: the addon does not render with the values of its spec.bootstrap entry (see: lo bootstrap --only rook-ceph-csi-kms --dry-run)` line; an `env:` name of the entry that the bootstrap refuses counts as a failed render. A render with a document that is not an object, an object without a kind, or an RBAC object without a name (or, for a Role or a RoleBinding, a namespace) is one `! rook-ceph-csi-kms RBAC leftovers not checked: the render of the addon is malformed (…)` line. A failed read is one `! rook-ceph-csi-kms RBAC leftovers not checked: <reason>` line, with the reasons of the RBAC migration lines; the forbidden reason names the four kinds and all namespaces. An item without its name, or a Role or a RoleBinding without its namespace, makes a list of another shape. With the addon in `spec.bootstrap`, one `ℹ rook-ceph-csi-kms RBAC check skipped: …` line says that the domain has no kubeconfig or that its path has a control character; without the addon, these cases print nothing. Without `yq` or `jq`, the bash implementation prints no line for this check (the RBAC migration line says that it did not check). Doctor sends only GET requests: you run the delete. A kubeconfig exec credential plugin runs as kubectl runs it, and lo does not limit what it does. The [addons guide](../guide/addons.md#rook-ceph-csi-kms-change-the-options) shows where the check fits in a change of the options. These lines do not change the exit code.

### lo trust

Install the local dev CA into the OS/browser trust stores (wraps `mkcert -install`, same CAROOT the `cert:` secrets generator uses).

```bash
lo trust
```

### lo version

Print lok8s and toolchain versions.

```bash
lo version
```

### lo addons

List driver bootstrap addons for the active cluster; name one to inspect it.

```bash
lo addons [name...] [--detail] [--origin]
```

The list is the union of the addons embedded in the binary and the project's own `.lok8s/addons/*` directories. `--origin` adds an `ORIGIN` column: `builtin` (served from the binary, not ejected), `local` (the project's copy, identical to what the binary ships), `local (modified)` (the project's copy differs; `lo assets diff addons/<name>` shows how), `local-only` (an addon the binary does not ship). Without `--origin` the table is the classic four-column one. Naming an addon that the project holds no copy of ejects it first (see [`lo assets`](#lo-assets)), so `path:` always points into the project; `--no-eject` serves it from a temp dir instead.

### lo drivers

Driver-specific commands.

```bash
lo drivers --list [--origin]  # list available drivers
lo drivers <name> <args…>     # invoke a driver's own subcommands
```

`--list` prints the union of the Go driver registry (`lo`, `capi`, `kubeone`, `kkp`, `kubehz`) and the driver directories under `.lok8s/drivers/`; `--origin` adds the origin of each driver's cluster templates (`drivers/<name>/cluster`: `builtin`, `local`, `local (modified)`, or `local-only` for a bash-only driver directory). A name that exists only as a bash driver is handed to the argsh implementation with the arguments untouched; `--help` after a nested command (`lo drivers lo status --help`) reaches that command, where argsh printed the `drivers` usage instead.

### lo assets

The framework's files ship **inside the binary**: the data files (every bootstrap addon, the driver cluster templates (`drivers/{lo,kubeone,capi}/cluster`), the ClusterInventory CRD mirror, the `lo chat` defaults and the Tilt extension the project-root `Tiltfile` loads) and the frozen bash implementation (`lo`, `libs/`, `utils/`, the drivers' code, the provider plugins; the asset `bash`). A project needs no synced `.lok8s/` tree for them. The rules:

- **Precedence.** A copy under the project's `.lok8s/<rel>` always wins over the embedded one, whatever its content.
- **Eject on first use** (the default). When a cluster references an asset (an addon in `spec.bootstrap`, a driver's templates, the CRD at publish time) and the project holds no copy, `lo` writes the embedded one into `.lok8s/<rel>/` together with a `.lo-origin` marker (the `lo` version, a timestamp, one sha256 per file) and prints one `[assets] ejected …` line. Two `lo` processes ejecting the same unit at once are safe: the second finds the unit in place and leaves it. Commit the ejected files: from then on a `lo` upgrade can never silently change what that cluster applies; the diff below shows it and you choose.
- **Never overwrite.** `lo` never touches an existing local file. The one writer of existing files is `lo assets update`.
- **Read-only commands never eject.** `lo lint`, `lo audit`, `lo addons` (the list) and `lo assets` itself serve a missing copy from a temp dir.

```bash
lo assets list [--json]                 # every asset with its origin and chart version (local vs embedded)
lo assets eject [rel...] [--all] [--check]
lo assets diff [rel...] [--json] [--check]   # with a rel: the unit and its per-file states
lo assets update <rel> [--force]
```

`<rel>` is the path below `.lok8s/`: `addons/cilium`, `drivers/lo/cluster`, `drivers/kubeone/cluster`, `drivers/capi/cluster`, `libs/inventory/manifests`, `chat`, `tilt`. The word `bash` names the frozen bash implementation: its files live directly below `.lok8s/` beside the data assets, its marker is `.lok8s/.lo-origin`, and `.lok8s/lo` is what makes it count as present.

**`eject`** without arguments writes what this project references: each cluster spec's builtin `spec.bootstrap` addons, its driver's templates, the inventory CRD, and `tilt` when the project-root `Tiltfile` loads the extension. `--all` takes every data asset. **`eject bash`** writes the bash implementation into `.lok8s/`. It also ejects every data asset the project lacks, so `.lok8s/` becomes a complete tree. From then on the provider plugins and `lo drivers <name>` run from the project, and `lok8s.yaml` can route commands to it (see [Choosing the implementation](#choosing-the-implementation)). Without it they run from the copy the binary extracts into `${XDG_CACHE_HOME:-$HOME/.cache}/lok8s/<version>/`. A local tree always wins over that cache. An existing file is kept, never overwritten. `lo assets diff bash` shows a kept file as `local modified`. `bash` is never part of `--all` or of the referenced set. `lo tilt up` and `lo tilt ci` eject `tilt` on first use themselves: Tilt reads `.lok8s/tilt/Tiltfile` from disk, so under `--no-eject` they stop with an error instead. `--check` writes nothing and exits `1` if any of that set would be ejected: the CI gate for "this repository pins what it applies".

**`diff`** is a three-way comparison per file, by content hash: ORIGIN (the `.lo-origin` hashes, what was ejected) vs LOCAL (the project's file) vs EMBEDDED (what this `lo` ships). The headline per addon is the chart version, local vs embedded. Per file:

| State | Meaning |
|---|---|
| `unchanged` | local == embedded |
| `local modified` | you edited it (origin == embedded, local differs); also the verdict for a copy with no marker (a vendored tree), where local is authoritative |
| `lo updated` | this `lo` ships a newer file and yours is untouched (origin == local) |
| `both` | conflict: all three differ |
| `local-only` | exists only in the project |
| `builtin-only` | exists only in the binary (lo added it, or it was deleted locally) |

With one or more `<rel>` arguments the table lists each unit's files with their state (there is no separate `show` command). `--check` exits `1` on any drift (anything but `unchanged`/`local-only`). `--json` is a stable shape (`{"lo": "<version>", "assets": [{rel, kind, origin, drifted, version:{local,embedded}, marker:{lo,ejectedAt}, files:[{path,state,origin,local,embedded}], path}]}`).

**`update <rel>`** applies the embedded copy over the local one only when every file is provably untouched (`unchanged` or `lo updated`) and a marker exists; otherwise it prints the classification and stops, and `--force` applies anyway. A copy that is already byte-identical to what this `lo` ships is reported as in sync, marker or not, and nothing is written. It shows the diff first, keeps local-only files, and rewrites the marker.

Opt-outs: the global `--no-eject` flag or `LO_ASSETS_EJECT=never` serve every missing asset from a per-run temp dir and write nothing into the project. `lo doctor` reports a one-line summary (`N of M local assets drifted` / `all in sync` / `none ejected`).

### lo kubehz

kubehz platform integration (alias: `lo kh`). Requires `spec.kubehz` in the cluster spec.

```bash
lo kubehz register            # register the cluster with the platform; the claim ticket shows only on a terminal outside CI (--print-token: on any stdout, a secret)
lo kubehz deregister          # remove it
lo kubehz deploy              # deploy the in-cluster agent named by spec.kubehz.agent
lo kubehz deploy --dry-run    # print the rendered manifests, apply nothing
lo kubehz status              # registration + heartbeat status
lo kubehz claim-code          # print the one-time claim code for the dashboard
lo kubehz claim --nonce <v>   # place a dashboard-minted claim nonce for the agent to echo
                              # (`--nonce -` reads it from stdin; KUBEHZ_CLAIM_NONCE is the env fallback — keeps it out of shell history)
lo kubehz re-enroll           # re-enroll a regenerated agent token (heartbeats resume)
lo kubehz join <node>         # mint a node join ticket (hosting: shared); the ticket goes to a private file; --print-token also prints it (without a join script: instead of the ticket file)
lo kubehz assess              # platform assessment + handover feasibility
lo kubehz handover            # control-plane handover (receive/preseed on the eject target); kubehz cannot start an eject yet
lo kubehz node join           # join THIS machine to a hosted cluster (static pool)
lo kubehz node status         # the nodes you brought, and the slot count
lo kubehz node remove --name <n>  # remove one node and free its slot
lo kubehz node cordon --name <n>  # Space: no new pods on one node
lo kubehz node drain --name <n>   # Space: cordon one node and evict its pods
lo kubehz node uncordon --name <n>  # Space: make one node schedulable again
lo kubehz space list|get|create|delete|lease|kubeconfig   # spaces through the api (agent tools)
lo kubehz cluster list|get|lease|kubeconfig               # hosted clusters through the api (agent tools)
```

The `space` and `cluster` groups call the kubehz api with an agent key and
need no project. `lo mcp` offers them as tools. See
[Agent tools](../guide/kubehz.md#agent-tools).

The `node` group is the node-level surface of a **hosted** control plane: the
machines you bring yourself (`kind: static` worker pools). `node join` mints a
ticket, reads the `kubeadm join` line the platform composes into a join
configuration file, and runs `kubeadm join --config`, so run it as root on
the machine you are adding. `--print-only` prints the line instead; the line
holds the bootstrap token.
Cluster-level `join` and `deregister` above keep their own meaning. See the
[kubehz guide](../guide/kubehz.md#nodes-you-bring-static-pools).

`deploy` renders the agent manifests, substitutes your `apiUrl` and cluster
domain, and applies them with your current kubeconfig, so point it at the right
cluster first (`lo use <domain>`). It applies the agent that
`spec.kubehz.agent` names and stops the other one, because exactly one agent
may send heartbeats. The two directions stop it differently: switching to
`operator` **keeps** the CronJob (it still bootstraps and enrolls the identity
Secret) and silences it through the `KUBEHZ_HEARTBEAT_OWNER` marker it reads
before every beat; switching to `cronjob` **deletes** the live agent's
Deployment, because the Go agent reads no marker and beats whenever it runs.
Re-run it after you change the value. It waits for the switch to be real (for
the new agent to be `Ready`, or for the deleted one's pod to be gone) and
fails instead of continuing if a step does not complete, or if it cannot see
whether the step completed. So it never starts the second producer itself: it
either finishes the switch or stops with the cluster in the single-agent state
it was already in. The one exception is a first deploy to `agent: operator`
that stops before the live agent: the CronJob agent is already applied with
the live owner, so no producer beats until the re-run, and the message says
so. In both modes the deploy applies the CronJob agent suspended, deletes
its Jobs, waits for their pods, stages the bind secret and then ends the
suspend; a deploy that stops between these steps can leave the CronJob
suspended until the re-run, and the message says so. Extend the waits with
`KUBEHZ_LIVE_AGENT_ROLLOUT_SECONDS`
(Ready, 120 s), `KUBEHZ_LIVE_AGENT_DRAIN_SECONDS` (the live agent's pod is
gone, 120 s), `KUBEHZ_HEARTBEAT_DRAIN_SECONDS` (an in-flight CronJob pod has
finished, 130 s), `KUBEHZ_AGENT_JOBS_DRAIN_SECONDS` (the pods of the CronJob
agent's Jobs have ended, 130 s) and `KUBEHZ_IDENTITY_BOOTSTRAP_SECONDS` (a
first deploy's one-off bootstrap Job has completed, 150 s) when a cold image
pull or a slow link needs longer. A pod
that stays Pending points at scheduling, not at the wait: both agents tolerate
the control-plane taint, so a control-plane-only cluster runs them too. See the
[kubehz guide](../guide/kubehz.md#choosing-an-agent).

### lo kustomize

Manage the Go kustomize plugins (alias: `lo ku`).

```bash
lo kustomize build            # compile plugin binaries into the plugin home
lo kustomize test             # plugin unit + integration tests (runs `make test` in kustomize/: needs make + a Go toolchain)
lo kustomize list             # list discoverable plugins
lo kustomize clean            # remove built binaries
```

### lo chat

Chat with a local AI assistant (transparent, streaming; read-only by default).

```bash
lo chat
```

### lo ai

Manage the AI integration behind `lo chat` and the agent skills.

```bash
lo ai check                   # check the AI setup (runtime + skills)
lo ai skills                  # list skills + per-assistant delivery
lo ai link                    # link skills into an assistant skill dir
lo ai unlink                  # remove linked skills
```

## Remote Clusters

The `--remote` flag enables provisioning Lo clusters on remote VMs
instead of the local Docker host. It requires `spec.provider` and
optionally `spec.remote` in the cluster spec.

### Two modes

**Docker mode** (default): The local machine orchestrates everything
(kind, registries, bootstrap), but Docker commands target the remote VM
via `DOCKER_HOST=ssh://<ip>`. The API is accessed through an SSH tunnel.

```bash
lo up --remote --domain my.lok8s.dev
```

**CI mode** (`spec.remote.mode: ci`): The repo is rsynced to the VM and
`lo provision` runs entirely on the remote. The local machine only
triggers the process and sets up an SSH tunnel for kubectl access.

```bash
lo up --remote --domain ci.lok8s.dev   # spec.remote.mode: ci
```

### How it works

1. `--remote` causes `libs/provision` to load `spec.provider` (e.g. Hetzner)
2. The provider creates the VM (with cloud-init for Docker, SSH config, etc.)
3. The Lo driver waits for SSH, cloud-init, and Docker to be ready
4. **Docker mode**: sets `DOCKER_HOST=ssh://root@<ip>`, runs kind locally
5. **CI mode**: rsyncs the repo, runs `lo provision` on the VM via SSH,
   optionally starts Tilt, sets up nginx expose + kubeconfig tunnel
6. In CI mode, `driver::provision` returns exit code 100 to signal that
   the remote handled everything, so `libs/provision` skips local bootstrap

### Without `--remote`

Without `--remote`, `spec.provider` and `spec.remote` are ignored. The
same cluster spec works for both local and remote provisioning: the
caller drives the mode, not the file.

## Choosing the implementation

The project file `lok8s.yaml` (`kind: Project`) names the implementation. Go is the default. The block routes the whole command tree, or a list of top-level commands, to the frozen bash tree in the project:

```yaml
apiVersion: lok8s.dev/v1
kind: Project
metadata:
  name: my-project
spec:
  implementation:
    default: go              # go | bash; go when absent
    bash:
      commands: [registry]   # top-level commands routed to bash; names only
      tree: .lok8s           # project-relative; the executable is <tree>/lo
```

Rules:

- `default: bash` runs every command through `<tree>/lo` with the argv untouched. `default: go` with a `commands` list routes only the listed commands; every other command stays in Go.
- `commands` takes top-level command names from `lo --help`. An alias (`r`), an unknown name and a Go-only command (`assets`, `mcp`, `operator`, `toolchain`, and `init` for its `cluster`, `project` and `toolchain` subcommands) are errors. There is no `all`: `default: bash` is the whole-tree switch.
- `tree` is relative to the project and stays inside it: no absolute path, no `..`. The default is `.lok8s`. When the block routes something, the tree directory and its `lo` entrypoint must also resolve inside the project (no symlink out); a project that runs Go may link its `.lok8s` anywhere.
- A routing needs the tree in the project. The copy the binary extracts into its cache and a checkout named by `PATH_LOK8S` are never routed to. Without the tree, a routed command stops: `lo: implementation bash: the tree <project>/.lok8s/lo is missing. Run "lo assets eject bash", or set spec.implementation.default: go.` The Go-only commands, `lint`, `doctor` and `init` still run, so `lo assets eject bash` can create the tree.
- No environment variable selects the implementation. The path variables (`PATH_BASE`, `PATH_CLUSTERS`, `PATH_LOK8S`, `PATH_BIN`) select paths for the bash tree. `PATH_BIN` also selects the argsh runtime the tree sources, so a routed command ignores an inherited `PATH_BIN` and puts `<project>/.bin` on the child's PATH and in `PATH_BIN` (the project needs its toolchain there; a link is fine); the remaining trust question (a changed tree) is why a trust layer is planned.
- A routed command records and compares the version of the binary (`lo version`) in the build stamp, not the version of the tree. Thus `lo build` and `lo deploy` agree in both implementations.
- Every command reads the block at start. An invalid block stops the command with the error on stderr (`lo: lok8s.yaml: …`); `lint`, `doctor`, `help` and `completion` still run. `lo lint` reports the same error as a finding, completes its other checks, and warns on an unknown key under `spec.implementation` (and on a `spec.implementations` typo).
- `lo doctor` prints the effective implementation, the tree and its source, and a `!` line for each routed command whose state Go also writes (`registry`, `image`, `secrets`, `use`, `kustomize`). A customised lib behind such a command changes one writer of shared state; the parity harnesses prove the stock tree only. Such a command is the project's own fork from that point.
- The MCP server (`lo mcp`) projects the Go tree without the routing, so the tool list is stable. Each tool call runs `lo <cmd> …` as a subprocess, which applies the routing itself.

## Environment Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `LOK8S_CLUSTER_NAME` | `local` | Cluster name |
| `KIND_NODE_VERSION` | `v1.31.12@sha256:...` | Kind node image |
| `KIND_CONFIG` | `.lok8s/drivers/lo/cluster/config.yaml` | Kind config file |
| `DOMAIN_NAME` | (empty) | Domain override. Full precedence: `--domain` flag > `DOMAIN_NAME` env > `clusters/.active` > `lok8s.dev`. When the env var and `.active` disagree, `lo` prints a one-line notice naming which won |
| `DOMAIN_SANS` | `*` | Domain SANs |
| `KIND_EXPERIMENTAL_DOCKER_NETWORK` | `lok8s` | Docker network name |
| `PATH_SECRETS` | (empty) | Active domain's store: `lo build`/`lo deploy` set it to `clusters/<domain>/secrets`; `lo secrets` without `--domain` reads it. The registry TLS mint does not read it: the certificate lives in a docker volume. The bash entrypoint defaults it to `.secrets`; the binary does not |
| `KUSTOMIZE_PLUGIN_HOME` | `<project>/.kustomize` | Where kustomize finds the exec plugins (the khelm `ChartRenderer`, the `Secret` generator). The binary sets it for every kustomize child (`lo build`, the addon render of `lo up`/`lo bootstrap`, `lo k8s`), for the registry TLS mint under `LO_RENDER=exec` and for every bash child; `lo doctor` prints the same value. The in-process render of `lo-full` does not read it |
| `LOK8S_SERVICE_CONFIG` | (empty) | Service config name for override merging |
| `DEBUG` | (empty) | Enable debug output when non-empty |
| `LO_SHOW_SENSITIVE_OUTPUT` | (empty) | `1` prints the kubectl output that can quote a value of the manifest: the output of `kubectl apply` for the bootstrap entries and `lo deploy`, and at debug the diff text of a bootstrap dry run (see [Output that can quote a value](#output-that-can-quote-a-value)). Any other value is off |
| `LO_MCP_ALLOW` | (empty) | `mutating` or `destructive`: the environment form of `lo mcp`'s `--allow-*` opt-ins |
| `LO_ASSETS_EJECT` | (empty) | `never`: the environment form of `--no-eject`; embedded framework assets are served from a temp dir, never written into the project (see [`lo assets`](#lo-assets)). The bash tree cache under `XDG_CACHE_HOME` is outside the project and stays in use |
| `XDG_CACHE_HOME` | `$HOME/.cache` | Where the binary extracts the embedded bash tree (`lok8s/<version>/lok8s/`) for the provider plugins and `lo drivers <name>` when the project holds no tree. A command routed to bash never runs from it |
| `LOK8S_NONINTERACTIVE` | (empty) | `1` disables prompts (consent gates refuse) and the collapsing progress UI |
| `ARGSH_BUILTIN_PATH` | (auto-detected) | Full path to `argsh.so`. Only the argsh `mcp` builtin needs it: the bash MCP variant and `lo chat` |
