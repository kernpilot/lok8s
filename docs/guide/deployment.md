# Deploying to Clusters

lok8s uses a two-step, **domain-based** pipeline: **build** the domain's
kustomization into ONE artifact, then **deploy** that artifact to a cluster.

> **Breaking change (domain-based build/deploy).** This replaced the old
> per-target model. `lo build`/`lo deploy` no longer loop over
> `targets/*/` on their own and no longer write
> `clusters/<domain>/artifacts/<target>/artifacts.yaml`. Instead **you** compose
> the domain's targets in `clusters/<domain>/kustomization.yaml`, and the
> framework renders that into a single `clusters/<domain>/artifacts.yaml`. There
> is no per-target `lo build <target>`. Domains with
> `spec.build.artifacts: split` (or a `spec.gitops.provider`) additionally
> emit committable
> per-resource files under `clusters/<domain>/artifacts/` (Secrets
> sops-encrypted) for GitOps consumers (see the
> [spec reference](../reference/specs.md)); `lo deploy` always applies the
> single `artifacts.yaml`.

Select the active domain with `lo use <domain>` (or per-command with
`--domain <domain>`); the examples below assume it is set.

## Compose the domain

Author `clusters/<domain>/kustomization.yaml`, a normal kustomization whose
`resources:` list the targets you want in this domain. Targets may be **local**
(under the domain's own `targets/`) or **shared** (a repo-level tree such as
`.targets/`, referenced with a relative path):

```yaml
# clusters/example.com/kustomization.yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - ./targets/networking      # local to this domain
  - ./targets/monitoring      # local to this domain
  - ../../.targets/cert-manager  # shared across domains
```

Each entry is a directory with its own `kustomization.yaml` (a kustomize base),
so ordering and composition are entirely under your control. Cluster-infrastructure
ordering still lives in `spec.bootstrap` and runs during `lo up`/`lo provision`
before workloads. See the [Addons guide](./addons.md).

## Build

```bash
lo build            # active domain
lo build --domain example.com
```

Runs `kustomize build --enable-alpha-plugins` over
`clusters/<domain>/kustomization.yaml` (with the secrets/khelm plugins, per-domain
secret isolation, and the `LOK8S_*` envsubst pass) and writes the result to a
single file:

```
clusters/<domain>/artifacts.yaml
```

If the domain has no `kustomization.yaml`, the build fails with:

```
domain example.com has no kustomization.yaml — compose its targets there,
e.g. resources: [./targets/foo, ../../.targets/bar]
```

