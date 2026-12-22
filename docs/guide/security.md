# Security

## Encryption at rest (etcd)

Kubernetes Secrets live in etcd. By default they're **base64, not
encrypted**: anyone with the etcd data (a disk image, a backup, a node
breach) can read them. lok8s turns on at-rest encryption so the apiserver
encrypts Secrets before writing them to etcd.

### Where it's configured — the driver, not a cluster resource

This is a control-plane setting: you must tell the apiserver to encrypt
*before* it writes anything, via the `--encryption-provider-config` flag and
an `EncryptionConfiguration` file **on the control-plane hosts**. You can't
`kubectl apply` your way to it, so it lives in the **KubeOne driver**, not in
a bootstrap target:

```yaml
# .lok8s/drivers/kubeone/cluster/core/kubeone.yaml
spec:
  features:
    encryptionProviders:
      enable: true
```

From that one flag, KubeOne (at `lo provision`):

- generates and stores the encryption key (provider: `aescbc`),
- writes the `EncryptionConfiguration` to each CP host and sets the apiserver
  flag,
- **re-encrypts existing Secrets on every `apply`**.

::: tip Rule of thumb
apiserver / control-plane process settings → **driver** (KubeOne).
Anything an in-cluster controller reconciles → **cluster resources**.
:::

(For KKP *user* clusters (hosted control planes), you set at-rest encryption
per-cluster through KKP, which owns those apiservers. The above is for the
seed cluster that KubeOne builds.)

### Verify it

Write a canary Secret, then read the raw key straight from etcd:

```bash
kubectl -n default create secret generic enc-test --from-literal=canary=PLAINTEXT
# on a control-plane host, exec into the etcd container:
etcdctl get /registry/secrets/default/enc-test | grep -aoE 'k8s:enc:[a-z0-9:_-]+|PLAINTEXT'
```

- `k8s:enc:aescbc:v1:...` → encrypted at rest ✅
- the canary string appearing → **not** encrypted ❌

`aescbc` is KubeOne's default; `aes-gcm` is marginally stronger if you choose
to rotate up later.

## Apiserver audit log

The apiserver can write an audit log: one line for each request, with the
user, the verb, the object and the time. Use it to record who reads Secrets
or opens a shell in a pod, for example operator access to tenant
namespaces. It is a control-plane setting, like encryption at rest, so the
KubeOne driver sets it. It is off by default. You turn it on per cluster in
the cluster spec:

```yaml
# clusters/<domain>/cluster.lok8s.yaml
spec:
  auditLog:
    policy: audit-policy.yaml   # required: the policy file, relative to this file
    maxAge: 30                  # optional: days to keep old log files
    maxBackup: 10               # optional: number of old log files to keep
    maxSize: 100                # optional: size in MB before the log file rotates
```

| Field | Required | KubeOne field | Default |
|-------|----------|---------------|---------|
| `spec.auditLog.policy` | yes | `policyFilePath` | — |
| `spec.auditLog.maxAge` | no | `logMaxAge` | `30` (KubeOne) |
| `spec.auditLog.maxBackup` | no | `logMaxBackup` | `3` (KubeOne) |
| `spec.auditLog.maxSize` | no | `logMaxSize` | `100` (KubeOne) |

At `lo provision`, the driver adds KubeOne's `features.staticAuditLog` to the
generated `clusters/<domain>/.kubeone/kubeone.yaml`. It sets `enable: true`,
the **absolute** path of the policy file, and only the limits that you set.
KubeOne applies its defaults to the other limits. The other features of the
template (for example `encryptionProviders`) stay as they are. KubeOne then
copies the policy file to each control-plane host and sets the apiserver
audit flags. The apiserver writes the log to `/var/log/kubernetes/audit.log`
on each control-plane host.

The driver checks the spec and the policy file first, before the provider
creates or changes a server. It checks them again when it writes the
manifest.

