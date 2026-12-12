# Shared Registries

## Overview

By default, each lok8s project provisions its own set of Docker registry pull-through mirrors (docker.io, ghcr.io, quay.io, registry.k8s.io) on the project's own network. When multiple projects run on the same machine, this duplicates cached layers across containers, which costs disk space and network bandwidth.

Shared registries remove that duplication. The pull-through mirrors move to a dedicated Docker network (`lok8s-registries`) that kind nodes from any project connect to. Each project keeps its own **build** and **cache** registries for locally-built and credentialed content: only the read-only public mirrors are shared.

Shared mode is **opt-in** (`spec.registries.shared.enabled: true`; the default is `false` since v0.x, 2026-08). The reason for the flip: shared mode attaches a second network interface to every kind node, and a node with two interfaces can register the wrong one as its node IP after a Docker endpoint re-attach. The node then stays `Ready` while every route into it is dead. See [Node-IP drift](#node-ip-drift) below. lok8s heals this automatically on each `lo up`, but a topology that cannot drift is the safer default.

## How it works

```
                 +-----------------------+
                 |  lok8s-registries     |  10.125.200.0/24
                 |  (dedicated network)  |
                 +-----------+-----------+
                             |
          +------------------+------------------+
          |                  |                  |
   lok8s-registry-    lok8s-registry-    lok8s-registry-
     io-docker          io-quay            io-k8s ...
   (pull-through)     (pull-through)     (pull-through)
   10.125.200.2       10.125.200.3       10.125.200.4
          |                  |                  |
          +------------------+------------------+
          |                                     |
+---------+----------+             +-----------+---------+
| project-a network  |             | project-b network   |
| (10.125.125.0/24)  |             | (10.125.50.0/24)    |
| slot 125 — default |             | slot 50 — alternate |
|                    |             |                     |
| build (.101)       |             | build (.101)        |
| cache (.102)       |             | cache (.102)        |
|                    |             |                     |
| kind nodes         |             | kind nodes          |
| (connected to both)|             | (connected to both) |
+--------------------+             +---------------------+
```

- **Shared mirrors** run on the `lok8s-registries` network. Container names use the prefix `lok8s-registry-` (for example, `lok8s-registry-io-docker`). IPs are assigned sequentially starting at `.2`.
- **Build and cache registries** run on each project's own Docker network, on the project's `/24` slot at fixed offsets `.101` and `.102`. These are framework-private: they hold credentialed or locally-built content that should never leak across kind clusters, and they ship implicitly (don't list them in `mirrors`).
- Kind nodes are connected to **both** networks via `docker network connect`, so they can reach shared mirrors and the project-specific build/cache registries.

## Configuration

The `spec.registries` section of `cluster.lok8s.yaml` controls shared registry behavior:

```yaml
apiVersion: cluster.lok8s.dev/v1beta1
kind: Lo
metadata:
  name: my-cluster
spec:
  network:
    name: lok8s
    cidr: "10.125.125.0/24"           # slot 125 (default cluster)
  registries:
    shared:
      enabled: true                   # opt-in (default: false)
      network:
        name: lok8s-registries        # default
        cidr: "10.125.200.0/24"       # default
    mirrors:
      - name: io-docker
        url: https://registry-1.docker.io
      - name: io-quay
        url: https://quay.io
      - name: io-k8s
        url: https://registry.k8s.io
      - name: io-ghcr
        url: https://ghcr.io
```

### Field reference

| Field | Default | Description |
|-------|---------|-------------|
| `shared.enabled` | `false` | Opt in to put pull-through mirrors on the shared network |
| `shared.network.name` | `lok8s-registries` | Docker network for shared mirrors |
| `shared.network.cidr` | `10.125.200.0/24` | Subnet for the shared network |
| `mirrors[].name` | required | Mirror identifier (must not be `build` or `cache`) |
| `mirrors[].url` | required | Upstream registry URL |

You never specify registry IPs. The framework computes them:

- `build` → `<project subnet>.101`, `cache` → `<project subnet>.102` (always on the project subnet, even in shared mode)
- Mirrors in shared mode → `.2`, `.3`, `.4`, ... on the shared network
- Mirrors in non-shared mode → `.103`, `.104`, ... on the project subnet

## Per-project mode (the default)

With `shared.enabled: false` (or the key absent), all registry containers use the project network; `shared.network` is ignored. Mirrors get sequential IPs at `.103+`:

```yaml
spec:
  network:
    cidr: "10.125.50.0/24"            # slot 50
  registries:
    mirrors:
      - name: io-docker               # → 10.125.50.103
        url: https://registry-1.docker.io
      # ...
```

`build` (`.101`) and `cache` (`.102`) are unaffected: they live on the project subnet in both modes.

## Node-IP drift

Why shared mode is opt-in. In shared mode every kind node is attached to two Docker networks: the cluster network and `lok8s-registries`. Docker resolves a dual-homed container's address by an undefined preference, so a node's registry endpoint can win after endpoint churn (a daemon restart, a manual re-attach). On the next container restart, kind's entrypoint derives kubelet's `--node-ip` from the first interface, and the node registers on the registry network.

The failure is silent: the node lease keeps renewing, so the node reports `Ready`, but kubelet rejects every node-status update (`failed to validate nodeIP`), and no traffic reaches the node from the apiserver or from pods on other nodes. Webhooks that run on the drifted node time out cluster-wide.

Since 2026-08 the shared network reserves its upper half (`10.125.200.128/25`) as the only range Docker hands to dynamic attachers. Mirrors keep static addresses below it, so a node can never squat a mirror's IP. A network created before this reservation is recreated automatically on the next `lo up`. The running project's mirrors are rebuilt at the same addresses in the same run. The pull-through cache lives in named volumes and survives. Detached kind nodes (and another project's mirrors) come back on that project's next `lo up`. Until then those nodes pull from upstream directly. The detach is endpoint churn: the node-IP check above guards against its side effects.

`lo up` detects and repairs this on every run: it compares each node's kubelet `--node-ip` with the node's address on the cluster network, rewrites the stale address across the node's kubeadm files, restarts kubelet, and restarts the node's CNI agent. On a control-plane node it also makes a new API server certificate before the kubelet restart, with the same `kubeadm` command that kind uses at boot. The old certificate names the stale address, so the clients that connect to the node address would fail TLS on the repaired address: the controller manager and the scheduler, and kubelet on newer kind node images. After the new certificate, `lo up` stops the controller manager and scheduler containers, and kubelet starts them again: they read the server address only when they start. The check runs when the spec opts into shared mode **or** when any node still carries a registry-network attachment, so a cluster provisioned under the old shared default gets healed too. Per-project clusters have one network per node, so they cannot drift.

After a repair, also a repair that failed, `lo up` waits until the API server passes five `/readyz` checks in a row, 2 seconds apart, before it goes on. Each check stops after 5 seconds. A kubelet restart can make kubelet start etcd and the controller manager again a few seconds later, and a step in that time fails on a refused connection. A failed repair has already changed the static pod manifests, so kubelet starts the API server again. After 60 checks without that result, `lo up` writes a warning and goes on.

If the old certificate cannot move aside, or `kubeadm` fails, `lo up` puts the old certificate back, does not restart kubelet, and writes a warning with the end of the error. The next `lo up` tries again: the `--node-ip` of the node is then correct, but the API server certificate does not name the node address, so `lo up` makes a new certificate and restarts kubelet. `lo up` does the same for a certificate that an older lok8s left on the stale address. If an interrupted `lo up` left the certificate and its key in `/kind/heal-pki` in the node, the next `lo up` puts them back first. After each repair, `lo up` reads the certificate again. If it still does not name the node address, `lo up` writes a warning (`the certificate renewal on <node> did not complete`), and the next `lo up` makes a new certificate again.

If the warning comes back on each `lo up`, read its end: it is the end of the error, usually from `kubeadm`. Correct the cause (for example, a missing `ca.key` in `/etc/kubernetes/pki`), then run `lo up` again. To see which addresses the certificate names now:

```bash
docker exec <node> openssl x509 -in /etc/kubernetes/pki/apiserver.crt -noout -ext subjectAltName
```

Do not run `kubeadm init phase certs apiserver` by hand while the old certificate is in `/etc/kubernetes/pki`. `kubeadm` keeps a certificate that the cluster CA signed and does not read its addresses, so the command changes nothing and reports no error. If you cannot correct the cause, delete the cluster and create it again (`lo down`, then `lo up`). This removes all state of the cluster.

## The default route

The default route of a kind node must go through the cluster network: the node sends all traffic that no other route covers through it, the service network (`10.96.0.0/12`) too. For a container on two networks, Docker takes the default route from the network with the highest gateway priority. Between equal priorities, it takes the network whose name sorts first. Before the fix, both endpoints had the same priority. A cluster network whose name sorts after `lok8s-registries` (for example `ops`) lost the default route to the registry network. Then node-to-service traffic left with the registry address, `rp_filter` dropped part of the replies, and the Cilium agent could not reach the API server at `10.96.0.1`.

`lo up` connects a node to the registry network with `docker network connect --gw-priority -1`. The flag needs Docker 28.0 or later, for the client and for the daemon. The cluster network keeps the default priority 0, so it keeps the default route for every network name, also after a node restart.

With an older Docker, `lo up` connects without the flag. Then it moves the default route in the node: `ip route replace default via <cluster gateway> dev <cluster interface>`. `lo up` reads the cluster gateway from the node's own endpoint on the cluster network (`docker inspect <node>`). It does not use `docker network inspect`. Up to Docker 28.5, that command shows no gateway for a network created without `--gateway`, and lo creates the cluster network that way. If `lo up` finds no gateway, or cannot read the route in the node, it writes a warning. The warning names the node, the network and the value that `lo up` got, and it tells you what to do. Then `lo up` continues with the next node.

The route move does not survive a node restart. When the node starts again, Docker sets the default route again from the gateway priorities. Run `lo up` after a node restart: it moves the route again.

`lo up` also examines every node of the cluster that has an endpoint on the registry network, also when `shared.enabled` is `false` or omitted. It does not touch the other members of that network (the registries, the nodes of other clusters). A cluster from the time of the old shared default keeps its attachment (see [Migrating from the old shared default](#migrating-from-the-old-shared-default)). With an older Docker, `lo up` moves the default route of such a node. If `lo up` cannot read the members of the registry network while the network exists, it writes a warning and handles each node as not attached. Run `lo up` again.

On Docker 28 or later, Docker sets the priority of an endpoint only when it connects the endpoint. Thus `lo up` disconnects a node whose registry endpoint has priority 0 (an older lok8s attached it). Then it connects the node again with `--gw-priority -1` and the same aliases, and writes a line that says so. This fix stays after a node restart. The node can get another address on the registry network. No config that lo writes contains that address: the registries have static addresses, and the node-IP check reads the cluster network. If a step fails, `lo up` writes a warning:

- The disconnect fails: the endpoint keeps priority 0, and `lo up` moves the route in the node.
- The connect with `--gw-priority` fails: `lo up` connects the node without the flag, at priority 0, and moves the route in the node.
- That connect fails too: the node is not on the registry network. The warning gives the command that connects it.

On every Docker version, these nodes get their own warning:

- A node that does not run. Start the node, then run `lo up` again.
- A paused node. Unpause the node (`docker unpause <node>`), then run `lo up` again.

`lo up` does not examine these containers:

- The load balancer of an HA cluster (`<cluster>-external-load-balancer`). `lo up` attaches it like a node, but its image has no `ip` command. It forwards from the host to the control-plane nodes on the cluster network, so its default route does not matter.
- On Docker 28 or later, a node whose registry endpoint has a negative gateway priority. That endpoint cannot hold the default route, so the route is correct. A paused node of this type gets no warning.

The repair supports only the Docker engine. lok8s reads the network data in the format of `docker inspect` from Docker. lok8s does not support a `docker` command that Podman supplies.

To examine a node, run `docker exec <node> ip route show default`. The gateway must be the gateway of the cluster network.

## Migrating from the old shared default

Before 2026-08, `shared.enabled` defaulted to `true`. If your spec omits the key, the next `lo up` provisions per-project mirrors at `.103+` on the project subnet. Two consequences:

1. Your kind nodes keep their `lok8s-registries` attachment until the cluster is recreated. This is harmless: the node-IP check and the default-route check above still guard them.
2. The old shared mirror containers (`lok8s-registry-io-*`) and their volumes stay behind. Remove them with `lo registry clean --shared` when no other project uses them.

To keep the old behavior, set `spec.registries.shared.enabled: true` explicitly.

## TLS registries (default)

Registries serve **HTTPS** on port `:443` **by default** (`spec.registries.tls: true`). The [Secret plugin](/reference/kustomize-plugins#development-certificates-cert) mints the cert (the same `cert:` generator used for application TLS), signed by your shared dev CA at `CAROOT`, with **no `mkcert` binary** to mint (the CA is created on demand). This avoids the fragile `insecure-registries` daemon edit that plain HTTP otherwise needs (a single CIDR typo there silently breaks every cluster's push).

Opt out for plain **HTTP** on `:80` (addressed by raw IP, with the registry IP range listed in `/etc/docker/daemon.json` under `insecure-registries`):

```yaml
spec:
  registries:
    tls: false   # default is true
```

What this does (in the default TLS mode):

- **One cert for all registries, in a docker volume.** The first `lo up` (or `lo registry up`) of a registry set drives the [Secret plugin](/reference/kustomize-plugins#development-certificates-cert) to mint one certificate. Its Subject Alternative Names cover every registry's IP plus the framework hostnames `lok8s.local` and `lok8s.cache`. The docker volume `<network>-registry-tls` holds the certificate, its key and the SAN list. `<network>` is the project's registry network, the same prefix as the data volumes `<network>-registry-<name>`. Every registry container mounts the volume at `/etc/registry/certs`. No project directory holds the material.
- **Every `lo up` reads it.** `lo up` reads `tls.crt` and the SAN list from the volume. It compares the list with the current registry set. When the set changed (a mirror added, a subnet changed), `lo up` mints again. The key never leaves the volume: the kind nodes trust the dev CA, not the leaf.
- **Renew and inspect.** `lo registry tls renew` mints a new certificate into the volume and restarts the set's containers. Run it after a `CAROOT` change, or when you want a fresh leaf. `lo registry tls status` prints the SANs, the validity dates and what each container mounts. See [`lo registry tls`](/reference/cli#lo-registry-tls).
- **Across projects.** Shared mirrors on the `lok8s-registries` network mount the volume of the project that last ran `lo up`. Each project's certificate covers the mirror addresses, so the switch is transparent to pulls.
- **Upgrading from a release before v0.4.0.** The certificate lived in `.secrets/tls/registries/`. The first `lo up` imports those files into the volume and warns that the running containers still mount the directory. It imports only a valid pair: the key of the certificate, and a certificate that names exactly the registry hosts. The key file holds one PEM private key block without encryption, and nothing else. The key is RSA, ECDSA on P-256, P-384 or P-521, or Ed25519. These are the types that Go's `tls.X509KeyPair` loads, without P-224. Each file holds PEM text only. Otherwise it mints a new certificate. lo reads each file once and stores the bytes that it checked in the volume, as one tar stream to `docker cp`. lo resolves the links of a file as the kernel does. It does not read a file whose links lead out of the project: it warns and mints a new certificate. Once the volume holds a valid certificate, each `lo up` removes `tls.key` and `tls.crt` from the directory. If a directory on that path is a symbolic link, lo stops with an error before it imports or removes a file, and you remove the files by hand. Run `lo registry down && lo registry up` to switch the mounts. Then remove `.secrets/`. `lo doctor` (the binary) reports which mount the containers use. The bash implementation (`lok8s.yaml` `spec.implementation`) uses the same volume, so a project that switches implementations keeps one certificate location.
- **Registries listen on `:443`.** TLS mode moves the listen port from `:80` to `:443` so that a bare-IP `docker push <ip>/...` (which the Docker client resolves to the HTTPS default port) reaches the registry with no explicit port in the ref.
- **Containerd in the kind nodes trusts the cert directly.** Each `hosts.toml` is written with `server = "https://<ip>"` and `ca = "/etc/containerd/certs.d/.ca/rootCA.pem"`: a copy of the dev root CA (`CAROOT`) placed in the bind-mounted `certs.d` tree. This works **without** `mkcert -install`: containerd verifies against the explicit CA file, so in-cluster pulls trust the registries out of the box. No `skip_verify`.
- **Host `docker push` needs the CA trusted** (in-cluster pulls don't). Run [`lo trust`](/guide/secrets) once, or pick another option in [Host push trust options](#host-push-trust-options) below. Then `docker push` (and `curl`) trust the registries with **no `insecure-registries` entry**.

### Host push trust options {#host-push-trust-options}

In-cluster pulls work out of the box: containerd trusts the cert via the explicit `certs.d` CA file. Only the **host** `docker push` (Tilt's build loop) must trust the registry cert, because the host Docker daemon validates against its own trust store. `lo provision` mints the cert regardless; you make the host trust it once, by **one** of these:

1. **Trust the dev CA (recommended).**
   ```bash
   b install mkcert     # one-time, if not already managed by b
   lo trust             # wraps `mkcert -install`: installs the dev CA system + browser-wide
   ```
   The same CA also makes browsers and `curl` trust your application `*.<domain>` TLS, so this is the one step that covers everything. Needs `sudo` once. See [Trusting the dev CA](/guide/secrets#trusting-the-dev-ca-lo-trust).

2. **Skip verification with `insecure-registries`.** Add the registry IP range to `/etc/docker/daemon.json` under `insecure-registries` and restart Docker. No CA install, but pushes are **unverified** (the fragility TLS is meant to avoid). Least preferred.

3. **Per-registry CA, or a rootless runtime.** Trust just this registry (no system-wide change) by dropping `$CAROOT/rootCA.pem` at the daemon's per-registry path: rootful Docker reads `/etc/docker/certs.d/<registry>/ca.crt` (still `sudo`); **rootless Docker / Podman** keep that tree under your home (e.g. Podman reads `~/.config/containers/certs.d/<registry>/ca.crt`), so you can add it **without `sudo`**.

> Installing a CA (option 1 or 3) needs your own privileges/consent, so lok8s can't fully automate it. If the CA isn't trusted, the cluster still comes up but host `docker push` fails verification until you pick one of the above; `lo up` nudges you. (If `tls: true` but the Secret plugin isn't built, `lo provision` fails fast.)

### Verifying

```bash
lo registry status                 # catalog URLs show https:// in TLS mode
curl https://<build-ip>/v2/        # 200, no -k needed (dev CA trusted via lo trust)
```

## Managing shared registries

### `lo registry status`

Shows both shared and per-project registries, including their container names, IPs, and networks:

```bash
lo registry status
# Shared mirrors (lok8s-registries network):
#   lok8s-registry-io-docker   10.125.200.2   Running
#   lok8s-registry-io-quay     10.125.200.3   Running
#   lok8s-registry-io-k8s      10.125.200.4   Running
#   lok8s-registry-io-ghcr     10.125.200.5   Running
# Per-project registries (lok8s network, slot 125):
#   lok8s-registry-build       10.125.125.101 Running
#   lok8s-registry-cache       10.125.125.102 Running
```

### `lo registry clean`

By default, only removes per-project registries (build, cache). Shared mirrors are left running so other projects can continue using them.

```bash
lo registry clean             # Removes build + cache registries only
lo registry clean --shared    # Also removes shared mirrors + network
```

The `--shared` flag is intentionally explicit to prevent accidentally breaking other projects that depend on the shared mirrors.

## Multi-project workflow

Shared registries are fully idempotent. The order of project lifecycle operations does not matter:

1. **First project** provisions and creates the `lok8s-registries` network and shared mirror containers.
2. **Second project** provisions; sees the network and containers already exist; reuses them. Kind nodes are connected to the existing network.
3. **Destroying project A** removes only the project-A kind cluster and its build + cache registries. Shared mirrors remain untouched.
4. **Project B** continues operating normally with the shared mirrors.

If all projects are destroyed, the shared mirrors keep running as idle containers. They consume minimal resources and will be reused by the next `lo provision`.

## Troubleshooting

### Subnet mismatch error

```
error: registry network 'lok8s-registries' exists with subnet 10.125.200.0/24, expected 10.0.0.0/24
```

This happens when the `lok8s-registries` network already exists with a different subnet than what your `cluster.lok8s.yaml` specifies. Another project (or a previous config) created the network with a different subnet.

**Fix:** Either align your `spec.registries.shared.network.cidr` to match the existing network, or remove the network and let it be recreated:

```bash
lo registry clean --shared
lo provision --domain lok8s.dev
```

### Kind nodes cannot reach shared mirrors

Verify the nodes are connected to both networks:

```bash
docker inspect <node-name> --format '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}'
```

The output should include both the project network (for example, `lok8s`) and `lok8s-registries`. If the registry network is missing, re-run provision or manually connect:

```bash
docker network connect lok8s-registries <node-name>
```

### Build/cache registry not accessible from cluster

Build and cache registries always live at `.101`/`.102` of the project subnet. Verify the project subnet is what you expect:

```bash
yq '.spec.network.cidr' clusters/lok8s.dev/cluster.lok8s.yaml
# → 10.125.125.0/24   (build → .101, cache → .102)
```

If the cluster was provisioned with a different `spec.network.cidr` than the running registry containers, clean and re-provision: `lo registry clean && lo provision --domain <domain>`.
