# Disaster Recovery (`lo recover`)

`lo recover <domain>` rebuilds a cluster **from bare metal** back to a working
Kubernetes cluster: it reimages the nodes in place (IPs, network, and
load-balancer preserved), then runs a fresh `lo provision`. It is the
foundation that a disaster recovery stands on: it restores the **cluster**, not the
application **data** (etcd snapshots, databases, PVs restore *on top* of a
recovered cluster; see [Backups](./backups.md)).

It supersedes hand-rolled, per-cluster DR scripts: rather than re-implementing
teardown/rescue/reset/provision by hand, `lo recover` orchestrates the pieces the
framework already owns: the provider's [`provider::rebuild`](./bare-metal.md#diagnose-infrastructure-lo-doctor)
node reset, `lo provision` (including the bare-metal [`#wipe-devices`](./bare-metal.md#wiping-data-devices)
data-disk wipe), and the read-only [`lo doctor`](./bare-metal.md#diagnose-infrastructure-lo-doctor)
provider diagnosis.

## The flow

```
resolve → preflight → doctor → consent → rebuild → provision → verify
```

1. **resolve**: resolve the domain's cluster spec, require it is a **cluster**
   domain (not a deploy domain), load its provider, and require the provider
   implements the `provider::rebuild` hook. A provider without it can't be
   auto-recovered in place, so `lo recover` stops here with a clear message.
2. **preflight**: the check of `lo provision` that needs no cluster: the
   entries of `spec.bootstrap` must plan, and the submodules of the project
   must be at the commits that the project pins and have no changes (see
   [Submodules](./deployment.md#submodules)). On a cluster that is not a kind
   cluster, a failed check stops `lo recover` here, also with `--dry-run`.
   The doctor, the prompt and the rebuild do not run, and nothing is
   changed. With
   `--allow-unpinned-submodules` (and on a kind cluster) the lines are
   warnings, and the run goes on. The provision phase checks again after the
   rebuild, with the same flag.

   Then the check of the driver: the driver of the spec must read with the
   reader of the provision phase, and lo must have that driver. On KubeOne,
   each server of the descriptor needs a pin in `host-keys.yaml` that parses,
   a `--trust-host-key` or `--accept-new-host-keys`, as the inventory of the
   provision phase needs them (see
   [SSH host keys](./security.md#ssh-host-keys)). The check reads the server
   names as the inventory reads them, with the variables of the spec. A
   failed check stops `lo recover` here, also with `--dry-run`, and nothing
   is changed. The key that a host shows is read only in the provision
   phase.
3. **doctor**: print the provider's **read-only** infrastructure diagnosis
   (the same one `lo doctor` renders) *before* anything destructive: credentials
   and API reachability, the rescue SSH key, per-node installed-vs-rescue state,
   inventory sanity. This is **advisory**: it never blocks (enforcement is the
   rebuild's own preflight).
4. **consent**: a destructive-consent prompt naming the cluster and node count.
   This is **the** guard. `--force` (global) or `LOK8S_NONINTERACTIVE=1` opt out
   of the prompt; declining touches nothing.
5. **rebuild**: [`provider::rebuild`](./bare-metal.md#diagnose-infrastructure-lo-doctor)
   resets the cluster's existing nodes from bare metal (cloud VMs reimaged via
   `hcloud server rebuild`; bare-metal nodes booted into the Robot rescue system).
   It runs an **atomic preflight** that validates every declared node up front and
   touches nothing if any node fails. On failure `lo recover` stops: it will not
   provision on a half-reset cluster.
6. **provision**: a fresh `lo provision` (KubeOne/CAPI install). The bare-metal
   path runs the `#wipe-devices` data-disk wipe transparently. On KubeOne,
   each host needs its pinned ssh host key (see
   [SSH host keys](./security.md#ssh-host-keys)). A rebuild gives each host a
   new key, so the old pins stop this phase. After the rebuild, read the new
   fingerprint of each host on the console of the provider. Then run
   `lo kubeone host-keys forget <name>` for each rebuilt host, and
   `lo provision --trust-host-key <name>=SHA256:<fingerprint>`.
7. **verify**: compare Ready nodes (`kubectl`) to the inventory count
   (`provider::output`), reporting each node's readiness.

Each phase but the preflight is timed; the run ends with a per-phase summary
(`DONE in XmYs — phases: resolve=… doctor=… rebuild=… provision=… verify=…`).

## Usage

```bash
lo recover <domain>                 # full recovery (prompts once to confirm)
lo recover <domain> --dry-run       # preview: print the rebuild plan, change nothing
lo recover <domain> --skip-rebuild  # re-provision + verify only (nodes already reset)
lo recover <domain> --force         # skip the confirmation prompt (non-interactive)
```

| Flag | Description |
|------|-------------|
| `--domain <domain>` | Flag form of the target domain (the positional wins when both are given; default: the active domain). |
| `--dry-run` | Run the read-only doctor + the `provider::rebuild` **plan** (reimages nothing), print that `lo provision` would follow, then stop. |
| `--skip-rebuild` | Skip the node rebuild: run `lo provision` + verify only. Use when the nodes are already in the fresh-install state. |
| `--allow-unpinned-submodules` | When a submodule is not at its pinned commit or has changes, render it as it is on disk. The preflight and the provision then print warnings, not errors. Default: stop before the rebuild (a kind cluster only warns). |
| `--trust-host-key <name>=SHA256:<fingerprint>` | KubeOne: in the provision phase, take the ssh host key of a host with no pin when its fingerprint is the given one, and record it in `host-keys.yaml`. Repeatable. Before the consent and the rebuild (also in a dry run), recover checks each value, each name against the server names of the descriptor, and the fingerprint against a pin of that host. It also checks that the descriptor declares each server name once, that `host-keys.yaml` reads and that each of its pins of a server parses, and that each server has a pin or a flag. A refusal changes nothing. See [SSH host keys](./security.md#ssh-host-keys). |
| `--accept-new-host-keys` | KubeOne: in the provision phase, take the key of each host with no pin on first use, and record it. When each host has a pin, recover refuses the flag before the consent and the rebuild. |
| `--force` | Global flag: skip the destructive-consent prompt. |

## Design: doctor advises, consent lives here, rebuild enforces

Three responsibilities, three owners:

- **`provider::doctor` advises.** It is read-only and never blocks: it exists so
  the operator sees the infrastructure state *before* deciding.
- **`lo recover` owns consent.** The destructive prompt lives in the command, not
  in the provider hooks. `provider::rebuild` deliberately does **not** prompt: a
  library primitive shouldn't; the operator-facing command does.
- **`provider::rebuild` enforces.** Its atomic preflight is the hard safety gate:
  it resolves and validates every node and refuses to reimage anything unless all
  of them check out (a name collision or a partial descriptor can never reset the
  wrong machines, or only some of them).

## `--dry-run` is genuinely safe

`--dry-run` exports `CLOUD_DRY_RUN=1`, which flows into `provider::rebuild`'s
dry-run branches: it runs the read-only preflight, **prints** the exact per-node
reimage / rescue+reset plan (never the credentials), and reimages **nothing**.
It skips the readiness barrier because no node changed state. It then reports
that `lo provision` would follow and stops without provisioning. Use it to review
exactly what a recovery would do before committing.

::: warning Data is a separate step
`lo recover` restores the **cluster**, not application data. After it reports the
nodes Ready, restore etcd/database/PV backups per [Backups](./backups.md). A
mid-rebuild failure can leave the cluster partially reset. It stops loudly and is
re-runnable (the nodes are still mid-reset, so recovery simply resumes).
:::