The driver writes the manifest to a temporary file (mode 0600: the manifest
can hold registry credentials). It replaces `kubeone.yaml` only when every
step succeeded, so a refusal never leaves a half-written manifest. When a
first INT or TERM signal stops `lo`, the driver removes the temporary file.
A second signal, or a HUP signal to the Go `lo`, ends `lo` at once. Then a
file `.kubeone/.kubeone.yaml.*` can stay. Delete it, because it can hold
registry credentials.

The driver stops with an error that names the file or the value and the fix
when:

- `spec.auditLog` is not a mapping, or it has a field that is not in the
  table above (for example the typo `maxBackups`),
- `policy` is not set, or it is not a text value,
- a limit is not a whole number from 1 to 999999999 (to use the KubeOne
  default, leave the field out),
- the policy file does not exist, or you cannot read it,
- a document marker line has a value (for example `--- {…}` or `--- null`),
- the first YAML document of the policy file is empty (for example two `---`
  lines before the policy): the apiserver reads only the first document,
- the first YAML document does not have `apiVersion: audit.k8s.io/v1` and
  `kind: Policy`,
- the policy has no rules (the apiserver does not start with such a
  policy),
- the policy file is not plain YAML: it has a directive (a line that starts
  with `%`, for example `%YAML 1.2`), an anchor or an alias (`&name`,
  `*name`), a merge key (`<<`) or a duplicate key. Different YAML readers
  read these in different ways, so the driver refuses them. A comment after
  `---` is fine.

The driver does not check each rule in the policy. The apiserver reads the
rules when it starts. A cluster with `spec.kubehz.hosting: hosted` does not
use a KubeOne manifest, so the driver ignores `spec.auditLog` there.

::: warning Existing clusters
KubeOne changes a feature on running control planes only with
`kubeone apply --force-upgrade` (see the KubeOne docs). `lo provision` runs a
plain `kubeone apply`, and `lo` has no flag for the forced apply yet. When you
add `spec.auditLog` to a running cluster, or change the policy file, run
`lo provision` to render the manifest. Then run
`kubeone apply --manifest kubeone.yaml --force-upgrade` in
`clusters/<domain>/.kubeone/`, with the same credentials that `lo provision`
uses.
:::

### Example policy

::: details An EXAMPLE policy. Review it before you use it.
This example records metadata (who, what and when, but not the object content)
for Secrets, ConfigMaps, service account tokens, `exec`, `attach` and
`port-forward` into pods, and for all requests of admin users. It records
nothing else.

```yaml
# audit-policy.yaml: an EXAMPLE only. Change it for your cluster.
apiVersion: audit.k8s.io/v1
kind: Policy
# ResponseComplete has the same data as RequestReceived: skip the duplicate.
omitStages:
  - RequestReceived
rules:
  # Secrets, ConfigMaps and service account tokens. Metadata only, so the
  # log never holds a secret value.
  - level: Metadata
    resources:
      - group: ""
        resources: ["secrets", "configmaps", "serviceaccounts/token"]
  # A shell or a tunnel into a pod.
  - level: Metadata
    resources:
      - group: ""
        resources: ["pods/exec", "pods/attach", "pods/portforward"]
  # Every request of an admin user. system:masters is the group of the admin
  # kubeconfig. Replace oidc:admins with your OIDC admin group (with the
  # spec.oidc groupsPrefix).
  - level: Metadata
    userGroups: ["system:masters", "oidc:admins"]
  # Nothing else.
  - level: None
```

The apiserver uses the first rule that matches a request. Controllers read
Secrets and ConfigMaps all the time, so the first rule can write many lines.
To skip a noisy controller, add a `level: None` rule with its `users` before
the first rule.
:::

### Verify the audit log

On a control-plane host, show the new lines of the log. Then list Secrets
from your machine:

```bash
# on a control-plane host
sudo tail -f /var/log/kubernetes/audit.log
# on your machine
kubectl -n default get secrets
```

A line with `"resource":"secrets"`, your user name and `"verb":"list"` shows
that the audit log works.