When a git submodule of the project is not at the commit that the project
pins, or has changes, the build prints one warning line and continues (see
[The submodules of the project](#submodules)).

After each successful render, `lo build` also writes a build stamp beside
the artifact (`clusters/<domain>/artifacts.yaml.stamp`). `lo deploy`
compares the stamp with the checkout (see [The build stamp](#build-stamp)).

### Split output (GitOps) {#split-output}

A domain with `spec.build.artifacts: split` (or a `spec.gitops.provider`) also
emits committable **per-resource** files under `clusters/<domain>/artifacts/`:
`<Kind>.<namespace>.<name>.yaml`, and Secrets as sops-encrypted
`Secret.<ns>.<name>.sops.yaml` (data/stringData encrypted to the
`spec.gitops.age` recipients). This is the layout a reconciler (Flux
kustomize-controller with native sops decryption) watches; `lo deploy` still
applies the single `artifacts.yaml`. See the
[spec reference](../reference/specs.md) for the full field list.

**Encryption is decoupled from the split** via `spec.build.encrypt`:

```yaml
spec:
  build:
    artifacts: split
    encrypt:
      type: sops        # default (only supported value); anything else = hard error
      on: change        # default; or "always"
```

- `encrypt.on: change` (default) **skips re-encrypting unchanged Secrets.** sops
  mints a fresh data key on every encrypt, so re-encrypting an identical Secret
  churns the whole ciphertext each build. In `change` mode split decrypts the
  committed twin (with the ambient age key `lo build` already uses to read the
  store) and, if it **canonically** matches the fresh render (key order /
  formatting don't count), keeps the existing file byte-for-byte. If the prior
  can't be decrypted (no key, corrupt, missing), it re-encrypts (fail safe: it
  can't prove "unchanged"). A Secret that vanished from the render still gets
  pruned (present-in-render decides pruning, not whether it was re-encrypted).
- `encrypt.on: always` re-encrypts every Secret every build (the original
  behavior; no compare).

> Chart-minted random secrets still need pinning (chart `existingSecret` hooks +
> the secrets plugin). `on: change` only suppresses churn when the **rendered**
> value is stable: a value that changes every render is a real change and gets
> re-encrypted. Verify with a double-build diff before pointing a reconciler at
> the output.

### CI render without secrets (`--no-secrets`)

`lo build --no-secrets` splits **only** non-Secret resources. It never renders,
re-encrypts, prunes, or even reads a committed `Secret.*.sops.yaml`, and it does
**not** invoke the secret generators, so it needs no secrets store and no age
key. This is the CI render path: regenerate the non-secret artifacts (e.g. after
an image-automation pin bump) on a runner that has neither the store nor the key,
without touching (or accidentally deleting) the committed encrypted Secrets.

```bash
lo build --no-secrets --domain example.com   # CI: non-secret artifacts only
```

**Store-free render.** `--no-secrets` exports `LOK8S_SECRETS_DISABLE=1` to the
underlying `kustomize build`, which makes the `secrets.lok8s.dev` exec generator
emit nothing and never read `$PATH_SECRETS`. This, not the split shaping alone,
is what makes the render truly store-free: without it the `kustomize build`
step would still invoke the generator and mint/read the store, even though the
split later leaves the committed encrypted Secrets inert. See
[`LOK8S_SECRETS_DISABLE`](../reference/kustomize-plugins.md#env-contract).

The swap's prune is guarded to leave `Secret.*.sops.yaml` alone (without the
guard, a `--no-secrets` build's empty secret stage would sweep every committed
Secret, and a pruning reconciler would then delete them from the cluster). A
non-Secret resource dropped from the render is still pruned as usual.
`--no-secrets` cannot be combined with `--single` (it shapes the split emit).

### List the keys of the Secrets (`--keys-only`)

`lo build --keys-only` prints the render of a domain to stdout. It prints no
Secret value: each Secret in the final render shows its key names with
empty values. This applies to every Secret, not only to the Secrets of the
`secrets.lok8s.dev` generator: a plain Secret manifest, a kustomize
`secretGenerator`, a Helm chart's Secret, a value that a patch adds, and a
Secret in a `List`. In each Secret, lo also empties the values of the
labels and annotations (the keys stay) and removes the comments. The build
does not read, decrypt or mint a secrets
store, so it needs no store and no age key. Use it to compare the keys that
a generator makes with the keys that a consumer expects, for example in CI.

```bash
lo build --keys-only --domain example.com > keys.yaml
```

Each Secret in the output gets the annotation
`secrets.lok8s.dev/keys-only: "true"`, so `lo build` and `lo deploy` refuse
the output (see below). `--keys-only` empties Secrets only. Every other kind
prints as it is rendered: a value in a `ConfigMap`, for example, prints. lo
empties the values with `yq` after the kustomize build and
the variable substitution, so the build needs the pinned `yq`. `yq` writes
the stream: its layout (for example, the indent of lists) can be different
from `artifacts.yaml`.

The annotation `kubectl.kubernetes.io/last-applied-configuration`, which
`kubectl apply` writes, can hold the values of a Secret. `lo build
--keys-only` refuses a Secret that has this annotation: it prints an error
that names each such Secret (`Secret <namespace>/<name>`), prints nothing to
stdout and exits with an error. Remove the annotation from the source
manifest.

`--keys-only` prints no value, but it prints the hashes of values that the
render already holds. For example, a kustomize `secretGenerator` Secret has
a hash of its values in its name (`<name>-<hash>`), and a Helm chart can
put a checksum of a Secret in an annotation of a pod template.

`--keys-only` writes no file. It does not change `artifacts.yaml` or the split
directory. You cannot use it with `--split` or `--single`.

`--keys-only` does not print the stderr of the render (kustomize and its
plugins) and of `yq`, because an error can quote an input value. When the
render fails, `lo` prints one line that says so and exits with an error. To
see the cause, run the build without `--keys-only`.

Before the render, `lo` checks the installed Secret plugin: the plugin must
have the keys-only run (`Secret --capabilities` prints the line
`keys-only`). An older plugin does not know the keys-only setting, so `lo`
stops with an error and renders nothing. Run `lo toolchain install` to
install the plugin of your `lo`. `lo-full` renders with its own plugin and
needs no check.

The plugin home (`KUSTOMIZE_PLUGIN_HOME`, else `<project>/.kustomize`) must
exist. kustomize uses the first plugin home that exists, and without the
project's home it would load plugins from directories under
`XDG_CONFIG_HOME` or `HOME` that `lo` does not check. `lo` gives kustomize
the home that it checked. The Secret plugin
(`secrets.lok8s.dev/v1/secret/Secret`) must be in the home too, also when the
domain has no `secrets.lok8s.dev` Secret: without it, a kustomize that has Go
plugin support would load a Go plugin (`Secret.so`) that `lo` cannot check.

The check is a compatibility check. It is not isolation and not
attestation: a plugin that prints `keys-only` but does not have the run, or
a plugin file that is replaced after the check, gets through. Install the
plugin of your `lo` from a source that you trust.

`lo build` never writes an object with the `secrets.lok8s.dev/keys-only`
annotation into `artifacts.yaml` or the split directory. These commands do
not apply a manifest that holds one:

- `lo deploy` and `lo hooks` (the hooks of the Tilt extension) refuse an
  `artifacts.yaml` with the annotation, and one that they cannot read. Each
  reads the artifact once and uses the copy that it checked: `lo deploy`
  applies that copy (also the subset of `-l key=value`), and `lo hooks`
  selects its objects from it. To select the CRDs and the subset of `-l`,
  `lo deploy` splits the copy at its `---` lines. It stops with an error
  on a `---` line with more text on it (`--- # note`), which kustomize
  does not write. The bash implementation reads such a line as a
  separator.
- The bootstrap (`lo up`, `lo provision`, `lo bootstrap`) refuses an entry
  whose render holds the annotation, for example keys-only output saved as
  an addon resource. The dry run applies nothing and has no such check.
- The bootstrap checks each `restore.d` entry before it applies it: the
  working copy in the store (`secrets/restore.d/<name>.yaml`), which it
  reads once and applies from that copy, and else the decrypted
  `<name>.sops.yaml`. An entry with the annotation is skipped with an
  error. When the working copy holds the annotation, lo does not use the
  `.sops.yaml` file of that entry: remove or replace the working copy. A
  working copy that cannot be read, or that does not parse as YAML, gets
  a warning, and lo uses the `.sops.yaml` file, which it checks too.
- The KubeOne driver checks each file of the addons directory of the
  manifest (`addons.path`, for Hetzner the cilium and CCM renders in
  `<work dir>/addons/`) before it runs `kubeone apply`. A file with the
  annotation, one that does not parse, one that is not a regular file (a
  FIFO, a device), or a directory that cannot be read stops the apply.
  KubeOne reads its manifest when it starts and the addons later, at its
  addons step, and the work dir is shared. So lo reads `kubeone.yaml`
  once, and KubeOne reads a copy of those bytes
  (`<work dir>/.kubeone-run-<random>.yaml`, mode 0600), also when the
  manifest has no `addons.path`. With an addons path, lo writes the bytes
  that it checked into a new private run directory
  (`<work dir>/.kubeone-run-<random>/`, mode 0700, files 0600), and the
  copy of the manifest names it in `addons.path`, with the aliases and
  merge keys (`<<`) of the manifest resolved. `./addons`, `./addons/`
  and `addons` name the same directory. lo reads a `..` in `addons.path`
  as a step back in the text of the path, not on the disk: `a/../addons`
  is `addons`, also when `a` is a symbolic link. A `..` or an absolute
  path can name a directory outside the work dir: lo copies and checks
  it in the same way. A `kubeone.yaml` with more than one YAML document
  (a `---` line after the spec starts a second one), and an `addons.path`
  that is not a string (`false`, a number, a mapping, a list), stop the
  apply. lo removes the run directory and the copy of the manifest when
  `kubeone apply` ends, and when lo stops on a signal that it can catch
  (SIGINT, SIGTERM, SIGHUP; under `nohup`, lo ignores a SIGHUP). On a
  SIGHUP, the Go `lo` stops `kubeone`, removes the copy and its other
  temporary files (the provider config of `lo provision`), and then ends
  with the SIGHUP. A SIGKILL can leave the copies in the work dir. A
  second signal while lo removes them can also leave them. The copies
  hold the CCM render, with its Hetzner token, in plaintext. After such a
  stop, remove `.kubeone-run-*` by hand. When a write of the copy fails
  (a full disk), lo removes the part that it wrote. When the Go `lo`
  cannot remove that part, it shows the path of the file: remove that
  file by hand. If lo cannot remove the run directory or the copy of the
  manifest after the run, lo shows the path. For example, this occurs
  when the work dir is not writable. The bash implementation shows the
  message of `rm`. Remove the path by hand.

  The copy of the manifest is beside `kubeone.yaml`, so the other paths
  of the manifest (the CA file, the audit and node-selector files) are
  the same, and KubeOne reads these from the work dir, not from a copy.
  So a writer who can create or rename files in the work dir can also
  replace these files: keep the work dir writable only by you. lo does
  not write over a file that is at the path of the copy already, and it
  stops the apply. The two implementations differ when a file appears at
  that path after lo checked it: the Go `lo` keeps that file, and the
  bash implementation removes it when the apply ends.
- The Tilt extension runs `lo tilt preflight` on its manifest (the domain
  artifact and the service overlays on it) before it applies anything, on
  every load. A manifest with the annotation, or one that cannot be read
  from stdin, stops the load. The `preflight` setting and
  `LOK8S_PREFLIGHT=0` turn off only the cleanup of stuck objects, not this
  check.

These commands pass on the bytes that they checked, with no change: the
final newlines of a last `|+` block scalar stay. The bash implementation
keeps these bytes out of its trace: with `bash -x` or `BASH_XTRACEFD`, the
functions that hold a render, an artifact or a decrypted manifest turn
tracing off until they return. It sends them to `kubectl` and `yq`
through pipes, not here-strings, which bash can write to a file in
`TMPDIR`.

Each check parses the YAML, so a quoted key, a flow-style map and a `List`
item count. The annotation counts at any depth of an object, so a custom
resource that holds a Secret template with the annotation is refused too.
So is a resource that names the annotation as a key under a nested
`metadata.annotations`, for example an admission policy whose pattern
forbids it; a rule that names the key in a CEL expression is not a match.
A render or an artifact that does not parse as YAML also stops with an
error. The existing artifacts do not change. The bash implementation
checks with `yq`, so it also stops when `yq` is not installed or is older
than v4.47.1 (no `--yaml-fix-merge-anchor-to-spec`). Use yq v4.54.3 or later,
the pinned release.

The flag is the only way to start a keys-only render. lo controls the
plugin setting that it uses (see the
[env contract](../reference/kustomize-plugins.md#env-contract)). Do not
export that variable. An older `lo` does not have the checks above. A
repository can refuse the annotation in its committed artifacts, for
example with a CI check.

## Deploy

```bash
lo deploy            # active domain
lo deploy --domain example.com
```

Applies the single `clusters/<domain>/artifacts.yaml` to the cluster in two phases:

1. **CRDs first**: the deploy extracts `CustomResourceDefinition` resources and
   applies them server-side, then waits for them to become Established.
2. **Apply the rest + wait**: the deploy applies the whole artifact server-side
   (re-applying the CRDs is a no-op), then waits for the artifact's own
   Deployments/DaemonSets/StatefulSets to become ready (best-effort, 120s).

Workload-plane ordering is intentionally not a framework primitive: kubectl
handles in-manifest order; Tilt handles runtime deps via `resource_deps`;
cluster-infra ordering lives in `spec.bootstrap`.

Before the first phase, `lo deploy` checks the build stamp of the artifact
(see [The build stamp](#build-stamp)).

### The build stamp {#build-stamp}

`lo deploy` applies an artifact only when the checkout of today built it.
For this, `lo build` writes a build stamp beside each artifact that it
writes:

```
clusters/<domain>/artifacts.yaml.stamp
```

The stamp is a text file with mode 0600. It records:

- the domain;
- the SHA-256 of the artifact, and its number of documents;
- the time of the build (UTC);
- the version of `lo`;
- the secret store that the build read (the store of the domain, else the
  flat store) and one keyed digest (HMAC-SHA256) of all of its files, or
  `secrets none` for a `--no-secrets` build. lo never records a digest for
  each file, and it never prints the digest. The key is in
  `clusters/<domain>/.artifacts.stamp.key` (32 random bytes as 64 hex
  digits, mode 0600). The first `lo build` of the domain that reads a store
  makes it. Without the key, the digest does not let a person test a guess
  of a secret;
- the folder of the project in its checkout (`.` at the top of the
  checkout, `none` when the project is in no checkout). Two projects in one
  checkout have the same `source` lines, so this line keeps the stamp of
  one project from passing in the other;
- one `source` line for each repository that the render can read: the
  commit, and a digest of the uncommitted changes (see
  [What the stamp covers](#build-stamp-scope)).

Before it applies anything, `lo deploy` compares the stamp with the
artifact, the `lo` version, the secret store and the checkout of today. On
the first difference, it prints one error line, applies nothing and exits
with code 1. `-l` does not change the check. lo checks in this order:

1. The artifact has no stamp.
2. The stamp is not a regular file: a symbolic link, a folder or a named
   pipe. `lo build` writes a regular file and does not write over such an
   entry, so remove it first.
3. The stamp does not parse.
4. The stamp is for another domain.
5. The artifact changed after `lo build` wrote it.
6. Another version of `lo` built the artifact. A leading `v` does not
   count: `v0.15.2` and `0.15.2` are the same version.
7. The secret store changed, or the stamp key is gone. lo compares the
   store only when the stamp records one.
8. lo cannot read the state of the checkout, for example because `git`
   fails.
9. The project is in no git checkout, and `lo build` made the artifact in
   a git checkout (see [A project outside git](#build-stamp-no-git)).
10. The project is in another folder of its checkout: the stamp is from
    another project of the same checkout.
11. The checkout of the project is at another commit.
12. The uncommitted changes of the checkout are not the changes that
    `lo build` saw.
13. Another repository changed: a submodule is at another commit or has
    other changes, or a repository is new or gone.

For each refusal, run `lo build --domain <domain>` again, then
`lo deploy`. For example:

```
[error] refusing to apply example.com: lo build made /work/shop/clusters/example.com/artifacts.yaml at commit 1a2b3c4d5e6f (2026-12-07T10:00:00Z), and the checkout is at 6f5e4d3c2b1a now. Run 'lo build --domain example.com' again.
```

`lo build` does not stop on a problem with the stamp. When the entry at
the path of the stamp is not a regular file (a symbolic link, a folder or
a named pipe), `lo build` does not write over it: it keeps the entry,
writes no stamp and prints one warning line. Remove the entry, then run
`lo build` again. In these other cases `lo build` removes the old stamp,
writes no new one and prints one warning line:

- lo cannot read the state of the checkout. A symbolic link to a
  directory outside the checkout is one such case (see
  [What the stamp covers](#build-stamp-scope)).
- lo cannot read or make the stamp key. lo does not replace a file at the
  path of the key that is not a valid key: remove it, then run `lo build`
  again.
- The checkout changed while `lo build` ran. lo reads the state before and
  after the render, and the two are not the same.
- The secret store changed while `lo build` ran. lo reads the digest of
  the store before and after the render, and the two are not the same.
  The stamp records the digest from before the render.
- lo cannot write the stamp.

`lo deploy` then refuses the artifact until the next `lo build`. A build
that fails keeps the old artifact, so it also keeps the old stamp.

#### Keep the stamp out of git {#build-stamp-gitignore}

A stamp describes one checkout, so a stamp in a commit is the stamp of
another checkout. The stamp key also belongs to one checkout. A new project
from `lo init` ignores both. In an existing project, add these lines to
`.gitignore`:

```
**/clusters/*/artifacts.yaml.stamp
**/clusters/*/artifacts.yaml.stamp.*
**/clusters/*/.artifacts.stamp.key
**/clusters/*/.artifacts.stamp.key.*
```

The lines that end in `.*` are for the temp files of the writes. When git
does not ignore the stamp or the stamp key, `lo build` prints a warning
line that names each of them.

#### A project outside git {#build-stamp-no-git}

lok8s works without git. When the project is in no git checkout, the stamp
has the lines `project none` and `source . none none`. When the project is
in no git checkout at deploy time, `lo deploy` checks the domain, the
artifact, the `lo` version and the secret store. Then:

- When `lo build` also ran in no git checkout, `lo deploy` does not compare
  the folder of the project and the sources. It prints one warning line
  and applies the artifact.
- When `lo build` ran in a git checkout, `lo deploy` refuses the artifact,
  because it cannot compare the sources of that build. Examples are a copy
  of a checkout without its `.git` folder (an export) and an artifact with
  its stamp that you copied out of a checkout. Deploy from the checkout
  that built the artifact, or run `lo build` again in the copy.

An artifact without a stamp is always refused. The warning line:

```
[warn] lo deploy: example.com is not in a git checkout, so lo cannot tell which source built /work/shop/clusters/example.com/artifacts.yaml.
```

The refusal:

```
[error] refusing to apply example.com: lo build made /work/shop/clusters/example.com/artifacts.yaml in a git checkout (at commit 1a2b3c4d5e6f), and the project is in no git checkout now, so lo cannot compare the sources. Deploy from the checkout that built it, or run 'lo build --domain example.com' again.
```

#### What the stamp covers {#build-stamp-scope}

The stamp has one `source` line for each of these repositories:

- the checkout of the project;
- each initialised submodule, nested submodules too;
- the checkout of a root directory that is not in one of the repositories
  above.

The root directories are `clusters/` (`PATH_CLUSTERS`), `.lok8s/`
(`PATH_LOK8S`) and each service directory that `services.yaml` or a
`services.*.yaml` file of the project names.

lo reads each of these repositories as a whole. The changes of a
repository are a digest of:

- each tracked file with a change, staged or not, and each deleted file;
- each file marked assume-unchanged, and each file marked skip-worktree
  that is on disk (`git status` does not compare these);
- each untracked file that git does not exclude. These are the untracked
  files that `git status` shows;
- for each symbolic link to a file outside these repositories, the bytes
  of that file. A file in one of the repositories counts there.

git excludes a file with `.gitignore`, `.git/info/exclude` and the
`core.excludesFile` setting. A file that you hide with one of these is not
in the stamp. lo trusts these excludes as it trusts `.gitignore`: the
stamp finds a stale artifact, it does not stop a hostile user.

People and tools keep work folders in a checkout, for example the
worktrees of other tasks. Some of these folders hold a decrypted secret
store. Exclude each work folder: add it to `.gitignore`, or to
`.git/info/exclude` for a folder that only your checkout has. An untracked
file in a work folder that git does not exclude stops `lo deploy` until the
next `lo build`.

lo cannot fingerprint a directory outside these repositories. When a
symbolic link leads to such a directory, `lo build` writes no stamp and
prints a warning line with the path of the link, and `lo deploy` refuses
the artifact.

lo leaves out these files:

- the outputs of `lo build` in each domain folder (a folder of `clusters/`
  whose name is a domain name): `artifacts.yaml`, `artifacts.yaml.stamp`,
  the stamp key `.artifacts.stamp.key` and the split folder `artifacts/`;
- the secret store of each domain folder (`secrets/`) and the flat store
  `.secrets/`. The stamp has its own digest of the store that the build
  read;
- `clusters/.active`, the active domain of the checkout.

Each other file counts, for example a `tmp.values.yaml` in a domain
folder, or a file in a folder of `clusters/` whose name is not a domain
name, such as `.targets/`.

#### What the stamp does not cover {#build-stamp-limits}

The stamp finds the usual drift: a checkout at another commit, an edit
after the build, a submodule at another commit. It does not prove that the
artifact is the render of the checkout. These inputs are not in the stamp:

- files that git excludes;
- the outputs and the secret store of another domain. A render that reads
  them changes when they change, and `lo deploy` does not see it;
- a file outside the repositories of the stamp that a render reads by its
  path, not through a symbolic link;
- the environment, for example the `LOK8S_*` variables of the envsubst
  pass;
- the tools (kustomize and its plugins), other than the `lo` version;
- remote inputs, for example a remote kustomize base or a chart from a
  registry.

The stamp is not a signature. A user who can write the artifact can also
write the stamp. It stops a mistake, not an attacker.

`lo deploy` checks the whole stamp. The Tilt hooks `lo hooks recreate` and
`lo hooks apply` check the stamp, the artifact, the `lo` version and the
secret store, but they do not read the checkout. They do not compare the
commit and the uncommitted changes, because a hook runs after an edit that
`lo build` did not see yet. Tilt itself applies the artifact without the
check, and so does the deploy hook of the operator, which runs in the
operator image and has no checkout.

Each `lo build` reads the state of the checkout two times, and each
`lo deploy` reads it one time. Each read runs about five `git` calls for
each repository of the stamp.

### Selective deploy (`-l` / `--label`)

Deploy only the resources carrying a given label with `-l key=value` (optional;
omit it to apply everything):

```bash
# Deploy only the objects labelled lok8s.dev/name=zitadel
lo deploy -l lok8s.dev/name=zitadel

# The key may be any label key, not just lok8s.dev/*
lo deploy -l app=frontend
```

Selective deploy is **opt-in**: it matches on labels you put on your resources, so
it only works if those resources actually carry the label. The idiomatic way is a
kustomize `labels:` block on the target you want to address:

```yaml
# clusters/example.com/targets/zitadel/kustomization.yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
labels:
  - pairs:
      lok8s.dev/name: zitadel
    includeSelectors: false
resources:
  - deployment.yaml
  - configmap.yaml
```

With that, `lo deploy -l lok8s.dev/name=zitadel` applies exactly that target's
objects out of the composed artifact. lok8s does **not** require or lint these
labels. Add them only for the subsets you want to address individually.

## Deployment Domains

Deployment domains let you deploy content to another domain's cluster. They have a `deploy.lok8s.yaml` with a `clusterRef`:

```yaml
# clusters/api.example.com/deploy.lok8s.yaml
apiVersion: cluster.lok8s.dev/v1beta1
kind: Deploy
metadata:
  name: api
spec:
  clusterRef:
    domain: example.com    # deploys to this cluster
```

A deploy domain composes its own targets in its own
`clusters/api.example.com/kustomization.yaml`, exactly like a cluster domain.
Build and deploy work the same way. They just apply to the referenced cluster's
kubeconfig:

```bash
lo build --domain api.example.com
lo deploy --domain api.example.com
# selective deploy works here too:
lo deploy --domain api.example.com -l lok8s.dev/name=api
```

## Full Lifecycle: Provision

The `lo provision` command runs the full lifecycle for a cluster domain:

```bash
lo provision --domain example.com
```

1. Creates the cluster (via driver contract)
2. Applies `spec.bootstrap` addons via the framework bootstrap
3. Registers with kubehz (if `spec.kubehz.access` is set)

`lo deploy` (headless/CI) or Tilt (local dev) handles workload deployment separately: it is not part of `provision`.

### Hetzner: the owner mark {#hetzner-owner-mark}

A Hetzner Cloud project can hold the parts of more than one cluster, or
parts of other persons. The Hetzner provider finds the parts of the
descriptor (`hetzner.json`) by their names. A name alone does not tell
whose part it is, so lok8s marks its own parts.

**The mark.** lok8s puts the label `lok8s.dev/owner=<mark>` on each part
that it creates: servers, SSH keys, networks, load balancers, floating IPs
and volumes. The mark is the first 32 hex characters of the SHA-256 of the
domain (`clusters/<domain>/`) and the descriptor's `cluster_name`, each
followed by a newline:

```bash
printf '%s\n%s\n' <domain> <cluster_name> | sha256sum | cut -c1-32
```

Two clusters with the same `cluster_name` in two domains get two marks. Do
not put two clusters with the same domain and the same `cluster_name` in one
Hetzner project: they get the same mark. Keep the cluster spec at
`clusters/<domain>/cluster.lok8s.yaml`: lok8s refuses `.` and `..` as a
domain.

**What lok8s does with an existing part.** lok8s uses or changes an
existing part only when it has the mark of this cluster:

- A part with a descriptor name and no mark, or with the mark of another
  cluster, stops the provision. lok8s stops before it creates or changes
  anything, and it shows each part with its kind, name and id.
- A reference to another part (the `ssh-key`, `network`, `volume`,
  `firewall`, `placement-group`, `primary-ipv4` and `primary-ipv6` of a
  server; the `server` of a volume or a floating IP; the `network` and
  primary IPs of a load balancer) must name a part with the mark. lok8s
  checks every reference before the first create and shows all refusals at
  once. It checks each reference again right before its create, and it gives
  `hcloud` only the id of the part, never a name. A key with a suffix
  (`"server#2"`) is the same reference. A number on `ssh-key`, `network`,
  `server`, `volume`, `firewall` or `placement-group` is an index into the
  descriptor list of that kind; a string is the name of a descriptor part,
  or an id or a name of a part outside the descriptor.
- A reference that `hcloud` takes for one part only (the `server` of a
  volume or a floating IP, the `network` of a load balancer) takes one
  index, id or name, not a list. A reference to a bare-metal server
  (`#cloud.root`) is refused: it is not a Hetzner Cloud part.
- lok8s does not create firewalls, placement groups and primary IPs. To use
  one, put the mark on it yourself (see the steps below). This is also true
  for a snapshot or a backup that you give as the `image` of a server by its
  id. An image name (`ubuntu-24.04`) is a public image and needs no mark.
  Write an image id as plain digits (`4711`): `hcloud` reads `+4711` and
  `04711` as the id 4711 too, so lok8s refuses these forms. An image is one
  value, not a list.
- Each key of a part is a flag of `hcloud <kind> create` for the kind of
  the part, with an optional suffix (`"server#2"`). A flag of the `hcloud`
  command itself is never a key: `context`, `config` and `endpoint` select
  another project or API, and a switch such as `quiet` or `debug` reads no
  value, so its value became a flag of its own. lok8s refuses such a key,
  and each other key that is not on the list of the kind (for example
  `"network=999"`), before the first create, and shows all refusals at
  once. A switch of the kind (for example `start-after-create`,
  `automount`, `without-ipv4`) takes `true` or `false`. lok8s gives
  `hcloud` each value as one token (`--location=fsn1`), so a value never
  becomes a flag.
- A value must not have a control character (U+0000 to U+001F, U+007F).
  This is also true for the values in `#subnets`, `#targets` and
  `#services`. A name and an image must not start or end with a space.
- A server without `ssh-key` in the descriptor gets no SSH key from
  Hetzner. lok8s gives `hcloud server create` the flag `--ssh-key=` with no
  value, so `hcloud` does not add the keys of its option
  `default-ssh-keys`: lok8s cannot check the mark of these keys. Write each
  key that a server must have in `ssh-key`.
- Right before each change (a subnet, a floating IP assignment, a load
  balancer network, target or service, each retry, each removal), lok8s
  reads the parts by id again and checks their mark. Before a load balancer
  target is added (also at each retry), lok8s reads the load balancer and
  the server of the target. A part that changed,
  or a read that failed, stops the step: no change of that part follows.
- A change that fails stops its step, and the provision fails. An answer
  that the thing exists already is accepted only when a new read shows it.
- A `label-selector` target of a load balancer gets the term
  `lok8s.dev/owner=<mark>`, so the load balancer sends traffic only to the
  servers of this cluster. A `server` target must be a server of the
  descriptor. After the targets are set, lok8s removes each target that can
  send traffic to a server of another owner: a selector without the term
  (from an older lok8s, or one that the descriptor no longer has), and a
  server target whose server has no mark. lok8s removes such a target also
  when it could not add the new target: then the load balancer sends traffic
  to fewer servers until the next `lo provision`. A server that lok8s did not
  create (for example, a machine-controller worker) has no mark, so a
  selector target does not select it.
- The inventory for KubeOne (API endpoint, hosts, the private network of the
  cloud controller manager) contains only parts with the mark.
- `lo destroy` deletes only the parts that have the label
  `lok8s.dev/cluster=<cluster_name>` and the mark of this cluster. A part
  with the cluster label and no mark, or with the mark of another cluster,
  is not deleted. The destroy plan shows each such part as skipped, with the
  reason and the `hcloud <kind> add-label` command that marks it. A part
  that loses its mark after the plan is kept too, and the destroy shows
  the same warning for it. The destroy keeps these parts on purpose, so it
  exits `0`. Its last line counts them by kind and names each one in the
  delete order, for example `lo destroy: kept 2 resources with
  lok8s.dev/cluster=prod that do not have the owner mark of this cluster (1
  server, 1 network): server 23 'old-0', network 26 'old-net'`. It names at
  most 10 parts, then `and <n> more`. A part without the mark that appears
  after the plan gets no `hetzner: skipped` warning. Only the last line
  names it. In the destroy plan, in the warnings and in the last lines of
  the destroy, these characters of a name show as `?`: each control
  character (C0, DEL and C1), each backslash, the line and paragraph
  separators (U+2028, U+2029), these bidi, zero-width and invisible format
  characters (U+00AD, U+061C, U+200B to U+200F, U+202A to U+202E, U+2060 to
  U+2064, U+2066 to U+2069, U+206A to U+206F, U+FEFF), the Hangul fillers
  (U+115F, U+1160, U+3164, U+FFA0), the variation selectors (U+180B to
  U+180F, U+FE00 to U+FE0F, U+E0100 to U+E01EF) and the tag characters
  (U+E0000 to U+E007F). Thus an emoji with a variation selector shows a
  `?` after it. Other characters, also multibyte ones such as `ö-測試`,
  stay. As a result, a name cannot split a line, send a control character to the
  terminal, turn the text around or hide one of these characters. The id
  identifies the part exactly.
- The destroy lists the parts with `hcloud <kind> list -l
  lok8s.dev/cluster=<cluster_name>`, and the Hetzner API applies this
  selector. Thus a part with another cluster label is usually not in the
  list. The destroy does not delete a part of the plan that is not in its
  list. Such a part is gone, or its cluster label changed after the plan. The
  warning for it is `hetzner: skipped <kind> <id> of the confirmed plan`,
  and it says that the part is gone or is not of this cluster.
- The destroy also checks the cluster label of each listed part again.
  This check finds a part only when a list did not apply its selector. Such
  a list can give a part with another cluster label or with no cluster
  label. The destroy does not delete such a part. The plan shows a
  `hetzner: skipped` warning for each such part that its list gives. The
  destroy shows this warning only for such a part that the plan names. The
  last lines of the destroy name each such part with its kind, id, name
  and reason. They also
  name a part that appears after the plan. For example: `lo destroy: skipped
  server 44 other-0: it has lok8s.dev/cluster=other, not
  lok8s.dev/cluster=prod`. When the plan named the part, the reason starts
  with `the plan named it, and now it has`. When the destroy also kept
  parts, the line that counts them comes after these lines. Else a
  `lo destroy: skipped` line is the last line.
- Two domains with the same `cluster_name` in one Hetzner project have two
  marks, so the destroy of one domain does not delete the parts of the
  other domain. When a list of parts fails, the hetzner provider stops
  before it deletes a part. (With KubeOne, `kubeone reset` runs before this
  step and can have deleted the dynamic workers.)
- `lo recover` reimages a cloud server by the id that it checked, and it
  reads the server by that id again right before the reimage. A server that
  has another name or no mark at that time is not reimaged.

**Limits.** lok8s checked these rules against hcloud v1.70.2, and again
against v1.72.1, the release that the lok8s `.bin/b.yaml` pins: the flag
lists of each kind, the switches, and how `--ssh-key=` turns off
`default-ssh-keys`. Another `hcloud` version can have other flags or
defaults, and lok8s does not check the version. A check and the change
after it are two API calls. The Hetzner
API cannot make a change depend on a label, so another person or run can
change a part between the two calls. When a part with the id that lok8s
gives `hcloud` is deleted in that time, `hcloud` looks for a part with that
id as its name. The inventory shows the parts at the time of the
`lo provision`. An `ip` target of a load balancer is an address: lok8s
cannot know whose address it is.

**When a provision stops after it made changes.** lok8s shows each change
of the run: the parts that it created (with their ids), and each other
change with its result. A change that `hcloud` did not confirm can be done
all the same (the answer can be lost). The ids that lok8s knows are in
`hetzner.dump.json` in the work directory. Each part that lok8s created has
the mark, so the next `lo provision` adopts it and does the rest.

**After an upgrade from an older lok8s (one time).** The parts of an
existing cluster have no mark. The first `lo provision` stops and shows one
command for each part:

```text
[error] hetzner: refused network 'prod-net' (id 1234567): it exists, but it does not have the owner mark of this cluster (lok8s.dev/owner=<mark>). [...] first make sure that id 1234567 is yours ('hcloud network describe 1234567'), then mark it one time: hcloud network add-label 1234567 lok8s.dev/owner=<mark>. [...]
```

lok8s found each of these parts by its name only, and a name does not tell
whose part it is. `lo destroy` does not delete a part without the mark:
mark the parts first, or delete them yourself. Do not run the commands
without a check:

1. For each part, run `hcloud <kind> describe <id>`. Make sure that the
   part is a part of this cluster (its labels, its servers, its addresses).
2. Run the `hcloud ... add-label` command for each part that is yours.
3. If a part is not yours, give the part in the descriptor another name.
4. Run `lo provision` again.

Mark a primary IP, a firewall, a placement group or a snapshot image the
same way, with the command of its kind:

```bash
hcloud primary-ip add-label <id> lok8s.dev/owner=<mark>
hcloud firewall add-label <id> lok8s.dev/owner=<mark>
hcloud placement-group add-label <id> lok8s.dev/owner=<mark>
hcloud image add-label <id> lok8s.dev/owner=<mark>
```

lok8s does not adopt an unmarked part by itself, and it has no flag for
that. If you rename the domain, the mark changes. A part with the mark of
another cluster stops the provision too. Use
`hcloud <kind> add-label --overwrite <id> lok8s.dev/owner=<mark>` only when
you know that the old mark is yours: calculate the mark of the old domain
with the command above and compare it with the label of the part.
`--overwrite` removes the protection of the old mark.

### Re-applying bootstrap only (`-b`)

The last step of `lo provision` applies the `spec.bootstrap` addons (Cilium,
cert-manager, Rook, …) in `dependsOn` order with `wait:` health gates.
To **re-apply that bootstrap graph on an already-provisioned cluster** without the
infrastructure reconcile (no `hcloud`/`kubeone` calls, no Hetzner API check), pass
`-b` / `--bootstrap`:

```bash
lo provision --domain my-cluster.example.com --bootstrap
```

It skips the provider reconcile and `driver::provision`, then runs the **same
bootstrap DAG** against the existing kubeconfig. Because the `dependsOn` / `wait:`
gates still fire, this is the gated way to **roll a bootstrap-addon upgrade**: bump
the addon's pinned version (the Rook operator chart, a `cephVersion`, …), then
`lo provision -b`. That's safer than `lo build <target>` + `kubectl apply`, which
applies the target directly and **bypasses** the dependency graph and its health
gates.

#### Preview first: `--dry-run`

A re-apply writes every entry with `kubectl apply --server-side
--force-conflicts`. On a production cluster that overwrites live drift in
unrelated addons (a `MachineDeployment` replica count an autoscaler owns, a
live-patched config). Preview the run before you start it:

```bash
lo provision --domain my-cluster.example.com --bootstrap --dry-run --render-dir /tmp/bootstrap
```

The dry run renders every entry in place, exactly as the real run does: the
same project, the same value stack, envsubst, khelm and order, and the same
`HOME`, credentials and CA. Thus sops, exec auth and kubectl behave as in a
real run. It applies nothing. It renders each entry two times, then asks the
API server for a server-side diff (`kubectl diff --server-side
--force-conflicts`, read-only) and prints one line for each entry:

```
bootstrap dry-run: restore.d: differs changed=1 new=0
bootstrap dry-run: cilium: differs changed=2 new=0 (non-deterministic: 2)
bootstrap dry-run: cilium: non-deterministic (regenerated on every apply): v1 Secret kube-system/cilium-ca
bootstrap dry-run: cilium: non-deterministic (regenerated on every apply): v1 Secret kube-system/hubble-server-certs
bootstrap dry-run: cert-manager: differs changed=2 new=1
bootstrap dry-run: rook-ceph: skipped
bootstrap dry-run: entries=4 unchanged=0 differs=3 rendered=0 skipped=1 inconclusive=0 errors=0 nondeterministic=2
```

Each line names the entry by its entry name, which `--only` accepts. The
lines come in the order of the run; only the `--render-dir` files carry the
`NN-` order prefix.

- `restore.d` is diffed as its own entry, because a real run applies it
  before all other entries. The files decrypt with the normal sops key
  discovery. A file that does not decrypt is an error: the run exits 2.
- `error`: the render or the server-side diff of the entry failed, and the
  run exits 2. For a failed diff, lo prints the exit code of kubectl but not
  the kubectl message, also at debug: the message can quote a value of the
  manifest, also of a Secret. lo does not print the kubectl warnings of a
  diff that exits 0 or 1 either. The line gives the command that shows the
  message: `kubectl diff` on the rendered file under `--render-dir`, with
  the kubectl that the dry run used. Each path in the command is in single
  quotes, so you can paste it into a shell. Without `--render-dir`, the
  line tells you to do the dry run again with `--render-dir <dir>`: `<dir>`
  is a directory that you choose. With `--ignore-nondeterministic` or
  `--skip-client-side-owned`, the dry run diffed the render without some of
  its objects, but the file holds the full render: the diff by hand can
  show more. When kubectl did
  not start (it is not installed), or an interrupt or a SIGTERM stopped it
  (exit 130 or 143), the line says so and gives no command.
- `inconclusive (needs-crd)`: the server-side diff failed because the CRD
  or the webhook of an earlier entry is not in the cluster yet (expected on
  a new cluster). The run cannot say what this entry changes, so the run
  exits 2.
- `inconclusive (chart dependencies not vendored)`: the entry renders a
  local chart, and khelm can build the dependencies of that chart into the
  chart directory (it writes `Chart.lock` and `charts/`). The dry run does
  not render the chart. It decides as Helm does: on the chart as Helm's
  loader loads it (`.helmignore` applies, and a dependency matches a
  subchart by the name in its `Chart.yaml`), and with the status column of
  `helm dependency list`, which must be `ok` or `unpacked` for each
  dependency. These are not vendored: a missing, misnamed or hidden
  dependency, two archives of one dependency, a version outside the
  dependency's constraint, a dependency without a version, a chart that does
  not load, and a `file://` dependency. A real run renders some of these
  charts without a build (for example a misnamed archive next to the
  correct subchart directory), but the dry run cannot tell them apart and
  does not render them. Put the dependencies into the `charts/` directory of
  the chart, or pass `--allow-generators`. The run exits 2. The bash
  implementation asks `helm` for this check (`helm dependency list` and
  `helm lint`, both read-only), so it needs helm v3 (3.3 or a later 3.x) on
  `PATH`. Without it, such an entry is inconclusive too. stderr gives the
  cause and the next action for each refused chart: the vendor advice only
  for a dependency that is not vendored, other text for a `file://`
  dependency, a chart that helm cannot load, or a missing helm v3.
- `inconclusive (Helm hooks not diffed)`: the entry has a Helm hook that the
  real run creates again, and the diff of the other objects finds no change.
  The dry run does not read the live copies of the hooks. A live object with
  the name of such a hook and without the annotation `helm.sh/hook` gets the
  apply in place, and the dry run cannot see that change. The run exits 2.
  See [Helm hooks](./addons.md#helm-hooks).
- `(non-deterministic: N)`, with one `non-deterministic (regenerated on
  every apply)` line for each object: the two renders of the entry gave
  different content for these objects, or only one of the renders has the
  object. Example: the Cilium chart makes a new
  CA and new TLS Secrets for Hubble on each render, thus each real apply
  changes them. The result includes these objects: the entry differs, and
  the run exits 1. `--ignore-nondeterministic` diffs the entry without them.
  The run still lists them, and `--render-dir` keeps them.
- `(client-side owned: N)`, with one `[warn]` line for each object: a
  client-side writer owns fields of these live objects. A client-side
  writer is a `managedFields` entry with the operation `Update` that owns
  the `kubectl.kubernetes.io/last-applied-configuration` annotation, for
  example from a `kubectl apply` without `--server-side`. The server-side
  apply of lo moves the fields of these writers to lo. Then it removes each
  of these fields that the entry does not set, if no other manager owns it.
  kubectl moves only the entry of a writer with the `apiVersion` of the
  object in the entry. It removes the other `Update` entries of the writer
  that have no subresource, but their fields stay on the object, with no
  manager.
  `kubectl diff` does not show this removal, thus the entry differs (exit 1)
  also when its diff has no change. The `[warn]` line names the writers,
  and the labels and annotations that the apply removes. lo does not name
  other fields (for example the keys under `data`). A real run prints the
  same lines before the apply, and after the apply a line with the labels
  and annotations that it removed. `--skip-client-side-owned` leaves these
  objects out of the diff and out of the apply: the mark is then
  `(client-side owned, left out: N)`. lo never removes the last-applied
  annotation. When lo cannot read the field managers (for example, RBAC
  does not allow `get`) or the objects of the render, it prints a `[warn]`
  line and continues. With `--skip-client-side-owned` the entry is then an
  error, because lo cannot find the objects to leave out. The same holds
  for a render with a map that has a tag of its own (`--- !tag`): kubectl
  reads it as an object. An object of a client-side writer whose document
  lo cannot find in the render (an item of a `kind: List`, for example)
  gets a `[warn]` line, and with the flag the entry is an error. A missing CRD is
  not such an error (no object of it can be live), but only when kubectl
  reports no other error. The check runs for each entry of
  `spec.bootstrap`, also in `lo up`, `lo provision` and the lok8s
  operator. It does not run for the `restore.d` files: lo applies them
  without the check, and `--skip-client-side-owned` does not leave their
  objects out.
- `(non-repeatable)`: the render generated secret material that the store
  does not hold yet (a password, a key, a certificate, or a CA because
  `CAROOT` has none), or it updated a value of the store. The dry run keeps
  the value in a store of this run only, which all renders of the run share.
  An entry that reads such a value (a `secretRef`, the same CA) is
  non-repeatable too. The next real run generates different bytes, so the
  real result differs from this preview.
- `(partial: KRM function skipped)`: the entry declares a KRM function, in
  its own directory or in a kustomization it references in the project (a
  base, a component, a generator or transformer file, or an inline config in
  the kustomization file). A dry run without `--allow-generators` does not
  run it, thus the objects of the function are not in the preview.
- `(partial: a reference outside the project was not inspected)`: the
  entry references a kustomization or a file outside the project, or a
  remote one, and the dry run found no KRM function in what it read. The
  dry run does not read such a reference, thus it cannot rule out a
  function there. A reference resolves as kustomize resolves it: `..` goes
  up from the path as written, before symbolic links resolve.

**Trust model.** The dry run prevents accidental side effects of
legitimate addon code and configuration. It is not a security boundary
against an addon that is made to do harm: the real bootstrap runs the same
addon with full credentials. A malicious addon can still execute code during
a dry run.

lo and its built-in generators never apply anything and never persist new
state in a dry run: the secrets plugin reads the store and keeps new or
updated values in a store of this run only, the cert generator never writes
`CAROOT`, the Lo driver never writes `.registries.json`, and a framework
addon is never ejected. Executable addon code is refused unless you pass
`--allow-generators`:

| Addon code | In a dry run |
|---|---|
| a legacy exec or Go plugin that is not lok8s' Secret or ChartRenderer | does not resolve: the plugin home of a dry run holds only those two |
| a KRM exec function (`config.kubernetes.io/function` with `exec:`) | never runs: kustomize runs without `--enable-exec` and skips it, and the entry is `partial` |
| a KRM container function | fails: `docker` refuses |
| a remote base (a git URL in `resources:`) | fails: `git` refuses |
| `helmCharts` (the helm chart inflator of kustomize) | a chart that is not in `chartHome` fails: `helmCharts needs --allow-generators in a dry run` (`helm pull` refuses). A chart that is already in `chartHome` renders. |
| a local chart whose dependencies are not vendored | does not render: the entry is `inconclusive` |
| a helm plugin | does not resolve: `HELM_PLUGINS` is an empty directory |
| a `bash:` secrets generator | fails: the secrets plugin refuses it |

`--allow-generators` runs this code as trusted, with the side effects of a
real run.

What the dry run does not prevent:

- Helm caches may be populated: khelm downloads a remote chart into the helm
  cache of your `HOME`, as a real run does.
- Adversarial input: a generator kind (apiVersion and kind) that resolves to
  a path outside the plugin home, and a chart or value URL with a crafted
  scheme. Code that runs this way has the access of a real run.

An addon that stacks values renders from a copy (a dry run and a real run
alike). The copy keeps symlinks, and lo writes the files it changes in the
copy (`chart.yaml`, `values.inline.yaml`, `values.merged.yaml`) as new
private files. It never writes through a symlink to a file of the addon or
to a file the addon shares. lo writes no other file into the copy. An addon
folder that holds `values.merged.yaml`, or `values.inline.yaml` when the
entry has inline values, is an error (see
[merge order](./addons.md#merge-order)).

The render writes its temporary files into a private directory of the run
(`TMPDIR`), which lo removes at the end of the run, also on SIGTERM. A Secret
plugin that is older than the dry run would write the store: the dry run
refuses it (`lo toolchain install` installs the plugin of your `lo`).

An entry's `env:` goes only to the render (kustomize and envsubst), never to
lo itself. It cannot set lo's own variables (`LOK8S_BOOTSTRAP_*`,
`LOK8S_INTERNAL_*`, `BOOTSTRAP_*`, `bootstrap_*`, `PATH_SECRETS`,
`KUBECONFIG`, `KUSTOMIZE_PLUGIN_HOME`, `HELM_PLUGINS`, `LOK8S_SECRETS_DISABLE`,
`LOK8S_SECRETS_NO_MINT`). Such an entry is an error, on a dry
run and on a real run, and lo names the variable. lo does this check after
the skips of the real run: an entry that the run skips is `skipped`, not an
error.

At debug (`-v`), a diff with differences prints one line for each object
of the manifest that differs, and where the diff text is. It does not print
the diff text: the text can quote a value of the manifest (kubectl masks only
the data of a core `v1` Secret). lo reads the object names from the file
headers of the diff and prints only the names of objects of the rendered
manifest:

```
[debug] bootstrap dry-run: cert-manager: differs: v1 ConfigMap cert-manager/cert-manager
[debug] bootstrap dry-run: cert-manager: the diff text is in out/02-cert-manager.diff. lo does not print it: it can quote a value of the manifest (LO_SHOW_SENSITIVE_OUTPUT=1 prints it)
```

Without `--render-dir` the second line tells you to do the dry run again
with `--render-dir <dir>` to keep the text in a file. `LO_SHOW_SENSITIVE_OUTPUT=1`
prints the diff text at debug, after a `[warn]` line. The kubectl diff runs
with the kubectl user defaults off (`KUBERC=off`), so a kuberc cannot turn
on `--show-secrets` for it. The same privacy holds for each kubectl apply
of lo (see
[Output that can quote a value](../reference/cli.md#output-that-can-quote-a-value)).

`--render-dir <dir>` keeps the rendered manifests (`NN-<entry>.yaml`) and
the diff text (`NN-<entry>.diff`, empty when unchanged). Each file has mode
0600. The directory holds rendered Secrets in plaintext; the run says so on
stderr. lo prepares the
directory after the checks of the run (a failed check leaves no directory).
lo creates a new directory with mode 0700 and marks it with a `.lo-dry-run`
file. lo changes an existing directory that the group or others can read to
mode 0700, and says so on stderr. A later run clears only the files it owns
(`NN-*.yaml`/`.diff`, `restore.d.yaml`/`.diff`). lo refuses a non-empty
directory without the marker (as a regular file), a path with a symlink in
it, and a symlink inside the directory.

`--no-diff` renders only and never contacts the cluster. Thus lo refuses
`--no-diff` with `--skip-client-side-owned`: without a read of the cluster,
lo cannot find the objects to leave out.

**Exit codes**, the same for `lo bootstrap` and `lo provision --bootstrap`:
0 when nothing would change, 1 only when a completed diff found a change
(`differs`), and 2 for all other failures: a render or diff error, an
`inconclusive` entry, a restore.d file that does not decrypt, an unreachable
hosted cluster, a missing spec or kubeconfig, an unknown `--only` name, a bad
flag (also `--only=` without a name and `--with-restore` without `--only`),
a bad `--render-dir`, and an error before the command starts (for example a
missing bash tree). A dry run is not gated and ignores `--force`: it never
recreates an object. The provision tail (kubehz registration, the inventory,
the gitops bootstrap) is skipped too.

#### One entry: `--only`

```bash
lo provision --domain my-cluster.example.com --bootstrap --only cert-manager
lo provision --domain my-cluster.example.com --bootstrap --only cert-manager,envoy-gateway --dry-run
lo provision --domain my-cluster.example.com --bootstrap --only cert-manager --with-restore
```

`--only` applies (or dry-runs) the named `spec.bootstrap` entries. A value
selects every entry that it matches by the entry name (the `name:` override
when set, else the last path element), by the key as written in
`spec.bootstrap` (`./targets/flux` for `- ./targets/flux: {dependsOn:
[fluxcd]}`), or by the directory name of the addon or the target. Thus
`--only rook-ceph` selects the `rook-ceph` addon and also
`./targets/rook-ceph`, also when its `name:` is `rook-ceph-cluster`. The key
selects one of them: `--only ./targets/rook-ceph`.
`dependsOn` is not expanded: a dependency you do not name is not applied,
and only the edges among the named entries order the run. When an omitted
entry is a prerequisite of a named one, lo prints a warning before it
applies anything. An unknown or blank name is an error that lists the valid
names and changes nothing: lo validates the selection before anything
writes, so a typo never applies part of the graph (or `restore.d`).

`--only` leaves `restore.d` out, because it names addons. A real run then
prints a warning that names each skipped file: an addon that would reuse a
restored wildcard TLS Secret (cert-manager, for example) issues a new one
when it is missing, and repeated issuance can hit the Let's Encrypt rate
limit. A dry run prints that `restore.d` was skipped. With
`--with-restore`, a real run applies `restore.d` first and a dry run diffs
it, as if `--only` were absent. The same flags exist on `lo bootstrap`.

It requires an already-provisioned cluster (an existing
`.kubeconfig/<cluster-name>.yaml`); otherwise it errors and changes nothing.

### The submodules of the project {#submodules}

A render reads the files of a git submodule as they are on disk, not the
commit that the project records for it. When a submodule has another commit
checked out, or has changes, the render holds other manifests than the
pinned ones, and nothing in the render shows it.

So `lo bootstrap`, `lo provision` (with or without `--bootstrap`) and `lo up`
check every submodule of the git checkout of the project, and of the
checkout of each other directory that the run reads
([other checkouts](#submodules-other-checkouts)). A submodule is off when:

- Its HEAD is not the commit that the project pins: a new commit, another
  checkout, a staged change of the gitlink, or a merge conflict (also one
  of the gitlink against a file).
- git status skips its gitlink: the gitlink is marked `assume-unchanged`,
  or marked `skip-worktree` while its directory holds something (a
  directory that is gone or empty renders nothing, as for a submodule that
  is not initialised). git does not compare such a gitlink, so lo cannot
  show that it is at its pin.
- It has changes to tracked files, staged or not.
- It has untracked files. Files that its `.gitignore` files leave out do
  not count, but an untracked `.gitignore` file counts: one with the line
  `*` leaves out itself and the other files of its folder.
- It has files that git status skips: a file marked `assume-unchanged`, or
  a file marked `skip-worktree` that is on disk. git does not compare such
  a file, so lo cannot show that it is unchanged.
- It is not initialised (its directory has no `.git` entry), but its
  directory holds files: the render reads them. An empty directory does not
  count.

A nested submodule (a submodule inside a submodule) is checked in the same
way, and gets a line of its own.

#### Why every submodule counts

The check does not ask which submodules an entry reads. A render can read
any file of the checkout: the resources and components of a kustomization,
the files of generators and transformers, local charts and their
dependencies, and the programs that a plugin starts. lo does not try to
find out which files of a checkout a render reads, so every submodule of
the checkout counts. That includes a
submodule outside the project directory: a kustomization can read a folder
next to the project (`../../vendor/lib`). Its line gives the path from the
project directory, with a `../` for each folder up.

This has a cost: a real-infrastructure run from a checkout with any
submodule off stops, also when no entry reads that submodule. There are two
ways on:

- Check out the pins: `git -C <top> submodule update --init --recursive`,
  where `<top>` is the top of the checkout (lo prints this command for each
  checkout). This also resets each submodule that you moved on purpose. To
  keep such a move, run lo from a new worktree of the project instead
  (`git worktree add <dir>`, then
  `git -C <dir> submodule update --init --recursive`).
- Pass `--allow-unpinned-submodules`: lo prints the same lines as warnings
  and renders the submodules as they are on disk.

#### Other checkouts {#submodules-other-checkouts}

A run also reads paths outside the project directory, and lo checks the
checkout of each one:

- the folder of the domain (`<PATH_CLUSTERS>/<domain>`), where a `./` or
  `../` entry resolves
- the folder of each entry, and each path that its kustomizations reach
  (see [The paths that an entry reads](#submodules-entry-inputs))
- the `valueFiles` of each entry, also an absolute path
- for a chart entry, its `chart.yaml`, its `values.yaml` and each
  `values.<name>.yaml`

When such a path is in another checkout (for example, `PATH_CLUSTERS`
points at another checkout), lo checks the submodules of that checkout too.

That checkout can itself be an initialised submodule of a third checkout.
Then its pin is in the index of the third checkout, so lo goes up (with
`git rev-parse --show-superproject-working-tree`, once for each level) to
the outermost checkout that holds it, and checks that one. The way up stops
at the checkout of the project.

lo reads each checkout once, and a submodule of two checkouts (one
checkout inside the other) gets one line. The paths of the lines are
relative to the project directory.

A reader can read any file under some folders: the folder of the domain,
the folder of each entry, each kustomization root, each local chart and
each `file://` dependency of a chart. lo walks each of these root folders,
at any depth, before the check. Each `.git` entry (a folder or a file) in a
root folder adds its checkout: an independent repository in the root
counts, also when no file of the entry names it. A link in a root folder
adds its target, and lo walks the folder that a link leads to, once, so a
link loop ends. A change in the own files of such a checkout does not stop
the run: only its submodules count.

Only a path that leaves its root (with `..`, as an absolute path, or
through a link) is resolved as its reader opens it. A reader resolves a
`..` after a link in one of two ways:

- Cleaned first: the path is cleaned lexically, then its links are
  resolved. kustomize and its helm generator open paths in this way, and
  khelm joins a relative path in this way.
- As the system opens it: a `..` after a link goes up from the target of
  the link. lo opens the `valueFiles` of an entry in this way, and helm
  opens the paths that khelm gives it in this way (khelm gives an absolute
  path as it is). The bash render opens the files of an addon folder, and
  copies that folder, in this way.

So lo takes the `valueFiles` as the system opens them, and the folder of
the domain, the folder of each entry and the files of a chart entry in both
ways. For example, when `clusters/prod.example.com` is a link to
`/q/domains/prod.example.com`, the entry `../app` is `clusters/app` (the
folder next to the link) for kustomize, and `/q/domains/app` for the bash
render. lo checks the checkout of both.

The Go binary serves a framework addon that is not in `PATH_LOK8S` from a
temporary copy of its own files. That copy is in no checkout, so lo checks
only the `valueFiles` of such an entry. A local addon under `PATH_LOK8S`
counts, also when it is a link into another checkout.

`PATH_BASE`, `PATH_CLUSTERS` and `PATH_LOK8S` override the directories that
lo finds (`lo doctor` shows the paths in effect). When your shell exports
them, a run from a new worktree still reads the directories that they name,
and lo checks the checkouts of those directories. Unset them for a run from
a worktree.

#### The paths that an entry reads {#submodules-entry-inputs}

lo's kustomize build runs with the load restrictor
`LoadRestrictionsRootOnly` (the default of kustomize, and the Go binary sets
the same). Under it, kustomize loads a file only when the file is inside
the root of the kustomization that names it, after its links resolve. The
Secret generator of lok8s also reads its files from inside its root. A
root can hold another checkout (an independent repository in a folder of
the root): lo walks each root folder for such checkouts (see
[Other checkouts](#submodules-other-checkouts)), so a checkout in the
root counts also when no file of the entry names it. A folder reference
opens a new root, and that root can be anywhere. Helm reads its files with
no such restriction.

So before the check, lo walks the kustomizations of each entry. It follows
these references:

- Each folder in `resources`, `bases` and `components`, and each file
  there. A folder is a new root, and lo walks its kustomization too.
- Each item of `generators`, `transformers` and `validators`: a folder, a
  file or an inline config. In a khelm `ChartRenderer` config, lo follows
  the local chart (one with no `repository`), its `valueFiles`, and the
  `file://` dependencies of its `Chart.yaml` and `requirements.yaml`, as
  khelm gives them to helm: an absolute path as it is, a relative path
  joined to the folder that names it and cleaned. A `file://` dependency is
  relative to the path that the chart was reached by, so two links to one
  chart are two charts, each with its own dependencies. The builtin configs
  of kustomize count with their path fields (see the next item).
- Each file that kustomize loads with the loader of the root:
  `openapi.path`; each item of `crds`, `configurations` and
  `patchesStrategicMerge`; the `path` of each item of `patches`,
  `patchesJson6902` and `replacements`; and the `files`, `envs` and `env`
  of each item of `configMapGenerator` and `secretGenerator`. A builtin
  config in `generators` or `transformers` has the same fields
  (`ConfigMapGenerator`, `SecretGenerator`, `PatchTransformer`,
  `PatchJson6902Transformer`, `PatchStrategicMergeTransformer` and
  `ReplacementTransformer`).
- The charts of the helm generator of kustomize (`helmCharts`, the old
  `helmChartInflationGenerator` field, or a `HelmChartInflationGenerator`
  config): the chart home (`helmGlobals.chartHome`, `charts` when it is not
  set), the folder of each chart in it (`<home>/<name>`, or
  `<home>/<name>-<version>/<name>` when the chart sets a version and a
  repo), its `valuesFile` and its `additionalValuesFiles`. The chart home
  can be outside the root.
- Each root folder that these references reach (a kustomization root, a
  local chart, a `file://` dependency), at any depth: the loader of helm
  follows links, so lo checks the checkout of the target of each link, and
  walks each folder that a link leads to, once.

A relative reference is relative to the folder that names it. A path that
is not on disk adds nothing: a remote base, a URL, a chart that helm pulls.
lo does not test the text of a path for a URL: a path that is on disk
counts, whatever its text. When lo cannot parse a kustomization or a config
of the walk, or a path field has the wrong type, lo does not pass what it
could not read. It stops the run as a failed git does (a kind cluster and
`--allow-unpinned-submodules` only warn), and the line names the entry, the
file and the field:

```
[error] bootstrap: lo cannot check the submodules (the entry './targets/app' reads '/work/project/clusters/prod.example.com/targets/app/kustomization.yaml', and lo cannot parse its field resources), so it stops before the render. To render them as they are on disk, pass --allow-unpinned-submodules
```

Before lo reads the `valueFiles` of a file named `chart.yaml` (the
`chart.yaml` of the entry folder, or a config of the walk with that name),
it checks the file for the forms that lo does not stack (see [the forms
that lo does not stack](./addons.md#the-forms-that-lo-does-not-stack)).
With such a form, the readers can read another list of files: for example,
a byte order mark before `valueFiles:` in a flow mapping is part of the key
for yq and not for Go and Helm. The check is for each such file, also for
the `chart.yaml` of an entry that khelm renders in place (an entry with no
own values file and no inline values: lo does not stack its values, and the
render does not check the form). Such a file stops the run in the same way,
and the line names the entry, the file and the form:

```
[error] bootstrap: lo cannot check the submodules (the entry './targets/app' reads '/work/project/clusters/prod.example.com/targets/app/chart.yaml', and it holds a byte order mark (U+FEFF), so lo cannot list the files that the chart reads), so it stops before the render. To render them as they are on disk, pass --allow-unpinned-submodules
```

When lo cannot list a folder of the walk (for example, a folder with no
read permission), it stops in the same way, and the line names the folder:

```
[error] bootstrap: lo cannot check the submodules (lo cannot list the folder '/work/project/clusters/prod.example.com/targets/app/locked'), so it stops before the render. To render them as they are on disk, pass --allow-unpinned-submodules
```

#### When lo checks

`lo provision` and `lo up` check before the real-infrastructure gate, the
provider and the driver. `lo bootstrap` checks before the driver step that
exports the cluster settings. So a refusal changes no infrastructure and
writes no file.

The bootstrap step checks again right before the first apply, because the
driver step can take long, and it always decides again whether to stop.
The state holds everything that this decision depends on: the folder of
the domain, the paths that the run reads, whether the cluster is a kind
cluster, `--allow-unpinned-submodules`, and the result of the check. When
the state is the same, lo prints no warning again. When the state changed,
lo prints the lines of the new state, and stops in the same way.

Before the first check, lo plans the entries. When the plan fails (an entry
that does not parse, an addon folder that is not there, or an `--only`
value that names no entry), lo prints that error and stops before the
driver step. The exit code is 1, and 2 in a dry run.
`--allow-unpinned-submodules` does not change that. The plan does not check
the graph of the entries: an error in the names, in `dependsOn` or a cycle
stops the run in the bootstrap step, after the driver step. With no entry,
nothing renders, and there is no check.

#### What lo prints

lo prints one line for each submodule that is off, then the lines that say
how to continue, and one summary line. Then it stops before the render:

```
[error] bootstrap: submodule vendor/lib: not at the pinned commit, uncommitted changes
[error] bootstrap: to check out the pinned commits, run: git -C '/work/project' submodule update --init --recursive
[error] bootstrap: this command also resets each submodule that you moved on purpose. To keep such a move, run lo from a new worktree of the project instead: git worktree add <dir>, then git -C <dir> submodule update --init --recursive
[error] bootstrap: for a staged gitlink, first run git restore --staged <path> in the repository that holds the gitlink
[error] bootstrap: 1 submodule(s) of the project are not at the commit that the project pins, or have changes, so lo stops before the render. To render them as they are on disk, pass --allow-unpinned-submodules
```

The command names the top of the checkout, because the project and a
directory that the run reads can be in different checkouts, and an update
in one checkout does not reach the submodules of another. When submodules
of more than one checkout are off, lo prints one command for each
checkout.

A path with a control character (for example a line feed) shows each such
character as `?`.

The exit code is 1, and 2 in a dry run: a refusal is never the 0
("unchanged") or the 1 ("differs") of a dry run. To continue:

1. If you staged a new commit of a submodule (`git add vendor/lib`), unstage
   it first, in the repository that holds the gitlink:
   `git restore --staged vendor/lib`. For a nested submodule, that is its
   parent submodule: `git -C vendor/lib restore --staged nested`.
2. If you marked a gitlink `assume-unchanged` or `skip-worktree`, remove
   the mark: `git update-index --no-assume-unchanged vendor/lib` or
   `git update-index --no-skip-worktree vendor/lib`.
3. Run the command that lo prints for each checkout:
   `git -C <top> submodule update --init --recursive`. It also resets each
   submodule that you moved on purpose. To keep such a move, commit the new
   pin in the project first, or run lo from a new worktree of the project.
4. Commit or remove the changes in the submodules.

Or pass `--allow-unpinned-submodules` (`lo bootstrap`, `lo provision`,
`lo up` and `lo recover` have it) to render the submodules as they are on
disk. The lines are then warnings, and one more line says why the run
continues.

`lo recover` runs the check before the doctor, the prompt and the rebuild
(also with `--dry-run`), so a refusal changes nothing. The provision phase
checks again after the rebuild, with the same flag, and prints its lines
again: the state can change while the rebuild runs. See
[Disaster Recovery](./recover.md#the-flow).

On a kind cluster (a spec of `kind: Lo`) the check only warns, because the
local dev loop renders the submodules as they are on purpose.

When the project is in a git checkout and git fails or is not installed, lo
cannot show that the submodules are at their pins. It stops in the same way
(a kind cluster warns), also when the checkout has no `.gitmodules` file:
the index, not `.gitmodules`, lists the submodules.
`--allow-unpinned-submodules` continues. The line gives the exit code of git,
the directory where the call ran (the top of a checkout or of a submodule)
and the first line of its error output:

```
[error] bootstrap: lo cannot check the submodules (git exited 128 in '/work/project': fatal: not a git repository), so it stops before the render. To render them as they are on disk, pass --allow-unpinned-submodules
```

A project that is not in a git checkout (no `.git` entry in its directory or
in a directory above it) has no pins. git does not run, and lo prints one
line and continues (a kind cluster prints none):

```
[warn] bootstrap: the project is not in a git checkout, so lo has no submodule pins to check
```

#### How lo reads the state

lo finds the checkout without git: the first directory at or above the
project directory with a `.git` entry. That directory is the top of the
work tree. lo finds the checkout of each other directory that the run
reads in the same way. A `.git` entry that git cannot use (a symbolic link
whose target is gone) counts too: git then fails, and lo stops the run. lo
reads the repository of each checkout at its top, with no pathspec, with
two calls:

```
git -c core.fsmonitor=false -C <top> --git-dir=<top>/.git --work-tree=<top> status --porcelain=v2 -z --ignore-submodules=dirty --untracked-files=no
git -c core.fsmonitor=false -C <top> --git-dir=<top>/.git --work-tree=<top> ls-files --stage -v -z
```

It reads each initialised submodule with the same two calls, and three more:

```
git -c core.fsmonitor=false -C <sub> --git-dir=<sub>/.git --work-tree=<sub> rev-parse HEAD
git -c core.fsmonitor=false -C <sub> --git-dir=<sub>/.git --work-tree=<sub> ls-files --others --directory --no-empty-directory --exclude-per-directory=.gitignore -z
git -c core.fsmonitor=false -C <sub> --git-dir=<sub>/.git --work-tree=<sub> ls-files --others -z -- ':(glob)**/.gitignore'
```

Before it reads the checkout of a path outside the checkout of the
project, lo asks git which checkout holds it, once for each level up (see
[Other checkouts](#submodules-other-checkouts)):

```
git -c core.fsmonitor=false -C <top> --git-dir=<top>/.git --work-tree=<top> rev-parse --show-superproject-working-tree
```

- The index tells which paths are submodules (gitlinks), not
  `.gitmodules`: a gitlink with no `.gitmodules` entry is checked too.
- lo compares the HEAD of each submodule with the commit that the index of
  its parent pins. It does not rely only on the status of the parent.
- A gitlink with no record of stage 0 in the index (a merge conflict, also
  one against a file) has no pinned commit. lo counts it as not at the
  pinned commit from the index alone.
- An ignore setting does not hide a submodule: not in your git
  configuration, not in `.gitmodules`, and not in the `.gitmodules` of a
  submodule for its nested submodules.
- The untracked files of a submodule come from `ls-files --others`, which
  reads only the `.gitignore` files of the work tree. `core.excludesFile`
  (of the repository, your user or the system) and `info/exclude` do not
  hide an untracked file, and neither does `status.showUntrackedFiles`.
  With `--directory`, git prints an untracked folder as one record, not
  each file in it, so a large build output or cache folder does not make
  a long list. `--no-empty-directory` leaves out a folder with no file that
  counts (an empty folder, or one with ignored files only).
- Each git call has a time limit of 60 seconds. When a call has not ended
  by then, lo stops it and the processes that it started (SIGTERM, then
  SIGKILL after 5 more seconds). The check then fails with the text
  `lo stopped git after 60 s`. On a cluster that is not a kind cluster,
  the run stops (see above). The bash implementation applies the limit
  through `timeout(1)` when it is on `PATH`.
- The last call lists each untracked `.gitignore` file with no exclude
  rule, so a `.gitignore` file that leaves out itself counts. Some tools
  write such a file into a cache folder (pytest and the Python `venv`
  module do). Remove that folder from the submodule before the run, or
  the submodule counts.
- `--git-dir` and `--work-tree` bind each call to the tree that the render
  reads: a `core.worktree` setting does not move it.
- lo starts no file system monitor hook (`core.fsmonitor`), and git does not
  write the index (`GIT_OPTIONAL_LOCKS=0`).
- A replace ref (`git replace`) does not hide a change:
  `GIT_NO_REPLACE_OBJECTS=1` applies to each call.
- The variables that point git at another repository (`GIT_DIR`,
  `GIT_WORK_TREE`, `GIT_INDEX_FILE` and the others) do not apply: a git hook
  that runs lo does not change the result.
- git configuration from the environment (`GIT_CONFIG_COUNT` with each
  `GIT_CONFIG_KEY_<n>` and `GIT_CONFIG_VALUE_<n>`, and
  `GIT_CONFIG_PARAMETERS`) does not apply.
- The variables that change how git reads a pathspec
  (`GIT_LITERAL_PATHSPECS`, `GIT_GLOB_PATHSPECS`, `GIT_NOGLOB_PATHSPECS` and
  `GIT_ICASE_PATHSPECS`) do not apply. With `GIT_LITERAL_PATHSPECS=1`, the
  last call would list no `.gitignore` file.

The bash implementation (`lok8s.yaml` `spec.implementation`) keeps the
output of git in a temporary folder. When it cannot make one, the check
fails as a failed git does, and the line says why:
`lo cannot check the submodules (git exited 1: lo cannot make a temporary directory)`.
The Go binary keeps the output in memory and has no such failure.

Limits:

- A change to a file of the checkout itself does not count, in the project
  directory or outside it. Only the submodules count.
- The git configuration in the files of a repository, of your user and of
  the system still applies, and some of it changes what git reports.
  `core.fileMode=false` hides a new file mode. A clean or process filter
  (for example Git LFS) and the line-ending settings (`core.autocrlf`, the
  `eol` and `text` attributes) make git compare the filtered content, not
  the bytes on disk. `core.ignoreCase=true` can hide an untracked file whose
  name differs from a tracked one only in case. git also runs those filters
  when it compares the files.
- A sparse checkout, or a file marked `skip-worktree` that you deleted,
  leaves files of the pinned commit out of the disk. The render then reads
  less than the pin holds, and lo does not count it.
- The last check is right before the first apply, not at each read. lo
  does not see a change to a submodule after that check, while it decrypts,
  renders and applies the entries. An entry that renders after an earlier
  entry is ready reads the submodules later still.
- When the project is itself inside an initialised submodule, the first
  `.git` entry up from the project is the one of that submodule: lo checks
  the submodules of that checkout. lo goes up from the checkout of another
  path (see [Other checkouts](#submodules-other-checkouts)), but not from
  the checkout of the project. So it does not check the other submodules
  of the parent, unless the run also reads a path of the parent checkout
  (for example, the folder of the domain is there). Then lo checks the
  parent checkout too.
- lo never checks the pin of the project itself: the checkout of the
  project is the source of the run, as its `HEAD` is, and a commit in a
  project that is a submodule comes before its parent records it. So when
  lo checks a parent checkout that holds the project, it skips the gitlink
  of the project, and the state of each submodule between that checkout
  and the project. It still checks the other submodules of those
  checkouts.
- When lo stacks the values of a chart addon, it renders the addon from a
  temporary copy of its folder. A relative path in it that leaves the
  folder then resolves from the copy, not from the folder that lo checks.
- In a linked worktree (`git worktree add`), lo reads the submodules of
  that worktree.
- When lok8s applies the bootstrap through another path (the operator), the
  check runs in the bootstrap step itself: after the plan of the entries,
  before the render.

`lo build` runs the same check, on the checkout of the project and the
checkout of the folder of the domain. It prints one warning line that names
each submodule that is off, and continues: the build of the dev loop
renders the submodules as they are on purpose. For a project that is not in
a git checkout, it prints no line.

## Provisioning from CI

You can run `lo provision` from GitHub Actions to spin up a committed cluster on
every push (or on demand). A reusable workflow ships with lok8s:

```yaml
# .github/workflows/spinup.yml in your repo
jobs:
  spinup:
    uses: kernpilot/lok8s/.github/workflows/spinup.yml@main
    with:
      domain: my-cluster.example.com
    secrets:
      HCLOUD_TOKEN: ${{ secrets.HCLOUD_TOKEN }}
```

It needs **only** `HCLOUD_TOKEN` (your Hetzner Cloud API token, used to create the
infrastructure and to upload the claim key). The `cluster.lok8s.yaml` for the domain
must already be committed under `clusters/<domain>/`. The domain must match the
domain rule of lo (`^[A-Za-z0-9][A-Za-z0-9._-]*$`), or the workflow stops before
`lo` runs.

### Claiming a registered cluster

When a cluster opts into kubehz dashboard visibility (`spec.kubehz.access` is set
to `registered` or `managed`), `lo provision` registers it as **pending**. With
`HCLOUD_TOKEN`, lo uploads a claim key, `kubehz-claim-<domain>`, to your Hetzner
Cloud project. The MD5 fingerprint of that key is a **one-time claim ticket**.
Any signed-in user who has the ticket can claim the registration, so keep it
private. CI needs no platform token.

From CI, do not claim with the ticket. The runner does not keep the bind secret
of the registration (`clusters/<domain>/.kubehz-bind`). So the agent that you
deploy later registers the cluster again, as a new pending registration, and a
registration that you claim with the ticket of the run gets no heartbeat.

Claim the new registration instead:

1. Deploy the agent with your kubeconfig of the cluster: `lo kubehz deploy`.
2. Run `lo kubehz claim-code`. The agent makes the code on its first run. If
   the command reports that there is no claim code yet, wait a few minutes and
   run it again.
3. Sign in to the dashboard, open the **Claim** page, pick the **One-time
   code** tab and paste the code. A new user signs up on
   [kubehz.cloud](https://kubehz.cloud) first. For now kubehz caps the number
   of new accounts, so sign-up can need an invite code.

The job summary of the workflow gives the same steps.

The registration of the agent counts against the same limit of five pending
registrations per domain as the registrations of the runs (see below). At the
limit, the agent cannot register, and the dashboard does not find its claim
code. The agent tries again on each run, so the claim works after an older
registration expires. To free a place sooner, claim an older registration with
its ticket, then delete that cluster in your account.

A public repository shows its job logs and job summaries to everyone, so the
workflow keeps the ticket out of them:

- Both workflows pipe the output of `lo` into the log filter, and the
  runner sets `CI`. So the stdout of `lo` is not a terminal, and `lo` prints
  `<hidden: one-time claim ticket>` in place of the ticket. Do not add
  `--print-token` to a CI job: with it, `lo` prints the ticket on any
  stdout. A terminal is not a private place either: a pty that a runner
  gives a job, a terminal recording and the scrollback keep what `lo`
  prints. In a CI run, `lo` hides the ticket on a terminal too.
- The workflow also filters the job log, as a second layer. The filter puts
  the same placeholder in place of a ticket that gets through.
  The log also hides every other string with the shape of an MD5 fingerprint
  (16 or more pairs of hex digits, with a colon between each two), for example
  the server-key fingerprint of the legacy registration. A longer run of such
  pairs is hidden whole. Every other text stays as `lo` printed it (the
  filter drops a NUL byte).
- No step output, environment value or job summary holds the ticket.
- The job summary tells you where to read the ticket: in the Hetzner Console
  (**Security → SSH keys**, the key `kubehz-claim-<domain>`). People with
  access to that Hetzner Cloud project can read it there.

The log filter covers the ticket as an older `lo`, or `lo` with
`--print-token`, prints it: on one line. It is a text filter, not a guarantee
for any encoding: a ticket split over two lines, or in another form, would
pass it.

Each run that registers a claim key with success adds a new pending
registration with its own ticket, and lo replaces the claim key in Hetzner
with the key of that run. A registration can also fail. At registration, the platform refuses a new pending registration
when the domain already has five. That is a check at registration time, not a
hard limit on the number of pending registrations. The tickets of earlier runs
keep working until someone claims them, or until the cleanup removes their
registration. By default, the cleanup removes a pending registration that is
older than about 14 days and has had no heartbeat for that time (the kubehz
deployment can change this). It is a cleanup that can run late, not a promised
time at which a ticket stops working.

::: warning Job logs of earlier runs
An earlier version of this workflow wrote the ticket in clear text into the
job log and the job summary. If your repository ran it, each pending
registration of those runs is exposed, and claiming the newest one does not
spend the tickets of the others. For each exposed registration, claim it with
its ticket: the claim ends the pending registration. The cluster is then in
your account, and an owner or admin of the account can delete it there.
Before the claim, a pending registration is in no account, so neither the
cluster delete of your account nor `lo kubehz deregister` can remove it.
Deleting the claim key in Hetzner does not end a ticket either: the claim
compares the ticket with the registration, not with the key in Hetzner.
Without a claim, a pending registration ends at the cleanup. Then delete
those workflow runs (this removes their logs and summaries). Deleting a log
does not take back a copy that someone already read.
:::

When lo reports a successful legacy registration, it did not confirm a
claim-key upload, and it printed no ticket. That does not mean that no ticket
exists: the platform can make one before the upload fails, and the tickets of
earlier runs stay. The claim steps are the same: deploy the agent, then claim
with `lo kubehz claim-code`.

See the [kubehz Platform guide](./kubehz.md#claiming) for the full flow:
registration, claiming, the heartbeat agent, and troubleshooting.

## Destroy

```bash
lo destroy example.com
```

Tears down the cluster via the driver contract's `driver::destroy` function.