## SSH host keys (KubeOne) {#ssh-host-keys}

KubeOne connects to each host over ssh as root. It checks the host key of a
host only when the manifest gives the key. Without it, KubeOne accepts any
key. A machine that takes over the address of a host then gets what KubeOne
sends: the join material and the keys of the cluster CA and the etcd CA.

So lok8s pins the host key of each host. The pins are in
`clusters/<domain>/host-keys.yaml`:

```yaml
apiVersion: lok8s.dev/v1alpha1
kind: HostKeys
hosts:
  "cp-0": "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBB..."
  "worker-0": "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBB..."
```

- Each key of the map is a server name of the descriptor (`server[].name`).
  The file holds no address, so a host that gets a new address needs no
  change.
- Each value is the ECDSA P-256 host key of the host
  (`/etc/ssh/ssh_host_ecdsa_key.pub`), without the comment. KubeOne sets
  no host key algorithms. Its ssh client asks a host for a host
  certificate first, then for the ECDSA P-256 key before the Ed25519 key.
  So a key of another type would fail each session.
- Each host needs an ECDSA P-256 host key and no ssh host certificate
  (`HostCertificate` in `sshd_config`). A host with a host certificate
  shows KubeOne the certificate, which no pin matches, so KubeOne refuses
  it. A host with Ed25519 host keys only gets no pin: lo stops with a
  message that names the host.
- The keys are public. Commit the file.
- lo reads the file only in the form that it writes:
  - one YAML document, with `apiVersion`, `kind` and `hosts`, each once;
  - each server name and each key in double quotes, so that a name like
    `123`, `true` or `yes` stays a name;
  - no anchor, alias or merge key, and no quote, backslash or control
    character in a key.

  A file in another form stops the run. The message names the rule and
  its line, so a hand edit is easy to fix.

`lo provision` writes the pin of each host into the KubeOne manifest
(`sshHostPublicKey`). KubeOne then refuses a host that shows another key.

Each KubeOne call of lo (`kubeone apply` in `lo provision` and
`lo recover`, `kubeone reset` in `lo destroy`, `kubeone status` in
`lo status`) reads a private copy of the manifest. lo writes the pins of
`host-keys.yaml` into that copy first, so the pins of the file count, not
the pins in the manifest. A cluster from before the pins needs only
`lo kubeone host-keys capture`, and a pin that `lo kubeone host-keys
forget` removed no longer counts. Each of these stops the call, and
KubeOne does not run:

- a host with no pin in `host-keys.yaml`;
- a host with a bastion host: lo does not support a bastion with pinned
  host keys yet;
- an `output.json` in `.kubeone/`, the host list of an older lok8s: its
  hosts have no pins. `lo provision` writes the hosts into the manifest
  with their pins and removes the file.

Without pins, `lo destroy` skips the node reset and deletes the
infrastructure, as after any failed reset: lo does not connect to the hosts
without their pins.

### A host with no pin stops the run

The check is on for every KubeOne cluster. A host with no pin stops
`lo provision` (and the provision step of `lo recover`) before the host
inventory is written, so `kubeone apply` does not run. The message names
the host and three ways to get a pin:

| Case | Command |
|---|---|
| A running cluster: each host is a Ready Node | `lo kubeone host-keys capture --domain <domain>` |
| A new or rebuilt host that is not in the cluster | `lo provision --trust-host-key <name>=SHA256:<fingerprint>` |
| The first provision of a new cluster | `lo provision --accept-new-host-keys` |

- `--trust-host-key` reads the key of the host with `ssh-keyscan` and takes
  it only when its SHA256 fingerprint is the given one. Get the fingerprint
  from another channel, for example the console of the provider at the
  first boot. Another key stops the run, and lo writes nothing. You can
  give the flag more than once.
- `--accept-new-host-keys` takes the key of each host that has no pin on
  first use, with no check, and prints a warning for each one. A host that
  has a pin is still read, and another key stops the run. With a pin for
  each host, the flag is refused.
- Neither flag replaces a pin. No environment variable turns the check off.
- lo writes the new pins into `host-keys.yaml` and prints each fingerprint.
  Compare it with the console of the host, then commit the file.

`lo recover` runs the checks that need no host before its rebuild, and the
inventory runs them again after it. Each reads the server names of the
descriptor with the variables of that time, and a variable can come from
the provider output (`SSH_USER`, for example). When the provider output
changes during a recover, the inventory can read other names than the check
before the rebuild. The inventory then stops before `kubeone` runs: a name
with no pin stops it, and so does a `--trust-host-key` name that is no
longer a server. With `--accept-new-host-keys`, the inventory takes the key
of each new name on first use, as the flag says. In each case, no host goes
to KubeOne without a pin. Get the pins of those hosts, then run
`lo provision`.

An existing KubeOne cluster has no pin file yet. Its next `lo provision`
stops until you capture the pins. The stop changes neither `kubeone.yaml`
nor a legacy `output.json` in `.kubeone/`: the hosts of the cluster stay
there. The manifest that the run rendered, without its inventory, is in the
staging file of the run, `.kubeone/kubeone.staging.<random>`. lo puts it in
place of `kubeone.yaml`, and removes `output.json`, only in a run that
passes the pin check. The next run removes it.

A run holds the lock `.kubeone/.manifest.lock` (flock) from the render of
the manifest to its publish, so two provisions of one domain do not build at
the same time. A run that finds the lock held waits as for the lock of the
pins (`LO_HOST_KEYS_LOCK_WAIT`), then stops and changes nothing. The bash
tree (the provision phase of `lo recover` on KubeOne runs it) takes this
lock with the `flock` command. Without the command, it warns and builds
without the lock: a second run of the domain at the same time is then not
stopped, and the staging files of earlier runs stay. Each run still
publishes only its own complete manifest. The lock of the pins has no such
fallback.

### Capture the keys of a running cluster

```bash
lo kubeone host-keys capture --domain prod.example.com
lo kubeone host-keys capture --domain prod.example.com --node worker-1
```

lo reads the key of each host of the descriptor that is a Ready Node, through
the Kubernetes API (no `ssh-keyscan`). For each Node it creates one short pod
in `kube-system`:

- The pod is bound to the Node by `nodeName`. It runs as user nobody, with no
  service account token, a read-only root file system, no capability and
  the image by digest.
- Its one volume is the public key file of the host, read-only.
- The key comes back in the termination message of the pod. The kubelet of
  the Node writes it into the pod status over its own TLS connection to the
  apiserver. lo does not read the log of the pod.
- lo asks the apiserver to delete the pods when it ends, also on an error
  or a signal. The delete does not wait for the pods to go, so a pod can
  stay for a short time. When the request fails, a warning names the
  command that deletes them.

The capture ends after 120 seconds at most, counted from its start: the
read of the Node list, the pods, and the wait for the lock of
`host-keys.yaml`. A step that has not ended then, or a call to the apiserver
that does not return, stops the run, and nothing is written. Each call of
`kubectl` has a request timeout of 30 seconds. After the run, the request
to delete the pods has 30 seconds of its own.

The trust anchor is the cluster CA in your kubeconfig. A Pod Security level
or an admission policy of `kube-system` can refuse a hostPath volume. lo
then stops with the message of the apiserver.

What a capture proves: the key comes from the kubelet of the Node. The
kubelet writes the status of the pod with its own client certificate. The
Node authorizer and the NodeRestriction admission plugin let a kubelet write
the status of the pods of its own Node only (a kubeadm cluster, as KubeOne
makes, runs both). lo also refuses a pod that runs on another Node than its
own, and it reads the container `read` only. So a Node cannot report a key
for another Node. But a compromised Node can report a false key for itself,
and a capture is no proof that a machine is the one that you rent. A
compromised control plane node is a full loss of the cluster already. For a
worker, compare each printed fingerprint with one from another channel (the
console of the provider at the first boot, for example) before you commit
`host-keys.yaml`.

lo prints the name, the SHA256 fingerprint and `new` or `unchanged` for each
host. A Node that reports another key than its pin stops the run, and
nothing is written. A descriptor that declares a server name twice stops
the run before any pod: lo cannot tell which host has which pin. A host that is not a Ready Node is skipped with a
warning, or stops the run when you name it with `--node`.

### After a rebuild of a host

A rebuilt host has a new host key, so its pin stops lo and KubeOne. Check the
host, then refresh the pin:

1. `lo kubeone host-keys forget <name> --domain <domain>`
2. Pin the new key: `lo kubeone host-keys capture --node <name>` when the
   host is a Ready Node again, or
   `lo provision --trust-host-key <name>=SHA256:<fingerprint>` when it must
   join first.
3. Commit `host-keys.yaml`.

### Two runs that write the pins

Each writer of `host-keys.yaml` holds a lock from its last read of the file
to the write: `lo kubeone host-keys capture` and `forget`, and
`lo provision` and `lo recover` when they record a key. The lock is
`clusters/<domain>/.host-keys.lock` (flock). So `lo provision` and
`lo recover` keep a pin that another run wrote while they ran. A host that
another run pinned with another key in that time stops the run, and lo
writes nothing.

A capture is stricter. When another run wrote `host-keys.yaml` while the
pods of the capture ran, the capture adds no pin, and you capture again.
The reason: a pin that another run added and a forget removed in that time
leaves the same bytes in the file, and a merge would bring the pin back.
lo sees the write because each writer replaces the file.

- A run that finds the lock held waits up to 60 seconds, then stops and
  writes nothing. `LO_HOST_KEYS_LOCK_WAIT` sets the wait in seconds (`0`:
  no wait).
- When `lo provision` and `lo recover` record a key, they need the `flock`
  command: the package util-linux on Linux, `brew install flock` on macOS.
  Without it, they stop and write nothing.
- The lock file, and a temp file that a killed write leaves, are not for
  git. A new project from `lo init` ignores them. In an existing project,
  add these lines to `.gitignore`:

```
**/clusters/*/.host-keys.lock
**/clusters/*/.host-keys.yaml.*
```

### The ssh sessions of lok8s

Before `kubeone apply`, the KubeOne driver removes the stale Node object of
a reinstalled static worker over ssh. These sessions trust the pins of
`host-keys.yaml` only, as KubeOne does: a known_hosts file for the run with
`StrictHostKeyChecking=yes`, `GlobalKnownHostsFile=/dev/null` and
`HostKeyAlgorithms=ecdsa-sha2-nistp256`. ssh reads no config file
(`-F none`), so an `ssh_config` of your account or of the system adds no
known_hosts source, proxy or forward, and `ForwardAgent=no` keeps your
agent on your machine. A host with no pin, a host with a bastion, and a
host that shows another key stop `lo provision` before the Robot servers
are named and before `kubeone apply`, and the Node object stays.

Not covered yet: three sessions of the Hetzner provider still accept any
key. The installimage step and the rescue check of `lo doctor` reach a host
in the rescue system, which makes new host keys at each boot. The readiness
wait of `lo recover` reaches the hosts right after their rebuild, when each
host has a new key. These sessions send no cluster key; KubeOne, which
does, checks the pins.

## Host firewall

The other major hardening layer (a default-deny host firewall) is the
opposite: it's **cluster resources**, Cilium `CiliumClusterwideNetworkPolicy`
objects that select the host endpoint. Always roll it out in **audit mode**
first (`policyAuditMode: true`), confirm with `hubble observe --verdict AUDIT`
that nothing critical (etcd 2379/2380, apiserver 6443, kubelet 10250, vxlan
8472) gets denied, *then* flip to enforce. Going straight to enforce
without a complete allow set will deadlock the cluster.

## Credentials and command lines

Every local user can read the command line of a process (`ps`,
`/proc/<pid>/cmdline`), and audit tools such as auditd store it. Thus `lo`
gives no credential to a child process as an argument:

- curl gets a bearer token, a user and password, or a body with a secret in
  a config on stdin (`curl -K -`), or as `-K <(…)` when stdin carries the
  body.
- jq reads a secret from stdin or from a pipe (`--rawfile`), not from
  `--arg`.
- kubectl gets the values of a Secret from a file or from an env file on
  stdin (`--from-env-file=/dev/stdin`), not from `--from-literal`.

This includes the Hetzner Cloud token, the Hetzner Robot password, the kubehz
token, the KKP token, the AWS keys, the claim nonce of `lo kubehz claim` and
the kubehz agent token in the agent CronJob. For the claim nonce, `lo` itself
gets the value as an argument with `--nonce <value>`: use `--nonce -` and give
the nonce on stdin. Both implementations follow the rule. `tests/unit/credentials_argv_test.bats`
and `internal/execx/argv_credentials_test.go` check it with sentinel values.

Each curl call of the lok8s tree passes `-q` as its first argument: the
calls of the bash implementation, the KKP calls of both implementations
and the script of the agent CronJob. curl then reads no config file of the
user: not `~/.curlrc`, not `$CURL_HOME/.curlrc` and not
`$XDG_CONFIG_HOME/curlrc`. A setting that you keep in that file (a proxy,
a CA bundle) does not apply to `lo`. Each call also runs without the TLS
log and trace variables `SSLKEYLOGFILE`, `GNUTLS_KEYLOGFILE`,
`GNUTLS_DEBUG_LEVEL`, `SSLTRACE`, `SSLDEBUG` and `SSLDEBUGFILE`: `lo`
removes them for curl only. When one of them is readonly in the bash
implementation, the call does not run, and `lo` names the variable.

Use these settings instead:

- A proxy: the environment variables `https_proxy` or `HTTPS_PROXY`,
  `http_proxy` (curl reads only the lower-case name), `ALL_PROXY` and
  `NO_PROXY`. No curl call of `lo` sets a proxy of its own.
- The CA for the TLS check: `CURL_CA_BUNDLE`, `SSL_CERT_FILE` or
  `SSL_CERT_DIR`, else the trust store of the system. For the KKP calls,
  `KKP_CA_CERT` (or `spec.kkp.caCert`) gives the CA: curl gets it as
  `--cacert`, which comes before `CURL_CA_BUNDLE`.

The kubehz api calls of the Go binary do not start curl: they use the
HTTP client of Go. It reads `HTTPS_PROXY`, `HTTP_PROXY` and `NO_PROXY`
(also in lower case), not `ALL_PROXY`. On Linux it reads `SSL_CERT_FILE`
and `SSL_CERT_DIR`, not `CURL_CA_BUNDLE`.

`lo kubehz node join` keeps the bootstrap token off argv too. It reads the
`kubeadm join` line of the platform into a kubeadm join configuration. It
writes the configuration to a file of mode 0600 in a new directory of mode
0700 under your temp dir (`TMPDIR`), and runs `kubeadm join --config <file>`.
It removes the file and the directory after the join, after a failure, and
after Ctrl-C, SIGTERM or SIGHUP. On a signal it stops `kubeadm` first (at most
10 seconds, then it kills `kubeadm`). A second Ctrl-C, SIGTERM or SIGHUP does
not end it sooner: the stop and the removal finish first. Only SIGKILL ends
it at once, and then the file and the directory stay. If the removal fails,
it names the directory. Delete that directory: it holds the token until the
ticket expires.

One exception stays: `lo kubehz node join --print-only` prints the
`kubeadm join` line, and that line holds the bootstrap token. When you run
the printed line, the token is on the argv of `kubeadm`. The token is valid
for ten minutes and for one join.
